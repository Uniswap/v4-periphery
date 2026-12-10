// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {RoutingTestHelpers} from "../shared/RoutingTestHelpers.sol";
import {MarginRouteHelpers} from "../shared/MarginRouteHelpers.sol";
import {Plan, Planner} from "../shared/Planner.sol";
import {DeployPermit2} from "permit2/test/utils/DeployPermit2.sol";
import {Vm} from "forge-std/Vm.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IMorpho, MarketParams, Id, Position, Market as MorphoMarket} from "morpho-blue/interfaces/IMorpho.sol";
import {IOracle} from "morpho-blue/interfaces/IOracle.sol";
import {MarketParamsLib} from "morpho-blue/libraries/MarketParamsLib.sol";

import {IWETH9} from "../../src/interfaces/external/IWETH9.sol";
import {IMarginRouter} from "../../src/interfaces/IMarginRouter.sol";
import {MarginAccount} from "../../src/MarginAccount.sol";
import {IMarginAccount} from "../../src/interfaces/IMarginAccount.sol";
import {IV4Router} from "../../src/interfaces/IV4Router.sol";
import {Actions} from "../../src/libraries/Actions.sol";
import {MarginActions} from "../../src/libraries/MarginActions.sol";
import {ActionConstants} from "../../src/libraries/ActionConstants.sol";
import {BaseActionsRouter} from "../../src/base/BaseActionsRouter.sol";
import {ReentrancyLock} from "../../src/base/ReentrancyLock.sol";
import {Market} from "../../src/types/Market.sol";
import {Ltv, toLtv} from "../../src/types/Ltv.sol";
import {MorphoLendingAdapter} from "../../src/MorphoLendingAdapter.sol";
import {MockMorpho} from "../mocks/MockMorpho.sol";
import {MockLendingAdapter} from "../mocks/MockLendingAdapter.sol";
import {MockLendingProtocol} from "../mocks/MockLendingProtocol.sol";

/// @notice Integration tests for the generalized `execute` entrypoint against a real local
///         PoolManager and pool, with a mock lending protocol standing in for Morpho. Covers
///         parity with the curated flows, the new opcodes (SET_ACCOUNT, PULL_TO_ACCOUNT, and the
///         intercepted SWEEP), the handler-level guards, and the security-relevant behaviors from
///         the design review (caller-scoped accounts, caller-chosen adapters, residual claimability).
contract MarginRouterExecuteTest is RoutingTestHelpers, MarginRouteHelpers, DeployPermit2 {
    using Planner for Plan;

    IMarginRouter internal marginRouter;
    address internal ur;
    MockLendingAdapter internal adapter;
    MockLendingProtocol internal protocol;
    IAllowanceTransfer internal permit2;
    Market internal market;
    PoolKey internal poolKey;
    Currency internal collateral;
    Currency internal debt;

    function setUp() public {
        setupRouterCurrenciesAndPoolsWithLiquidity();
        permit2 = IAllowanceTransfer(deployPermit2());

        collateral = currency0;
        debt = currency1;
        poolKey = key0; // (currency0, currency1) pool with deep 1:1 liquidity
        market = Market({collateral: collateral, debt: debt, data: ""});

        protocol = new MockLendingProtocol(IERC20(Currency.unwrap(collateral)), IERC20(Currency.unwrap(debt)));
        adapter = new MockLendingAdapter(address(protocol));
        adapter.setSupported(market, true);

        address impl = address(new MarginAccount());
        // the curated increasePosition parity test routes its swap through a Universal Router
        ur = deployUniversalRouter(address(manager), address(permit2), address(0xbeef));
        marginRouter = IMarginRouter(deployMarginRouter(manager, permit2, IWETH9(address(0xbeef)), impl));

        // fund the lending protocol with debt to lend out
        MockERC20(Currency.unwrap(debt)).transfer(address(protocol), 1_000_000 ether);

        // authorize the router as a Permit2 spender for both tokens (PULL_TO_ACCOUNT and settle)
        MockERC20(Currency.unwrap(collateral)).approve(address(permit2), type(uint256).max);
        MockERC20(Currency.unwrap(debt)).approve(address(permit2), type(uint256).max);
        permit2.approve(Currency.unwrap(collateral), address(marginRouter), type(uint160).max, type(uint48).max);
        permit2.approve(Currency.unwrap(debt), address(marginRouter), type(uint160).max, type(uint48).max);
    }

    // ─────────────────────────────────────── Plan builders ──────────────────────────────────────

    /// @dev Build the execute-equivalent of a curated open: SET_ACCOUNT, buy collateral
    ///      exact-output, assert the fill, take it to the account, supply, borrow the owed debt to
    ///      the router, settle. Equity is pre-funded to the account by the caller (like the curated
    ///      integration harness), so `equity == 0` in the plan.
    function _openPlan(uint256 subId, uint128 buy, uint128 maxDebtIn) internal view returns (bytes memory) {
        address account = marginRouter.accountOf(address(this), subId);
        bool zeroForOne = market.debt == poolKey.currency0;

        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(subId));
        plan = plan.add(
            Actions.SWAP_EXACT_OUT_SINGLE,
            abi.encode(
                IV4Router.ExactOutputSingleParams({
                    poolKey: poolKey,
                    zeroForOne: zeroForOne,
                    amountOut: buy,
                    amountInMaximum: maxDebtIn,
                    minHopPriceX36: 0,
                    hookData: ""
                })
            )
        );
        plan = plan.add(Actions.TAKE, abi.encode(collateral, account, ActionConstants.OPEN_DELTA));
        plan =
            plan.add(MarginActions.ACCOUNT_SUPPLY_COLLATERAL, abi.encode(adapter, market, ActionConstants.OPEN_DELTA));
        plan = plan.add(
            MarginActions.ACCOUNT_BORROW, abi.encode(adapter, market, ActionConstants.OPEN_DELTA, address(marginRouter))
        );
        plan = plan.add(Actions.SETTLE, abi.encode(debt, ActionConstants.OPEN_DELTA, false));
        return plan.encode();
    }

    /// @dev Open a position through `execute` for `subId`, pre-funding `equity` collateral to the
    ///      account first (matching the curated integration harness's `_open`).
    function _openViaExecute(uint256 subId, uint256 equity, uint128 buy) internal returns (address account) {
        account = marginRouter.accountOf(address(this), subId);
        MockERC20(Currency.unwrap(collateral)).transfer(account, equity);
        marginRouter.execute(_openPlan(subId, buy, 5 ether), block.timestamp + 1);
    }

    // ─────────────────────────────────────────── Parity ─────────────────────────────────────────

    function test_execute_open_buildsLeveragedPosition() public {
        address account = _openViaExecute(0, 1 ether, 2 ether);
        vm.snapshotGasLastCall("MarginRouter_execute_open");

        assertEq(protocol.collateralOf(account), 3 ether, "collateral = equity + bought");
        uint256 owed = protocol.debtOf(account);
        assertGt(owed, 0, "debt drawn");
        assertLe(owed, 5 ether, "debt within slippage bound");
        _assertNoResidual(account);
    }

    /// @dev An execute plan emits a `PositionUpdated` snapshot after each position mutation, so an
    ///      indexer can reconstruct the resulting state without an archive `describePosition` call.
    function test_execute_emitsPositionUpdatedSnapshots() public {
        address account = marginRouter.accountOf(address(this), 0);
        MockERC20(Currency.unwrap(collateral)).transfer(account, 1 ether);

        vm.recordLogs();
        marginRouter.execute(_openPlan(0, 2 ether, 5 ether), block.timestamp + 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // the open supplies then borrows, so PositionUpdated fires twice; the last carries the
        // resulting state an indexer keeps
        uint256 count;
        bytes memory lastData;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(marginRouter)) continue;
            if (logs[i].topics[0] != IMarginRouter.PositionUpdated.selector) continue;
            count++;
            assertEq(address(uint160(uint256(logs[i].topics[1]))), address(this), "owner topic");
            assertEq(address(uint160(uint256(logs[i].topics[2]))), account, "account topic");
            lastData = logs[i].data;
        }
        assertEq(count, 2, "PositionUpdated after supply and after borrow");

        // the final snapshot matches the resulting position on the mock ledger
        (address c, address d, bytes memory marketData, uint256 collateralTotal, uint256 debtTotal,,,) =
            abi.decode(lastData, (address, address, bytes, uint256, uint256, uint256, uint256, uint256));
        assertEq(c, Currency.unwrap(collateral), "collateral currency");
        assertEq(d, Currency.unwrap(debt), "debt currency");
        assertEq(marketData, market.data, "marketData snapshot");
        assertEq(collateralTotal, protocol.collateralOf(account), "collateralTotal snapshot");
        assertEq(debtTotal, protocol.debtOf(account), "debtTotal snapshot");
    }

    function test_execute_open_matchesCuratedState() public {
        // both opens must run from identical pool state; a sequential second open would swap at a
        // price the first one moved, so snapshot and revert between them
        uint256 snap = vm.snapshotState();

        // curated open on subId 0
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
                maxLtvAfter: Ltv.wrap(0),
                subId: 0,
                deadline: block.timestamp + 1
            })
        );
        uint256 curatedCollateral = protocol.collateralOf(account);
        uint256 curatedDebt = protocol.debtOf(account);

        vm.revertToState(snap);

        // execute-built open on subId 0 from the identical starting state, identical inputs
        address executeAccount = _openViaExecute(0, 1 ether, 2 ether);

        assertEq(protocol.collateralOf(executeAccount), curatedCollateral, "collateral parity");
        assertEq(protocol.debtOf(executeAccount), curatedDebt, "debt parity");
    }

    function test_execute_fullClose_withSweep_returnsResidual() public {
        address account = _openViaExecute(0, 1 ether, 2 ether);
        uint256 debtOwed = protocol.debtOf(account);
        uint256 collateralHeld = protocol.collateralOf(account);
        bool zeroForOne = market.collateral == poolKey.currency0;

        uint256 callerBefore = IERC20(Currency.unwrap(collateral)).balanceOf(address(this));

        // buy the whole debt exact-output, repay all by shares, withdraw all collateral, settle the
        // swap from the router, then SWEEP the realized residual to the caller
        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        plan = plan.add(
            Actions.SWAP_EXACT_OUT_SINGLE,
            abi.encode(
                IV4Router.ExactOutputSingleParams({
                    poolKey: poolKey,
                    zeroForOne: zeroForOne,
                    amountOut: uint128(debtOwed),
                    amountInMaximum: 5 ether,
                    minHopPriceX36: 0,
                    hookData: ""
                })
            )
        );
        plan = plan.add(Actions.TAKE, abi.encode(debt, account, ActionConstants.OPEN_DELTA));
        plan = plan.add(MarginActions.ACCOUNT_REPAY, abi.encode(adapter, market, type(uint256).max));
        plan = plan.add(
            MarginActions.ACCOUNT_WITHDRAW_COLLATERAL,
            abi.encode(adapter, market, collateralHeld, address(marginRouter))
        );
        plan = plan.add(Actions.SETTLE, abi.encode(collateral, ActionConstants.OPEN_DELTA, false));
        plan = plan.add(Actions.SWEEP, abi.encode(collateral, ActionConstants.MSG_SENDER));
        marginRouter.execute(plan.encode(), block.timestamp + 1);
        vm.snapshotGasLastCall("MarginRouter_execute_close");

        assertEq(protocol.debtOf(account), 0, "debt fully repaid");
        assertEq(protocol.collateralOf(account), 0, "collateral fully withdrawn");
        assertGt(
            IERC20(Currency.unwrap(collateral)).balanceOf(address(this)),
            callerBefore,
            "realized residual swept to caller"
        );
        _assertNoResidual(account);
    }

    // ─────────────────────────────────────── NoActiveAccount ────────────────────────────────────

    function test_execute_revertsNoActiveAccount_whenSetAccountOmitted() public {
        // a supply action with no preceding SET_ACCOUNT has no active account
        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.ACCOUNT_SUPPLY_COLLATERAL, abi.encode(adapter, market, uint256(1 ether)));
        vm.expectRevert(IMarginRouter.NoActiveAccount.selector);
        marginRouter.execute(plan.encode(), block.timestamp + 1);
    }

    function test_execute_revertsNoActiveAccount_forPullWithoutSetAccount() public {
        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.PULL_TO_ACCOUNT, abi.encode(collateral, uint256(1 ether), true));
        vm.expectRevert(IMarginRouter.NoActiveAccount.selector);
        marginRouter.execute(plan.encode(), block.timestamp + 1);
    }

    function test_execute_revertsNoActiveAccount_forEveryAccountScopedOpcode() public {
        // one bare op per account-scoped opcode, each with no preceding SET_ACCOUNT: the shared
        // guard must trip for all of them, not just the two above
        _expectNoActiveAccount(
            MarginActions.ACCOUNT_WITHDRAW_COLLATERAL, abi.encode(adapter, market, uint256(1), address(this))
        );
        _expectNoActiveAccount(MarginActions.ACCOUNT_BORROW, abi.encode(adapter, market, uint256(1), address(this)));
        _expectNoActiveAccount(MarginActions.ACCOUNT_REPAY, abi.encode(adapter, market, uint256(1)));
        _expectNoActiveAccount(MarginActions.ACCOUNT_SWEEP, abi.encode(collateral, uint256(1), address(this)));
        _expectNoActiveAccount(MarginActions.ASSERT_HEALTH, abi.encode(adapter, market, toLtv(0.5e18)));
        _expectNoActiveAccount(MarginActions.ASSERT_ACCOUNT_BALANCE, abi.encode(collateral, uint256(1)));
    }

    function _expectNoActiveAccount(uint256 action, bytes memory params) internal {
        Plan memory plan = Planner.init();
        plan = plan.add(action, params);
        vm.expectRevert(IMarginRouter.NoActiveAccount.selector);
        marginRouter.execute(plan.encode(), block.timestamp + 1);
    }

    // ─────────────────────────────────────── UnsupportedAction ──────────────────────────────────

    // an undefined opcode must report UnsupportedAction, not NoActiveAccount, regardless of whether
    // the plan bound an account first (audit N-09)

    function test_execute_revertsUnsupportedAction_forUndefinedOpcode_withoutAccount() public {
        uint256 undefinedOpcode = MarginActions.ASSERT_ACCOUNT_BALANCE + 1;
        Plan memory plan = Planner.init();
        plan = plan.add(undefinedOpcode, abi.encode(uint256(0)));
        vm.expectRevert(abi.encodeWithSelector(BaseActionsRouter.UnsupportedAction.selector, undefinedOpcode));
        marginRouter.execute(plan.encode(), block.timestamp + 1);
    }

    function test_execute_revertsUnsupportedAction_forUndefinedOpcode_withAccount() public {
        uint256 undefinedOpcode = MarginActions.ASSERT_ACCOUNT_BALANCE + 1;
        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        plan = plan.add(undefinedOpcode, abi.encode(uint256(0)));
        vm.expectRevert(abi.encodeWithSelector(BaseActionsRouter.UnsupportedAction.selector, undefinedOpcode));
        marginRouter.execute(plan.encode(), block.timestamp + 1);
    }

    function test_marginOpcodes_arePinned() public pure {
        // the opcode values are the plan ABI that offchain encoders target; pin them so a renumbering
        // fails here first. 0x36 is a vacant slot (see MarginActions).
        assertEq(MarginActions.ACCOUNT_SUPPLY_COLLATERAL, 0x30);
        assertEq(MarginActions.ACCOUNT_WITHDRAW_COLLATERAL, 0x31);
        assertEq(MarginActions.ACCOUNT_BORROW, 0x32);
        assertEq(MarginActions.ACCOUNT_REPAY, 0x33);
        assertEq(MarginActions.ACCOUNT_SWEEP, 0x34);
        assertEq(MarginActions.ASSERT_HEALTH, 0x35);
        assertEq(MarginActions.SET_ACCOUNT, 0x37);
        assertEq(MarginActions.PULL_TO_ACCOUNT, 0x38);
        assertEq(MarginActions.ROUTE_SWAP, 0x39);
        assertEq(MarginActions.ASSERT_ACCOUNT_BALANCE, 0x3a);
    }

    function test_execute_multicall_clearsActiveAccountBetweenLegs() public {
        // leg 1 sets an account and no-ops; leg 2 has a bare account-scoped op with no SET_ACCOUNT.
        // execute clears the transient slot after each call, so leg 2 must see no active account and
        // revert NoActiveAccount. This pins that the _setActiveAccount(0) at the end of execute is
        // load-bearing: transient storage persists across multicall's self-delegatecalls otherwise.
        Plan memory legA = Planner.init();
        legA = legA.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        legA = legA.add(MarginActions.ACCOUNT_SWEEP, abi.encode(collateral, uint256(0), address(this)));

        Plan memory legB = Planner.init();
        legB = legB.add(MarginActions.ACCOUNT_SWEEP, abi.encode(collateral, uint256(0), address(this)));

        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(IMarginRouter.execute, (legA.encode(), block.timestamp + 1));
        calls[1] = abi.encodeCall(IMarginRouter.execute, (legB.encode(), block.timestamp + 1));

        vm.expectRevert(IMarginRouter.NoActiveAccount.selector);
        marginRouter.multicall(calls);
    }

    // ─────────────────────────────────────── Health / reentrancy ────────────────────────────────

    function test_execute_assertHealth_revertsWhenBoundExceeded() public {
        address account = _openViaExecute(0, 1 ether, 2 ether);
        // the mock reports currentLtv == maxLtv == 0.86e18; a 0.5 bound must trip PositionUnhealthy
        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        plan = plan.add(MarginActions.ASSERT_HEALTH, abi.encode(adapter, market, toLtv(0.5e18)));
        vm.expectRevert(IMarginRouter.PositionUnhealthy.selector);
        marginRouter.execute(plan.encode(), block.timestamp + 1);
    }

    /// @dev A position whose exact LTV sits a fraction above the bound is over it. The Morpho adapter
    ///      rounds the ratio up, so a bound at the floored ratio trips `PositionUnhealthy`; a bound one
    ///      wad unit higher passes.
    function test_execute_assertHealth_revertsWhenExactRatioFractionallyAboveBound() public {
        MockMorpho morpho = new MockMorpho();
        MorphoLendingAdapter morphoAdapter = new MorphoLendingAdapter(IMorpho(address(morpho)));
        MarketParams memory mp = MarketParams({
            loanToken: Currency.unwrap(debt),
            collateralToken: Currency.unwrap(collateral),
            oracle: makeAddr("oracle"),
            irm: makeAddr("irm"),
            lltv: 0.86e18
        });
        morpho.setMarketParams(mp);
        Id id = MarketParamsLib.id(mp);
        address account = marginRouter.accountOf(address(this), 0);
        // debt exactly 1e18 (1:1 shares, accrual skipped), collateral worth 3e18: exact LTV is 1/3
        morpho.setMarketState(
            id,
            MorphoMarket({
                totalSupplyAssets: 0,
                totalSupplyShares: 0,
                totalBorrowAssets: 1e18,
                totalBorrowShares: 1e18,
                lastUpdate: uint128(block.timestamp),
                fee: 0
            })
        );
        morpho.setPosition(id, account, Position({supplyShares: 0, borrowShares: 1e18, collateral: 3e18}));
        vm.mockCall(mp.oracle, abi.encodeCall(IOracle.price, ()), abi.encode(uint256(1e36)));
        Market memory morphoMarket =
            Market({collateral: collateral, debt: debt, data: abi.encode(mp.oracle, mp.irm, mp.lltv)});
        (, uint256 reportedDebt) = morphoAdapter.positionOf(account, morphoMarket);
        uint256 floored = reportedDebt * 1e18 / 3e18;
        assertGt(reportedDebt * 1e18 % 3e18, 0, "sanity: the exact ratio is fractional");

        Plan memory over = Planner.init();
        over = over.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        over = over.add(MarginActions.ASSERT_HEALTH, abi.encode(morphoAdapter, morphoMarket, toLtv(floored)));
        vm.expectRevert(IMarginRouter.PositionUnhealthy.selector);
        marginRouter.execute(over.encode(), block.timestamp + 1);

        Plan memory ok = Planner.init();
        ok = ok.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        ok = ok.add(MarginActions.ASSERT_HEALTH, abi.encode(morphoAdapter, morphoMarket, toLtv(floored + 1)));
        marginRouter.execute(ok.encode(), block.timestamp + 1);
    }

    // ──────────────────────────────── ACCOUNT_REPAY zero amount ─────────────────────────────────

    /// @dev An encoded `0` is the `OPEN_DELTA` form: it repays the account's whole balance of the debt
    ///      token, mirroring `ACCOUNT_SUPPLY_COLLATERAL`.
    function test_execute_accountRepay_zeroResolvesToAccountDebtBalance() public {
        address account = _openViaExecute(0, 1 ether, 2 ether);
        uint256 owedBefore = protocol.debtOf(account);
        uint256 repayFunds = owedBefore / 2;
        MockERC20(Currency.unwrap(debt)).transfer(account, repayFunds);

        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        plan = plan.add(MarginActions.ACCOUNT_REPAY, abi.encode(adapter, market, uint256(ActionConstants.OPEN_DELTA)));
        marginRouter.execute(plan.encode(), block.timestamp + 1);

        assertEq(protocol.debtOf(account), owedBefore - repayFunds, "debt reduced by the account's balance");
        assertEq(IERC20(Currency.unwrap(debt)).balanceOf(account), 0, "the whole balance was repaid");
    }

    /// @dev With nothing to repay the zero resolves to nothing and the plan reverts instead of silently
    ///      doing nothing on a venue that accepts a zero repay.
    function test_execute_accountRepay_zeroWithEmptyDebtBalance_revertsZeroAmount() public {
        _openViaExecute(0, 1 ether, 2 ether);

        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        plan = plan.add(MarginActions.ACCOUNT_REPAY, abi.encode(adapter, market, uint256(ActionConstants.OPEN_DELTA)));
        vm.expectRevert(IMarginRouter.ZeroAmount.selector);
        marginRouter.execute(plan.encode(), block.timestamp + 1);
    }

    function test_execute_assertHealth_passesWhenBoundSatisfied() public {
        address account = _openViaExecute(0, 1 ether, 2 ether);
        // a bound at the reported LTV passes (the check is a strict `>` overflow)
        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        plan = plan.add(MarginActions.ASSERT_HEALTH, abi.encode(adapter, market, toLtv(0.86e18)));
        marginRouter.execute(plan.encode(), block.timestamp + 1);
        assertGt(protocol.collateralOf(account), 0, "position unchanged by a passing health assert");
    }

    function test_execute_pullToAccount_contractBalanceRevertsForUserPayer() public {
        // CONTRACT_BALANCE (1<<255) is not honored on the Permit2 path: it overflows the uint160
        // cast, so the router-balance sentinel can never be smuggled onto the caller's allowance
        _openViaExecute(0, 1 ether, 2 ether);
        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        plan = plan.add(MarginActions.PULL_TO_ACCOUNT, abi.encode(collateral, ActionConstants.CONTRACT_BALANCE, true));
        vm.expectRevert(SafeCast.SafeCastOverflow.selector);
        marginRouter.execute(plan.encode(), block.timestamp + 1);
    }

    function test_execute_revertsOnReentrancy_viaMaliciousProtocol() public {
        // a lending protocol that reenters the router during supply must be stopped by isNotLocked.
        // wire a fresh adapter at the reentrant protocol, fund an account, and supply.
        ReentrantLendingProtocol evil = new ReentrantLendingProtocol(marginRouter);
        MockLendingAdapter evilAdapter = new MockLendingAdapter(address(evil));
        evilAdapter.setSupported(market, true);

        address account = marginRouter.accountOf(address(this), 0);
        MockERC20(Currency.unwrap(collateral)).transfer(account, 1 ether);

        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        plan = plan.add(
            MarginActions.ACCOUNT_SUPPLY_COLLATERAL, abi.encode(evilAdapter, market, ActionConstants.OPEN_DELTA)
        );

        // the reentrant execute call inside supply hits isNotLocked and bubbles ContractLocked out
        vm.expectRevert(ReentrancyLock.ContractLocked.selector);
        marginRouter.execute(plan.encode(), block.timestamp + 1);
    }

    // ─────────────────────────────────────── Swap-free exit ─────────────────────────────────────

    function test_execute_exitRepayFromWallet_unwindsPosition() public {
        address account = _openViaExecute(0, 1 ether, 2 ether);
        uint256 debtOwed = protocol.debtOf(account);
        uint256 collateralHeld = protocol.collateralOf(account);

        // fund the repay from the wallet via Permit2 so no swap is needed to unwind
        bytes memory plan = _exitPlanRepayFromWallet(0, debtOwed, collateralHeld);
        marginRouter.execute(plan, block.timestamp + 1);

        assertEq(protocol.debtOf(account), 0, "debt repaid from the wallet");
        assertEq(protocol.collateralOf(account), 0, "collateral withdrawn");
    }

    /// @dev Exit plan that repays from the caller's wallet (Permit2) rather than by selling
    ///      collateral: pull debt in, repay all, withdraw all collateral to the caller.
    function _exitPlanRepayFromWallet(uint256 subId, uint256 debtOwed, uint256 collateralHeld)
        internal
        view
        returns (bytes memory)
    {
        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(subId));
        plan = plan.add(MarginActions.PULL_TO_ACCOUNT, abi.encode(debt, debtOwed, true));
        plan = plan.add(MarginActions.ACCOUNT_REPAY, abi.encode(adapter, market, type(uint256).max));
        plan = plan.add(
            MarginActions.ACCOUNT_WITHDRAW_COLLATERAL, abi.encode(adapter, market, collateralHeld, address(this))
        );
        return plan.encode();
    }

    // ─────────────────────────────────────── SET_ACCOUNT scoping ────────────────────────────────

    function test_execute_setAccount_isScopedToCaller() public {
        address attacker = makeAddr("attacker");
        // victim opens a position on their own account
        address victimAccount = _openViaExecute(0, 1 ether, 2 ether);
        uint256 victimCollateral = protocol.collateralOf(victimAccount);
        uint256 victimDebt = protocol.debtOf(victimAccount);

        // attacker runs a plan; SET_ACCOUNT(0) resolves to the ATTACKER's own account, not the
        // victim's, because it is derived from msgSender()
        address attackerAccount = marginRouter.accountOf(attacker, 0);
        assertTrue(attackerAccount != victimAccount, "distinct accounts");

        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        // a harmless account-sweep of nothing; the point is which account it binds
        plan = plan.add(MarginActions.ACCOUNT_SWEEP, abi.encode(collateral, uint256(0), attacker));
        vm.prank(attacker);
        marginRouter.execute(plan.encode(), block.timestamp + 1);

        // victim untouched
        assertEq(protocol.collateralOf(victimAccount), victimCollateral, "victim collateral untouched");
        assertEq(protocol.debtOf(victimAccount), victimDebt, "victim debt untouched");
    }

    function test_execute_cannotDrainAnotherUsersAccount() public {
        address attacker = makeAddr("attacker");
        // victim opens a real, funded position on subId 0
        address victimAccount = _openViaExecute(0, 1 ether, 2 ether);
        uint256 victimCollateral = protocol.collateralOf(victimAccount);
        uint256 victimDebt = protocol.debtOf(victimAccount);
        assertGt(victimCollateral, 0, "victim is funded");

        // the attacker's only lever is subId; there is no account-address field in a plan. A plan
        // that tries to withdraw the victim's collateral to the attacker binds accountOf(attacker, 0)
        // — the attacker's own empty account (the receiver check even allows `attacker`, since they
        // own it) — so the withdrawal underflows the empty position and reverts. The victim's funds
        // are never reachable.
        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        plan = plan.add(
            MarginActions.ACCOUNT_WITHDRAW_COLLATERAL, abi.encode(adapter, market, victimCollateral, attacker)
        );

        vm.prank(attacker);
        vm.expectRevert(); // arithmetic underflow: the attacker's own account holds no collateral
        marginRouter.execute(plan.encode(), block.timestamp + 1);

        // the victim's position is fully intact and the attacker received nothing
        assertEq(protocol.collateralOf(victimAccount), victimCollateral, "victim collateral intact");
        assertEq(protocol.debtOf(victimAccount), victimDebt, "victim debt intact");
        assertEq(IERC20(Currency.unwrap(collateral)).balanceOf(attacker), 0, "attacker gained no collateral");
    }

    function test_execute_setAccount_deploysFreshAccount_emitsAccountCreated() public {
        uint256 freshSubId = 42;
        address predicted = marginRouter.accountOf(address(this), freshSubId);
        assertEq(predicted.code.length, 0, "account not yet deployed");

        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(freshSubId));
        plan = plan.add(MarginActions.ACCOUNT_SWEEP, abi.encode(collateral, uint256(0), address(this)));

        vm.recordLogs();
        marginRouter.execute(plan.encode(), block.timestamp + 1);

        assertGt(predicted.code.length, 0, "account deployed inside the unlock");
        bytes32 topic0 = keccak256("AccountCreated(address,address,uint256)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] != topic0) continue;
            found = true;
        }
        assertTrue(found, "AccountCreated emitted for the fresh sub-account");
    }

    function test_execute_migratesCollateralBetweenSubAccounts() public {
        // open on subId 0, then move a slice of its collateral to subId 1 in one plan:
        // withdraw from A to the router, pull it into B, supply on B.
        address accountA = _openViaExecute(0, 1 ether, 2 ether);
        address accountB = marginRouter.accountOf(address(this), 1);
        uint256 moved = 0.5 ether;

        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        plan = plan.add(
            MarginActions.ACCOUNT_WITHDRAW_COLLATERAL, abi.encode(adapter, market, moved, address(marginRouter))
        );
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(1)));
        plan = plan.add(MarginActions.PULL_TO_ACCOUNT, abi.encode(collateral, moved, false));
        plan =
            plan.add(MarginActions.ACCOUNT_SUPPLY_COLLATERAL, abi.encode(adapter, market, ActionConstants.OPEN_DELTA));
        marginRouter.execute(plan.encode(), block.timestamp + 1);

        assertEq(protocol.collateralOf(accountA), 3 ether - moved, "A collateral reduced by moved");
        assertEq(protocol.collateralOf(accountB), moved, "B collateral increased by moved");
        _assertNoResidual(accountA);
        _assertNoResidual(accountB);
    }

    // ─────────────────────────────────────── PULL_TO_ACCOUNT ────────────────────────────────────

    function test_execute_pullToAccount_zeroReverts_userPayer() public {
        _openViaExecute(0, 1 ether, 2 ether);
        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        plan = plan.add(MarginActions.PULL_TO_ACCOUNT, abi.encode(debt, uint256(0), true));
        vm.expectRevert(IMarginRouter.ZeroAmount.selector);
        marginRouter.execute(plan.encode(), block.timestamp + 1);
    }

    function test_execute_pullToAccount_zeroReverts_routerPayer() public {
        _openViaExecute(0, 1 ether, 2 ether);
        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        plan = plan.add(MarginActions.PULL_TO_ACCOUNT, abi.encode(collateral, uint256(0), false));
        vm.expectRevert(IMarginRouter.ZeroAmount.selector);
        marginRouter.execute(plan.encode(), block.timestamp + 1);
    }

    function test_execute_pullToAccount_repayFromWallet() public {
        address account = _openViaExecute(0, 1 ether, 2 ether);
        uint256 debtOwed = protocol.debtOf(account);

        // repay entirely from the caller's wallet via Permit2, no collateral sold
        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        plan = plan.add(MarginActions.PULL_TO_ACCOUNT, abi.encode(debt, debtOwed, true));
        plan = plan.add(MarginActions.ACCOUNT_REPAY, abi.encode(adapter, market, type(uint256).max));
        marginRouter.execute(plan.encode(), block.timestamp + 1);
        vm.snapshotGasLastCall("MarginRouter_execute_repayFromWallet");

        assertEq(protocol.debtOf(account), 0, "debt repaid from wallet");
        assertEq(protocol.collateralOf(account), 3 ether, "collateral untouched");
        _assertNoResidual(account);
    }

    // ─────────────────────────────────────── Residual model ─────────────────────────────────────

    function test_execute_residualIsClaimableByNextCaller() public {
        // a plan that leaves collateral on the router (a builder error: no terminating SWEEP)
        address account = marginRouter.accountOf(address(this), 0);
        MockERC20(Currency.unwrap(collateral)).transfer(account, 1 ether);
        // withdraw is a no-op source of router funds here; instead directly simulate a residual by
        // pulling caller funds to the router via a plan that forgets to sweep
        Plan memory strand = Planner.init();
        strand = strand.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        // pull 1 ether of collateral from the wallet into the account, then sweep it OUT of the
        // account to the router, leaving it stranded there
        strand = strand.add(MarginActions.PULL_TO_ACCOUNT, abi.encode(collateral, uint256(1 ether), true));
        strand =
            strand.add(MarginActions.ACCOUNT_SWEEP, abi.encode(collateral, uint256(1 ether), address(marginRouter)));
        marginRouter.execute(strand.encode(), block.timestamp + 1);
        assertEq(
            IERC20(Currency.unwrap(collateral)).balanceOf(address(marginRouter)),
            1 ether,
            "collateral stranded on router"
        );

        // an unrelated caller claims the stranded balance with a bare SWEEP
        address claimer = makeAddr("claimer");
        Plan memory claim = Planner.init();
        claim = claim.add(Actions.SWEEP, abi.encode(collateral, claimer));
        vm.prank(claimer);
        marginRouter.execute(claim.encode(), block.timestamp + 1);

        assertEq(IERC20(Currency.unwrap(collateral)).balanceOf(claimer), 1 ether, "next caller claimed the residual");
        assertEq(IERC20(Currency.unwrap(collateral)).balanceOf(address(marginRouter)), 0, "router drained");
        account; // silence unused warning
    }

    // ─────────────────────────────────────── Misc guards ────────────────────────────────────────

    function test_execute_revertsWhenDeadlinePassed() public {
        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        vm.warp(1000);
        vm.expectRevert(abi.encodeWithSelector(IMarginRouter.DeadlinePassed.selector, uint256(999)));
        marginRouter.execute(plan.encode(), 999);
    }

    function test_execute_revertsOnUnsupportedAction() public {
        // 0x3b is neither a margin opcode nor a core one, so V4Router rejects it. SET_ACCOUNT first
        // to show that a bound account makes no difference.
        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        plan = plan.add(0x3b, "");
        vm.expectRevert(abi.encodeWithSelector(BaseActionsRouter.UnsupportedAction.selector, 0x3b));
        marginRouter.execute(plan.encode(), block.timestamp + 1);
    }

    function test_execute_revertsOnVacantOpcode() public {
        // 0x36 sits inside the margin range but no longer names an action; it must fail as
        // unsupported, never fall through to another handler
        Plan memory plan = Planner.init();
        plan = plan.add(MarginActions.SET_ACCOUNT, abi.encode(uint256(0)));
        plan = plan.add(0x36, "");
        vm.expectRevert(abi.encodeWithSelector(BaseActionsRouter.UnsupportedAction.selector, 0x36));
        marginRouter.execute(plan.encode(), block.timestamp + 1);
    }

    function test_execute_revertsOnReservedGapOpcode() public {
        // 0x1c sits in the reserved gap: below the margin range, above the inherited Actions space,
        // and not one of the intercepted SWEEP/WRAP/UNWRAP, so V4Router rejects it
        Plan memory plan = Planner.init();
        plan = plan.add(0x1c, "");
        vm.expectRevert(abi.encodeWithSelector(BaseActionsRouter.UnsupportedAction.selector, 0x1c));
        marginRouter.execute(plan.encode(), block.timestamp + 1);
    }

    function test_execute_doesNotEmitPositionEvents() public {
        address account = marginRouter.accountOf(address(this), 0);
        MockERC20(Currency.unwrap(collateral)).transfer(account, 1 ether);

        vm.recordLogs();
        marginRouter.execute(_openPlan(0, 2 ether, 5 ether), block.timestamp + 1);

        bytes32 positionIncreased = keccak256(
            "PositionIncreased(address,address,address,address,address,bytes,uint256,uint256,uint256,uint256,uint256,uint256,uint256,uint256)"
        );
        assertEq(
            positionIncreased,
            IMarginRouter.PositionIncreased.selector,
            "event signature carries the adapter and marketData"
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            assertTrue(logs[i].topics[0] != positionIncreased, "execute must not emit Position* snapshots");
        }
    }

    // ───────────────────────────────────────── Helpers ──────────────────────────────────────────

    function _assertNoResidual(address account) internal view {
        assertEq(IERC20(Currency.unwrap(collateral)).balanceOf(account), 0, "account holds no loose collateral");
        assertEq(IERC20(Currency.unwrap(debt)).balanceOf(account), 0, "account holds no loose debt");
        assertEq(IERC20(Currency.unwrap(collateral)).balanceOf(address(marginRouter)), 0, "router holds no collateral");
        assertEq(IERC20(Currency.unwrap(debt)).balanceOf(address(marginRouter)), 0, "router holds no debt");
    }
}

/// @notice A lending protocol stand-in that reenters the router during `supplyCollateral`. Used to
///         prove the `isNotLocked` guard on `execute` stops reentrancy through a malicious protocol
///         reached mid-plan.
contract ReentrantLendingProtocol {
    IMarginRouter internal immutable router;

    constructor(IMarginRouter router_) {
        router = router_;
    }

    /// @dev Called by the MarginAccount during the supply leg; reenter the still-locked router.
    ///      The empty plan is never decoded: `isNotLocked` reverts before the body runs.
    function supplyCollateral(address, uint256) external {
        router.execute("", block.timestamp + 1);
    }
}
