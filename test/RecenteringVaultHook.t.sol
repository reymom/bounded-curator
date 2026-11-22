// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {BlockReference} from "../src/BlockReference.sol";
import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {RecenteringVaultHook} from "../src/RecenteringVaultHook.sol";
import {ICuratedVault} from "../src/interfaces/ICuratedVault.sol";
import {IPriceReference} from "../src/interfaces/IPriceReference.sol";
import {ReferencePrice} from "../src/libraries/ReferencePrice.sol";
import {RebalanceHelper} from "../src/periphery/RebalanceHelper.sol";
import {MockVenue} from "./mocks/MockVenue.sol";
import {VaultSetup} from "./utils/VaultSetup.sol";

/// @notice The recentering vault on a local PoolManager, next to a base vault on the same tokens and
/// mock reference: `recenter` and its checks, the curator path through the block reference, and the
/// helper's one-transaction recentre.
contract RecenteringVaultHookTest is VaultSetup {
    using StateLibrary for IPoolManager;

    int24 constant RECENTER_HALF_WIDTH = 300;
    int24 constant RECENTER_MIN_DRIFT = 150;
    uint256 constant MAX_IN = 1e30;
    uint256 constant WAKE_AMOUNT = 0.0001 ether;
    /// @dev What one honest maker pays for a wake sale at its bid, one bp under MID.
    uint256 constant WAKE_OUT = WAKE_AMOUNT * (MID - MID / 10_000) / 1e18;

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
    event ReadingStored(
        uint256 indexed blockNumber, address indexed caller, uint256 mid, uint256 venuesUsed, uint256 wokenMask
    );

    CuratedVaultHook baseHook;
    PoolKey basePoolKey;
    RecenteringVaultHook vault;
    BlockReference blockRef;
    RebalanceHelper helper;
    IERC20 token0;
    IERC20 token1;
    address keeper = bob;
    address stranger = makeAddr("stranger");

    function setUp() public {
        _setUpVaults(RECENTER_MIN_DRIFT);
    }

    //----------//
    // Set-up   //
    //----------//

    /// @dev The base vault of `VaultSetup`, then a recentering vault on the same PoolManager, tokens
    /// and mock reference, read through a block reference, with the same range and alice's first
    /// deposit. The helpers of `VaultSetup` then act on the recentering vault.
    function _setUpVaults(int24 minDrift) internal {
        _deployVault(false);
        (baseHook, basePoolKey) = (hook, poolKey);
        token0 = IERC20(Currency.unwrap(currency0));
        token1 = IERC20(Currency.unwrap(currency1));

        blockRef = new BlockReference(ref, 1_000_000);
        vault = _deployRecentering(_params(blockRef, currency0, currency1), RECENTER_HALF_WIDTH, minDrift);
        int24 centre = _refTick(MID);
        vault.initializePool(vault.referenceSqrtPriceX96(MID), centre - HALF_WIDTH, centre + HALF_WIDTH);
        _useVariant();

        helper = new RebalanceHelper(vault);
        address[3] memory accounts = [alice, bob, stranger];
        for (uint256 i; i < accounts.length; ++i) {
            vm.startPrank(accounts[i]);
            token0.approve(address(vault), type(uint256).max);
            token1.approve(address(vault), type(uint256).max);
            token0.approve(address(helper), type(uint256).max);
            token1.approve(address(helper), type(uint256).max);
            vm.stopPrank();
        }
        _seed(alice);
    }

    function _redeploy(uint32 interval, int24 minDrift) internal {
        // Mining two hooks' salts costs more gas than one test is given.
        vm.pauseGasMetering();
        minRebalanceInterval = interval;
        _setUpVaults(minDrift);
        vm.resumeGasMetering();
    }

    function _params(IPriceReference reference_, Currency currency0_, Currency currency1_)
        internal
        view
        returns (CuratedVaultHook.Params memory)
    {
        return CuratedVaultHook.Params({
            poolManager: manager,
            priceReference: reference_,
            owner: address(this),
            curator: curator,
            currency0: currency0_,
            currency1: currency1_,
            fee: fee,
            tickSpacing: SPACING,
            curatorDelay: CURATOR_DELAY,
            minRangeWidth: MIN_RANGE_WIDTH,
            maxRebalancesPerBlock: MAX_REBALANCES_PER_BLOCK,
            minRebalanceInterval: minRebalanceInterval,
            deviationCeilingBps: DEVIATION_CEILING_BPS,
            poolDeviationCeilingBps: poolDeviationCeilingBps,
            insideMarginBps: insideMarginBps,
            shortfallCeilingBps: SHORTFALL_CEILING_BPS,
            swapLossCeilingBps: swapLossCeilingBps,
            minSwapQuotes: MIN_SWAP_QUOTES
        });
    }

    function _deployRecentering(CuratedVaultHook.Params memory params, int24 halfWidth, int24 minDrift)
        internal
        returns (RecenteringVaultHook)
    {
        uint160 flags = uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG);
        bytes memory args = abi.encode(params, halfWidth, minDrift);
        (, bytes32 salt) = HookMiner.find(address(this), flags, type(RecenteringVaultHook).creationCode, args);
        return new RecenteringVaultHook{salt: salt}(params, halfWidth, minDrift);
    }

    function _useVariant() internal {
        (hook, poolKey) = (vault, vault.poolKey());
    }

    function _useBase() internal {
        (hook, poolKey) = (baseHook, basePoolKey);
    }

    //----------//
    // Helpers  //
    //----------//

    /// @dev The reference moves to `ticks` ticks from the tick of MID, and the vault's pool follows it.
    function _moveMarket(int24 ticks) internal returns (uint256 mid) {
        mid = _midAtTick(_refTick(MID) + ticks);
        ref.setMid(mid);
        _movePoolToMid(mid);
    }

    function _poolSqrt() internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = manager.getSlot0(poolKey.toId());
    }

    /// @dev The range a recentre should place for `mid`, worked out here rather than asked of the vault.
    function _expectedRange(uint256 mid) internal view returns (int24 lower, int24 upper) {
        int24 tick = TickMath.getTickAtSqrtPrice(ReferencePrice.toSqrtPriceX96(mid, false));
        int24 below = _floor(tick);
        int24 centre = (tick - below) * 2 >= SPACING ? below + SPACING : below;
        assertLe(centre > tick ? centre - tick : tick - centre, SPACING / 2, "centre off the reference");
        return (centre - RECENTER_HALF_WIDTH, centre + RECENTER_HALF_WIDTH);
    }

    function _refused(ICuratedVault.Refusal reason) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(CuratedVaultHook.RebalanceRefused.selector, reason);
    }

    function _makers(uint256 n) internal returns (RebalanceHelper.Wake memory wake, MockVenue[] memory venues) {
        venues = new MockVenue[](n);
        address[] memory list = new address[](n);
        for (uint256 i; i < n; ++i) {
            venues[i] = new MockVenue(address(token1), MID - MID / 10_000, MID + MID / 10_000);
            token0.transfer(address(venues[i]), 1_000_000e6);
            token1.transfer(address(venues[i]), 1_000 ether);
            list[i] = address(venues[i]);
        }
        wake = RebalanceHelper.Wake({venues: list, sellBase: true, amount: WAKE_AMOUNT, minAmountOut: WAKE_OUT});
    }

    function _balances(address account) internal view returns (uint256, uint256) {
        return (token0.balanceOf(account), token1.balanceOf(account));
    }

    //-------------//
    // Deployment  //
    //-------------//

    function test_deployment_boundToItsBlockReference() public view {
        assertEq(address(vault.priceReference()), address(blockRef));
        assertEq(address(vault.blockReference()), address(blockRef));
        assertEq(address(blockRef.priceReference()), address(ref));
        assertEq(vault.recenterHalfWidth(), RECENTER_HALF_WIDTH);
        assertEq(vault.recenterMinDrift(), RECENTER_MIN_DRIFT);
        assertEq(
            uint160(address(vault)) & Hooks.ALL_HOOK_MASK,
            uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG)
        );
    }

    function test_constructor_rejectsInvalidRecentres() public {
        // Mining a salt for each deployment below costs more gas than one test is given.
        vm.pauseGasMetering();
        CuratedVaultHook.Params memory params = _params(blockRef, currency0, currency1);
        int24[5] memory widths = [int24(0), -100, 55, 40, TickMath.MAX_TICK + 8];
        for (uint256 i; i < widths.length; ++i) {
            vm.expectRevert(RecenteringVaultHook.InvalidRecenter.selector);
            this.deployRecentering(params, widths[i], 0);
        }
        vm.expectRevert(RecenteringVaultHook.InvalidRecenter.selector);
        this.deployRecentering(params, RECENTER_HALF_WIDTH, -1);

        // Currencies out of the pool's order: a reading's sqrt price would be the inverse.
        vm.expectRevert(RecenteringVaultHook.InvalidRecenter.selector);
        this.deployRecentering(_params(blockRef, currency1, currency0), RECENTER_HALF_WIDTH, 0);

        // A reference that is not a block reference.
        vm.expectRevert();
        this.deployRecentering(_params(ref, currency0, currency1), RECENTER_HALF_WIDTH, 0);

        // Half of the minimum width is enough.
        this.deployRecentering(params, MIN_RANGE_WIDTH / 2, 0);
        vm.resumeGasMetering();
    }

    function deployRecentering(CuratedVaultHook.Params memory params, int24 halfWidth, int24 minDrift)
        external
        returns (RecenteringVaultHook)
    {
        return _deployRecentering(params, halfWidth, minDrift);
    }

    //------------//
    // Recentre   //
    //------------//

    /// @dev The market moves 400 ticks; anyone moves the position to a range centred on the new
    /// reference, with no signature and no range from the caller.
    function test_recenter_anyoneMovesThePositionOntoTheReference() public {
        uint256 mid = _moveMarket(400);
        (int24 lower, int24 upper) = _expectedRange(mid);
        uint256 nonceBefore = vault.nonce();

        vm.recordLogs();
        vm.prank(stranger);
        (int24 placedLower, int24 placedUpper) = vault.recenter();

        assertEq(placedLower, lower);
        assertEq(placedUpper, upper);
        assertEq(vault.tickLower(), lower);
        assertEq(vault.tickUpper(), upper);
        assertGt(vault.positionLiquidity(), 0);
        assertEq(vault.nonce(), nonceBefore, "the curator's nonce");
        (int24 viewLower, int24 viewUpper) = vault.recenterRange(vault.referenceSqrtPriceX96(mid));
        assertEq(viewLower, lower);
        assertEq(viewUpper, upper);

        RecenteredLog memory log_ = _recenteredLog(vm.getRecordedLogs());
        assertEq(log_.caller, stranger);
        assertEq(log_.refMid, mid);
        assertEq(log_.tickLower, lower);
        assertEq(log_.tickUpper, upper);
        assertEq(log_.venuesUsed, 5);
        assertEq(log_.poolDeviationBps, 0);
        assertEq(log_.poolSqrtPriceX96, _poolSqrt());
        assertEq(log_.liquidity, vault.positionLiquidity());
    }

    struct RecenteredLog {
        address caller;
        uint256 refMid;
        int24 tickLower;
        int24 tickUpper;
        uint256 venuesUsed;
        uint256 poolDeviationBps;
        uint160 poolSqrtPriceX96;
        uint128 liquidity;
    }

    function _recenteredLog(Vm.Log[] memory logs) internal view returns (RecenteredLog memory l) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(vault) || logs[i].topics[0] != Recentered.selector) continue;
            l.caller = address(uint160(uint256(logs[i].topics[1])));
            (l.refMid, l.tickLower, l.tickUpper, l.venuesUsed, l.poolDeviationBps, l.poolSqrtPriceX96, l.liquidity) =
                abi.decode(logs[i].data, (uint256, int24, int24, uint256, uint256, uint160, uint128));
            return l;
        }
        revert("no Recentered event");
    }

    /// @dev The other direction, and a reference that is not on a usable tick: the centre is the
    /// nearest one.
    function test_recenter_theOtherWay_centreIsTheNearestUsableTick() public {
        uint256 mid = _moveMarket(-417);
        (int24 lower, int24 upper) = _expectedRange(mid);
        vault.recenter();
        assertEq(vault.tickLower(), lower);
        assertEq(vault.tickUpper(), upper);
        assertEq((lower + upper) / 2 % SPACING, 0);
    }

    /// @dev No swap: what the new range does not take at the pool's price stays idle, and is still
    /// the depositors'.
    function test_recenter_swapsNothing_whatDoesNotFitStaysIdle() public {
        (uint256 total0Before, uint256 total1Before) = vault.totalAssets();
        _moveMarket(400);
        (uint256 total0Moved, uint256 total1Moved) = vault.totalAssets();
        vault.recenter();
        (uint256 total0, uint256 total1) = vault.totalAssets();
        (uint256 idle0, uint256 idle1) = vault.idleBalances();
        assertGt(idle0 + idle1, 0);
        // The move of the market changed the holdings; the recentre moves them, adds the fees the
        // move paid, and loses at most rounding.
        assertTrue(total0Moved != total0Before || total1Moved != total1Before);
        assertGe(total0 + 2, total0Moved);
        assertGe(total1 + 2, total1Moved);
    }

    function test_recenter_refusedWhenThePoolIsOffTheReference() public {
        uint256 mid = _midAtTick(_refTick(MID) + 400);
        ref.setMid(mid);
        vm.expectRevert(_refused(ICuratedVault.Refusal.PoolOffReference));
        vault.recenter();

        // 8 bps off: still refused; at the reference: executes.
        _movePoolTo(uint160(uint256(vault.referenceSqrtPriceX96(mid)) * (2e6 + 790) / 2e6));
        vm.expectRevert(_refused(ICuratedVault.Refusal.PoolOffReference));
        vault.recenter();
        _movePoolToMid(mid);
        vault.recenter();
    }

    function test_recenter_refusedWithNoReading() public {
        _moveMarket(400);
        ref.setAvailable(false);
        vm.expectRevert(_refused(ICuratedVault.Refusal.NoReference));
        vault.recenter();
        (bool stored,) = blockRef.stored();
        assertFalse(stored);
    }

    /// @dev Until the reference has moved `recenterMinDrift` from the range's centre, nobody can
    /// recentre, so nobody can spend the curator's rate limit on a range that barely moves.
    function test_recenter_refusedUntilTheReferenceHasDrifted() public {
        vm.expectPartialRevert(RecenteringVaultHook.RecenterNotDue.selector);
        vault.recenter();

        uint256 mid = _moveMarket(100);
        uint160 refSqrt = vault.referenceSqrtPriceX96(mid);
        uint256 drift = uint256(int256(TickMath.getTickAtSqrtPrice(refSqrt) - _refTick(MID)));
        assertLt(drift, uint256(int256(RECENTER_MIN_DRIFT)));
        vm.expectRevert(abi.encodeWithSelector(RecenteringVaultHook.RecenterNotDue.selector, drift));
        vault.recenter();

        vm.roll(block.number + 1);
        _moveMarket(RECENTER_MIN_DRIFT + 5);
        vault.recenter();
    }

    /// @dev With no least drift, any recentre that changes the range goes through, and one that
    /// would not change it is still refused.
    function test_recenter_zeroDrift_refusesOnlyANoOp() public {
        _redeploy(0, 0);
        // The vault starts at a 600 half-width around the reference; the first recentre narrows it.
        vault.recenter();
        assertEq(vault.tickUpper() - vault.tickLower(), 2 * RECENTER_HALF_WIDTH);

        vm.roll(block.number + 1);
        vm.expectPartialRevert(RecenteringVaultHook.RecenterNotDue.selector);
        vault.recenter();
    }

    function test_recenter_refusedForARangeOutsideTheUsableTicks() public {
        // A reference 100 ticks above the lowest usable tick: a 300 half-width does not fit.
        uint160 sqrtLow = TickMath.getSqrtPriceAtTick(TickMath.minUsableTick(SPACING) + 100);
        ref.setMid(FullMath.mulDiv(1e18, 1 << 192, uint256(sqrtLow) * sqrtLow));
        vm.expectRevert(_refused(ICuratedVault.Refusal.InvalidRange));
        vault.recenter();
    }

    function test_recenter_refusedInsideTheInterval() public {
        _redeploy(1 hours, RECENTER_MIN_DRIFT);
        _moveMarket(400);
        vault.recenter();

        vm.roll(block.number + 1);
        skip(1 hours - 1);
        _moveMarket(-400);
        vm.expectRevert(_refused(ICuratedVault.Refusal.RateLimited));
        vault.recenter();

        // The interval binds the curator after a recentre, as after a curator intent.
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(ref.mid()), 300);
        bytes memory signature = _sign(intent);
        vm.expectRevert(_refused(ICuratedVault.Refusal.RateLimited));
        vault.rebalance(intent, signature);

        skip(1);
        vault.recenter();
    }

    /// @dev A recentre and a curator intent share the block's rebalances, in either order.
    function test_recenter_sharesTheBlocksRebalancesWithTheCurator() public {
        _moveMarket(400);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(ref.mid()), 400);
        bytes memory signature = _sign(intent);
        vault.rebalance(intent, signature);
        vm.expectRevert(_refused(ICuratedVault.Refusal.RateLimited));
        vault.recenter();

        vm.roll(block.number + 1);
        _moveMarket(-400);
        vault.recenter();
        intent = _intent(_refTick(ref.mid()), 400);
        signature = _sign(intent);
        vm.expectRevert(_refused(ICuratedVault.Refusal.RateLimited));
        vault.rebalance(intent, signature);
    }

    /// @dev An intent signed before a recentre still executes after it: the recentre leaves the nonce.
    function test_recenter_leavesTheCuratorsSignedIntentValid() public {
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID) + 300, 400);
        bytes memory signature = _sign(intent);

        _moveMarket(300);
        vault.recenter();
        vm.roll(block.number + 1);
        vault.rebalance(intent, signature);
        assertEq(vault.tickLower(), intent.tickLower);
        assertEq(vault.nonce(), 1);
    }

    function test_recenter_beforeInitialisation_reverts() public {
        vm.pauseGasMetering();
        RecenteringVaultHook fresh =
            _deployRecentering(_params(blockRef, currency0, currency1), RECENTER_HALF_WIDTH, RECENTER_MIN_DRIFT);
        vm.resumeGasMetering();
        vm.expectRevert(CuratedVaultHook.NotInitialized.selector);
        fresh.recenter();
    }

    //---------------------------------------//
    // The curator path, through the reading //
    //---------------------------------------//

    /// @dev The same intents on the base vault and on this one end in the same place: executed or
    /// refused for the same reason, with the same range, liquidity and idle balances.
    function test_curatorPath_sameOutcomesAsTheBaseVault() public {
        _useBase();
        _seed(alice);
        _useVariant();

        // Pool off the reference, on both.
        _useBase();
        _movePoolTo(uint160(uint256(vault.referenceSqrtPriceX96(MID)) * (2e6 + 790) / 2e6));
        _useVariant();
        _movePoolTo(uint160(uint256(vault.referenceSqrtPriceX96(MID)) * (2e6 + 790) / 2e6));
        _assertSameOutcome(_intent(_refTick(MID), 300), ICuratedVault.Refusal.PoolOffReference);
        _useBase();
        _movePoolToMid(MID);
        _useVariant();
        _movePoolToMid(MID);

        // A range off the reference, then no reference.
        vm.roll(block.number + 1);
        _assertSameOutcome(_intent(_refTick(MID) + 1000, 300), ICuratedVault.Refusal.RangeOffReference);
        vm.roll(block.number + 1);
        ref.setAvailable(false);
        _assertSameOutcome(_intent(_refTick(MID), 300), ICuratedVault.Refusal.NoReference);
        ref.setAvailable(true);

        // Executed, without and then with an inventory swap.
        vm.roll(block.number + 1);
        _assertSameOutcome(_intent(_refTick(MID), 200), ICuratedVault.Refusal.None);
        MockVenue venue = new MockVenue(address(token1), MID - MID / 10_000, MID + MID / 10_000);
        token0.transfer(address(venue), 1e30);
        token1.transfer(address(venue), 1e30);
        ref.setSwapVenue(address(venue), 2);
        vm.roll(block.number + 1);
        ICuratedVault.RebalanceIntent memory swapping = _intent(_refTick(MID), 300);
        swapping.swapAmountIn = 1 ether;
        swapping.maxShortfallBps = 5;
        _assertSameOutcome(swapping, ICuratedVault.Refusal.None);
    }

    /// @dev Where a vault stands after an intent.
    struct Outcome {
        bool executed;
        ICuratedVault.Refusal reason;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        uint256 idle0;
        uint256 idle1;
        uint256 nonce;
    }

    /// @dev `intent`, re-signed for each vault, on the base vault then on this one, through
    /// `tryRebalance`.
    function _assertSameOutcome(ICuratedVault.RebalanceIntent memory intent, ICuratedVault.Refusal expected) internal {
        _useBase();
        Outcome memory base = _try(intent);
        _useVariant();
        Outcome memory variant = _try(intent);

        assertEq(uint8(base.reason), uint8(expected), "base reason");
        assertEq(uint8(variant.reason), uint8(expected), "reason");
        assertEq(variant.executed, base.executed);
        assertEq(variant.tickLower, base.tickLower);
        assertEq(variant.tickUpper, base.tickUpper);
        assertEq(variant.liquidity, base.liquidity);
        assertEq(variant.idle0, base.idle0);
        assertEq(variant.idle1, base.idle1);
        assertEq(variant.nonce, base.nonce);
    }

    function _try(ICuratedVault.RebalanceIntent memory intent) internal returns (Outcome memory o) {
        intent.nonce = hook.nonce();
        (o.executed, o.reason) = hook.tryRebalance(intent, _sign(intent));
        (o.tickLower, o.tickUpper, o.liquidity, o.nonce) =
        (hook.tickLower(), hook.tickUpper(), hook.positionLiquidity(), hook.nonce());
        (o.idle0, o.idle1) = hook.idleBalances();
    }

    /// @dev A reading taken earlier in the block is the one the vault checks an intent against: the
    /// reference is not read again. An intent that swaps still asks the venues for its size.
    function test_curatorPath_reusesTheBlocksReading() public {
        blockRef.read();
        assertEq(ref.reads(), 1);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 200);
        vault.rebalance(intent, _sign(intent));
        assertEq(ref.reads(), 1);

        MockVenue venue = new MockVenue(address(token1), MID - MID / 10_000, MID + MID / 10_000);
        token1.transfer(address(venue), 1e30);
        token0.transfer(address(venue), 1e30);
        ref.setSwapVenue(address(venue), 2);
        vm.roll(block.number + 1);
        blockRef.read();
        intent = _intent(_refTick(MID), 300);
        intent.swapAmountIn = 1 ether;
        intent.maxShortfallBps = 5;
        vault.rebalance(intent, _sign(intent));
        assertEq(ref.reads(), 3);
    }

    /// @dev The reading of the block is the first one: a reference that moves later in the block
    /// does not move the range a recentre places.
    function test_recenter_usesTheBlocksFirstReading() public {
        uint256 mid = _moveMarket(400);
        blockRef.read();
        ref.setMid(MID);
        (int24 lower,) = _expectedRange(mid);
        vault.recenter();
        assertEq(vault.tickLower(), lower);
        assertEq(ref.reads(), 1);
    }

    //---------------------------------//
    // The keeper's one transaction    //
    //---------------------------------//

    /// @dev The market moved and the pool rests 8 bps off it. One call wakes three makers through
    /// the block reference, trades the pool to the reading they woke, and recentres: the reference
    /// is read once for all of it.
    function test_wakeAndRecenter_oneTransaction_oneRead() public {
        (RebalanceHelper.Wake memory wake,) = _makers(3);
        uint256 mid = _midAtTick(_refTick(MID) + 400);
        ref.setMid(mid);
        _movePoolTo(uint160(uint256(vault.referenceSqrtPriceX96(mid)) * (2e6 + 790) / 2e6));
        (int24 lower, int24 upper) = _expectedRange(mid);
        (uint256 before0, uint256 before1) = _balances(keeper);

        vm.expectEmit(address(blockRef));
        emit ReadingStored(block.number, address(helper), mid, 5, 7);
        vm.prank(keeper);
        (uint256 woken, bool zeroForOne, uint256 amountIn, uint256 amountOut) =
            helper.wakeAndRecenter(wake, 0, MAX_IN, MAX_IN);

        assertEq(woken, 7);
        assertEq(vault.tickLower(), lower);
        assertEq(vault.tickUpper(), upper);
        assertEq(_poolSqrt(), vault.referenceSqrtPriceX96(mid));
        assertEq(ref.reads(), 1);

        // The keeper paid the three sales and the trade, and received what they paid.
        assertTrue(zeroForOne);
        (uint256 after0, uint256 after1) = _balances(keeper);
        assertEq(after0 + amountIn - 3 * WAKE_OUT, before0);
        assertEq(after1 + 3 * WAKE_AMOUNT - amountOut, before1);
        assertEq(token0.balanceOf(address(helper)), 0);
        assertEq(token1.balanceOf(address(helper)), 0);
        assertEq(token1.allowance(address(helper), address(blockRef)), 0);
    }

    /// @dev A maker that fails is skipped; what was not sold goes back to the keeper.
    function test_wakeAndRecenter_aFailingMakerIsSkipped_unsoldReturned() public {
        (RebalanceHelper.Wake memory wake, MockVenue[] memory venues) = _makers(3);
        venues[2].setSwapReverts(true);
        _moveMarket(400);
        (, uint256 before1) = _balances(keeper);

        vm.prank(keeper);
        (uint256 woken,, uint256 amountIn,) = helper.wakeAndRecenter(wake, 0, MAX_IN, MAX_IN);

        assertEq(woken, 3);
        assertEq(amountIn, 0);
        (, uint256 after1) = _balances(keeper);
        assertEq(before1 - after1, 2 * WAKE_AMOUNT);
        assertEq(token1.balanceOf(address(helper)), 0);
        assertEq(token1.allowance(address(helper), address(blockRef)), 0);
    }

    /// @dev The block has a reading already: nothing is sold, and the recentre uses it.
    function test_wakeAndRecenter_readingAlreadyStored_sellsNothing() public {
        (RebalanceHelper.Wake memory wake,) = _makers(3);
        _moveMarket(400);
        blockRef.read();
        (uint256 before0, uint256 before1) = _balances(keeper);

        vm.prank(keeper);
        (uint256 woken,,,) = helper.wakeAndRecenter(wake, 0, MAX_IN, MAX_IN);

        assertEq(woken, 0);
        (uint256 after0, uint256 after1) = _balances(keeper);
        assertEq(after0, before0);
        assertEq(after1, before1);
        assertEq(ref.reads(), 1);
    }

    /// @dev When the vault refuses, the sales and the trade are undone with it.
    function test_wakeAndRecenter_refused_everythingUndone() public {
        (RebalanceHelper.Wake memory wake,) = _makers(3);
        ref.setMid(_midAtTick(_refTick(MID) + 100));
        uint160 sqrtBefore = _poolSqrt();
        (uint256 before0, uint256 before1) = _balances(keeper);

        vm.expectPartialRevert(RecenteringVaultHook.RecenterNotDue.selector);
        vm.prank(keeper);
        helper.wakeAndRecenter(wake, 0, MAX_IN, MAX_IN);

        (uint256 after0, uint256 after1) = _balances(keeper);
        assertEq(after0, before0);
        assertEq(after1, before1);
        assertEq(_poolSqrt(), sqrtBefore);
        (bool stored,) = blockRef.stored();
        assertFalse(stored);
    }

    /// @dev No makers named: a plain read, the trade and the recentre.
    function test_wakeAndRecenter_noMakers_plainRead() public {
        RebalanceHelper.Wake memory wake;
        _moveMarket(400);
        vm.prank(keeper);
        (uint256 woken,,,) = helper.wakeAndRecenter(wake, 0, MAX_IN, MAX_IN);
        assertEq(woken, 0);
        (, BlockReference.BlockReading memory reading) = blockRef.stored();
        assertEq(reading.wokenMask, 0);
        assertEq(vault.tickUpper() - vault.tickLower(), 2 * RECENTER_HALF_WIDTH);
    }

    /// @dev The base vault has no block reference and no `recenter`.
    function test_wakeAndRecenter_onTheBaseVault_reverts() public {
        RebalanceHelper baseHelper = new RebalanceHelper(baseHook);
        RebalanceHelper.Wake memory wake;
        vm.expectRevert();
        vm.prank(keeper);
        baseHelper.wakeAndRecenter(wake, 0, MAX_IN, MAX_IN);
    }
}
