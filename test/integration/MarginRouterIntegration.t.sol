// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {RoutingTestHelpers} from "../shared/RoutingTestHelpers.sol";
import {MarginRouteHelpers} from "../shared/MarginRouteHelpers.sol";
import {DeployPermit2} from "permit2/test/utils/DeployPermit2.sol";
import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IWETH9} from "../../src/interfaces/external/IWETH9.sol";
import {IMarginRouter} from "../../src/interfaces/IMarginRouter.sol";
import {ILendingAdapter} from "../../src/interfaces/ILendingAdapter.sol";
import {MarginAccount} from "../../src/MarginAccount.sol";
import {MarginAccountFactory} from "../../src/MarginAccountFactory.sol";
import {Market} from "../../src/types/Market.sol";
import {Ltv, toLtv} from "../../src/types/Ltv.sol";
import {PositionData} from "../../src/types/PositionData.sol";
import {MockLendingAdapter} from "../mocks/MockLendingAdapter.sol";
import {MockLendingProtocol} from "../mocks/MockLendingProtocol.sol";

/// @notice End-to-end integration of the leverage flows against a real local PoolManager and pool,
///         with a mock lending protocol standing in for Morpho. Validates that the flash-style plan
///         assembly nets to zero and produces the expected position.
contract MarginRouterIntegrationTest is RoutingTestHelpers, MarginRouteHelpers, DeployPermit2 {
    IMarginRouter internal marginRouter;
    address internal ur;
    MockLendingAdapter internal adapter;
    MockLendingProtocol internal protocol;
    Market internal market;
    PoolKey internal poolKey;

    Currency internal collateral;
    Currency internal debt;

    /// @dev Mirrors the non-indexed data of `PositionIncreased` for single-variable log decoding.
    struct OpenedData {
        address collateral;
        address debt;
        bytes marketData;
        uint256 equity;
        uint256 collateralBought;
        uint256 debtDrawn;
        uint256 collateralTotal;
        uint256 debtTotal;
        uint256 currentLtv;
        uint256 maxLtv;
        uint256 healthFactorWad;
    }

    function setUp() public {
        setupRouterCurrenciesAndPoolsWithLiquidity();

        collateral = currency0;
        debt = currency1;
        poolKey = key0; // (currency0, currency1) pool with deep 1:1 liquidity
        market = Market({collateral: collateral, debt: debt, data: ""});

        protocol = new MockLendingProtocol(IERC20(Currency.unwrap(collateral)), IERC20(Currency.unwrap(debt)));
        adapter = new MockLendingAdapter(address(protocol));
        adapter.setSupported(market, true);

        address permit2 = deployPermit2();
        address impl = address(new MarginAccount());
        // route position swaps through a Universal Router bound to the local PoolManager
        ur = deployUniversalRouter(address(manager), permit2, address(0xbeef));
        marginRouter =
            IMarginRouter(deployMarginRouter(manager, IAllowanceTransfer(permit2), IWETH9(address(0xbeef)), impl));

        // fund the lending protocol with debt to lend out
        MockERC20(Currency.unwrap(debt)).transfer(address(protocol), 1_000_000 ether);
    }

    function _open(uint256 equity, uint128 buy) internal returns (address account) {
        account = marginRouter.accountOf(address(this), 0);
        // provide equity directly to the account; equity=0 in params avoids the permit2 pull
        MockERC20(Currency.unwrap(collateral)).transfer(account, equity);
        (bytes memory cmds, bytes[] memory ins) = buildV4ExactOutRoute(poolKey, debt, collateral, buy, 5 ether, account);
        marginRouter.increasePosition(
            IMarginRouter.IncreaseParams({
                adapter: adapter,
                market: market,
                equity: 0,
                collateralToBuy: buy,
                maxDebtIn: 5 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                maxLtvAfter: Ltv.wrap(0),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
    }

    function test_openLong_buildsLeveragedPosition() public {
        address account = _open(1 ether, 2 ether);
        vm.snapshotGasLastCall("MarginRouter_openLong");

        assertEq(protocol.collateralOf(account), 3 ether, "collateral = equity + bought");
        uint256 owed = protocol.debtOf(account);
        assertGt(owed, 0, "debt drawn");
        assertLe(owed, 5 ether, "debt within slippage bound");

        // nothing left loose in the account or the router
        assertEq(IERC20(Currency.unwrap(collateral)).balanceOf(account), 0, "account holds no loose collateral");
        assertEq(IERC20(Currency.unwrap(debt)).balanceOf(account), 0, "account holds no loose debt");
        assertEq(IERC20(Currency.unwrap(collateral)).balanceOf(address(marginRouter)), 0, "router holds no collateral");
        assertEq(IERC20(Currency.unwrap(debt)).balanceOf(address(marginRouter)), 0, "router holds no debt");
    }

    /// @dev M-03 regression: a pre-existing account balance must not mask a routed-swap short fill.
    ///      The fill check enforces the swap DELTA (threshold = pre-unlock balance + collateralToBuy),
    ///      so a route delivering less than collateralToBuy reverts even though the idle balance would
    ///      cover the old absolute threshold. Before the fix this opened a position on a short fill.
    function test_increase_shortFillRevertsDespitePreexistingBalance() public {
        address account = marginRouter.accountOf(address(this), 0);
        uint128 buy = 1 ether; // ask the route to deliver 1 WETH
        uint128 shortfall = 0.3 ether; // but build a route that delivers only 0.7 WETH
        uint256 preseed = 1 ether + shortfall; // equity + an idle balance that could mask the shortfall
        MockERC20(Currency.unwrap(collateral)).transfer(account, preseed);

        // route buys only (buy - shortfall) collateral exact-output, delivered to the account
        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, debt, collateral, buy - shortfall, 5 ether, account);

        // held at assert time = preseed + (buy - shortfall); required = preseed + buy
        vm.expectRevert(
            abi.encodeWithSelector(IMarginRouter.IncompleteFill.selector, preseed + buy, preseed + buy - shortfall)
        );
        marginRouter.increasePosition(
            IMarginRouter.IncreaseParams({
                adapter: adapter,
                market: market,
                equity: 0,
                collateralToBuy: buy,
                maxDebtIn: 5 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                maxLtvAfter: Ltv.wrap(0),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
    }

    /// @dev M-03: the fix reverts SHORT fills, not idle balance per se. A fully-delivering route still
    ///      opens even when the account holds an idle donation (which OPEN_DELTA then supplies too).
    function test_increase_succeedsWithIdleBalanceWhenRouteDeliversFully() public {
        address account = marginRouter.accountOf(address(this), 0);
        uint256 equity = 1 ether;
        uint256 donation = 0.5 ether;
        MockERC20(Currency.unwrap(collateral)).transfer(account, equity + donation);

        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, debt, collateral, 1 ether, 5 ether, account);
        marginRouter.increasePosition(
            IMarginRouter.IncreaseParams({
                adapter: adapter,
                market: market,
                equity: 0,
                collateralToBuy: 1 ether,
                maxDebtIn: 5 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                maxLtvAfter: Ltv.wrap(0),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
        // equity + idle donation + bought collateral are all supplied (OPEN_DELTA supplies the balance)
        assertEq(protocol.collateralOf(account), equity + donation + 1 ether, "full delivery + idle balance supplied");
    }

    /// @dev M-03: the same swap-delta guarantee applies on a partial decrease. A pre-existing debt-token
    ///      balance must not mask a route that buys back less debt than requested.
    function test_partialDecrease_shortFillRevertsDespitePreexistingBalance() public {
        address account = _open(1 ether, 2 ether);

        uint256 repay = 0.5 ether; // ask the route to buy back 0.5 of the debt token
        uint256 shortfall = 0.2 ether; // but build a route delivering only 0.3
        uint256 donation = 0.3 ether; // idle debt-token balance that could mask the shortfall
        MockERC20(Currency.unwrap(debt)).transfer(account, donation);

        // decrease route sells collateral to buy (repay - shortfall) of the debt, delivered to the account
        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, collateral, debt, uint128(repay - shortfall), 5 ether, account);

        vm.expectRevert(
            abi.encodeWithSelector(
                IMarginRouter.IncompleteFill.selector, donation + repay, donation + repay - shortfall
            )
        );
        marginRouter.decreasePosition(
            IMarginRouter.DecreaseParams({
                adapter: adapter,
                market: market,
                debtToRepay: repay,
                maxCollateralIn: 5 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                maxLtvAfter: toLtv(0.9e18),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
    }

    /// @dev L-08: ROUTE_SWAP must not leave a spendable Permit2 allowance to the caller-supplied
    ///      Universal Router after the swap. The increase routes the debt token through the UR, so its
    ///      router->UR allowance for that token must be zero once the open completes.
    function test_routeSwap_clearsPermit2AllowanceToUniversalRouter() public {
        _open(1 ether, 2 ether);
        IAllowanceTransfer permit2 = IAllowanceTransfer(0x000000000022D473030F116dDEE9F6B43aC78BA3);
        // amount is the security-relevant field: zero means nothing is spendable (Permit2 stores a
        // zero-expiration approve as block.timestamp per its "lasts the block" rule, so expiration is
        // not asserted).
        (uint160 amount,,) = permit2.allowance(address(marginRouter), Currency.unwrap(debt), ur);
        assertEq(amount, 0, "no spendable Permit2 allowance to the UR after the swap");
    }

    /// @dev L-05: a completed mutation must not be rolled back by a reverting event-only read. A
    ///      risk-reducing addCollateral top-up still applies when describePosition (an oracle read)
    ///      reverts; the router skips the best-effort events instead of reverting.
    function test_addCollateral_survivesDescribePositionRevert() public {
        address account = _open(1 ether, 2 ether);
        uint256 collBefore = protocol.collateralOf(account);

        IAllowanceTransfer permit2 = IAllowanceTransfer(0x000000000022D473030F116dDEE9F6B43aC78BA3);
        MockERC20(Currency.unwrap(collateral)).approve(address(permit2), type(uint256).max);
        permit2.approve(Currency.unwrap(collateral), address(marginRouter), type(uint160).max, type(uint48).max);

        adapter.setDescribeReverts(true); // simulate venue oracle downtime

        vm.recordLogs();
        marginRouter.addCollateral(
            IMarginRouter.AddCollateralParams({
                adapter: adapter, market: market, amount: 0.5 ether, subId: 0, deadline: block.timestamp + 1
            })
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(protocol.collateralOf(account), collBefore + 0.5 ether, "top-up applied despite oracle revert");
        // the read failed, so the best-effort events are skipped (not a revert)
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(marginRouter)) continue;
            assertTrue(
                logs[i].topics[0] != IMarginRouter.PositionUpdated.selector
                    && logs[i].topics[0] != IMarginRouter.CollateralAdded.selector,
                "no position event emitted when the read reverts"
            );
        }
    }

    /// @dev L-05: an increase likewise completes when the post-unlock describePosition read reverts;
    ///      the rich PositionIncreased is skipped, the position is still built.
    function test_increase_survivesDescribePositionRevert() public {
        address account = marginRouter.accountOf(address(this), 0);
        MockERC20(Currency.unwrap(collateral)).transfer(account, 1 ether);
        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, debt, collateral, 1 ether, 5 ether, account);

        adapter.setDescribeReverts(true);
        marginRouter.increasePosition(
            IMarginRouter.IncreaseParams({
                adapter: adapter,
                market: market,
                equity: 0,
                collateralToBuy: 1 ether,
                maxDebtIn: 5 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                maxLtvAfter: Ltv.wrap(0),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
        assertEq(protocol.collateralOf(account), 2 ether, "increase built despite the event read reverting");
    }

    /// @dev The try/catch on the event read guards the describePosition CALL, not the success block:
    ///      the increase event computes `position.debtAmount - debtBefore` from two reads taken at
    ///      different times. If the account's debt shrank across the operation (venues accept
    ///      permissionless onBehalf repays, so one can land mid-transaction from code in the route
    ///      path), the delta must saturate to zero rather than panic and roll back the completed
    ///      supply and borrow.
    function test_increase_survivesDebtShrinkingAcrossOperation() public {
        address account = _open(1 ether, 1 ether);
        (, uint256 debtBefore) = adapter.positionOf(account, market);
        assertGt(debtBefore, 0, "position carries debt");

        // stage the post-mutation read to report LESS debt than before the increase, as if an
        // external repay landed inside the transaction
        vm.mockCall(
            address(adapter),
            abi.encodeWithSelector(ILendingAdapter.describePosition.selector),
            abi.encode(
                PositionData({
                    collateralAmount: 3 ether,
                    debtAmount: 0,
                    maxLtv: toLtv(0.86e18),
                    currentLtv: Ltv.wrap(0),
                    healthFactorWad: type(uint256).max
                })
            )
        );

        MockERC20(Currency.unwrap(collateral)).transfer(account, 1 ether);
        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, debt, collateral, 1 ether, 5 ether, account);
        marginRouter.increasePosition(
            IMarginRouter.IncreaseParams({
                adapter: adapter,
                market: market,
                equity: 0,
                collateralToBuy: 1 ether,
                maxDebtIn: 5 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                maxLtvAfter: Ltv.wrap(0),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
        vm.clearMockedCalls();

        assertEq(protocol.collateralOf(account), 4 ether, "increase completed despite the shrunken debt read");
    }

    /// @dev Same class on the partial decrease: its event computes
    ///      `collateralBefore - position.collateralAmount`. If the account's collateral grew across
    ///      the operation (a permissionless onBehalf supply landing mid-transaction), the delta must
    ///      saturate to zero rather than panic and roll back the completed repay and withdraw.
    function test_partialDecrease_survivesCollateralGrowingAcrossOperation() public {
        address account = _open(1 ether, 2 ether);
        (, uint256 curDebt) = adapter.positionOf(account, market);
        uint256 repay = curDebt / 2;

        // stage the post-mutation read to report MORE collateral than before the decrease, as if an
        // external supply landed inside the transaction
        vm.mockCall(
            address(adapter),
            abi.encodeWithSelector(ILendingAdapter.describePosition.selector),
            abi.encode(
                PositionData({
                    collateralAmount: 100 ether,
                    debtAmount: curDebt - repay,
                    maxLtv: toLtv(0.86e18),
                    currentLtv: toLtv(0.1e18),
                    healthFactorWad: 8.6e18
                })
            )
        );

        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, collateral, debt, uint128(repay), 5 ether, account);
        marginRouter.decreasePosition(
            IMarginRouter.DecreaseParams({
                adapter: adapter,
                market: market,
                debtToRepay: repay,
                maxCollateralIn: 5 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                maxLtvAfter: toLtv(0.9e18),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
        vm.clearMockedCalls();

        (, uint256 debtAfter) = adapter.positionOf(account, market);
        assertEq(debtAfter, curDebt - repay, "partial decrease completed despite the grown collateral read");
    }

    /// @dev The debt-free guard on the partial decrease is a pre-unlock read, which cannot see a
    ///      repay landing inside the unlock (venues accept permissionless onBehalf repays, so
    ///      route-path code can retire the debt mid-transaction). The repay leg then encodes the
    ///      zero-debt no-op and the bought debt tokens would strand while the event reported a repay
    ///      that never happened. The partial branch must gate on the MEASURED repay and revert.
    function test_partialDecrease_revertsWhenRepayNoOpsMidUnlock() public {
        address account = _open(1 ether, 2 ether);
        (, uint256 curDebt) = adapter.positionOf(account, market);
        uint256 repay = curDebt / 2;

        // the position reads indebted before the unlock (passing the pre-read guard), but the repay
        // leg no-ops as if the debt had been cleared inside the transaction; with the debt gone the
        // health check passes trivially, so it is mocked low to match that state and the measured
        // repay gate must be what catches the no-op
        adapter.setRepayNoOp(true);
        vm.mockCall(
            address(adapter), abi.encodeWithSelector(ILendingAdapter.currentLtvWad.selector), abi.encode(Ltv.wrap(0))
        );

        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, collateral, debt, uint128(repay), 5 ether, account);
        vm.expectRevert(IMarginRouter.NoDebtToRepay.selector);
        marginRouter.decreasePosition(
            IMarginRouter.DecreaseParams({
                adapter: adapter,
                market: market,
                debtToRepay: repay,
                maxCollateralIn: 5 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                maxLtvAfter: toLtv(0.9e18),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
    }

    function test_openLong_revertsWhenResultingLtvExceedsBound() public {
        // fund equity directly, then open with a health bound below the mock's reported LTV (0.86)
        address account = marginRouter.accountOf(address(this), 0);
        MockERC20(Currency.unwrap(collateral)).transfer(account, 1 ether);
        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, debt, collateral, 2 ether, 5 ether, account);
        vm.expectRevert(IMarginRouter.PositionUnhealthy.selector);
        marginRouter.increasePosition(
            IMarginRouter.IncreaseParams({
                adapter: adapter,
                market: market,
                equity: 0,
                collateralToBuy: 2 ether,
                maxDebtIn: 5 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                maxLtvAfter: toLtv(0.5e18),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
    }

    function test_openLong_passesWhenLtvBoundSatisfied() public {
        // a bound at or above the reported LTV lets the open through (the check is a strict `>`)
        address account = marginRouter.accountOf(address(this), 0);
        MockERC20(Currency.unwrap(collateral)).transfer(account, 1 ether);
        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, debt, collateral, 2 ether, 5 ether, account);
        marginRouter.increasePosition(
            IMarginRouter.IncreaseParams({
                adapter: adapter,
                market: market,
                equity: 0,
                collateralToBuy: 2 ether,
                maxDebtIn: 5 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                maxLtvAfter: toLtv(0.86e18),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
        assertEq(protocol.collateralOf(account), 3 ether, "open succeeded within the health bound");
    }

    function test_closeLong_repaysAndReturnsResidual() public {
        address account = _open(1 ether, 2 ether);

        uint256 callerCollateralBefore = IERC20(Currency.unwrap(collateral)).balanceOf(address(this));

        (, uint256 curDebt) = adapter.positionOf(account, market);
        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, collateral, debt, uint128(curDebt), 5 ether, account);
        marginRouter.decreasePosition(
            IMarginRouter.DecreaseParams({
                debtToRepay: type(uint256).max,
                maxLtvAfter: Ltv.wrap(0),
                adapter: adapter,
                market: market,
                maxCollateralIn: 5 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
        vm.snapshotGasLastCall("MarginRouter_closeLong");

        assertEq(protocol.debtOf(account), 0, "debt fully repaid");
        assertEq(protocol.collateralOf(account), 0, "collateral fully withdrawn");
        assertGt(
            IERC20(Currency.unwrap(collateral)).balanceOf(address(this)),
            callerCollateralBefore,
            "residual collateral returned to caller"
        );
        assertEq(IERC20(Currency.unwrap(collateral)).balanceOf(address(marginRouter)), 0, "router holds no collateral");
        assertEq(IERC20(Currency.unwrap(debt)).balanceOf(address(marginRouter)), 0, "router holds no debt");
    }

    /// @dev addCollateral supplies directly (no unlock), so no action handler fires the snapshot;
    ///      the entry point must emit PositionUpdated inline with the full pair, or snapshot-only
    ///      indexers go stale on collateral top-ups and cannot attribute the supply to a market.
    function test_addCollateral_emitsPositionUpdatedSnapshot() public {
        address account = _open(1 ether, 2 ether);
        uint256 debtBefore = protocol.debtOf(account);

        // canonical Permit2 (DeployPermit2 etches it at the canonical address)
        IAllowanceTransfer permit2 = IAllowanceTransfer(0x000000000022D473030F116dDEE9F6B43aC78BA3);
        MockERC20(Currency.unwrap(collateral)).approve(address(permit2), type(uint256).max);
        permit2.approve(Currency.unwrap(collateral), address(marginRouter), type(uint160).max, type(uint48).max);

        vm.recordLogs();
        marginRouter.addCollateral(
            IMarginRouter.AddCollateralParams({
                adapter: adapter, market: market, amount: 0.5 ether, subId: 0, deadline: block.timestamp + 1
            })
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 snapshotIndex = type(uint256).max;
        uint256 curatedIndex = type(uint256).max;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(marginRouter)) continue;
            if (logs[i].topics[0] == IMarginRouter.PositionUpdated.selector) {
                assertEq(snapshotIndex, type(uint256).max, "exactly one snapshot");
                snapshotIndex = i;
                assertEq(address(uint160(uint256(logs[i].topics[1]))), address(this), "owner topic");
                assertEq(address(uint160(uint256(logs[i].topics[2]))), account, "account topic");
                (address c, address d, bytes memory marketData, uint256 collateralTotal, uint256 debtTotal,,,) =
                    abi.decode(logs[i].data, (address, address, bytes, uint256, uint256, uint256, uint256, uint256));
                assertEq(c, Currency.unwrap(collateral), "snapshot carries the collateral currency");
                assertEq(d, Currency.unwrap(debt), "snapshot carries the debt currency");
                assertEq(marketData, market.data, "snapshot carries the market data");
                assertEq(collateralTotal, 3.5 ether, "collateralTotal reflects the top-up");
                assertEq(debtTotal, debtBefore, "debt untouched by the top-up");
            } else if (logs[i].topics[0] == IMarginRouter.CollateralAdded.selector) {
                curatedIndex = i;
            }
        }
        assertTrue(snapshotIndex != type(uint256).max, "PositionUpdated emitted");
        assertTrue(curatedIndex != type(uint256).max, "CollateralAdded emitted");
        assertLt(snapshotIndex, curatedIndex, "snapshot precedes the curated event, as on the unlock paths");
    }

    function test_close_zeroDebt_returnsCollateral() public {
        address account = _open(1 ether, 2 ether);
        // the position holds collateral supplied during the open
        assertEq(protocol.collateralOf(account), 3 ether, "collateral supplied");

        // simulate the debt being cleared out of band (e.g. repaid directly or fully liquidated),
        // leaving collateral but no debt
        protocol.setDebt(account, 0);

        uint256 callerBefore = IERC20(Currency.unwrap(collateral)).balanceOf(address(this));

        // a zero-debt close takes the swap-free path: collateral is withdrawn straight to the caller
        // zero-debt full close takes the swap-free path and ignores the route
        marginRouter.decreasePosition(
            IMarginRouter.DecreaseParams({
                debtToRepay: type(uint256).max,
                maxLtvAfter: Ltv.wrap(0),
                adapter: adapter,
                market: market,
                maxCollateralIn: 0, // no swap, so no slippage bound is required
                universalRouter: ur,
                routeCommands: "",
                routeInputs: new bytes[](0),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );

        assertEq(
            IERC20(Currency.unwrap(collateral)).balanceOf(address(this)) - callerBefore,
            3 ether,
            "collateral returned to caller"
        );
        assertEq(protocol.collateralOf(account), 0, "collateral fully withdrawn");
        assertEq(protocol.debtOf(account), 0, "position empty");
        assertEq(IERC20(Currency.unwrap(collateral)).balanceOf(address(marginRouter)), 0, "router holds no collateral");
    }

    /// @dev A partial decrease that repays less than it bought (a buffer for accruing interest, or debt
    ///      that fell before it ran) leaves debt tokens in the account. The debt-free close that follows
    ///      sweeps them to the caller, as the swap close does, instead of stranding them.
    function test_close_zeroDebt_sweepsLeftoverDebtTokens() public {
        address account = _open(1 ether, 2 ether);
        protocol.setDebt(account, 0);
        uint256 leftover = 0.25 ether;
        MockERC20(Currency.unwrap(debt)).transfer(account, leftover);
        uint256 callerDebtBefore = IERC20(Currency.unwrap(debt)).balanceOf(address(this));

        _closeZeroDebt();

        assertEq(IERC20(Currency.unwrap(debt)).balanceOf(account), 0, "account keeps no debt tokens");
        assertEq(
            IERC20(Currency.unwrap(debt)).balanceOf(address(this)) - callerDebtBefore,
            leftover,
            "leftover debt tokens returned to the caller"
        );
    }

    /// @dev `decreasePosition` and `createAccount` ignore `msg.value` but are payable, so they can share a
    ///      `multicall` batch with a native-funded call (every element sees the batch's value).
    function test_multicall_withValue_acceptsCreateAccountAndDecrease() public {
        address account = _open(1 ether, 2 ether);
        protocol.setDebt(account, 0);
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(IMarginRouter.createAccount, (address(this), 1));
        calls[1] = abi.encodeCall(
            IMarginRouter.decreasePosition,
            (IMarginRouter.DecreaseParams({
                    debtToRepay: type(uint256).max,
                    maxLtvAfter: Ltv.wrap(0),
                    adapter: adapter,
                    market: market,
                    maxCollateralIn: 0,
                    universalRouter: ur,
                    routeCommands: "",
                    routeInputs: new bytes[](0),
                    subId: 0,
                    deadline: block.timestamp + 1
                }))
        );
        marginRouter.multicall{value: 1 wei}(calls);
        assertGt(marginRouter.accountOf(address(this), 1).code.length, 0, "sub-account 1 deployed");
        assertEq(protocol.collateralOf(account), 0, "position closed");
    }

    function _closeZeroDebt() internal {
        marginRouter.decreasePosition(
            IMarginRouter.DecreaseParams({
                debtToRepay: type(uint256).max,
                maxLtvAfter: Ltv.wrap(0),
                adapter: adapter,
                market: market,
                maxCollateralIn: 0,
                universalRouter: ur,
                routeCommands: "",
                routeInputs: new bytes[](0),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
    }

    /// @dev Collateral supplied on the venue for the predicted address before the account exists leaves
    ///      a debt-free position with nothing deployed to withdraw it. The close deploys the account
    ///      (emitting `AccountCreated`) and returns the collateral.
    function test_close_zeroDebt_deploysPreFundedUndeployedAccount() public {
        address account = marginRouter.accountOf(address(this), 0);
        assertEq(account.code.length, 0, "account not deployed yet");

        MockERC20(Currency.unwrap(collateral)).approve(address(protocol), 3 ether);
        protocol.supplyCollateral(account, 3 ether);
        uint256 callerBefore = IERC20(Currency.unwrap(collateral)).balanceOf(address(this));

        vm.expectEmit(true, true, false, true, address(marginRouter));
        emit MarginAccountFactory.AccountCreated(address(this), account, 0);
        _closeZeroDebt();

        assertGt(account.code.length, 0, "account deployed by the close");
        assertEq(
            IERC20(Currency.unwrap(collateral)).balanceOf(address(this)) - callerBefore,
            3 ether,
            "collateral returned to caller"
        );
        assertEq(protocol.collateralOf(account), 0, "collateral fully withdrawn");
    }

    /// @dev An empty position needs no account, so the zero-debt close leaves it undeployed.
    function test_close_zeroDebt_emptyUndeployedAccount_staysUndeployed() public {
        address account = marginRouter.accountOf(address(this), 0);

        vm.recordLogs();
        _closeZeroDebt();

        assertEq(account.code.length, 0, "empty account is not deployed");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            assertTrue(logs[i].topics[0] != MarginAccountFactory.AccountCreated.selector, "no AccountCreated");
        }
    }

    /// @dev The zero-debt full close bypasses the unlock interpreter, so the entry point must emit
    ///      the terminal PositionUpdated itself; without it a snapshot-only indexer never sees the
    ///      position close.
    function test_close_zeroDebt_emitsTerminalPositionUpdatedSnapshot() public {
        address account = _open(1 ether, 2 ether);
        protocol.setDebt(account, 0);

        vm.recordLogs();
        marginRouter.decreasePosition(
            IMarginRouter.DecreaseParams({
                debtToRepay: type(uint256).max,
                maxLtvAfter: Ltv.wrap(0),
                adapter: adapter,
                market: market,
                maxCollateralIn: 0,
                universalRouter: ur,
                routeCommands: "",
                routeInputs: new bytes[](0),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 count;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(marginRouter)) continue;
            if (logs[i].topics[0] != IMarginRouter.PositionUpdated.selector) continue;
            count++;
            assertEq(address(uint160(uint256(logs[i].topics[1]))), address(this), "owner topic");
            assertEq(address(uint160(uint256(logs[i].topics[2]))), account, "account topic");
            (
                address c,
                address d,
                bytes memory marketData,
                uint256 collateralTotal,
                uint256 debtTotal,
                uint256 currentLtv,,
                uint256 hf
            ) = abi.decode(logs[i].data, (address, address, bytes, uint256, uint256, uint256, uint256, uint256));
            assertEq(c, Currency.unwrap(collateral), "collateral currency");
            assertEq(d, Currency.unwrap(debt), "debt currency");
            assertEq(marketData, market.data, "terminal snapshot carries the market data");
            assertEq(collateralTotal, 0, "terminal snapshot: no collateral");
            assertEq(debtTotal, 0, "terminal snapshot: no debt");
            assertEq(currentLtv, 0, "terminal snapshot: zero LTV");
            assertEq(hf, type(uint256).max, "terminal snapshot: debt-free health factor");
        }
        assertEq(count, 1, "exactly one terminal snapshot");
    }

    /// @dev An underwater close whose route spends more collateral than the position releases would pay
    ///      the difference from a balance the router already held. The decrease reverts with a named
    ///      error instead of an arithmetic panic.
    function test_closeLong_routeOverspendingPosition_revertsCollateralBelowSnapshot() public {
        address account = _open(1 ether, 2 ether);
        // the router holds someone else's collateral, and the debt now exceeds the 3 ether collateral
        MockERC20(Currency.unwrap(collateral)).transfer(address(marginRouter), 2 ether);
        protocol.setDebt(account, 3.5 ether);

        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, collateral, debt, 3.5 ether, 5 ether, account);
        vm.expectPartialRevert(IMarginRouter.CollateralBelowSnapshot.selector);
        marginRouter.decreasePosition(
            IMarginRouter.DecreaseParams({
                debtToRepay: type(uint256).max,
                maxLtvAfter: Ltv.wrap(0),
                adapter: adapter,
                market: market,
                maxCollateralIn: 5 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
    }

    function test_closeLong_doesNotSweepDonatedBalance() public {
        address account = _open(1 ether, 2 ether);

        // a stray balance lands on the router (e.g. a donation or dust from another flow)
        uint256 donation = 0.5 ether;
        MockERC20(Currency.unwrap(collateral)).transfer(address(marginRouter), donation);

        uint256 callerBefore = IERC20(Currency.unwrap(collateral)).balanceOf(address(this));

        (, uint256 curDebt) = adapter.positionOf(account, market);
        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, collateral, debt, uint128(curDebt), 5 ether, account);
        marginRouter.decreasePosition(
            IMarginRouter.DecreaseParams({
                debtToRepay: type(uint256).max,
                maxLtvAfter: Ltv.wrap(0),
                adapter: adapter,
                market: market,
                maxCollateralIn: 5 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                subId: 0,
                deadline: block.timestamp + 1
            })
        );

        // the caller receives only their own realized residual; the donation stays in the router.
        // this is a property of the curated close (it measures its own collateral delta and forwards
        // exactly that), NOT a global router invariant: an `execute` plan can SWEEP a router balance,
        // and any residual left by a plan is claimable by the next caller (see MarginRouterExecute).
        uint256 callerGain = IERC20(Currency.unwrap(collateral)).balanceOf(address(this)) - callerBefore;
        assertGt(callerGain, 0, "caller receives their own residual");
        assertEq(
            IERC20(Currency.unwrap(collateral)).balanceOf(address(marginRouter)),
            donation,
            "donated balance is left in the router by the curated close, not swept to the caller"
        );
        assertEq(protocol.debtOf(account), 0, "debt fully repaid");
        assertEq(protocol.collateralOf(account), 0, "collateral fully withdrawn");
    }

    function test_openLong_emitsPositionIncreased() public {
        address account = marginRouter.accountOf(address(this), 0);
        MockERC20(Currency.unwrap(collateral)).transfer(account, 1 ether);

        // decode the emitted event rather than predict the pool-dependent debt: the enriched fields
        // carry full resulting state so an indexer needs no follow-up RPC
        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, debt, collateral, 2 ether, 5 ether, account);
        vm.recordLogs();
        marginRouter.increasePosition(
            IMarginRouter.IncreaseParams({
                adapter: adapter,
                market: market,
                equity: 0,
                collateralToBuy: 2 ether,
                maxDebtIn: 5 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                maxLtvAfter: Ltv.wrap(0),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );

        uint256 debtOwed = protocol.debtOf(account);
        bytes32 topic0 = keccak256(
            "PositionIncreased(address,address,address,address,address,bytes,uint256,uint256,uint256,uint256,uint256,uint256,uint256,uint256)"
        );
        assertEq(topic0, IMarginRouter.PositionIncreased.selector, "event signature carries the adapter and marketData");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(marginRouter) || logs[i].topics[0] != topic0) continue;
            found = true;
            assertEq(address(uint160(uint256(logs[i].topics[1]))), address(this), "owner topic");
            assertEq(address(uint160(uint256(logs[i].topics[2]))), account, "account topic");
            assertEq(address(uint160(uint256(logs[i].topics[3]))), address(adapter), "adapter topic");
            OpenedData memory od = _decodeIncreased(logs[i].data);
            assertEq(od.collateral, Currency.unwrap(collateral), "collateral");
            assertEq(od.debt, Currency.unwrap(debt), "debt");
            assertEq(od.marketData, market.data, "marketData");
            assertEq(od.equity, 0, "equity is router-pulled only (pre-funded here)");
            assertEq(od.collateralBought, 2 ether, "collateralBought");
            assertEq(od.debtDrawn, debtOwed, "debtDrawn equals resulting debt on a fresh open");
            assertEq(od.collateralTotal, 3 ether, "collateralTotal = equity + bought");
            assertEq(od.debtTotal, debtOwed, "debtTotal");
            uint256 expectedLtv = od.debtTotal * 1e18 / od.collateralTotal;
            assertEq(od.currentLtv, expectedLtv, "currentLtv (mock reports the ledger ratio)");
            assertEq(od.maxLtv, 0.86e18, "maxLtv (mock)");
            assertEq(od.healthFactorWad, 0.86e18 * 1e18 / expectedLtv, "healthFactor == maxLtv / currentLtv");
        }
        assertTrue(found, "PositionIncreased emitted");
    }

    /// @dev The fill check treats `collateralToBuy` as a floor and the supply commits the whole
    ///      delivery, so the event must report what the route delivered, not what was requested. The
    ///      route here buys 2.1 of a 2.0 request, and the account also holds idle collateral going in,
    ///      which the supply commits but the delivery figure must leave out.
    function test_openLong_routeOverDelivers_reportsDeliveredCollateralBought() public {
        address account = marginRouter.accountOf(address(this), 0);
        // 1 ether of equity plus 0.5 ether idle, both pre-funded (equity = 0 in the params)
        MockERC20(Currency.unwrap(collateral)).transfer(account, 1.5 ether);
        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, debt, collateral, 2.1 ether, 5 ether, account);

        vm.recordLogs();
        marginRouter.increasePosition(
            IMarginRouter.IncreaseParams({
                adapter: adapter,
                market: market,
                equity: 0,
                collateralToBuy: 2 ether,
                maxDebtIn: 5 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                maxLtvAfter: Ltv.wrap(0),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );

        assertEq(
            protocol.collateralOf(account), 3.6 ether, "the supply committed equity, idle balance and the delivery"
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; i++) {
            if (
                logs[i].emitter != address(marginRouter)
                    || logs[i].topics[0] != IMarginRouter.PositionIncreased.selector
            ) {
                continue;
            }
            found = true;
            OpenedData memory od = _decodeIncreased(logs[i].data);
            assertEq(od.collateralBought, 2.1 ether, "collateralBought is the delivered amount, not the request");
            assertEq(od.equity, 0, "equity is what the router pulled");
            assertEq(od.collateralTotal, 3.6 ether, "collateralTotal");
            assertEq(od.debtDrawn, protocol.debtOf(account), "debtDrawn");
        }
        assertTrue(found, "PositionIncreased emitted");
    }

    function test_openLong_emitsPositionIncreased_carriesMarketData() public {
        // a key that pins a specific venue market through `data`. The mock adapter ignores the bytes,
        // which isolates the plumbing under test: they must travel from the params into both the
        // delta-carrying event and every snapshot the open emits
        Market memory keyed =
            Market({collateral: collateral, debt: debt, data: abi.encode(address(0xBEEF), uint256(0.9e18))});
        adapter.setSupported(keyed, true);

        address account = marginRouter.accountOf(address(this), 0);
        MockERC20(Currency.unwrap(collateral)).transfer(account, 1 ether);
        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, debt, collateral, 2 ether, 5 ether, account);
        vm.recordLogs();
        marginRouter.increasePosition(
            IMarginRouter.IncreaseParams({
                adapter: adapter,
                market: keyed,
                equity: 0,
                collateralToBuy: 2 ether,
                maxDebtIn: 5 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                maxLtvAfter: Ltv.wrap(0),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool foundIncreased;
        uint256 snapshots;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(marginRouter)) continue;
            if (logs[i].topics[0] == IMarginRouter.PositionIncreased.selector) {
                foundIncreased = true;
                assertEq(_decodeIncreased(logs[i].data).marketData, keyed.data, "PositionIncreased marketData");
            } else if (logs[i].topics[0] == IMarginRouter.PositionUpdated.selector) {
                snapshots++;
                (,, bytes memory marketData,,,,,) =
                    abi.decode(logs[i].data, (address, address, bytes, uint256, uint256, uint256, uint256, uint256));
                assertEq(marketData, keyed.data, "PositionUpdated marketData");
            }
        }
        assertTrue(foundIncreased, "PositionIncreased emitted");
        assertEq(snapshots, 2, "PositionUpdated after supply and after borrow");
    }

    /// @dev `PositionIncreased`'s non-indexed tuple is dynamic now that it carries `bytes marketData`,
    ///      so decoding the log data as one struct needs the head offset word `abi.encode(struct)`
    ///      would have put in front of it.
    function _decodeIncreased(bytes memory data) internal pure returns (OpenedData memory) {
        return abi.decode(bytes.concat(abi.encode(uint256(0x20)), data), (OpenedData));
    }

    function test_increasePosition_addsLeverageToExistingPosition() public {
        address account = _open(1 ether, 2 ether);
        uint256 debtAfterOpen = protocol.debtOf(account);

        // a second open into the same account adds leverage to the existing position
        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, debt, collateral, 1 ether, 3 ether, account);
        marginRouter.increasePosition(
            IMarginRouter.IncreaseParams({
                adapter: adapter,
                market: market,
                equity: 0,
                collateralToBuy: 1 ether,
                maxDebtIn: 3 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                maxLtvAfter: Ltv.wrap(0),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
        vm.snapshotGasLastCall("MarginRouter_increasePosition_addLeverage");

        assertEq(protocol.collateralOf(account), 4 ether, "collateral grew by the bought amount");
        assertGt(protocol.debtOf(account), debtAfterOpen, "debt grew");
    }

    function test_decreasePosition_delevers() public {
        address account = _open(1 ether, 2 ether);
        uint256 debtAfterOpen = protocol.debtOf(account);
        uint256 collateralAfterOpen = protocol.collateralOf(account);

        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, collateral, debt, 1 ether, 2 ether, account);
        marginRouter.decreasePosition(
            IMarginRouter.DecreaseParams({
                adapter: adapter,
                market: market,
                debtToRepay: 1 ether,
                maxCollateralIn: 2 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                maxLtvAfter: toLtv(0.9e18),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
        vm.snapshotGasLastCall("MarginRouter_decreasePosition");

        assertLt(protocol.debtOf(account), debtAfterOpen, "debt reduced");
        assertGt(protocol.debtOf(account), 0, "position still open");
        assertLt(protocol.collateralOf(account), collateralAfterOpen, "collateral reduced");
        assertGt(protocol.collateralOf(account), 0, "collateral remains");
    }

    function test_decreasePosition_revertsWhenResultingLtvTooHigh() public {
        address account = _open(1 ether, 2 ether);
        (bytes memory cmds, bytes[] memory ins) =
            buildV4ExactOutRoute(poolKey, collateral, debt, 1 ether, 2 ether, account);
        vm.expectRevert(IMarginRouter.PositionUnhealthy.selector);
        marginRouter.decreasePosition(
            IMarginRouter.DecreaseParams({
                adapter: adapter,
                market: market,
                debtToRepay: 1 ether,
                maxCollateralIn: 2 ether,
                universalRouter: ur,
                routeCommands: cmds,
                routeInputs: ins,
                maxLtvAfter: toLtv(0.5e18),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
    }
}
