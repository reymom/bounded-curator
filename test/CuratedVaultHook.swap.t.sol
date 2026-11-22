// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {ICuratedVault} from "../src/interfaces/ICuratedVault.sol";
import {RebalanceLib} from "../src/libraries/RebalanceLib.sol";
import {MockVenue} from "./mocks/MockVenue.sol";
import {VaultSetup} from "./utils/VaultSetup.sol";

/// @notice The inventory swap of a rebalance, the floor it must clear, the `Inside` bound mode and
/// the refusal record, on a local PoolManager with a mock reference and a mock venue.
contract CuratedVaultHookSwapTest is VaultSetup {
    using StateLibrary for IPoolManager;

    event InventorySwapped(
        bytes32 indexed intentHash,
        address indexed venue,
        bool zeroForOne,
        uint256 amountIn,
        uint256 amountOut,
        uint256 quote,
        uint256 floor
    );
    event Refused(bytes32 indexed intentHash, ICuratedVault.Refusal reason, uint256 refMid);

    /// @dev What the vault looks like from outside.
    struct Snapshot {
        uint256 total0;
        uint256 total1;
        uint128 liquidity;
        int24 tickLower;
        int24 tickUpper;
        uint256 nonce;
    }

    MockVenue venue;
    IERC20 token0;
    IERC20 token1;

    function setUp() public {
        _setUpVault();
    }

    /// @dev A vault with the parameters set for the next one, its venue, and alice's first deposit.
    function _setUpVault() internal {
        _deployVault(false);
        token0 = IERC20(Currency.unwrap(currency0));
        token1 = IERC20(Currency.unwrap(currency1));

        // A venue one basis point either side of the reference, with inventory in both tokens.
        venue = new MockVenue(address(token1), MID - MID / 10_000, MID + MID / 10_000);
        token0.transfer(address(venue), 1e30);
        token1.transfer(address(venue), 1e30);
        ref.setSwapVenue(address(venue), 2);

        _seed(alice);
    }

    function _snapshot() internal view returns (Snapshot memory s) {
        (s.total0, s.total1) = hook.totalAssets();
        s.liquidity = hook.positionLiquidity();
        s.tickLower = hook.tickLower();
        s.tickUpper = hook.tickUpper();
        s.nonce = hook.nonce();
    }

    function _assertUntouched(Snapshot memory before) internal view {
        Snapshot memory afterwards = _snapshot();
        assertEq(afterwards.total0, before.total0, "currency0");
        assertEq(afterwards.total1, before.total1, "currency1");
        assertEq(afterwards.liquidity, before.liquidity, "liquidity");
        assertEq(afterwards.tickLower, before.tickLower);
        assertEq(afterwards.tickUpper, before.tickUpper);
        assertEq(afterwards.nonce, before.nonce, "nonce");
    }

    /// @dev An intent on the reference that sells 1 "WETH" (currency1) and accepts 5 bps of shortfall.
    function _swapIntent() internal view returns (ICuratedVault.RebalanceIntent memory intent) {
        intent = _intent(_refTick(MID), 300);
        intent.swapZeroForOne = false;
        intent.swapAmountIn = 1 ether;
        intent.maxShortfallBps = 5;
    }

    function _refused(ICuratedVault.RebalanceIntent memory intent, ICuratedVault.Refusal reason) internal {
        bytes memory signature = _sign(intent);
        Snapshot memory before = _snapshot();

        vm.expectRevert(abi.encodeWithSelector(CuratedVaultHook.RebalanceRefused.selector, reason));
        hook.rebalance(intent, signature);

        (bool executed, ICuratedVault.Refusal recorded) = hook.tryRebalance(intent, signature);
        assertFalse(executed);
        assertEq(uint8(recorded), uint8(reason));
        _assertUntouched(before);
    }

    //-------------------//
    // Floor arithmetic  //
    //-------------------//

    function test_floor_knownValues() public pure {
        assertEq(RebalanceLib.floorOf(1_000_000, 0), 1_000_000);
        assertEq(RebalanceLib.floorOf(1_000_000, 10), 999_000);
        // 12,345 less 7 bps is 12,336.36: the floor rounds up, against the venue.
        assertEq(RebalanceLib.floorOf(12_345, 7), 12_337);
        assertEq(RebalanceLib.floorOf(1, 9_999), 1);
        assertEq(RebalanceLib.floorOf(1_000_000, 10_000), 0);
    }

    function test_valueAtMid_bothDirections() public pure {
        // 2 WETH at 1,800 USDC per WETH, and 3,600 USDC back.
        assertEq(RebalanceLib.valueAtMid(2 ether, 1800e6, true), 3_600e6);
        assertEq(RebalanceLib.valueAtMid(3_600e6, 1800e6, false), 2 ether);
    }

    function testFuzz_floor_neverAboveTheQuoteNeverBelowTheTolerance(uint256 quote, uint256 bps) public pure {
        quote = bound(quote, 0, type(uint128).max);
        bps = bound(bps, 0, 10_000);
        uint256 floor = RebalanceLib.floorOf(quote, bps);

        assertLe(floor, quote);
        assertGe(floor * 10_000, quote * (10_000 - bps));
        // Rounded up by less than one unit.
        if (floor != 0) assertLt((floor - 1) * 10_000, quote * (10_000 - bps));
        // A larger tolerance never raises the floor.
        if (bps != 0) assertLe(floor, RebalanceLib.floorOf(quote, bps - 1));
    }

    function testFuzz_valueAtMid_roundTrip(uint256 amount, uint256 mid) public pure {
        // From 1 base unit at a mid of 100e6: the quote value keeps at least eight digits.
        amount = bound(amount, 1e18, 1e27);
        mid = bound(mid, 1e8, 1e12);
        uint256 quoteValue = RebalanceLib.valueAtMid(amount, mid, true);
        assertApproxEqRel(RebalanceLib.valueAtMid(quoteValue, mid, false), amount, 1e11);
    }

    //----------------//
    // A swap fills   //
    //----------------//

    function test_swap_fillsAtTheQuoteAndReaddsLiquidity() public {
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();
        bytes memory signature = _sign(intent);
        Snapshot memory before = _snapshot();
        uint256 quote = venue.quote(address(token1), address(token0), 1 ether);
        uint256 floor = RebalanceLib.floorOf(quote, 5);

        vm.expectEmit(true, true, false, true, address(hook));
        emit InventorySwapped(hook.hashIntent(intent), address(venue), false, 1 ether, quote, quote, floor);
        hook.rebalance(intent, signature);

        Snapshot memory afterwards = _snapshot();
        assertApproxEqAbs(afterwards.total1, before.total1 - 1 ether, 2);
        assertApproxEqAbs(afterwards.total0, before.total0 + quote, 2);
        assertGt(afterwards.liquidity, 0);
        assertEq(afterwards.tickLower, _refTick(MID) - 300);
        assertEq(afterwards.nonce, before.nonce + 1);
    }

    function test_swap_otherDirection() public {
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();
        intent.swapZeroForOne = true;
        intent.swapAmountIn = 1_800e6;
        Snapshot memory before = _snapshot();
        uint256 quote = venue.quote(address(token0), address(token1), 1_800e6);

        hook.rebalance(intent, _sign(intent));

        Snapshot memory afterwards = _snapshot();
        assertApproxEqAbs(afterwards.total0, before.total0 - 1_800e6, 2);
        assertApproxEqAbs(afterwards.total1, before.total1 + quote, 2);
    }

    function test_swap_throughTryRebalance() public {
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();
        (bool executed,) = hook.tryRebalance(intent, _sign(intent));
        assertTrue(executed);
        assertEq(hook.nonce(), 1);
    }

    function test_swap_deliveryInsideTheToleranceExecutes() public {
        // 4 bps short of the quote, 5 accepted.
        venue.setDeliverBps(9_996);
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();
        hook.rebalance(intent, _sign(intent));
        assertEq(hook.nonce(), 1);
    }

    //---------------------//
    // A swap is refused   //
    //---------------------//

    function test_swap_underDeliveryIsRefusedAndNothingMoves() public {
        // 20 bps short of the quote, 5 accepted. The venue still reports the full amount.
        venue.setDeliverBps(9_980);
        _refused(_swapIntent(), ICuratedVault.Refusal.SwapBelowFloor);
    }

    function test_swap_returnValueIsNotTrusted() public {
        venue.setDeliverBps(0);
        _refused(_swapIntent(), ICuratedVault.Refusal.SwapBelowFloor);
    }

    function test_swap_toleranceIsClampedByTheCeiling() public {
        // The curator signs for 5%; the deployment allows 10 bps. A fill 50 bps short is refused.
        venue.setDeliverBps(9_950);
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();
        intent.maxShortfallBps = 500;
        _refused(intent, ICuratedVault.Refusal.SwapBelowFloor);

        // 8 bps short is inside the ceiling.
        venue.setDeliverBps(9_992);
        hook.rebalance(intent, _sign(intent));
    }

    function test_swap_curatorCanDemandTheFullQuote() public {
        venue.setDeliverBps(9_999);
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();
        intent.maxShortfallBps = 0;
        _refused(intent, ICuratedVault.Refusal.SwapBelowFloor);
    }

    function test_swap_quoteTheVenueDoesNotHonourIsRefused() public {
        // The reference reports 20 bps more than the venue pays.
        ref.setQuoteMarkupBps(20);
        _refused(_swapIntent(), ICuratedVault.Refusal.SwapBelowFloor);
    }

    function test_swap_revertingVenueIsRefused() public {
        venue.setSwapReverts(true);
        _refused(_swapIntent(), ICuratedVault.Refusal.SwapFailed);
    }

    function test_swap_largerThanTheInventoryIsRefusedBeforeTheRead() public {
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();
        (, uint256 total1) = hook.totalAssets();
        intent.swapAmountIn = total1 + 1;
        bytes memory signature = _sign(intent);

        bytes memory refusal = abi.encodeWithSelector(
            CuratedVaultHook.RebalanceRefused.selector, ICuratedVault.Refusal.SwapExceedsInventory
        );
        vm.expectRevert(refusal);
        hook.rebalance(intent, signature);
        vm.expectRevert(refusal);
        hook.tryRebalance(intent, signature);
        assertEq(ref.reads(), 0);
    }

    function test_swap_needsEnoughVenuesQuotingTheSize() public {
        ref.setSwapVenue(address(venue), 1);
        _refused(_swapIntent(), ICuratedVault.Refusal.NoSwapQuote);

        ref.setSwapVenue(address(0), 0);
        _refused(_swapIntent(), ICuratedVault.Refusal.NoSwapQuote);
    }

    function test_swap_quoteFarBelowTheReferenceIsRefused() public {
        // The only depth for this size is 50 bps under the reference mid: more than the deployment
        // lets a swap give up, whatever the curator signed.
        venue.setPrices(MID - MID * 50 / 10_000, MID + MID * 50 / 10_000);
        _refused(_swapIntent(), ICuratedVault.Refusal.QuoteOffReference);
    }

    function test_swap_noReferenceIsRefusedAndWithdrawWorks() public {
        ref.setAvailable(false);
        _refused(_swapIntent(), ICuratedVault.Refusal.NoReference);

        uint256 shares = hook.balanceOf(alice);
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(shares, 0, 0, alice);
        assertGt(out0, 0);
        assertGt(out1, 0);
    }

    function test_swap_venueCannotReenterTheVault() public {
        vm.prank(alice);
        hook.transfer(address(venue), 1e9);
        venue.setReentry(address(hook), abi.encodeCall(hook.withdraw, (1e9, 0, 0, address(venue))));

        ICuratedVault.RebalanceIntent memory intent = _swapIntent();
        hook.rebalance(intent, _sign(intent));
        assertEq(venue.reenterResult(), abi.encodeWithSelector(CuratedVaultHook.Reentrancy.selector));
    }

    /// @dev A trade of the pool's price down to `sqrtPriceX96`, as calldata for a venue to send to the router.
    function _pushTo(uint160 sqrtPriceX96) internal view returns (bytes memory) {
        SwapParams memory params = SwapParams(true, -int256(1e30), sqrtPriceX96);
        return abi.encodeCall(swapRouter.swap, (poolKey, params, PoolSwapTest.TestSettings(false, false), ""));
    }

    /// @dev The pool's price `bps` hundredths of a basis point under the reference.
    function _under(uint256 hundredths) internal view returns (uint160) {
        return uint160(uint256(hook.referenceSqrtPriceX96(MID)) * (2_000_000 - hundredths) / 2_000_000);
    }

    function _traderWithTokens(address trader) internal {
        token0.transfer(trader, 1e24);
        vm.startPrank(trader);
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _poolSqrtPrice() internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = manager.getSlot0(poolKey.toId());
    }

    /// @dev While the venue fills the swap the vault's liquidity is out of the pool, and the pool's
    /// price moves for nothing. Far from the reference, that fill is undone and the refusal says why.
    function test_swap_venueThatMovesThePoolDuringTheFillIsRefused() public {
        _traderWithTokens(address(venue));
        venue.setReentry(address(swapRouter), _pushTo(_under(250_00)));
        uint160 sqrtPriceX96 = _poolSqrtPrice();
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();

        vm.expectEmit(true, false, false, true, address(hook));
        emit Refused(hook.hashIntent(intent), ICuratedVault.Refusal.PoolPriceMoved, MID);
        hook.tryRebalance(intent, _sign(intent));
        _refused(intent, ICuratedVault.Refusal.PoolPriceMoved);
        assertEq(_poolSqrtPrice(), sqrtPriceX96);
    }

    /// @dev A move that stays within the bound on the pool's price is not a reason to stop.
    function test_swap_venueThatNudgesThePoolDuringTheFillStillFills() public {
        _traderWithTokens(address(venue));
        venue.setReentry(address(swapRouter), _pushTo(_under(4_00)));
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();

        (bool executed,) = hook.tryRebalance(intent, _sign(intent));
        assertTrue(executed);
        assertEq(_poolSqrtPrice(), _under(4_00));
        assertEq(hook.tickLower(), intent.tickLower);
    }

    /// @dev The same during the quote, which is a call like any other. The pool's price is read
    /// after it: a trade that leaves it far from the reference is a swap against the vault's old
    /// range, which stands, and a recorded refusal.
    function test_swap_venueThatMovesThePoolDuringTheQuoteIsRefused() public {
        _traderWithTokens(address(venue));
        venue.setReentry(address(swapRouter), _pushTo(_under(250_00)));
        venue.setReenterOnQuote(true);
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();
        bytes memory signature = _sign(intent);
        Snapshot memory before = _snapshot();

        vm.expectEmit(true, false, false, true, address(hook));
        emit Refused(hook.hashIntent(intent), ICuratedVault.Refusal.PoolOffReference, MID);
        (bool executed, ICuratedVault.Refusal reason) = hook.tryRebalance(intent, signature);
        assertFalse(executed);
        assertEq(uint8(reason), uint8(ICuratedVault.Refusal.PoolOffReference));
        assertEq(hook.tickLower(), before.tickLower);
        assertEq(hook.tickUpper(), before.tickUpper);
        assertEq(hook.positionLiquidity(), before.liquidity);
        assertEq(hook.nonce(), before.nonce);
    }

    function test_swap_venueThatNudgesThePoolDuringTheQuoteStillFills() public {
        _traderWithTokens(address(venue));
        venue.setReentry(address(swapRouter), _pushTo(_under(4_00)));
        venue.setReenterOnQuote(true);
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();

        (bool executed,) = hook.tryRebalance(intent, _sign(intent));
        assertTrue(executed);
        assertEq(hook.tickLower(), intent.tickLower);
    }

    /// @dev Without a swap the only calls out are the reference's. Far: refused. Near: executed.
    function test_rebalance_referenceThatMovesThePoolDuringTheReadIsRefused() public {
        _traderWithTokens(address(ref));
        ref.setReentry(address(swapRouter), _pushTo(_under(250_00)));
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        bytes memory signature = _sign(intent);
        Snapshot memory before = _snapshot();

        vm.expectRevert(
            abi.encodeWithSelector(CuratedVaultHook.RebalanceRefused.selector, ICuratedVault.Refusal.PoolOffReference)
        );
        hook.rebalance(intent, signature);
        _assertUntouched(before);

        (bool executed, ICuratedVault.Refusal reason) = hook.tryRebalance(intent, signature);
        assertFalse(executed);
        assertEq(uint8(reason), uint8(ICuratedVault.Refusal.PoolOffReference));
        assertEq(hook.nonce(), before.nonce);
    }

    function test_rebalance_referenceThatNudgesThePoolDuringTheReadExecutes() public {
        _traderWithTokens(address(ref));
        ref.setReentry(address(swapRouter), _pushTo(_under(4_00)));
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
        bytes memory signature = _sign(intent);

        (bool executed,) = hook.tryRebalance(intent, signature);
        assertTrue(executed);
        assertEq(_poolSqrtPrice(), _under(4_00));
        assertEq(hook.tickLower(), intent.tickLower);
    }

    function test_executeIntent_onlyTheVaultItself() public {
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();
        ICuratedVault.Check memory check;
        vm.expectRevert(CuratedVaultHook.OnlySelf.selector);
        hook.executeIntent(intent, abi.encode(check));
    }

    //-----------------//
    // Refusal record  //
    //-----------------//

    function _countRefused(Vm.Log[] memory logs) internal pure returns (uint256 count) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == Refused.selector) ++count;
        }
    }

    function test_refused_recordedOncePerIntentAndBlock() public {
        venue.setDeliverBps(9_900);
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();
        bytes memory signature = _sign(intent);

        vm.recordLogs();
        hook.tryRebalance(intent, signature);
        hook.tryRebalance(intent, signature);
        hook.tryRebalance(intent, signature);
        assertEq(_countRefused(vm.getRecordedLogs()), 1);
        assertEq(hook.lastRefusedBlock(hook.hashIntent(intent)), block.number);

        // Another intent in the same block has its own record; the same one again in the next block.
        ICuratedVault.RebalanceIntent memory other = _swapIntent();
        other.swapAmountIn = 2 ether;
        hook.tryRebalance(other, _sign(other));
        vm.roll(block.number + 1);
        hook.tryRebalance(intent, signature);
        assertEq(_countRefused(vm.getRecordedLogs()), 2);
    }

    //--------------//
    // Inside mode  //
    //--------------//

    /// @dev A range from `below` ticks under the reference to `above` ticks over it.
    function _skewed(int24 below, int24 above) internal view returns (ICuratedVault.RebalanceIntent memory intent) {
        intent = _intent(_refTick(MID), 300);
        intent.tickLower = _refTick(MID) - below;
        intent.tickUpper = _refTick(MID) + above;
        intent.boundMode = ICuratedVault.BoundMode.Inside;
    }

    function test_inside_skewedRangeAroundTheReferenceExecutes() public {
        // 40 ticks below, 600 above: its centre is 280 ticks from the reference.
        ICuratedVault.RebalanceIntent memory intent = _skewed(40, 600);
        intent.boundMode = ICuratedVault.BoundMode.Centre;
        _refused(intent, ICuratedVault.Refusal.RangeOffReference);

        intent.boundMode = ICuratedVault.BoundMode.Inside;
        hook.rebalance(intent, _sign(intent));
        assertEq(hook.tickLower(), _refTick(MID) - 40);
        assertEq(hook.tickUpper(), _refTick(MID) + 600);
    }

    function test_inside_referenceTooCloseToAnEndIsRefused() public {
        // 10 ticks of room below, 20 bps of margin required.
        _refused(_skewed(10, 600), ICuratedVault.Refusal.RangeOffReference);
        _refused(_skewed(600, 10), ICuratedVault.Refusal.RangeOffReference);
    }

    function test_inside_rangeThatExcludesTheReferenceIsRefused() public {
        _refused(_skewed(-100, 600), ICuratedVault.Refusal.RangeOffReference);
        _refused(_skewed(600, -100), ICuratedVault.Refusal.RangeOffReference);
    }

    function test_inside_swapStillHasItsFloor() public {
        venue.setDeliverBps(9_900);
        ICuratedVault.RebalanceIntent memory intent = _skewed(40, 600);
        intent.swapAmountIn = 1 ether;
        intent.maxShortfallBps = 5;
        _refused(intent, ICuratedVault.Refusal.SwapBelowFloor);
    }

    //-------------//
    // Typed data  //
    //-------------//

    /// @dev The digest the hook checks is the EIP-712 digest of the struct, field by field.
    function test_hashIntent_isTheEIP712Digest() public view {
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "RebalanceIntent(int24 tickLower,int24 tickUpper,uint8 boundMode,uint16 maxDeviationBps,bool swapZeroForOne,uint256 swapAmountIn,uint16 maxShortfallBps,uint48 deadline,uint256 nonce)"
                ),
                intent.tickLower,
                intent.tickUpper,
                uint8(intent.boundMode),
                intent.maxDeviationBps,
                intent.swapZeroForOne,
                intent.swapAmountIn,
                intent.maxShortfallBps,
                intent.deadline,
                intent.nonce
            )
        );
        bytes32 domainSeparator = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("CuratedVaultHook"),
                keccak256("1"),
                block.chainid,
                address(hook)
            )
        );
        assertEq(hook.hashIntent(intent), keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash)));
    }

    //-------------------------//
    // A day with a public key //
    //-------------------------//

    /// @dev What the vault holds, valued at the reference mid in currency0.
    function _valueAtMid() internal view returns (uint256) {
        (uint256 total0, uint256 total1) = hook.totalAssets();
        return total0 + RebalanceLib.valueAtMid(total1, MID, true);
    }

    /// @dev The curator's key is public. Whoever holds it signs, in every block of a day, an intent
    /// that sells all the vault holds of whichever token is worth more at the reference, with the
    /// largest shortfall the deployment allows. The venue quotes as deep as the deployment lets a
    /// floor sit below the reference mid and pays exactly the floor. Every attempt that does not
    /// execute must be refused for the rate limit.
    /// @return lossHundredthsBps What the vault's value at the reference mid lost, in hundredths of
    /// a basis point.
    function _dayWithAPublicKey(uint32 interval, uint16 lossCeilingBps) internal returns (uint256 lossHundredthsBps) {
        // Mining the hook's salt, and a day of blocks, cost more gas than one test is given.
        vm.pauseGasMetering();
        (minRebalanceInterval, swapLossCeilingBps) = (interval, lossCeilingBps);
        _setUpVault();
        // The quote whose floor, less the shortfall ceiling, is the lowest the loss ceiling allows,
        // two units of price on the venue's side of it so that rounding does not refuse it.
        venue.setPrices(
            MID * (10_000 - lossCeilingBps) / (10_000 - SHORTFALL_CEILING_BPS) + 2,
            MID * (10_000 - SHORTFALL_CEILING_BPS) / (10_000 - lossCeilingBps) - 2
        );
        venue.setPayFloor(true);

        uint256 before = _valueAtMid();
        uint256 executed;
        bytes memory rateLimited =
            abi.encodeWithSelector(CuratedVaultHook.RebalanceRefused.selector, ICuratedVault.Refusal.RateLimited);
        for (uint256 end = block.timestamp + 1 days; block.timestamp < end; skip(12)) {
            ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 300);
            (uint256 total0, uint256 total1) = hook.totalAssets();
            intent.swapZeroForOne = total0 > RebalanceLib.valueAtMid(total1, MID, true);
            intent.swapAmountIn = intent.swapZeroForOne ? total0 : total1;
            intent.maxShortfallBps = SHORTFALL_CEILING_BPS;
            try hook.rebalance(intent, _sign(intent)) {
                ++executed;
            } catch (bytes memory reason) {
                assertEq(reason, rateLimited, "refused for something other than the rate limit");
            }
            vm.roll(block.number + 1);
        }
        vm.resumeGasMetering();

        uint256 allowed = (1 days + interval - 1) / interval;
        assertEq(executed, allowed, "executed rebalances");
        uint256 lost = before - _valueAtMid();
        assertLe(lost * 10_000, allowed * lossCeilingBps * before, "lost more than the bound");
        lossHundredthsBps = lost * 1_000_000 / before;
        console2.log(
            "interval (h), loss ceiling (bps), rebalances executed:", interval / 1 hours, lossCeilingBps, executed
        );
        console2.log("value lost (1/100 bp), bound (1/100 bp):", lossHundredthsBps, allowed * lossCeilingBps * 100);
    }

    function test_publicKey_dayAt4HoursAnd30Bps() public {
        _dayWithAPublicKey(4 hours, 30);
    }

    function test_publicKey_dayAt6HoursAnd30Bps() public {
        _dayWithAPublicKey(6 hours, 30);
    }

    function test_publicKey_dayAt4HoursAnd20Bps() public {
        _dayWithAPublicKey(4 hours, 20);
    }

    function test_publicKey_dayAt6HoursAnd20Bps() public {
        _dayWithAPublicKey(6 hours, 20);
    }
}
