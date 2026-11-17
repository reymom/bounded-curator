// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {ICuratedVault} from "../src/interfaces/ICuratedVault.sol";
import {IPriceReference} from "../src/interfaces/IPriceReference.sol";
import {RebalanceLib} from "../src/libraries/RebalanceLib.sol";
import {MockVenue} from "./mocks/MockVenue.sol";
import {VaultSetup} from "./utils/VaultSetup.sol";

/// @notice The vault over a real `PropAmmReference` and mock venues: what the people who deployed
/// them, and the venues themselves, can and cannot do to a rebalance.
contract CuratedVaultHookReferenceTest is VaultSetup {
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

    IERC20 token0;
    IERC20 token1;
    PropAmmReference venueRef;
    MockVenue[] venues;

    /// @dev `honest` venues one basis point either side of `MID`, with inventory, then `extra`.
    /// Quorum of three, tolerance 50 bps.
    function _deployOver(uint256 honest, address[] memory extra) internal {
        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();
        token0 = IERC20(Currency.unwrap(currency0));
        token1 = IERC20(Currency.unwrap(currency1));
        curator = vm.addr(curatorKey);

        address[] memory list = new address[](honest + extra.length);
        for (uint256 i; i < honest; ++i) {
            list[i] = address(_venueAt(MID));
        }
        for (uint256 i; i < extra.length; ++i) {
            list[honest + i] = extra[i];
        }
        venueRef = new PropAmmReference(
            address(token1), address(token0), 1 ether, list, PropAmmReference.Config(50, 3, 350_000)
        );
        hook = _deployHook(manager, IPriceReference(address(venueRef)), address(this), curator, currency0, currency1);
        poolKey = hook.poolKey();
        int24 centre = _refTick(MID);
        hook.initializePool(hook.referenceSqrtPriceX96(MID), centre - HALF_WIDTH, centre + HALF_WIDTH);
        _fund(alice);
        _fund(bob);
    }

    function _venueAt(uint256 mid) internal returns (MockVenue venue) {
        venue = new MockVenue(address(token1), mid - mid / 10_000, mid + mid / 10_000);
        token0.transfer(address(venue), 1e30);
        token1.transfer(address(venue), 1e30);
        venues.push(venue);
    }

    function _value(uint256 amount0, uint256 amount1) internal pure returns (uint256) {
        return amount0 + FullMath.mulDiv(amount1, MID, 1e18);
    }

    /// @dev What alice's shares pay out, valued at `MID`, without changing state.
    function _aliceExitValue() internal returns (uint256 value) {
        uint256 snapshot = vm.snapshotState();
        uint256 held = hook.balanceOf(alice);
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(held, 0, 0, alice);
        value = _value(out0, out1);
        vm.revertToState(snapshot);
    }

    //-------------------------------//
    // The deployer, after deploying //
    //-------------------------------//

    /// @dev The owner of the vault names a curator of their own, waits out the delay, walks the pool a hundred times
    /// away from the market and signs for a range and a swap there. The venues behind the
    /// reference are the ones it was deployed with, so the reference still says the market's
    /// price and the intent is refused.
    function test_deployer_ownerAndNewCuratorCannotMoveTheReference() public {
        _deployOver(3, new address[](0));
        _seed(alice);

        uint256 key = 0xBAD;
        _replaceCurator(hook, vm.addr(key));
        int24 fakeTick = _floor(_refTick(MID) - 46_000);
        _movePool(fakeTick);
        uint256 exitValue = _aliceExitValue();

        // There is nothing to call on the reference that would make it say otherwise.
        (bool ok,) = address(venueRef).call(abi.encodeWithSignature("setVenues(address[])", new address[](0)));
        assertFalse(ok);
        (ok,) = address(venueRef)
            .call(
                abi.encodeWithSignature("setConfig((uint16,uint8,uint32))", PropAmmReference.Config(10_000, 1, 350_000))
            );
        assertFalse(ok);

        (uint256 total0,) = hook.totalAssets();
        ICuratedVault.RebalanceIntent memory intent = _intent(fakeTick, 50);
        intent.swapZeroForOne = true;
        intent.swapAmountIn = total0;
        bytes memory signature = _sign(intent, key);
        vm.expectRevert(
            abi.encodeWithSelector(CuratedVaultHook.RebalanceRefused.selector, ICuratedVault.Refusal.RangeOffReference)
        );
        hook.rebalance(intent, signature);

        assertEq(_aliceExitValue(), exitValue);
    }

    //-------------------------//
    // One venue among several //
    //-------------------------//

    /// @dev A configured venue that never gives a usable quote, so the reference drops it, and
    /// that trades a little against the vault's pool every time it is asked. The pool's price is
    /// measured after it, against the bound, and the rebalance goes ahead.
    function test_venue_droppedVenueThatNudgesThePoolDoesNotStopARebalance() public {
        _deployOver(4, new address[](0));
        _seed(alice);
        MockVenue nudger = venues[3];
        nudger.setMode(MockVenue.Mode.ReturnZero);
        vm.prank(address(nudger));
        token0.approve(address(swapRouter), type(uint256).max);
        SwapParams memory params = SwapParams(true, -int256(1000), TickMath.MIN_SQRT_PRICE + 1);
        nudger.setReentry(
            address(swapRouter),
            abi.encodeCall(swapRouter.swap, (poolKey, params, PoolSwapTest.TestSettings(false, false), ""))
        );
        nudger.setReenterOnQuote(true);
        (uint160 sqrtPriceBefore,,,) = manager.getSlot0(poolKey.toId());

        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(MID), 50);
        (bool executed,) = hook.tryRebalance(intent, _sign(intent));
        assertTrue(executed);
        assertEq(hook.tickLower(), intent.tickLower);
        (uint160 sqrtPriceAfter,,,) = manager.getSlot0(poolKey.toId());
        assertLt(sqrtPriceAfter, sqrtPriceBefore, "the venue did trade");

        // With a swap as well.
        vm.roll(block.number + 1);
        intent = _swapIntent(1 ether);
        (executed,) = hook.tryRebalance(intent, _sign(intent));
        assertTrue(executed);
    }

    /// @dev An intent on the reference that sells `amountIn` of currency1 and accepts 10 bps of shortfall.
    function _swapIntent(uint256 amountIn) internal view returns (ICuratedVault.RebalanceIntent memory intent) {
        intent = _intent(_refTick(MID), 300);
        intent.swapZeroForOne = false;
        intent.swapAmountIn = amountIn;
        intent.maxShortfallBps = 10;
    }

    /// @dev A venue in line with the others at the size the reference prices, that quotes another
    /// size 40 bps better than anyone and never fills it. The vault goes to the next best venue,
    /// at that venue's own quote, in the same call.
    function test_venue_bestQuoterThatNeverFillsIsPassedOver() public {
        _deployOver(4, new address[](0));
        _seed(alice);
        MockVenue liar = venues[3];
        liar.setSizeSkew(2 ether, 10_040);
        liar.setSwapReverts(true);
        venues[1].setSizeSkew(2 ether, 10_001);

        ICuratedVault.RebalanceIntent memory intent = _swapIntent(2 ether);
        bytes memory signature = _sign(intent);
        // The mock fills at its plain bid, a basis point under what it quoted for the size.
        uint256 filled = uint256(2 ether) * (MID - MID / 10_000) / 1e18;
        uint256 quote = filled * 10_001 / 10_000;
        (uint256 before0,) = hook.totalAssets();

        vm.expectEmit(true, true, false, true, address(hook));
        emit InventorySwapped(
            hook.hashIntent(intent), address(venues[1]), false, 2 ether, filled, quote, RebalanceLib.floorOf(quote, 10)
        );
        (bool executed,) = hook.tryRebalance(intent, signature);
        assertTrue(executed);
        (uint256 after0,) = hook.totalAssets();
        assertApproxEqAbs(after0, before0 + filled, 2);
    }

    /// @dev The same when the best quoter takes the tokens and delivers short: its fill is undone,
    /// tokens and all, before the next venue is tried.
    function test_venue_bestQuoterThatDeliversShortIsPassedOver() public {
        _deployOver(4, new address[](0));
        _seed(alice);
        MockVenue liar = venues[3];
        liar.setSizeSkew(2 ether, 10_040);
        liar.setDeliverBps(9_900);
        (uint256 liar0, uint256 liar1) = (token0.balanceOf(address(liar)), token1.balanceOf(address(liar)));

        ICuratedVault.RebalanceIntent memory intent = _swapIntent(2 ether);
        (bool executed,) = hook.tryRebalance(intent, _sign(intent));
        assertTrue(executed);
        assertEq(token0.balanceOf(address(liar)), liar0);
        assertEq(token1.balanceOf(address(liar)), liar1);
    }

    /// @dev When none of the three fills, the refusal is the best venue's and nothing has moved.
    function test_venue_noVenueFillsIsARefusal() public {
        _deployOver(3, new address[](0));
        _seed(alice);
        venues[0].setSwapReverts(true);
        venues[1].setSwapReverts(true);
        venues[2].setDeliverBps(9_900);
        venues[2].setSizeSkew(2 ether, 10_005);
        (uint256 before0, uint256 before1) = hook.totalAssets();
        uint128 liquidity = hook.positionLiquidity();

        ICuratedVault.RebalanceIntent memory intent = _swapIntent(2 ether);
        (bool executed, ICuratedVault.Refusal reason) = hook.tryRebalance(intent, _sign(intent));
        assertFalse(executed);
        assertEq(uint8(reason), uint8(ICuratedVault.Refusal.SwapBelowFloor));
        (uint256 after0, uint256 after1) = hook.totalAssets();
        assertEq(after0, before0);
        assertEq(after1, before1);
        assertEq(hook.positionLiquidity(), liquidity);
        assertEq(hook.nonce(), 0);
    }

    /// @dev A venue to fall back on is held to the same distance from the reference mid as the
    /// best: one that quotes the size 40 bps under the mid is not tried.
    function test_venue_fallbackFarBelowTheReferenceIsNotTried() public {
        _deployOver(3, new address[](0));
        _seed(alice);
        venues[0].setSwapReverts(true);
        venues[1].setSizeSkew(2 ether, 9_960);
        venues[2].setSizeSkew(2 ether, 9_960);
        uint256 calls = venues[1].calls() + venues[2].calls();

        ICuratedVault.RebalanceIntent memory intent = _swapIntent(2 ether);
        (bool executed, ICuratedVault.Refusal reason) = hook.tryRebalance(intent, _sign(intent));
        assertFalse(executed);
        assertEq(uint8(reason), uint8(ICuratedVault.Refusal.SwapFailed));
        // Each was asked for its two-sided quote and for the size, and never for a swap.
        assertEq(venues[1].calls() + venues[2].calls(), calls + 6);
        assertEq(token1.balanceOf(address(venues[1])), 1e30);
        assertEq(token1.balanceOf(address(venues[2])), 1e30);
    }
}
