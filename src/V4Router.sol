// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";

import {PathKey} from "./libraries/PathKey.sol";
import {CalldataDecoder} from "./libraries/CalldataDecoder.sol";
import {IV4Router} from "./interfaces/IV4Router.sol";
import {BaseActionsRouter} from "./base/BaseActionsRouter.sol";
import {DeltaResolver} from "./base/DeltaResolver.sol";
import {Actions} from "./libraries/Actions.sol";
import {ActionConstants} from "./libraries/ActionConstants.sol";
import {BipsLibrary} from "./libraries/BipsLibrary.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @title UniswapV4Router
/// @notice Abstract contract that contains all internal logic needed for routing through Uniswap v4 pools
/// @dev the entry point to executing actions in this contract is calling `BaseActionsRouter._executeActions`
/// An inheriting contract should call _executeActions at the point that they wish actions to be executed
abstract contract V4Router is IV4Router, BaseActionsRouter, DeltaResolver {
    using SafeCast for *;
    using CalldataDecoder for bytes;
    using BipsLibrary for uint256;

    // X36 fixed-point scale for realized hop prices: a hop's price is amountOut * PRECISION /
    // amountIn (output per input), compared against the caller's minHopPriceX36
    uint256 private constant PRECISION = 1e36;

    constructor(IPoolManager _poolManager) BaseActionsRouter(_poolManager) {}

    function _handleAction(uint256 action, bytes calldata params) internal virtual override {
        // swap actions and payment actions in different blocks for gas efficiency
        if (action < Actions.SETTLE) {
            if (action == Actions.SWAP_EXACT_IN) {
                IV4Router.ExactInputParams memory swapParams = params.decodeSwapExactInParams();
                _swapExactInput(swapParams);
                return;
            } else if (action == Actions.SWAP_EXACT_IN_SINGLE) {
                IV4Router.ExactInputSingleParams memory swapParams = params.decodeSwapExactInSingleParams();
                _swapExactInputSingle(swapParams);
                return;
            } else if (action == Actions.SWAP_EXACT_OUT) {
                IV4Router.ExactOutputParams memory swapParams = params.decodeSwapExactOutParams();
                _swapExactOutput(swapParams);
                return;
            } else if (action == Actions.SWAP_EXACT_OUT_SINGLE) {
                IV4Router.ExactOutputSingleParams memory swapParams = params.decodeSwapExactOutSingleParams();
                _swapExactOutputSingle(swapParams);
                return;
            }
        } else {
            if (action == Actions.SETTLE_ALL) {
                (Currency currency, uint256 maxAmount) = params.decodeCurrencyAndUint256();
                uint256 amount = _getFullDebt(currency);
                if (amount > maxAmount) revert V4TooMuchRequested(maxAmount, amount);
                _settle(currency, msgSender(), amount);
                return;
            } else if (action == Actions.TAKE_ALL) {
                (Currency currency, uint256 minAmount) = params.decodeCurrencyAndUint256();
                uint256 amount = _getFullCredit(currency);
                if (amount < minAmount) revert V4TooLittleReceived(minAmount, amount);
                _take(currency, msgSender(), amount);
                return;
            } else if (action == Actions.SETTLE) {
                (Currency currency, uint256 amount, bool payerIsUser) = params.decodeCurrencyUint256AndBool();
                _settle(currency, _mapPayer(payerIsUser), _mapSettleAmount(amount, currency));
                return;
            } else if (action == Actions.TAKE) {
                (Currency currency, address recipient, uint256 amount) = params.decodeCurrencyAddressAndUint256();
                _take(currency, _mapRecipient(recipient), _mapTakeAmount(amount, currency));
                return;
            } else if (action == Actions.TAKE_PORTION) {
                (Currency currency, address recipient, uint256 bips) = params.decodeCurrencyAddressAndUint256();
                _take(currency, _mapRecipient(recipient), _getFullCredit(currency).calculatePortion(bips));
                return;
            }
        }
        revert UnsupportedAction(action);
    }

    /// @notice Maps a swap action's amount before it is used, so an inheriting router can
    ///         resolve its own sentinel values into a concrete amount at execution time
    /// @dev Applied before the `OPEN_DELTA` check, so returning 0 still means open delta
    /// @param amount The raw amount taken from the swap params
    /// @return The amount to use for the swap
    function _mapSwapAmount(uint128 amount) internal view virtual returns (uint128) {
        return amount;
    }

    function _swapExactInputSingle(IV4Router.ExactInputSingleParams memory params) private {
        uint128 amountIn = _mapSwapAmount(params.amountIn);
        if (amountIn == ActionConstants.OPEN_DELTA) {
            amountIn =
                _getFullCredit(params.zeroForOne ? params.poolKey.currency0 : params.poolKey.currency1).toUint128();
        }
        uint128 amountOut = _swapOutput(
            _swap(params.poolKey, params.zeroForOne, -int256(uint256(amountIn)), params.hookData), params.zeroForOne
        );
        if (amountOut < params.amountOutMinimum) revert V4TooLittleReceived(params.amountOutMinimum, amountOut);
        if (params.minHopPriceX36 != 0) {
            uint256 priceX36 = uint256(amountOut) * PRECISION / amountIn;
            if (priceX36 < params.minHopPriceX36) {
                revert V4TooLittleReceivedPerHopSingle(params.minHopPriceX36, priceX36);
            }
        }
    }

    function _swapExactInput(IV4Router.ExactInputParams memory params) private {
        unchecked {
            // Caching for gas savings
            uint256 pathLength = params.path.length;
            if (pathLength == 0) revert EmptyPath();
            uint128 amountOut;
            Currency currencyIn = params.currencyIn;
            uint128 amountIn = _mapSwapAmount(params.amountIn);
            if (amountIn == ActionConstants.OPEN_DELTA) amountIn = _getFullCredit(currencyIn).toUint128();
            PathKey memory pathKey;

            uint256 perHopPriceLength = params.minHopPriceX36.length;
            if (perHopPriceLength != 0 && perHopPriceLength != pathLength) revert InvalidHopPriceLength();

            for (uint256 i = 0; i < pathLength; i++) {
                pathKey = params.path[i];
                (PoolKey memory poolKey, bool zeroForOne) = pathKey.getPoolAndSwapDirection(currencyIn);
                // The output delta is positive for ordinary pools. A hook taking more than the whole
                // output can drive it negative, which is unsupported: _swapOutput reverts on the cast.
                amountOut =
                    _swapOutput(_swap(poolKey, zeroForOne, -int256(uint256(amountIn)), pathKey.hookData), zeroForOne);

                if (perHopPriceLength != 0) {
                    uint256 priceX36 = amountOut * PRECISION / amountIn;
                    uint256 minPrice = params.minHopPriceX36[i];
                    if (priceX36 < minPrice) revert V4TooLittleReceivedPerHop(i, minPrice, priceX36);
                }

                amountIn = amountOut;
                currencyIn = pathKey.intermediateCurrency;
            }

            if (amountOut < params.amountOutMinimum) revert V4TooLittleReceived(params.amountOutMinimum, amountOut);
        }
    }

    function _swapExactOutputSingle(IV4Router.ExactOutputSingleParams memory params) private {
        uint128 amountOut = _mapSwapAmount(params.amountOut);
        if (amountOut == ActionConstants.OPEN_DELTA) {
            amountOut =
                _getFullDebt(params.zeroForOne ? params.poolKey.currency1 : params.poolKey.currency0).toUint128();
        }
        BalanceDelta delta = _swap(params.poolKey, params.zeroForOne, int256(uint256(amountOut)), params.hookData);
        // exact output is all-or-nothing: a pool can deliver less than requested if it runs out of
        // liquidity before the price limit, and never more, since v4-core folds a hook's specified-side
        // delta into the amount it swaps and afterSwap can only adjust the unspecified side. Reverting
        // on a shortfall keeps "exact output" exact.
        uint128 amountOutActual = _swapOutput(delta, params.zeroForOne);
        if (amountOutActual < amountOut) revert V4ExactOutputUnfilled(amountOut, amountOutActual);
        uint128 amountIn = _swapInput(delta, params.zeroForOne);
        if (amountIn > params.amountInMaximum) revert V4TooMuchRequested(params.amountInMaximum, amountIn);
        // A zero-cost (fully hook-funded) swap leaves pre-funded input in the router; plans using
        // payerIsUser=false or native input must return the full remaining input currency balance.
        // a hook can fund the whole input, leaving a positive output against a zero input. The realized
        // price is then infinite and clears every finite bound, so skip the division rather than panic.
        if (params.minHopPriceX36 != 0 && amountIn != 0) {
            uint256 priceX36 = uint256(amountOutActual) * PRECISION / amountIn;
            if (priceX36 < params.minHopPriceX36) {
                revert V4TooMuchRequestedPerHopSingle(params.minHopPriceX36, priceX36);
            }
        }
    }

    function _swapExactOutput(IV4Router.ExactOutputParams memory params) private {
        unchecked {
            // Caching for gas savings
            uint256 pathLength = params.path.length;
            if (pathLength == 0) revert EmptyPath();
            uint128 amountIn;
            uint128 amountOut = _mapSwapAmount(params.amountOut);
            Currency currencyOut = params.currencyOut;
            PathKey memory pathKey;

            if (amountOut == ActionConstants.OPEN_DELTA) {
                amountOut = _getFullDebt(currencyOut).toUint128();
            }

            uint256 perHopPriceLength = params.minHopPriceX36.length;
            if (perHopPriceLength != 0 && perHopPriceLength != pathLength) revert InvalidHopPriceLength();

            for (uint256 i = pathLength; i > 0; i--) {
                pathKey = params.path[i - 1];
                (PoolKey memory poolKey, bool oneForZero) = pathKey.getPoolAndSwapDirection(currencyOut);
                // The output delta is positive for ordinary pools. A hook taking more than the whole
                // output can drive it negative, which is unsupported: _swapOutput reverts on the cast.
                BalanceDelta delta = _swap(poolKey, !oneForZero, int256(uint256(amountOut)), pathKey.hookData);
                uint128 amountOutActual = _swapOutput(delta, !oneForZero);
                // Every hop must fill. PoolManager nets one delta per currency across the whole unlock,
                // so an intermediate shortfall can be absorbed by same-currency credit and settle
                // silently rather than reverting.
                if (amountOutActual < amountOut) {
                    revert V4ExactOutputUnfilled(amountOut, amountOutActual);
                }
                amountIn = _swapInput(delta, !oneForZero);

                // a hook can fund the whole input, leaving a positive output against a zero input. The
                // realized price is then infinite and clears every finite bound, so skip the division
                // rather than panic.
                if (perHopPriceLength != 0 && amountIn != 0) {
                    uint256 priceX36 = uint256(amountOutActual) * PRECISION / amountIn;
                    uint256 minPrice = params.minHopPriceX36[i - 1];
                    if (priceX36 < minPrice) revert V4TooMuchRequestedPerHop(i - 1, minPrice, priceX36);
                }
                // this hop consumed nothing, so the upstream hops have nothing left to produce. Stop
                // here: propagating the zero would call swap with amountSpecified == 0, which
                // PoolManager rejects. The untouched currencies carry no delta, so settlement is a
                // no-op for them and amountIn of 0 trivially clears amountInMaximum below.
                // The upstream pools are never swapped, so their hooks never run.
                // A zero-cost (fully hook-funded) route leaves pre-funded input in the router; plans using
                // payerIsUser=false or native input must return the full remaining input currency balance.
                if (amountIn == 0) break;
                amountOut = amountIn;
                currencyOut = pathKey.intermediateCurrency;
            }
            if (amountIn > params.amountInMaximum) revert V4TooMuchRequested(params.amountInMaximum, amountIn);
        }
    }

    /// @notice Validates a pool before swapping through it
    /// @dev No-op by default. Called once per swap, i.e. for every hop of a multi-hop route.
    ///      Inheriting routers override this to reject pools they must not trade in.
    function _validatePoolKey(PoolKey memory poolKey) internal view virtual {}

    function _swap(PoolKey memory poolKey, bool zeroForOne, int256 amountSpecified, bytes memory hookData)
        private
        returns (BalanceDelta delta)
    {
        _validatePoolKey(poolKey);

        // for protection of exactOut swaps, sqrtPriceLimit is not exposed as a feature in this contract
        delta = poolManager.swap(
            poolKey,
            SwapParams(
                zeroForOne, amountSpecified, zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            ),
            hookData
        );
    }

    /// @notice The positive input amount a swap consumed, derived from its balance delta.
    /// @dev The spent currency's delta is negative (owed to the pool), so negate it to a positive amount.
    ///      A hook can pay the input on the caller's behalf. Funding it exactly leaves a zero delta,
    ///      which negates harmlessly to an input of zero and is supported. Paying MORE leaves a positive
    ///      delta (a credit) whose owner is undefined in a route; that is intentionally unsupported and
    ///      reverts SafeCastOverflow, since negating it wraps to ~2^256.
    function _swapInput(BalanceDelta delta, bool zeroForOne) private pure returns (uint128) {
        return (uint256(-int256(zeroForOne ? delta.amount0() : delta.amount1()))).toUint128();
    }

    /// @notice The positive output amount a swap produced, derived from its balance delta. For an
    ///         exact-output swap this is the REALIZED output, which can be less than the requested
    ///         amount when the pool lacks the liquidity to fill it before the price limit.
    /// @dev A hook taking more than the whole output leaves a negative delta. That is unsupported: the
    ///      cast reverts SafeCastOverflow rather than treating the caller as owing the output currency.
    function _swapOutput(BalanceDelta delta, bool zeroForOne) private pure returns (uint128) {
        return (zeroForOne ? delta.amount1() : delta.amount0()).toUint128();
    }
}
