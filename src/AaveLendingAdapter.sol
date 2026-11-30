// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {ILendingAdapter} from "./interfaces/ILendingAdapter.sol";
import {IPool} from "./interfaces/external/aave/IPool.sol";
import {IPoolAddressesProvider} from "./interfaces/external/aave/IPoolAddressesProvider.sol";
import {IPoolDataProvider} from "./interfaces/external/aave/IPoolDataProvider.sol";
import {PositionAmountResolver} from "./base/PositionAmountResolver.sol";
import {Call} from "./types/Call.sol";
import {Market} from "./types/Market.sol";
import {Ltv, toLtv} from "./types/Ltv.sol";
import {Units} from "./libraries/Units.sol";
import {PositionData} from "./types/PositionData.sol";

/// @title AaveLendingAdapter
/// @author Uniswap Labs
/// @notice A singleton, stateless `ILendingAdapter` over the Aave v3 Pool. Aave keys a market by the
///         asset pair alone, so `Market.data` MUST be empty; any `(collateral, debt)` pair whose two
///         assets are live Aave reserves is routable. Encode and read logic delegates to the Aave Pool
///         and the protocol data provider, except the current-LTV ratio, which is computed locally over
///         Aave's account-level totals (max LTV and the health factor are read from the protocol).
///         Each encoded call is executed by a `MarginAccount` as itself, so the Aave `onBehalfOf` is
///         always the account and no delegated authorization is needed. The motivating use case is a
///         short ETH position: supply USDC as collateral and borrow WETH.
/// @dev    Design and trust notes:
///         - The Pool is resolved once from the addresses provider and held immutably: it is a proxy
///           with a stable address across Aave upgrades. The protocol data provider is NOT cached; it
///           is resolved from the addresses provider on each use, because Aave's `setPoolDataProvider`
///           can repoint it to a new, non-proxied address, and caching would strand the adapter on a
///           deregistered provider (this adapter has no setter and is not upgradeable).
///         - The adapter only encodes calls; it never holds funds or moves tokens. The executing
///           `MarginAccount` performs a regular call (never a delegatecall) against
///           `lendingProtocol()` and validates the `to` it is handed, but it does not decode this
///           calldata, so THIS ADAPTER is what guarantees the value is zero, `onBehalfOf` is the
///           account, and a withdrawal's `to` is the passed `receiver`.
///         - Aave's `borrow` has no receiver: it delivers the borrowed asset to the caller (the
///           account), which forwards it to the validated receiver. `withdraw` honors its `to`
///           recipient and `repay` is encoded directly. Only variable-rate debt is used.
///         - Borrowing capacity and liquidation are enforced by Aave at call time; this adapter adds
///           no independent oracle. `currentLtvWad` and `positionOf` read Aave's ACCOUNT-LEVEL state
///           (Aave tracks health and reserve balances across the whole account, not per
///           `(collateral, debt)` pair), so they equal the position's values only when the account
///           holds a single Aave position on this Pool. This is a USAGE REQUIREMENT, not a
///           router-enforced invariant: each Aave position must use its own `(owner, subId)` account.
///           Co-locating two of this Pool's markets under one `subId` blends the reads and can make a
///           close/decrease revert or withdraw collateral still backing another debt. Use a distinct
///           `subId` per Aave position.
///         - Anyone can `supply` any reserve on the account's behalf, and Aave enables a non-isolated
///           first supply as collateral, so a third party can add a collateral reserve the owner never
///           chose. `currentLtvWad` therefore reports the account's debt against its collateral ON THE
///           MARKET COLLATERAL'S LIQUIDATION-THRESHOLD SCALE (`collateralThreshold / healthFactor`),
///           never below the plain value ratio, so a reserve with a lower threshold counts only for
///           what Aave's own health factor gives it and cannot pull the read under a caller's bound.
///           A position reads at `maxLtvWad` exactly when Aave would liquidate it.
///         - Market selection is permissionless but venue-validated: every `encode*` and read reverts
///           `MarketNotSupported` for a pair whose collateral or debt is not a live Aave reserve, and
///           `InvalidMarketData` for non-empty `data`, never returning a silent default market.
/// @custom:security-contact security@uniswap.org
contract AaveLendingAdapter is ILendingAdapter, PositionAmountResolver {
    // Aave interest rate mode for variable-rate debt (1 = stable, deprecated; 2 = variable).
    uint256 private constant VARIABLE_RATE = 2;

    /// @notice The Aave v3 Pool, resolved from the addresses provider at construction. The single
    ///         call target for every market this adapter routes: `lendingProtocol()` returns it, and
    ///         the account runs every encoded call against it. The Pool is a proxy with a stable
    ///         address, so caching it is safe.
    IPool public immutable pool;

    /// @notice The Aave v3 PoolAddressesProvider. The protocol data provider is resolved from it on
    ///         each use (see `dataProvider`) rather than cached, so an Aave data-provider redeployment
    ///         is tracked automatically.
    IPoolAddressesProvider public immutable addressesProvider;

    /// @dev Thrown when the addresses provider resolves the Pool or the data provider to the zero
    ///      address at construction.
    error ZeroAddress();

    /// @dev Thrown when `encodeWithdrawCollateral` is called with an `account` that is not the caller.
    ///      Aave's withdraw burns the caller's own aTokens (there is no `onBehalfOf`), so the encoder
    ///      only ever produces a withdrawal for the account that calls it.
    /// @param account The account argument supplied to the encoder.
    /// @param caller The actual caller (`msg.sender`).
    error AccountMismatch(address account, address caller);

    /// @param provider The Aave v3 PoolAddressesProvider for the target market. The Pool (a proxy
    ///        with a stable address across Aave upgrades) is resolved from it and stored immutably.
    ///        The protocol data provider is a plain, replaceable address Aave can repoint, so it is
    ///        never stored: it is re-resolved from this provider on each use (see `dataProvider`).
    constructor(IPoolAddressesProvider provider) {
        address pool_ = provider.getPool();
        // resolve the data provider once only to sanity-check the provider is wired; it is re-resolved
        // on each use rather than cached (Aave can repoint it), see `dataProvider`
        if (pool_ == address(0) || provider.getPoolDataProvider() == address(0)) revert ZeroAddress();
        pool = IPool(pool_);
        addressesProvider = provider;
    }

    /// @inheritdoc ILendingAdapter
    function lendingProtocol() external view returns (address) {
        return address(pool);
    }

    /// @notice The Aave v3 protocol data provider, resolved fresh from the addresses provider on each
    ///         call. Unlike the Pool, Aave's data provider is not a stable proxy: `setPoolDataProvider`
    ///         can overwrite it with a new, non-proxied address, so caching it would strand the adapter
    ///         on a deregistered provider. Backs the reserve-token and reserve-config reads.
    /// @return The current Aave v3 protocol data provider.
    function dataProvider() public view returns (IPoolDataProvider) {
        return IPoolDataProvider(addressesProvider.getPoolDataProvider());
    }

    /// @inheritdoc ILendingAdapter
    /// @dev True when `data` is empty and both assets are live Aave reserves (non-zero receipt tokens).
    function isSupportedMarket(Market calldata market) external view returns (bool) {
        if (market.data.length != 0) return false;
        (address aCollateral, address vDebt) = _reserveTokens(market);
        return aCollateral != address(0) && vDebt != address(0);
    }

    /// @inheritdoc ILendingAdapter
    /// @dev Encodes `IPool.supply` with `onBehalfOf = account` and referral code 0, followed by an
    ///      explicit `setUserUseReserveAsCollateral(collateral, true)`. Aave does not reliably
    ///      auto-enable a supplied reserve as collateral: `executeSupply` sets the flag only on the
    ///      account's FIRST supply of the reserve, so any prior aToken balance (including an
    ///      unsolicited dust transfer to the deterministic account address) would leave later supplies
    ///      unflagged and the borrow unbacked. The enable acts on the calling account (the account
    ///      executing the sequence) and is idempotent.
    function encodeSupplyCollateral(address account, Market calldata market, uint256 amount)
        external
        view
        returns (Call[] memory calls)
    {
        _resolve(market);
        calls = new Call[](2);
        calls[0] = Call({
            value: 0, data: abi.encodeCall(IPool.supply, (Currency.unwrap(market.collateral), amount, account, 0))
        });
        calls[1] = Call({
            value: 0,
            data: abi.encodeCall(IPool.setUserUseReserveAsCollateral, (Currency.unwrap(market.collateral), true))
        });
    }

    /// @inheritdoc ILendingAdapter
    /// @dev Encodes `IPool.withdraw` with `to = receiver`. Aave's withdraw honors the `to` recipient
    ///      directly, so the account does not need to forward. The `receiver` is validated by
    ///      `MarginAccount` before executing. Aave's withdraw burns the caller's own aTokens rather
    ///      than an `onBehalfOf` position, so `account` must be the caller; this binds the otherwise
    ///      unused parameter and asserts the encoder only produces a withdrawal for the account that
    ///      calls it (the `MarginAccount` always passes its own address).
    function encodeWithdrawCollateral(address account, Market calldata market, uint256 amount, address receiver)
        external
        view
        returns (Call[] memory calls)
    {
        _resolve(market);
        if (account != msg.sender) revert AccountMismatch(account, msg.sender);
        calls = new Call[](1);
        calls[0] = Call({
            value: 0, data: abi.encodeCall(IPool.withdraw, (Currency.unwrap(market.collateral), amount, receiver))
        });
    }

    /// @inheritdoc ILendingAdapter
    /// @dev Encodes `IPool.borrow` in variable-rate mode with `onBehalfOf = account`. Aave's borrow
    ///      has no receiver: the borrowed asset is delivered to the caller (the account), which
    ///      forwards it to the receiver it validates.
    function encodeBorrow(address account, Market calldata market, uint256 amount)
        external
        view
        returns (Call[] memory calls)
    {
        _resolve(market);
        calls = new Call[](1);
        calls[0] = Call({
            value: 0,
            data: abi.encodeCall(IPool.borrow, (Currency.unwrap(market.debt), amount, VARIABLE_RATE, 0, account))
        });
    }

    /// @inheritdoc ILendingAdapter
    /// @dev Encodes `IPool.repay` in variable-rate mode with `onBehalfOf = account`, forwarding
    ///      `amount` unchanged: the Pool caps a payment above the debt at the debt, and treats
    ///      `amount == type(uint256).max` as its own repay-all value, so either repays the account's
    ///      full variable debt including accrued interest, leaving no dust. When the account holds no
    ///      variable debt, encodes no calls instead: Aave's `repay` reverts `NoDebtOfSelectedType` on a debt-free
    ///      account, and the no-op keeps a generic repay-then-withdraw exit plan runnable against a
    ///      debt-free position.
    function encodeRepay(address account, Market calldata market, uint256 amount)
        external
        view
        returns (Call[] memory calls)
    {
        (, address vDebt) = _resolve(market);
        if (IERC20(vDebt).balanceOf(account) == 0) return new Call[](0);
        calls = new Call[](1);
        calls[0] = Call({
            value: 0, data: abi.encodeCall(IPool.repay, (Currency.unwrap(market.debt), amount, VARIABLE_RATE, account))
        });
    }

    /// @inheritdoc ILendingAdapter
    /// @dev `collateralAmount` is the account's aToken balance for the collateral reserve and
    ///      `debtAmount` is its variable debt token balance for the debt reserve. Both Aave receipt
    ///      tokens rebase with accrued interest, so their `balanceOf` already reflects the current
    ///      obligation.
    function positionOf(address account, Market memory market)
        public
        view
        override(ILendingAdapter, PositionAmountResolver)
        returns (uint256 collateralAmount, uint256 debtAmount)
    {
        (address aCollateral, address vDebt) = _resolve(market);
        collateralAmount = IERC20(aCollateral).balanceOf(account);
        debtAmount = IERC20(vDebt).balanceOf(account);
    }

    /// @inheritdoc ILendingAdapter
    /// @dev Reads the collateral reserve's liquidation threshold (the Aave analog of Morpho's
    ///      `lltv`), in basis points, and converts it to a WAD-scaled `Ltv`. Uses the liquidation
    ///      threshold, not the `ltv` (max-borrow) field.
    function maxLtvWad(Market calldata market) external view returns (Ltv) {
        _resolve(market);
        return _thresholdToLtv(_collateralThresholdBps(market.collateral));
    }

    /// @inheritdoc ILendingAdapter
    /// @dev Computes the current LTV from Aave's account-level `getUserAccountData`, whose totals are
    ///      denominated in the protocol's USD base currency, so the collateral/debt decimal difference
    ///      of a short needs no special handling. The ratio is `totalDebtBase / totalCollateralBase`
    ///      (rounded up) placed on the market collateral's liquidation-threshold scale: when the
    ///      account's collateral-weighted threshold is below the collateral reserve's, the ratio is
    ///      scaled by `collateralThreshold / accountThreshold`, which equals
    ///      `collateralThreshold / healthFactor`; see `_currentLtv`. Returns `type(uint256).max` (as
    ///      an `Ltv`) when there is debt but zero collateral, and 0 when the account has no variable
    ///      debt in this market's debt reserve, checked before `getUserAccountData` so no price is
    ///      consulted (Aave needs none to exit a debt-free position). This is ACCOUNT-LEVEL: it equals
    ///      the position LTV only when the account holds a single Aave position on this Pool.
    ///      Co-locating multiple Aave markets under one `(owner, subId)`, or supplying/borrowing extra
    ///      reserves via the owner escape hatch, blends every reserve into these totals. The router
    ///      does NOT enforce one position per account; callers must use a distinct `subId` per Aave
    ///      position.
    /// @param market Must name two live reserves (only the key is validated; the account's full Aave
    ///        position determines the totals).
    function currentLtvWad(address account, Market calldata market) external view returns (Ltv) {
        (, address vDebt) = _resolve(market);
        if (IERC20(vDebt).balanceOf(account) == 0) return toLtv(0);
        (uint256 totalCollateralBase, uint256 totalDebtBase,, uint256 accountThresholdBps,,) =
            pool.getUserAccountData(account);
        return _currentLtv(
            totalDebtBase, totalCollateralBase, accountThresholdBps, _collateralThresholdBps(market.collateral)
        );
    }

    /// @inheritdoc ILendingAdapter
    /// @dev Composes the aToken/variable-debt balances with a single account-level
    ///      `getUserAccountData` read, so the health factor is Aave's own (liquidation-threshold
    ///      weighted) value rather than a re-derivation. `maxLtv` is the market collateral's own
    ///      liquidation threshold (what `maxLtvWad` returns) and `currentLtv` is on that same scale
    ///      (what `currentLtvWad` returns), so the pair agrees with the router's health check and
    ///      `maxLtv / currentLtv` equals Aave's health factor whenever a lower-threshold reserve is
    ///      present. Both are account-level: they equal the position's values only when the account
    ///      holds a single Aave position on this Pool (one position per `subId`); see the
    ///      contract-level notes.
    function describePosition(address account, Market calldata market)
        external
        view
        returns (PositionData memory data)
    {
        (address aCollateral, address vDebt) = _resolve(market);
        uint256 collateralThresholdBps = _collateralThresholdBps(market.collateral);
        (uint256 totalCollateralBase, uint256 totalDebtBase,, uint256 accountThresholdBps,, uint256 healthFactor) =
            pool.getUserAccountData(account);
        data = PositionData({
            collateralAmount: IERC20(aCollateral).balanceOf(account),
            debtAmount: IERC20(vDebt).balanceOf(account),
            maxLtv: _thresholdToLtv(collateralThresholdBps),
            currentLtv: _currentLtv(totalDebtBase, totalCollateralBase, accountThresholdBps, collateralThresholdBps),
            healthFactorWad: healthFactor
        });
    }

    /// @notice Validates a market key against the live Pool and returns the reserves' receipt tokens
    ///         for reuse. Reverts `InvalidMarketData` for non-empty `data` (Aave keys markets by the
    ///         asset pair alone) and `MarketNotSupported` unless both assets are live reserves.
    /// @param market The market key to validate.
    /// @return aCollateral The collateral reserve's aToken.
    /// @return vDebt The debt reserve's variable debt token.
    function _resolve(Market memory market) internal view returns (address aCollateral, address vDebt) {
        if (market.data.length != 0) revert InvalidMarketData(market.data.length);
        (aCollateral, vDebt) = _reserveTokens(market);
        if (aCollateral == address(0) || vDebt == address(0)) {
            revert MarketNotSupported(market.collateral, market.debt);
        }
    }

    /// @notice The account's aToken (collateral) and variable-debt-token (debt) addresses for the
    ///         market's reserves, read from the protocol data provider. Zero for an asset that is not
    ///         an Aave reserve.
    /// @param market The market whose reserve receipt tokens are resolved.
    /// @return aCollateral The collateral reserve's aToken.
    /// @return vDebt The debt reserve's variable debt token.
    function _reserveTokens(Market memory market) internal view returns (address aCollateral, address vDebt) {
        IPoolDataProvider dp = dataProvider();
        (aCollateral,,) = dp.getReserveTokensAddresses(Currency.unwrap(market.collateral));
        (,, vDebt) = dp.getReserveTokensAddresses(Currency.unwrap(market.debt));
    }

    /// @notice The market collateral reserve's liquidation threshold, in basis points, from the live
    ///         reserve configuration.
    /// @param collateral The market's collateral asset.
    /// @return thresholdBps The reserve's liquidation threshold (1e4 == 100%).
    function _collateralThresholdBps(Currency collateral) internal view returns (uint256 thresholdBps) {
        (,, thresholdBps,,,,,,,) = dataProvider().getReserveConfigurationData(Currency.unwrap(collateral));
    }

    /// @notice Current LTV from Aave's account-level base-currency totals, on the market collateral's
    ///         liquidation-threshold scale. `type(uint256).max` when there is debt against zero
    ///         collateral (or against collateral Aave weights at zero); zero when there is no debt.
    /// @dev Aave liquidates on the threshold-weighted collateral sum, not on the full-value total
    ///      that `totalCollateralBase` reports, and anyone can supply a reserve on the account's
    ///      behalf. A reserve with a lower threshold than the market collateral's adds its whole value
    ///      to the total while barely moving the health factor, so the plain ratio would understate
    ///      the distance to liquidation and a third party could pull it under a caller's bound. When
    ///      the account's weighted threshold is below the collateral's, the ratio is rescaled by
    ///      `collateralThreshold / accountThreshold`, which equals `collateralThreshold / healthFactor`
    ///      and puts the read on the same scale as `maxLtvWad`. The result is never below the plain
    ///      ratio: a single-collateral account, or one whose extra reserves carry a higher threshold
    ///      (an eMode category included), keeps the plain ratio, which is the conservative value
    ///      there. Aave floors the weighted threshold to a basis point, which only rounds this up.
    /// @param totalDebtBase The account's total debt in Aave's base currency.
    /// @param totalCollateralBase The account's total collateral in Aave's base currency.
    /// @param accountThresholdBps The account's collateral-weighted liquidation threshold (1e4 == 100%).
    /// @param collateralThresholdBps The market collateral reserve's liquidation threshold (1e4 == 100%).
    /// @return The current LTV as an `Ltv` (WAD, 1e18 == 100%).
    function _currentLtv(
        uint256 totalDebtBase,
        uint256 totalCollateralBase,
        uint256 accountThresholdBps,
        uint256 collateralThresholdBps
    ) internal pure returns (Ltv) {
        if (totalDebtBase == 0) return toLtv(0);
        if (totalCollateralBase == 0) return toLtv(type(uint256).max);
        // every division rounds up so a position at the bound is never certified by a floored ratio
        if (accountThresholdBps >= collateralThresholdBps) {
            return toLtv(Math.mulDiv(totalDebtBase, Units.WAD, totalCollateralBase, Math.Rounding.Ceil));
        }
        // collateral that Aave weights at zero backs nothing: the account is liquidatable
        if (accountThresholdBps == 0) return toLtv(type(uint256).max);
        // base-currency totals are 8-decimal USD and thresholds are at most 1e4, so neither product
        // can overflow before mulDiv's full-precision path
        return toLtv(
            Math.mulDiv(
                totalDebtBase * collateralThresholdBps,
                Units.WAD,
                totalCollateralBase * accountThresholdBps,
                Math.Rounding.Ceil
            )
        );
    }

    /// @notice Converts an Aave liquidation threshold (basis points) to a WAD-scaled `Ltv`.
    /// @param thresholdBps The liquidation threshold in basis points (1e4 == 100%).
    /// @return The threshold as an `Ltv` (WAD, 1e18 == 100%).
    function _thresholdToLtv(uint256 thresholdBps) internal pure returns (Ltv) {
        return toLtv(thresholdBps * Units.WAD / Units.BPS);
    }
}
