// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {ICuratedVault} from "../src/interfaces/ICuratedVault.sol";
import {ReferencePrice} from "../src/libraries/ReferencePrice.sol";
import {VaultSetup} from "./utils/VaultSetup.sol";
import {MockERC1271Wallet} from "./mocks/MockERC1271Wallet.sol";

contract CuratedVaultHookTest is VaultSetup {
    using StateLibrary for IPoolManager;

    event Rebalanced(bytes32 indexed intentHash, uint256 refMid, int24 rangeCentre, uint256 venuesUsed);
    event Refused(bytes32 indexed intentHash, ICuratedVault.Refusal reason, uint256 refMid);

    function setUp() public {
        _deployVault(false);
    }

    function _poolDeviationBps() internal view returns (uint256) {
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(poolKey.toId());
        return ReferencePrice.deviationBps(sqrtPriceX96, hook.referenceSqrtPriceX96(ref.mid()));
    }

    function _balances(address account) internal view returns (uint256 balance0, uint256 balance1) {
        balance0 = currency0.balanceOf(account);
        balance1 = currency1.balanceOf(account);
    }

    function _expectRefusal(ICuratedVault.Refusal reason) internal {
        vm.expectRevert(abi.encodeWithSelector(CuratedVaultHook.RebalanceRefused.selector, reason));
    }

    /// @dev Signs first: the signing helper calls the hook, and `expectRevert` applies to the next call.
    function _rebalanceExpecting(ICuratedVault.RebalanceIntent memory intent, ICuratedVault.Refusal reason) internal {
        bytes memory signature = _sign(intent);
        _expectRefusal(reason);
        hook.rebalance(intent, signature);
    }

    /// @dev A tick about `bps` basis points away from the reference tick, on the spacing grid.
    function _offReference(int256 bps) internal view returns (int24) {
        return _refTick(MID) + int24(bps / SPACING * SPACING);
    }

    //----------------------//
    // Permissions and pool //
    //----------------------//

    function test_permissions_onlyInitializeAndAddLiquidity() public view {
        Hooks.Permissions memory p = hook.getHookPermissions();
        assertTrue(p.beforeInitialize);
        assertTrue(p.beforeAddLiquidity);
        assertFalse(p.afterInitialize);
        assertFalse(p.afterAddLiquidity);
        assertFalse(p.beforeRemoveLiquidity);
        assertFalse(p.afterRemoveLiquidity);
        assertFalse(p.beforeSwap);
        assertFalse(p.afterSwap);
        assertFalse(p.beforeDonate);
        assertFalse(p.afterDonate);
        assertFalse(p.beforeSwapReturnDelta);
        assertFalse(p.afterSwapReturnDelta);
        assertFalse(p.afterAddLiquidityReturnDelta);
        assertFalse(p.afterRemoveLiquidityReturnDelta);

        // The same, read from the address the PoolManager looks at.
        uint160 flags = uint160(address(hook)) & Hooks.ALL_HOOK_MASK;
        assertEq(flags, uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG));
    }

    function test_pool_onlyTheVaultInitializes() public {
        // Any other pool that names this hook: another fee tier.
        PoolKey memory other = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));
        uint160 sqrtPriceX96 = hook.referenceSqrtPriceX96(MID);
        vm.expectRevert();
        manager.initialize(other, sqrtPriceX96);

        vm.expectRevert(CuratedVaultHook.AlreadyInitialized.selector);
        hook.initializePool(sqrtPriceX96, -600, 600);
    }

    function test_pool_onlyTheVaultAddsLiquidity() public {
        _seed(alice);
        ModifyLiquidityParams memory params =
            ModifyLiquidityParams(hook.tickLower(), hook.tickUpper(), 1e12, bytes32(0));
        vm.expectRevert();
        modifyLiquidityRouter.modifyLiquidity(poolKey, params, "");
    }

    function test_initializePool_onlyOwnerAndValidRange() public {
        CuratedVaultHook fresh = _deployHook(manager, ref, address(this), bob, currency0, currency1);

        uint160 sqrtPriceX96 = hook.referenceSqrtPriceX96(MID);

        vm.prank(alice);
        vm.expectRevert(CuratedVaultHook.NotOwner.selector);
        fresh.initializePool(sqrtPriceX96, -600, 600);

        // Narrower than the minimum width.
        vm.expectRevert(CuratedVaultHook.InvalidRange.selector);
        fresh.initializePool(sqrtPriceX96, 0, 50);

        vm.prank(alice);
        vm.expectRevert(CuratedVaultHook.NotInitialized.selector);
        fresh.deposit(1e12, 1, 1, alice);
    }

    //----------------------//
    // Deposit and withdraw //
    //----------------------//

    function test_deposit_firstMintsLiquidityAsShares() public {
        (uint256 before0, uint256 before1) = _balances(alice);
        uint256 shares = _seed(alice);
        (uint256 after0, uint256 after1) = _balances(alice);

        assertEq(hook.totalSupply(), shares);
        assertEq(hook.balanceOf(alice), shares - hook.MINIMUM_SHARES());
        assertEq(hook.positionLiquidity(), shares);
        assertApproxEqRel(before0 - after0, 18_000e6, 3e16);
        assertApproxEqRel(before1 - after1, 10 ether, 1e15);

        (uint256 idle0, uint256 idle1) = hook.idleBalances();
        assertEq(idle0 + idle1, 0);
    }

    function test_deposit_firstTooSmallReverts() public {
        vm.prank(alice);
        vm.expectRevert();
        hook.deposit(1e5, type(uint256).max, type(uint256).max, alice);
    }

    function test_deposit_firstWorksAfterTokensWereSentToTheVault() public {
        // One unit of either token, sent before anybody deposited.
        IERC20(Currency.unwrap(currency0)).transfer(address(hook), 1);
        IERC20(Currency.unwrap(currency1)).transfer(address(hook), 1);

        uint256 shares = _seed(alice);
        assertEq(hook.totalSupply(), shares);
        assertEq(hook.balanceOf(alice), shares - hook.MINIMUM_SHARES());
        assertEq(hook.positionLiquidity(), shares);

        // What was sent is in the vault's balance and in nobody's shares: the next deposit pays
        // nothing towards it and alice takes none of it out.
        vm.prank(bob);
        hook.deposit(shares, type(uint256).max, type(uint256).max, bob);
        (uint256 idle0, uint256 idle1) = hook.idleBalances();
        assertEq(idle0 + idle1, 0);
        uint256 held = hook.balanceOf(alice);
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(held, 0, 0, alice);
        assertGt(out0, 0);
        assertGt(out1, 0);
        (uint256 balance0, uint256 balance1) = _balances(address(hook));
        assertEq(balance0, 1);
        assertEq(balance1, 1);
    }

    /// @dev Leaves the vault with `kept` shares besides the locked ones, backed by dust.
    function _dustSupply(uint256 kept) internal {
        vm.startPrank(bob);
        hook.deposit(1e6, type(uint256).max, type(uint256).max, bob);
        hook.withdraw(hook.balanceOf(bob) - kept, 0, 0, bob);
        vm.stopPrank();
        assertEq(hook.totalSupply(), hook.MINIMUM_SHARES() + kept);
    }

    /// @dev An ordinary deposit of about 18,000 "USDC" and 10 "WETH" costs about that.
    function _assertOrdinaryDepositCostsWhatItShould() internal {
        uint256 shares = _liquidityFor(18_000e6, 10 ether);
        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = hook.deposit(shares, 20_000e6, 11 ether, alice);
        assertApproxEqRel(paid0, 18_000e6, 3e16);
        assertApproxEqRel(paid1, 10 ether, 1e15);
    }

    /// @dev A supply of dust and one "USDC" sent to the vault made every share cost a thousandth
    /// of that "USDC" and no deposit affordable. What is sent to the vault prices nothing.
    function test_deposit_dustSupplyAndTokensSentDoNotPriceOutTheNextDeposit() public {
        _dustSupply(0);
        vm.prank(bob);
        IERC20(Currency.unwrap(currency0)).transfer(address(hook), 1e6);
        _assertOrdinaryDepositCostsWhatItShould();
    }

    function test_deposit_dustSupplyWithAShareKeptAndTokensSent() public {
        _dustSupply(1);
        vm.prank(bob);
        IERC20(Currency.unwrap(currency0)).transfer(address(hook), 1e6);
        _assertOrdinaryDepositCostsWhatItShould();
    }

    /// @dev The other way to hand the vault tokens is through the pool, as fees of its position.
    /// Those are the supply's, and when the supply is only the locked shares the next deposit
    /// starts the vault over and takes them with it.
    function test_deposit_lockedSharesAndADonationThroughThePoolStartOver() public {
        _dustSupply(0);
        donateRouter.donate(poolKey, 1e6, 0, "");

        uint256 shares = _liquidityFor(18_000e6, 10 ether);
        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = hook.deposit(shares, 20_000e6, 11 ether, alice);
        assertApproxEqRel(paid0, 18_000e6, 3e16);
        assertApproxEqRel(paid1, 10 ether, 1e15);
        assertEq(hook.balanceOf(alice), shares);

        uint256 held = hook.balanceOf(alice);
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(held, 0, 0, alice);
        assertGe(out0 + 1e6 / 1000, paid0);
        assertApproxEqAbs(out1, paid1, 1e6);
    }

    function test_deposit_secondIsProRata() public {
        uint256 seeded = _seed(alice);
        (uint256 total0, uint256 total1) = hook.totalAssets();

        (uint256 before0, uint256 before1) = _balances(bob);
        vm.prank(bob);
        (uint256 paid0, uint256 paid1) = hook.deposit(seeded / 2, type(uint256).max, type(uint256).max, bob);
        (uint256 after0, uint256 after1) = _balances(bob);

        assertEq(before0 - after0, paid0);
        assertEq(before1 - after1, paid1);
        assertApproxEqRel(paid0, total0 / 2, 1e9);
        assertApproxEqRel(paid1, total1 / 2, 1e9);
        assertEq(hook.balanceOf(bob), seeded / 2);
        assertEq(hook.positionLiquidity(), seeded + seeded / 2);
    }

    function test_shareCap_boundsDepositsAndNeverWithdrawals() public {
        uint256 seeded = _seed(alice);
        vm.expectEmit(address(hook));
        emit CuratedVaultHook.ShareCapSet(seeded + seeded / 2);
        hook.setShareCap(seeded + seeded / 2);

        // A deposit that would pass the cap reverts; one that reaches it exactly goes in.
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(CuratedVaultHook.ShareCapExceeded.selector, seeded + seeded / 2));
        hook.deposit(seeded / 2 + 1, type(uint256).max, type(uint256).max, bob);
        vm.prank(bob);
        hook.deposit(seeded / 2, type(uint256).max, type(uint256).max, bob);
        assertEq(hook.totalSupply(), hook.shareCap());

        // A cap below the supply stops deposits and leaves every exit open.
        hook.setShareCap(1);
        uint256 aliceShares = hook.balanceOf(alice);
        vm.prank(alice);
        hook.withdraw(aliceShares, 0, 0, alice);
        assertEq(hook.balanceOf(alice), 0);

        // Zero lifts the cap.
        hook.setShareCap(0);
        vm.prank(bob);
        hook.deposit(seeded, type(uint256).max, type(uint256).max, bob);
    }

    function test_shareCap_onlyOwner() public {
        vm.prank(alice);
        vm.expectRevert(CuratedVaultHook.NotOwner.selector);
        hook.setShareCap(1);
    }

    function test_deposit_respectsMaxAmounts() public {
        uint256 seeded = _seed(alice);
        vm.prank(bob);
        vm.expectRevert();
        hook.deposit(seeded, 1, type(uint256).max, bob);
    }

    function test_deposit_liquidityBeyondInt128Reverts() public {
        _useWidePoolBound();
        _deployVault(false);
        _seedAndConcentrate();
        uint256 supply = hook.totalSupply();
        uint256 liquidity = hook.positionLiquidity();
        (uint256 total0, uint256 total1) = hook.totalAssets();

        // Shares whose pro rata liquidity is within 2^127 of 2^256: read as a signed number it is
        // a small negative one, a removal of liquidity. The supply has room for them.
        uint256 shares = FullMath.mulDiv(type(uint256).max, supply, liquidity);
        assertLt(int256(FullMath.mulDivRoundingUp(liquidity, shares, supply)), 0);

        vm.prank(bob);
        vm.expectRevert(SafeCast.SafeCastOverflow.selector);
        hook.deposit(shares, 0, 0, bob);

        // The largest liquidity the pool takes in one call is refused the same way one unit above.
        shares = FullMath.mulDiv(uint256(uint128(type(int128).max)) + 1, supply, liquidity) + 1;
        vm.prank(bob);
        vm.expectRevert(SafeCast.SafeCastOverflow.selector);
        hook.deposit(shares, type(uint256).max, type(uint256).max, bob);

        assertEq(hook.totalSupply(), supply);
        assertEq(hook.positionLiquidity(), liquidity);
        (uint256 after0, uint256 after1) = hook.totalAssets();
        assertEq(after0, total0);
        assertEq(after1, total1);
    }

    function test_withdraw_returnsWhatWasDeposited() public {
        _seed(alice);
        uint256 shares = hook.totalSupply() / 3;
        vm.startPrank(bob);
        (uint256 paid0, uint256 paid1) = hook.deposit(shares, type(uint256).max, type(uint256).max, bob);
        (uint256 out0, uint256 out1) = hook.withdraw(shares, 0, 0, bob);
        vm.stopPrank();

        // Rounded against the depositor on the way in and on the way out: never a profit.
        assertLe(out0, paid0);
        assertLe(out1, paid1);
        assertApproxEqAbs(out0, paid0, 3);
        assertApproxEqAbs(out1, paid1, 3);
        assertEq(hook.balanceOf(bob), 0);
    }

    function test_withdraw_respectsMinAmounts() public {
        _seed(alice);
        uint256 shares = hook.balanceOf(alice);
        vm.prank(alice);
        vm.expectRevert();
        hook.withdraw(shares, type(uint256).max, 0, alice);
    }

    function test_withdraw_paysFeesProRata() public {
        _seed(alice);
        uint256 half = hook.totalSupply();
        vm.prank(bob);
        hook.deposit(half, type(uint256).max, type(uint256).max, bob);

        // Trade back and forth: the position earns fees in both currencies.
        swap(poolKey, true, -1_000e6, "");
        swap(poolKey, false, -0.5 ether, "");

        (uint256 total0, uint256 total1) = hook.totalAssets();
        vm.prank(bob);
        (uint256 out0, uint256 out1) = hook.withdraw(half, 0, 0, bob);

        // Bob holds half the supply and gets half of principal plus fees, so more than half of the
        // principal alone.
        assertGt(out0, total0 / 2);
        assertGt(out1, total1 / 2);
        assertApproxEqRel(out0, total0 / 2, 1e15);
        assertApproxEqRel(out1, total1 / 2, 1e15);
    }

    function test_withdraw_worksWithoutReferenceOrCurator() public {
        _seed(alice);
        ref.setReverting(true);
        _replaceCurator(hook, makeAddr("nobody"));
        uint256 reads = ref.reads();

        uint256 shares = hook.balanceOf(alice);
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(shares, 0, 0, alice);

        assertApproxEqRel(out0, 18_000e6, 3e16);
        assertApproxEqRel(out1, 10 ether, 1e15);
        assertEq(ref.reads(), reads, "withdraw read the reference");
    }

    function test_withdraw_allSharesAfterRebalanceLeavesDust() public {
        _seed(alice);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        hook.rebalance(intent, _sign(intent));

        uint256 shares = hook.balanceOf(alice);
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(shares, 0, 0, alice);
        assertApproxEqRel(out0, 18_000e6, 3e16);
        assertApproxEqRel(out1, 10 ether, 1e15);
    }

    function test_swaps_neverReadTheReference() public {
        _seed(alice);
        ref.setReverting(true);
        swap(poolKey, true, -1_000e6, "");
        swap(poolKey, false, -0.5 ether, "");
        assertEq(ref.reads(), 0);
    }

    //------------//
    // Rebalance  //
    //------------//

    function test_rebalance_honestIntentExecutes() public {
        _seed(alice);
        int24 centre = _refTick(MID);
        ICuratedVault.RebalanceIntent memory intent = _intent(centre, 300);
        (uint256 total0Before, uint256 total1Before) = hook.totalAssets();

        vm.expectEmit(true, false, false, true, address(hook));
        emit Rebalanced(hook.hashIntent(intent), MID, centre, 5);
        vm.prank(bob); // anyone submits
        hook.rebalance(intent, _sign(intent));

        assertEq(hook.tickLower(), centre - 300);
        assertEq(hook.tickUpper(), centre + 300);
        assertEq(hook.nonce(), 1);
        assertGt(hook.positionLiquidity(), 0);

        // Nothing left the vault: the same tokens, now split between the new range and idle.
        (uint256 total0After, uint256 total1After) = hook.totalAssets();
        assertApproxEqAbs(total0After, total0Before, 2);
        assertApproxEqAbs(total1After, total1Before, 2);
    }

    function test_rebalance_refusesRangeOffReference() public {
        _seed(alice);
        ICuratedVault.RebalanceIntent memory intent = _intent(_offReference(40), 300);
        bytes memory signature = _sign(intent);

        _expectRefusal(ICuratedVault.Refusal.RangeOffReference);
        hook.rebalance(intent, signature);
    }

    function test_tryRebalance_recordsRefusalWithoutReverting() public {
        _seed(alice);
        int24 lowerBefore = hook.tickLower();
        uint128 liquidityBefore = hook.positionLiquidity();
        ICuratedVault.RebalanceIntent memory intent = _intent(_offReference(-40), 300);

        vm.expectEmit(true, false, false, true, address(hook));
        emit Refused(hook.hashIntent(intent), ICuratedVault.Refusal.RangeOffReference, MID);
        (bool executed, ICuratedVault.Refusal reason) = hook.tryRebalance(intent, _sign(intent));

        assertFalse(executed);
        assertEq(uint8(reason), uint8(ICuratedVault.Refusal.RangeOffReference));
        assertEq(hook.nonce(), 0, "a refusal consumed the nonce");
        assertEq(hook.tickLower(), lowerBefore);
        assertEq(hook.positionLiquidity(), liquidityBefore);
    }

    function test_tryRebalance_executesAnHonestIntent() public {
        _seed(alice);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        (bool executed,) = hook.tryRebalance(intent, _sign(intent));
        assertTrue(executed);
        assertEq(hook.nonce(), 1);
    }

    function test_rebalance_intentCanBeStricterThanTheCeiling() public {
        _seed(alice);
        // About 20 bps off: inside the 30 bps ceiling, outside a 10 bps intent.
        ICuratedVault.RebalanceIntent memory intent = _intent(_offReference(20), 300);
        intent.maxDeviationBps = 10;
        _rebalanceExpecting(intent, ICuratedVault.Refusal.RangeOffReference);

        intent.maxDeviationBps = 25;
        hook.rebalance(intent, _sign(intent));
    }

    function test_rebalance_intentCannotRaiseTheCeiling() public {
        _seed(alice);
        ICuratedVault.RebalanceIntent memory intent = _intent(_offReference(40), 300);
        intent.maxDeviationBps = 5_000;
        _rebalanceExpecting(intent, ICuratedVault.Refusal.RangeOffReference);
    }

    function test_rebalance_followsTheReferenceWhenItMoves() public {
        _seed(alice);
        // The reference moves 1% and the old centre is now off it.
        uint256 newMid = MID * 101 / 100;
        ref.setMid(newMid);

        ICuratedVault.RebalanceIntent memory stale = _intent(_refTick(MID), 300);
        _rebalanceExpecting(stale, ICuratedVault.Refusal.RangeOffReference);

        // The pool's price is still at the old reference, 1% off the new one: no range is placed
        // until it has been traded there.
        ICuratedVault.RebalanceIntent memory fresh = _intent(_refTick(newMid), 50);
        _rebalanceExpecting(fresh, ICuratedVault.Refusal.PoolOffReference);

        _movePoolToMid(newMid);
        hook.rebalance(fresh, _sign(fresh));
        assertEq(hook.tickLower(), _refTick(newMid) - 50);
    }

    function test_rebalance_replayIsRejected() public {
        _seed(alice);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        bytes memory signature = _sign(intent);
        hook.rebalance(intent, signature);

        vm.roll(block.number + 1);
        vm.expectRevert(abi.encodeWithSelector(CuratedVaultHook.InvalidNonce.selector, 1));
        hook.rebalance(intent, signature);
        vm.expectRevert(abi.encodeWithSelector(CuratedVaultHook.InvalidNonce.selector, 1));
        hook.tryRebalance(intent, signature);
    }

    function test_rebalance_executingOneIntentVoidsItsAlternatives() public {
        _seed(alice);
        ICuratedVault.RebalanceIntent memory narrow = _intent(_refTick(MID), 100);
        ICuratedVault.RebalanceIntent memory wide = _intent(_refTick(MID), 500);
        bytes memory wideSignature = _sign(wide);
        hook.rebalance(narrow, _sign(narrow));

        vm.roll(block.number + 1);
        vm.expectRevert(abi.encodeWithSelector(CuratedVaultHook.InvalidNonce.selector, 1));
        hook.rebalance(wide, wideSignature);
    }

    function test_rebalance_expiredIntentIsRefused() public {
        _seed(alice);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        bytes memory signature = _sign(intent);

        vm.warp(intent.deadline);
        uint256 snapshot = vm.snapshotState();
        hook.rebalance(intent, signature); // the deadline itself is still valid
        vm.revertToState(snapshot);

        vm.warp(uint256(intent.deadline) + 1);
        _expectRefusal(ICuratedVault.Refusal.Expired);
        hook.rebalance(intent, signature);

        // Nothing about the block in that: no record either, however often it is submitted.
        vm.recordLogs();
        _expectRefusal(ICuratedVault.Refusal.Expired);
        hook.tryRebalance(intent, signature);
        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(hook.lastRefusedBlock(hook.hashIntent(intent)), 0);
        assertEq(ref.reads(), 0, "an expired intent paid for a reference read");
    }

    /// @dev What is wrong with an intent before the reference is read reverts on both paths.
    function test_tryRebalance_revertsForWhatIsFoundBeforeTheRead() public {
        _seed(alice);
        ICuratedVault.RebalanceIntent memory narrow = _intent(_refTick(MID), 20);
        bytes memory signature = _sign(narrow);
        _expectRefusal(ICuratedVault.Refusal.RangeTooNarrow);
        hook.tryRebalance(narrow, signature);

        ICuratedVault.RebalanceIntent memory inverted = _intent(_refTick(MID), 300);
        (inverted.tickLower, inverted.tickUpper) = (inverted.tickUpper, inverted.tickLower);
        signature = _sign(inverted);
        _expectRefusal(ICuratedVault.Refusal.InvalidRange);
        hook.tryRebalance(inverted, signature);

        ICuratedVault.RebalanceIntent memory first = _intent(_refTick(MID), 300);
        hook.rebalance(first, _sign(first));
        ICuratedVault.RebalanceIntent memory second = _intent(_refTick(MID), 200);
        signature = _sign(second);
        _expectRefusal(ICuratedVault.Refusal.RateLimited);
        hook.tryRebalance(second, signature);
        assertEq(ref.reads(), 1);
    }

    function test_rebalance_wrongSignerReverts() public {
        _seed(alice);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        bytes memory signature = _sign(intent, 0xBAD);

        vm.expectRevert(CuratedVaultHook.InvalidSignature.selector);
        hook.rebalance(intent, signature);
        // Not the curator's intent: nothing to record, so the non-reverting path reverts as well.
        vm.expectRevert(CuratedVaultHook.InvalidSignature.selector);
        hook.tryRebalance(intent, signature);
    }

    function test_rebalance_tamperedIntentReverts() public {
        _seed(alice);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        bytes memory signature = _sign(intent);

        intent.tickUpper += SPACING;
        vm.expectRevert(CuratedVaultHook.InvalidSignature.selector);
        hook.rebalance(intent, signature);
    }

    function test_rebalance_signatureIsBoundToChainAndContract() public {
        _seed(alice);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        bytes memory signature = _sign(intent);

        // Another vault with the same curator does not accept it.
        CuratedVaultHook other = _deployHook(manager, ref, address(this), bob, currency0, currency1);
        _replaceCurator(other, curator);
        other.initializePool(hook.referenceSqrtPriceX96(MID), hook.tickLower(), hook.tickUpper());
        intent.nonce = other.nonce();
        bytes memory resigned = _sign(intent);
        vm.expectRevert(CuratedVaultHook.InvalidSignature.selector);
        other.rebalance(intent, resigned);

        // Nor does this vault on another chain.
        intent.nonce = hook.nonce();
        vm.chainId(10);
        vm.expectRevert(CuratedVaultHook.InvalidSignature.selector);
        hook.rebalance(intent, signature);
    }

    function test_rebalance_contractCuratorSignsThroughERC1271() public {
        _seed(alice);
        MockERC1271Wallet wallet = new MockERC1271Wallet(curator);
        _replaceCurator(hook, address(wallet));

        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        hook.rebalance(intent, _sign(intent));
        assertEq(hook.tickLower(), _refTick(MID) - 300);
    }

    function test_rebalance_curatorInvalidatesOutstandingIntents() public {
        _seed(alice);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        bytes memory signature = _sign(intent);

        vm.prank(alice);
        vm.expectRevert(CuratedVaultHook.NotCurator.selector);
        hook.invalidateNonce();

        vm.prank(curator);
        hook.invalidateNonce();
        vm.expectRevert(abi.encodeWithSelector(CuratedVaultHook.InvalidNonce.selector, 1));
        hook.rebalance(intent, signature);
    }

    function test_rebalance_newCuratorVoidsTheOldOnesIntents() public {
        _seed(alice);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        bytes memory signature = _sign(intent);

        vm.prank(alice);
        vm.expectRevert(CuratedVaultHook.NotOwner.selector);
        hook.proposeCurator(alice);

        _replaceCurator(hook, vm.addr(0xBAD));
        intent.nonce = hook.nonce();
        vm.expectRevert(CuratedVaultHook.InvalidSignature.selector);
        hook.rebalance(intent, signature);
    }

    /// @dev The owner names a curator and nothing changes for `curatorDelay`: the old one still
    /// signs, the named one cannot, and depositors can leave before it does.
    function test_curator_replacementWaitsOutTheDelay() public {
        _seed(alice);
        uint256 newKey = 0xBAD;
        hook.proposeCurator(vm.addr(newKey));
        assertEq(hook.pendingCurator(), vm.addr(newKey));
        assertEq(hook.pendingCuratorFrom(), block.timestamp + CURATOR_DELAY);
        assertEq(hook.curator(), curator);

        vm.expectRevert(CuratedVaultHook.CuratorNotDue.selector);
        hook.appointCurator();
        skip(CURATOR_DELAY - 1);
        vm.expectRevert(CuratedVaultHook.CuratorNotDue.selector);
        hook.appointCurator();

        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        bytes memory byTheNamed = _sign(intent, newKey);
        vm.expectRevert(CuratedVaultHook.InvalidSignature.selector);
        hook.rebalance(intent, byTheNamed);
        hook.rebalance(intent, _sign(intent));

        uint256 held = hook.balanceOf(alice);
        vm.prank(alice);
        hook.withdraw(held, 0, 0, alice);

        // Anyone can complete it once the wait is over, once.
        skip(1);
        vm.prank(bob);
        hook.appointCurator();
        assertEq(hook.curator(), vm.addr(newKey));
        assertEq(hook.pendingCurator(), address(0));
        vm.expectRevert(CuratedVaultHook.CuratorNotDue.selector);
        hook.appointCurator();
    }

    function test_curator_namingAnotherRestartsTheWaitAndZeroWithdrawsIt() public {
        hook.proposeCurator(alice);
        skip(CURATOR_DELAY - 1);
        hook.proposeCurator(bob);
        skip(1);
        vm.expectRevert(CuratedVaultHook.CuratorNotDue.selector);
        hook.appointCurator();

        hook.proposeCurator(address(0));
        skip(CURATOR_DELAY);
        vm.expectRevert(CuratedVaultHook.CuratorNotDue.selector);
        hook.appointCurator();
        assertEq(hook.curator(), curator);
    }

    //-------//
    // Caps  //
    //-------//

    function test_caps_rangeNarrowerThanMinimumIsRefused() public {
        _seed(alice);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), MIN_RANGE_WIDTH / 2 - SPACING);
        _rebalanceExpecting(intent, ICuratedVault.Refusal.RangeTooNarrow);

        intent = _intent(_refTick(MID), MIN_RANGE_WIDTH / 2);
        hook.rebalance(intent, _sign(intent));
    }

    function test_caps_invalidRangesAreRefused() public {
        _seed(alice);
        int24 centre = _refTick(MID);

        ICuratedVault.RebalanceIntent memory intent = _intent(centre, 300);
        intent.tickLower += 1; // off the tick spacing
        _rebalanceExpecting(intent, ICuratedVault.Refusal.InvalidRange);

        intent = _intent(centre, 300);
        (intent.tickLower, intent.tickUpper) = (intent.tickUpper, intent.tickLower);
        _rebalanceExpecting(intent, ICuratedVault.Refusal.InvalidRange);

        intent = _intent(centre, 300);
        intent.tickUpper = TickMath.MAX_TICK;
        _rebalanceExpecting(intent, ICuratedVault.Refusal.InvalidRange);
    }

    /// @dev A range hundreds of thousands of ticks wide, up to the highest prices a pool can
    /// hold. The vault keeps counting what it has, the curator can leave the range, depositors exit.
    function test_caps_veryWideRangeKeepsTheAccountsAndTheNextRebalance() public {
        _seed(alice);
        (uint256 before0, uint256 before1) = hook.totalAssets();
        int24 centre = _refTick(MID);
        ICuratedVault.RebalanceIntent memory wide = _intent(centre, 501_270);
        // The upper tick and the pool's tick add up to more than the largest tick.
        assertGt(wide.tickUpper + centre, TickMath.MAX_TICK);
        hook.rebalance(wide, _sign(wide));

        (uint256 total0, uint256 total1) = hook.totalAssets();
        assertApproxEqRel(total0, before0, 1e12);
        assertApproxEqRel(total1, before1, 1e12);

        vm.roll(block.number + 1);
        ICuratedVault.RebalanceIntent memory narrow = _intent(centre, 300);
        (bool executed,) = hook.tryRebalance(narrow, _sign(narrow));
        assertTrue(executed);
        assertEq(hook.tickLower(), centre - 300);

        uint256 held = hook.balanceOf(alice);
        vm.prank(alice);
        hook.withdraw(held, 0, 0, alice);
    }

    /// @dev The same from the widest range there is, with the pool's price traded far up it.
    function test_caps_fullRangeAtAHighPriceKeepsTheAccounts() public {
        _seed(alice);
        int24 centre = _refTick(MID);
        ICuratedVault.RebalanceIntent memory full = _intent(centre, 0);
        full.boundMode = ICuratedVault.BoundMode.Inside;
        (full.tickLower, full.tickUpper) = (TickMath.minUsableTick(SPACING), TickMath.maxUsableTick(SPACING));
        hook.rebalance(full, _sign(full));

        _movePool(centre + 300_000);
        (uint256 total0, uint256 total1) = hook.totalAssets();
        assertGt(total0 + total1, 0);

        // The pool is far from the reference: a refusal, not a failure.
        vm.roll(block.number + 1);
        ICuratedVault.RebalanceIntent memory narrow = _intent(centre, 300);
        (bool executed, ICuratedVault.Refusal reason) = hook.tryRebalance(narrow, _sign(narrow));
        assertFalse(executed);
        assertEq(uint8(reason), uint8(ICuratedVault.Refusal.PoolOffReference));
    }

    function test_caps_rebalancesPerBlock() public {
        _seed(alice);
        ICuratedVault.RebalanceIntent memory first = _intent(_refTick(MID), 300);
        hook.rebalance(first, _sign(first));

        ICuratedVault.RebalanceIntent memory second = _intent(_refTick(MID), 200);
        bytes memory signature = _sign(second);
        _expectRefusal(ICuratedVault.Refusal.RateLimited);
        hook.rebalance(second, signature);

        vm.roll(block.number + 1);
        hook.rebalance(second, signature);
        assertEq(hook.nonce(), 2);
    }

    /// @dev A vault like the one in `setUp` with rebalances at least `interval` apart, seeded.
    function _deployWithInterval(uint32 interval) internal {
        // Mining the hook's salt costs more gas than one test is given.
        vm.pauseGasMetering();
        minRebalanceInterval = interval;
        _deployVault(false);
        vm.resumeGasMetering();
        _seed(alice);
    }

    function test_caps_rebalanceInterval() public {
        _deployWithInterval(4 hours);
        assertEq(hook.minRebalanceInterval(), 4 hours);

        // Refused after the reference was read: not an executed rebalance, no interval to wait.
        ref.setAvailable(false);
        ICuratedVault.RebalanceIntent memory first = _intent(_refTick(MID), 300);
        (bool executed,) = hook.tryRebalance(first, _sign(first));
        assertFalse(executed);
        ref.setAvailable(true);
        vm.roll(block.number + 1);
        hook.rebalance(first, _sign(first));

        // A block later and a second short of the interval: refused before the reference is read,
        // on both paths.
        vm.roll(block.number + 1);
        skip(4 hours - 1);
        ICuratedVault.RebalanceIntent memory second = _intent(_refTick(MID), 200);
        bytes memory signature = _sign(second);
        _expectRefusal(ICuratedVault.Refusal.RateLimited);
        hook.rebalance(second, signature);
        _expectRefusal(ICuratedVault.Refusal.RateLimited);
        hook.tryRebalance(second, signature);
        assertEq(ref.reads(), 2);

        // The interval counts from the last executed rebalance, not from the refusals.
        skip(1);
        hook.rebalance(second, signature);
        assertEq(hook.nonce(), 2);
        assertEq(hook.tickLower(), _refTick(MID) - 200);
    }

    function test_caps_rebalanceIntervalAlsoHoldsWithinTheBlock() public {
        _deployWithInterval(4 hours);
        ICuratedVault.RebalanceIntent memory first = _intent(_refTick(MID), 300);
        hook.rebalance(first, _sign(first));

        // Refused in the same block, and in the blocks after it until the interval is over.
        ICuratedVault.RebalanceIntent memory second = _intent(_refTick(MID), 200);
        bytes memory signature = _sign(second);
        _expectRefusal(ICuratedVault.Refusal.RateLimited);
        hook.rebalance(second, signature);
        vm.roll(block.number + 1);
        skip(12);
        _expectRefusal(ICuratedVault.Refusal.RateLimited);
        hook.rebalance(second, signature);
        assertEq(hook.nonce(), 1);
    }

    /// @dev Zero is no interval: one rebalance per block, with no time between blocks, as before.
    function test_caps_zeroIntervalLeavesOnlyThePerBlockLimit() public {
        _deployWithInterval(0);
        assertEq(hook.minRebalanceInterval(), 0);
        for (uint256 i; i < 3; ++i) {
            ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
            hook.rebalance(intent, _sign(intent));

            ICuratedVault.RebalanceIntent memory again = _intent(_refTick(MID), 200);
            bytes memory signature = _sign(again);
            _expectRefusal(ICuratedVault.Refusal.RateLimited);
            hook.rebalance(again, signature);
            vm.roll(block.number + 1);
        }
        assertEq(hook.nonce(), 3);
    }

    function test_constructor_rejectsInvalidDeployments() public {
        // Mining a salt for each deployment below costs more gas than one test is given.
        vm.pauseGasMetering();
        CuratedVaultHook.Params memory params = CuratedVaultHook.Params({
            poolManager: manager,
            priceReference: ref,
            owner: address(this),
            curator: curator,
            currency0: currency0,
            currency1: currency1,
            fee: FEE,
            tickSpacing: SPACING,
            curatorDelay: CURATOR_DELAY,
            minRangeWidth: MIN_RANGE_WIDTH,
            maxRebalancesPerBlock: 1,
            minRebalanceInterval: 0,
            deviationCeilingBps: 0,
            poolDeviationCeilingBps: 5,
            insideMarginBps: 20,
            shortfallCeilingBps: 10,
            swapLossCeilingBps: 30,
            minSwapQuotes: 2
        });
        bytes32 salt = _mineSalt(params);
        vm.expectRevert(CuratedVaultHook.InvalidCaps.selector);
        new CuratedVaultHook{salt: salt}(params);

        // The bound on the pool's price: no larger than the pool's fee (5 bps here), nor than
        // the margin of an `Inside` range.
        params.deviationCeilingBps = 30;
        params.poolDeviationCeilingBps = 6;
        salt = _mineSalt(params);
        vm.expectRevert(CuratedVaultHook.InvalidCaps.selector);
        new CuratedVaultHook{salt: salt}(params);

        (params.fee, params.poolDeviationCeilingBps, params.insideMarginBps) = (3000, 30, 29);
        salt = _mineSalt(params);
        vm.expectRevert(CuratedVaultHook.InvalidCaps.selector);
        new CuratedVaultHook{salt: salt}(params);

        (params.fee, params.poolDeviationCeilingBps, params.insideMarginBps) = (FEE, 5, 20);
        params.currency1 = Currency.wrap(makeAddr("another token"));
        salt = _mineSalt(params);
        vm.expectRevert(CuratedVaultHook.ReferencePairMismatch.selector);
        new CuratedVaultHook{salt: salt}(params);
    }

    //----------------//
    // No reference   //
    //----------------//

    function test_noReference_rebalanceIsRefusedAndRecorded() public {
        _seed(alice);
        ref.setAvailable(false);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        bytes memory signature = _sign(intent);

        _expectRefusal(ICuratedVault.Refusal.NoReference);
        hook.rebalance(intent, signature);

        vm.expectEmit(true, false, false, true, address(hook));
        emit Refused(hook.hashIntent(intent), ICuratedVault.Refusal.NoReference, 0);
        (bool executed,) = hook.tryRebalance(intent, signature);
        assertFalse(executed);

        // The same intent executes once the reference is back.
        ref.setAvailable(true);
        hook.rebalance(intent, signature);
    }

    function test_noReference_revertingReferenceIsARefusal() public {
        _seed(alice);
        ref.setReverting(true);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        _rebalanceExpecting(intent, ICuratedVault.Refusal.NoReference);
    }

    function test_noReference_zeroMidIsARefusal() public {
        _seed(alice);
        ref.setMid(0);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        _rebalanceExpecting(intent, ICuratedVault.Refusal.NoReference);
    }

    function test_noReference_poolKeepsTradingAndDepositorsExit() public {
        _seed(alice);
        ref.setReverting(true);

        swap(poolKey, true, -1_000e6, "");
        uint256 tenth = hook.totalSupply() / 10;
        vm.prank(bob);
        hook.deposit(tenth, type(uint256).max, type(uint256).max, bob);

        uint256 shares = hook.balanceOf(alice);
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(shares, 0, 0, alice);
        assertGt(out0, 0);
        assertGt(out1, 0);
    }

    //---------------------//
    // A pushed pool price //
    //---------------------//

    /// @dev Buys "WETH" with "USDC" until the pool's price is about 1% above the reference.
    function _pushPool() internal {
        swap(poolKey, true, -3_000e6, "");
        assertGt(_poolDeviationBps(), 60);
    }

    function test_pushedPool_intentThatFollowsThePoolIsRefused() public {
        _seed(alice);
        _pushPool();
        (, int24 poolTick,,) = manager.getSlot0(poolKey.toId());

        ICuratedVault.RebalanceIntent memory intent = _intent(_floor(poolTick), 300);
        _rebalanceExpecting(intent, ICuratedVault.Refusal.RangeOffReference);
    }

    function test_pushedPool_rangeAroundThePushedPriceIsRefused() public {
        _seed(alice);
        _pushPool();

        // Centred on the reference, but wide enough to hold the pushed price: the liquidity would
        // be placed at the pushed price.
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        _rebalanceExpecting(intent, ICuratedVault.Refusal.PoolOffReference);
    }

    function test_pushedPool_rangeClearOfThePushedPriceIsRefused() public {
        _seed(alice);
        _pushPool();
        (, int24 poolTick,,) = manager.getSlot0(poolKey.toId());

        // Centred on the reference and clear of the pushed price: refused all the same.
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 50);
        assertTrue(poolTick < intent.tickLower || poolTick >= intent.tickUpper);
        _rebalanceExpecting(intent, ICuratedVault.Refusal.PoolOffReference);

        // It executes once the pool has been traded back to the reference.
        _movePoolToMid(MID);
        hook.rebalance(intent, _sign(intent));
        assertEq(hook.tickLower(), _refTick(MID) - 50);
        assertGt(hook.positionLiquidity(), 0);
    }

    /// @dev The trade the bound on the pool's price is there for: push the price out of a narrow
    /// range, have the vault's now one-sided inventory spread over a wider one, buy it back cheaper.
    function test_pushedPool_wideningAroundAPushIsRefusedAndThePushLoses() public {
        _seed(alice);
        int24 centre = _refTick(MID);
        ICuratedVault.RebalanceIntent memory narrow = _intent(centre, 50);
        hook.rebalance(narrow, _sign(narrow));
        vm.roll(block.number + 1);
        ICuratedVault.RebalanceIntent memory wide = _intent(centre, 300);
        bytes memory signature = _sign(wide);

        (uint256 before0, uint256 before1) = _balances(address(this));
        (uint256 vault0, uint256 vault1) = hook.totalAssets();

        // Below both ranges: the vault holds only currency0 and the wide range would be one-sided.
        _movePool(centre - 400);
        assertLt(centre - 400, wide.tickLower);
        (bool executed, ICuratedVault.Refusal reason) = hook.tryRebalance(wide, signature);
        assertFalse(executed);
        assertEq(uint8(reason), uint8(ICuratedVault.Refusal.PoolOffReference));
        assertEq(hook.tickLower(), narrow.tickLower);

        // The way back goes through the same narrow range, and costs the fee twice.
        _movePool(centre);
        (uint256 after0, uint256 after1) = _balances(address(this));
        uint256 valueBefore = before0 + FullMath.mulDiv(before1, MID, 1e18);
        uint256 valueAfter = after0 + FullMath.mulDiv(after1, MID, 1e18);
        assertLt(valueAfter, valueBefore, "the push paid");

        // What it cost is in the vault, and the same intent now executes.
        hook.rebalance(wide, signature);
        (uint256 end0, uint256 end1) = hook.totalAssets();
        assertGt(end0 + FullMath.mulDiv(end1, MID, 1e18), vault0 + FullMath.mulDiv(vault1, MID, 1e18));
    }

    /// @dev The pool's price `hundredths` hundredths of a basis point above or below the reference.
    function _besideReference(bool above, uint256 hundredths) internal view returns (uint160) {
        uint256 refSqrt = hook.referenceSqrtPriceX96(MID);
        return uint160(refSqrt * (above ? 2_000_000 + hundredths : 2_000_000 - hundredths) / 2_000_000);
    }

    /// @dev What a push of the pool's price, an honest narrowing rebalance at the pushed price and
    /// a trade back to `back` leave the pusher with, valued at the reference.
    function _pushNarrowAndReturn(bool above, uint256 push, uint256 back) internal returns (int256 pnl) {
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 50);
        bytes memory signature = _sign(intent);
        (uint256 before0, uint256 before1) = _balances(address(this));

        _movePoolTo(_besideReference(above, push));
        hook.rebalance(intent, signature);
        _movePoolTo(_besideReference(above, back));

        (uint256 after0, uint256 after1) = _balances(address(this));
        pnl =
            int256(after0 + FullMath.mulDiv(after1, MID, 1e18)) - int256(before0 + FullMath.mulDiv(before1, MID, 1e18));
    }

    /// @dev The curator narrows the range twelve times over. Somebody pushes the pool's price
    /// first, as far as the deployment lets a rebalance happen, and trades back through the
    /// narrow range afterwards. With the bound at the pool's fee, every way of doing that loses:
    /// nothing placed within the fee of the reference can be bought back for more than the fee.
    function test_pushedPool_pushInsideTheBoundAroundANarrowingLoses() public {
        _seed(alice);
        uint256 snapshot = vm.snapshotState();
        uint256 ceiling = uint256(POOL_DEVIATION_CEILING_BPS) * 100;

        for (uint256 push = ceiling; push >= 100; push -= 100) {
            for (uint256 back; back < push; back += 100) {
                for (uint256 side; side < 2; ++side) {
                    vm.revertToState(snapshot);
                    assertLt(_pushNarrowAndReturn(side == 0, push - 1, back), 0, "the push paid");
                }
            }
        }
    }

    /// @dev Twice the fee from the reference, the same trade paid at this concentration, and three
    /// and six times the fee it paid well. All of them are refused now.
    function test_pushedPool_pushBeyondTheFeeIsRefused() public {
        _seed(alice);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 50);
        uint256 fee = uint256(FEE) / 100;
        for (uint256 multiple = 2; multiple <= 6; multiple += 2) {
            _movePoolTo(_besideReference(multiple % 4 == 0, fee * multiple * 100));
            _rebalanceExpecting(intent, ICuratedVault.Refusal.PoolOffReference);
        }
    }

    /// @dev Nothing is locked by the bound: with the position out of range the pool has no
    /// liquidity where its price is, and moving the price back costs nothing.
    function test_pushedPool_tradingBackToTheReferenceIsFreeOutsideTheRange() public {
        _seed(alice);
        int24 centre = _refTick(MID);
        _movePool(centre - 1000);
        assertEq(manager.getLiquidity(poolKey.toId()), 0);

        // The market did not move; the price returns to the edge of the range for no tokens.
        (uint256 before0, uint256 before1) = _balances(address(this));
        _movePool(hook.tickLower());
        (uint256 after0, uint256 after1) = _balances(address(this));
        assertEq(after0, before0);
        assertEq(after1, before1);
    }

    /// @dev A pool price one unit under the top of the new range: currency0 alone would buy more
    /// liquidity than a pool can hold, while currency1 bounds it as always.
    function test_pushedPool_priceAtTheEdgeOfTheNewRangeDoesNotBlockIt() public {
        _useWidePoolBound();
        _deployVault(false);
        _seed(alice);
        int24 centre = _refTick(MID);
        ref.setMid(_midAtTick(centre + 5));
        ICuratedVault.RebalanceIntent memory intent = _intent(centre - 20, 50);

        uint160 edge = TickMath.getSqrtPriceAtTick(intent.tickUpper) - 1;
        swapRouter.swap(poolKey, SwapParams(false, -int256(1e30), edge), PoolSwapTest.TestSettings(false, false), "");
        assertLe(_poolDeviationBps(), poolDeviationCeilingBps);

        hook.rebalance(intent, _sign(intent));
        assertEq(hook.tickUpper(), intent.tickUpper);
        assertGt(hook.positionLiquidity(), 0);
    }

    //-------------//
    // Reentrancy  //
    //-------------//

    function test_reentrancy_referenceCannotReenterTheVault() public {
        _seed(alice);
        vm.prank(alice);
        hook.transfer(address(ref), 1e9);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        bytes memory signature = _sign(intent);
        bytes memory expected = abi.encodeWithSelector(CuratedVaultHook.Reentrancy.selector);

        ref.setReentry(address(hook), abi.encodeCall(hook.withdraw, (1e9, 0, 0, address(ref))));
        hook.tryRebalance(intent, signature);
        assertEq(ref.reenterResult(), expected);

        vm.roll(block.number + 1);
        intent = _intent(_refTick(MID), 200);
        signature = _sign(intent);
        ref.setReentry(address(hook), abi.encodeCall(hook.rebalance, (intent, signature)));
        hook.tryRebalance(intent, signature);
        assertEq(ref.reenterResult(), expected);

        vm.roll(block.number + 1);
        intent = _intent(_refTick(MID), 300);
        ref.setReentry(address(hook), abi.encodeCall(hook.deposit, (1e9, 1e30, 1e30, address(ref))));
        hook.tryRebalance(intent, _sign(intent));
        assertEq(ref.reenterResult(), expected);
    }

    function test_unlockCallback_onlyThePoolManager() public {
        vm.expectRevert();
        hook.unlockCallback("");
    }

    //--------------------//
    // The other ordering //
    //--------------------//

    function test_baseAsCurrency0_boundUsesTheInvertedPrice() public {
        _deployVault(true);
        assertTrue(hook.baseIsCurrency0());
        // The pool price is now quote per base: a negative tick for 1.8e-9.
        assertLt(_refTick(MID), 0);
        _seed(alice);

        ICuratedVault.RebalanceIntent memory honest = _intent(_refTick(MID), 300);
        ICuratedVault.RebalanceIntent memory off = _intent(_offReference(40), 300);
        _rebalanceExpecting(off, ICuratedVault.Refusal.RangeOffReference);
        hook.rebalance(honest, _sign(honest));
    }
}
