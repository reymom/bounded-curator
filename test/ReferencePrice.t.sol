// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";
import {ReferencePrice} from "../src/libraries/ReferencePrice.sol";

contract ReferencePriceTest is Test {
    uint256 constant Q96 = 1 << 96;
    uint256 constant Q192 = 1 << 192;

    //--------------//
    // Known values //
    //--------------//

    /// @dev Mainnet order: USDC (6 decimals) is currency0, WETH (18) is currency1, the reference
    /// prices WETH in USDC. 1,800 USDC per WETH is 1e18 / 1800e6 = 555,555,555.5 wei per USDC unit.
    function test_toSqrtPriceX96_wethUsdcMainnetOrder() public pure {
        uint160 sqrtPriceX96 = ReferencePrice.toSqrtPriceX96(1800e6, false);

        uint256 price = FullMath.mulDiv(uint256(sqrtPriceX96) * sqrtPriceX96, 1e9, Q192);
        assertApproxEqRel(price, 555_555_555.555555555e9, 1e9);
        // ln(555,555,555.5) / ln(1.0001) = 201,364.86
        assertEq(TickMath.getTickAtSqrtPrice(sqrtPriceX96), 201_364);
    }

    /// @dev The other order: WETH is currency0, USDC currency1. The pool price is 1800e6 / 1e18.
    function test_toSqrtPriceX96_baseAsCurrency0() public pure {
        uint160 sqrtPriceX96 = ReferencePrice.toSqrtPriceX96(1800e6, true);

        uint256 priceE27 = FullMath.mulDiv(uint256(sqrtPriceX96) * sqrtPriceX96, 1e27, Q192);
        assertApproxEqRel(priceE27, 1800e6 * 1e9, 1e9);
        // The mirror image of the mainnet order: -201,364.86, floored.
        assertEq(TickMath.getTickAtSqrtPrice(sqrtPriceX96), -201_365);
    }

    /// @dev The mid read from the captured mainnet fixture.
    function test_toSqrtPriceX96_fixtureMid() public pure {
        // ln(1e18 / 1,817,050,424) / ln(1.0001) = 201,270.58
        assertEq(TickMath.getTickAtSqrtPrice(ReferencePrice.toSqrtPriceX96(1_817_050_424, false)), 201_270);
    }

    function test_toSqrtPriceX96_equalDecimalsParity() public pure {
        // One quote unit per base unit is the pool price 1 in either order.
        assertEq(ReferencePrice.toSqrtPriceX96(1e18, true), Q96);
        assertEq(ReferencePrice.toSqrtPriceX96(1e18, false), Q96);
        // Four per one: sqrt price 2 one way, one half the other.
        assertEq(ReferencePrice.toSqrtPriceX96(4e18, true), 2 * Q96);
        assertEq(ReferencePrice.toSqrtPriceX96(4e18, false), Q96 / 2);
    }

    function test_toSqrtPriceX96_unrepresentableIsZero() public pure {
        assertEq(ReferencePrice.toSqrtPriceX96(0, true), 0);
        assertEq(ReferencePrice.toSqrtPriceX96(0, false), 0);
        // Above 2^64 quote units per base unit.
        assertEq(ReferencePrice.toSqrtPriceX96((1 << 64) * 1e18, true), 0);
        assertEq(ReferencePrice.toSqrtPriceX96(type(uint256).max, true), 0);
        // Below the smallest pool price: the inverse of a huge mid.
        assertEq(ReferencePrice.toSqrtPriceX96(type(uint256).max, false), 0);
        // The smallest mid is still a price a pool can hold, in either order.
        assertGt(ReferencePrice.toSqrtPriceX96(1, true), 0);
        assertGt(ReferencePrice.toSqrtPriceX96(1, false), 0);
    }

    //-------//
    // Fuzz  //
    //-------//

    /// @dev From a pool price to the reference price a venue would quote for it, and back.
    function testFuzz_toSqrtPriceX96_roundTripBaseAsCurrency0(int24 tick) public pure {
        // Prices from 2e-9 to 2e17: the mid keeps nine significant digits and stays below 2^64.
        tick = int24(bound(tick, -200_000, 400_000));
        uint160 sqrtPriceX96 = TickMath.getSqrtPriceAtTick(tick);
        uint256 mid = FullMath.mulDiv(uint256(sqrtPriceX96) * sqrtPriceX96, 1e18, Q192);

        uint160 back = ReferencePrice.toSqrtPriceX96(mid, true);
        assertApproxEqRel(back, sqrtPriceX96, 1e9);
        assertApproxEqAbs(TickMath.getTickAtSqrtPrice(back), tick, 1);
    }

    function testFuzz_toSqrtPriceX96_roundTripBaseAsCurrency1(int24 tick) public pure {
        tick = int24(bound(tick, -400_000, 200_000));
        uint160 sqrtPriceX96 = TickMath.getSqrtPriceAtTick(tick);
        uint256 mid = FullMath.mulDiv(1e18, Q192, uint256(sqrtPriceX96) * sqrtPriceX96);

        uint160 back = ReferencePrice.toSqrtPriceX96(mid, false);
        assertApproxEqRel(back, sqrtPriceX96, 1e9);
        assertApproxEqAbs(TickMath.getTickAtSqrtPrice(back), tick, 1);
    }

    /// @dev The two orders are inverses: the product of the two sqrt prices is 2^192.
    function testFuzz_toSqrtPriceX96_ordersAreInverse(uint256 mid) public pure {
        mid = bound(mid, 1e3, 1e33);
        uint256 direct = ReferencePrice.toSqrtPriceX96(mid, true);
        uint256 inverse = ReferencePrice.toSqrtPriceX96(mid, false);
        assertApproxEqRel(direct * inverse, Q192, 1e12);
    }

    function testFuzz_toSqrtPriceX96_monotonic(uint256 a, uint256 b) public pure {
        a = bound(a, 1e3, 1e33);
        b = bound(b, a, 1e33);
        assertLe(ReferencePrice.toSqrtPriceX96(a, true), ReferencePrice.toSqrtPriceX96(b, true));
        assertGe(ReferencePrice.toSqrtPriceX96(a, false), ReferencePrice.toSqrtPriceX96(b, false));
    }

    /// @dev A higher reference mid moves the pool tick by the same number of basis points, up when
    /// the base is currency0 and down when it is currency1.
    function testFuzz_toSqrtPriceX96_onePercentIsAHundredTicks(uint256 mid) public pure {
        mid = bound(mid, 1e9, 1e30);
        uint256 higher = mid * 101 / 100;
        int24 up = TickMath.getTickAtSqrtPrice(ReferencePrice.toSqrtPriceX96(higher, true))
            - TickMath.getTickAtSqrtPrice(ReferencePrice.toSqrtPriceX96(mid, true));
        int24 down = TickMath.getTickAtSqrtPrice(ReferencePrice.toSqrtPriceX96(higher, false))
            - TickMath.getTickAtSqrtPrice(ReferencePrice.toSqrtPriceX96(mid, false));
        // ln(1.01) / ln(1.0001) = 99.5
        assertApproxEqAbs(up, 100, 1);
        assertApproxEqAbs(down, -100, 1);
    }

    //------------//
    // Deviation  //
    //------------//

    function test_deviationBps_knownValues() public pure {
        uint160 refPrice = uint160(Q96);
        assertEq(ReferencePrice.deviationBps(refPrice, refPrice), 0);
        // Sqrt price 1.005 is price 1.010025: 100.25 bps, rounded up.
        assertEq(ReferencePrice.deviationBps(uint160(Q96 * 1005 / 1000), refPrice), 101);
        // Sqrt price 0.995 is price 0.990025: 99.75 bps, rounded up.
        assertEq(ReferencePrice.deviationBps(uint160(Q96 * 995 / 1000), refPrice), 100);
        // Twice the price.
        assertApproxEqAbs(ReferencePrice.deviationBps(uint160(Q96 * 14142135623 / 1e10), refPrice), 10_000, 1);
    }

    function test_deviationBps_saturates() public pure {
        assertEq(ReferencePrice.deviationBps(TickMath.MAX_SQRT_PRICE - 1, TickMath.MIN_SQRT_PRICE), type(uint256).max);
        // The price cannot be more than 100% below the reference.
        assertEq(ReferencePrice.deviationBps(TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1), 10_000);
    }

    /// @dev `n` ticks away is `1.0001^n - 1` away, wherever the reference tick is.
    function testFuzz_deviationBps_matchesTickDistance(int24 tick, int24 n) public pure {
        tick = int24(bound(tick, -400_000, 400_000));
        n = int24(bound(n, -1_000, 1_000));
        uint256 actual =
            ReferencePrice.deviationBps(TickMath.getSqrtPriceAtTick(tick + n), TickMath.getSqrtPriceAtTick(tick));

        uint256 growth = FixedPointMathLib.rpow(1.0001e18, uint256(uint24(n < 0 ? -n : n)), 1e18);
        uint256 expectedE14 = n >= 0 ? growth - 1e18 : 1e18 - 1e36 / growth;
        // In bps, rounded up, with one more for the precision of the tick math.
        assertApproxEqAbs(actual, expectedE14 / 1e14, 1);
    }

    function testFuzz_deviationBps_zeroOnlyAtTheReference(uint160 sqrtPriceX96, uint160 refPrice) public pure {
        refPrice = uint160(bound(refPrice, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));
        sqrtPriceX96 = uint160(bound(sqrtPriceX96, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));
        uint256 deviation = ReferencePrice.deviationBps(sqrtPriceX96, refPrice);
        // More than a part in 2^90 apart is already a non-zero distance, because it rounds up.
        if (sqrtPriceX96 > refPrice && sqrtPriceX96 - refPrice > refPrice >> 90) assertGt(deviation, 0);
        if (sqrtPriceX96 < refPrice && refPrice - sqrtPriceX96 > refPrice >> 90) assertGt(deviation, 0);
    }
}
