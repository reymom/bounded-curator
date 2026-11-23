// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

import {BlockReference} from "../src/BlockReference.sol";
import {MockMaker} from "./mocks/MockMaker.sol";
import {AggregatorSetup} from "./utils/AggregatorSetup.sol";

/// @notice A reading stored without a wake does not stand in for one. The swap path wakes the
/// makers whenever the block's reading was not taken after a wake of every maker, and the pool's
/// position trades only on a reading that was.
contract AggregatorPinTest is AggregatorSetup {
    uint256 internal constant FULL_MASK = (1 << MAKERS) - 1;

    function setUp() public {
        _deployAggregator();
        _seed(alice);
    }

    function _reading() internal view returns (BlockReference.BlockReading memory reading) {
        (, reading) = blockRef.stored();
    }

    /// @dev Anybody can store a reading with no wake behind it before the first swap of a block.
    function test_pin_aPlainReadFirst_theSwapStillWakesEveryMaker() public {
        _plainReadFirst();
        assertEq(_reading().wokenMask, 0);

        _swap(true, 1_800e6);

        assertEq(_swapsOf(1, MAKERS), MAKERS - 1, "a dust leg to each maker");
        assertEq(_reading().wokenMask, FULL_MASK, "the reading after the wake replaces it");
    }

    function test_pin_aRecentreFirst_theSwapStillWakesEveryMaker() public {
        vault.recenter();
        assertEq(_reading().wokenMask, 0);

        _swap(true, 1_800e6);

        assertEq(_swapsOf(1, MAKERS), MAKERS - 1, "a dust leg to each maker");
        assertEq(_reading().wokenMask, FULL_MASK);
    }

    /// @dev A maker called during the wake tries to read the reference and store a reading before
    /// the other makers were sold to. The block reference is locked for the whole wake.
    function test_pin_aMakerThatReadsDuringTheWake_storesNothing() public {
        // Maker 3 quotes worst and only ever gets a dust leg.
        makers[3].setReentry(address(blockRef), abi.encodeCall(blockRef.read, ()));

        _swap(true, 1_800e6);

        assertFalse(makers[3].reenterOk(), "the read inside the wake fails");
        assertEq(_reading().wokenMask, FULL_MASK, "the reading is the one after the wake");
    }

    /// @dev The pool pays the swapper more than the makers, so the position would trade, but the
    /// block's reading was not taken after a wake and the swap is too small to wake the makers.
    function test_pin_gateShutOnAReadingThatWasNotWoken() public {
        _setMid(MID - MID / 10_000);
        for (uint256 i; i < MAKERS; ++i) {
            uint256 half = (MID - MID / 10_000) * 90 / 100_000;
            makers[i].setPrices(MID - MID / 10_000 - half, MID - MID / 10_000 + half);
        }
        _plainReadFirst();
        uint160 price = _poolPrice();
        uint256 amountIn = MAKERS * DUST0 - 1;

        _swap(true, amountIn);

        assertEq(_poolPrice(), price, "the position did not trade");
        assertEq(makers[0].lastAmountIn(), amountIn, "the makers took all of it");
    }
}
