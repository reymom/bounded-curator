// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {ICuratedVault} from "../src/interfaces/ICuratedVault.sol";
import {ReferencePrice} from "../src/libraries/ReferencePrice.sol";
import {RebalanceHelper} from "../src/periphery/RebalanceHelper.sol";
import {VaultSetup} from "./utils/VaultSetup.sol";

/// @notice The helper that trades the pool back towards the reference and submits an intent in one
/// transaction, on a local PoolManager with a mock reference: what it does when the pool rests a
/// few basis points off, and that no check of the vault can be passed through it.
contract RebalanceHelperTest is VaultSetup {
    using StateLibrary for IPoolManager;

    event TradedBack(
        address indexed keeper, bool zeroForOne, uint256 amountIn, uint256 amountOut, uint160 sqrtPriceX96
    );

    RebalanceHelper helper;
    IERC20 token0;
    IERC20 token1;
    address keeper = bob;
    uint256 constant MAX_IN = 1e30;

    function setUp() public {
        _deployVault(false);
        _seed(alice);
        helper = new RebalanceHelper(hook);
        token0 = IERC20(Currency.unwrap(currency0));
        token1 = IERC20(Currency.unwrap(currency1));
        vm.startPrank(keeper);
        token0.approve(address(helper), type(uint256).max);
        token1.approve(address(helper), type(uint256).max);
        vm.stopPrank();
    }

    //----------//
    // Helpers  //
    //----------//

    function _refSqrt() internal view returns (uint160) {
        return hook.referenceSqrtPriceX96(MID);
    }

    function _poolSqrt() internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = manager.getSlot0(poolKey.toId());
    }

    function _deviation() internal view returns (uint256) {
        return ReferencePrice.deviationBps(_poolSqrt(), _refSqrt());
    }

    /// @dev Trades the pool to `hundredths` hundredths of a basis point above or below the reference.
    function _setPoolOff(bool above, uint256 hundredths) internal {
        // Half the distance on the square root.
        uint256 factor = above ? 2e6 + hundredths : 2e6 - hundredths;
        _movePoolTo(uint160(uint256(_refSqrt()) * factor / 2e6));
    }

    function _onReference() internal view returns (ICuratedVault.RebalanceIntent memory) {
        return _intent(_refTick(MID), 300);
    }

    function _refused(ICuratedVault.Refusal reason) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(CuratedVaultHook.RebalanceRefused.selector, reason);
    }

    function _balances(address account) internal view returns (uint256, uint256) {
        return (token0.balanceOf(account), token1.balanceOf(account));
    }

    function _assertHelperHoldsNothing() internal view {
        assertEq(token0.balanceOf(address(helper)), 0);
        assertEq(token1.balanceOf(address(helper)), 0);
    }

    //---------------------------------------//
    // The pool a few basis points off       //
    //---------------------------------------//

    /// @dev The pool rests 8 bps above the reference: inside what arbitrage leaves, outside what
    /// the vault accepts. A plain rebalance is refused; the helper's executes.
    function test_poolEightBpsOff_plainRefused_helperExecutes() public {
        _setPoolOff(true, 790);
        assertEq(_deviation(), 8);
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent);

        vm.expectRevert(_refused(ICuratedVault.Refusal.PoolOffReference));
        hook.rebalance(intent, signature);

        (uint256 before0, uint256 before1) = _balances(keeper);
        vm.prank(keeper);
        (bool zeroForOne, uint256 amountIn, uint256 amountOut) =
            helper.tradeBackAndRebalance(intent, signature, 0, MAX_IN, MAX_IN);

        assertEq(hook.nonce(), 1);
        assertEq(hook.tickLower(), intent.tickLower);
        assertEq(_poolSqrt(), _refSqrt());
        // Above the reference the pool is sold currency0.
        assertTrue(zeroForOne);
        assertGt(amountIn, 0);
        assertGt(amountOut, 0);
        (uint256 after0, uint256 after1) = _balances(keeper);
        assertEq(before0 - after0, amountIn);
        assertEq(after1 - before1, amountOut);
        _assertHelperHoldsNothing();
    }

    function test_poolEightBpsBelow_helperExecutesTheOtherWay() public {
        _setPoolOff(false, 790);
        assertEq(_deviation(), 8);
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent);
        (uint256 before0, uint256 before1) = _balances(keeper);

        vm.expectEmit(true, false, false, false, address(helper));
        emit TradedBack(keeper, false, 0, 0, 0);
        vm.prank(keeper);
        (bool zeroForOne, uint256 amountIn, uint256 amountOut) =
            helper.tradeBackAndRebalance(intent, signature, 0, MAX_IN, MAX_IN);

        assertFalse(zeroForOne);
        assertEq(hook.nonce(), 1);
        assertEq(_poolSqrt(), _refSqrt());
        (uint256 after0, uint256 after1) = _balances(keeper);
        assertEq(before1 - after1, amountIn);
        assertEq(after0 - before0, amountOut);
        _assertHelperHoldsNothing();
    }

    /// @dev The keeper only closes the distance the vault needs closed: the trade stops 4 bps from
    /// the reference and costs less than going all the way.
    function test_targetInsideTheBound_tradesLess() public {
        _setPoolOff(true, 790);
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent);

        uint256 snapshot = vm.snapshotState();
        vm.prank(keeper);
        (, uint256 fullIn,) = helper.tradeBackAndRebalance(intent, signature, 0, MAX_IN, MAX_IN);
        vm.revertToState(snapshot);

        vm.prank(keeper);
        (, uint256 partIn,) = helper.tradeBackAndRebalance(intent, signature, 4, MAX_IN, MAX_IN);
        assertEq(hook.nonce(), 1);
        assertLt(partIn, fullIn);
        assertGt(_poolSqrt(), _refSqrt());
    }

    /// @dev A pool already within the target is not traded: the call is a plain rebalance.
    function test_poolWithinTheTarget_nothingTraded() public {
        _setPoolOff(true, 290);
        uint160 sqrtBefore = _poolSqrt();
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent);
        (uint256 before0, uint256 before1) = _balances(keeper);

        vm.prank(keeper);
        (, uint256 amountIn, uint256 amountOut) = helper.tradeBackAndRebalance(intent, signature, 5, MAX_IN, MAX_IN);

        assertEq(amountIn, 0);
        assertEq(amountOut, 0);
        assertEq(hook.nonce(), 1);
        assertEq(_poolSqrt(), sqrtBefore);
        (uint256 after0, uint256 after1) = _balances(keeper);
        assertEq(after0, before0);
        assertEq(after1, before1);
    }

    /// @dev The keeper's cap is a cap: the trade never takes more, and here it is enough.
    function test_maxInput_isNeverExceeded() public {
        _setPoolOff(true, 790);
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent);
        uint256 snapshot = vm.snapshotState();
        vm.prank(keeper);
        (, uint256 needed,) = helper.tradeBackAndRebalance(intent, signature, 4, MAX_IN, MAX_IN);
        vm.revertToState(snapshot);

        // Exactly what the trade to the target takes.
        vm.prank(keeper);
        (, uint256 amountIn,) = helper.tradeBackAndRebalance(intent, signature, 4, needed, 0);
        assertEq(amountIn, needed);
        assertEq(hook.nonce(), 1);
    }

    //----------------------------------------------//
    // The vault's checks, through the helper       //
    //----------------------------------------------//

    /// @dev A cap too small to reach the bound: the swap stops short, the vault refuses, and the
    /// keeper has paid nothing.
    function test_maxInputTooSmall_vaultRefuses_tradeUndone() public {
        _setPoolOff(true, 2000);
        uint160 sqrtBefore = _poolSqrt();
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent);
        (uint256 before0, uint256 before1) = _balances(keeper);

        vm.expectRevert(_refused(ICuratedVault.Refusal.PoolOffReference));
        vm.prank(keeper);
        helper.tradeBackAndRebalance(intent, signature, 0, 1e6, 1e6);

        assertEq(_poolSqrt(), sqrtBefore);
        (uint256 after0, uint256 after1) = _balances(keeper);
        assertEq(after0, before0);
        assertEq(after1, before1);
        assertEq(hook.nonce(), 0);
    }

    /// @dev No allowance for the direction the pool needs: nothing is traded and the vault refuses.
    function test_noInputForTheNeededDirection_vaultRefuses() public {
        _setPoolOff(true, 790);
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent);

        vm.expectRevert(_refused(ICuratedVault.Refusal.PoolOffReference));
        vm.prank(keeper);
        helper.tradeBackAndRebalance(intent, signature, 0, 0, MAX_IN);
    }

    /// @dev A target further out than the vault's bound leaves the pool where the vault refuses.
    function test_targetBeyondTheBound_vaultRefuses() public {
        _setPoolOff(true, 2000);
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent);

        vm.expectRevert(_refused(ICuratedVault.Refusal.PoolOffReference));
        vm.prank(keeper);
        helper.tradeBackAndRebalance(intent, signature, 8, MAX_IN, MAX_IN);

        // One basis point inside the bound is enough.
        vm.prank(keeper);
        helper.tradeBackAndRebalance(intent, signature, POOL_DEVIATION_CEILING_BPS, MAX_IN, MAX_IN);
        assertEq(hook.nonce(), 1);
        assertLe(_deviation(), POOL_DEVIATION_CEILING_BPS);
    }

    /// @dev The helper cannot place a range at a pushed price. Someone pushes the pool 1% and
    /// submits, through the helper, an intent around the pushed price: the helper's trade goes
    /// towards the reference, never to the pushed price, and the vault refuses the range as it
    /// would have without the helper. Everything is undone.
    function test_pushedPrice_intentAroundIt_isRefusedThroughTheHelper() public {
        _setPoolOff(true, 10_000);
        uint160 pushed = _poolSqrt();
        (, int24 pushedTick,,) = manager.getSlot0(poolKey.toId());
        ICuratedVault.RebalanceIntent memory followsPool = _intent(_floor(pushedTick), 300);
        bytes memory signature = _sign(followsPool);

        // Whatever target and caps the caller picks.
        uint256[4] memory targets = [uint256(0), 5, 100, 10_000];
        for (uint256 i; i < targets.length; ++i) {
            vm.expectRevert(_refused(ICuratedVault.Refusal.RangeOffReference));
            vm.prank(keeper);
            helper.tradeBackAndRebalance(followsPool, signature, targets[i], MAX_IN, MAX_IN);
        }
        vm.expectRevert(_refused(ICuratedVault.Refusal.RangeOffReference));
        vm.prank(keeper);
        helper.tradeBackAndRebalance(followsPool, signature, 0, 0, 0);

        assertEq(_poolSqrt(), pushed);
        assertEq(hook.nonce(), 0);
        assertEq(hook.tickLower(), _refTick(MID) - HALF_WIDTH);
    }

    /// @dev Nor does it let a range on the reference execute at a pushed price: with a target that
    /// leaves the pool pushed, the vault's pool-price check refuses.
    function test_pushedPrice_intentOnTheReference_needsThePoolBack() public {
        _setPoolOff(false, 10_000);
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent);

        vm.expectRevert(_refused(ICuratedVault.Refusal.PoolOffReference));
        vm.prank(keeper);
        helper.tradeBackAndRebalance(intent, signature, 99, MAX_IN, MAX_IN);

        vm.prank(keeper);
        helper.tradeBackAndRebalance(intent, signature, 0, MAX_IN, MAX_IN);
        assertEq(_poolSqrt(), _refSqrt());
        assertEq(hook.nonce(), 1);
    }

    /// @dev The helper trades towards the reference of this block, not towards the price an
    /// intent was signed for: when the reference has moved away from the intent, it is refused.
    function test_referenceMoved_staleIntentIsRefused() public {
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent);
        ref.setMid(MID * 101 / 100);

        vm.expectRevert(_refused(ICuratedVault.Refusal.RangeOffReference));
        vm.prank(keeper);
        helper.tradeBackAndRebalance(intent, signature, 0, MAX_IN, MAX_IN);
    }

    function test_noReference_reverts() public {
        _setPoolOff(true, 790);
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent);

        ref.setAvailable(false);
        vm.expectRevert(RebalanceHelper.NoReference.selector);
        vm.prank(keeper);
        helper.tradeBackAndRebalance(intent, signature, 0, MAX_IN, MAX_IN);

        ref.setAvailable(true);
        ref.setMid(0);
        vm.expectRevert(RebalanceHelper.NoReference.selector);
        vm.prank(keeper);
        helper.tradeBackAndRebalance(intent, signature, 0, MAX_IN, MAX_IN);
    }

    /// @dev An intent the curator did not sign: the vault reverts and the trade is undone.
    function test_wrongSigner_reverts_tradeUndone() public {
        _setPoolOff(true, 790);
        uint160 sqrtBefore = _poolSqrt();
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent, 0xBAD);
        (uint256 before0,) = _balances(keeper);

        vm.expectRevert(CuratedVaultHook.InvalidSignature.selector);
        vm.prank(keeper);
        helper.tradeBackAndRebalance(intent, signature, 0, MAX_IN, MAX_IN);

        assertEq(_poolSqrt(), sqrtBefore);
        (uint256 after0,) = _balances(keeper);
        assertEq(after0, before0);
    }

    function test_expiredIntent_reverts() public {
        _setPoolOff(true, 790);
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent);
        skip(61);

        vm.expectRevert(_refused(ICuratedVault.Refusal.Expired));
        vm.prank(keeper);
        helper.tradeBackAndRebalance(intent, signature, 0, MAX_IN, MAX_IN);
    }

    /// @dev The block's rebalances are counted the same through the helper.
    function test_rateLimit_holdsThroughTheHelper() public {
        _setPoolOff(true, 790);
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent);
        vm.prank(keeper);
        helper.tradeBackAndRebalance(intent, signature, 0, MAX_IN, MAX_IN);

        _setPoolOff(true, 790);
        ICuratedVault.RebalanceIntent memory next = _intent(_refTick(MID), 200);
        signature = _sign(next);
        vm.expectRevert(_refused(ICuratedVault.Refusal.RateLimited));
        vm.prank(keeper);
        helper.tradeBackAndRebalance(next, signature, 0, MAX_IN, MAX_IN);
    }

    /// @dev The intent's replay protection as well.
    function test_replay_reverts() public {
        _setPoolOff(true, 790);
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent);
        vm.prank(keeper);
        helper.tradeBackAndRebalance(intent, signature, 0, MAX_IN, MAX_IN);

        vm.roll(block.number + 1);
        vm.expectRevert(abi.encodeWithSelector(CuratedVaultHook.InvalidNonce.selector, 1));
        vm.prank(keeper);
        helper.tradeBackAndRebalance(intent, signature, 0, MAX_IN, MAX_IN);
    }

    /// @dev Only the PoolManager reaches the callback, and it only calls back whoever unlocked it:
    /// nobody can make the helper spend another keeper's allowance.
    function test_unlockCallback_onlyThePoolManager() public {
        bytes memory data = abi.encode(keeper, true, uint256(1e18), _refSqrt());
        vm.expectRevert(RebalanceHelper.OnlyPoolManager.selector);
        helper.unlockCallback(data);
    }

    /// @dev A caller without an allowance cannot trade on a keeper's.
    function test_callerPaysForItsOwnTrade() public {
        _setPoolOff(true, 790);
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent);
        (uint256 before0, uint256 before1) = _balances(keeper);

        address stranger = makeAddr("stranger");
        vm.expectRevert();
        vm.prank(stranger);
        helper.tradeBackAndRebalance(intent, signature, 0, MAX_IN, MAX_IN);

        (uint256 after0, uint256 after1) = _balances(keeper);
        assertEq(after0, before0);
        assertEq(after1, before1);
    }

    //--------//
    // Fuzz   //
    //--------//

    /// @dev The price limit is never further from the reference than asked, as the vault measures
    /// it, and always between the reference and the pool's price.
    function testFuzz_targetFor_isWithinTheDeviationOnThePoolsSide(
        uint160 refSqrt,
        uint160 poolSqrt,
        uint256 targetDeviationBps,
        bool small
    ) public view {
        refSqrt = uint160(bound(refSqrt, uint256(1) << 64, uint256(1) << 128));
        poolSqrt = uint160(bound(poolSqrt, uint256(refSqrt) / 2, uint256(refSqrt) * 2));
        // Half the runs at the distances a keeper would ask for.
        targetDeviationBps = bound(targetDeviationBps, 0, small ? 10 : 9_999);

        (bool zeroForOne, uint160 target) = helper.targetFor(refSqrt, poolSqrt, targetDeviationBps);
        if (target == 0) return;

        assertLe(ReferencePrice.deviationBps(target, refSqrt), targetDeviationBps);
        if (zeroForOne) {
            assertGe(target, refSqrt);
            assertLt(target, poolSqrt);
        } else {
            assertLe(target, refSqrt);
            assertGt(target, poolSqrt);
        }
        assertGt(target, TickMath.MIN_SQRT_PRICE);
        assertLt(target, TickMath.MAX_SQRT_PRICE);
    }

    /// @dev Wherever the pool stands and whatever the caller asks, a call either reverts and
    /// changes nothing, or executes with the pool within the vault's bound, no further from the
    /// reference than it was, the keeper within its caps and the helper empty.
    function testFuzz_anyCall_neverMovesThePoolAwayNorPassesTheBound(
        bool above,
        uint256 offset,
        uint256 targetDeviationBps,
        uint256 max0,
        uint256 max1
    ) public {
        offset = bound(offset, 0, 30_000);
        targetDeviationBps = bound(targetDeviationBps, 0, 400);
        max0 = bound(max0, 0, 1e12);
        max1 = bound(max1, 0, 1e21);
        _setPoolOff(above, offset);
        uint256 deviationBefore = _deviation();
        uint160 sqrtBefore = _poolSqrt();
        ICuratedVault.RebalanceIntent memory intent = _onReference();
        bytes memory signature = _sign(intent);
        (uint256 before0, uint256 before1) = _balances(keeper);

        vm.prank(keeper);
        try helper.tradeBackAndRebalance(intent, signature, targetDeviationBps, max0, max1) returns (
            bool zeroForOne, uint256 amountIn, uint256
        ) {
            assertLe(_deviation(), POOL_DEVIATION_CEILING_BPS);
            assertLe(_deviation(), deviationBefore);
            assertLe(amountIn, zeroForOne ? max0 : max1);
            assertEq(hook.nonce(), 1);
        } catch (bytes memory reason) {
            assertEq(reason, _refused(ICuratedVault.Refusal.PoolOffReference));
            assertEq(_poolSqrt(), sqrtBefore);
            assertGt(deviationBefore, POOL_DEVIATION_CEILING_BPS);
            (uint256 after0, uint256 after1) = _balances(keeper);
            assertEq(after0, before0);
            assertEq(after1, before1);
            assertEq(hook.nonce(), 0);
        }
        _assertHelperHoldsNothing();
    }
}
