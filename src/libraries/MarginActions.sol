// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title MarginActions
/// @author Uniswap Labs
/// @notice Action opcodes specific to margin operations, dispatched by `MarginRouter._handleAction`.
///         The v4-periphery Actions space currently ends at `0x19`. Rather than packing margin
///         opcodes immediately against it, they start at `0x30`, leaving `0x1a`-`0x2f` free for
///         future core Actions (swap, settle, take, and similar) to grow into without colliding
///         with the margin range. Opcodes below `0x30` fall through to the inherited V4Router
///         handlers (swap, settle, take), except `SWEEP`/`WRAP`/`UNWRAP` which V4Router does not
///         handle and `MarginRouter` intercepts with PositionManager-identical semantics; opcodes
///         at or above `0x30` are handled exclusively by the margin router, which matches them by
///         explicit membership (`isAccountScoped`), never by range.
///
///         There is no market/swap reconciliation opcode: the router's fixed flows pin the swap input to a
///         market currency and assert the bought output landed in the account (via
///         `ASSERT_ACCOUNT_BALANCE`), so a pool/market mismatch cannot reach the lending legs.
library MarginActions {
    /// @notice Instructs the account to supply collateral to the lending protocol. An amount of
    ///         `0` (`OPEN_DELTA`) supplies the account's whole collateral balance.
    ///         Decoded with `MarginCalldataDecoder.decodeAdapterMarketAmount`.
    uint256 internal constant ACCOUNT_SUPPLY_COLLATERAL = 0x30;

    /// @notice Instructs the account to withdraw collateral from the lending protocol. An amount of
    ///         `0` (`OPEN_DELTA`) withdraws exactly the router's current collateral delta with the
    ///         pool, i.e. what the swap owes.
    ///         Decoded with `MarginCalldataDecoder.decodeAdapterMarketAmountReceiver`.
    uint256 internal constant ACCOUNT_WITHDRAW_COLLATERAL = 0x31;

    /// @notice Instructs the account to borrow debt from the lending protocol. An amount of `0`
    ///         (`OPEN_DELTA`) borrows exactly the router's current debt-token delta with the pool,
    ///         i.e. what the swap owes.
    ///         Decoded with `MarginCalldataDecoder.decodeAdapterMarketAmountReceiver`.
    uint256 internal constant ACCOUNT_BORROW = 0x32;

    /// @notice Instructs the account to repay debt to the lending protocol. An amount of `0`
    ///         (`OPEN_DELTA`) repays the account's whole balance of the debt token and reverts
    ///         `ZeroAmount` when that balance is empty; `type(uint256).max` repays the full debt,
    ///         resolved by the adapter in the venue's own terms.
    ///         Decoded with `MarginCalldataDecoder.decodeAdapterMarketAmount`.
    uint256 internal constant ACCOUNT_REPAY = 0x33;

    /// @notice Instructs the account to sweep a token balance to a recipient. The amount is literal:
    ///         `0` sweeps nothing.
    ///         Decoded with `MarginCalldataDecoder.decodeSweep`.
    uint256 internal constant ACCOUNT_SWEEP = 0x34;

    /// @notice Asserts that the position's current LTV does not exceed a caller-supplied bound,
    ///         reverting `PositionUnhealthy` if it does. Decoded with
    ///         `MarginCalldataDecoder.decodeHealthCheck`.
    uint256 internal constant ASSERT_HEALTH = 0x35;

    // 0x36 is vacant. It held a router-credit fill assertion that V4Router's own exact-output guard
    // (`V4ExactOutputUnfilled`) made redundant. The slot is not reused, so a plan still encoding it
    // reverts `UnsupportedAction` instead of silently running a different action.

    /// @notice Sets the active account for the subsequent account-scoped actions in an `execute`
    ///         plan, deploying it if it does not yet exist. The account is always derived from the
    ///         authenticated caller and the decoded `subId`, never from a caller-supplied address,
    ///         so a plan can only ever operate on the caller's own accounts. May appear multiple
    ///         times in one plan to drive multiple sub-accounts (e.g. cross-account migration).
    ///         Decoded with `MarginCalldataDecoder.decodeSubId`.
    uint256 internal constant SET_ACCOUNT = 0x37;

    /// @notice Transfers a token into the active account: pulled from the caller via Permit2 when
    ///         `payerIsUser` is true, or moved from the router's own balance when false. Enables
    ///         repay-from-wallet and native-equity flows (native value wrapped by a preceding `WRAP`,
    ///         then moved from the router's balance). An encoded `0` amount reverts `ZeroAmount`
    ///         (the account-scoped opcodes above resolve `0` per opcode instead);
    ///         `CONTRACT_BALANCE` is honored only on the router-balance path. The currency is not
    ///         inspected: `address(0)` on the router-balance path forwards native value to the
    ///         account, and a currency with no code on the Permit2 path moves nothing while the pull
    ///         succeeds, as Permit2 does not check for code. Decoded with
    ///         `MarginCalldataDecoder.decodePull`.
    uint256 internal constant PULL_TO_ACCOUNT = 0x38;

    /// @notice Routes the position swap through the Universal Router instead of a single v4 pool, so a
    ///         plan can source liquidity across v2/v3/v4. The router flash-takes up to `maxIn` of the
    ///         input currency from the PoolManager, funds the Universal Router to pull exactly what it
    ///         spends (via a scoped Permit2 allowance), runs the caller-built UR command plan (which
    ///         must deliver the output to the active account), then settles the unspent flash-take
    ///         back. What the route spent is what Permit2 pulled from the router; input returned to the
    ///         router during the call (or, when the plan has an active account, delivered to that
    ///         account and swept back) is credited against it. The router's remaining debt in the
    ///         input currency then equals exactly what the route cost, so a downstream borrow/settle
    ///         nets via `OPEN_DELTA` exactly as a native v4 swap would. A route should return its
    ///         unspent input to the router (`MSG_SENDER`); in a plan that has no active account yet
    ///         (before `SET_ACCOUNT`) it must. A balance the route leaves on the Universal Router itself
    ///         (for example the excess of an exact-input leg that funds an exact-output leg) is
    ///         neither counted nor protected: anyone can take it through the Universal Router's
    ///         public `SWEEP`, so a route must leave nothing there. `maxIn` of `type(uint160).max` is
    ///         rejected. Decoded
    ///         with `MarginCalldataDecoder.decodeRouteSwap`.
    uint256 internal constant ROUTE_SWAP = 0x39;

    /// @notice Asserts that the active account's ABSOLUTE balance of a currency is at least a
    ///         minimum, reverting `IncompleteFill` otherwise. A `0` minimum always passes. A floor,
    ///         not a fill delta: any balance
    ///         the account already holds counts toward the minimum. The router's fixed flows turn it into a
    ///         swap-delta guarantee by setting the minimum to the account's pre-unlock balance plus
    ///         the amount the route must deliver; a hand-built plan gets a delta guarantee only from
    ///         how it computes the minimum (see the integration guide), never from the action
    ///         itself. Decoded with `MarginCalldataDecoder.decodeFillCheck`.
    uint256 internal constant ASSERT_ACCOUNT_BALANCE = 0x3a;

    /// @notice True for the opcodes that act on the active account and therefore need a preceding
    ///         `SET_ACCOUNT` in an `execute` plan. Listed one by one rather than as a range, so
    ///         adding an opcode means deciding here whether it is account-scoped.
    /// @param action The opcode to classify.
    /// @return True if `action` is an account-scoped margin opcode.
    function isAccountScoped(uint256 action) internal pure returns (bool) {
        return action == ACCOUNT_SUPPLY_COLLATERAL || action == ACCOUNT_WITHDRAW_COLLATERAL || action == ACCOUNT_BORROW
            || action == ACCOUNT_REPAY || action == ACCOUNT_SWEEP || action == ASSERT_HEALTH
            || action == PULL_TO_ACCOUNT || action == ASSERT_ACCOUNT_BALANCE;
    }
}
