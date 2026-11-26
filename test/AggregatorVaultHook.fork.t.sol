// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AggregatorVaultHook} from "../src/AggregatorVaultHook.sol";
import {BlockReference} from "../src/BlockReference.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {AggregatorLib} from "../src/libraries/AggregatorLib.sol";
import {ReferencePrice} from "../src/libraries/ReferencePrice.sol";
import {MockV3Pool} from "./mocks/MockV3Pool.sol";
import {AggregatorSetup} from "./utils/AggregatorSetup.sol";
import {TitanFixture} from "./utils/TitanFixture.sol";
import {VaultValue} from "./utils/VaultValue.sol";

/// @notice The aggregator vault on a mainnet fork, on Titan's state for block 26431093: the five
/// router venues of the other fork tests behind the reference, a block reference over it and a new
/// USDC/WETH pool for the vault on the mainnet PoolManager. Swaps go through the PoolManager's
/// swap and the hook's `beforeSwap`, and the makers are the mainnet contracts.
/// @dev Needs an archive RPC until Foundry has cached the pinned block; see the README. The gas
/// figures are of the call to the test swap router, measured inside one test transaction.
contract AggregatorVaultHookForkTest is TitanFixture, AggregatorSetup {
    using StateLibrary for IPoolManager;

    string constant FIXTURE = "test/fixtures/titan_26431093.json";
    address constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    /// @dev Above the read floor of this fork's block reference, which is 3,755,555.
    uint256 constant FORK_GAS_RESERVE = 4_500_000;
    /// @dev What the five venues give on this fixture: 1,816.9935 USDC per WETH.
    uint256 constant FIXTURE_MID = 1_816_993_500;
    bytes32 constant TRANSFER = keccak256("Transfer(address,address,uint256)");

    Fixture fixture;
    address[] venues;
    string[5] names = ["Stelaxis", "Goliath", "Bebop", "TaurusFi", "El Zorro"];

    function setUp() public {
        fixture = _loadFixture(FIXTURE);
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);

        venues.push(0x77047Af6CD8f7f84d96A020a2833d24916b75FDE); // Stelaxis
        venues.push(0x4367985A63063fc970b009c6E599e9225181f551); // Goliath
        venues.push(0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a); // Bebop
        venues.push(0x20861433D9119B866EEB398cb1ad46652A3cF953); // TaurusFi
        venues.push(0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3); // El Zorro
        propRef = new PropAmmReference(WETH, USDC, 1 ether, venues, PropAmmReference.Config(50, 3, 350_000));
        // Two quotes per venue at 350,000 gas each, the 64th a call keeps back, and room for the
        // reference's own work.
        blockRef = new BlockReference(
            propRef, uint256(5 * 2 * 350_000) * 64 / 63 + 200_000, 0.0005 ether, 1e6, IPoolManager(POOL_MANAGER)
        );

        // These tests are about the vault's own swap path, so Uniswap v3 is a mock that pays 20% under
        // the fixture's mid: the makers beat it. Against the real pool see `AggregatorVault21.fork.t.sol`.
        v3 = new MockV3Pool(USDC, WETH, FIXTURE_MID, V3_FEE_BPS);
        deal(USDC, address(v3), 1_000_000_000e6);
        deal(WETH, address(v3), 1_000_000 ether);

        manager = IPoolManager(POOL_MANAGER);
        currency0 = Currency.wrap(USDC);
        currency1 = Currency.wrap(WETH);
        (token0, token1) = (IERC20(USDC), IERC20(WETH));
        curator = vm.addr(curatorKey);
        vault = _deployAggregatorVault(_params(blockRef, currency0, currency1));
        (hook, poolKey) = (vault, vault.poolKey());
        int24 centre = _refTick(FIXTURE_MID);
        vault.initializePool(vault.referenceSqrtPriceX96(FIXTURE_MID), centre - HALF_WIDTH, centre + HALF_WIDTH);

        swapRouter = new PoolSwapTest(manager);
        deal(USDC, alice, 1_000_000e6);
        deal(WETH, alice, 1_000 ether);
        deal(USDC, address(this), 1_000_000e6);
        deal(WETH, address(this), 1_000 ether);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(vault), type(uint256).max);
        IERC20(WETH).approve(address(vault), type(uint256).max);
        vm.stopPrank();
        IERC20(USDC).approve(address(swapRouter), type(uint256).max);
        IERC20(WETH).approve(address(swapRouter), type(uint256).max);

        // About 181,700 USDC and 100 WETH, on Titan's state.
        _applyOverrides(fixture);
        _storeAnEarlierBlock();
        uint256 shares = _liquidityFor(181_700e6, 100 ether);
        vm.prank(alice);
        vault.deposit(shares, type(uint256).max, type(uint256).max, alice);
    }

    /// @dev A block reference that has served before holds an earlier block's reading, so storing
    /// this block's overwrites slots that are not zero: the steady state the gas
    /// figures measure.
    function _storeAnEarlierBlock() internal {
        uint256 earlier = block.number - 1;
        uint256 sqrtPriceX96 = vault.referenceSqrtPriceX96(FIXTURE_MID);
        vm.store(address(blockRef), bytes32(uint256(0)), bytes32(FIXTURE_MID));
        vm.store(address(blockRef), bytes32(uint256(1)), bytes32(earlier | sqrtPriceX96 << 48 | 5 << 208));
        vm.store(address(blockRef), bytes32(uint256(2)), bytes32(FIXTURE_MID - 1));
        vm.store(address(blockRef), bytes32(uint256(3)), bytes32(FIXTURE_MID + 1));
        (bool ok,) = blockRef.stored();
        assertFalse(ok, "an earlier block's reading is not served");
    }

    /// @dev 0.0005 WETH or 1 USDC to each maker, the size the wake probe sold.
    function _aggregation() internal view override returns (AggregatorVaultHook.Aggregation memory) {
        return AggregatorVaultHook.Aggregation({
            lpShareBps: LP_SHARE_BPS,
            legGas: LEG_GAS,
            dust0: 1e6,
            dust1: 0.0005 ether,
            recenterPoolBound: uint256(int256(RECENTER_POOL_BOUND)),
            maxRecenterMoveBps: MAX_RECENTER_MOVE_BPS,
            v3Pool: address(v3),
            edgeBps: EDGE_BPS,
            premiumGas: PREMIUM_GAS,
            swapGasReserve: FORK_GAS_RESERVE,
            minNotionalUnits: 0,
            ethPool: address(0),
            v4Fee: 0,
            v4TickSpacing: 0
        });
    }

    /// @dev How many times the PoolManager paid each venue `token` in the recorded logs: its legs
    /// that filled.
    function _legs(Vm.Log[] memory logs, address token) internal view returns (uint256[5] memory legs) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != token || logs[i].topics.length != 3 || logs[i].topics[0] != TRANSFER) continue;
            if (address(uint160(uint256(logs[i].topics[1]))) != POOL_MANAGER) continue;
            for (uint256 v; v < 5; ++v) {
                if (address(uint160(uint256(logs[i].topics[2]))) == venues[v]) ++legs[v];
            }
        }
    }

    /// @dev One swap, with its gas and the legs each venue filled logged.
    function _measured(string memory label, bool zeroForOne, uint256 amountIn)
        internal
        returns (BalanceDelta delta, uint256 gasUsed)
    {
        vm.recordLogs();
        uint256 gasBefore = gasleft();
        delta = _swap(zeroForOne, amountIn);
        gasUsed = gasBefore - gasleft();
        console2.log(label, gasUsed);
        uint256[5] memory legs = _legs(vm.getRecordedLogs(), zeroForOne ? USDC : WETH);
        for (uint256 v; v < 5; ++v) {
            console2.log("  legs filled by", names[v], legs[v]);
        }
    }

    function _valueAt(uint256 mid) internal view returns (uint256) {
        (uint256 amount0, uint256 amount1) = VaultValue.assets(manager, vault);
        return VaultValue.at(amount0, amount1, mid);
    }

    /// @dev The first swap of the block sells 0.03 WETH: a dust leg to each of the five makers, the
    /// reading formed after them, and the rest to the maker that quotes it best. The second and
    /// third swaps of the block use the stored reading and ask three makers.
    function test_fork_firstSwapOfTheBlockThenTwoOnTheStoredReading() public {
        uint256 valueBefore = _valueAt(FIXTURE_MID);
        uint160 price = _poolPrice();

        (BalanceDelta first, uint256 gasFirst) =
            _measured("first swap of the block, 0.03 WETH in, gas", false, 0.03 ether);
        (bool ok, BlockReference.BlockReading memory reading) = blockRef.stored();
        assertTrue(ok, "the reading formed inside the swap");
        assertTrue(reading.woken, "after a dust sale to each of the five makers");
        assertEq(reading.wokenMask, 31);
        assertGe(reading.venuesUsed, 3);
        console2.log("  reading mid", reading.mid);
        console2.log("  venues behind it", reading.venuesUsed);
        console2.log("  USDC out", uint256(int256(first.amount0())));
        assertEq(first.amount1(), -int256(0.03 ether));
        // Within 10 bps of the reading, the depositors' share included.
        assertApproxEqRel(uint256(int256(first.amount0())), 0.03 ether * reading.mid / 1e18, 1e15);
        assertEq(_poolPrice(), price, "the position did not trade");

        // The other way, on the stored reading.
        (BalanceDelta second,) = _measured("second swap, 54 USDC in, stored reading, gas", true, 54e6);
        console2.log("  WETH out", uint256(int256(second.amount1())));
        assertEq(second.amount0(), -int256(54e6));
        assertApproxEqRel(uint256(int256(second.amount1())), 54e6 * 1e18 / reading.mid, 1e15);

        (BalanceDelta third, uint256 gasThird) =
            _measured("third swap, 0.03 WETH in, stored reading, gas", false, 0.03 ether);
        console2.log("  USDC out", uint256(int256(third.amount0())));
        assertEq(third.amount1(), -int256(0.03 ether));
        assertLt(gasThird, gasFirst);

        assertEq(reading.mid, FIXTURE_MID, "the fixture's mid");

        // The router-facing views on this state.
        assertTrue(vault.isLive());
        uint256 gasBefore = gasleft();
        uint256 quoted = vault.getIndicativeQuote(poolKey, false, -0.03 ether, "");
        console2.log("getIndicativeQuote, 0.03 WETH in, gas", gasBefore - gasleft());
        console2.log("  USDC quoted", quoted);
        assertApproxEqRel(uint256(int256(third.amount0())), quoted, 1e14);
        assertGe(_valueAt(reading.mid), valueBefore);
        console2.log("  pool price moved", _poolPrice() != price);
    }

    /// @dev The pool's price is 3% from the reading, as swaps of the position can leave it. In the
    /// same block anyone recentres: the empty pool's price is set to the block's reading and the
    /// range is placed around it.
    function test_fork_recenter_resetsThePushedPoolToTheReading() public {
        _recenterAfterASaleTo(vault.referenceSqrtPriceX96(FIXTURE_MID * 97 / 100));
    }

    /// @dev The pool's price at the end of the price axis, as a swap that walked past the range
    /// would leave it. The recentre walks all the way back: its most expensive case.
    function test_fork_recenter_resetsFromTheEndOfThePriceAxis() public {
        _recenterAfterASaleTo(TickMath.MAX_SQRT_PRICE - 1);
    }

    function _recenterAfterASaleTo(uint160 limit) internal {
        _swap(false, 0.03 ether);
        _setPoolPrice(limit);
        assertEq(_poolPrice(), limit);
        (, BlockReference.BlockReading memory reading) = blockRef.stored();
        uint256 deviation = ReferencePrice.deviationBps(_poolPrice(), reading.sqrtPriceX96);
        if (deviation < 10_000) console2.log("pool's distance from the reading before the recentre, bps", deviation);
        assertGt(deviation, POOL_DEVIATION_CEILING_BPS);
        uint256 value = _valueAt(reading.mid);

        uint256 gasBefore = gasleft();
        vm.prank(bob);
        (int24 lower, int24 upper) = vault.recenter();
        console2.log("recentre on the stored reading, gas", gasBefore - gasleft());

        assertEq(_poolPrice(), reading.sqrtPriceX96);
        (int24 expectedLower, int24 expectedUpper) = vault.recenterRange(reading.sqrtPriceX96);
        assertEq(lower, expectedLower);
        assertEq(upper, expectedUpper);
        // A price set by hand leaves the vault's tokens as they were. At the end of the axis the
        // removal pays only one currency, so nothing can be placed: the walk back is what this measures.
        if (limit != TickMath.MAX_SQRT_PRICE - 1) {
            assertGt(vault.positionLiquidity(), 0);
            assertApproxEqAbs(_valueAt(reading.mid), value, 3);
        }

        // The next swap of the block trades on the same reading.
        BalanceDelta delta = _swap(true, 54e6);
        assertEq(delta.amount0(), -int256(54e6));
    }

    /// @dev A block later, without new overrides, the makers' quotes are stale: no reading forms, the
    /// fresh path reverts inside its own call, and Uniswap v3 fills the whole input.
    function test_fork_staleMakers_uniswapV3Fills() public {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 12);
        uint160 price = _poolPrice();
        BalanceDelta delta = _swap(false, 0.03 ether);
        assertEq(delta.amount1(), -int256(0.03 ether));
        assertEq(uint256(int256(delta.amount0())), _v3Out(false, 0.03 ether));
        assertEq(_poolPrice(), price);
        assertEq(_swapsOf(0, 0), 0);
    }
}
