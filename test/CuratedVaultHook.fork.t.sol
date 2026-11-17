// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {ICuratedVault} from "../src/interfaces/ICuratedVault.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {IPriceReference} from "../src/interfaces/IPriceReference.sol";
import {RebalanceLib} from "../src/libraries/RebalanceLib.sol";
import {ReferencePrice} from "../src/libraries/ReferencePrice.sol";
import {MockVenue} from "./mocks/MockVenue.sol";
import {TitanFixture} from "./utils/TitanFixture.sol";
import {VaultSetup} from "./utils/VaultSetup.sol";

/// @notice The vault hook on a mainnet fork: the deployed PoolManager, a new USDC/WETH pool, and
/// the reference reading five router venues on the state Titan was building the next block on.
/// @dev Needs an archive RPC until Foundry has cached the pinned block; see the README.
contract CuratedVaultHookForkTest is TitanFixture, VaultSetup {
    using StateLibrary for IPoolManager;

    string constant FIXTURE = "test/fixtures/titan_26431093.json";
    address constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    /// @dev What the five venues below give on this fixture: 1,816.9935 USDC per WETH.
    uint256 constant FIXTURE_MID = 1_816_993_500;

    event Rebalanced(bytes32 indexed intentHash, uint256 refMid, int24 rangeCentre, uint256 venuesUsed);
    event Refused(bytes32 indexed intentHash, ICuratedVault.Refusal reason, uint256 refMid);
    event InventorySwapped(
        bytes32 indexed intentHash,
        address indexed venue,
        bool zeroForOne,
        uint256 amountIn,
        uint256 amountOut,
        uint256 quote,
        uint256 floor
    );

    Fixture fixture;
    PropAmmReference reference5;

    function setUp() public {
        fixture = _loadFixture(FIXTURE);
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);

        address[] memory venues = new address[](5);
        venues[0] = 0x77047Af6CD8f7f84d96A020a2833d24916b75FDE; // Stelaxis
        venues[1] = 0x4367985A63063fc970b009c6E599e9225181f551; // Goliath
        venues[2] = 0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a; // Bebop
        venues[3] = 0x20861433D9119B866EEB398cb1ad46652A3cF953; // TaurusFi
        venues[4] = 0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3; // El Zorro
        reference5 =
            new PropAmmReference(address(this), WETH, USDC, 1 ether, venues, PropAmmReference.Config(50, 3, 350_000));

        // USDC sorts below WETH: it is currency0, and the reference's base (WETH) is currency1.
        manager = IPoolManager(POOL_MANAGER);
        currency0 = Currency.wrap(USDC);
        currency1 = Currency.wrap(WETH);
        curator = vm.addr(curatorKey);
        hook = _deployHook(manager, reference5, address(this), curator, currency0, currency1);
        poolKey = hook.poolKey();
        assertFalse(hook.baseIsCurrency0());

        // The pool starts at the reference price, with a range of about 6% either side.
        int24 centre = _refTick(FIXTURE_MID);
        hook.initializePool(hook.referenceSqrtPriceX96(FIXTURE_MID), centre - HALF_WIDTH, centre + HALF_WIDTH);

        swapRouter = new PoolSwapTest(manager);
        deal(USDC, alice, 1_000_000e6);
        deal(WETH, alice, 1_000 ether);
        deal(USDC, address(this), 1_000_000e6);
        deal(WETH, address(this), 1_000 ether);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(hook), type(uint256).max);
        IERC20(WETH).approve(address(hook), type(uint256).max);
        vm.stopPrank();
        IERC20(USDC).approve(address(swapRouter), type(uint256).max);
        IERC20(WETH).approve(address(swapRouter), type(uint256).max);
    }

    /// @dev About 181,700 USDC and 100 WETH into the vault.
    function _deposit() internal returns (uint256 shares) {
        shares = _liquidityFor(181_700e6, 100 ether);
        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = hook.deposit(shares, type(uint256).max, type(uint256).max, alice);
        assertApproxEqRel(paid0, 181_700e6, 3e16);
        assertApproxEqRel(paid1, 100 ether, 3e16);
    }

    function _swapExactIn(bool zeroForOne, uint256 amountIn) internal {
        SwapParams memory params = SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: -int256(amountIn),
            sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        swapRouter.swap(poolKey, params, PoolSwapTest.TestSettings(false, false), "");
    }

    function _poolTick() internal view returns (int24 tick) {
        (, tick,,) = manager.getSlot0(poolKey.toId());
    }

    function _poolDeviationBps() internal view returns (uint256) {
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(poolKey.toId());
        return ReferencePrice.deviationBps(sqrtPriceX96, hook.referenceSqrtPriceX96(FIXTURE_MID));
    }

    //----------------------------------------//
    // Titan's state: the block being built   //
    //----------------------------------------//

    function test_fork_reference_isTheFixtureMid() public {
        _applyOverrides(fixture);
        (bool ok, IPriceReference.Reading memory reading) = reference5.tryRead();
        assertTrue(ok);
        assertEq(reading.mid, FIXTURE_MID);
        assertEq(reading.venuesUsed, 5);
        // 1e18 / 1,816,993,500 wei per USDC unit: tick 201,270.
        assertEq(TickMath.getTickAtSqrtPrice(hook.referenceSqrtPriceX96(reading.mid)), 201_270);
    }

    /// @dev a) An intent centred on the makers' price executes.
    function test_fork_honestIntentExecutes() public {
        _applyOverrides(fixture);
        _deposit();
        int24 centre = _refTick(FIXTURE_MID);
        ICuratedVault.RebalanceIntent memory intent = _intent(centre, 300);
        bytes memory signature = _sign(intent);

        vm.expectEmit(true, false, false, true, address(hook));
        emit Rebalanced(hook.hashIntent(intent), FIXTURE_MID, centre, 5);
        uint256 gasBefore = gasleft();
        hook.rebalance(intent, signature);
        uint256 gasUsed = gasBefore - gasleft();

        assertEq(hook.tickLower(), centre - 300);
        assertEq(hook.tickUpper(), centre + 300);
        assertGt(hook.positionLiquidity(), 0);
        (uint256 idle0, uint256 idle1) = hook.idleBalances();
        console2.log("rebalance with 5 venues: gas", gasUsed);
        console2.log("idle after rebalance (USDC 6 dec, WETH wei):", idle0, idle1);
    }

    /// @dev b) An intent centred 40 bps off the makers' price is refused, and the refusal is recorded.
    function test_fork_intentOffTheReferenceIsRefused() public {
        _applyOverrides(fixture);
        _deposit();
        int24 lowerBefore = hook.tickLower();
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(FIXTURE_MID) + 40, 300);
        bytes memory signature = _sign(intent);

        vm.expectRevert(
            abi.encodeWithSelector(CuratedVaultHook.RebalanceRefused.selector, ICuratedVault.Refusal.RangeOffReference)
        );
        hook.rebalance(intent, signature);

        vm.expectEmit(true, false, false, true, address(hook));
        emit Refused(hook.hashIntent(intent), ICuratedVault.Refusal.RangeOffReference, FIXTURE_MID);
        uint256 gasBefore = gasleft();
        (bool executed,) = hook.tryRebalance(intent, signature);
        console2.log("refused intent (reference read, no rebalance): gas", gasBefore - gasleft());

        assertFalse(executed);
        assertEq(hook.tickLower(), lowerBefore);
        assertEq(hook.nonce(), 0);
    }

    /// @dev c) The pool's own price can be pushed; the makers' price cannot. After a large swap
    /// every intent is refused, and one that follows the reference executes once the pool has
    /// been traded back to it.
    function test_fork_pushedPoolPriceDoesNotMoveTheBound() public {
        _applyOverrides(fixture);
        _deposit();

        // 40,000 USDC into a pool holding about 100 WETH: the pool's price of WETH rises about 1%.
        _swapExactIn(true, 40_000e6);
        uint256 pushedBps = _poolDeviationBps();
        int24 pushedTick = _poolTick();
        console2.log("pool price pushed from the reference by (bps):", pushedBps);
        assertGt(pushedBps, 60);

        // The reference did not move.
        uint256 snapshot = vm.snapshotState();
        (, IPriceReference.Reading memory reading) = reference5.tryRead();
        assertEq(reading.mid, FIXTURE_MID);
        vm.revertToState(snapshot);

        // A curator (or whoever pushed the pool) asks for a range around the pushed price.
        ICuratedVault.RebalanceIntent memory followsPool = _intent(_floor(pushedTick), 300);
        bytes memory signature = _sign(followsPool);
        vm.expectEmit(true, false, false, true, address(hook));
        emit Refused(hook.hashIntent(followsPool), ICuratedVault.Refusal.RangeOffReference, FIXTURE_MID);
        (bool executed,) = hook.tryRebalance(followsPool, signature);
        assertFalse(executed);

        // A range centred on the reference but wide enough to hold the pushed price would place
        // liquidity at the pushed price: refused as well.
        ICuratedVault.RebalanceIntent memory holdsPool = _intent(_refTick(FIXTURE_MID), 300);
        signature = _sign(holdsPool);
        ICuratedVault.Refusal reason;
        (executed, reason) = hook.tryRebalance(holdsPool, signature);
        assertFalse(executed);
        assertEq(uint8(reason), uint8(ICuratedVault.Refusal.PoolOffReference));

        // So is a range around the reference and clear of the pushed price: its liquidity would
        // be one-sided, and bought through on the way back.
        ICuratedVault.RebalanceIntent memory followsReference = _intent(_refTick(FIXTURE_MID), 50);
        assertTrue(pushedTick < followsReference.tickLower || pushedTick >= followsReference.tickUpper);
        signature = _sign(followsReference);
        (executed, reason) = hook.tryRebalance(followsReference, signature);
        assertFalse(executed);
        assertEq(uint8(reason), uint8(ICuratedVault.Refusal.PoolOffReference));

        // Traded back to the reference, the same intent executes.
        _movePool(_refTick(FIXTURE_MID));
        (executed,) = hook.tryRebalance(followsReference, signature);
        assertTrue(executed);
        assertEq(hook.tickLower(), _refTick(FIXTURE_MID) - 50);
    }

    //------------------------------------------//
    // The inventory swap, on Titan's state      //
    //------------------------------------------//

    /// @dev An intent on the reference that sells 5 WETH and accepts 5 bps under the best quote.
    function _swapIntent() internal view returns (ICuratedVault.RebalanceIntent memory intent) {
        intent = _intent(_refTick(FIXTURE_MID), 300);
        intent.swapZeroForOne = false; // WETH is currency1
        intent.swapAmountIn = 5 ether;
        intent.maxShortfallBps = 5;
    }

    function _isConfiguredVenue(address venue) internal view returns (bool) {
        address[] memory venues = reference5.venues();
        for (uint256 i; i < venues.length; ++i) {
            if (venues[i] == venue) return true;
        }
        return false;
    }

    /// @dev a) The swap fills at the venue that quotes the size best, at or above the floor, and the
    /// liquidity goes back in. The vault is an unknown contract to the venue: no allowlist, no router.
    function test_fork_swap_fillsAtTheBestVenueAboveTheFloor() public {
        _applyOverrides(fixture);
        _deposit();
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();
        bytes memory signature = _sign(intent);

        // What the venues quote for the size, read on a snapshot.
        uint256 snapshot = vm.snapshotState();
        (uint256 quote, address venue) = reference5.bestQuote(WETH, USDC, 5 ether);
        vm.revertToState(snapshot);
        assertTrue(_isConfiguredVenue(venue));
        uint256 floor = RebalanceLib.floorOf(quote, 5);
        (uint256 usdcBefore, uint256 wethBefore) = hook.totalAssets();

        // Every venue on this fixture delivers exactly what it quoted.
        vm.expectEmit(true, true, false, true, address(hook));
        emit InventorySwapped(hook.hashIntent(intent), venue, false, 5 ether, quote, quote, floor);
        uint256 gasBefore = gasleft();
        hook.rebalance(intent, signature);
        uint256 gasUsed = gasBefore - gasleft();

        (uint256 usdcAfter, uint256 wethAfter) = hook.totalAssets();
        assertApproxEqAbs(wethAfter, wethBefore - 5 ether, 2);
        assertApproxEqAbs(usdcAfter, usdcBefore + quote, 2);
        assertGe(usdcAfter + 2 - usdcBefore, floor);
        assertGt(hook.positionLiquidity(), 0);
        assertEq(hook.nonce(), 1);

        console2.log("rebalance with a 5 WETH swap, 5 venues: gas", gasUsed);
        console2.log("filled by", venue);
        console2.log("USDC for 5 WETH: quote, floor, value at the reference mid");
        console2.log("   ", quote, floor, 5 * FIXTURE_MID);
    }

    function test_fork_swap_otherDirection() public {
        _applyOverrides(fixture);
        _deposit();
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();
        intent.swapZeroForOne = true;
        intent.swapAmountIn = 9_000e6;
        bytes memory signature = _sign(intent);
        (uint256 usdcBefore, uint256 wethBefore) = hook.totalAssets();

        hook.rebalance(intent, signature);

        (uint256 usdcAfter, uint256 wethAfter) = hook.totalAssets();
        assertApproxEqAbs(usdcAfter, usdcBefore - 9_000e6, 2);
        // 9,000 USDC at the mid is 4.9532 WETH; the fill is within the 30 bps the deployment allows.
        uint256 atMid = uint256(9_000e6) * 1e18 / FIXTURE_MID;
        assertGe(wethAfter - wethBefore, atMid * 9_970 / 10_000);
        assertLe(wethAfter - wethBefore, atMid);
        console2.log("WETH for 9,000 USDC: received, value at the reference mid", wethAfter - wethBefore, atMid);
    }

    /// @dev A sixth venue in line with the others at 1 WETH, that quotes the size best and has the
    /// inventory to fill it.
    function _addMockVenue() internal returns (MockVenue venue) {
        venue = new MockVenue(WETH, FIXTURE_MID, FIXTURE_MID + FIXTURE_MID * 2 / 10_000);
        deal(USDC, address(venue), 1_000_000e6);
        deal(WETH, address(venue), 1_000 ether);
        address[] memory five = reference5.venues();
        address[] memory six = new address[](6);
        for (uint256 i; i < 5; ++i) {
            six[i] = five[i];
        }
        six[5] = address(venue);
        reference5.setVenues(six);
    }

    /// @dev b) The curator signs for a fill 1% under the makers' quote. The deployment allows 10 bps,
    /// so a fill 20 bps under is refused, and one 8 bps under executes.
    function test_fork_swap_curatorToleranceIsClampedByTheCeiling() public {
        _applyOverrides(fixture);
        _deposit();
        MockVenue venue = _addMockVenue();
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();
        intent.maxShortfallBps = 100;
        bytes memory signature = _sign(intent);

        venue.setDeliverBps(9_980);
        (bool executed, ICuratedVault.Refusal reason) = hook.tryRebalance(intent, signature);
        assertFalse(executed);
        assertEq(uint8(reason), uint8(ICuratedVault.Refusal.SwapBelowFloor));

        venue.setDeliverBps(9_992);
        uint256 quote = venue.quote(WETH, USDC, 5 ether);
        vm.expectEmit(true, true, false, true, address(hook));
        emit InventorySwapped(
            hook.hashIntent(intent),
            address(venue),
            false,
            5 ether,
            quote * 9_992 / 10_000,
            quote,
            RebalanceLib.floorOf(quote, SHORTFALL_CEILING_BPS)
        );
        (executed,) = hook.tryRebalance(intent, signature);
        assertTrue(executed);
    }

    /// @dev c) A venue quotes best, reports a full fill and delivers half a percent less. The
    /// rebalance is refused and the position is where it was. Without that venue the others fill.
    function test_fork_swap_underDeliveringVenueIsRefused() public {
        _applyOverrides(fixture);
        _deposit();
        MockVenue venue = _addMockVenue();
        venue.setDeliverBps(9_950);
        ICuratedVault.RebalanceIntent memory intent = _swapIntent();
        bytes memory signature = _sign(intent);
        (uint256 usdcBefore, uint256 wethBefore) = hook.totalAssets();
        uint128 liquidityBefore = hook.positionLiquidity();
        int24 lowerBefore = hook.tickLower();

        vm.expectRevert(
            abi.encodeWithSelector(CuratedVaultHook.RebalanceRefused.selector, ICuratedVault.Refusal.SwapBelowFloor)
        );
        hook.rebalance(intent, signature);

        // The mid now has six venues behind it.
        uint256 snapshot = vm.snapshotState();
        (, IPriceReference.Reading memory reading) = reference5.tryRead();
        vm.revertToState(snapshot);
        assertEq(reading.venuesUsed, 6);

        vm.expectEmit(true, false, false, true, address(hook));
        emit Refused(hook.hashIntent(intent), ICuratedVault.Refusal.SwapBelowFloor, reading.mid);
        (bool executed,) = hook.tryRebalance(intent, signature);
        assertFalse(executed);

        (uint256 usdcAfter, uint256 wethAfter) = hook.totalAssets();
        assertEq(usdcAfter, usdcBefore);
        assertEq(wethAfter, wethBefore);
        assertEq(hook.positionLiquidity(), liquidityBefore);
        assertEq(hook.tickLower(), lowerBefore);
        assertEq(hook.nonce(), 0);
        assertEq(IERC20(WETH).balanceOf(address(venue)), 1_000 ether, "the venue kept the vault's WETH");

        // The owner of the reference drops the venue; the same intent fills at a real one.
        address[] memory six = reference5.venues();
        address[] memory five = new address[](5);
        for (uint256 i; i < 5; ++i) {
            five[i] = six[i];
        }
        reference5.setVenues(five);
        (executed,) = hook.tryRebalance(intent, signature);
        assertTrue(executed);
    }

    //------------------------------------------//
    // Stale state: the block without the makers //
    //------------------------------------------//

    /// @dev d) No maker update in the block: no reference, no rebalance. The pool trades and the
    /// depositor leaves with her tokens.
    function test_fork_staleState_rebalanceRefusedWithdrawWorks() public {
        _pinBlock(fixture);
        _deposit();
        int24 lowerBefore = hook.tickLower();
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(FIXTURE_MID), 300);
        bytes memory signature = _sign(intent);

        vm.expectRevert(
            abi.encodeWithSelector(CuratedVaultHook.RebalanceRefused.selector, ICuratedVault.Refusal.NoReference)
        );
        hook.rebalance(intent, signature);

        vm.expectEmit(true, false, false, true, address(hook));
        emit Refused(hook.hashIntent(intent), ICuratedVault.Refusal.NoReference, 0);
        uint256 gasBefore = gasleft();
        (bool executed,) = hook.tryRebalance(intent, signature);
        console2.log("refused intent on stale state: gas", gasBefore - gasleft());
        assertFalse(executed);
        assertEq(hook.tickLower(), lowerBefore);

        // The same for an intent that swaps: no reference, no quote, no swap.
        ICuratedVault.RebalanceIntent memory swapping = _swapIntent();
        ICuratedVault.Refusal reason;
        (executed, reason) = hook.tryRebalance(swapping, _sign(swapping));
        assertFalse(executed);
        assertEq(uint8(reason), uint8(ICuratedVault.Refusal.NoReference));

        // The pool keeps trading.
        uint256 wethBefore = IERC20(WETH).balanceOf(address(this));
        _swapExactIn(true, 1_000e6);
        assertGt(IERC20(WETH).balanceOf(address(this)), wethBefore);

        // The depositor exits in kind.
        uint256 shares = hook.balanceOf(alice);
        (uint256 usdcBefore, uint256 wethAliceBefore) = (IERC20(USDC).balanceOf(alice), IERC20(WETH).balanceOf(alice));
        gasBefore = gasleft();
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(shares, 0, 0, alice);
        console2.log("withdraw: gas", gasBefore - gasleft());

        assertEq(IERC20(USDC).balanceOf(alice) - usdcBefore, out0);
        assertEq(IERC20(WETH).balanceOf(alice) - wethAliceBefore, out1);
        // What she put in, plus the 1,000 USDC the swap paid in, less the WETH it took out.
        assertGt(out0, 181_700e6 * 97 / 100);
        assertGt(out1, 99 ether * 97 / 100);
        assertEq(hook.balanceOf(alice), 0);
    }
}
