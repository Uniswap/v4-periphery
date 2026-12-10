// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {ILendingAdapter} from "./interfaces/ILendingAdapter.sol";
import {IComet} from "./interfaces/external/compound-v3/IComet.sol";
import {PositionAmountResolver} from "./base/PositionAmountResolver.sol";
import {Call} from "./types/Call.sol";
import {Market} from "./types/Market.sol";
import {Ltv, toLtv} from "./types/Ltv.sol";
import {Units} from "./libraries/Units.sol";
import {PositionData} from "./types/PositionData.sol";

/// @title CompoundV3LendingAdapter
/// @author Uniswap Labs
/// @notice A singleton, stateless `ILendingAdapter` over one Compound v3 (Comet) instance. A Comet
///         keys a market by the collateral asset alone (its base token is the only debt), so
///         `Market.data` MUST be empty; any `(collateral, debt)` pair with `debt == comet.baseToken()`
///         and a `collateral` the Comet lists as a collateral asset is routable. Balances and
///         collateral factors are read from the Comet; USD valuation, current LTV, and the health
///         factor are derived locally from the Comet's own price feeds, mirroring its collateralization
///         math rather than delegating to it. Each encoded call is executed by a `MarginAccount` as
///         itself, so the Comet acts on the account's own balances and no delegated authorization is
///         needed. The motivating use case is a long position in a Comet collateral asset (e.g. supply
///         UNI, borrow the base USDC).
/// @dev    Design and trust notes:
///         - A Comet is single-base: it has exactly one borrowable `baseToken` and a set of
///           collateral assets. This adapter binds one Comet at construction; to serve a different
///           base, deploy another adapter against that Comet.
///         - Comet has no separate borrow/repay: borrowing the base is `withdraw`ing it (drawing the
///           base balance negative) and repaying is `supply`ing it. The encoders map the four
///           `ILendingAdapter` primitives onto `supply`/`withdraw`/`withdrawTo` accordingly. Because
///           `withdraw(asset)` of a COLLATERAL asset is a collateral withdrawal, not a borrow, the
///           `debt == baseToken` check runs on every call, so a key naming a collateral asset as the
///           debt can never turn `encodeBorrow` into a withdrawal.
///         - The adapter only encodes calls; it never holds funds or moves tokens. The executing
///           `MarginAccount` performs a regular call (never a delegatecall) against
///           `lendingProtocol()` and validates the `to` it is handed, but it does not decode this
///           calldata, so THIS ADAPTER is what guarantees the value is zero, the Comet acts on the
///           account's own balances, and a withdrawal's recipient is the passed `receiver`.
///         - Comet's `withdraw`/`withdrawTo` operate on the caller's own account, so `account` must be
///           the caller for withdraw-collateral (asserted via `AccountMismatch`); the `MarginAccount`
///           always passes its own address.
///         - Borrowing capacity is enforced by Comet at call time against the collateral's BORROW
///           collateral factor; `maxLtvWad` returns the LIQUIDATE collateral factor (the liquidation
///           boundary, the analog of Morpho's `lltv` / Aave's liquidation threshold), so a borrow may
///           open below `maxLtvWad` yet be rejected by Comet if it exceeds the tighter borrow factor.
///         - Reads are per-position within the Comet: `collateralBalanceOf` is the specific
///           collateral, `borrowBalanceOf` is the account's base borrow accrued to `block.timestamp`.
///           They are account-level in the base only when the account holds multiple positions in the
///           same Comet (multiple collaterals backing one base borrow), so use a distinct `subId` per
///           Comet position, as with the Aave adapters.
///         - Market selection is permissionless but venue-validated on every call: a `debt` other than
///           the Comet base reverts `DebtNotBaseToken`, a `collateral` the Comet does not list reverts
///           `MarketNotSupported`, and non-empty `data` reverts `InvalidMarketData`, never a silent
///           default market. If Compound governance removes a collateral asset, every call for that
///           market reverts `MarketNotSupported` from then on, and the Comet itself then refuses any
///           withdrawal or transfer of that asset (`BadAsset`), the owner escape hatch included,
///           until the asset is listed again; the debt can still be repaid at the Comet. The
///           protection is Compound's removal process, which zeroes balances first (deprecated
///           assets stay listed with a zero cap), not the escape hatch.
/// @custom:security-contact security@uniswap.org
contract CompoundV3LendingAdapter is ILendingAdapter, PositionAmountResolver {
    /// @notice The Comet instance this adapter routes to. The single call target for every market:
    ///         `lendingProtocol()` returns it, and the account runs every encoded call against it.
    IComet public immutable comet;

    /// @notice The Comet's single borrowable base token, cached at construction. Every routable
    ///         market's `debt` must equal this.
    address public immutable baseToken;

    /// @notice `10 ** baseTokenDecimals` for the Comet's base token, cached at construction. Immutable
    ///         per Comet instance, so it is read once here rather than on every valuation.
    uint256 public immutable baseScale;

    /// @dev Thrown when the Comet reports a zero base token at construction.
    error ZeroAddress();

    /// @dev Thrown by every encode and read when the key's `debt` is not this Comet's base token. A
    ///      Comet can only borrow its single base asset.
    /// @param debt The debt token supplied.
    /// @param baseToken The Comet's actual base token.
    error DebtNotBaseToken(Currency debt, address baseToken);

    /// @dev Thrown when `encodeWithdrawCollateral` is called with an `account` that is not the caller.
    ///      Comet's withdraw debits the caller's own balances, so the encoder only ever produces a
    ///      withdrawal for the account that calls it (the `MarginAccount` always passes its own
    ///      address).
    /// @param account The account argument supplied to the encoder.
    /// @param caller The actual caller (`msg.sender`).
    error AccountMismatch(address account, address caller);

    /// @param comet_ The Comet instance this adapter routes to.
    constructor(IComet comet_) {
        address base = comet_.baseToken();
        if (base == address(0)) revert ZeroAddress();
        comet = comet_;
        baseToken = base;
        baseScale = comet_.baseScale();
    }

    /// @inheritdoc ILendingAdapter
    function lendingProtocol() external view returns (address) {
        return address(comet);
    }

    /// @notice The Comet's base-token USD price feed, read fresh from the Comet on each call. Unlike
    ///         the base token and its scale (fixed per Comet), the price feed is governance-mutable
    ///         behind the same Comet proxy, so caching it could value debt with a superseded feed;
    ///         since `debtValue` feeds the health/LTV reads, it is resolved live.
    /// @return The Comet's current base-token price feed.
    function baseTokenPriceFeed() public view returns (address) {
        return comet.baseTokenPriceFeed();
    }

    /// @inheritdoc ILendingAdapter
    /// @dev True when `data` is empty, `debt` is the Comet base, and `collateral` is a listed Comet
    ///      collateral asset.
    function isSupportedMarket(Market calldata market) external view returns (bool) {
        if (market.data.length != 0 || Currency.unwrap(market.debt) != baseToken) return false;
        (bool listed,) = _assetInfo(market.collateral);
        return listed;
    }

    /// @inheritdoc ILendingAdapter
    /// @dev Encodes `IComet.supply(collateral, amount)`. Comet supplies from and credits
    ///      `msg.sender` (the account), so the collateral is posted on behalf of the account, and it
    ///      counts a supplied collateral asset as collateral automatically, so the supply is the whole
    ///      sequence.
    function encodeSupplyCollateral(address account, Market calldata market, uint256 amount)
        external
        view
        returns (Call[] memory calls)
    {
        _resolve(market);
        account; // the account is Comet's msg.sender; supply credits it, no onBehalf argument exists
        calls = new Call[](1);
        calls[0] = Call({value: 0, data: abi.encodeCall(IComet.supply, (Currency.unwrap(market.collateral), amount))});
    }

    /// @inheritdoc ILendingAdapter
    /// @dev Encodes `IComet.withdrawTo(receiver, collateral, amount)`, which debits the account's
    ///      collateral and delivers it to `receiver` directly, so the account forwards nothing. The
    ///      `receiver` is validated by `MarginAccount` before executing. Comet's withdraw acts on the
    ///      caller's own balances, so `account` must be the caller. Comet rejects
    ///      `type(uint256).max` for a collateral withdrawal, so the encoder resolves it to the
    ///      account's collateral balance at encode time: a full-balance withdrawal then empties the
    ///      asset even when a third party supplied more of it to the account first.
    function encodeWithdrawCollateral(address account, Market calldata market, uint256 amount, address receiver)
        external
        view
        returns (Call[] memory calls)
    {
        _resolve(market);
        if (account != msg.sender) revert AccountMismatch(account, msg.sender);
        address asset = Currency.unwrap(market.collateral);
        if (amount == type(uint256).max) amount = uint256(comet.collateralBalanceOf(account, asset));
        calls = new Call[](1);
        calls[0] = Call({value: 0, data: abi.encodeCall(IComet.withdrawTo, (receiver, asset, amount))});
    }

    /// @inheritdoc ILendingAdapter
    /// @dev Encodes `IComet.withdraw(baseToken, amount)`, delivered to `msg.sender` (the account),
    ///      which forwards it to the receiver it validates. Comet nets the withdrawal against any base
    ///      supply the account holds first and borrows only the rest, and that net borrow must reach
    ///      the Comet's `baseBorrowMin` or the call reverts `BorrowTooSmall`. Anyone can `supplyTo`
    ///      base into the account, and an `absorb` leaves the liquidated owner's remaining equity as a
    ///      base supply, so an account can hold one without its owner acting. `market.debt` is the
    ///      Comet's base by construction (`_resolve` enforces it on this very call).
    function encodeBorrow(address account, Market calldata market, uint256 amount)
        external
        view
        returns (Call[] memory calls)
    {
        _resolve(market);
        account; // Comet delivers the borrow to msg.sender (the account); no receiver argument exists
        calls = new Call[](1);
        calls[0] = Call({value: 0, data: abi.encodeCall(IComet.withdraw, (Currency.unwrap(market.debt), amount))});
    }

    /// @inheritdoc ILendingAdapter
    /// @dev Encodes `IComet.supply(baseToken, amount)`, which repays the account's borrow (Comet has
    ///      no separate repay). The supplied amount is capped at the account's current borrow
    ///      (`borrowBalanceOf`, re-accrued to `block.timestamp` in the view), so a full repay
    ///      (`type(uint256).max`) or an over-sized repay clears the debt exactly and never converts the
    ///      overshoot into a base SUPPLY position (Comet turns any base supplied beyond the borrow into
    ///      a positive base balance rather than reverting). When the account has no borrow, encodes no
    ///      calls rather than a zero supply, matching the other adapters' no-op contract.
    function encodeRepay(address account, Market calldata market, uint256 amount)
        external
        view
        returns (Call[] memory calls)
    {
        _resolve(market);
        uint256 owed = comet.borrowBalanceOf(account);
        if (owed == 0) return new Call[](0);
        uint256 repayAmount = amount > owed ? owed : amount;
        calls = new Call[](1);
        calls[0] = Call({value: 0, data: abi.encodeCall(IComet.supply, (Currency.unwrap(market.debt), repayAmount))});
    }

    /// @inheritdoc ILendingAdapter
    /// @dev `collateralAmount` is `collateralBalanceOf(account, collateral)` (Comet collateral does not
    ///      accrue). `debtAmount` is `borrowBalanceOf(account)`, the base borrow accrued to
    ///      `block.timestamp`.
    function positionOf(address account, Market memory market)
        public
        view
        override(ILendingAdapter, PositionAmountResolver)
        returns (uint256 collateralAmount, uint256 debtAmount)
    {
        _resolve(market);
        collateralAmount = uint256(comet.collateralBalanceOf(account, Currency.unwrap(market.collateral)));
        debtAmount = comet.borrowBalanceOf(account);
    }

    /// @inheritdoc ILendingAdapter
    /// @dev Returns the collateral's LIQUIDATE collateral factor (already WAD), the liquidation
    ///      boundary. Comet enforces the tighter BORROW collateral factor at borrow time.
    function maxLtvWad(Market calldata market) external view returns (Ltv) {
        return toLtv(_resolve(market).liquidateCollateralFactor);
    }

    /// @inheritdoc ILendingAdapter
    /// @dev Current LTV as `borrowValue * WAD / collateralValue` rounded up, both valued in USD via Comet's
    ///      price feeds (a common 1e8 price scale that cancels in the ratio). Returns
    ///      `type(uint256).max` (as an `Ltv`) when there is debt but zero collateral value, and 0 when
    ///      there is no debt, without reading either price feed: Comet itself treats a non-negative
    ///      base principal as collateralized without pricing.
    function currentLtvWad(address account, Market calldata market) external view returns (Ltv) {
        (,, uint256 debtValue, uint256 collateralValue,) = _positionValues(account, market);
        return _ltv(debtValue, collateralValue);
    }

    /// @inheritdoc ILendingAdapter
    /// @dev Reads the position once and derives every field. Health factor is
    ///      `liquidateCF * collateralValue / debtValue` (WAD), i.e. `maxLtv / currentLtv`, and is
    ///      `type(uint256).max` when there is no debt.
    function describePosition(address account, Market calldata market)
        external
        view
        returns (PositionData memory data)
    {
        (
            uint256 collateral,
            uint256 debt,
            uint256 debtValue,
            uint256 collateralValue,
            uint64 liquidateCollateralFactor
        ) = _positionValues(account, market);
        data = PositionData({
            collateralAmount: collateral,
            debtAmount: debt,
            maxLtv: toLtv(liquidateCollateralFactor),
            currentLtv: _ltv(debtValue, collateralValue),
            // maxLtv / currentLtv == liquidateCF * collateralValue / debtValue (WAD). Guard on
            // debtValue (the divisor), not the raw debt amount: a debt valued at zero (a feed
            // reporting a zero price) is non-zero as a raw amount but would still divide by zero here.
            healthFactorWad: debtValue == 0
                ? type(uint256).max
                : Math.mulDiv(collateralValue, liquidateCollateralFactor, debtValue)
        });
    }

    /// @notice Resolves the market key and reads the account's collateral, accrued base debt, their
    ///         USD values, and the collateral's liquidation factor in a single pass, so
    ///         `currentLtvWad` and `describePosition` share one read.
    /// @param account The account to read.
    /// @param market The market key; validated by `_resolve`.
    /// @return collateral The account's supplied collateral, in the collateral token's native decimals.
    /// @return debt The account's accrued base borrow, in the base token's native decimals.
    /// @return debtValue The base debt valued in USD (Comet price scale). Zero when there is no debt.
    /// @return collateralValue The collateral valued in USD (Comet price scale). Zero when there is
    ///         no debt, in which case neither price feed is read: no consumer needs a value for a
    ///         debt-free position, and a feed outage must not block one.
    /// @return liquidateCollateralFactor The collateral's liquidation collateral factor (WAD).
    function _positionValues(address account, Market calldata market)
        internal
        view
        returns (
            uint256 collateral,
            uint256 debt,
            uint256 debtValue,
            uint256 collateralValue,
            uint64 liquidateCollateralFactor
        )
    {
        IComet.AssetInfo memory info = _resolve(market);
        collateral = uint256(comet.collateralBalanceOf(account, Currency.unwrap(market.collateral)));
        debt = comet.borrowBalanceOf(account);
        liquidateCollateralFactor = info.liquidateCollateralFactor;
        if (debt == 0) return (collateral, debt, 0, 0, liquidateCollateralFactor);
        // collateral rounds down and debt rounds up, so the valuation never flatters the position
        collateralValue = _usd(collateral, comet.getPrice(info.priceFeed), info.scale, Math.Rounding.Floor);
        debtValue = _usd(debt, comet.getPrice(baseTokenPriceFeed()), baseScale, Math.Rounding.Ceil);
    }

    /// @notice Values `amount` of an asset in USD at Comet's price scale: `amount * price / scale`.
    /// @param amount The asset amount, in the asset's native decimals.
    /// @param price The Comet USD price for the asset (1e8 scale).
    /// @param scale `10 ** assetDecimals` for the asset.
    /// @param rounding The rounding direction of the division by `scale`.
    /// @return The USD value at Comet's price scale (1e8), full-precision.
    function _usd(uint256 amount, uint256 price, uint256 scale, Math.Rounding rounding)
        internal
        pure
        returns (uint256)
    {
        return Math.mulDiv(amount, price, scale, rounding);
    }

    /// @notice Current LTV from USD debt and collateral values. `type(uint256).max` when there is debt
    ///         but no collateral value; zero when there is no debt.
    /// @param debtValue The base debt valued in USD.
    /// @param collateralValue The collateral valued in USD.
    /// @return The current LTV as an `Ltv` (WAD, 1e18 == 100%).
    function _ltv(uint256 debtValue, uint256 collateralValue) internal pure returns (Ltv) {
        if (collateralValue == 0) return toLtv(debtValue == 0 ? 0 : type(uint256).max);
        // rounds up so a position at the bound is never certified by a floored ratio
        return toLtv(Math.mulDiv(debtValue, Units.WAD, collateralValue, Math.Rounding.Ceil));
    }

    /// @notice Validates a market key against the bound Comet and returns the collateral's asset info
    ///         for reuse. Reverts `InvalidMarketData` for non-empty `data` (a Comet market is the
    ///         collateral asset alone), `DebtNotBaseToken` unless `debt` is the Comet base, and
    ///         `MarketNotSupported` unless `collateral` is a listed Comet collateral asset.
    /// @param market The market key to validate.
    /// @return info The Comet asset info for the collateral.
    function _resolve(Market memory market) internal view returns (IComet.AssetInfo memory info) {
        if (market.data.length != 0) revert InvalidMarketData(market.data.length);
        if (Currency.unwrap(market.debt) != baseToken) revert DebtNotBaseToken(market.debt, baseToken);
        bool listed;
        (listed, info) = _assetInfo(market.collateral);
        if (!listed) revert MarketNotSupported(market.collateral, market.debt);
    }

    /// @notice Looks up a collateral asset on the Comet without reverting. `getAssetInfoByAddress`
    ///         reverts for an asset the Comet does not list, which is treated as "not listed".
    /// @param collateral The collateral asset to look up.
    /// @return listed True if the Comet lists `collateral` as a collateral asset.
    /// @return info The Comet asset info when listed; zeroed otherwise.
    function _assetInfo(Currency collateral) internal view returns (bool listed, IComet.AssetInfo memory info) {
        address asset = Currency.unwrap(collateral);
        try comet.getAssetInfoByAddress(asset) returns (IComet.AssetInfo memory found) {
            return (found.asset == asset, found);
        } catch {
            return (false, info);
        }
    }
}
