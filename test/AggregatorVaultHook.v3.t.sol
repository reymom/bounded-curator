// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {BlockReference} from "../src/BlockReference.sol";
import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {AggregatorLib} from "../src/libraries/AggregatorLib.sol";
import {MockMaker} from "./mocks/MockMaker.sol";
import {AggregatorSetup} from "./utils/AggregatorSetup.sol";

/// @notice Vault 2.1's Uniswap v3 side on a local PoolManager with a mock v3 pool and mock makers:
/// the economic gate, the gas reserve, the events, the price limit, the callback, and the claim
/// that the swapper never gets less than the v3 quote.
contract AggregatorV3PathTest is AggregatorSetup {
    using StateLibrary for IPoolManager;

    event PathFilled(
        PoolId indexed poolId, address indexed sender, AggregatorLib.Venue venue, uint256 v3Quote, uint256 v4Quote
    );

    uint256 constant GWEI = 1e9;

    function setUp() public {
        _deployAggregator();
        _seed(alice);
    }

    /// @dev Reports whether `data` contains the 4 bytes `selector`, wherever the hook's revert wrapper put it.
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

    function _params(bool zeroForOne, uint256 amountIn) internal pure returns (SwapParams memory) {
        return SwapParams(
            zeroForOne, -int256(amountIn), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        );
    }

    /// @dev Every maker quotes around `mid` with a half spread of `tenths` tenths of a basis point,
    /// maker i one tenth wider than maker i - 1, and the block's reading is taken there.
    function _quotesAround(uint256 mid, uint256 tenths) internal {
        for (uint256 i; i < makers.length; ++i) {
            uint256 half = mid * (tenths + i) / 100_000;
            makers[i].setPrices(mid - half, mid + half);
        }
        _readFirst();
    }

    function _swapWithGas(bool zeroForOne, uint256 amountIn, uint256 gasLimit)
        internal
        returns (bool ok, bytes memory ret)
    {
        (ok, ret) = address(swapRouter).call{gas: gasLimit}(
            abi.encodeCall(
                swapRouter.swap, (poolKey, _params(zeroForOne, amountIn), PoolSwapTest.TestSettings(false, false), "")
            )
        );
    }

    //---------//
    // Events  //
    //---------//

    function test_event_theFreshPathSaysSoWithTheQuote() public {
        _readFirst();
        uint256 q = _v3Out(true, 1_800e6);
        vm.expectEmit(address(vault));
        emit PathFilled(poolKey.toId(), address(swapRouter), AggregatorLib.Venue.Makers, q, 0);
        _swap(true, 1_800e6);
    }

    function test_event_uniswapV3SaysSoWithTheQuote() public {
        v3.set(MID, 0);
        v3.setShave(0);
        uint256 q = _v3Out(false, 1 ether);
        // The makers' bid is below the mock's mid.
        _readFirst();
        vm.expectEmit(address(vault));
        emit PathFilled(poolKey.toId(), address(swapRouter), AggregatorLib.Venue.V3, q, 0);
        BalanceDelta delta = _swap(false, 1 ether);
        assertEq(_received(delta, false), q);
    }

    //----------------------//
    // The economic gate    //
    //----------------------//

    /// @dev A high gas price and a small swap: no maker is called, the reference is not read and
    /// Uniswap v3 fills. At gas price zero the same swap wakes the makers.
    function test_gate_aSmallSwapAtAHighGasPriceTouchesNoMaker() public {
        vm.txGasPrice(50 * GWEI);
        uint160 price = _poolPrice();
        BalanceDelta delta = _swap(false, 0.5 ether);
        assertEq(_received(delta, false), _v3Out(false, 0.5 ether));
        assertEq(_swapsOf(0, MAKERS), 0, "no maker was called");
        (bool stored,) = blockRef.stored();
        assertFalse(stored, "the reference was not read");
        assertEq(_poolPrice(), price);

        vm.txGasPrice(0);
        vm.roll(block.number + 1);
        delta = _swap(false, 0.5 ether);
        assertGt(_swapsOf(0, MAKERS), 0, "at gas price zero the makers are tried");
        assertGt(_received(delta, false), _v3Out(false, 0.5 ether));
    }

    /// @dev `notional * edgeBps / 10_000 >= premiumGas * gasprice`, with the input's value in WETH
    /// (currency1 here): the input itself when it is currency1, the v3 quote when it is currency0.
    function test_gate_theThresholdIsExact() public {
        vm.txGasPrice(GWEI);
        uint256 threshold = PREMIUM_GAS * GWEI * 10_000 / EDGE_BPS;

        _readFirst();
        _swap(false, threshold - 1);
        assertEq(_swapsOf(0, MAKERS), 0, "just below: not tried");
        vm.roll(block.number + 1);
        _readFirst();
        _swap(false, threshold);
        assertEq(_swapsOf(0, MAKERS), 1, "at the threshold: tried");

        // Currency0 in: valued at what v3 pays in currency1.
        vm.roll(block.number + 1);
        _readFirst();
        uint256 in0 = threshold * v3.mid() * 10_000 / (10_000 - V3_FEE_BPS) / 1e18 + 1;
        // One unit less than the input whose quote is the threshold.
        while (_v3Out(true, in0) >= threshold) --in0;
        _swap(true, in0);
        assertEq(_swapsOf(0, MAKERS), 0, "currency0: below, not tried");
        vm.roll(block.number + 1);
        _readFirst();
        _swap(true, in0 + 2);
        assertEq(_swapsOf(0, MAKERS), 1, "currency0: at the threshold, tried");
    }

    //---------------------//
    // The gas reserve     //
    //---------------------//

    /// @dev With the gate saying try, a gas limit that leaves less than the reserve reverts with
    /// `GasReserveNotMet`; with the gate saying no, the reserve does not apply and a swap with far
    /// less gas fills through v3.
    function test_gasReserve_appliesOnlyWhenTheFreshPathIsTried() public {
        // Gate says try (gas price zero): 1.2M is below the reserve.
        (bool ok, bytes memory ret) = _swapWithGas(false, 1 ether, 1_200_000);
        assertFalse(ok);
        assertTrue(_has(ret, AggregatorLib.GasReserveNotMet.selector), "the reserve is the reason");

        // Gate says no: the same gas limit is enough for the v3 path.
        vm.txGasPrice(500 * GWEI);
        (ok,) = _swapWithGas(false, 1 ether, 1_200_000);
        assertTrue(ok, "no reserve when the fresh path is not tried");
    }

    /// @dev The reserve is exact: the lowest limit at which the check passes is the reserve plus what
    /// ran before it, and one unit below it the swap reverts with the error.
    function test_gasReserve_theCheckIsOnGasLeft() public {
        uint256 lo = 100_000;
        uint256 hi = 20_000_000;
        uint256 snap = vm.snapshotState();
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            vm.revertToState(snap);
            (bool ok, bytes memory ret) = _swapWithGas(false, 1 ether, mid);
            if (ok || !_has(ret, AggregatorLib.GasReserveNotMet.selector)) hi = mid;
            else lo = mid;
        }
        // The check passed at `hi` with at least the reserve left, and `lo` failed it.
        assertGe(hi, SWAP_GAS_RESERVE);
        assertLt(hi, SWAP_GAS_RESERVE + 1_000_000, "what ran before the check is small");
    }

    //---------------------//
    // The Uniswap v3 leg  //
    //---------------------//

    function test_v3Leg_aPoolThatCannotTakeTheWholeInputRevertsTheSwap() public {
        v3.setMaxIn(1 ether - 1);
        vm.expectRevert(
            _hookRevert(
                abi.encodeWithSelector(AggregatorLib.V3CannotFill.selector, uint256(1 ether - 1), uint256(1 ether))
            )
        );
        _swap(false, 1 ether);
    }

    function test_v3Leg_theSwappersLimitIsTheLimitOnUniswapV3() public {
        vm.txGasPrice(500 * GWEI);
        uint160 limit = vault.referenceSqrtPriceX96(MID + MID / 100);
        _swap(false, 1 ether, limit);
        assertEq(v3.lastLimit(), limit, "a tighter limit than the bounds is passed on");

        _swap(false, 1 ether, TickMath.MAX_SQRT_PRICE - 1);
        assertEq(v3.lastLimit(), TickMath.MAX_SQRT_PRICE - 1);
        _swap(true, 1_800e6, TickMath.MIN_SQRT_PRICE + 1);
        assertEq(v3.lastLimit(), TickMath.MIN_SQRT_PRICE + 1);
    }

    /// @dev The v3 leg moves nothing of the vault's: pool price, liquidity, idle and token balances.
    function test_v3Leg_theVaultsPositionAndBalancesDoNotMove() public {
        vm.txGasPrice(500 * GWEI);
        (uint256 idle0, uint256 idle1) = vault.idleBalances();
        uint256 held0 = token0.balanceOf(address(vault));
        uint256 held1 = token1.balanceOf(address(vault));
        uint160 price = _poolPrice();
        uint128 liquidity = vault.positionLiquidity();
        _swap(true, 1_800e6);
        _swap(false, 1 ether);
        (uint256 idle0After, uint256 idle1After) = vault.idleBalances();
        assertEq(idle0After, idle0);
        assertEq(idle1After, idle1);
        assertEq(token0.balanceOf(address(vault)), held0);
        assertEq(token1.balanceOf(address(vault)), held1);
        assertEq(_poolPrice(), price);
        assertEq(vault.positionLiquidity(), liquidity);
        assertEq(manager.getLiquidity(poolKey.toId()), liquidity);
    }

    //----------------//
    // The callback   //
    //----------------//

    function test_callback_onlyTheV3PoolInsideItsSwap() public {
        bytes memory data =
            abi.encodeWithSignature("uniswapV3SwapCallback(int256,int256,bytes)", int256(1), int256(-1), "");
        (bool ok, bytes memory ret) = address(vault).call(data);
        assertFalse(ok);
        assertEq(bytes4(ret), CuratedVaultHook.OnlySelf.selector, "anyone else");

        vm.prank(address(v3));
        (ok, ret) = address(vault).call(data);
        assertFalse(ok);
        assertEq(bytes4(ret), AggregatorLib.UnauthorizedV3Callback.selector, "the pool, outside a swap");

        vm.prank(address(v3));
        (ok, ret) = address(vault).call(abi.encodeWithSelector(AggregatorLib.freshFill.selector));
        assertFalse(ok);
        assertEq(bytes4(ret), CuratedVaultHook.OnlySelf.selector, "the pool may call nothing else");
    }

    //-----------------------------------//
    // The fresh path against the quote  //
    //-----------------------------------//

    /// @dev The position's output is predicted exactly. Uniswap v3's price is moved a unit at a time to the
    /// edge where the fresh path stops beating it: there the swapper's output is the prediction, to the unit.
    function test_exact_theCurvesPredictedOutputIsWhatThePoolPays() public {
        _quotesAround(MID - MID / 10_000, 90);
        uint256 amountIn = 1_800e6;
        v3.set(MID, 0);
        uint256 base = _v3Out(true, amountIn);
        uint256 snap = vm.snapshotState();

        // The most that can be shaved off v3's payout while the fresh path still wins: the smallest shave
        // at which it does.
        uint256 lo;
        uint256 hi = base;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            vm.revertToState(snap);
            v3.setShave(mid);
            uint160 before_ = _poolPrice();
            _swap(true, amountIn);
            if (_poolPrice() != before_) hi = mid;
            else lo = mid;
        }
        // At `hi` the fresh path won, the position traded; at `lo` it did not.
        vm.revertToState(snap);
        v3.setShave(hi);
        uint160 price = _poolPrice();
        BalanceDelta delta = _swap(true, amountIn);
        assertLt(_poolPrice(), price, "the position traded: the fresh path won");
        uint256 got = _received(delta, true);
        uint256 quote = base - hi;
        // The prediction was greater than the quote by one and no more than that was needed: the swapper's output is
        // that prediction. It may be above it by the units the prediction gives up, none.
        assertGt(got, quote);
        assertLe(got - quote, 1, "the output is the prediction: one above the quote at the edge");
        vm.revertToState(snap);
        v3.setShave(lo);
        _swap(true, amountIn);
        assertEq(_poolPrice(), price, "one unit more of v3's payout and the position does not trade");
    }

    /// @dev Whatever the spread, the size, the direction and v3's price: the swapper never gets less than
    /// v3 pays for the same input at the same state, and when the fresh path fills it gets more.
    function testFuzz_neverLessThanTheV3Quote(
        uint256 v3FeeBps,
        uint256 tenths,
        bool zeroForOne,
        uint256 amountSeed,
        bool woken
    ) public {
        v3.set(MID, bound(v3FeeBps, 0, 80));
        uint256 amountIn = zeroForOne ? bound(amountSeed, 1e6, 50_000e6) : bound(amountSeed, 1e15, 30 ether);
        for (uint256 i; i < makers.length; ++i) {
            uint256 half = MID * (bound(tenths, 0, 95) + i) / 100_000;
            makers[i].setPrices(MID - half, MID + half);
        }
        if (woken) _readFirst();
        uint256 q = _v3Out(zeroForOne, amountIn);
        uint256 dustBalances = token0.balanceOf(address(makers[0])) + token1.balanceOf(address(makers[0]));

        vm.recordLogs();
        BalanceDelta delta = _swap(zeroForOne, amountIn);
        uint256 got = _received(delta, zeroForOne);
        assertGe(got, q, "never less than the v3 quote");
        if (got == q) {
            // Filled by v3: the makers were not paid anything that stayed.
            assertEq(token0.balanceOf(address(makers[0])) + token1.balanceOf(address(makers[0])), dustBalances);
        }
    }
}
