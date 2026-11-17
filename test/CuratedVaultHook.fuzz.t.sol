// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {PositionLib} from "../src/libraries/PositionLib.sol";
import {ICuratedVault} from "../src/interfaces/ICuratedVault.sol";
import {VaultSetup} from "./utils/VaultSetup.sol";

/// @notice Share accounting under arbitrary deposits, swaps, rebalances and withdrawals.
contract CuratedVaultHookFuzzTest is VaultSetup {
    using StateLibrary for IPoolManager;

    /// @dev What one share is backed by: liquidity and idle balances against the supply.
    struct Backing {
        uint256 liquidity;
        uint256 idle0;
        uint256 idle1;
        uint256 supply;
    }

    function setUp() public {
        _deployVault(false);
    }

    function _backing() internal view returns (Backing memory b) {
        b.liquidity = hook.positionLiquidity();
        (b.idle0, b.idle1) = hook.idleBalances();
        b.supply = hook.totalSupply();
    }

    /// @dev No component of a share's backing went down between `before` and `afterwards`.
    function _assertNotDiluted(Backing memory before, Backing memory afterwards) internal pure {
        assertGe(afterwards.liquidity * before.supply, before.liquidity * afterwards.supply, "liquidity per share");
        assertGe(afterwards.idle0 * before.supply, before.idle0 * afterwards.supply, "idle0 per share");
        assertGe(afterwards.idle1 * before.supply, before.idle1 * afterwards.supply, "idle1 per share");
    }

    function _swap(uint256 seed) internal {
        // Up to about 2,000 "USDC" or 1.1 "WETH" in, either direction.
        bool zeroForOne = seed % 2 == 0;
        uint256 amount = zeroForOne ? bound(seed >> 8, 1e6, 2_000e6) : bound(seed >> 8, 1e15, 1.1 ether);
        swap(poolKey, zeroForOne, -int256(amount), "");
    }

    function _rebalance(uint256 seed) internal {
        // Follow the pool, so the reference check passes: this test is about the shares.
        (uint256 total0, uint256 total1) = hook.totalAssets();
        if (total0 == 0 || total1 == 0) return;
        ref.setMid(_poolMid());
        int24 halfWidth = int24(int256(bound(seed, 5, 100))) * SPACING;
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(ref.mid()), halfWidth);
        hook.rebalance(intent, _sign(intent));
        vm.roll(block.number + 1);
    }

    /// @dev The reference mid that equals the pool's current price (base is currency1 here).
    function _poolMid() internal view returns (uint256) {
        (uint256 lo, uint256 hi) = (1e6, 1e13);
        uint160 target = _poolSqrtPrice();
        // The pool price falls as the mid rises: binary search on the conversion.
        while (hi - lo > 1) {
            uint256 midpoint = (lo + hi) / 2;
            if (hook.referenceSqrtPriceX96(midpoint) > target) lo = midpoint;
            else hi = midpoint;
        }
        return hi;
    }

    function _poolSqrtPrice() internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = manager.getSlot0(poolKey.toId());
    }

    function testFuzz_roundTripNeverProfits(uint256 sharesSeed, uint256 swapSeed, uint256 rebalanceSeed) public {
        uint256 seeded = _seed(alice);
        _swap(swapSeed);
        if (rebalanceSeed % 3 != 0) _rebalance(rebalanceSeed);

        uint256 shares = bound(sharesSeed, 1, seeded * 100);
        Backing memory before = _backing();

        vm.startPrank(bob);
        (uint256 paid0, uint256 paid1) = hook.deposit(shares, type(uint256).max, type(uint256).max, bob);
        _assertNotDiluted(before, _backing());
        (uint256 out0, uint256 out1) = hook.withdraw(shares, 0, 0, bob);
        vm.stopPrank();

        assertLe(out0, paid0, "currency0 profit");
        assertLe(out1, paid1, "currency1 profit");
        _assertNotDiluted(before, _backing());
        assertEq(hook.balanceOf(bob), 0);
    }

    function testFuzz_depositsAndWithdrawalsNeverDilute(
        uint256 depositSeed,
        uint256 withdrawSeed,
        uint256[3] memory swapSeeds,
        uint256 rebalanceSeed
    ) public {
        uint256 seeded = _seed(alice);
        _swap(swapSeeds[0]);

        Backing memory before = _backing();
        uint256 shares = bound(depositSeed, 1, seeded * 10);
        vm.prank(bob);
        hook.deposit(shares, type(uint256).max, type(uint256).max, bob);
        _assertNotDiluted(before, _backing());

        _swap(swapSeeds[1]);
        if (rebalanceSeed % 3 != 0) _rebalance(rebalanceSeed);
        _swap(swapSeeds[2]);

        // Bob takes part of his shares out; what is left for everyone else does not shrink per share.
        before = _backing();
        uint256 burned = bound(withdrawSeed, 1, shares);
        vm.prank(bob);
        hook.withdraw(burned, 0, 0, bob);
        _assertNotDiluted(before, _backing());

        // Alice leaves with everything she holds, whatever happened in between.
        before = _backing();
        uint256 aliceShares = hook.balanceOf(alice);
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(aliceShares, 0, 0, alice);
        _assertNotDiluted(before, _backing());
        assertGt(out0 + out1, 0);
    }

    function testFuzz_rebalanceKeepsTheVaultsTokens(uint256 swapSeed, uint256 widthSeed) public {
        _seed(alice);
        _swap(swapSeed);
        (uint256 before0, uint256 before1) = hook.totalAssets();
        uint256 supply = hook.totalSupply();

        _rebalance(widthSeed | 1);

        // The same tokens (plus the fees the old position had earned), split between the new range
        // and the idle balances. Shares are untouched.
        (uint256 after0, uint256 after1) = hook.totalAssets();
        assertGe(after0 + 2, before0);
        assertGe(after1 + 2, before1);
        assertApproxEqRel(after0, before0, 1e15);
        assertApproxEqRel(after1, before1, 1e15);
        assertEq(hook.totalSupply(), supply);
    }

    /// @dev The principal of a position is computed for every range, price and liquidity a pool
    /// can hold, and buys back no more than the liquidity it came from.
    function testFuzz_amountsForLiquidityHoldsForAnyRange(
        int24 lower,
        int24 upper,
        uint160 sqrtPriceX96,
        uint128 liquidity
    ) public pure {
        lower = int24(bound(lower, TickMath.MIN_TICK, TickMath.MAX_TICK - 1));
        upper = int24(bound(upper, lower + 1, TickMath.MAX_TICK));
        sqrtPriceX96 = uint160(bound(sqrtPriceX96, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));
        liquidity = uint128(bound(liquidity, 0, uint128(type(int128).max)));

        (uint256 amount0, uint256 amount1) = PositionLib.amountsForLiquidity(sqrtPriceX96, lower, upper, liquidity);

        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(lower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(upper);
        if (sqrtPriceX96 <= sqrtLower) assertEq(amount1, 0);
        if (sqrtPriceX96 >= sqrtUpper) assertEq(amount0, 0);
        assertLe(PositionLib.liquidityForAmounts(sqrtPriceX96, lower, upper, amount0, amount1), liquidity);
    }

    /// @dev The periphery's arithmetic, which reverts when either side alone exceeds 128 bits.
    function peripheryLiquidity(uint160 sqrtPriceX96, uint160 sqrtLower, uint160 sqrtUpper, uint256 a0, uint256 a1)
        external
        pure
        returns (uint128)
    {
        return LiquidityAmounts.getLiquidityForAmounts(sqrtPriceX96, sqrtLower, sqrtUpper, a0, a1);
    }

    /// @dev The liquidity two balances buy is computed for every range, price and pair of amounts,
    /// never above what a pool takes, and equal to the periphery's wherever that one answers.
    function testFuzz_liquidityForAmountsHoldsForAnyInput(
        int24 lower,
        int24 upper,
        uint160 sqrtPriceX96,
        uint256 amount0,
        uint256 amount1,
        bool atTheEdge
    ) public view {
        lower = int24(bound(lower, TickMath.MIN_TICK, TickMath.MAX_TICK - 1));
        upper = int24(bound(upper, lower + 1, TickMath.MAX_TICK));
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(lower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(upper);
        sqrtPriceX96 = atTheEdge
            ? uint160(bound(sqrtPriceX96, sqrtUpper - 2, sqrtUpper))
            : uint160(bound(sqrtPriceX96, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));

        uint128 liquidity = PositionLib.liquidityForAmounts(sqrtPriceX96, lower, upper, amount0, amount1);
        assertLe(liquidity, uint128(type(int128).max));

        try this.peripheryLiquidity(sqrtPriceX96, sqrtLower, sqrtUpper, amount0, amount1) returns (uint128 expected) {
            assertEq(liquidity, expected > uint128(type(int128).max) ? uint128(type(int128).max) : expected);
        } catch {}

        // What it costs is never more than what was offered.
        (uint256 cost0, uint256 cost1) = PositionLib.amountsForLiquidity(sqrtPriceX96, lower, upper, liquidity);
        assertLe(cost0, amount0);
        assertLe(cost1, amount1);
    }
}

/// @notice Deposits of any size into a vault whose shares are each worth more than one unit of
/// liquidity and that holds nothing idle.
contract CuratedVaultHookDepositFuzzTest is VaultSetup {
    struct Backing {
        uint256 liquidity;
        uint256 idle0;
        uint256 idle1;
        uint256 supply;
    }

    uint256 internal concentrated;

    function setUp() public {
        _useWidePoolBound();
        _deployVault(false);
        _seedAndConcentrate();
        concentrated = vm.snapshotState();
    }

    /// @dev A deposit that asks for any liquidity a 256-bit number can name, from a vault whose
    /// shares are each worth more than one unit of liquidity and that holds nothing idle. Either it
    /// reverts, or the depositor paid for at least the pro rata liquidity and gets back no more.
    function testFuzz_depositOfAnySizePaysForItsShares(uint256 liquidityAsked, bool nearTheTop) public {
        vm.revertToState(concentrated);
        Backing memory before = Backing(hook.positionLiquidity(), 0, 0, hook.totalSupply());
        // Half the runs sit within 2^128 of the top of the range, where a signed cast wraps.
        if (nearTheTop) liquidityAsked = type(uint256).max - (liquidityAsked >> 128);
        uint256 shares = FullMath.mulDiv(liquidityAsked, before.supply, before.liquidity);
        if (shares == 0) shares = 1;

        vm.startPrank(bob);
        try hook.deposit(shares, type(uint256).max, type(uint256).max, bob) returns (uint256 paid0, uint256 paid1) {
            assertGe(hook.positionLiquidity(), before.liquidity, "a deposit removed liquidity");
            uint256 added = hook.positionLiquidity() - before.liquidity;
            assertGe(added, FullMath.mulDiv(before.liquidity, shares, before.supply), "liquidity for the shares");
            assertGt(paid0 + paid1, 0, "shares for nothing");

            (uint256 out0, uint256 out1) = hook.withdraw(shares, 0, 0, bob);
            assertLe(out0, paid0, "currency0 profit");
            assertLe(out1, paid1, "currency1 profit");
        } catch {
            assertEq(hook.positionLiquidity(), before.liquidity);
        }
        vm.stopPrank();
        assertEq(hook.totalSupply(), before.supply);
        assertGe(hook.positionLiquidity(), before.liquidity);
    }
}
