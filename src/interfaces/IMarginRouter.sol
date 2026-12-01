// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {ILendingAdapter} from "./ILendingAdapter.sol";
import {IMulticall_v4} from "./IMulticall_v4.sol";
import {IImmutableState} from "./IImmutableState.sol";
import {IPermit2Forwarder} from "./IPermit2Forwarder.sol";
import {Market} from "../types/Market.sol";
import {Ltv} from "../types/Ltv.sol";

/// @title IMarginRouter
/// @author Uniswap Labs
/// @notice The full external surface of the margin router: opening, closing, and topping up leveraged
///         spot positions through fixed plans the router builds (the curated flows), the `execute`
///         interpreter for plans the caller builds, account addressing, and the inherited
///         `multicall`. The router has no governance: the caller chooses the lending
///         adapter and the market on every call. Each position call
///         operates on the caller's own MarginAccount, derived from the authenticated caller and a
///         subId, never from a caller-supplied account address. Leverage is built as a single
///         flash-style swap inside one PoolManager unlock: borrow the debt, swap it into collateral,
///         supply the collateral, and draw the debt to settle the swap.
interface IMarginRouter is IMulticall_v4, IImmutableState, IPermit2Forwarder {
    // -------------------------------------------------------------------------
    // Errors
    // -------------------------------------------------------------------------

    /// @dev Thrown when `block.timestamp` has passed the caller-supplied deadline.
    /// @param deadline The deadline that was exceeded.
    error DeadlinePassed(uint256 deadline);

    /// @dev Thrown when a required swap slippage bound is zero: `maxDebtIn` on an increase, or
    ///      `maxCollateralIn` on a decrease or close that swaps. Leaving the bound unset would allow
    ///      the swap to execute at an arbitrary price.
    error SlippageBoundRequired();

    /// @dev Thrown when a partial decrease's `maxLtvAfter` is zero. The resulting-health bound is
    ///      optional on an increase (zero skips the check) but mandatory on a partial decrease,
    ///      which would otherwise leave the position in an unchecked state.
    error LtvBoundRequired();

    /// @dev Thrown when a non-zero `maxLtvAfter` is at or above 100% (`1e18`). Such a bound can never
    ///      be exceeded by a real LTV, so it would satisfy the "bound is set" check yet leave the
    ///      resulting-health assertion a no-op. A supplied bound must sit strictly below 100%.
    /// @param maxLtvAfter The ineffective bound that was supplied.
    error IneffectiveLtvBound(Ltv maxLtvAfter);

    /// @dev Thrown when a required non-zero amount is zero: `collateralToBuy`, an `addCollateral` or
    ///      `PULL_TO_ACCOUNT` amount, a partial `debtToRepay`, or an `ACCOUNT_REPAY` whose zero amount
    ///      resolves to an empty debt-token balance. A zero amount is a caller error there, rejected
    ///      rather than silently doing nothing.
    error ZeroAmount();

    /// @dev Thrown by the post-action health check (`ASSERT_HEALTH`) when a position mutation leaves
    ///      the account's current LTV above the CALLER-supplied bound (`maxLtvAfter` on the curated
    ///      flows, the encoded bound in an `execute` plan). The bound is the caller's own health
    ///      limit, not the adapter's liquidation LTV, and a zero bound skips the check entirely
    ///      (used by full closes, which end debt-free). The venue's liquidation LTV is enforced by
    ///      the lending protocol at call time regardless.
    error PositionUnhealthy();

    /// @dev Thrown when a partial decrease has nothing to repay: before the unlock when the position
    ///      reads debt-free, and after it when the repay leg no-oped because the debt was cleared
    ///      inside the transaction (venues accept permissionless onBehalf repays, so route-path code
    ///      can retire the debt between the two points). Either way the swap would have bought debt
    ///      tokens no repay consumes (stranding them in the account, since only a full close sweeps
    ///      the surplus back) while the event reported a repay that never happened. A debt-free
    ///      position is exited with a full close (`DecreaseParams.debtToRepay == type(uint256).max`),
    ///      which withdraws the collateral directly.
    error NoDebtToRepay();

    /// @dev Thrown when native ETH is sent with a position call but the market's collateral is not
    ///      WETH. ETH is wrapped to WETH before crediting the account; mismatching collateral would
    ///      leave the account funded in the wrong token.
    error NativeCollateralMismatch();

    /// @dev Thrown when native value is sent to a position call, or a plan runs `WRAP` or `UNWRAP`,
    ///      on a router deployed without a WETH9 (`weth9 == address(0)`): the deployment for a chain
    ///      with no canonical 1:1 wrapped native. On such a chain the native token and its ERC-20
    ///      interface can be two views of one balance in different decimals (on Arc, native USDC is
    ///      18 decimals as `msg.value` while the ERC-20 interface is 6), so the router never converts
    ///      between them; equity goes through Permit2 as ERC-20 there.
    error NativeNotSupported();

    /// @dev Thrown by the `ASSERT_ACCOUNT_BALANCE` fill check when the active account's resulting
    ///      balance of the bought currency is below the required minimum: the routed swap delivered
    ///      less than requested (a thin route can hit its price limit before the full exact-output is
    ///      bought). The curated flows set the minimum to the account's balance going into the unlock
    ///      PLUS the amount the swap was asked to deliver, so the absolute check enforces the swap
    ///      DELTA and a pre-existing balance cannot mask a short fill; the flows are all-or-nothing and
    ///      revert rather than build on a short fill.
    /// @param requested The minimum the failed check required: the account's pre-unlock balance plus
    ///        the amount the swap was asked to deliver.
    /// @param received The account's resulting balance of the bought currency.
    error IncompleteFill(uint256 requested, uint256 received);

    /// @dev Thrown when an account-scoped action in an `execute` plan runs with no active account
    ///      set. A plan must open each account-scoped section with a `SET_ACCOUNT` action; the
    ///      curated entry points set the account themselves and never hit this.
    error NoActiveAccount();

    /// @dev Thrown when a `ROUTE_SWAP` (a curated increase/decrease swap or an `execute` route action)
    ///      supplies a zero Universal Router address. The UR is provided per call, and the swap cannot
    ///      be dispatched to the zero address.
    error UniversalRouterNotSet();

    /// @dev Thrown when a `ROUTE_SWAP` starts while the Universal Router already holds a non-zero
    ///      delta in the route's input currency, for example because an earlier action or a v4 hook
    ///      left the Universal Router owing the pool. The route's own `SETTLE` (`OPEN_DELTA`) would
    ///      pay that debt out of the caller's `maxIn` allowance, so the route is refused instead.
    /// @param currency The route's input currency.
    /// @param delta The Universal Router's non-zero delta in `currency`.
    error UniversalRouterDeltaNotZero(Currency currency, int256 delta);

    /// @dev Thrown when a `ROUTE_SWAP` sets `maxIn` to `type(uint160).max`. Permit2 never decrements
    ///      an allowance of that value, so the router could not measure what the route spent. Use the
    ///      actual cap instead.
    error UnboundedRouteAllowance();

    /// @dev Thrown when a position read (`ILendingAdapter.describePosition`, made after a venue action
    ///      to fill the position events) cannot be funded: the gas left is under
    ///      `POSITION_READ_GAS * 64 / 63 + POSITION_EVENT_GAS`. The read is best-effort, so without
    ///      this check an out-of-gas inside it would be swallowed like a venue revert: the action would
    ///      complete without its events at a low gas limit, and a slightly higher limit would fail on
    ///      the events after the read had just fit (a call keeps 1/64 of its gas under EIP-150).
    ///      Reverting before the read makes every limit either fund the read in full or fail here,
    ///      which also makes a node's gas estimate cover the read.
    error GasLimitTooLow();

    /// @dev Thrown when a decrease leaves the router holding less collateral than before its unlock:
    ///      the route spent more collateral than the position released and the router covered the
    ///      difference from a balance it already held (for example tokens a third party sent it).
    ///      That balance is not the caller's to spend, so the decrease reverts.
    /// @param balanceBefore The router's collateral balance before the unlock.
    /// @param balanceAfter The router's collateral balance after it.
    error CollateralBelowSnapshot(uint256 balanceBefore, uint256 balanceAfter);

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    /// @notice Emitted when leverage is opened or added via `increasePosition`. The factory's
    ///         `AccountCreated` accompanies an increase only when that transaction deploys the account:
    ///         the public `createAccount`, `addCollateral`, and an `execute` plan's `SET_ACCOUNT` can all
    ///         deploy it earlier, so an increase into an existing account emits no `AccountCreated`.
    ///         Classify an open versus an add from the position's prior debt, which the resulting-state
    ///         fields let an indexer derive (the prior debt is the resulting `debtTotal` minus
    ///         `debtDrawn`), not from the factory event. The resulting-state fields let an indexer
    ///         reconstruct the full position from this one log; the entry price is
    ///         `debtDrawn / collateralBought` in the market's native decimals.
    /// @param owner The position owner (the authenticated caller at the time of the call).
    /// @param account The MarginAccount holding the position.
    /// @param adapter The caller-named lending adapter every amount in this event comes from. It is
    ///        not checked against any list, so accept the event only for adapter deployments you trust.
    /// @param collateral The collateral currency of the market.
    /// @param debt The debt currency of the market.
    /// @param marketData The adapter-specific market data (`Market.data`); with `collateral` and `debt`
    ///        it identifies the venue market, since one pair can map to several markets on a venue.
    /// @param equity The equity the caller contributed, in the collateral token's native decimals
    ///        (the wrapped native amount when funded with ETH). The increase supplies the account's
    ///        FULL collateral balance, so any idle balance the account already held is committed on
    ///        top of this amount; `collateralTotal` reflects the true resulting supply.
    /// @param collateralBought The collateral the route delivered to the account, in the collateral
    ///        token's native decimals: what the increase supplied minus what the account held going
    ///        into the unlock (the equity and any idle balance). At least `collateralToBuy`, which the
    ///        fill check enforces as a floor; more when the route over-delivers, as a hook that adds
    ///        output or an exact-input route does, since the supply commits the whole delivery.
    /// @param debtDrawn The debt borrowed to fund the swap (the entry notional), in the debt token's
    ///        native decimals.
    /// @param collateralTotal The account's total collateral after the increase.
    /// @param debtTotal The account's total debt after the increase.
    /// @param currentLtv The position's LTV after the increase (WAD, 1e18 == 100%).
    /// @param maxLtv The market's max (liquidation) LTV (WAD, 1e18 == 100%).
    /// @param healthFactorWad The position health factor after the increase (WAD, 1e18 == 1.0).
    event PositionIncreased(
        address indexed owner,
        address indexed account,
        ILendingAdapter indexed adapter,
        Currency collateral,
        Currency debt,
        bytes marketData,
        uint256 equity,
        uint256 collateralBought,
        uint256 debtDrawn,
        uint256 collateralTotal,
        uint256 debtTotal,
        Ltv currentLtv,
        Ltv maxLtv,
        uint256 healthFactorWad
    );

    /// @notice Emitted when a position is reduced or fully closed via `decreasePosition`. A full close
    ///         (the `type(uint256).max` request) ends with `collateralTotal == 0` and `debtTotal == 0`,
    ///         and the residual (realized PnL) returned to the caller is `collateralReturned`.
    ///         `debtTotal` alone does not identify a close: a partial decrease that repays the whole
    ///         debt also reports `debtTotal == 0` while `collateralTotal` stays positive and the
    ///         position stays open, so classify a close from `collateralTotal == 0`. The
    ///         resulting-state fields let an indexer reconstruct the full position from this one log.
    /// @param owner The position owner (the authenticated caller).
    /// @param account The MarginAccount holding the position.
    /// @param adapter The caller-named lending adapter every amount in this event comes from. It is
    ///        not checked against any list, so accept the event only for adapter deployments you trust.
    /// @param collateral The collateral currency of the market.
    /// @param debt The debt currency of the market.
    /// @param marketData The adapter-specific market data (`Market.data`); with `collateral` and `debt`
    ///        it identifies the venue market.
    /// @param debtRepaid The requested repay amount, in the debt token's native decimals: the
    ///        caller's `debtToRepay` on a partial decrease, all outstanding debt on a full close. A
    ///        partial request above the live debt clamps at the venue (Compound in its encoder, Aave
    ///        protocol-side, Morpho at the reported debt), so this field can then exceed the amount
    ///        actually repaid; the co-emitted `PositionUpdated` carries the measured resulting debt.
    /// @param collateralWithdrawn The collateral removed from the lending position, in the collateral
    ///        token's native decimals (the swap cost on a partial decrease; all collateral on a full
    ///        close).
    /// @param collateralReturned The collateral returned to the caller, in the collateral token's
    ///        native decimals: zero on a partial decrease, the realized PnL on a full close.
    /// @param collateralTotal The account's total collateral after the operation: zero on a full close,
    ///        which is what identifies one.
    /// @param debtTotal The account's total debt after the operation: zero on a full close and also
    ///        after a partial decrease that repaid the whole debt, so not a close indicator on its own.
    /// @param currentLtv The position's LTV after the operation (WAD, 1e18 == 100%).
    /// @param healthFactorWad The position health factor after the operation (WAD, 1e18 == 1.0).
    event PositionDecreased(
        address indexed owner,
        address indexed account,
        ILendingAdapter indexed adapter,
        Currency collateral,
        Currency debt,
        bytes marketData,
        uint256 debtRepaid,
        uint256 collateralWithdrawn,
        uint256 collateralReturned,
        uint256 collateralTotal,
        uint256 debtTotal,
        Ltv currentLtv,
        uint256 healthFactorWad
    );

    /// @notice Emitted when collateral is added to a position via `addCollateral`.
    /// @param owner The position owner (the authenticated caller).
    /// @param account The MarginAccount that received the collateral.
    /// @param adapter The caller-named lending adapter every amount in this event comes from. It is
    ///        not checked against any list, so accept the event only for adapter deployments you trust.
    /// @param collateral The collateral currency supplied.
    /// @param amount The amount of collateral added, in the collateral token's native decimals.
    /// @param collateralTotal The account's total collateral after the add.
    /// @param debtTotal The account's total debt after the add (unchanged by the add).
    /// @param currentLtv The position's LTV after the add (WAD, 1e18 == 100%).
    /// @param healthFactorWad The position health factor after the add (WAD, 1e18 == 1.0).
    event CollateralAdded(
        address indexed owner,
        address indexed account,
        ILendingAdapter indexed adapter,
        Currency collateral,
        uint256 amount,
        uint256 collateralTotal,
        uint256 debtTotal,
        Ltv currentLtv,
        uint256 healthFactorWad
    );

    /// @notice Emitted after a router supply, withdraw, borrow, or repay with the account's resulting
    ///         snapshot in the `(collateral, debt)` market: in the curated flows, in `execute` plans,
    ///         and on the unlock-free paths (`addCollateral` and the zero-debt swap-free close). Other
    ///         changes to a position emit no snapshot: an `ACCOUNT_SWEEP` or `PULL_TO_ACCOUNT` of a
    ///         venue receipt token (an aToken, the Comet token), a mutation through the owner escape
    ///         hatch (calling the `MarginAccount` directly), and anything a third party does at the
    ///         venue (a liquidation, an on-behalf supply or repay). Treat the log as best-effort, not
    ///         a complete record of the position. A single transaction may emit several (an open emits
    ///         one after the supply and one after the borrow); take the last per
    ///         `(account, adapter, collateral, debt, marketData)` as the resulting state. The curated
    ///         entry points additionally emit the richer `Position*` events carrying the
    ///         per-operation deltas.
    /// @dev Best-effort: the snapshot reads `adapter.describePosition`, which can revert (a market the
    ///      venue no longer has, a failing price read). A failing read is swallowed and no event is
    ///      emitted rather than reverting the action.
    /// @param owner The position owner (the authenticated caller).
    /// @param account The MarginAccount holding the position.
    /// @param adapter The caller-named lending adapter every amount in this event comes from. It is
    ///        not checked against any list, so accept the event only for adapter deployments you trust.
    /// @param collateral The collateral currency of the market.
    /// @param debt The debt currency of the market.
    /// @param marketData The adapter-specific market data (`Market.data`); with `collateral` and `debt`
    ///        it identifies the venue market.
    /// @param collateralTotal The account's total collateral after the action.
    /// @param debtTotal The account's total debt after the action.
    /// @param currentLtv The position's current LTV after the action (WAD, 1e18 == 100%).
    /// @param maxLtv The market's max (liquidation) LTV (WAD, 1e18 == 100%).
    /// @param healthFactorWad The position health factor after the action (WAD, 1e18 == 1.0).
    event PositionUpdated(
        address indexed owner,
        address indexed account,
        ILendingAdapter indexed adapter,
        Currency collateral,
        Currency debt,
        bytes marketData,
        uint256 collateralTotal,
        uint256 debtTotal,
        Ltv currentLtv,
        Ltv maxLtv,
        uint256 healthFactorWad
    );

    // -------------------------------------------------------------------------
    // Param structs
    // -------------------------------------------------------------------------

    /// @notice Parameters for opening or increasing a leveraged position (`increasePosition`).
    /// @dev The swap always sells the market's debt to buy its collateral. The trade direction is
    ///      set entirely by the market's (collateral, debt) assignment: the position is long the
    ///      collateral and short the debt. Equity is provided in the collateral currency.
    /// @param adapter The lending adapter that encodes and reads lending protocol calls. Caller-chosen
    ///        with no allowlist: the caller, or the app building the transaction, vets the adapter as
    ///        it vets the market. A hostile adapter reaches only the caller's own account.
    /// @param market The market key: the (collateral, debt) pair defining the margin market plus the
    ///        adapter-specific `data` selecting the venue market (see the adapter's NatSpec for its
    ///        encoding). The pairing sets the trade direction: long the collateral, short the debt.
    ///        Market selection is permissionless, so the caller vets the market it names.
    /// @param equity The amount of collateral the caller contributes as equity, in the collateral
    ///        token's native decimals. Ignored when `msg.value > 0` (native ETH is used instead).
    /// @param collateralToBuy The amount of collateral the route buys (its exact-output amount), in
    ///        the collateral token's native decimals. The router asserts the account received at least
    ///        this much, so it must match the `amountOut` encoded in the route; a route that delivers
    ///        more is accepted, the whole delivery is supplied, and `PositionIncreased.collateralBought`
    ///        reports the delivered amount.
    /// @param maxDebtIn The maximum debt the router flash-takes and lets the Universal Router spend, in
    ///        the debt token's native decimals. Must be non-zero. It is the binding slippage cap (the
    ///        router grants the Universal Router a Permit2 allowance of exactly this much), independent
    ///        of the route's own `amountInMaximum`. Derive it from a quote, not spot price, and keep it
    ///        within the debt token's flash-takeable PoolManager liquidity.
    /// @param universalRouter The Universal Router to route the debt->collateral swap through, supplied
    ///        per call so the caller picks the UR deployment their route targets rather than a fixed
    ///        router immutable. Must be non-zero and expose `executeNested` (Universal Router 2.3.0+).
    /// @param routeCommands The Universal Router command byte string for the debt->collateral swap. The
    ///        route MUST buy `collateralToBuy` collateral exact-output and deliver it to the caller's
    ///        MarginAccount, drawing the input from the router (the payer) via Permit2, and any input
    ///        it does not spend must return to the router in the input currency (change sent to the
    ///        account is swept back and credited, but returning it to the router is the documented
    ///        shape). A route that consumes no input (a free fill, or a swap paid by input that
    ///        already sat on the Universal Router and came back with the change) leaves nothing owed,
    ///        so the borrow is skipped and the position carries no new debt. Built off-chain so the
    ///        caller can source liquidity across v2/v3/v4.
    /// @param routeInputs The per-command ABI-encoded inputs for `routeCommands`.
    /// @param maxLtvAfter The maximum LTV the position may have after the increase (WAD, 1e18 ==
    ///        100%). Because the open sizes on the pool while liquidation uses the venue oracle,
    ///        adverse inclusion can consume the full `maxDebtIn` budget and land the position near
    ///        LLTV; this asserts the resulting oracle-LTV so a caller can bound leverage by health,
    ///        not just by swap input. The cap stays the slippage bound: this rejects an unhealthy
    ///        result, it does not refund what the cap let the route spend. Zero skips the check
    ///        (back-compatible with `maxDebtIn`-only callers).
    /// @param subId A caller-chosen sub-account index allowing one address to hold multiple
    ///        independent positions. The (caller, subId) pair determines the MarginAccount address.
    /// @param deadline A Unix timestamp; the call reverts if `block.timestamp` exceeds this value.
    struct IncreaseParams {
        ILendingAdapter adapter;
        Market market;
        uint256 equity;
        uint128 collateralToBuy;
        uint128 maxDebtIn;
        address universalRouter;
        bytes routeCommands;
        bytes[] routeInputs;
        Ltv maxLtvAfter;
        uint256 subId;
        uint256 deadline;
    }

    /// @notice Parameters for reducing (delevering) or fully closing a position.
    /// @dev Sells collateral to buy and repay `debtToRepay` of debt. A partial decrease keeps the
    ///      position open and shrinks it by the swap's collateral cost and the repaid debt, with
    ///      `maxLtvAfter` asserting the resulting LTV; it requires live debt and reverts
    ///      `NoDebtToRepay` against a debt-free position (exit those with a full close instead).
    ///      Passing `debtToRepay == type(uint256).max`
    ///      instead fully closes the position: it repays all debt, withdraws all collateral, and
    ///      returns the residual (realized PnL) to the caller; a zero-debt position takes a swap-free
    ///      path, and `maxLtvAfter` is ignored on a full close. One state is not expressible here: a
    ///      position holding debt against ZERO collateral (possible only after venue-side changes,
    ///      e.g. a full liquidation leaving dust debt) cannot be fully closed through this flow - the
    ///      zero withdraw amount collides with the `OPEN_DELTA` sentinel and reverts opaquely at the
    ///      venue. Repay such a position through an `execute` plan or the account's own `repay`.
    /// @param adapter The lending adapter (caller-chosen, see `IncreaseParams`).
    /// @param market The market key: the (collateral, debt) pair plus the adapter-specific `data`
    ///        selecting the venue market.
    /// @param debtToRepay The exact amount of debt the route buys and repays (its exact-output amount),
    ///        in the debt token's native decimals, or `type(uint256).max` to fully close. On a full
    ///        close the route must buy AT LEAST the current debt (quote it with a small accrual buffer);
    ///        the router asserts coverage, repays all, and returns any over-bought debt to the caller.
    /// @param maxCollateralIn The maximum collateral the router flash-takes and lets the Universal
    ///        Router spend, in the collateral token's native decimals. Must be non-zero on the swap
    ///        path. It is the binding slippage cap (a Permit2 allowance of exactly this much),
    ///        independent of the route's own `amountInMaximum`. Derive it from a quote; keep it within
    ///        the collateral token's flash-takeable PoolManager liquidity. A zero-debt full close takes
    ///        a swap-free path and ignores it.
    /// @param universalRouter The Universal Router to route the collateral->debt swap through, supplied
    ///        per call so the caller picks the UR deployment their route targets rather than a fixed
    ///        router immutable. Must be non-zero on the swap path and expose `executeNested` (Universal
    ///        Router 2.3.0+). Ignored on a zero-debt full close (swap-free path).
    /// @param routeCommands The Universal Router command byte string for the collateral->debt swap. The
    ///        route MUST buy the target debt exact-output and deliver it to the caller's MarginAccount,
    ///        drawing the input from the router (the payer) via Permit2, and any input it does not
    ///        spend must return to the router in the input currency (change sent to the account is
    ///        swept back and credited, but returning it to the router is the documented shape). A
    ///        partial decrease whose route consumes no input withdraws nothing. Built off-chain so the
    ///        caller can source liquidity across v2/v3/v4. Ignored on a zero-debt full close.
    /// @param routeInputs The per-command ABI-encoded inputs for `routeCommands`.
    /// @param maxLtvAfter The maximum LTV the position may have after a partial decrease (WAD, 1e18 ==
    ///        100%). Must be non-zero for a partial decrease; ignored on a full close. Zero is the
    ///        skip sentinel in `ASSERT_HEALTH`, so a literal zero-LTV bound is unexpressible; the
    ///        nearest expressible bound is 1 wei of LTV.
    /// @param subId The sub-account index identifying which MarginAccount to decrease or close.
    /// @param deadline A Unix timestamp; the call reverts if `block.timestamp` exceeds this value.
    struct DecreaseParams {
        ILendingAdapter adapter;
        Market market;
        uint256 debtToRepay;
        uint128 maxCollateralIn;
        address universalRouter;
        bytes routeCommands;
        bytes[] routeInputs;
        Ltv maxLtvAfter;
        uint256 subId;
        uint256 deadline;
    }

    /// @notice Parameters for adding collateral to an existing position without changing leverage.
    /// @param adapter The lending adapter (caller-chosen, see `IncreaseParams`).
    /// @param market The market key: the (collateral, debt) pair plus the adapter-specific `data`
    ///        selecting the venue market.
    /// @param amount The amount of collateral to add, in the collateral token's native decimals.
    ///        Ignored when `msg.value > 0` (native ETH is wrapped and used instead).
    /// @param subId The sub-account index identifying which MarginAccount receives the collateral.
    ///        The account is deployed if it does not yet exist.
    /// @param deadline A Unix timestamp; the call reverts if `block.timestamp` exceeds this value.
    struct AddCollateralParams {
        ILendingAdapter adapter;
        Market market;
        uint256 amount;
        uint256 subId;
        uint256 deadline;
    }

    // -------------------------------------------------------------------------
    // External functions
    // -------------------------------------------------------------------------

    /// @notice Opens or adds to a leveraged position for the caller, deploying their MarginAccount if
    ///         needed. Equity is ERC-20 collateral pulled via Permit2, or native ETH sent as
    ///         `msg.value` (which the router wraps to WETH; the market collateral must then be WETH).
    ///         When `msg.value` is non-zero it is used as the equity and `params.equity` is ignored.
    ///         A deployment without WETH9 has no native path and reverts `NativeNotSupported`.
    ///         Calling again on an account that already holds a position adds leverage to it; set
    ///         `equity` to zero and send no value for a pure leverage increase with no new equity.
    /// @param params See `IncreaseParams`.
    /// @return account The caller's MarginAccount holding the position.
    function increasePosition(IncreaseParams calldata params) external payable returns (address account);

    /// @notice Reduces the caller's position by repaying `debtToRepay` (funded by selling collateral),
    ///         or fully closes it when `debtToRepay == type(uint256).max` (repay all, withdraw all,
    ///         and return the residual realized PnL to the caller). A partial decrease keeps the
    ///         position open and enforces `params.maxLtvAfter`; a full close ignores it.
    /// @dev The adapter is caller-chosen, as on every flow. This is safe for everyone else because
    ///      the flow operates only on the caller's own account: the MarginAccount calls only the
    ///      adapter's declared `lendingProtocol()`, acts as its own `onBehalf`, and validates the
    ///      receiver it is handed, but it trusts the recipient the adapter encodes into the venue
    ///      call (see `ILendingAdapter`), so a hostile adapter can move the collateral of the caller
    ///      who named it, and nothing else. Vet the adapter as you vet the market.
    /// @param params See `DecreaseParams`.
    /// @return account The caller's MarginAccount.
    /// @dev Payable only so it can sit in a `multicall` batch that carries native value for another
    ///      call: `multicall` delegatecalls every element with the batch's `msg.value`. This function
    ///      never reads `msg.value`, and native value sent to it directly stays on the router, where a
    ///      later plan can sweep it.
    function decreasePosition(DecreaseParams calldata params) external payable returns (address account);

    /// @notice Adds collateral to the caller's position without changing debt, deploying their
    ///         MarginAccount if needed. Collateral is pulled via Permit2, or sent as native ETH
    ///         (wrapped to WETH; the market collateral must then be WETH). A deployment without
    ///         WETH9 has no native path and reverts `NativeNotSupported`.
    /// @param params See `AddCollateralParams`.
    /// @return account The caller's MarginAccount.
    function addCollateral(AddCollateralParams calldata params) external payable returns (address account);

    /// @notice The deterministic MarginAccount address for a given owner and subId, whether or not
    ///         the account has been deployed yet.
    /// @param owner The account owner whose address is used in the CREATE2 salt.
    /// @param subId The sub-account index.
    /// @return The predicted MarginAccount clone address.
    function accountOf(address owner, uint256 subId) external view returns (address);

    /// @notice The gas every position read (`ILendingAdapter.describePosition`, made after a venue
    ///         action to fill the position events) is given, whatever the transaction's gas limit. A
    ///         read that needs more is skipped and the action completes without its events; a limit
    ///         that cannot fund it reverts `GasLimitTooLow` before the read.
    /// @dev Twice the dearest single-position read measured on mainnet with the venue state warm and
    ///      the oracle feeds cold, as a curated action leaves them (Aave v3, about 106k gas), rounded
    ///      up to 50k. That also covers the same read with nothing warm (about 161k) and one more
    ///      ordinary Aave reserve on the account. A reserve with a pathological price source (one
    ///      whose adapter converts through a vault) can cost more than the whole budget on its own.
    function POSITION_READ_GAS() external view returns (uint256);

    /// @notice The gas kept back for the events emitted after a position read, so that a read which
    ///         fits always leaves enough for them.
    /// @dev Twice the dearest post-read path (`addCollateral`'s `PositionUpdated` and
    ///      `CollateralAdded` with a 96-byte market key, about 10.3k gas), rounded up to 5k.
    function POSITION_EVENT_GAS() external view returns (uint256);

    /// @notice Executes an arbitrary plan of v4 routing and margin actions atomically in one
    ///         PoolManager unlock. The general-purpose counterpart to the curated entry points:
    ///         any composition the interpreter supports (swap, settle, take, wrap/unwrap/sweep,
    ///         and the account-scoped margin actions) runs as a single flash-accounted sequence.
    ///         `unlockData` is `abi.encode(bytes actions, bytes[] params)`, where `actions` is the
    ///         packed opcode string and `params[i]` is the encoded parameters for `actions[i]`.
    ///
    ///         Composing plans safely (the curated entry points enforce these for you; `execute`
    ///         does not):
    ///
    ///         1. Active account: open each account-scoped section with `SET_ACCOUNT(subId)`. The
    ///            account is always derived from the authenticated caller, never from calldata, so
    ///            a plan can only touch the caller's own accounts. The active account is cleared
    ///            when the call returns.
    ///         2. No entry validation: `execute` enforces no slippage, health, or fill bounds.
    ///            Encode `amountInMaximum`/`amountOutMinimum` on swaps, `ASSERT_ACCOUNT_BALANCE`
    ///            after a `ROUTE_SWAP`, and `ASSERT_HEALTH` yourself. A native v4 exact-output swap
    ///            is already all-or-nothing (`V4ExactOutputUnfilled`). The curated entry points
    ///            remain the guard-railed path.
    ///         3. Health: append `ASSERT_HEALTH` per touched (account, market), after each
    ///            `SET_ACCOUNT` section, not once at the end. A trailing assert only checks the
    ///            last active account.
    ///         4. Residuals: a plan MUST net the router to zero. Terminate with `SWEEP` for every
    ///            currency the plan may leave on the router. Balances left behind are claimable by
    ///            the next caller and are not protocol-protected.
    ///         5. Adapter trust: every account action takes a caller-chosen adapter, with no
    ///            allowlist. A hostile adapter reaches only the caller's own account, which item 7
    ///            already makes the plan builder's responsibility.
    ///         6. Zero amounts: an encoded `0` (`OPEN_DELTA`) means something different per opcode.
    ///            `ACCOUNT_SUPPLY_COLLATERAL` resolves it to the account's whole collateral balance,
    ///            `ACCOUNT_BORROW` and `ACCOUNT_WITHDRAW_COLLATERAL` to the router's current delta
    ///            with the pool (what the swap owes), and `ACCOUNT_REPAY` to the account's whole
    ///            debt-token balance, reverting `ZeroAmount` when that is empty. `ACCOUNT_SWEEP` and
    ///            `ASSERT_ACCOUNT_BALANCE` take `0` literally (a zero sweep moves nothing; a zero
    ///            floor always passes), `ASSERT_HEALTH` treats a zero bound as "skip the check", and
    ///            `PULL_TO_ACCOUNT` reverts `ZeroAmount` on `0`. `CONTRACT_BALANCE` is honored only
    ///            on the router-balance path of `PULL_TO_ACCOUNT`. That opcode does not inspect the
    ///            currency: `address(0)` on the router-balance path forwards native value to the
    ///            account, which holds it until the owner sweeps it (no adapter takes native
    ///            collateral), and a currency with no code on the Permit2 path moves nothing while
    ///            the pull succeeds, because Permit2 does not check for code. Wrap native value to
    ///            WETH before anything a venue will use (on a deployment without WETH9, `WRAP` and
    ///            `UNWRAP` revert `NativeNotSupported`).
    ///         7. Signing an `execute` plan is equivalent to handing over the sub-account: a
    ///            malicious plan can borrow to the market maximum, withdraw all collateral, and
    ///            direct everything to an arbitrary address, with no token approval required (the
    ///            router is the account manager) - strictly worse than a token approval. Never
    ///            execute plans from untrusted builders; frontends must build the calldata.
    ///         8. Events: `execute` plans emit account-level events (`CollateralSupplied`,
    ///            `CollateralWithdrawn`, `Borrowed`, `Repaid`, `Swept`, `AccountCreated`) plus a
    ///            best-effort `PositionUpdated` snapshot after every supply, withdraw, borrow, and
    ///            repay action. They do not emit the richer delta-carrying events
    ///            (`PositionIncreased`, `PositionDecreased`, `CollateralAdded`) reserved for the
    ///            curated entry points.
    ///
    /// @param unlockData `abi.encode(bytes actions, bytes[] params)` describing the plan.
    /// @param deadline The Unix timestamp after which the call reverts `DeadlinePassed`.
    function execute(bytes calldata unlockData, uint256 deadline) external payable;

    /// @notice Deploys the MarginAccount owned by `owner` for `subId` if it does not yet exist,
    ///         returning its address. Idempotent: a repeat call returns the existing account.
    ///         Permissionless: anyone may deploy any owner's account, and the owner is bound into
    ///         the CREATE2 salt, so a third-party deploy cannot change who owns it.
    /// @param owner The account owner baked into the clone.
    /// @param subId The sub-account index.
    /// @return account The deployed (or already-existing) account address.
    /// @dev Payable only so it can sit in a `multicall` batch that carries native value for another
    ///      call: `multicall` delegatecalls every element with the batch's `msg.value`. This function
    ///      never reads `msg.value`, and native value sent to it directly stays on the router, where a
    ///      later plan can sweep it.
    function createAccount(address owner, uint256 subId) external payable returns (address account);
}
