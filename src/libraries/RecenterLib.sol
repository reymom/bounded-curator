// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {ReferencePrice} from "./ReferencePrice.sol";

/// @title RecenterLib
/// @notice The arithmetic of a recentre: the range it places and how far the reference and the pool
/// are from where the vault stands.
/// @dev Deployed once and called by the recentering vault through delegatecall (its external
/// function), which keeps the vault under the contract size limit. Pure: it reads and writes nothing.
library RecenterLib {
    /// @notice What a recentre would do and what it is checked on.
    /// @param refSqrtPriceX96 The reference, as a pool sqrt price.
    /// @param poolSqrtPriceX96 The pool's price.
    /// @param tickLower The current range's lower tick. Same for `tickUpper`.
    /// @return lower The new range's lower tick: the usable tick nearest to the reference's, less
    /// `halfWidth`.
    /// @return upper That tick plus `halfWidth`.
    /// @return drift Distance, in ticks rounded down, between the reference's tick and the current
    /// range's centre.
    /// @return poolDeviationBps Distance of the pool's price from the reference, as the curator path
    /// measures it.
    /// @return poolTicks Distance, in ticks, between the pool's tick and the reference's.
    function plan(
        uint160 refSqrtPriceX96,
        uint160 poolSqrtPriceX96,
        int24 spacing,
        int24 halfWidth,
        int24 tickLower,
        int24 tickUpper
    ) external pure returns (int24 lower, int24 upper, uint256 drift, uint256 poolDeviationBps, uint256 poolTicks) {
        int24 tick = TickMath.getTickAtSqrtPrice(refSqrtPriceX96);
        (lower, upper) = _range(tick, spacing, halfWidth);

        // Twice the distance, so that a range with an odd width keeps its half tick.
        int256 twiceDrift = 2 * int256(tick) - (int256(tickLower) + tickUpper);
        drift = (twiceDrift < 0 ? uint256(-twiceDrift) : uint256(twiceDrift)) / 2;

        poolDeviationBps = ReferencePrice.deviationBps(poolSqrtPriceX96, refSqrtPriceX96);
        int256 poolDistance = int256(TickMath.getTickAtSqrtPrice(poolSqrtPriceX96)) - tick;
        poolTicks = uint256(poolDistance < 0 ? -poolDistance : poolDistance);
    }

    /// @notice How far a recentre moves the range's centre, as a price: the distance, in basis
    /// points rounded up, between the centre of the range `lower`..`upper` and the centre of the
    /// range `tickLower`..`tickUpper` it replaces.
    function moveBps(int24 lower, int24 upper, int24 tickLower, int24 tickUpper) external pure returns (uint256) {
        return ReferencePrice.deviationBps(
            TickMath.getSqrtPriceAtTick(int24((int256(lower) + upper) / 2)),
            TickMath.getSqrtPriceAtTick(int24((int256(tickLower) + tickUpper) / 2))
        );
    }

    /// @dev The range centred on the usable tick nearest to `tick`.
    function _range(int24 tick, int24 spacing, int24 halfWidth) private pure returns (int24 lower, int24 upper) {
        int24 below = tick / spacing * spacing;
        if (tick < 0 && below != tick) below -= spacing;
        int24 centre = (tick - below) * 2 >= spacing ? below + spacing : below;
        return (centre - halfWidth, centre + halfWidth);
    }
}
