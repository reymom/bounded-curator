// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IV4Router} from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";

import {IPermit2, IUniversalRouter, Swap} from "../script/Swap.s.sol";
import {AggregatorVaultHook} from "../src/AggregatorVaultHook.sol";
import {TitanFixture} from "./utils/TitanFixture.sol";

interface IV3Slot0 {
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
}

/// @notice The scorecard of the live vault 2.1: on the state a builder expected for a block (the parent
/// block's state plus Titan's overrides for the makers), the deployed hook swaps through the Universal
/// Router, and so do the direct Uniswap routes, from the same snapshot. One JSON line per direction and
/// size, printed as `SCOREROW {...}`; `script/scorecard_run.py` collects them.
///
/// Opt-in: without `SCORECARD_FIXTURE` (a fixture path) the test is skipped and does not fork.
///
///     SCORECARD_FIXTURE=test/fixtures/scorecard/titan_<block>.json forge test --match-contract Scorecard -vv
///
/// Every route is run twice from the same snapshot: once under state-diff recording, to learn the accounts
/// it touches, and once with those accounts and their storage marked cold, so that the gas of a route does
/// not depend on what an earlier route warmed up in this test's single transaction. The gas reported is
/// that of the call plus the 21,000 of a transaction and its calldata.
contract ScorecardForkTest is TitanFixture {
    using StateLibrary for IPoolManager;

    address constant HOOK = 0x1Ad15C862bc534F0C82bE4D3f18fAc6cf85f6888;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant V3_500 = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    uint24 constant FEE_V3_100 = 100;
    uint24 constant FEE_V3_500 = 500;
    IPoolManager constant MANAGER = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    /// @dev The vault 2.1 at HOOK was deployed with this signature (a bool, then the v3 quote).
    bytes32 constant PATH_FILLED = keccak256("PathFilled(bytes32,address,bool,uint256)");
    /// @dev The signature of the current source (venue, v3 quote, v4 quote).
    bytes32 constant PATH_FILLED_V2 = keccak256("PathFilled(bytes32,address,uint8,uint256,uint256)");

    // Universal Router commands and constants.
    uint8 constant V3_SWAP_EXACT_IN = 0x00;
    uint8 constant WRAP_ETH = 0x0b;
    uint8 constant UNWRAP_WETH = 0x0c;
    uint8 constant PERMIT2_TRANSFER_FROM = 0x02;
    uint8 constant V4_SWAP = 0x10;
    address constant MSG_SENDER = address(1);
    address constant ADDRESS_THIS = address(2);
    uint256 constant CONTRACT_BALANCE = 0x8000000000000000000000000000000000000000000000000000000000000000;
    uint256 constant GAS_LIMIT = 12_000_000;

    // Routes.
    uint8 constant R_HOOK = 0;
    uint8 constant R_V3_500 = 1;
    uint8 constant R_V3_100 = 2;
    uint8 constant R_V4_NATIVE = 3;

    struct Res {
        bool ok;
        uint256 gas;
        uint256 out;
        bool filled;
        bool fresh;
        uint256 v3Quote;
    }

    Swap urSwap;
    address swapper = makeAddr("swapper");
    PoolKey hookKey;
    PoolKey nativeKey;
    bool active;
    uint256 snap;

    function setUp() public {
        string memory path = vm.envOr("SCORECARD_FIXTURE", string(""));
        if (bytes(path).length == 0) {
            vm.skip(true);
            return;
        }
        active = true;
        Fixture memory f = _loadFixture(path);
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), f.forkBlock);
        urSwap = new Swap();
        hookKey = AggregatorVaultHook(HOOK).poolKey();
        nativeKey = PoolKey(Currency.wrap(address(0)), Currency.wrap(USDC), 500, 10, IHooks(address(0)));
        // The live hook must exist at the fork block, or the fixture is older than the deployment.
        require(HOOK.code.length > 0, "the hook is not deployed at the fork block");

        deal(USDC, swapper, 10_000_000e6);
        deal(WETH, swapper, 10_000 ether);
        vm.deal(swapper, 1 ether);
        vm.startPrank(swapper);
        IERC20(USDC).approve(urSwap.PERMIT2(), type(uint256).max);
        IERC20(WETH).approve(urSwap.PERMIT2(), type(uint256).max);
        IPermit2(urSwap.PERMIT2()).approve(USDC, urSwap.UNIVERSAL_ROUTER(), type(uint160).max, type(uint48).max);
        IPermit2(urSwap.PERMIT2()).approve(WETH, urSwap.UNIVERSAL_ROUTER(), type(uint160).max, type(uint48).max);
        vm.stopPrank();

        _applyOverrides(f);
        // The gas price a wallet would pay is at least the base fee of the block before; the hook's gate reads it.
        vm.txGasPrice(block.basefee);
        snap = vm.snapshotState();
    }

    function test_scorecard() public {
        if (!active) return;
        (uint160 sqrtP,,,,,,) = IV3Slot0(V3_500).slot0();
        // USDC units (1e6) per ETH, from the v3 pool's price before any swap.
        uint256 ethUsdE6 = FullMath.mulDiv(FullMath.mulDiv(1e18, 1 << 96, sqrtP), 1 << 96, sqrtP);
        uint256[3] memory usd = [uint256(1_000), 10_000, 50_000];
        for (uint256 d; d < 2; ++d) {
            bool usdcIn = d == 0;
            for (uint256 s; s < 3; ++s) {
                uint256 amountIn = usdcIn ? usd[s] * 1e6 : usd[s] * 1e6 * 1e18 / ethUsdE6;
                Res[4] memory r;
                for (uint8 route; route < 4; ++route) {
                    r[route] = _measure(route, usdcIn, amountIn);
                }
                _print(usdcIn, usd[s], amountIn, ethUsdE6, r);
            }
        }
    }

    //------------//
    // Execution  //
    //------------//

    function _calldata(uint8 route, bool usdcIn, uint256 amountIn)
        internal
        view
        returns (bytes memory data, uint256 value)
    {
        bytes memory commands;
        bytes[] memory inputs;
        if (route == R_HOOK) {
            (commands, inputs) = urSwap.encode(hookKey, usdcIn, uint128(amountIn), 1);
        } else if (route == R_V3_500 || route == R_V3_100) {
            uint24 fee = route == R_V3_500 ? FEE_V3_500 : FEE_V3_100;
            (address a, address b) = usdcIn ? (USDC, WETH) : (WETH, USDC);
            commands = abi.encodePacked(V3_SWAP_EXACT_IN);
            inputs = new bytes[](1);
            inputs[0] = abi.encode(MSG_SENDER, amountIn, uint256(1), abi.encodePacked(a, fee, b), true);
        } else {
            (commands, inputs, value) = _nativeCalls(usdcIn, amountIn);
        }
        data = abi.encodeCall(IUniversalRouter.execute, (commands, inputs, block.timestamp + 600));
    }

    /// @dev The hookless native ETH/USDC v4 pool, delivering and taking WETH as the hook's pool does:
    /// WETH in is moved to the router and unwrapped first; ETH out is wrapped for the swapper.
    function _nativeCalls(bool usdcIn, uint256 amountIn)
        internal
        view
        returns (bytes memory commands, bytes[] memory inputs, uint256 value)
    {
        value; // always zero: the ETH comes from unwrapping
        if (usdcIn) {
            // USDC (currency1) in, ETH out to the router, then WRAP_ETH to the swapper.
            bytes memory actions = abi.encodePacked(
                uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE)
            );
            bytes[] memory p = new bytes[](3);
            p[0] = abi.encode(IV4Router.ExactInputSingleParams(nativeKey, false, uint128(amountIn), 1, ""));
            p[1] = abi.encode(nativeKey.currency1, amountIn);
            p[2] = abi.encode(nativeKey.currency0, ADDRESS_THIS, uint256(0));
            commands = abi.encodePacked(V4_SWAP, WRAP_ETH);
            inputs = new bytes[](2);
            inputs[0] = abi.encode(actions, p);
            inputs[1] = abi.encode(MSG_SENDER, CONTRACT_BALANCE);
        } else {
            // WETH to the router by Permit2, unwrapped, then ETH (currency0) in from the router's balance.
            bytes memory actions = abi.encodePacked(
                uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE), uint8(Actions.TAKE_ALL)
            );
            bytes[] memory p = new bytes[](3);
            p[0] = abi.encode(IV4Router.ExactInputSingleParams(nativeKey, true, uint128(amountIn), 1, ""));
            p[1] = abi.encode(nativeKey.currency0, amountIn, false);
            p[2] = abi.encode(nativeKey.currency1, uint256(1));
            commands = abi.encodePacked(PERMIT2_TRANSFER_FROM, UNWRAP_WETH, V4_SWAP);
            inputs = new bytes[](3);
            inputs[0] = abi.encode(WETH, ADDRESS_THIS, uint160(amountIn));
            inputs[1] = abi.encode(ADDRESS_THIS, uint256(0));
            inputs[2] = abi.encode(actions, p);
        }
    }

    function _call(bytes memory data, uint256 value, address tokenOut) internal returns (Res memory r) {
        address ur = urSwap.UNIVERSAL_ROUTER();
        uint256 before_ = IERC20(tokenOut).balanceOf(swapper);
        vm.recordLogs();
        vm.prank(swapper);
        uint256 g = gasleft();
        (r.ok,) = ur.call{gas: GAS_LIMIT, value: value}(data);
        r.gas = g - gasleft();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!r.ok) return r;
        r.out = IERC20(tokenOut).balanceOf(swapper) - before_;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == HOOK && logs[i].topics[0] == PATH_FILLED) {
                r.filled = true;
                (r.fresh, r.v3Quote) = abi.decode(logs[i].data, (bool, uint256));
            } else if (logs[i].emitter == HOOK && logs[i].topics[0] == PATH_FILLED_V2) {
                r.filled = true;
                uint8 venue;
                (venue, r.v3Quote,) = abi.decode(logs[i].data, (uint8, uint256, uint256));
                r.fresh = venue == 0;
            }
        }
    }

    function _calldataGas(bytes memory data) internal pure returns (uint256 gas) {
        gas = 21_000;
        for (uint256 i; i < data.length; ++i) {
            gas += data[i] == 0 ? 4 : 16;
        }
    }

    function _measure(uint8 route, bool usdcIn, uint256 amountIn) internal returns (Res memory r) {
        (bytes memory data, uint256 value) = _calldata(route, usdcIn, amountIn);
        address tokenOut = usdcIn ? WETH : USDC;
        address ur = urSwap.UNIVERSAL_ROUTER();

        // Pass one: which accounts the route touches.
        vm.revertToState(snap);
        vm.startStateDiffRecording();
        _call(data, value, tokenOut);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.revertToState(snap);

        // Pass two: those accounts cold, as in a transaction of its own (the sender and the router are warm).
        for (uint256 i; i < acc.length; ++i) {
            address a = acc[i].account;
            if (uint160(a) < 0x10000 || a == swapper || a == ur || a == address(vm)) continue;
            vm.cool(a);
        }
        r = _call(data, value, tokenOut);
        r.gas += _calldataGas(data);
        vm.revertToState(snap);
    }

    function _print(bool usdcIn, uint256 usd, uint256 amountIn, uint256 ethUsdE6, Res[4] memory r) internal view {
        string memory s = string.concat(
            '{"forkBlock":', vm.toString(block.number - 1),
            ',"targetBlock":', vm.toString(block.number),
            ',"baseFee":', vm.toString(block.basefee),
            ',"ethUsdE6":', vm.toString(ethUsdE6),
            ',"dir":"', usdcIn ? "usdc_in" : "weth_in",
            '","usd":', vm.toString(usd),
            ',"amountIn":', vm.toString(amountIn)
        );
        string[4] memory names = ["hook", "v3_500", "v3_100", "v4_native"];
        for (uint256 i; i < 4; ++i) {
            s = string.concat(
                s, ',"', names[i], '":{"ok":', r[i].ok ? "true" : "false",
                ',"out":', vm.toString(r[i].out), ',"gas":', vm.toString(r[i].gas), "}"
            );
        }
        s = string.concat(
            s, ',"filled":', r[0].filled ? "true" : "false",
            ',"fresh":', r[0].fresh ? "true" : "false",
            ',"v3Quote":', vm.toString(r[0].v3Quote), "}"
        );
        console2.log(string.concat("SCOREROW ", s));
    }
}
