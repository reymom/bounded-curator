// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {AggregatorVaultHook} from "../src/AggregatorVaultHook.sol";
import {BlockReference} from "../src/BlockReference.sol";
import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {RecenteringVaultHook} from "../src/RecenteringVaultHook.sol";
import {AggregatorLib} from "../src/libraries/AggregatorLib.sol";
import {MockMaker} from "./mocks/MockMaker.sol";
import {MockV3Pool} from "./mocks/MockV3Pool.sol";
import {AggregatorSetup} from "./utils/AggregatorSetup.sol";
import {VaultValue} from "./utils/VaultValue.sol";

/// @notice The first swap of a block and its dust legs, the one reading every caller of a block
/// shares, and what a maker, a swapper or a stranger can try against a swap.
contract AggregatorAttacksTest is AggregatorSetup {
    using StateLibrary for IPoolManager;

    event ReadingStored(
        uint256 indexed blockNumber, address indexed caller, uint256 mid, uint256 venuesUsed, uint256 wokenMask
    );

    function setUp() public {
        _deployAggregator();
        _seed(alice);
    }

    //----------//
    // Helpers  //
    //----------//

    function _quotesOf() internal view returns (uint256 total) {
        for (uint256 i; i < MAKERS; ++i) {
            total += makers[i].quotes();
        }
    }

    /// @dev What maker `i` pays for `amountIn` of currency1.
    function _bidOf(uint256 i, uint256 amountIn) internal view returns (uint256) {
        return amountIn * makers[i].bid() / 1e18;
    }

    /// @dev Maker 0, the best quote, misbehaves in `mode` on a sale of 1 "WETH". Its leg is undone,
    /// maker 1 fills the whole size for no less than its own quote, and the swapper receives that.
    function _assertSkipped(MockMaker.Mode mode) internal returns (uint256 gasUsed) {
        _readFirst();
        makers[0].setMode(mode);
        uint256 maker0Token0 = token0.balanceOf(address(makers[0]));
        uint256 maker0Token1 = token1.balanceOf(address(makers[0]));
        uint256 elsewhere = token0.balanceOf(address(0xdead));
        uint256 managerToken0 = token0.balanceOf(address(manager));
        uint256 managerToken1 = token1.balanceOf(address(manager));

        uint256 gasBefore = gasleft();
        BalanceDelta delta = _swap(false, 1 ether);
        gasUsed = gasBefore - gasleft();

        assertEq(token0.balanceOf(address(makers[0])), maker0Token0, "the leg is undone");
        assertEq(token1.balanceOf(address(makers[0])), maker0Token1, "the leg is undone");
        assertEq(token0.balanceOf(address(0xdead)), elsewhere);
        assertEq(makers[0].swaps(), 0);
        assertEq(makers[1].swaps(), 1, "the next venue fills");
        assertEq(makers[1].lastMinAmountOut(), _bidOf(1, 1 ether), "for no less than its own quote");
        assertEq(delta.amount0(), int256(_net(_bidOf(1, 1 ether))));
        assertEq(delta.amount1(), -int256(1 ether));
        uint256 share = _bidOf(1, 1 ether) - _net(_bidOf(1, 1 ether));
        assertEq(token0.balanceOf(address(manager)), managerToken0 + share, "only the depositors' share stays");
        assertEq(token1.balanceOf(address(manager)), managerToken1);
    }

    //-----------//
    // The wake  //
    //-----------//

    function test_wake_theFirstSwapOfABlockSellsDustToEveryMakerAndStoresTheReading() public {
        uint256 amountIn = 1_800e6;
        uint256 main = amountIn - MAKERS * DUST0;
        uint256 expected = main * 1e18 / makers[0].ask();
        for (uint256 i; i < MAKERS; ++i) {
            expected += DUST0 * 1e18 / makers[i].ask();
        }
        uint160 price = _poolPrice();

        vm.expectEmit(true, true, false, false, address(blockRef));
        emit ReadingStored(block.number, address(vault), 0, 0, 0);
        BalanceDelta delta = _swap(true, amountIn);

        for (uint256 i = 1; i < MAKERS; ++i) {
            assertEq(makers[i].swaps(), 1, "one dust leg each");
            assertEq(makers[i].lastAmountIn(), DUST0);
        }
        assertEq(makers[0].swaps(), 2, "its dust leg and the swap");
        assertEq(makers[0].lastAmountIn(), main);
        assertEq(delta.amount0(), -int256(amountIn), "the dust is the swap's own input");
        assertEq(delta.amount1(), int256(_net(expected)), "and what it bought is the swapper's");
        assertEq(_poolPrice(), price);
        (bool ok, BlockReference.BlockReading memory reading) = blockRef.stored();
        assertTrue(ok);
        assertEq(reading.venuesUsed, MAKERS);
    }

    function test_wake_laterSwapsOfTheBlockSellNoDustAndAskEveryMaker() public {
        _swap(true, 1_800e6);
        uint256 quotes = _quotesOf();

        BalanceDelta delta = _swap(false, 1 ether);

        assertEq(_swapsOf(1, MAKERS), MAKERS - 1, "no dust");
        assertEq(makers[0].swaps(), 3);
        assertEq(delta.amount0(), int256(_net(_bidOf(0, 1 ether))));
        assertEq(_quotesOf(), quotes + MAKERS, "every maker, once each");
    }

    function test_wake_aNewBlockWakesAgain() public {
        _swap(true, 1_800e6);
        vm.roll(block.number + 1);
        _swap(true, 1_800e6);
        assertEq(_swapsOf(1, MAKERS), 2 * (MAKERS - 1));
    }

    /// @dev A maker that does not fill its dust leg is skipped. It still quotes, so the reference
    /// still counts it.
    function test_wake_aMakerThatFailsItsDustLegIsSkipped() public {
        makers[3].setMode(MockMaker.Mode.SwapReverts);
        BalanceDelta delta = _swap(true, 1_800e6);

        assertEq(makers[3].swaps(), 0);
        assertEq(makers[0].lastAmountIn(), 1_800e6 - 3 * DUST0, "only the dust that was sold is spent");
        assertEq(delta.amount0(), -int256(1_800e6));
        (bool ok,) = blockRef.stored();
        assertTrue(ok);
    }

    function test_wake_aSwapSmallerThanTheDustSellsNone() public {
        uint256 amountIn = MAKERS * DUST0 - 1;
        BalanceDelta delta = _swap(true, amountIn);

        assertEq(_swapsOf(1, MAKERS), 0);
        assertEq(makers[0].lastAmountIn(), amountIn);
        assertEq(delta.amount1(), int256(_net(amountIn * 1e18 / makers[0].ask())));
    }

    function test_wake_noReadingAfterTheDust_theDustIsUndoneAndUniswapV3Fills() public {
        // Three makers stop quoting once they are asked: the dust is sold and no reference forms.
        for (uint256 i; i < 3; ++i) {
            makers[i].setSizeLimit(DUST0);
        }
        uint256 held = token0.balanceOf(address(makers[0]));
        uint160 price = _poolPrice();
        BalanceDelta delta = _swap(true, 1_800e6);
        assertEq(token0.balanceOf(address(makers[0])), held, "the dust sale was undone");
        assertEq(_swapsOf(0, MAKERS), 0);
        assertEq(_received(delta, true), _v3Out(true, 1_800e6), "Uniswap v3 paid for the whole input");
        assertEq(_poolPrice(), price);
        (bool ok,) = blockRef.stored();
        assertFalse(ok, "the reading formed in the undone call is gone");
    }

    //-----------------//
    // One price path  //
    //-----------------//

    /// @dev Somebody woke the makers and read the reference earlier in the block. The swap sells no
    /// dust and is judged on that reading, although the makers have moved since.
    function test_onePricePath_aWokenReadFirst_theSwapUsesThatReading() public {
        _readFirst();
        (, BlockReference.BlockReading memory first) = blockRef.stored();
        _setMid(MID + MID / 2_000);

        _swap(true, 1_800e6);

        assertEq(_swapsOf(0, MAKERS), 1, "no dust");
        (, BlockReference.BlockReading memory reading) = blockRef.stored();
        assertEq(reading.mid, first.mid);
    }

    /// @dev The recentre stores a reading with no wake behind it. The swap wakes the makers and its
    /// reading replaces that one; the recentre and the swap still share one block reference.
    function test_onePricePath_aRecentreFirst_theSwapsWokenReadingReplacesIt() public {
        vm.expectEmit(true, true, false, false, address(blockRef));
        emit ReadingStored(block.number, address(vault), 0, 0, 0);
        vault.recenter();

        vm.expectEmit(true, true, false, false, address(blockRef));
        emit ReadingStored(block.number, address(vault), 0, 0, 0);
        _swap(true, 1_800e6);
        assertEq(_swapsOf(1, MAKERS), MAKERS - 1, "a dust leg to each maker");
        (, BlockReference.BlockReading memory reading) = blockRef.stored();
        assertTrue(reading.woken);

        // A swap after it, and a recentre, use that reading: nothing is stored again.
        vm.recordLogs();
        _swap(true, 1_800e6);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].emitter != address(blockRef), "the block reference stored nothing more");
        }
    }

    function test_onePricePath_aSwapFirst_theRecentreUsesItsReading() public {
        _swap(true, 1_800e6);
        uint256 quotes = _quotesOf();
        vault.recenter();
        assertEq(_quotesOf(), quotes, "the makers are not read again");
    }

    //----------------------//
    // A maker misbehaves   //
    //----------------------//

    function test_maker_reverts_isSkipped() public {
        _assertSkipped(MockMaker.Mode.SwapReverts);
    }

    /// @dev A quote the maker does not honour: it pays 0.1% less than it quoted.
    function test_maker_paysLessThanItsQuote_isSkipped() public {
        _assertSkipped(MockMaker.Mode.UnderDeliver);
    }

    function test_maker_paysSomebodyElse_isSkipped() public {
        _assertSkipped(MockMaker.Mode.PayElsewhere);
    }

    /// @dev It pays the PoolManager and settles in its own name: the vault is credited nothing.
    function test_maker_settlesItsPaymentItself_isSkipped() public {
        _assertSkipped(MockMaker.Mode.SettleItself);
    }

    /// @dev It pays, then points the PoolManager's pending settlement at the input currency.
    function test_maker_syncsAnotherCurrency_isSkipped() public {
        _assertSkipped(MockMaker.Mode.SyncOther);
    }

    /// @dev It pays in full and also pays one unit into the vault's input balance, which would
    /// leave the vault with a balance open at the end of the swap.
    function test_maker_paysIntoTheVaultsInputBalance_isSkipped() public {
        _assertSkipped(MockMaker.Mode.PayIntoInput);
    }

    /// @dev It pays in full and takes one unit in its own name: both of the vault's checks pass, and
    /// the PoolManager would revert the whole unlock at its end.
    function test_maker_leavesADeltaOfItsOwn_isSkipped() public {
        _assertSkipped(MockMaker.Mode.LeaveDelta);
    }

    /// @dev The same in a dust leg of the wake: the leg is undone, the other makers are sold to,
    /// and the reading is not woken.
    function test_maker_leavesADeltaInADustLeg_isSkipped() public {
        makers[3].setMode(MockMaker.Mode.LeaveDelta);
        BalanceDelta delta = _swap(true, 1_800e6);

        assertEq(makers[3].swaps(), 0, "its leg is undone");
        assertEq(makers[0].lastAmountIn(), 1_800e6 - 3 * DUST0);
        assertEq(delta.amount0(), -int256(1_800e6));
        (, BlockReference.BlockReading memory reading) = blockRef.stored();
        assertFalse(reading.woken);
        assertEq(reading.wokenMask, 7);
    }

    /// @dev A quote the maker is asked for while the PoolManager is unlocked takes one unit in its
    /// own name: that quote is dropped, and the next venue fills.
    function test_maker_aQuoteThatLeavesADelta_isDropped() public {
        _readFirst();
        _swap(false, 1 ether);
        makers[0].setMode(MockMaker.Mode.QuoteLeavesDelta);
        uint256 swaps0 = makers[0].swaps();

        BalanceDelta delta = _swap(false, 1 ether);

        assertEq(makers[0].swaps(), swaps0, "not asked to fill");
        assertEq(makers[1].lastAmountIn(), 1 ether);
        assertEq(delta.amount0(), int256(_net(_bidOf(1, 1 ether))));
    }

    function test_maker_burnsGas_costsOneLegAndIsSkipped() public {
        assertLt(_assertSkipped(MockMaker.Mode.BurnGas), LEG_GAS + 1_200_000);
    }

    /// @dev What a swap costs when the best maker misbehaves in `mode` in its leg, and `size` bytes
    /// of revert data if it reverts with them.
    function _gasWithBestMaker(MockMaker.Mode mode, uint256 size) internal returns (uint256 gasUsed) {
        vm.roll(block.number + 1);
        _readFirst();
        makers[0].setMode(mode);
        makers[0].setBombSize(size);
        uint256 gasBefore = gasleft();
        _swap(false, 1 ether);
        gasUsed = gasBefore - gasleft();
        makers[0].setMode(MockMaker.Mode.Honest);
    }

    /// @dev A maker that reverts with as much data as its own gas can pay for costs the swap what
    /// a maker that burns its gas does: the leg's gas, and no more. The vault's calls to the maker
    /// do not copy what comes back past that.
    function test_maker_aRevertBombCostsNoMoreThanABurnedLeg() public {
        uint256 burned = _gasWithBestMaker(MockMaker.Mode.BurnGas, 0);
        assertLt(_gasWithBestMaker(MockMaker.Mode.RevertBomb, 0x10000), burned + 50_000);
        assertLt(_gasWithBestMaker(MockMaker.Mode.RevertBomb, 0x70000), burned + 50_000);
        assertLt(_gasWithBestMaker(MockMaker.Mode.RevertBomb, 0x100000), burned + 50_000);
    }

    /// @dev The same in a dust leg of the wake.
    function test_wake_aRevertBombInADustLegCostsNoMoreThanABurnedLeg() public {
        makers[3].setMode(MockMaker.Mode.BurnGas);
        uint256 before = gasleft();
        _swap(true, 1_800e6);
        uint256 burned = before - gasleft();

        vm.roll(block.number + 1);
        makers[3].setMode(MockMaker.Mode.RevertBomb);
        makers[3].setBombSize(0x70000);
        before = gasleft();
        _swap(true, 1_800e6);
        assertLt(before - gasleft(), burned + 50_000);
    }

    function test_maker_revertsWithOversizedData_isSkipped() public {
        _assertSkipped(MockMaker.Mode.RevertBomb);
    }

    /// @dev During its leg a maker tries to deposit, withdraw, recentre, add liquidity and swap this
    /// pool. Each call fails; the leg, which is otherwise honest, fills.
    function test_maker_reenters_everyCallFails() public {
        bytes[5] memory attempts = [
            abi.encodeCall(vault.deposit, (1e6, type(uint256).max, type(uint256).max, address(this))),
            abi.encodeCall(vault.withdraw, (1, 0, 0, address(this))),
            abi.encodeCall(vault.recenter, ()),
            abi.encodeWithSelector(
                AggregatorLib.leg.selector, manager, address(makers[0]), currency1, currency0, 1 ether, 0
            ),
            abi.encodeCall(vault.beforeSwap, (address(this), poolKey, SwapParams(false, -1 ether, 0), ""))
        ];
        bytes4[5] memory errors = [
            CuratedVaultHook.Reentrancy.selector,
            CuratedVaultHook.Reentrancy.selector,
            CuratedVaultHook.Reentrancy.selector,
            CuratedVaultHook.OnlySelf.selector,
            bytes4(keccak256("NotPoolManager()"))
        ];
        for (uint256 i; i < attempts.length; ++i) {
            vm.roll(block.number + 1);
            _readFirst();
            makers[0].setReentry(address(vault), attempts[i]);
            _swap(false, 1 ether);
            assertFalse(makers[0].reenterOk());
            assertEq(bytes4(makers[0].reenterResult()), errors[i]);
            assertEq(makers[0].swaps(), 1, "the leg fills");
        }

        // A swap of this pool straight at the PoolManager, which is unlocked: the vault's lock.
        vm.roll(block.number + 1);
        _readFirst();
        makers[0].setReentry(
            address(manager),
            abi.encodeCall(manager.swap, (poolKey, SwapParams(false, -1 ether, TickMath.MAX_SQRT_PRICE - 1), ""))
        );
        _swap(false, 1 ether);
        assertFalse(makers[0].reenterOk());
        assertEq(makers[0].reenterResult(), _hookRevert(abi.encodeWithSelector(CuratedVaultHook.Reentrancy.selector)));
    }

    //--------------------------//
    // No maker fills its part  //
    //--------------------------//

    /// @dev The makers are below the pool, in the reference's terms, so a sale of currency1 would
    /// move the pool towards the mid: the gate is shut and the pool is not a fallback. Uniswap v3
    /// fills the swap.
    function test_noFill_gateShut_uniswapV3Fills() public {
        _setMid(MID - MID / 1_000);
        _readFirst();
        for (uint256 i; i < MAKERS; ++i) {
            makers[i].setMode(MockMaker.Mode.SwapReverts);
        }
        uint160 price = _poolPrice();
        BalanceDelta delta = _swap(false, 1 ether);
        assertEq(_received(delta, false), _v3Out(false, 1 ether));
        assertEq(_poolPrice(), price);
    }

    /// @dev The position takes what pays the swapper more than the makers. The rest is the makers'
    /// and is not left to the pool, so with every maker asked failing the fresh path reverts, gate
    /// open or not, and the whole swap goes to Uniswap v3 with the position untouched.
    function test_noFill_gateOpen_whatThePositionDoesNotTakeGoesToUniswapV3() public {
        _setMid(MID + MID / 10_000);
        _readFirst();
        for (uint256 i; i < MAKERS; ++i) {
            makers[i].setMode(MockMaker.Mode.SwapReverts);
        }
        uint160 price = _poolPrice();
        BalanceDelta delta = _swap(false, 1 ether);
        assertEq(_received(delta, false), _v3Out(false, 1 ether));
        assertEq(_poolPrice(), price);
    }

    /// @dev Anybody can ask for a quote of a size they choose, once, before the swap. The makers
    /// the swap is offered to are the ones that quote its own size and direction, not the ones that
    /// quoted the probe's.
    function test_quotes_aProbeOfAnotherSizeDoesNotChooseTheMakersOfALaterSwap() public {
        _setMid(MID - MID / 1_000);
        _readFirst();
        for (uint256 i; i < 3; ++i) {
            makers[i].setSizeLimit(1 ether);
        }
        vm.prank(makeAddr("probe"));
        blockRef.readWithQuote(address(token1), 0.5 ether);

        BalanceDelta delta = _swap(false, 5 ether);

        assertEq(makers[3].lastAmountIn(), 5 ether, "the one maker that quotes the size fills it");
        assertEq(delta.amount1(), -int256(5 ether));
    }

    /// @dev The three best quotes are tried first. When none of them fills, the other makers
    /// that quoted the size are tried.
    function test_noFill_theFourthMakerFillsWhenTheThreeBestFail() public {
        _setMid(MID - MID / 1_000);
        _readFirst();
        for (uint256 i; i < 3; ++i) {
            makers[i].setMode(MockMaker.Mode.SwapReverts);
        }

        BalanceDelta delta = _swap(false, 1 ether);

        assertEq(makers[3].lastAmountIn(), 1 ether);
        assertEq(delta.amount0(), int256(_net(_bidOf(3, 1 ether))));
    }

    //-------------------//
    // The price limit   //
    //-------------------//

    /// @dev The swapper accepts the pool's price plus 5 bps at most. The makers are 20 bps worse:
    /// their part is not filled, and with the gate shut the swap goes to Uniswap v3 (whose mock
    /// takes any limit). Without the limit the makers fill.
    function test_priceLimit_aMakersPartOutsideTheLimitIsNotFilled() public {
        _setMid(MID - MID / 500);
        _readFirst();
        uint160 limit = vault.referenceSqrtPriceX96(MID - MID / 2_000);
        assertGt(limit, _poolPrice());

        _swap(false, 1 ether, limit);
        assertEq(_swapsOf(0, MAKERS), 0);
        assertEq(v3.swaps(), 1);

        _swap(false, 1 ether);
        assertEq(makers[0].swaps(), 1);
    }

    /// @dev The first swap of a block, a little above the dust for every maker, with a limit 5 bps
    /// from the mid. A maker that pays a hundredth of a percent of its quote for its dust leg
    /// takes the dust from the swapper: the leg is held to the limit like the rest of the swap.
    function test_priceLimit_aDustLegBelowTheLimitIsNotSold() public {
        makers[3].setMode(MockMaker.Mode.UnderDeliver);
        makers[3].setDeliverBps(1);
        uint256 amountIn = MAKERS * DUST1 + 0.0003 ether;
        uint160 limit = vault.referenceSqrtPriceX96(MID - MID / 2_000);

        BalanceDelta delta = _swap(false, amountIn, limit);

        assertEq(delta.amount1(), -int256(amountIn));
        assertGe(uint256(int256(delta.amount0())), amountIn * (MID - MID / 2_000) / 1e18, "no worse than the limit");
        assertEq(makers[3].swaps(), 0, "the leg that paid too little is not sold");
        assertEq(makers[0].lastAmountIn(), amountIn - 3 * DUST1, "only the dust that was sold is spent");
    }

    function test_priceLimit_aMakersPartInsideTheLimitFills() public {
        _readFirst();
        BalanceDelta delta = _swap(false, 1 ether, vault.referenceSqrtPriceX96(MID - MID / 2_000));
        assertEq(delta.amount0(), int256(_net(_bidOf(0, 1 ether))));
    }

    //--------------------//
    // The reading        //
    //--------------------//

    /// @dev One maker quotes 5% away. The reference drops it, the mid is the other three's, and the
    /// gate is where it was.
    function test_reading_oneLiarDoesNotMoveTheGate() public {
        makers[3].setPrices(MID + MID / 20, MID + MID / 19);
        uint160 price = _poolPrice();
        _swap(false, 1 ether);

        (, BlockReference.BlockReading memory reading) = blockRef.stored();
        assertEq(reading.venuesUsed, 3);
        assertApproxEqAbs(reading.mid, MID, 1);
        assertEq(_poolPrice(), price);
    }

    /// @dev Later in the block a kept maker quotes 20 bps above the block's mid, more than the
    /// reference's tolerance. Its answer is not a quote and the next maker fills.
    function test_reading_aQuoteAboveTheBlocksMidIsNotUsed() public {
        _swap(false, 1 ether);
        uint256 swaps = makers[0].swaps();
        makers[0].setPrices(MID + MID / 500, MID + MID / 400);

        BalanceDelta delta = _swap(false, 1 ether);

        assertEq(makers[0].swaps(), swaps);
        assertEq(delta.amount0(), int256(_net(_bidOf(1, 1 ether))));
    }

    //--------------//
    // A sandwich   //
    //--------------//

    /// @dev The makers are wide, so the pool trades. A front-run can only push the pool away from
    /// the mid, which the position is paid for; the back-run would move it towards the mid, so it
    /// goes to the makers and the pool's price stays where the front-run left it.
    function test_sandwich_theFrontRunPaysThePositionAndTheBackRunGoesToTheMakers() public {
        uint256 mid = MID - MID / 100_000;
        for (uint256 i; i < MAKERS; ++i) {
            makers[i].setPrices(mid - mid * 9 / 10_000, mid + mid * 9 / 10_000);
        }
        _readFirst();
        (uint256 before0, uint256 before1) = VaultValue.assets(manager, vault);

        // Front-run and victim, both selling currency0.
        uint160 price = _poolPrice();
        _swap(true, 5_000e6);
        uint160 pushed = _poolPrice();
        assertLt(pushed, price);
        _swap(true, 1_800e6);
        assertLe(_poolPrice(), pushed);
        pushed = _poolPrice();

        // Back-run: buys currency0 back.
        uint256 makerSwaps = _swapsOf(0, MAKERS);
        _swap(false, 3 ether);
        assertEq(_poolPrice(), pushed, "the position does not trade back");
        assertEq(_swapsOf(0, MAKERS), makerSwaps + 1);

        (, BlockReference.BlockReading memory reading) = blockRef.stored();
        (uint256 after0, uint256 after1) = VaultValue.assets(manager, vault);
        assertGt(VaultValue.at(after0, after1, reading.mid), VaultValue.at(before0, before1, reading.mid));
    }

    //-------------//
    // Liquidity   //
    //-------------//

    /// @dev Nobody but the vault adds liquidity, so nobody stands in range for one swap.
    function test_liquidity_onlyTheVaultAdds() public {
        ModifyLiquidityParams memory params =
            ModifyLiquidityParams(vault.tickLower(), vault.tickUpper(), 1e18, bytes32(0));
        vm.expectRevert();
        modifyLiquidityRouter.modifyLiquidity(poolKey, params, "");
    }

    //--------------//
    // Deployment   //
    //--------------//

    function test_deployment_refusesALegThatOutlastsTheReadFloor_aShareAboveTheCap_zeroDust() public {
        uint256 bound = uint256(int256(RECENTER_POOL_BOUND));
        _refused(
            AggregatorVaultHook.Aggregation(
                LP_SHARE_BPS,
                READ_GAS,
                DUST0,
                DUST1,
                bound,
                MAX_RECENTER_MOVE_BPS,
                address(v3),
                EDGE_BPS,
                PREMIUM_GAS,
                SWAP_GAS_RESERVE,
                MIN_NOTIONAL_UNITS,
                address(0),
                0,
                0
            )
        );
        _refused(
            AggregatorVaultHook.Aggregation(
                3,
                LEG_GAS,
                DUST0,
                DUST1,
                bound,
                MAX_RECENTER_MOVE_BPS,
                address(v3),
                EDGE_BPS,
                PREMIUM_GAS,
                SWAP_GAS_RESERVE,
                MIN_NOTIONAL_UNITS,
                address(0),
                0,
                0
            )
        );
        _refused(
            AggregatorVaultHook.Aggregation(
                LP_SHARE_BPS,
                0,
                DUST0,
                DUST1,
                bound,
                MAX_RECENTER_MOVE_BPS,
                address(v3),
                EDGE_BPS,
                PREMIUM_GAS,
                SWAP_GAS_RESERVE,
                MIN_NOTIONAL_UNITS,
                address(0),
                0,
                0
            )
        );
        _refused(
            AggregatorVaultHook.Aggregation(
                LP_SHARE_BPS,
                LEG_GAS,
                0,
                DUST1,
                bound,
                MAX_RECENTER_MOVE_BPS,
                address(v3),
                EDGE_BPS,
                PREMIUM_GAS,
                SWAP_GAS_RESERVE,
                MIN_NOTIONAL_UNITS,
                address(0),
                0,
                0
            )
        );
        _refused(
            AggregatorVaultHook.Aggregation(
                LP_SHARE_BPS,
                LEG_GAS,
                DUST0,
                0,
                bound,
                MAX_RECENTER_MOVE_BPS,
                address(v3),
                EDGE_BPS,
                PREMIUM_GAS,
                SWAP_GAS_RESERVE,
                MIN_NOTIONAL_UNITS,
                address(0),
                0,
                0
            )
        );
        _refused(
            AggregatorVaultHook.Aggregation(
                LP_SHARE_BPS,
                LEG_GAS,
                DUST0,
                DUST1,
                0,
                MAX_RECENTER_MOVE_BPS,
                address(v3),
                EDGE_BPS,
                PREMIUM_GAS,
                SWAP_GAS_RESERVE,
                MIN_NOTIONAL_UNITS,
                address(0),
                0,
                0
            )
        );
        _refused(
            AggregatorVaultHook.Aggregation(
                LP_SHARE_BPS,
                LEG_GAS,
                DUST0,
                DUST1,
                bound,
                0,
                address(v3),
                EDGE_BPS,
                PREMIUM_GAS,
                SWAP_GAS_RESERVE,
                MIN_NOTIONAL_UNITS,
                address(0),
                0,
                0
            )
        );
        // The Uniswap v3 side: no pool, a pool of other tokens or in another order, no edge, no
        // premium, and a reserve that does not cover the block reference's read.
        MockV3Pool swapped = new MockV3Pool(address(token1), address(token0), MID, 0);
        MockV3Pool other = new MockV3Pool(address(token0), makeAddr("other token"), MID, 0);
        _refused(
            AggregatorVaultHook.Aggregation(
                LP_SHARE_BPS,
                LEG_GAS,
                DUST0,
                DUST1,
                bound,
                MAX_RECENTER_MOVE_BPS,
                address(0),
                EDGE_BPS,
                PREMIUM_GAS,
                SWAP_GAS_RESERVE,
                MIN_NOTIONAL_UNITS,
                address(0),
                0,
                0
            )
        );
        _refused(
            AggregatorVaultHook.Aggregation(
                LP_SHARE_BPS,
                LEG_GAS,
                DUST0,
                DUST1,
                bound,
                MAX_RECENTER_MOVE_BPS,
                address(swapped),
                EDGE_BPS,
                PREMIUM_GAS,
                SWAP_GAS_RESERVE,
                MIN_NOTIONAL_UNITS,
                address(0),
                0,
                0
            )
        );
        _refused(
            AggregatorVaultHook.Aggregation(
                LP_SHARE_BPS,
                LEG_GAS,
                DUST0,
                DUST1,
                bound,
                MAX_RECENTER_MOVE_BPS,
                address(other),
                EDGE_BPS,
                PREMIUM_GAS,
                SWAP_GAS_RESERVE,
                MIN_NOTIONAL_UNITS,
                address(0),
                0,
                0
            )
        );
        _refused(
            AggregatorVaultHook.Aggregation(
                LP_SHARE_BPS,
                LEG_GAS,
                DUST0,
                DUST1,
                bound,
                MAX_RECENTER_MOVE_BPS,
                address(v3),
                0,
                PREMIUM_GAS,
                SWAP_GAS_RESERVE,
                MIN_NOTIONAL_UNITS,
                address(0),
                0,
                0
            )
        );
        _refused(
            AggregatorVaultHook.Aggregation(
                LP_SHARE_BPS,
                LEG_GAS,
                DUST0,
                DUST1,
                bound,
                MAX_RECENTER_MOVE_BPS,
                address(v3),
                EDGE_BPS,
                0,
                SWAP_GAS_RESERVE,
                MIN_NOTIONAL_UNITS,
                address(0),
                0,
                0
            )
        );
        _refused(
            AggregatorVaultHook.Aggregation(
                LP_SHARE_BPS,
                LEG_GAS,
                DUST0,
                DUST1,
                bound,
                MAX_RECENTER_MOVE_BPS,
                address(v3),
                EDGE_BPS,
                PREMIUM_GAS,
                READ_GAS,
                MIN_NOTIONAL_UNITS,
                address(0),
                0,
                0
            )
        );
    }

    function _refused(AggregatorVaultHook.Aggregation memory a) internal {
        CuratedVaultHook.Params memory params = _params(blockRef, currency0, currency1);
        // Mining a salt costs more gas than a test is given for five of them.
        vm.pauseGasMetering();
        (, bytes32 salt) = _find(FLAGS, abi.encode(params, RECENTER_HALF_WIDTH, RECENTER_MIN_DRIFT, a));
        vm.resumeGasMetering();
        vm.expectRevert(AggregatorVaultHook.InvalidAggregation.selector);
        new AggregatorVaultHook{salt: salt}(params, RECENTER_HALF_WIDTH, RECENTER_MIN_DRIFT, a);
    }
}
