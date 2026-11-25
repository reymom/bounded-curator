// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {AggregatorVaultHook} from "../src/AggregatorVaultHook.sol";
import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {AggregatorLib} from "../src/libraries/AggregatorLib.sol";
import {ReferencePrice} from "../src/libraries/ReferencePrice.sol";
import {AggregatorSetup} from "./utils/AggregatorSetup.sol";

/// @notice Vault 2.1's second baseline venue on a local PoolManager: a hookless pool of the vault's
/// currencies, fee and tick spacing, next to the mock Uniswap v3 pool and the mock makers. The baseline
/// is the better of the two; a fresh path fills only above it; the fallback goes to the venue that
/// pays more, with the vault's position and balances where they were.
contract AggregatorV4VenueTest is AggregatorSetup {
    using StateLibrary for IPoolManager;

    event PathFilled(
        PoolId indexed poolId, address indexed sender, AggregatorLib.Venue venue, uint256 v3Quote, uint256 v4Quote
    );
    event V4BaselineSet(PoolId indexed poolId, uint24 fee, int24 tickSpacing);

    function setUp() public {
        _deployAggregator();
        _seed(alice);
    }

    /// @dev The hookless pool exists before the vault, which refuses a venue that is not initialised.
    function _beforeVault() internal override {
        _initHookless(ReferencePrice.toSqrtPriceX96(MID, false));
    }

    function _aggregation() internal view override returns (AggregatorVaultHook.Aggregation memory a) {
        a = super._aggregation();
        a.v4Fee = FEE;
        a.v4TickSpacing = SPACING;
    }

    function _params(bool zeroForOne, uint256 amountIn) internal pure returns (SwapParams memory) {
        return SwapParams(
            zeroForOne, -int256(amountIn), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        );
    }

    function _has(bytes memory data, bytes4 selector) internal pure returns (bool) {
        if (data.length < 4) return false;
        for (uint256 i; i + 4 <= data.length; ++i) {
            bytes4 word;
            assembly ("memory-safe") {
                word := mload(add(add(data, 32), i))
            }
            if (word == selector) return true;
        }
        return false;
    }

    /// @dev What the hookless pool pays for `amountIn`, by a swap of the test's own that is then undone.
    function _v4Out(bool zeroForOne, uint256 amountIn) internal returns (uint256 out) {
        uint256 snapshot = vm.snapshotState();
        BalanceDelta delta =
            swapRouter.swap(hooklessKey, _params(zeroForOne, amountIn), PoolSwapTest.TestSettings(false, false), "");
        out = _received(delta, zeroForOne);
        vm.revertToState(snapshot);
    }

    /// @dev The hookless pool's price moved by the test's own swap of `usdc` of currency0 (`sellToken0`) or
    /// of the equivalent in currency1.
    function _moveV4(bool sellToken0, uint256 amount) internal {
        swapRouter.swap(hooklessKey, _params(sellToken0, amount), PoolSwapTest.TestSettings(false, false), "");
    }

    //-----------------//
    // Deployment      //
    //-----------------//

    function test_deployment_theConstructorAnnouncesTheVenue_theHooklessIdIsTheVaultsCurrenciesFeeAndSpacing() public {
        CuratedVaultHook.Params memory params = _params(blockRef, currency0, currency1);
        bytes memory args = abi.encode(params, RECENTER_HALF_WIDTH, RECENTER_MIN_DRIFT, _aggregation());
        vm.pauseGasMetering();
        (, bytes32 salt) = _find(FLAGS, args);
        vm.resumeGasMetering();
        vm.expectEmit(false, false, false, true);
        emit V4BaselineSet(hooklessKey.toId(), FEE, SPACING);
        new AggregatorVaultHook{salt: salt}(params, RECENTER_HALF_WIDTH, RECENTER_MIN_DRIFT, _aggregation());
    }

    function test_deployment_refusesAVenueThatCannotExist() public {
        AggregatorVaultHook.Aggregation memory a = _aggregation();
        // A fee without a tick spacing, a spacing out of range, a fee above 100%, a pool nobody initialised.
        (a.v4Fee, a.v4TickSpacing) = (FEE, 0);
        _refusedV4(a);
        (a.v4Fee, a.v4TickSpacing) = (FEE, int24(-1));
        _refusedV4(a);
        (a.v4Fee, a.v4TickSpacing) = (FEE, int24(32_768 - 1) + 1);
        _refusedV4(a);
        (a.v4Fee, a.v4TickSpacing) = (1_000_001, SPACING);
        _refusedV4(a);
        (a.v4Fee, a.v4TickSpacing) = (3000, 60);
        _refusedV4(a);
    }

    function _refusedV4(AggregatorVaultHook.Aggregation memory a) internal {
        CuratedVaultHook.Params memory params = _params(blockRef, currency0, currency1);
        vm.pauseGasMetering();
        (, bytes32 salt) = _find(FLAGS, abi.encode(params, RECENTER_HALF_WIDTH, RECENTER_MIN_DRIFT, a));
        vm.resumeGasMetering();
        // A spacing of zero with a fee is refused by the library; so is the rest.
        vm.expectRevert(AggregatorLib.InvalidV4Baseline.selector);
        new AggregatorVaultHook{salt: salt}(params, RECENTER_HALF_WIDTH, RECENTER_MIN_DRIFT, a);
    }

    //-----------------//
    // Which venue     //
    //-----------------//

    /// @dev With stale makers (no maker is woken) the mock v3 pool pays the mid less 20%, so the hookless
    /// pool pays more and fills: the output is what a swap of the hookless pool itself pays, the event says
    /// so, and the vault's position, pool and balances do not move.
    function test_venue_theHooklessPoolFillsWhenItPaysMoreThanV3() public {
        vm.txGasPrice(500 * 1e9);
        for (uint256 d; d < 2; ++d) {
            bool zeroForOne = d == 0;
            uint256 amount = zeroForOne ? 1_800e6 : 1 ether;
            uint256 direct = _v4Out(zeroForOne, amount);
            uint256 v3Out = _v3Out(zeroForOne, amount);
            assertGt(direct, v3Out);

            (uint256 idle0, uint256 idle1) = vault.idleBalances();
            uint160 price = _poolPrice();
            uint128 liquidity = vault.positionLiquidity();
            vm.expectEmit(address(vault));
            emit PathFilled(poolKey.toId(), address(swapRouter), AggregatorLib.Venue.V4, v3Out, direct);
            BalanceDelta delta = _swap(zeroForOne, amount);
            assertEq(_received(delta, zeroForOne), direct, "the hookless pool's own output");
            (uint256 idle0After, uint256 idle1After) = vault.idleBalances();
            assertEq(idle0After, idle0);
            assertEq(idle1After, idle1);
            assertEq(_poolPrice(), price, "the vault's pool did not move");
            assertEq(manager.getLiquidity(poolKey.toId()), liquidity);
        }
    }

    /// @dev Uniswap v3 fills when it pays more than the hookless pool.
    function test_venue_uniswapV3FillsWhenItPaysMore() public {
        vm.txGasPrice(500 * 1e9);
        uint256 amount = 1 ether;
        // The hookless pool pays about the mid less its 5 bps fee; v3 at the mid with no fee pays more.
        v3.set(MID, 0);
        v3.setShave(0);
        uint256 v3Out = _v3Out(false, amount);
        uint256 v4Out = _v4Out(false, amount);
        assertGt(v3Out, v4Out);
        vm.expectEmit(address(vault));
        emit PathFilled(poolKey.toId(), address(swapRouter), AggregatorLib.Venue.V3, v3Out, v4Out);
        assertEq(_received(_swap(false, amount), false), v3Out);
    }

    /// @dev The fresh path must beat the better of the two venues. The makers beat both at first; once the
    /// hookless pool is moved in the swap's favour so that it pays more than the makers, the fresh path is
    /// undone, no dust sale or reading stays, and the hookless pool fills.
    function test_venue_theFreshPathMustBeatTheHooklessPoolToo() public {
        _readFirst();
        uint256 amount = 1_800e6;
        uint256 v4Out = _v4Out(true, amount);
        uint256 snapshot = vm.snapshotState();
        vm.expectEmit(address(vault));
        emit PathFilled(poolKey.toId(), address(swapRouter), AggregatorLib.Venue.Makers, _v3Out(true, amount), v4Out);
        uint256 makersOut = _received(_swap(true, amount), true);
        assertGt(makersOut, v4Out, "the makers beat the hookless pool at first");
        vm.revertToState(snapshot);

        // Move the hookless pool so that selling currency0 pays more: buy currency0 with currency1.
        _moveV4(false, 20_000 ether);
        uint256 moved = _v4Out(true, amount);
        assertGt(moved, makersOut, "the hookless pool now pays more than the makers");
        uint256 swapsBefore = _swapsOf(0, MAKERS);
        vm.expectEmit(address(vault));
        emit PathFilled(poolKey.toId(), address(swapRouter), AggregatorLib.Venue.V4, _v3Out(true, amount), moved);
        assertEq(_received(_swap(true, amount), true), moved, "the hookless pool fills");
        assertEq(_swapsOf(0, MAKERS), swapsBefore, "no maker was paid: the fresh path was undone");
    }

    /// @dev The simulation of a swap through the V4 Quoter's pattern is the swap itself: a quote on stale
    /// makers is what the hookless pool pays.
    function test_venue_theQuoteOfTheBetterVenueIsWhatTheSwapPays() public {
        vm.txGasPrice(500 * 1e9);
        uint256 amount = 1 ether;
        uint256 direct = _v4Out(false, amount);
        uint256 snapshot = vm.snapshotState();
        uint256 out = _received(_swap(false, amount), false);
        assertEq(out, direct);
        vm.revertToState(snapshot);
    }

    //-----------------//
    // Price limit     //
    //-----------------//

    /// @dev The swapper's limit applies to the hookless venue: a limit it cannot fill within is no venue.
    /// With v3 as the only other, v3 fills; with neither able to, `NoBaselineVenue`.
    function test_limit_aLimitTheHooklessPoolCannotFillWithinIsNoVenue() public {
        vm.txGasPrice(500 * 1e9);
        uint256 amount = 200 ether;
        // A limit 0.002% of price from the pool's: 200 WETH needs more than that.
        (uint160 price,,,) = manager.getSlot0(hooklessKey.toId());
        uint160 limit = uint160(uint256(price) * 100_001 / 100_000);
        v3.set(MID, 0);
        v3.setShave(0);
        vm.expectEmit(address(vault));
        emit PathFilled(poolKey.toId(), address(swapRouter), AggregatorLib.Venue.V3, _v3Out(false, amount), 0);
        _swap(false, amount, limit);

        // Neither can: v3 has a ceiling on what it takes.
        v3.setMaxIn(amount - 1);
        vm.expectRevert(_hookRevert(abi.encodeWithSelector(AggregatorLib.NoBaselineVenue.selector)));
        _swap(false, amount, limit);
    }

    /// @dev Without a limit the hookless pool takes the whole input when v3 cannot.
    function test_limit_aV3PoolThatCannotFillLeavesTheHooklessPool() public {
        vm.txGasPrice(500 * 1e9);
        v3.setMaxIn(1 ether - 1);
        uint256 direct = _v4Out(false, 1 ether);
        vm.expectEmit(address(vault));
        emit PathFilled(poolKey.toId(), address(swapRouter), AggregatorLib.Venue.V4, 0, direct);
        assertEq(_received(_swap(false, 1 ether), false), direct);
    }

    //-----------------//
    // The gas bound   //
    //-----------------//

    /// @dev A swap sent with too little gas for the v4 quote's bound reverts instead of pricing the swap
    /// without the venue, so a gas estimate covers the quote; with enough gas it succeeds.
    function test_gas_aSwapWithLessThanTheQuoteMayUseReverts() public {
        vm.txGasPrice(500 * 1e9);
        (bool ok,) = address(swapRouter).call{gas: 250_000}(
            abi.encodeCall(
                swapRouter.swap, (poolKey, _params(false, 1 ether), PoolSwapTest.TestSettings(false, false), "")
            )
        );
        assertFalse(ok);
        (ok,) = address(swapRouter).call{gas: 3_000_000}(
            abi.encodeCall(
                swapRouter.swap, (poolKey, _params(false, 1 ether), PoolSwapTest.TestSettings(false, false), "")
            )
        );
        assertTrue(ok);
    }
}
