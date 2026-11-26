// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";

import {Deploy} from "../script/Deploy.s.sol";
import {IPermit2, IUniversalRouter, Swap} from "../script/Swap.s.sol";
import {AggregatorVaultHook} from "../src/AggregatorVaultHook.sol";
import {BlockReference} from "../src/BlockReference.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {RecenteringVaultHook} from "../src/RecenteringVaultHook.sol";
import {TitanFixture} from "./utils/TitanFixture.sol";

interface IV4Quoter {
    struct QuoteExactSingleParams {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 exactAmount;
        bytes hookData;
    }

    function quoteExactInputSingle(QuoteExactSingleParams memory params)
        external
        returns (uint256 amountOut, uint256 gasEstimate);
}

/// @dev The deployment script with the run's recentre parameters: the half-width the range is placed
/// with differs from the initial one, so the first recentre is due whatever the market did since the
/// deployment. They are not in the process's environment, which the other fork tests share.
contract LiveDeploy is Deploy {
    function _envUint(string memory name, uint256 fallback_) internal view override returns (uint256) {
        bytes32 hash = keccak256(bytes(name));
        if (hash == keccak256("RECENTER_HALF_WIDTH")) return 300;
        if (hash == keccak256("RECENTER_MIN_DRIFT")) return 0;
        if (hash == keccak256("RECENTER_POOL_BOUND")) return 300;
        // The run's test swaps are of 0.001 WETH: no size floor.
        if (hash == keccak256("MIN_NOTIONAL_FINNEY")) return 0;
        return super._envUint(name, fallback_);
    }
}

/// @notice The first mainnet run of the aggregator vault, step by step, on a fork at the block Titan
/// built on the state of `titan_26478532.json`: the stack as `runAggregator` deploys it (with the
/// wallet's budget and the recentre parameters of the run), the deposit, the recentre on a woken
/// reading, and the test swap through the Universal Router. Gas of each step is logged.
/// The sequence is `script/aggregator_run.py`'s, in one transaction per step.
contract AggregatorLiveForkTest is TitanFixture {
    using StateLibrary for IPoolManager;

    string constant FIXTURE = "test/fixtures/titan_26478532.json";
    address constant WALLET = 0x8dB6f549d141271e8c328836863ED4f94C34Ce9F;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    IPoolManager constant MANAGER = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    IV4Quoter constant QUOTER = IV4Quoter(0x52F0E24D1c21C8A0cB1e5a5dD6198556BD9E1203);
    address constant LIVE_REFERENCE = 0x034e11d2edE32c789AD6BB6Bc325700f67AfD3cb;
    bytes32 constant TRANSFER = keccak256("Transfer(address,address,uint256)");
    bytes32 constant DONATE = keccak256("Donate(bytes32,address,uint256,uint256)");
    bytes32 constant POOL_SWAP = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");
    bytes32 constant READING_STORED = keccak256("ReadingStored(uint256,address,uint256,uint256,uint256)");

    /// @dev The wallet's balances on 23 Nov 2026 (the budget of the run).
    uint256 constant WALLET_USDC = 2_906_810;
    uint256 constant WALLET_WETH = 4_752_912_175_719_735;

    Fixture fixture;
    LiveDeploy script;
    Swap swapper;
    BlockReference blockRef;
    AggregatorVaultHook vault;
    address[] venues;

    function setUp() public {
        fixture = _loadFixture(vm.envOr("WAKE_FIXTURE", FIXTURE));
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);
        script = new LiveDeploy();
        swapper = new Swap();
        deal(USDC, WALLET, WALLET_USDC);
        deal(WETH, WALLET, WALLET_WETH);
        vm.deal(WALLET, 0.01 ether);
    }

    //----------//
    // Helpers  //
    //----------//

    function _deployOver(address priceRef) internal {
        (blockRef, vault) = script.deployAggregator(address(script), PropAmmReference(priceRef));
        venues = PropAmmReference(priceRef).venues();
    }

    /// @dev The reference `runAggregator` deploys by default.
    function _fiveVenueReference() internal returns (address) {
        return address(script.deployAggregatorReference());
    }

    /// @dev `aggregator_run.py deposit`: the most liquidity the budget pays for, 0.5% under.
    function _deposit(uint256 usdc, uint256 weth) internal returns (uint256 shares, uint256 gasUsed) {
        (uint160 price,,,) = MANAGER.getSlot0(vault.poolId());
        shares = uint256(
                LiquidityAmounts.getLiquidityForAmounts(
                    price,
                    TickMath.getSqrtPriceAtTick(vault.tickLower()),
                    TickMath.getSqrtPriceAtTick(vault.tickUpper()),
                    usdc,
                    weth
                )
            ) * 995 / 1000;
        vm.startPrank(WALLET);
        IERC20(USDC).approve(address(vault), type(uint256).max);
        IERC20(WETH).approve(address(vault), type(uint256).max);
        uint256 g = gasleft();
        (uint256 paid0, uint256 paid1) = vault.deposit(shares, usdc, weth, WALLET);
        gasUsed = g - gasleft();
        vm.stopPrank();
        console2.log("deposit gas", gasUsed);
        console2.log("  shares", shares);
        console2.log("  paid USDC (6 dec)", paid0);
        console2.log("  paid WETH (wei)", paid1);
    }

    function _setPoolTick(int24 tick) internal {
        bytes32 slot = keccak256(abi.encode(vault.poolId(), uint256(6)));
        uint256 word = uint256(vm.load(address(MANAGER), slot));
        word = (word >> 184 << 184) | uint256(uint24(tick)) << 160 | uint256(TickMath.getSqrtPriceAtTick(tick));
        vm.store(address(MANAGER), slot, bytes32(word));
    }

    function _wake() internal returns (uint256 gasUsed, uint256 mask, bool woken, uint256 used) {
        uint256 dust = blockRef.minWakeBase();
        vm.startPrank(WALLET);
        IERC20(WETH).approve(address(blockRef), type(uint256).max);
        uint256 g = gasleft();
        (bool ok, BlockReference.BlockReading memory r) = blockRef.wakeAndRead(venues, true, dust, dust * 1700e6 / 1e18);
        gasUsed = g - gasleft();
        vm.stopPrank();
        assertTrue(ok, "the reference formed after the wake");
        (mask, woken, used) = (r.wokenMask, r.woken, r.venuesUsed);
        console2.log("wakeAndRead gas", gasUsed);
        console2.log("  woken mask", mask);
        console2.log("  woken", woken);
        console2.log("  venues behind the reading", used);
        console2.log("  mid", r.mid);
    }

    function _recenter() internal returns (uint256 gasUsed) {
        (int24 lowerBefore, int24 upperBefore) = (vault.tickLower(), vault.tickUpper());
        vm.prank(WALLET);
        uint256 g = gasleft();
        (int24 lower, int24 upper) = vault.recenter();
        gasUsed = g - gasleft();
        console2.log("recenter gas", gasUsed);
        console2.log("  range before, lower", lowerBefore);
        console2.log("  range before, upper", upperBefore);
        console2.log("  range after, lower", lower);
        console2.log("  range after, upper", upper);
        (uint160 price, int24 tick,,) = MANAGER.getSlot0(vault.poolId());
        assertEq(price, _stored().sqrtPriceX96, "the pool is at the reading");
        assertEq(tick, TickMath.getTickAtSqrtPrice(price));
        assertGt(vault.positionLiquidity(), 0);
    }

    function _stored() internal view returns (BlockReference.BlockReading memory r) {
        (, r) = blockRef.stored();
    }

    struct SwapResult {
        uint256 gasUsed;
        uint256 out;
        uint256 curveOut;
        uint256 donation;
        uint256 legs;
    }

    /// @dev The Universal Router swap `aggregator_run.py swap` sends: WETH in, exact input, USDC out,
    /// with the floor the script takes from the vault's indicative quote.
    function _swap(uint256 wethIn, uint256 tolBps) internal returns (SwapResult memory s) {
        PoolKey memory key = vault.poolKey();
        uint256 quoted = vault.getIndicativeQuote(key, false, -int256(wethIn), "");
        uint256 minOut = quoted * (10_000 - tolBps) / 10_000;
        console2.log("  indicative quote (USDC, 6 dec)", quoted);
        (bytes memory commands, bytes[] memory inputs) = swapper.encode(key, false, uint128(wethIn), uint128(minOut));
        vm.startPrank(WALLET);
        IERC20(WETH).approve(swapper.PERMIT2(), type(uint256).max);
        IPermit2(swapper.PERMIT2())
            .approve(WETH, swapper.UNIVERSAL_ROUTER(), type(uint160).max, uint48(block.timestamp + 1 days));
        uint256 before = IERC20(USDC).balanceOf(WALLET);
        vm.recordLogs();
        uint256 g = gasleft();
        IUniversalRouter(swapper.UNIVERSAL_ROUTER()).execute(commands, inputs, block.timestamp + 600);
        s.gasUsed = g - gasleft();
        vm.stopPrank();
        s.out = IERC20(USDC).balanceOf(WALLET) - before;

        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(MANAGER) && logs[i].topics[0] == DONATE) {
                (s.donation,) = abi.decode(logs[i].data, (uint256, uint256));
            }
            if (logs[i].emitter == address(MANAGER) && logs[i].topics[0] == POOL_SWAP) {
                (int128 a0,) = abi.decode(logs[i].data, (int128, int128));
                s.curveOut = a0 > 0 ? uint256(uint128(a0)) : 0;
            }
            if (logs[i].emitter == USDC && logs[i].topics[0] == TRANSFER && logs[i].topics.length == 3) {
                (address from, address to) =
                    (address(uint160(uint256(logs[i].topics[1]))), address(uint160(uint256(logs[i].topics[2]))));
                if (to == address(MANAGER)) {
                    for (uint256 v; v < venues.length; ++v) {
                        if (from == venues[v]) {
                            ++s.legs;
                            console2.log("  maker paid the PoolManager (USDC)", abi.decode(logs[i].data, (uint256)));
                            console2.log("    by", from);
                        }
                    }
                }
            }
        }
        console2.log("swap gas", s.gasUsed);
        console2.log("  USDC out", s.out);
        console2.log("  curve part out", s.curveOut);
        console2.log("  LPs' donation (USDC)", s.donation);
        console2.log("  maker legs paid in", s.legs);
    }

    function _hooklessOut(uint256 wethIn) internal returns (uint256 ethUsdc, uint256 wethUsdc) {
        (ethUsdc,) = QUOTER.quoteExactInputSingle(
            IV4Quoter.QuoteExactSingleParams(
                PoolKey(Currency.wrap(address(0)), Currency.wrap(USDC), 500, 10, IHooks(address(0))),
                true,
                uint128(wethIn),
                ""
            )
        );
        (wethUsdc,) = QUOTER.quoteExactInputSingle(
            IV4Quoter.QuoteExactSingleParams(
                PoolKey(Currency.wrap(USDC), Currency.wrap(WETH), 500, 10, IHooks(address(0))),
                false,
                uint128(wethIn),
                ""
            )
        );
        console2.log("hookless 0.05% ETH/USDC pays", ethUsdc);
        console2.log("hookless 0.05% WETH/USDC pays", wethUsdc);
    }

    //-------//
    // Tests //
    //-------//

    /// @dev The stack over the live reference (nine venues), as `runAggregator` deploys it.
    function test_fork_stack_overTheLiveReference() public {
        _deployOver(LIVE_REFERENCE);
        assertEq(venues.length, 9);
        console2.log("minReadGas", blockRef.minReadGas());
        console2.log("minWakeBase", blockRef.minWakeBase());
        assertTrue(vault.initialized());
        assertEq(vault.recenterHalfWidth(), 300);
        assertEq(vault.tickUpper() - vault.tickLower(), 1200, "the initial range is 600 either side");
    }

    /// @dev Deposit with the pool inside the range, below it and above it.
    function test_fork_deposit_insideBelowAndAboveTheRange() public {
        _deployOver(LIVE_REFERENCE);
        uint256 snap = vm.snapshotState();

        console2.log("-- pool inside the range");
        (, int24 tick,,) = MANAGER.getSlot0(vault.poolId());
        assertTrue(tick >= vault.tickLower() && tick < vault.tickUpper());
        (uint256 shares, uint256 g) = _deposit(WALLET_USDC - 20_000, WALLET_WETH - 100e12);
        assertGt(shares, 1_000_000);
        console2.log("  USDC left in the wallet", IERC20(USDC).balanceOf(WALLET));
        console2.log("  WETH left in the wallet", IERC20(WETH).balanceOf(WALLET));
        assertLt(g, 450_000);
        vm.revertToState(snap);

        console2.log("-- pool below the range: only USDC is paid");
        _setPoolTick(vault.tickLower() - 500);
        _deposit(WALLET_USDC - 20_000, WALLET_WETH - 100e12);
        assertEq(IERC20(WETH).balanceOf(WALLET), WALLET_WETH);
        vm.revertToState(snap);

        console2.log("-- pool above the range: only WETH is paid");
        _setPoolTick(vault.tickUpper() + 500);
        _deposit(WALLET_USDC - 20_000, WALLET_WETH - 100e12);
        assertEq(IERC20(USDC).balanceOf(WALLET), WALLET_USDC);
    }

    /// @dev Bundle `[wakeAndRead, recenter]` over the live reference's nine venues: the reading forms
    /// from the makers that quote; whether it is woken depends on all nine having filled the dust.
    function test_fork_recenterBundle_liveReference() public {
        _deployOver(LIVE_REFERENCE);
        _deposit(WALLET_USDC - 20_000, WALLET_WETH - 1_000e12);
        _applyOverrides(fixture);
        (uint256 gWake,,,) = _wake();
        uint256 gRecenter = _recenter();
        console2.log("bundle gas", gWake + gRecenter);
    }

    /// @dev The same bundle over a reference of the five venues that fill: a woken reading.
    function test_fork_recenterBundle_fiveVenueReference() public {
        _deployOver(_fiveVenueReference());
        _deposit(WALLET_USDC - 20_000, WALLET_WETH - 1_000e12);
        _applyOverrides(fixture);
        (uint256 gWake, uint256 mask, bool woken,) = _wake();
        assertTrue(woken);
        assertEq(mask, 31);
        uint256 gRecenter = _recenter();
        console2.log("bundle gas", gWake + gRecenter);
        // The test swap in the same block rides the stored, woken reading.
        _swap(0.001 ether, 100);
    }

    /// @dev Bundle `[swap, recenter]`: the swap's own wake forms the reading, the recentre takes it.
    function test_fork_swapThenRecenterBundle_fiveVenueReference() public {
        _deployOver(_fiveVenueReference());
        _deposit(WALLET_USDC - 20_000, WALLET_WETH - 1_000e12);
        _applyOverrides(fixture);
        // No stored reading yet: the floor comes from Uniswap v3, as the script's fallback does.
        SwapResult memory s = _swapWithoutQuote(0.001 ether);
        assertTrue(_stored().woken);
        uint256 g = _recenter();
        console2.log("bundle gas", s.gasUsed + g);
    }

    /// @dev How the five makers fare in another block Titan built: `WAKE_FIXTURE=<path>` names its fixture.
    /// Logs which of the five filled the dust sale and whether the reading is woken. Skipped without it.
    function test_fork_wakeReliability_atTheFixtureInTheEnvironment() public {
        if (bytes(vm.envOr("WAKE_FIXTURE", string(""))).length == 0) return;
        _deployOver(_fiveVenueReference());
        deal(WETH, WALLET, WALLET_WETH);
        _applyOverrides(fixture);
        (, uint256 mask, bool woken, uint256 used) = _wake();
        console2.log("RESULT block", fixture.targetBlock);
        console2.log("RESULT mask", mask);
        console2.log("RESULT woken", woken);
        console2.log("RESULT used", used);
    }

    /// @dev After the recentre the pool sits at the reading and the gate is open both ways. The curve
    /// takes the part of a swap in which it pays more than the best maker, so it trades only where a
    /// maker's quote is worse than the pool's price less its 5 bps fee: logged for both directions.
    function test_fork_curve_tradesWhereThePoolPaysMoreThanTheMakers() public {
        _deployOver(_fiveVenueReference());
        _deposit(WALLET_USDC - 20_000, WALLET_WETH - 1_000e12);
        _applyOverrides(fixture);
        _wake();
        _recenter();
        (uint256 bid, uint256 ask) = blockRef.lastBook();
        console2.log("RESULT mid", _stored().mid);
        console2.log("RESULT best bid", bid);
        console2.log("RESULT best ask", ask);
        deal(USDC, WALLET, 5e6);
        PoolKey memory key = vault.poolKey();
        uint256 snap = vm.snapshotState();
        uint256[3] memory sizes = [uint256(0.001 ether), 0.0015 ether, 0.002 ether];
        for (uint256 i; i < 3; ++i) {
            SwapResult memory r = _swap(sizes[i], 300);
            console2.log("RESULT WETH in", sizes[i]);
            console2.log("RESULT curve out", r.curveOut);
            console2.log("RESULT total out", r.out);
            vm.revertToState(snap);
        }
        // USDC in, 2 USDC.
        (bytes memory commands, bytes[] memory inputs) = swapper.encode(key, true, 2e6, 1);
        vm.startPrank(WALLET);
        IERC20(USDC).approve(swapper.PERMIT2(), type(uint256).max);
        IPermit2(swapper.PERMIT2())
            .approve(USDC, swapper.UNIVERSAL_ROUTER(), type(uint160).max, uint48(block.timestamp + 1 days));
        uint256 w0 = IERC20(WETH).balanceOf(WALLET);
        vm.recordLogs();
        IUniversalRouter(swapper.UNIVERSAL_ROUTER()).execute(commands, inputs, block.timestamp + 600);
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(MANAGER) && logs[i].topics[0] == POOL_SWAP) {
                (int128 a0, int128 a1) = abi.decode(logs[i].data, (int128, int128));
                console2.log("RESULT USDC-in swap, curve USDC", a0);
                console2.log("RESULT USDC-in swap, curve WETH", a1);
            }
        }
        console2.log("RESULT USDC-in swap, WETH out", IERC20(WETH).balanceOf(WALLET) - w0);
    }

    /// @dev The first swap of a block, alone, over the live reference and over the five venues.
    function test_fork_swapAlone_liveReference() public {
        _deployOver(LIVE_REFERENCE);
        _deposit(WALLET_USDC - 20_000, WALLET_WETH - 1_000e12);
        _applyOverrides(fixture);
        _swapWithoutQuote(0.001 ether);
        console2.log("woken", _stored().woken);
    }

    function test_fork_swapAlone_fiveVenueReference() public {
        _deployOver(_fiveVenueReference());
        _deposit(WALLET_USDC - 20_000, WALLET_WETH - 1_000e12);
        _applyOverrides(fixture);
        SwapResult memory s = _swapWithoutQuote(0.001 ether);
        _hooklessOut(0.001 ether);
        console2.log("woken", _stored().woken);
        assertGt(s.out, 0);
    }

    /// @dev A swap with no stored reading has no vault quote: the floor is Uniswap v3's price less 150 bps.
    function _swapWithoutQuote(uint256 wethIn) internal returns (SwapResult memory s) {
        PoolKey memory key = vault.poolKey();
        (uint160 v3,,,,,,) = IV3(0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640).slot0();
        uint256 usdcPerWeth = uint256(1e12) * (1 << 192) / (uint256(v3) * uint256(v3));
        uint256 minOut = wethIn * usdcPerWeth / 1e12 * 985 / 1000;
        (bytes memory commands, bytes[] memory inputs) = swapper.encode(key, false, uint128(wethIn), uint128(minOut));
        vm.startPrank(WALLET);
        IERC20(WETH).approve(swapper.PERMIT2(), type(uint256).max);
        IPermit2(swapper.PERMIT2())
            .approve(WETH, swapper.UNIVERSAL_ROUTER(), type(uint160).max, uint48(block.timestamp + 1 days));
        uint256 before = IERC20(USDC).balanceOf(WALLET);
        vm.recordLogs();
        uint256 g = gasleft();
        IUniversalRouter(swapper.UNIVERSAL_ROUTER()).execute(commands, inputs, block.timestamp + 600);
        s.gasUsed = g - gasleft();
        vm.stopPrank();
        s.out = IERC20(USDC).balanceOf(WALLET) - before;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(MANAGER) && logs[i].topics[0] == DONATE) {
                (s.donation,) = abi.decode(logs[i].data, (uint256, uint256));
            }
            if (logs[i].emitter == address(MANAGER) && logs[i].topics[0] == POOL_SWAP) {
                (int128 a0,) = abi.decode(logs[i].data, (int128, int128));
                s.curveOut = a0 > 0 ? uint256(uint128(a0)) : 0;
            }
        }
        console2.log("swap gas", s.gasUsed);
        console2.log("  floor (USDC, 6 dec)", minOut);
        console2.log("  USDC out", s.out);
        console2.log("  curve part out", s.curveOut);
        console2.log("  LPs' donation (USDC)", s.donation);
    }
}

interface IV3 {
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
}
