// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

import {AggregatorVaultHook} from "../src/AggregatorVaultHook.sol";
import {BlockReference} from "../src/BlockReference.sol";
import {MockMaker} from "./mocks/MockMaker.sol";
import {AggregatorSetup} from "./utils/AggregatorSetup.sol";

/// @notice The four router-facing views of Uniswap's URC-4, each called with `staticcall`.
contract AggregatorViewsTest is AggregatorSetup {
    function setUp() public {
        _deployAggregator();
        _seed(alice);
    }

    function _quote(PoolKey memory key, bool zeroForOne, int256 amountSpecified) internal view returns (uint256) {
        (bool ok, bytes memory result) = address(vault)
            .staticcall(abi.encodeCall(AggregatorVaultHook.getIndicativeQuote, (key, zeroForOne, amountSpecified, "")));
        assertTrue(ok, "staticcall");
        return abi.decode(result, (uint256));
    }

    function _isLive() internal view returns (bool) {
        (bool ok, bytes memory result) = address(vault).staticcall(abi.encodeCall(AggregatorVaultHook.isLive, ()));
        assertTrue(ok, "staticcall");
        return abi.decode(result, (bool));
    }

    //---------//
    // isLive  //
    //---------//

    function test_isLive_needsAReadingWithinThreeHundredBlocks() public {
        assertFalse(_isLive(), "no reading yet");
        _readFirst();
        assertTrue(_isLive());

        vm.roll(block.number + 300);
        assertTrue(_isLive(), "300 blocks old");
        vm.roll(block.number + 1);
        assertFalse(_isLive(), "301 blocks old");
    }

    function test_isLive_needsLiquidityInRange() public {
        vm.pauseGasMetering();
        _deployAggregator();
        vm.resumeGasMetering();
        _readFirst();
        assertFalse(_isLive());
        _seed(alice);
        assertTrue(_isLive());
    }

    //---------------------//
    // getIndicativeQuote  //
    //---------------------//

    /// @dev The estimate is the best maker's bid, or its ask for the other token, in the last stored
    /// reading, less the depositors' share. The swap pays the best maker's price less the share.
    function test_getIndicativeQuote_isTheBestMakersPriceLessTheShare_theSwapPaysIt() public {
        _readFirst();
        (uint256 bestBid, uint256 bestAsk) = blockRef.lastBook();

        uint256 quoted = _quote(poolKey, false, -1 ether);
        assertApproxEqAbs(quoted, _net(1 ether * bestBid / 1e18), 2);
        BalanceDelta delta = _swap(false, 1 ether);
        assertApproxEqAbs(uint256(int256(delta.amount0())), quoted, 2);

        quoted = _quote(poolKey, true, -1_800e6);
        assertApproxEqRel(quoted, _net(1_800e6 * 1e18 / bestAsk), 1e9);
        delta = _swap(true, 1_800e6);
        assertApproxEqRel(uint256(int256(delta.amount1())), quoted, 1e9);
    }

    /// @dev The makers are 8 bps wide and the pool is on the wrong side of the mid for the position
    /// to trade: the swap goes to the best maker at its bid. The estimate is no more than that.
    function test_getIndicativeQuote_isNotAboveWhatTheBestMakerPays() public {
        uint256 mid = MID - MID / 1_000;
        for (uint256 i; i < MAKERS; ++i) {
            uint256 half = mid * (80 + i) / 100_000;
            makers[i].setPrices(mid - half, mid + half);
        }
        _readFirst();

        uint256 quotedSelling1 = _quote(poolKey, false, -1 ether);
        BalanceDelta delta = _swap(false, 1 ether);
        assertLe(quotedSelling1, uint256(int256(delta.amount0())) * 10_001 / 10_000);
        assertApproxEqRel(quotedSelling1, uint256(int256(delta.amount0())), 1e12);

        // The other way, with the pool above the mid on this side.
        vm.roll(block.number + 1);
        mid = MID + MID / 1_000;
        for (uint256 i; i < MAKERS; ++i) {
            uint256 half = mid * (80 + i) / 100_000;
            makers[i].setPrices(mid - half, mid + half);
        }
        _readFirst();
        uint256 quotedSelling0 = _quote(poolKey, true, -1_800e6);
        delta = _swap(true, 1_800e6);
        assertLe(quotedSelling0, uint256(int256(delta.amount1())) * 10_001 / 10_000);
    }

    /// @dev An amount the negation of which does not fit is one no pool holds: zero, not a panic.
    function test_getIndicativeQuote_theMostNegativeAmountIsZero() public {
        _readFirst();
        assertEq(_quote(poolKey, false, type(int256).min), 0);
    }

    /// @dev A block later nothing has read the reference: the estimate still stands on the last reading.
    function test_getIndicativeQuote_usesAnEarlierBlocksReading_untilItIsTooOld() public {
        _readFirst();
        uint256 quoted = _quote(poolKey, false, -1 ether);
        vm.roll(block.number + 1);
        assertEq(_quote(poolKey, false, -1 ether), quoted);
        vm.roll(block.number + 300);
        assertEq(_quote(poolKey, false, -1 ether), 0);
    }

    /// @dev With no liquidity in range no share is taken, and the estimate is the best bid.
    function test_getIndicativeQuote_noLiquidityInRange_isTheBestBid() public {
        vm.pauseGasMetering();
        _deployAggregator();
        vm.resumeGasMetering();
        _readFirst();
        (uint256 bestBid,) = blockRef.lastBook();
        assertApproxEqAbs(_quote(poolKey, false, -1 ether), 1 ether * bestBid / 1e18, 2);
    }

    function test_getIndicativeQuote_isZeroForWhatTheHookDoesNotFill() public {
        assertEq(_quote(poolKey, false, -1 ether), 0, "no reading");
        _readFirst();
        assertEq(_quote(poolKey, false, 1 ether), 0, "a swap that names its output");
        assertEq(_quote(poolKey, false, 0), 0);
        assertEq(_quote(hooklessKey, false, -1 ether), 0, "another pool");
        assertEq(_quote(poolKey, false, type(int256).min + 1), 0, "an amount no pool holds");
    }

    //------------------------//
    // maxGas and swapToPrice //
    //------------------------//

    function test_maxGas_coversTheQuote() public {
        _readFirst();
        uint256 gasBefore = gasleft();
        vault.getIndicativeQuote(poolKey, false, -1 ether, "");
        uint256 used = gasBefore - gasleft();
        assertLt(used, vault.maxGas());
        assertEq(vault.maxGas(), 72_000);
    }

    function test_swapToPrice_isNotSupported() public view {
        (uint256 amountIn, uint256 amountOut) = vault.swapToPrice(poolKey, true, -1 ether, 1 << 96, "");
        assertEq(amountIn + amountOut, 0);
    }
}
