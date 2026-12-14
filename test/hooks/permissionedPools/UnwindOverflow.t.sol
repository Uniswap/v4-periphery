// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IERC721} from "forge-std/interfaces/IERC721.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {PositionConfig} from "../../shared/PositionConfig.sol";
import {Planner, Plan} from "../../shared/Planner.sol";
import {Deploy} from "../../shared/Deploy.sol";
import {Actions} from "../../../src/libraries/Actions.sol";
import {SlippageCheck} from "../../../src/libraries/SlippageCheck.sol";
import {IPositionManager} from "../../../src/interfaces/IPositionManager.sol";
import {PermissionedPositionManagerTest} from "./PermissionedPositionManager.t.sol";
import {MockPermissionedToken} from "./PermissionedPoolsBase.sol";
import {PermissionFlags} from "../../../src/hooks/permissionedPools/libraries/PermissionFlags.sol";

/// @notice The LP's own pair token. On a transfer from the PoolManager to the LP it can donate `REDONATION` of
///         itself back to the LP's pool, and make one arbitrary call whose outcome it records.
/// @dev The PoolManager is unlocked while it transfers, so the token can donate, swap and settle in place.
contract HookedDummy is MockERC20 {
    uint256 internal constant REDONATION = uint256(uint128(type(int128).max));

    IPoolManager internal immutable manager;
    address internal immutable adapter;
    IHooks internal immutable hooks;
    address internal immutable lp;

    bool public redonates;
    address internal attackTarget;
    bytes internal attackCall;
    address internal accomplice;
    uint256 public attackCount;
    /// @dev true once any attempt succeeded
    bool public attackOk;
    IPositionManager internal positionManager;
    uint256 internal attackTokenId;
    uint256 public liquidityAtFirstAttack;
    bytes4 public attackRevert;

    constructor(IPoolManager manager_, address adapter_, IHooks hooks_, address lp_) MockERC20("Dummy", "DUMMY", 18) {
        manager = manager_;
        adapter = adapter_;
        hooks = hooks_;
        lp = lp_;
    }

    function setRedonates(bool redonates_) external {
        redonates = redonates_;
    }

    /// @param target called with `data` on every delivery to the LP
    /// @param accomplice_ reported as this token's msgSender to a pool hook, and paid the output of `swapIn`
    /// @param positionManager_ read for the liquidity of `tokenId` at the first attempt
    function setAttack(
        address target,
        bytes calldata data,
        address accomplice_,
        IPositionManager positionManager_,
        uint256 tokenId
    ) external {
        positionManager = positionManager_;
        attackTokenId = tokenId;
        attackTarget = target;
        attackCall = data;
        accomplice = accomplice_;
    }

    /// @dev read by the pool hook when this token calls the PoolManager itself
    function msgSender() external view returns (address) {
        return accomplice;
    }

    /// @notice Swap `amountIn` of this token into the LP's pool from inside the PoolManager's unlock, paying the
    ///         output to the accomplice.
    function swapIn(uint256 amountIn) external {
        BalanceDelta delta = manager.swap(
            _poolKey(),
            SwapParams({
                zeroForOne: true, amountSpecified: -int256(amountIn), sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            ""
        );
        manager.sync(Currency.wrap(address(this)));
        _mint(address(manager), uint128(-delta.amount0()));
        manager.settle();
        manager.take(Currency.wrap(adapter), accomplice, uint128(delta.amount1()));
    }

    function transfer(address to, uint256 amount) public override returns (bool ok) {
        ok = super.transfer(to, amount);
        if (to != lp || msg.sender != address(manager)) return ok;
        if (redonates) {
            manager.donate(_poolKey(), REDONATION, 0, "");
            manager.sync(Currency.wrap(address(this)));
            _mint(address(manager), REDONATION);
            manager.settle();
        }
        if (attackTarget != address(0)) {
            (bool succeeded, bytes memory ret) = attackTarget.call(attackCall);
            attackCount++;
            attackOk = attackOk || succeeded;
            attackRevert = bytes4(ret);
            if (attackCount == 1) liquidityAtFirstAttack = positionManager.getPositionLiquidity(attackTokenId);
        }
    }

    function _poolKey() internal view returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(address(this)),
            currency1: Currency.wrap(adapter),
            fee: 3000,
            tickSpacing: 60,
            hooks: hooks
        });
    }
}

/// @title unwindPosition against an LP who makes one removal too large for the PoolManager to carry
/// @dev The PoolManager returns each currency of a removal, fees plus principal, in one int128. alice pairs
///      permissionsAdapter0 with DUMMY, a token she issued and sorts as currency0, and inflates the DUMMY side of
///      her position with donations or with principal. The test contract owns permissionsAdapter0, so it is the
///      admin that force-exits her.
contract UnwindOverflowTest is PermissionedPositionManagerTest {
    using Planner for Plan;

    uint256 internal constant INT128_MAX = uint256(uint128(type(int128).max));
    uint256 internal constant ALL = type(uint256).max;
    uint256 internal constant LIQUIDITY = 1e18;
    int24 internal constant FULL_RANGE_LOWER = -887220;
    int24 internal constant FULL_RANGE_UPPER = 887220;
    /// @dev sqrt(1e-18) in Q64.96: adapter units per DUMMY unit
    uint160 internal constant SQRT_PRICE_1E_NEG18 = 79228162514264337593;
    /// @dev liquidity whose full-range DUMMY principal at SQRT_PRICE_1E_NEG18 is about 1e38, under int128.max
    uint256 internal constant STACK_LIQUIDITY = 1e29;
    /// @dev large enough for DUMMY's transfer callback to run to completion inside a delivery
    uint256 internal constant DELIVERY_GAS_LIMIT = 500_000;
    bytes4 internal constant CONTRACT_LOCKED = bytes4(keccak256("ContractLocked()"));

    address internal bob = makeAddr("BOB");

    HookedDummy internal dummy;
    MockPermissionedToken internal permToken;
    PoolKey internal dummyKey;
    PositionConfig internal dummyConfig;

    // ---------------------------------------------------------------------------------------------------------
    // Fees
    // ---------------------------------------------------------------------------------------------------------

    function test_unwindPosition_noDonation_deliversToAdmin() public {
        (uint256 tokenId, uint256 deposited) = _mintDummyPosition();
        _delist();
        uint256 adminBefore = permToken.balanceOf(address(this));

        assertTrue(_unwind(tokenId, ALL), "unwind");

        _assertFullyUnwound(tokenId, adminBefore, deposited, 1);
    }

    /// @dev Fees plus principal of DUMMY exceed int128.max. The fees are settled before the burn, and the DUMMY
    ///      leg, too large to take in one transfer, reaches the LP as a claim.
    function test_unwindPosition_donation_singleCallSucceeds() public {
        (uint256 tokenId, uint256 deposited) = _mintDummyPosition();
        _delist();
        _donateDummy(INT128_MAX);
        uint256 adminBefore = permToken.balanceOf(address(this));

        assertTrue(_unwind(tokenId, ALL), "unwind");

        _assertFullyUnwound(tokenId, adminBefore, deposited, 1);
        assertGt(manager.balanceOf(alice, dummyKey.currency0.toId()), INT128_MAX, "DUMMY claim to the LP");
    }

    function test_unwindPosition_donation_partialAmountSucceeds() public {
        (uint256 tokenId, uint256 deposited) = _mintDummyPosition();
        _delist();
        _donateDummy(INT128_MAX);
        uint256 adminBefore = permToken.balanceOf(address(this));

        assertTrue(_unwind(tokenId, LIQUIDITY / 2), "half");
        assertEq(lpm.getPositionLiquidity(tokenId), LIQUIDITY - LIQUIDITY / 2);

        assertTrue(_unwind(tokenId, ALL), "rest");
        _assertFullyUnwound(tokenId, adminBefore, deposited, 2);
    }

    /// @dev The LP donates again before each of the admin's calls.
    function test_unwindPosition_redonationBetweenCalls_succeeds() public {
        (uint256 tokenId, uint256 deposited) = _mintDummyPosition();
        dummy.mint(alice, INT128_MAX);
        _delist();
        _donateDummy(INT128_MAX);
        uint256 adminBefore = permToken.balanceOf(address(this));

        assertTrue(_unwind(tokenId, LIQUIDITY / 2), "half");
        _donateDummy(INT128_MAX - 10);
        assertTrue(_unwind(tokenId, ALL), "rest after re-donation");

        _assertFullyUnwound(tokenId, adminBefore, deposited, 2);
    }

    /// @dev DUMMY donates to the pool again while it is delivered to the LP. A second position keeps the pool
    ///      liquid, so the donation lands and accrues to it.
    function test_unwindPosition_redonationOnDelivery_succeeds() public {
        (uint256 tokenId, uint256 deposited) = _mintDummyPosition();
        uint256 tokenId2 = lpm.nextTokenId();
        vm.prank(alice);
        mint(dummyConfig, LIQUIDITY, alice, ZERO_BYTES);
        _delist();
        dummy.setRedonates(true);
        uint256 adminBefore = permToken.balanceOf(address(this));
        uint256 poolDummyBefore = dummy.balanceOf(address(manager));

        assertTrue(_unwind(tokenId, ALL), "first position");
        assertGt(dummy.balanceOf(address(manager)), poolDummyBefore, "re-donation landed");
        assertTrue(_unwind(tokenId2, ALL), "second position");

        assertEq(_ownerOrZero(tokenId2), address(0), "second NFT burned");
        _assertFullyUnwound(tokenId, adminBefore, 2 * deposited, 2);
    }

    /// @dev The PoolManager reverts every modifyLiquidity on a position whose fees alone exceed int128.max, for
    ///      the LP as well as the admin.
    function test_unwindPosition_feesAloneAboveInt128_reverts() public {
        (uint256 tokenId,) = _mintDummyPosition();
        _allowlistBob();
        _donateDummy(INT128_MAX);
        _donateDummy(1e30);
        _delist();

        (bool ok, bytes memory ret) = _tryUnwind(tokenId, ALL);
        assertFalse(ok, "full");
        assertEq(bytes4(ret), SafeCast.SafeCastOverflow.selector);
        (ok, ret) = _tryUnwind(tokenId, 0);
        assertFalse(ok, "zero");
        assertEq(bytes4(ret), SafeCast.SafeCastOverflow.selector);
        assertFalse(_lpExitTo(tokenId, LIQUIDITY, bob), "LP exit");
    }

    // ---------------------------------------------------------------------------------------------------------
    // Liquidity amount
    // ---------------------------------------------------------------------------------------------------------

    function test_unwindPosition_partial_keepsNftAndLpApproval() public {
        (uint256 tokenId, uint256 deposited) = _mintDummyPosition();
        address operator = makeAddr("OPERATOR");
        vm.prank(alice);
        IERC721(address(lpm)).approve(operator, tokenId);
        _delist();
        uint256 adminBefore = permToken.balanceOf(address(this));

        assertTrue(_unwind(tokenId, LIQUIDITY / 2), "partial unwind");

        assertEq(IERC721(address(lpm)).ownerOf(tokenId), alice);
        assertEq(IERC721(address(lpm)).getApproved(tokenId), operator);
        assertEq(lpm.getPositionLiquidity(tokenId), LIQUIDITY - LIQUIDITY / 2);
        assertApproxEqAbs(permToken.balanceOf(address(this)) - adminBefore, deposited / 2, 1);
    }

    function test_unwindPosition_zeroLiquidity_collectsFeesOnly() public {
        (uint256 tokenId,) = _mintDummyPosition();
        _delist();
        _donateDummy(INT128_MAX);
        uint256 dummyBefore = dummy.balanceOf(alice);
        uint256 adminBefore = permToken.balanceOf(address(this));

        assertTrue(_unwind(tokenId, 0), "collect fees");

        assertGe(dummy.balanceOf(alice) - dummyBefore, INT128_MAX - 1, "fees delivered to the LP");
        assertEq(lpm.getPositionLiquidity(tokenId), LIQUIDITY, "liquidity untouched");
        assertEq(IERC721(address(lpm)).ownerOf(tokenId), alice);
        assertEq(permToken.balanceOf(address(this)), adminBefore);
    }

    /// @dev Zero is not below the liquidity of an empty position, so the call burns it, and only with zero bounds.
    function test_unwindPosition_zeroLiquidity_emptyPosition_burns() public {
        (uint256 tokenId,) = _mintDummyPosition();
        _allowlistBob();
        assertTrue(_lpExitTo(tokenId, LIQUIDITY, bob), "LP empties");
        _delist();

        (bool ok, bytes memory ret) =
            address(lpm).call(abi.encodeWithSelector(_UNWIND_SELECTOR, tokenId, uint256(0), uint128(1), uint128(0), ""));
        assertFalse(ok, "non-zero bound");
        assertEq(bytes4(ret), SlippageCheck.MinimumAmountInsufficient.selector);
        (ok, ret) =
            address(lpm).call(abi.encodeWithSelector(_UNWIND_SELECTOR, tokenId, ALL, uint128(0), uint128(1), ""));
        assertFalse(ok, "non-zero bound, full amount");
        assertEq(bytes4(ret), SlippageCheck.MinimumAmountInsufficient.selector);

        assertTrue(_unwind(tokenId, 0), "zero amount");

        assertEq(_ownerOrZero(tokenId), address(0), "NFT burned");
    }

    // ---------------------------------------------------------------------------------------------------------
    // Principal above int128.max
    // ---------------------------------------------------------------------------------------------------------

    /// @dev Two adds, each under int128.max of DUMMY, leave a principal above it.
    function test_unwindPosition_principalAboveInt128_fullReverts_slicesSucceed() public {
        (uint256 tokenId, uint256 deposited) = _mintStackedPosition(2);
        _delist();
        uint256 adminBefore = permToken.balanceOf(address(this));

        (bool ok, bytes memory ret) = _tryUnwind(tokenId, ALL);
        assertFalse(ok, "full");
        assertEq(bytes4(ret), SafeCast.SafeCastOverflow.selector);

        assertTrue(_unwind(tokenId, STACK_LIQUIDITY), "first slice");
        assertTrue(_unwind(tokenId, ALL), "second slice");
        _assertFullyUnwound(tokenId, adminBefore, deposited, 4);
    }

    /// @dev A principal of five times int128.max of DUMMY, a donation on top, and DUMMY re-donating on delivery.
    function test_unwindPosition_principalAboveInt128_donationAndRedonation_batchedSlicesSucceed() public {
        (uint256 tokenId, uint256 deposited) = _mintStackedPosition(5);
        _delist();
        _donateDummy(INT128_MAX);
        dummy.setRedonates(true);
        uint256 adminBefore = permToken.balanceOf(address(this));

        (bool ok,) = _batchedUnwind(tokenId, _slices(5));
        assertTrue(ok, "five slices");

        _assertFullyUnwound(tokenId, adminBefore, deposited, 10);
    }

    /// @dev An allowlisted swapper sells DUMMY into the pool after the admin sized two slices. The batch reverts
    ///      as a whole and a batch of smaller slices goes through.
    function test_unwindPosition_swapBeforeSizedSlices_smallerSlicesSucceed() public {
        (uint256 tokenId,) = _mintStackedPosition(2);
        _allowlistBob();
        dummy.mint(bob, 1.6e38);
        _approveDummy(bob);
        _delist();
        uint256 adminBefore = permToken.balanceOf(address(this));

        vm.prank(bob);
        swap(dummyKey, true, -int256(1.6e38));

        (bool ok, bytes memory ret) = _batchedUnwind(tokenId, _slices(2));
        assertFalse(ok, "two slices");
        assertEq(bytes4(ret), SafeCast.SafeCastOverflow.selector);
        assertEq(lpm.getPositionLiquidity(tokenId), 2 * STACK_LIQUIDITY, "position untouched");

        uint256[] memory amounts = new uint256[](4);
        amounts[0] = amounts[1] = amounts[2] = STACK_LIQUIDITY / 2;
        amounts[3] = ALL;
        (ok,) = _batchedUnwind(tokenId, amounts);
        assertTrue(ok, "four slices");
        assertEq(_ownerOrZero(tokenId), address(0), "NFT burned");
        assertGt(permToken.balanceOf(address(this)) - adminBefore, 1e19, "admin holds the tokens");
    }

    // ---------------------------------------------------------------------------------------------------------
    // Reentry from DUMMY's transfer between batched slices
    // ---------------------------------------------------------------------------------------------------------

    /// @dev DUMMY is an operator of the LP's NFT and, on each slice's delivery, tries to remove liquidity to an
    ///      accomplice. The first attempt runs while the second slice is still in the position.
    function test_unwindPosition_exitAttemptDuringDelivery_isLockedOut() public {
        (uint256 tokenId, uint256 deposited) = _mintStackedPosition(2);
        _allowlistBob();
        vm.prank(alice);
        IERC721(address(lpm)).setApprovalForAll(address(dummy), true);
        _delist();
        dummy.setAttack(address(lpm), _exitCall(tokenId, STACK_LIQUIDITY, bob), bob, lpm, tokenId);
        uint256 adminBefore = permToken.balanceOf(address(this));
        uint256 bobBefore = permToken.balanceOf(bob);

        (bool ok,) = _batchedUnwind(tokenId, _slices(2));
        assertTrue(ok, "batched slices");

        assertEq(dummy.attackCount(), 2, "one attempt per slice");
        assertEq(dummy.liquidityAtFirstAttack(), STACK_LIQUIDITY, "first attempt ran between the slices");
        assertFalse(dummy.attackOk(), "exit attempt");
        assertEq(dummy.attackRevert(), CONTRACT_LOCKED);
        assertEq(permToken.balanceOf(bob), bobBefore, "accomplice received nothing");
        _assertFullyUnwound(tokenId, adminBefore, deposited, 4);
    }

    /// @dev On each slice's delivery, DUMMY sells itself into the pool, naming an allowlisted accomplice as the
    ///      swapper; landing between the slices, the swap would push the second slice's DUMMY principal above
    ///      int128.max. DUMMY is not an allowed wrapper of the adapter, so the pool hook rejects the swap.
    function test_unwindPosition_swapAttemptDuringDelivery_isRejected() public {
        (uint256 tokenId, uint256 deposited) = _mintStackedPosition(2);
        _allowlistBob();
        _delist();
        dummy.setAttack(address(dummy), abi.encodeCall(HookedDummy.swapIn, (1.6e38)), bob, lpm, tokenId);
        uint256 adminBefore = permToken.balanceOf(address(this));

        (bool ok,) = _batchedUnwind(tokenId, _slices(2));
        assertTrue(ok, "batched slices");

        assertEq(dummy.attackCount(), 2, "one attempt per slice");
        assertEq(dummy.liquidityAtFirstAttack(), STACK_LIQUIDITY, "first attempt ran between the slices");
        assertFalse(dummy.attackOk(), "swap attempt");
        assertEq(dummy.attackRevert(), CustomRevert.WrappedError.selector);
        _assertFullyUnwound(tokenId, adminBefore, deposited, 4);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------

    function _mintDummyPosition() internal returns (uint256 tokenId, uint256 deposited) {
        return _mintDummyPosition(SQRT_PRICE_1_1, -120, 120, LIQUIDITY);
    }

    function _mintDummyPosition(uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper, uint256 liquidity)
        internal
        returns (uint256 tokenId, uint256 deposited)
    {
        _setDeliveryGasLimit(DELIVERY_GAS_LIMIT);
        permToken = MockPermissionedToken(Currency.unwrap(currency0));
        do {
            dummy = new HookedDummy(manager, address(permissionsAdapter0), permissionedHooks, alice);
        } while (address(dummy) > address(permissionsAdapter0));
        dummy.mint(alice, type(uint128).max);

        dummyKey = PoolKey({
            currency0: Currency.wrap(address(dummy)),
            currency1: Currency.wrap(address(permissionsAdapter0)),
            fee: 3000,
            tickSpacing: 60,
            hooks: permissionedHooks
        });
        dummyConfig = PositionConfig({poolKey: dummyKey, tickLower: tickLower, tickUpper: tickUpper});
        manager.initialize(dummyKey, sqrtPriceX96);
        _approveDummy(alice);

        uint256 balanceBefore = permToken.balanceOf(alice);
        tokenId = lpm.nextTokenId();
        vm.prank(alice);
        mint(dummyConfig, liquidity, alice, ZERO_BYTES);
        deposited = balanceBefore - permToken.balanceOf(alice);
    }

    /// @dev one full-range position built from `adds` adds of STACK_LIQUIDITY at a price of 1e-18
    function _mintStackedPosition(uint256 adds) internal returns (uint256 tokenId, uint256 deposited) {
        uint256 perAdd;
        (tokenId, perAdd) = _mintDummyPosition(SQRT_PRICE_1E_NEG18, FULL_RANGE_LOWER, FULL_RANGE_UPPER, STACK_LIQUIDITY);
        dummy.mint(alice, 4 * INT128_MAX);
        permToken.mint(alice, adds * perAdd);
        for (uint256 i = 1; i < adds; i++) {
            vm.prank(alice);
            increaseLiquidity(tokenId, dummyConfig, STACK_LIQUIDITY, ZERO_BYTES);
        }
        deposited = adds * perAdd;
    }

    /// @dev swaps the position manager's code for a build with `limit` as its delivery gas limit; storage stays
    function _setDeliveryGasLimit(uint256 limit) internal {
        IPositionManager rebuilt = Deploy.permissionedPositionManager(
            address(manager),
            address(permit2),
            100_000,
            address(proxyAsImplementation),
            address(_WETH9),
            address(permissionsAdapterFactory),
            limit,
            abi.encode(bytes32("delivery-gas-limit"))
        );
        vm.etch(address(lpm), address(rebuilt).code);
    }

    function _approveDummy(address who) internal {
        vm.startPrank(who);
        dummy.approve(address(permit2), type(uint256).max);
        permit2.approve(address(dummy), address(lpm), type(uint160).max, type(uint48).max);
        permit2.approve(address(dummy), address(permissionedSwapRouter), type(uint160).max, type(uint48).max);
        dummy.approve(address(donateRouter), type(uint256).max);
        vm.stopPrank();
    }

    /// @dev the issuer de-lists alice: no pool permissions, and the token no longer accepts her as a recipient
    function _delist() internal {
        permToken.setAllowlist(alice, PermissionFlags.NONE);
        permToken.setTokenAllowlist(alice, false);
    }

    function _allowlistBob() internal {
        permToken.setAllowlist(bob, PermissionFlags.ALL_ALLOWED);
    }

    function _donateDummy(uint256 amount) internal {
        vm.prank(alice);
        donateRouter.donate(dummyKey, amount, 0, ZERO_BYTES);
    }

    function _unwindCall(uint256 tokenId, uint256 liquidity) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(_UNWIND_SELECTOR, tokenId, liquidity, uint128(0), uint128(0), bytes(""));
    }

    function _tryUnwind(uint256 tokenId, uint256 liquidity) internal returns (bool ok, bytes memory ret) {
        (ok, ret) = address(lpm).call(_unwindCall(tokenId, liquidity));
    }

    function _unwind(uint256 tokenId, uint256 liquidity) internal returns (bool ok) {
        (ok,) = _tryUnwind(tokenId, liquidity);
    }

    /// @dev one unwindPosition call per amount, in a single multicall
    function _batchedUnwind(uint256 tokenId, uint256[] memory amounts) internal returns (bool ok, bytes memory ret) {
        bytes[] memory calls = new bytes[](amounts.length);
        for (uint256 i = 0; i < amounts.length; i++) {
            calls[i] = _unwindCall(tokenId, amounts[i]);
        }
        (ok, ret) = address(lpm).call(abi.encodeWithSignature("multicall(bytes[])", calls));
    }

    /// @dev `count` slices of a stacked position: STACK_LIQUIDITY each, the last one taking what remains
    function _slices(uint256 count) internal pure returns (uint256[] memory amounts) {
        amounts = new uint256[](count);
        for (uint256 i = 0; i < count - 1; i++) {
            amounts[i] = STACK_LIQUIDITY;
        }
        amounts[count - 1] = ALL;
    }

    /// @dev calldata that removes `liquidity` from `tokenId` and sends both currencies to `to`
    function _exitCall(uint256 tokenId, uint256 liquidity, address to) internal view returns (bytes memory) {
        Plan memory plan = Planner.init();
        plan = plan.add(Actions.DECREASE_LIQUIDITY, abi.encode(tokenId, liquidity, uint128(0), uint128(0), ZERO_BYTES));
        bytes memory calls = plan.finalizeModifyLiquidityWithTakePair(dummyKey, to);
        return abi.encodeWithSelector(lpm.modifyLiquidities.selector, calls, _deadline);
    }

    function _lpExitTo(uint256 tokenId, uint256 liquidity, address to) internal returns (bool ok) {
        vm.prank(alice);
        (ok,) = address(lpm).call(_exitCall(tokenId, liquidity, to));
    }

    function _ownerOrZero(uint256 tokenId) internal view returns (address owner) {
        try IERC721(address(lpm)).ownerOf(tokenId) returns (address o) {
            owner = o;
        } catch {}
    }

    function _assertFullyUnwound(uint256 tokenId, uint256 adminBefore, uint256 expected, uint256 tolerance)
        internal
        view
    {
        assertEq(_ownerOrZero(tokenId), address(0), "NFT burned");
        assertApproxEqAbs(permToken.balanceOf(address(this)) - adminBefore, expected, tolerance, "admin holds tokens");
    }
}
