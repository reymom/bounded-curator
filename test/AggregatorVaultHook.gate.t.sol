// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SwapMath} from "@uniswap/v4-core/src/libraries/SwapMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AggregatorVaultHook} from "../src/AggregatorVaultHook.sol";
import {BlockReference} from "../src/BlockReference.sol";
import {AggregatorLib} from "../src/libraries/AggregatorLib.sol";
import {MockMaker} from "./mocks/MockMaker.sol";
import {AggregatorSetup} from "./utils/AggregatorSetup.sol";
import {VaultValue} from "./utils/VaultValue.sol";

/// @notice Random swaps of the aggregator vault's pool while the makers' prices and spreads move
/// and blocks pass. It measures the vault's value at each swap's reference mid, before and after.
contract SwapHandler is Test {
    using StateLibrary for IPoolManager;

    uint256 internal constant MID = 1800e6;

    AggregatorVaultHook public immutable vault;
    BlockReference public immutable blockRef;
    IPoolManager public immutable manager;
    PoolSwapTest public immutable swapRouter;
    PoolKey public key;
    MockMaker[] public makers;

    uint256 public swaps;
    uint256 public curveSwaps;
    uint256 public refused;
    uint256 public valueViolations;
    uint256 public gateViolations;

    constructor(
        AggregatorVaultHook vault_,
        BlockReference blockRef_,
        IPoolManager manager_,
        PoolSwapTest swapRouter_,
        MockMaker[] memory makers_
    ) {
        (vault, blockRef, manager, swapRouter, makers) = (vault_, blockRef_, manager_, swapRouter_, makers_);
        key = vault_.poolKey();
        IERC20(Currency.unwrap(key.currency0)).approve(address(swapRouter_), type(uint256).max);
        IERC20(Currency.unwrap(key.currency1)).approve(address(swapRouter_), type(uint256).max);
    }

    /// @dev The makers move to a mid within 3% of the starting one, each with its own half spread
    /// of up to 9 bps. The reference's tolerance is on mids, so they all still count.
    function moveMakers(uint256 midSeed, uint256 spreadSeed) external {
        uint256 mid = MID * (9_700 + midSeed % 601) / 10_000;
        for (uint256 i; i < makers.length; ++i) {
            uint256 half = mid * (uint256(keccak256(abi.encode(spreadSeed, i))) % 91) / 100_000;
            makers[i].setPrices(mid - half, mid + half);
        }
    }

    function roll() external {
        vm.roll(block.number + 1);
    }

    function swap(bool zeroForOne, uint256 amountSeed) external {
        uint256 amountIn = zeroForOne ? bound(amountSeed, 1e6, 50_000e6) : bound(amountSeed, 1e15, 30 ether);
        (uint256 before0, uint256 before1) = VaultValue.assets(manager, vault);
        (uint160 priceBefore,,,) = manager.getSlot0(key.toId());

        SwapParams memory params = SwapParams(
            zeroForOne, -int256(amountIn), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        );
        try swapRouter.swap(key, params, PoolSwapTest.TestSettings(false, false), "") {}
        catch {
            ++refused;
            return;
        }
        ++swaps;

        (, BlockReference.BlockReading memory reading) = blockRef.stored();
        (uint256 after0, uint256 after1) = VaultValue.assets(manager, vault);
        // Two units of currency0 for the rounding of the position's two amounts.
        if (VaultValue.at(after0, after1, reading.mid) + 2 < VaultValue.at(before0, before1, reading.mid)) {
            ++valueViolations;
        }

        (uint160 priceAfter,,,) = manager.getSlot0(key.toId());
        if (priceAfter == priceBefore) return;
        ++curveSwaps;
        // The pool traded: it started on the side of the mid the swap moves it towards.
        bool lawful = zeroForOne
            ? priceAfter < priceBefore && priceBefore <= reading.sqrtPriceX96
            : priceAfter > priceBefore && priceBefore >= reading.sqrtPriceX96;
        if (!lawful) ++gateViolations;
    }
}

/// @notice The rule for the pool's own liquidity and the split between it and the makers.
contract AggregatorGateTest is AggregatorSetup {
    using StateLibrary for IPoolManager;

    SwapHandler handler;

    function setUp() public {
        _deployAggregator();
        _seed(alice);

        MockMaker[] memory list = new MockMaker[](MAKERS);
        for (uint256 i; i < MAKERS; ++i) {
            list[i] = makers[i];
        }
        handler = new SwapHandler(vault, blockRef, manager, swapRouter, list);
        token0.transfer(address(handler), 1e30);
        token1.transfer(address(handler), 1e30);
        targetContract(address(handler));
    }

    //----------//
    // Helpers  //
    //----------//

    /// @dev Every maker quotes around `mid` with a half spread of `tenths` tenths of a basis point,
    /// maker i one tenth wider than maker i - 1, and the block's reading is taken there, so the
    /// swap that follows sells no dust.
    function _setQuotes(uint256 mid, uint256 tenths) internal {
        for (uint256 i; i < makers.length; ++i) {
            uint256 half = mid * (tenths + i) / 100_000;
            makers[i].setPrices(mid - half, mid + half);
        }
        _readFirst();
    }

    function _mid() internal view returns (BlockReference.BlockReading memory reading) {
        (, reading) = blockRef.stored();
    }

    function _value(uint256 mid) internal view returns (uint256) {
        (uint256 amount0, uint256 amount1) = VaultValue.assets(manager, vault);
        return VaultValue.at(amount0, amount1, mid);
    }

    //-----------//
    // The gate  //
    //-----------//

    /// @dev The reference is 10 bps above the pool, in the reference's terms: its pool price is
    /// below the pool's. A swap that sells currency0 would lower the pool's price towards and
    /// through the mid, so the position does not trade, although the makers are wide enough for
    /// the pool to pay the swapper more.
    function test_gate_shut_sellingCurrency0_theWholeSwapGoesToTheMaker() public {
        _setQuotes(MID + MID / 1_000, 80);
        uint256 amountIn = 1_800e6;
        uint160 price = _poolPrice();

        BalanceDelta delta = _swap(true, amountIn);

        assertLt(_mid().sqrtPriceX96, price, "the pool is above the mid");
        assertEq(_poolPrice(), price, "the position did not trade");
        assertEq(delta.amount1(), int256(_net(amountIn * 1e18 / makers[0].ask())));
        assertEq(makers[0].lastAmountIn(), amountIn);
    }

    function test_gate_shut_sellingCurrency1_theWholeSwapGoesToTheMaker() public {
        _setQuotes(MID - MID / 1_000, 80);
        uint256 amountIn = 1 ether;
        uint160 price = _poolPrice();

        BalanceDelta delta = _swap(false, amountIn);

        assertGt(_mid().sqrtPriceX96, price, "the pool is below the mid");
        assertEq(_poolPrice(), price, "the position did not trade");
        assertEq(delta.amount0(), int256(_net(amountIn * makers[0].bid() / 1e18)));
        assertEq(makers[0].lastAmountIn(), amountIn);
    }

    /// @dev The gate is open, and the maker pays more than the pool would: the pool is not used.
    function test_gate_open_theMakerPaysMore_theWholeSwapGoesToTheMaker() public {
        _setQuotes(MID - MID / 1_000, 2);
        uint160 price = _poolPrice();

        _swap(true, 1_800e6);

        assertGt(_mid().sqrtPriceX96, price, "the pool is below the mid");
        assertEq(_poolPrice(), price);
        assertEq(makers[0].lastAmountIn(), 1_800e6);
    }

    /// @dev The gate is open and the makers are 9 bps wide. The position trades down to the price
    /// at which, after the pool's fee, it pays what the maker pays, and the maker takes the rest.
    function test_gate_open_thePoolPaysMoreAtFirst_theSwapIsSplit() public {
        _setQuotes(MID - MID / 10_000, 90);
        uint256 amountIn = 1_800e6;
        uint160 price = _poolPrice();
        uint256 value = _value(MID - MID / 10_000);

        BalanceDelta delta = _swap(true, amountIn);

        uint160 priceAfter = _poolPrice();
        assertLt(priceAfter, price, "the position traded");
        assertLe(price, _mid().sqrtPriceX96, "from the mid's far side");
        uint256 toMaker = makers[0].lastAmountIn();
        assertGt(toMaker, 0);
        assertLt(toMaker, amountIn);
        assertEq(delta.amount0(), -int256(amountIn));

        // At the price the pool stopped at, one more unit pays what the swapper gets of the maker's price, within a
        // hundredth of a basis point. The pool price is currency1 per currency0.
        uint256 poolPays = FullMath.mulDiv(
            FullMath.mulDiv(uint256(priceAfter), priceAfter, 1 << 96), 1e18 * (1e6 - uint256(FEE)), 1e6 << 96
        );
        uint256 makerPays = _net(1e36 / makers[0].ask());
        assertApproxEqRel(poolPays, makerPays, 1e12);

        assertGe(_value(_mid().mid), value, "the vault's value at the mid");
    }

    /// @dev No maker quotes the size. With the gate open the pool takes the swap.
    function test_gate_open_noMakerQuotesTheSize_thePoolTakesTheSwap() public {
        _setQuotes(MID + MID / 10_000, 2);
        for (uint256 i; i < MAKERS; ++i) {
            makers[i].setSizeLimit(1 ether);
        }
        uint160 price = _poolPrice();

        BalanceDelta delta = _swap(false, 2 ether);

        assertGt(_poolPrice(), price);
        assertEq(delta.amount1(), -int256(2 ether));
        assertEq(_swapsOf(0, MAKERS), 0);
    }

    /// @dev The gate is open and no maker fills what the position cannot take. The position takes
    /// what its range holds; the rest would go to the PoolManager's own swap, which walks the price
    /// through empty ticks to the swapper's limit. The fresh path reverts instead, and Uniswap v3
    /// fills the whole input.
    function test_gate_open_whatNeitherTheMakersNorTheRangeFill_uniswapV3Fills() public {
        _setQuotes(MID + MID / 10_000, 2);
        for (uint256 i; i < MAKERS; ++i) {
            makers[i].setMode(MockMaker.Mode.SwapReverts);
        }
        uint160 price = _poolPrice();

        BalanceDelta delta = _swap(false, 1_000_000 ether);
        assertEq(_received(delta, false), _v3Out(false, 1_000_000 ether));
        assertEq(_poolPrice(), price);
    }

    /// @dev A price at or past the range's edge and an open gate: a swap of one wei that no maker
    /// fills used to walk the pool's price to the tick bound for nothing.
    function test_gate_open_priceBeyondTheRange_aTinySwapCannotPushItToTheBound() public {
        _setQuotes(MID + MID / 10_000, 2);
        int24 upper = _refTick(MID) + HALF_WIDTH;
        uint160 beyond = TickMath.getSqrtPriceAtTick(upper + 50);
        _setPoolPrice(beyond);

        BalanceDelta delta = _swap(false, 1);
        assertEq(_received(delta, false), _v3Out(false, 1));
        assertEq(_poolPrice(), beyond);
    }

    /// @dev With the gate shut the pool is not a fallback: Uniswap v3 fills.
    function test_gate_shut_noMakerQuotesTheSize_uniswapV3Fills() public {
        _setQuotes(MID - MID / 10_000, 2);
        for (uint256 i; i < MAKERS; ++i) {
            makers[i].setSizeLimit(1 ether);
        }
        uint160 price = _poolPrice();
        BalanceDelta delta = _swap(false, 2 ether);
        assertEq(_received(delta, false), _v3Out(false, 2 ether));
        assertEq(_poolPrice(), price);
    }

    /// @dev Whatever the reference, the spread, the direction and the size: the position trades
    /// only from the far side of the mid, away from it, and the vault's value at the mid does not
    /// fall.
    function testFuzz_gate_thePositionTradesOnlyAwayFromTheMid(
        uint256 midSeed,
        uint256 tenths,
        bool zeroForOne,
        uint256 amountSeed
    ) public {
        uint256 mid = MID * (9_800 + midSeed % 401) / 10_000;
        _setQuotes(mid, bound(tenths, 0, 95));
        uint256 amountIn = zeroForOne ? bound(amountSeed, 1e6, 50_000e6) : bound(amountSeed, 1e15, 30 ether);

        uint160 price = _poolPrice();
        (uint256 before0, uint256 before1) = VaultValue.assets(manager, vault);
        BalanceDelta delta = _swap(zeroForOne, amountIn);
        BlockReference.BlockReading memory reading = _mid();
        uint160 priceAfter = _poolPrice();

        bool open = zeroForOne ? price <= reading.sqrtPriceX96 : price >= reading.sqrtPriceX96;
        if (!open) {
            assertEq(priceAfter, price, "shut: the position did not trade");
            assertEq(makers[0].lastAmountIn(), amountIn, "shut: all to the maker");
            uint256 quoted = zeroForOne ? amountIn * 1e18 / makers[0].ask() : amountIn * makers[0].bid() / 1e18;
            assertEq(uint256(int256(zeroForOne ? delta.amount1() : delta.amount0())), _net(quoted), "shut: the quote");
        } else if (zeroForOne) {
            assertLe(priceAfter, price, "open: only away from the mid");
        } else {
            assertGe(priceAfter, price, "open: only away from the mid");
        }
        (uint256 after0, uint256 after1) = VaultValue.assets(manager, vault);
        assertGe(VaultValue.at(after0, after1, reading.mid) + 2, VaultValue.at(before0, before1, reading.mid), "value");
    }

    //------------//
    // The split  //
    //------------//

    /// @dev Against every split of the swap in fortieths between the pool and the best maker,
    /// priced with the pool's own swap arithmetic and the maker's price less the depositors' share: none pays the swapper more than the split the
    /// hook chose, within a part in a billion and the rounding of the input.
    function testFuzz_split_noFortiethSplitPaysMore(uint256 tenths, bool zeroForOne, uint256 amountSeed) public {
        // The mid a tenth of a basis point to the side that opens the gate.
        uint256 mid = zeroForOne ? MID - MID / 100_000 : MID + MID / 100_000;
        _setQuotes(mid, bound(tenths, 0, 95));
        uint256 amountIn = zeroForOne ? bound(amountSeed, 1e6, 50_000e6) : bound(amountSeed, 1e15, 30 ether);

        uint160 price = _poolPrice();
        uint128 liquidity = vault.positionLiquidity();
        uint160 edge = TickMath.getSqrtPriceAtTick(zeroForOne ? vault.tickLower() : vault.tickUpper());
        uint256 best;
        for (uint256 k; k <= 40; ++k) {
            uint256 toPool = amountIn * k / 40;
            (, uint256 poolIn, uint256 poolOut, uint256 feeAmount) =
                SwapMath.computeSwapStep(price, edge, liquidity, -int256(toPool), FEE);
            // Past the end of the range the pool has nothing: the maker takes what it left.
            uint256 toMaker = amountIn - poolIn - feeAmount;
            uint256 out =
                poolOut + _net(zeroForOne ? toMaker * 1e18 / makers[0].ask() : toMaker * makers[0].bid() / 1e18);
            if (out > best) best = out;
        }

        BalanceDelta delta = _swap(zeroForOne, amountIn);
        uint256 got = uint256(int256(zeroForOne ? delta.amount1() : delta.amount0()));
        // The pool rounds its input up to a whole unit: two units of the input, at the maker's price.
        uint256 rounding = zeroForOne ? 2e18 / makers[0].ask() : 2;
        assertGe(got + got / 1e9 + rounding + 1, best);
    }

    //----------------//
    // The invariant  //
    //----------------//

    /// @dev The handler's swaps reach both the makers and the position.
    function test_handler_reachesTheMakersAndThePosition() public {
        for (uint256 seed; seed < 200 && handler.curveSwaps() == 0; ++seed) {
            handler.moveMakers(300, seed);
            handler.roll();
            handler.swap(seed % 2 == 0, 1_000e6 + seed);
        }
        assertGt(handler.swaps(), handler.curveSwaps());
        assertGt(handler.curveSwaps(), 0);
        assertEq(handler.valueViolations() + handler.gateViolations(), 0);
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_noSwapLowersTheVaultsValueAtTheReferenceMid() public view {
        assertEq(handler.valueViolations(), 0, "value at the mid fell");
        assertEq(handler.gateViolations(), 0, "the position traded towards the mid");
    }
}

/// @notice The size floor of the economic gate: below `minNotionalUnits` x 1e15 wei the makers are never
/// tried, at any gas price; from it up, the gate is the gas test alone.
contract AggregatorSizeFloorTest is AggregatorSetup {
    uint256 constant UNITS = 1_000;
    uint256 constant FLOOR = UNITS * 1e15;

    function setUp() public {
        _deployAggregator();
        _seed(alice);
    }

    function _aggregation() internal view override returns (AggregatorVaultHook.Aggregation memory a) {
        a = super._aggregation();
        a.minNotionalUnits = UNITS;
    }

    function _next() internal {
        vm.roll(block.number + 1);
        _readFirst();
    }

    function test_floor_theViewsGiveItBackInWei() public view {
        (address pool, uint256 edgeBps, uint256 premiumGas, uint256 reserve, uint256 minNotional) =
            AggregatorLib.unpackV3(vault.v3Config());
        assertEq(pool, address(v3));
        assertEq(edgeBps, EDGE_BPS);
        assertEq(premiumGas, PREMIUM_GAS);
        assertEq(reserve, SWAP_GAS_RESERVE);
        assertEq(minNotional, FLOOR);
    }

    function test_floor_packV3_roundTripsAndRefusesMoreThan32Bits() public {
        uint256 word = AggregatorLib.packV3(address(v3), 4, 1_300_000, 3_400_000, type(uint32).max);
        (address pool, uint256 edge, uint256 premium, uint256 reserve, uint256 floor) = AggregatorLib.unpackV3(word);
        assertEq(pool, address(v3));
        assertEq(edge, 4);
        assertEq(premium, 1_300_000);
        assertEq(reserve, 3_400_000);
        assertEq(floor, uint256(type(uint32).max) * 1e15);
        vm.expectRevert(AggregatorLib.AmountTooLarge.selector);
        this.pack(uint256(type(uint32).max) + 1);
    }

    function pack(uint256 units) external view returns (uint256) {
        return AggregatorLib.packV3(address(v3), 4, 1_300_000, 3_400_000, units);
    }

    /// @dev At gas price zero only the floor decides: one wei below it no maker is called, at it they are.
    function test_floor_belowItTheMakersAreNeverTried_atGasPriceZero() public {
        vm.txGasPrice(0);
        _readFirst();
        BalanceDelta delta = _swap(false, FLOOR - 1);
        assertEq(_swapsOf(0, MAKERS), 0, "one wei below: not tried");
        assertEq(_received(delta, false), _v3Out(false, FLOOR - 1), "Uniswap v3 fills");
        _next();
        _swap(false, FLOOR);
        assertEq(_swapsOf(0, MAKERS), 1, "at the floor: tried");
    }

    /// @dev Currency0 in is valued at what v3 pays for it in currency1, as the gas test values it.
    function test_floor_currency0IsValuedAtTheV3Quote() public {
        vm.txGasPrice(0);
        uint256 in0 = FLOOR * v3.mid() * 10_000 / (10_000 - V3_FEE_BPS) / 1e18 + 1;
        while (_v3Out(true, in0) >= FLOOR) --in0;
        _readFirst();
        _swap(true, in0);
        assertEq(_swapsOf(0, MAKERS), 0, "currency0: below, not tried");
        _next();
        _swap(true, in0 + 2);
        assertEq(_swapsOf(0, MAKERS), 1, "currency0: at the floor, tried");
    }

    /// @dev Above the floor the gas test still applies: at 1 gwei the swap must also be worth 3.25 WETH.
    function test_floor_aboveItTheGasTestStillDecides() public {
        vm.txGasPrice(1e9);
        uint256 threshold = PREMIUM_GAS * 1e9 * 10_000 / EDGE_BPS;
        assertGt(threshold, FLOOR);
        _readFirst();
        _swap(false, threshold - 1);
        assertEq(_swapsOf(0, MAKERS), 0, "above the floor, below the gas threshold: not tried");
        _next();
        _swap(false, threshold);
        assertEq(_swapsOf(0, MAKERS), 1, "at the gas threshold: tried");
    }
}
