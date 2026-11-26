// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";

import {Deploy} from "../script/Deploy.s.sol";
import {IPermit2, IUniversalRouter, Swap} from "../script/Swap.s.sol";
import {AggregatorVaultHook} from "../src/AggregatorVaultHook.sol";
import {BlockReference} from "../src/BlockReference.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {AggregatorLib} from "../src/libraries/AggregatorLib.sol";
import {TitanFixture} from "./utils/TitanFixture.sol";

interface IV3 {
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
}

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

/// @dev The deployment script with the swap gas reserve a test chooses.
contract DeployWithReserve is Deploy {
    uint256 public reserve;
    /// @dev The size floor in finney (1e15 wei); zero unless a test sets it.
    uint256 public floorFinney;

    function setReserve(uint256 reserve_) external {
        reserve = reserve_;
    }

    function setFloorFinney(uint256 floor_) external {
        floorFinney = floor_;
    }

    function _envUint(string memory name, uint256 fallback_) internal view override returns (uint256) {
        if (reserve != 0 && keccak256(bytes(name)) == keccak256("SWAP_GAS_RESERVE")) return reserve;
        if (keccak256(bytes(name)) == keccak256("MIN_NOTIONAL_FINNEY")) return floorFinney;
        return super._envUint(name, fallback_);
    }
}

/// @notice Vault 2.1 on a mainnet fork at the block Titan built on the state of
/// `titan_26478532.json`, against the real Uniswap v3 USDC/WETH 0.05% pool and the five makers of
/// the aggregator's own reference. The stale state is that block with the makers' parent-block
/// quotes; the fresh state adds Titan's state overrides, which make the makers fresh.
/// Swaps go through the PoolManager (`PoolSwapTest`) and the Universal Router.
abstract contract AggregatorVault21Base is TitanFixture {
    using StateLibrary for IPoolManager;

    string constant FIXTURE = "test/fixtures/titan_26478532.json";
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant V3 = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    IPoolManager constant MANAGER = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    IV4Quoter constant QUOTER = IV4Quoter(0x52F0E24D1c21C8A0cB1e5a5dD6198556BD9E1203);
    bytes32 constant TRANSFER = keccak256("Transfer(address,address,uint256)");
    bytes32 constant PATH_FILLED = keccak256("PathFilled(bytes32,address,uint8,uint256,uint256)");

    Fixture fixture;
    DeployWithReserve script;
    Swap urSwap;
    PoolSwapTest router;
    BlockReference blockRef;
    AggregatorVaultHook vault;
    PoolKey key;
    address[] venues;
    address swapper = makeAddr("swapper");
    address lp = makeAddr("lp");

    /// @dev What `_swapPM` reports.
    struct Result {
        bool ok;
        bytes revertData;
        uint256 gasUsed;
        uint256 out;
        bool filled;
        bool fresh;
        uint8 venue;
        uint256 quote;
        uint256 v4Quote;
        uint256 makerTransfers;
    }

    function _setUpFork() internal {
        fixture = _loadFixture(vm.envOr("WAKE_FIXTURE", FIXTURE));
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);
        script = new DeployWithReserve();
        urSwap = new Swap();
        router = new PoolSwapTest(MANAGER);
    }

    /// @dev The stack as `runAggregator` deploys it over the aggregator's own reference, a deposit,
    /// and funds for the swapper. `reserve` is the swap gas reserve, zero for the script's default.
    function _deployStack(uint256 reserve) internal {
        script.setReserve(reserve);
        PropAmmReference ref = script.deployAggregatorReference();
        (blockRef, vault) = script.deployAggregator(address(script), ref);
        venues = ref.venues();
        key = vault.poolKey();

        deal(USDC, lp, 400_000e6);
        deal(WETH, lp, 200 ether);
        (uint160 price,,,) = MANAGER.getSlot0(vault.poolId());
        uint256 shares = uint256(
            LiquidityAmounts.getLiquidityForAmounts(
                price,
                TickMath.getSqrtPriceAtTick(vault.tickLower()),
                TickMath.getSqrtPriceAtTick(vault.tickUpper()),
                181_700e6,
                100 ether
            )
        );
        vm.startPrank(lp);
        IERC20(USDC).approve(address(vault), type(uint256).max);
        IERC20(WETH).approve(address(vault), type(uint256).max);
        vault.deposit(shares, type(uint256).max, type(uint256).max, lp);
        vm.stopPrank();

        deal(USDC, swapper, 2_000_000e6);
        deal(WETH, swapper, 1_000 ether);
        vm.startPrank(swapper);
        IERC20(USDC).approve(address(router), type(uint256).max);
        IERC20(WETH).approve(address(router), type(uint256).max);
        IERC20(USDC).approve(urSwap.PERMIT2(), type(uint256).max);
        IERC20(WETH).approve(urSwap.PERMIT2(), type(uint256).max);
        IPermit2(urSwap.PERMIT2())
            .approve(USDC, urSwap.UNIVERSAL_ROUTER(), type(uint160).max, uint48(block.timestamp + 1 days));
        IPermit2(urSwap.PERMIT2())
            .approve(WETH, urSwap.UNIVERSAL_ROUTER(), type(uint160).max, uint48(block.timestamp + 1 days));
        vm.stopPrank();
        deal(USDC, address(this), 10_000_000e6);
        deal(WETH, address(this), 10_000 ether);
    }

    //----------//
    // Helpers  //
    //----------//

    /// @dev Uniswap v3's callback for the test's own direct swaps.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        require(msg.sender == V3, "only the pool");
        if (amount0Delta > 0) IERC20(USDC).transfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(WETH).transfer(msg.sender, uint256(amount1Delta));
    }

    /// @dev What Uniswap v3 pays for `amountIn`, by a swap of the test's own.
    function _v3Direct(bool zeroForOne, uint256 amountIn) internal returns (uint256 out) {
        (int256 a0, int256 a1) = IV3(V3)
            .swap(
                address(this),
                zeroForOne,
                int256(amountIn),
                zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1,
                ""
            );
        out = uint256(-(zeroForOne ? a1 : a0));
    }

    function _params(bool zeroForOne, uint256 amountIn) internal pure returns (SwapParams memory) {
        return SwapParams(
            zeroForOne, -int256(amountIn), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        );
    }

    /// @dev One swap through the PoolManager's test router, sent by the swapper with `gasLimit` (zero:
    /// all the gas there is). Reports its output, gas and which path the logs say filled it.
    function _swapPM(bool zeroForOne, uint256 amountIn, uint256 gasLimit, SwapParams memory params)
        internal
        returns (Result memory r)
    {
        (address tokenIn, address tokenOut) = zeroForOne ? (USDC, WETH) : (WETH, USDC);
        uint256 outBefore = IERC20(tokenOut).balanceOf(swapper);
        bytes memory data = abi.encodeCall(router.swap, (key, params, PoolSwapTest.TestSettings(false, false), ""));
        vm.recordLogs();
        vm.prank(swapper);
        uint256 g = gasleft();
        if (gasLimit == 0) {
            (r.ok, r.revertData) = address(router).call(data);
        } else {
            (r.ok, r.revertData) = address(router).call{gas: gasLimit}(data);
        }
        r.gasUsed = g - gasleft();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!r.ok) return r;
        r.out = IERC20(tokenOut).balanceOf(swapper) - outBefore;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vault) && logs[i].topics[0] == PATH_FILLED) {
                r.filled = true;
                uint8 venue;
                (venue, r.quote, r.v4Quote) = abi.decode(logs[i].data, (uint8, uint256, uint256));
                r.fresh = venue == 0;
                r.venue = venue;
            }
            if (logs[i].emitter == tokenIn && logs[i].topics[0] == TRANSFER && logs[i].topics.length == 3) {
                address to = address(uint160(uint256(logs[i].topics[2])));
                for (uint256 v; v < venues.length; ++v) {
                    if (to == venues[v]) ++r.makerTransfers;
                }
            }
        }
    }

    /// @dev The swap as a wallet sends it, through the Universal Router, with `gasLimit` for the call.
    function _swapUR(bool zeroForOne, uint256 amountIn, uint256 gasLimit) internal returns (Result memory r) {
        (address tokenIn, address tokenOut) = zeroForOne ? (USDC, WETH) : (WETH, USDC);
        (bytes memory commands, bytes[] memory inputs) = urSwap.encode(key, zeroForOne, uint128(amountIn), 1);
        bytes memory data = abi.encodeCall(IUniversalRouter.execute, (commands, inputs, block.timestamp + 600));
        address universalRouter = urSwap.UNIVERSAL_ROUTER();
        uint256 outBefore = IERC20(tokenOut).balanceOf(swapper);
        vm.recordLogs();
        vm.prank(swapper);
        uint256 g = gasleft();
        (r.ok, r.revertData) = universalRouter.call{gas: gasLimit}(data);
        r.gasUsed = g - gasleft();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!r.ok) return r;
        r.out = IERC20(tokenOut).balanceOf(swapper) - outBefore;
        tokenIn;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vault) && logs[i].topics[0] == PATH_FILLED) {
                r.filled = true;
                uint8 venue;
                (venue, r.quote, r.v4Quote) = abi.decode(logs[i].data, (uint8, uint256, uint256));
                r.fresh = venue == 0;
                r.venue = venue;
            }
        }
    }

    function _swapPM(bool zeroForOne, uint256 amountIn) internal returns (Result memory) {
        return _swapPM(zeroForOne, amountIn, 0, _params(zeroForOne, amountIn));
    }

    function _venueBalances() internal view returns (uint256 total) {
        for (uint256 v; v < venues.length; ++v) {
            total += IERC20(USDC).balanceOf(venues[v]) + IERC20(WETH).balanceOf(venues[v]);
        }
    }
}

contract AggregatorVault21ForkTest is AggregatorVault21Base {
    using StateLibrary for IPoolManager;

    /// @dev The deployed stack, before any state of the block is applied.
    uint256 deployed;
    uint256 constant GWEI = 1e9;

    function setUp() public {
        _setUpFork();
        _deployStack(0);
        deployed = vm.snapshotState();
    }

    //----------//
    // Helpers  //
    //----------//

    function _stale() internal {
        vm.revertToState(deployed);
        _pinBlock(fixture);
    }

    function _fresh() internal {
        vm.revertToState(deployed);
        _applyOverrides(fixture);
    }

    function _amount(bool zeroForOne, uint256 weth) internal pure returns (uint256) {
        return zeroForOne ? weth * 1800e6 / 1e18 : weth;
    }

    /// @dev What the vault's pool and the vault itself hold: the position must not move on a v3 fill.
    function _poolFingerprint() internal view returns (bytes32) {
        (uint160 price, int24 tick,,) = MANAGER.getSlot0(vault.poolId());
        (uint256 idle0, uint256 idle1) = vault.idleBalances();
        return keccak256(
            abi.encode(
                price,
                tick,
                MANAGER.getLiquidity(vault.poolId()),
                vault.positionLiquidity(),
                idle0,
                idle1,
                IERC20(USDC).balanceOf(address(vault)),
                IERC20(WETH).balanceOf(address(vault))
            )
        );
    }

    function _contains(bytes memory data, bytes4 selector) internal pure returns (bool) {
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

    /// @dev The least gas limit, between `lo` and `hi`, at which the swap succeeds (and, when
    /// `needFresh`, the fresh path fills it), on the state `base`. This is what `eth_estimateGas` does.
    function _minGas(uint256 base, bool zeroForOne, uint256 amountIn, bool needFresh, uint256 lo, uint256 hi)
        internal
        returns (uint256)
    {
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            vm.revertToState(base);
            Result memory r = _swapPM(zeroForOne, amountIn, mid, _params(zeroForOne, amountIn));
            if (r.ok && (!needFresh || r.fresh)) hi = mid;
            else lo = mid;
        }
        return hi;
    }

    //-----------------//
    // Stale makers    //
    //-----------------//

    /// @dev The makers' quotes are of the parent block. The swap through the PoolManager pays what
    /// Uniswap v3 pays for the same input at the same state, and the vault's position, pool and
    /// balances do not change.
    function test_stale_swapPaysWhatUniswapV3PaysAndTheVaultDoesNotMove() public {
        for (uint256 d; d < 2; ++d) {
            bool zeroForOne = d == 0;
            uint256 x = _amount(zeroForOne, 3 ether);
            _stale();
            uint256 direct = _v3Direct(zeroForOne, x);

            _stale();
            bytes32 before_ = _poolFingerprint();
            uint256 venuesBefore = _venueBalances();
            Result memory r = _swapPM(zeroForOne, x);

            assertTrue(r.ok, "the swap succeeds");
            assertTrue(r.filled && !r.fresh, "filled by Uniswap v3");
            assertEq(r.quote, direct, "the quote is what a v3 swap pays");
            assertEq(r.out, direct, "the output is what a v3 swap pays");
            assertEq(_poolFingerprint(), before_, "the vault's position and balances did not move");
            assertEq(_venueBalances(), venuesBefore, "the dust sales were undone");
            (bool stored,) = blockRef.stored();
            assertFalse(stored, "no reading was stored by the undone call");
            console2.log(zeroForOne ? "stale, USDC in, v3 out" : "stale, WETH in, v3 out", r.out);
        }
    }

    /// @dev The same swap through the Universal Router, as a wallet sends it.
    function test_stale_universalRouterSwapPaysWhatUniswapV3Pays() public {
        uint256 x = _amount(false, 3 ether);
        _stale();
        uint256 direct = _v3Direct(false, x);

        _stale();
        (bytes memory commands, bytes[] memory inputs) = urSwap.encode(key, false, uint128(x), uint128(direct));
        uint256 before_ = IERC20(USDC).balanceOf(swapper);
        bytes32 fingerprint = _poolFingerprint();
        address universalRouter = urSwap.UNIVERSAL_ROUTER();
        vm.prank(swapper);
        IUniversalRouter(universalRouter).execute(commands, inputs, block.timestamp + 600);
        assertEq(IERC20(USDC).balanceOf(swapper) - before_, direct);
        assertEq(_poolFingerprint(), fingerprint);
    }

    /// @dev The V4 Quoter simulates the swap and, on stale makers, returns what Uniswap v3 pays instead of
    /// reverting.
    function test_stale_quoterReturnsWhatUniswapV3Pays() public {
        for (uint256 d; d < 2; ++d) {
            bool zeroForOne = d == 0;
            uint256 x = _amount(zeroForOne, 3 ether);
            _stale();
            uint256 direct = _v3Direct(zeroForOne, x);

            _stale();
            (uint256 quoted, uint256 gasEstimate) =
                QUOTER.quoteExactInputSingle(IV4Quoter.QuoteExactSingleParams(key, zeroForOne, uint128(x), ""));
            assertEq(quoted, direct, "the Quoter returns the v3 output");
            console2.log("Quoter gas estimate", gasEstimate);
        }
    }

    //-----------------//
    // Fresh makers    //
    //-----------------//

    /// @dev Titan's overrides make the makers fresh. They beat Uniswap v3 here, and the swapper
    /// receives more than v3 pays.
    function test_fresh_makersBeatUniswapV3_theFreshPathFills() public {
        for (uint256 d; d < 2; ++d) {
            bool zeroForOne = d == 0;
            uint256 x = _amount(zeroForOne, 3 ether);
            _fresh();
            uint256 direct = _v3Direct(zeroForOne, x);

            _fresh();
            Result memory r = _swapPM(zeroForOne, x);
            assertTrue(r.ok && r.filled && r.fresh, "the fresh path filled");
            assertEq(r.quote, direct);
            assertGt(r.out, direct, "more than Uniswap v3 pays");
            assertGt(r.makerTransfers, 5 - 1, "dust sales and the maker leg");
            (bool stored, BlockReference.BlockReading memory reading) = blockRef.stored();
            assertTrue(stored && reading.woken, "the reading was kept");
            console2.log(zeroForOne ? "fresh, USDC in, out" : "fresh, WETH in, out", r.out);
            console2.log("  v3 pays", direct);
        }
    }

    /// @dev The makers are worse than Uniswap v3: its price is moved up by a large purchase of WETH before the
    /// swap, which sells WETH. The fresh path reverts in its own call, the dust sales and the stored reading go with
    /// it, and v3 fills the whole input.
    function test_fresh_makersWorseThanUniswapV3_theFrameIsUndoneAndUniswapV3Fills() public {
        uint256 x = _amount(false, 3 ether);
        _fresh();
        // Somebody buys WETH on v3 with 20M USDC: v3 now pays more for WETH than the makers.
        deal(USDC, address(this), 20_000_000e6);
        _v3Direct(true, 20_000_000e6);
        uint256 worse = vm.snapshotState();
        uint256 direct = _v3Direct(false, x);
        vm.revertToState(worse);

        bytes32 fingerprint = _poolFingerprint();
        uint256 venuesBefore = _venueBalances();
        Result memory r = _swapPM(false, x);
        assertTrue(r.ok && r.filled, "filled");
        assertFalse(r.fresh, "by Uniswap v3");
        assertEq(r.out, direct);
        assertEq(_venueBalances(), venuesBefore, "the dust sales were undone");
        assertEq(_poolFingerprint(), fingerprint, "the vault did not move");
        (bool stored,) = blockRef.stored();
        assertFalse(stored, "the reading formed in the undone call is gone");
    }

    //-----------------//
    // The gas reserve //
    //-----------------//

    /// @dev With the gate saying try, a gas limit that leaves less than the reserve at that point
    /// reverts `GasReserveNotMet`. The gas limit `eth_estimateGas` finds on stale makers, which is
    /// the lowest at which the swap succeeds, also lets the fresh path fill when the makers are fresh.
    function test_gasReserve_belowItTheSwapReverts_theEstimateOnStaleMakersSufficesWhenTheyAreFresh() public {
        for (uint256 d; d < 2; ++d) {
            bool zeroForOne = d == 0;
            uint256 x = _amount(zeroForOne, 3 ether);
            _stale();
            uint256 stale = vm.snapshotState();
            uint256 estimate = _minGas(stale, zeroForOne, x, false, 1_000_000, 8_000_000);
            console2.log(zeroForOne ? "estimateGas on stale, USDC in" : "estimateGas on stale, WETH in", estimate);

            // Just under it, the reserve is what fails.
            vm.revertToState(stale);
            Result memory low = _swapPM(zeroForOne, x, estimate - 20_000, _params(zeroForOne, x));
            assertFalse(low.ok);
            assertTrue(_contains(low.revertData, AggregatorLib.GasReserveNotMet.selector), "GasReserveNotMet");

            // At it, the swap succeeds on stale makers, through Uniswap v3...
            vm.revertToState(stale);
            Result memory atStale = _swapPM(zeroForOne, x, estimate, _params(zeroForOne, x));
            assertTrue(atStale.ok && !atStale.fresh);

            // ...and the same limit lets the fresh path fill on the block whose makers are fresh.
            _fresh();
            Result memory atFresh = _swapPM(zeroForOne, x, estimate, _params(zeroForOne, x));
            assertTrue(atFresh.ok, "succeeds");
            assertTrue(atFresh.fresh, "and the fresh path fills");
        }
    }

    /// @dev The same with the Universal Router, which is what a wallet's estimate is of.
    function test_gasReserve_theUniversalRoutersEstimateOnStaleMakersSufficesWhenTheyAreFresh() public {
        uint256 x = _amount(false, 3 ether);
        _stale();
        uint256 stale = vm.snapshotState();
        uint256 lo = 500_000;
        uint256 hi = 9_000_000;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            vm.revertToState(stale);
            if (_swapUR(false, x, mid).ok) hi = mid;
            else lo = mid;
        }
        console2.log("Universal Router, estimateGas on stale makers", hi);
        _fresh();
        Result memory r = _swapUR(false, x, hi);
        assertTrue(r.ok && r.fresh, "the estimate lets the fresh path fill");
        console2.log("Universal Router, fresh fill, gas used", r.gasUsed);
    }

    //------------------//
    // The economic gate //
    //------------------//

    /// @dev At a high gas price a small swap does not try the fresh path: no maker is called, no
    /// reading is stored and Uniswap v3 fills. At gas price zero the same swap tries it.
    function test_gate_aSmallSwapAtAHighGasPriceGoesStraightToUniswapV3() public {
        uint256 x = _amount(false, 0.3 ether);
        _fresh();
        uint256 direct = _v3Direct(false, x);

        _fresh();
        vm.txGasPrice(50 * GWEI);
        uint256 venuesBefore = _venueBalances();
        Result memory r = _swapPM(false, x);
        assertTrue(r.ok && r.filled && !r.fresh);
        assertEq(r.out, direct);
        assertEq(r.makerTransfers, 0, "no maker was called");
        assertEq(_venueBalances(), venuesBefore);
        (bool stored,) = blockRef.stored();
        assertFalse(stored, "the reference was not read");

        _fresh();
        vm.txGasPrice(0);
        r = _swapPM(false, x);
        assertTrue(r.fresh, "at gas price zero the fresh path is tried");
        assertGt(r.out, direct);
    }

    /// @dev The gate is `notional * edgeBps / 10_000 >= premiumGas * gasprice`: with the defaults and a
    /// 1 gwei gas price, 3.25 WETH.
    function test_gate_theThresholdIsEdgeBpsOverPremiumGasAtTheGasPrice() public {
        (, uint256 edgeBps, uint256 premiumGas,,) = AggregatorLib.unpackV3(vault.v3Config());
        uint256 threshold = premiumGas * GWEI * 10_000 / edgeBps;
        console2.log("WETH input at which the fresh path is tried at 1 gwei", threshold);

        _freshAt(GWEI);
        Result memory below = _swapPM(false, threshold - 1e12);
        assertTrue(below.ok && !below.fresh, "below: straight to v3");
        assertEq(below.makerTransfers, 0);
        _freshAt(GWEI);
        Result memory at_ = _swapPM(false, threshold);
        assertTrue(at_.ok && at_.fresh, "at the threshold: tried");

        // A USDC input is valued at what Uniswap v3 pays for it in WETH.
        _freshAt(GWEI);
        Result memory usdc = _swapPM(true, threshold * 1800e6 / 1e18 * 98 / 100);
        assertTrue(usdc.ok && !usdc.fresh && usdc.makerTransfers == 0, "USDC below: straight to v3");
        _freshAt(GWEI);
        usdc = _swapPM(true, threshold * 1800e6 / 1e18 * 104 / 100);
        assertTrue(usdc.ok && usdc.fresh, "USDC above: tried");
    }

    function _freshAt(uint256 gasPrice) internal {
        _fresh();
        vm.txGasPrice(gasPrice);
    }

    //---------------------//
    // The v3 callback     //
    //---------------------//

    function test_callback_nobodyButTheV3PoolInsideASwapCanCallIt() public {
        _fresh();
        bytes memory data =
            abi.encodeWithSignature("uniswapV3SwapCallback(int256,int256,bytes)", int256(1), int256(-1), "");
        // Anyone.
        (bool ok, bytes memory ret) = address(vault).call(data);
        assertFalse(ok);
        assertEq(bytes4(ret), bytes4(keccak256("OnlySelf()")));
        // The pool, outside a swap of the vault's own.
        vm.prank(V3);
        (ok, ret) = address(vault).call(data);
        assertFalse(ok);
        assertEq(bytes4(ret), AggregatorLib.UnauthorizedV3Callback.selector);
        // The fresh path and a maker leg are the vault's own calls only.
        vm.prank(V3);
        (ok, ret) = address(vault).call(abi.encodeWithSelector(AggregatorLib.freshFill.selector));
        assertFalse(ok);
        assertEq(bytes4(ret), bytes4(keccak256("OnlySelf()")));
        (ok, ret) = address(vault).call(abi.encodeWithSelector(AggregatorLib.leg.selector));
        assertFalse(ok);
        assertEq(bytes4(ret), bytes4(keccak256("OnlySelf()")));
    }

    //--------------------//
    // A v3 leg that      //
    // cannot fill        //
    //--------------------//

    /// @dev The swapper's price limit is tighter than the pool's depth allows for the whole input: v3 cannot
    /// take it all, and the swap reverts. A limit that leaves room fills.
    function test_v3Leg_aLimitThatStopsItShortRevertsAndOneWithRoomFills() public {
        _stale();
        (uint160 v3Price,,,,,,) = IV3(V3).slot0();
        uint256 x = _amount(false, 600 ether);
        // WETH in moves the price up: the limit allows 2 bps of price, which 600 WETH exceeds.
        uint160 tight = uint160(uint256(v3Price) * 10_001 / 10_000);
        (uint160 poolPrice,,,) = MANAGER.getSlot0(vault.poolId());
        assertGt(tight, poolPrice);
        Result memory r = _swapPM(false, x, 0, SwapParams(false, -int256(x), tight));
        assertFalse(r.ok);
        assertTrue(_contains(r.revertData, AggregatorLib.V3CannotFill.selector), "V3CannotFill");

        // A small swap under the same limit fills, and the limit is respected by the v3 leg.
        _stale();
        uint256 small = _amount(false, 1 ether);
        uint256 direct = _v3Direct(false, small);
        _stale();
        r = _swapPM(false, small, 0, SwapParams(false, -int256(small), tight));
        assertTrue(r.ok && !r.fresh);
        assertEq(r.out, direct, "the output is what v3 pays for the input");
        (uint160 after_,,,,,,) = IV3(V3).slot0();
        assertLe(after_, tight, "v3's price stayed within the swapper's limit");
    }
}

/// @notice How much gas each path takes and what the gas reserve must be. The stack is deployed
/// with the lowest reserve the constructor accepts, so the reserve does not decide what the fresh
/// path needs.
contract AggregatorVault21MeasureTest is AggregatorVault21Base {
    uint256 deployed;

    function setUp() public {
        _setUpFork();
        // The block reference's read floor, plus one.
        _deployStack(3_755_556);
        deployed = vm.snapshotState();
    }

    function _minGas(uint256 base, bool zeroForOne, uint256 amountIn, bool needFresh, uint256 lo, uint256 hi)
        internal
        returns (uint256)
    {
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            vm.revertToState(base);
            Result memory r = _swapPM(zeroForOne, amountIn, mid, _params(zeroForOne, amountIn));
            if (r.ok && (!needFresh || r.fresh)) hi = mid;
            else lo = mid;
        }
        return hi;
    }

    /// @dev The lowest gas limit at which the reserve check passes: the reserve plus what ran before it.
    function _minGasPastReserve(uint256 base, bool zeroForOne, uint256 amountIn) internal returns (uint256 hi) {
        uint256 lo = 100_000;
        hi = 8_000_000;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            vm.revertToState(base);
            Result memory r = _swapPM(zeroForOne, amountIn, mid, _params(zeroForOne, amountIn));
            if (r.ok || !_hasSelector(r.revertData, AggregatorLib.GasReserveNotMet.selector)) hi = mid;
            else lo = mid;
        }
    }

    function _hasSelector(bytes memory data, bytes4 selector) internal pure returns (bool) {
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

    function test_measure_reserveAndGas() public {
        for (uint256 d; d < 2; ++d) {
            bool zeroForOne = d == 0;
            uint256 x = zeroForOne ? 3 ether * 1800e6 / 1e18 : 3 ether;
            console2.log(zeroForOne ? "== USDC in, 3 WETH worth" : "== WETH in, 3 WETH");

            vm.revertToState(deployed);
            _pinBlock(fixture);
            uint256 stale = vm.snapshotState();
            vm.revertToState(deployed);
            _applyOverrides(fixture);
            uint256 fresh = vm.snapshotState();
            vm.revertToState(deployed);
            _applyOverrides(fixture);
            vm.txGasPrice(50 gwei);
            uint256 freshHigh = vm.snapshotState();

            // Gas used with plenty of gas.
            vm.revertToState(freshHigh);
            Result memory skipped = _swapPM(zeroForOne, x);
            vm.revertToState(stale);
            Result memory failed = _swapPM(zeroForOne, x);
            vm.revertToState(fresh);
            Result memory filled = _swapPM(zeroForOne, x);
            console2.log("gas, gate skipped (v3 only)", skipped.gasUsed);
            console2.log("gas, fresh tried and failed, then v3", failed.gasUsed);
            console2.log("gas, fresh filled", filled.gasUsed);
            console2.log("  premium of a failed try over v3 only", failed.gasUsed - skipped.gasUsed);
            console2.log("  premium of a fill over v3 only", filled.gasUsed - skipped.gasUsed);

            // The lowest gas limits at which each succeeds (what eth_estimateGas returns).
            uint256 minSkipped = _minGas(freshHigh, zeroForOne, x, false, 100_000, 8_000_000);
            uint256 minFailed = _minGas(stale, zeroForOne, x, false, 100_000, 8_000_000);
            uint256 minFilled = _minGas(fresh, zeroForOne, x, true, 100_000, 12_000_000);
            uint256 hi = _minGasPastReserve(stale, zeroForOne, x);
            console2.log("min gas limit at which the reserve check passes", hi);
            console2.log("  so what ran before the check (router, v3 quote)", hi - 3_755_556);
            console2.log("  reserve the fresh fill needs", minFilled - (hi - 3_755_556));
            console2.log("min gas limit, gate skipped", minSkipped);
            console2.log("min gas limit, fresh tried on stale makers (= reserve + what ran before)", minFailed);
            console2.log("min gas limit, fresh filled", minFilled);
        }
    }
}

/// @notice The size floor on the real makers, deployed as the script's defaults do (1,000 finney, 1 ETH of
/// the swap's value): at gas price zero, below it no maker is called and Uniswap v3 fills; at it the makers
/// are tried.
contract AggregatorVault21FloorForkTest is AggregatorVault21Base {
    uint256 deployed;

    function setUp() public {
        _setUpFork();
        script.setFloorFinney(1_000);
        _deployStack(0);
        deployed = vm.snapshotState();
    }

    function _fresh() internal {
        vm.revertToState(deployed);
        _applyOverrides(fixture);
    }

    function test_floor_belowItNoMakerIsCalled_atItTheMakersAreTried() public {
        _fresh();
        Result memory below = _swapPM(false, 1 ether - 1);
        assertTrue(below.ok && below.filled && !below.fresh, "below: Uniswap v3 fills");
        assertEq(below.makerTransfers, 0, "no maker was called");
        (bool stored,) = blockRef.stored();
        assertFalse(stored, "the reference was not read");

        _fresh();
        Result memory at_ = _swapPM(false, 1 ether);
        assertGt(at_.makerTransfers, 0, "at the floor the makers are tried");
    }

    /// @dev USDC in is valued at what Uniswap v3 pays for it in WETH: about 1,680 USDC is 1 WETH on this fixture.
    function test_floor_usdcInIsValuedAtTheV3Quote() public {
        _fresh();
        Result memory below = _swapPM(true, 1_500e6);
        assertTrue(below.ok && !below.fresh);
        assertEq(below.makerTransfers, 0, "1,500 USDC is under 1 WETH: no maker was called");

        _fresh();
        Result memory above = _swapPM(true, 2_500e6);
        assertGt(above.makerTransfers, 0, "2,500 USDC is over 1 WETH: the makers are tried");
    }
}
