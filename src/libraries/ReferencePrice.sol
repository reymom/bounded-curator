// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";

/// @title ReferencePrice
/// @notice Converts a reference price into a pool's price and measures distances between pool prices.
/// @dev A reference price is quote-token raw units per base-token raw unit, scaled by 1e18. A pool
/// price is currency1 raw units per currency0 raw unit, carried as its square root in Q64.96. Both
/// are ratios of raw units, so token decimals never enter: with USDC (6 decimals) as currency0 and
/// WETH (18) as currency1, 1,800 USDC per WETH is the reference price 1800e6 and the pool price
/// 1e18 / 1800e6.
library ReferencePrice {
    uint256 internal constant PRICE_SCALE = 1e18;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant Q192 = 1 << 192;
    /// @dev Reference prices at or above this make `mid * 2^192 / 1e18` overflow 256 bits.
    uint256 internal constant MAX_MID_BASE_IS_CURRENCY0 = (1 << 64) * PRICE_SCALE;

    /// @notice The pool sqrt price that equals the reference price `mid`.
    /// @param mid Reference price, quote per base, 1e18 scale.
    /// @param baseIsCurrency0 True when the reference's base token is the pool's currency0. The pool
    /// price is then `mid / 1e18`; otherwise it is the inverse, `1e18 / mid`.
    /// @return sqrtPriceX96 Zero when `mid` is zero or the price is outside what a pool can hold
    /// (or above 2^64, the largest price this conversion carries).
    function toSqrtPriceX96(uint256 mid, bool baseIsCurrency0) internal pure returns (uint160 sqrtPriceX96) {
        if (mid == 0) return 0;

        uint256 priceX192;
        if (baseIsCurrency0) {
            if (mid >= MAX_MID_BASE_IS_CURRENCY0) return 0;
            priceX192 = FullMath.mulDiv(mid, Q192, PRICE_SCALE);
        } else {
            // 1e18 * 2^192 < 2^256, and `mid >= 1` keeps the quotient below it.
            priceX192 = FullMath.mulDiv(PRICE_SCALE, Q192, mid);
        }

        uint256 root = FixedPointMathLib.sqrt(priceX192);
        if (root < TickMath.MIN_SQRT_PRICE || root >= TickMath.MAX_SQRT_PRICE) return 0;
        sqrtPriceX96 = uint160(root);
    }

    /// @notice Distance of a price from a reference price, `|price / reference - 1|`, in basis points, rounded up.
    /// @dev Both arguments are pool sqrt prices; the distance is between the prices, not their roots.
    /// Saturates at `type(uint256).max` when the price is more than 2^64 times the reference.
    function deviationBps(uint160 sqrtPriceX96, uint160 sqrtReferenceX96) internal pure returns (uint256) {
        uint256 rootRatioX96 = FullMath.mulDiv(sqrtPriceX96, Q96, sqrtReferenceX96);
        if (rootRatioX96 >= 1 << 128) return type(uint256).max;
        uint256 ratioX96 = FullMath.mulDiv(rootRatioX96, rootRatioX96, Q96);
        uint256 distanceX96 = ratioX96 > Q96 ? ratioX96 - Q96 : Q96 - ratioX96;
        return FullMath.mulDivRoundingUp(distanceX96, BPS, Q96);
    }
}
