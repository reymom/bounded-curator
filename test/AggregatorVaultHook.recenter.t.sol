// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {BlockReference} from "../src/BlockReference.sol";
import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {RecenteringVaultHook} from "../src/RecenteringVaultHook.sol";
import {ICuratedVault} from "../src/interfaces/ICuratedVault.sol";
import {ReferencePrice} from "../src/libraries/ReferencePrice.sol";
import {MockMaker} from "./mocks/MockMaker.sol";
import {AggregatorSetup} from "./utils/AggregatorSetup.sol";
import {VaultValue} from "./utils/VaultValue.sol";

/// @notice The aggregator vault's recentre: the empty pool's price is moved to the block's reading
/// before the new range is placed, at any distance of the pool's price from the reference.
contract AggregatorRecenterTest is AggregatorSetup {
    using StateLibrary for IPoolManager;

    event Recentered(
        address indexed caller,
        uint256 refMid,
        int24 tickLower,
        int24 tickUpper,
        uint256 venuesUsed,
        uint256 poolDeviationBps,
        uint160 poolSqrtPriceX96,
        uint128 liquidity
    );

    function setUp() public {
        _deployAggregator();
        _seed(alice);
    }

    /// @dev The pool's price ends 4% above the reference's, as swaps of the position can leave it.
    function _pushThePool() internal {
        _setMid(MID + MID / 10_000);
        _setPoolPrice(TickMath.getSqrtPriceAtTick(_refTick(MID) + 400));
        vm.roll(block.number + 1);
    }

    function _refSqrt() internal view returns (uint160) {
        (, BlockReference.BlockReading memory reading) = blockRef.stored();
        return reading.sqrtPriceX96;
    }

    function _valueAt(uint256 mid) internal view returns (uint256) {
        (uint256 amount0, uint256 amount1) = VaultValue.assets(manager, vault);
        return VaultValue.at(amount0, amount1, mid);
    }

    /// @dev The pool's price is more than the pool's fee away from the reference, where the
    /// recentering vault refuses. Here the position is removed, the empty pool's price is set to
    /// the reading, and the new range is placed around it. The vault holds what it held.
    function test_recenter_movesTheEmptyPoolsPriceToTheReadingAndPlacesTheRangeThere() public {
        _pushThePool();
        _readFirst();
        uint160 ref = _refSqrt();
        uint256 deviation = ReferencePrice.deviationBps(_poolPrice(), ref);
        assertGt(deviation, POOL_DEVIATION_CEILING_BPS, "further than the base rule allows");
        (int24 lower, int24 upper) = vault.recenterRange(ref);
        (, BlockReference.BlockReading memory reading) = blockRef.stored();
        uint256 value = _valueAt(reading.mid);
        uint256 manager0 = token0.balanceOf(address(manager));
        uint256 manager1 = token1.balanceOf(address(manager));
        uint256 held0 = token0.balanceOf(address(vault));
        uint256 held1 = token1.balanceOf(address(vault));

        vm.expectEmit(true, false, false, false, address(vault));
        emit Recentered(address(this), 0, 0, 0, 0, 0, 0, 0);
        vault.recenter();

        assertEq(_poolPrice(), ref, "the pool's price is the reading");
        assertEq(vault.tickLower(), lower);
        assertEq(vault.tickUpper(), upper);
        assertGt(vault.positionLiquidity(), 0);
        assertEq(manager.getLiquidity(poolKey.toId()), vault.positionLiquidity(), "in range");
        // Nothing was traded: the vault's tokens only moved between it and the PoolManager.
        assertEq(token0.balanceOf(address(manager)) + token0.balanceOf(address(vault)), manager0 + held0, "currency0");
        assertEq(token1.balanceOf(address(manager)) + token1.balanceOf(address(vault)), manager1 + held1, "currency1");
        assertApproxEqAbs(_valueAt(reading.mid), value, 3, "the vault's value at the mid");
    }

    /// @dev After a recentre the pool sits on the mid: both directions may trade with the position,
    /// each away from the mid.
    function test_recenter_thenTheGateIsOpenBothWays() public {
        _pushThePool();
        vault.recenter();
        // The recentre's reading has no wake behind it; the position trades on one that has.
        _readFirst();
        for (uint256 i; i < MAKERS; ++i) {
            makers[i].setSizeLimit(1);
        }
        uint160 price = _poolPrice();
        _swap(true, 100e6);
        assertLt(_poolPrice(), price);
    }

    function test_recenter_withoutAReading_isRefusedAndNothingMoves() public {
        _pushThePool();
        makers[0].setSizeLimit(1);
        makers[1].setSizeLimit(1);
        uint160 price = _poolPrice();
        (int24 lower, int24 upper, uint128 liquidity) =
            (vault.tickLower(), vault.tickUpper(), vault.positionLiquidity());

        vm.expectRevert(
            abi.encodeWithSelector(CuratedVaultHook.RebalanceRefused.selector, ICuratedVault.Refusal.NoReference)
        );
        vault.recenter();

        assertEq(_poolPrice(), price);
        assertEq(vault.tickLower(), lower);
        assertEq(vault.tickUpper(), upper);
        assertEq(vault.positionLiquidity(), liquidity);
    }

    function test_recenter_theRateLimitAndTheDriftStillApply() public {
        _pushThePool();
        vault.recenter();
        vm.expectRevert(
            abi.encodeWithSelector(CuratedVaultHook.RebalanceRefused.selector, ICuratedVault.Refusal.RateLimited)
        );
        vault.recenter();

        // The next block, with the reference where it was: the range would not change.
        vm.roll(block.number + 1);
        vm.expectPartialRevert(RecenteringVaultHook.RecenterNotDue.selector);
        vault.recenter();
    }

    /// @dev The reference is where the range is centred, so the range would not change; the pool's
    /// price is at the tick bound. A recentre is due for the pool's distance alone.
    function test_recenter_isDueWhenThePoolIsFarOffTheReadingAndTheRangeWouldNotChange() public {
        vault.recenter();
        vm.roll(block.number + 1);
        _setPoolPrice(TickMath.MAX_SQRT_PRICE - 1);
        _readFirst();
        uint160 ref = _refSqrt();

        vault.recenter();

        assertEq(_poolPrice(), ref, "the pool's price is the reading");
        assertEq(manager.getLiquidity(poolKey.toId()), vault.positionLiquidity(), "in range");
        assertGt(vault.positionLiquidity(), 0);
    }

    /// @dev Within the bound, and the range unchanged: nothing is due.
    function test_recenter_isNotDueWhenThePoolIsWithinTheBound() public {
        vault.recenter();
        vm.roll(block.number + 1);
        _setPoolPrice(TickMath.getSqrtPriceAtTick(_refTick(MID) + RECENTER_POOL_BOUND));
        vm.expectPartialRevert(RecenteringVaultHook.RecenterNotDue.selector);
        vault.recenter();
    }

    /// @dev The reference moved 6% while the range stayed: one recentre may move the range 5% at
    /// most. It fails closed, nothing moves, and the depositors can still withdraw. A move of 4% goes through.
    function test_recenter_aMoveBeyondTheCapFailsClosed_withdrawalsStillWork() public {
        _setMid(MID + MID * 6 / 100);
        (int24 lower, int24 upper, uint128 liquidity) =
            (vault.tickLower(), vault.tickUpper(), vault.positionLiquidity());

        vm.expectPartialRevert(RecenteringVaultHook.RecenterTooFar.selector);
        vault.recenter();
        assertEq(vault.tickLower(), lower);
        assertEq(vault.tickUpper(), upper);
        assertEq(vault.positionLiquidity(), liquidity);

        uint256 shares = vault.balanceOf(alice) / 2;
        vm.prank(alice);
        vault.withdraw(shares, 0, 0, alice);

        vm.roll(block.number + 1);
        _setMid(MID + MID * 4 / 100);
        vault.recenter();
        assertEq(_poolPrice(), _refSqrt());
    }

    /// @dev The reference moved 1% while the pool stayed. One recentre follows it.
    function test_recenter_followsAReferenceThatMoved() public {
        _setMid(MID + MID / 100);
        vault.recenter();
        assertEq(_poolPrice(), _refSqrt());
        (int24 lower, int24 upper) = vault.recenterRange(_refSqrt());
        assertEq(vault.tickLower(), lower);
        assertEq(vault.tickUpper(), upper);
    }

    function test_recenter_anEmptyVault_movesThePriceAlone() public {
        vm.pauseGasMetering();
        _deployAggregator();
        vm.resumeGasMetering();
        _setMid(MID + MID / 100);
        vault.recenter();
        assertEq(_poolPrice(), _refSqrt());
        assertEq(vault.positionLiquidity(), 0);
    }

    function test_unlockCallback_isThePoolManagersOnly() public {
        vm.expectRevert();
        vault.unlockCallback(abi.encode(uint160(1 << 96)));
    }

    /// @dev Deposits, withdrawals and curator intents still go through the vault's library.
    function test_unlockCallback_theVaultsOtherUnlocksStillWork() public {
        vm.prank(bob);
        vault.deposit(1e12, type(uint256).max, type(uint256).max, bob);
        vm.prank(bob);
        vault.withdraw(1e12, 0, 0, bob);

        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 400);
        vault.rebalance(intent, _sign(intent));
        assertEq(vault.tickUpper() - vault.tickLower(), 800);
    }
}
