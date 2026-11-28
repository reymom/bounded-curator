// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {FlashProbe} from "../script/probe/FlashProbe.sol";
import {TitanFixture} from "./utils/TitanFixture.sol";

interface IV3Slot {
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
}

/// @notice FlashProbe against the live vault 2.1 hook, on a mainnet fork at the block before the one Titan
/// prepared state for (`titan_26494020.json`, after the hook's deployment at 26,493,823; `titan_26494017.json` and `titan_26493979.json`
/// give other states: at the last one the makers do not beat v3 selling USDC, and the probe reverts, correctly): fresh makers with
/// Titan's overrides, stale makers without them.
contract FlashProbeForkTest is TitanFixture {
    string constant FIXTURE = "test/fixtures/titan_26494020.json";
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant V3 = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    address constant HOOK = 0x1Ad15C862bc534F0C82bE4D3f18fAc6cf85f6888;
    uint256 constant GAS_LIMIT = 8_000_000;
    bytes32 constant PATH_FILLED = keccak256("PathFilled(bytes32,address,bool,uint256)");

    Fixture fixture;
    FlashProbe probe;

    function setUp() public {
        fixture = _loadFixture(vm.envOr("FLASH_FIXTURE", FIXTURE));
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);
        probe = new FlashProbe(HOOK, V3, 0, 0);
    }

    /// @dev USDC raw units per WETH wei times 1e18 is the price; WETH wei worth `usd` dollars, from v3's spot.
    function _wethFor(uint256 usd) internal view returns (uint256) {
        (uint160 sqrtP,,,,,,) = IV3Slot(V3).slot0();
        // token0 = USDC, token1 = WETH: sqrtP^2 / 2^192 is WETH wei per USDC raw unit.
        uint256 num = uint256(sqrtP) * uint256(sqrtP) / (1 << 96); // sqrtP^2 / 2^96
        return usd * 1e6 * num / (1 << 96);
    }

    function _amount(bool zeroForOne, uint256 usd) internal view returns (uint256) {
        return zeroForOne ? usd * 1e6 : _wethFor(usd);
    }

    struct Out {
        bool ok;
        bytes err;
        uint256 gas;
        uint256 v3Quote;
        uint256 firstOut;
        uint256 backA;
        uint256 shortfall;
        bool fresh;
        uint256 hookQuote;
        bool pathSeen;
    }

    function _run(bool zeroForOne, uint256 amountIn, uint256 maxLoss) internal returns (Out memory o) {
        vm.recordLogs();
        uint256 g = gasleft();
        try probe.run{gas: GAS_LIMIT}(zeroForOne, amountIn, maxLoss) {
            o.ok = true;
        } catch (bytes memory err) {
            o.err = err;
        }
        o.gas = g - gasleft();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(probe) && logs[i].topics[0] == FlashProbe.FlashProbed.selector) {
                (,, o.v3Quote, o.firstOut, o.backA, o.shortfall) =
                    abi.decode(logs[i].data, (bool, uint256, uint256, uint256, uint256, uint256));
            }
            if (logs[i].emitter == HOOK && logs[i].topics[0] == PATH_FILLED) {
                (o.fresh, o.hookQuote) = abi.decode(logs[i].data, (bool, uint256));
                o.pathSeen = true;
            }
        }
    }

    function _fund(bool zeroForOne) internal {
        // The loss budget, token A: 10 USDC or 0.006 WETH.
        deal(zeroForOne ? USDC : WETH, address(probe), zeroForOne ? 10e6 : 0.006 ether);
    }

    function _case(bool zeroForOne, uint256 usd) internal {
        _applyOverrides(fixture);
        _fund(zeroForOne);
        uint256 amountIn = _amount(zeroForOne, usd);
        address a = zeroForOne ? USDC : WETH;
        address b = zeroForOne ? WETH : USDC;
        uint256 balA = IERC20(a).balanceOf(address(probe));
        Out memory o = _run(zeroForOne, amountIn, type(uint256).max);
        if (!o.ok) console2.logBytes(o.err);
        assertTrue(o.ok, "the probe fills through the makers");
        assertTrue(o.pathSeen && o.fresh, "PathFilled says fresh");
        assertEq(o.hookQuote, o.v3Quote, "the probe's quote is the hook's");
        assertGt(o.firstOut, o.v3Quote);
        uint256 bps = (o.firstOut - o.v3Quote) * 1e4 / o.v3Quote;
        console2.log(zeroForOne ? "usdc-in" : "weth-in", usd);
        console2.log("  amountIn", amountIn);
        console2.log("  firstOut", o.firstOut);
        console2.log("  v3Quote ", o.v3Quote);
        console2.log("  first leg vs v3 quote, bps (floor)", bps);
        console2.log("  round trip loss (token A raw)", o.shortfall);
        console2.log("  gas", o.gas);
        assertEq(IERC20(a).balanceOf(address(probe)), balA - o.shortfall, "only the shortfall left the probe");
        assertEq(IERC20(b).balanceOf(address(probe)), 0, "no B left");
    }

    function test_fork_fresh_usdcIn_1k() public {
        _case(true, 1000);
    }

    function test_fork_fresh_usdcIn_3k() public {
        _case(true, 3000);
    }

    function test_fork_fresh_wethIn_1k() public {
        _case(false, 1000);
    }

    function test_fork_fresh_wethIn_3k() public {
        _case(false, 3000);
    }

    function test_fork_stale_revertsAndLeavesNothing() public {
        _pinBlock(fixture);
        for (uint256 d; d < 2; ++d) {
            bool zfo = d == 0;
            _fund(zfo);
            address a = zfo ? USDC : WETH;
            uint256 balA = IERC20(a).balanceOf(address(probe));
            Out memory o = _run(zfo, _amount(zfo, 1000), type(uint256).max);
            assertFalse(o.ok, "stale makers: the probe reverts");
            assertEq(bytes4(o.err), FlashProbe.NotMakerPath.selector);
            console2.log("stale revert, dir usdc-in?", zfo);
            assertEq(IERC20(a).balanceOf(address(probe)), balA);
        }
    }

    function test_fork_maxLossBoundaryExact() public {
        _applyOverrides(fixture);
        _fund(true);
        uint256 amountIn = _amount(true, 1000);
        uint256 snap = vm.snapshotState();
        Out memory first = _run(true, amountIn, type(uint256).max);
        assertTrue(first.ok);
        vm.revertToState(snap);
        Out memory exact = _run(true, amountIn, first.shortfall);
        assertTrue(exact.ok, "maxLoss equal to the loss passes");
        vm.revertToState(snap);
        Out memory under = _run(true, amountIn, first.shortfall - 1);
        assertFalse(under.ok);
        assertEq(bytes4(under.err), FlashProbe.LossTooHigh.selector);
    }

    function test_fork_noBalanceForTheShortfallReverts() public {
        _applyOverrides(fixture);
        uint256 amountIn = _amount(true, 1000);
        Out memory o = _run(true, amountIn, type(uint256).max); // the probe holds no USDC
        assertFalse(o.ok);
    }

    function test_fork_onlyTheOwner() public {
        _fund(true);
        vm.prank(address(0xBEEF));
        vm.expectRevert(FlashProbe.NotOwner.selector);
        probe.run(true, 1e6, 1e6);
        vm.prank(address(0xBEEF));
        vm.expectRevert(FlashProbe.NotOwner.selector);
        probe.sweep(USDC);
    }

    function test_fork_callbacksCannotBeCalledByOthers() public {
        vm.expectRevert(FlashProbe.NotPoolManager.selector);
        probe.unlockCallback("");
        vm.prank(address(POOL_MANAGER_ADDR()));
        vm.expectRevert(FlashProbe.NotInProgress.selector);
        probe.unlockCallback("");
        vm.expectRevert(FlashProbe.UnauthorizedV3Callback.selector);
        probe.uniswapV3SwapCallback(1, 1, "");
        // even the pool itself, outside a swap of the probe's own
        vm.prank(V3);
        vm.expectRevert(FlashProbe.UnauthorizedV3Callback.selector);
        probe.uniswapV3SwapCallback(1e6, 0, "");
    }

    function POOL_MANAGER_ADDR() internal pure returns (address) {
        return 0x000000000004444c5dc75cB358380D2e3dE08A90;
    }

    function test_fork_sweep() public {
        deal(USDC, address(probe), 5e6);
        deal(WETH, address(probe), 1 ether);
        uint256 u = IERC20(USDC).balanceOf(address(this));
        uint256 w = IERC20(WETH).balanceOf(address(this));
        probe.sweep(USDC);
        probe.sweep(WETH);
        assertEq(IERC20(USDC).balanceOf(address(this)) - u, 5e6);
        assertEq(IERC20(USDC).balanceOf(address(probe)), 0);
        assertEq(IERC20(WETH).balanceOf(address(probe)), 0);
        assertEq(IERC20(WETH).balanceOf(address(this)) - w, 1 ether);
    }
}
