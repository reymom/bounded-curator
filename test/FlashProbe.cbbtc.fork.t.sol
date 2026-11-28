// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AggregatorVaultHook} from "../src/AggregatorVaultHook.sol";
import {BlockReference} from "../src/BlockReference.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {FlashProbe} from "../script/probe/FlashProbe.sol";
import {DeployPair} from "./AggregatorMultiPair.fork.t.sol";
import {TitanFixture} from "./utils/TitanFixture.sol";

interface IV3Spot {
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
}

/// @notice FlashProbe on the USDC/cbBTC vault, deployed by the script's own `USDC_CBBTC` preset on a mainnet fork at
/// the block before the one Titan prepared state for (`titan_26493826.json`). The pair has a hookless v4 venue
/// that pays more than the v3 0.3% pool, so a fallback to it must not pass for a fill by the makers.
contract FlashProbeUsdcCbbtcForkTest is TitanFixture {
    string constant FIXTURE = "test/fixtures/titan_26493826.json";
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address constant V3 = 0x4548280AC92507C9092a511C7396Cbea78FA9E49;
    uint256 constant GAS_LIMIT = 8_000_000;
    bytes32 constant PATH_FILLED = keccak256("PathFilled(bytes32,address,uint8,uint256,uint256)");

    Fixture fixture;
    DeployPair script;
    AggregatorVaultHook vault;
    FlashProbe probe;
    uint24 v4Fee;
    int24 v4Spacing;

    function setUp() public {
        fixture = _loadFixture(vm.envOr("FLASH_FIXTURE", FIXTURE));
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);
        script = new DeployPair();
        script.setPair("USDC_CBBTC");
        Deploy.Pair memory info = script.pair();
        (v4Fee, v4Spacing) = (info.v4Fee, info.v4TickSpacing);
        PropAmmReference ref = script.deployAggregatorReference();
        (, vault) = script.deployAggregator(address(script), ref);
        probe = new FlashProbe(address(vault), V3, v4Fee, v4Spacing);
    }

    /// @dev cbBTC raw units worth `usd` dollars at the v3 pool's spot (token0 USDC, token1 cbBTC).
    function _cbbtcFor(uint256 usd) internal view returns (uint256) {
        (uint160 sqrtP,,,,,,) = IV3Spot(V3).slot0();
        return usd * 1e6 * (uint256(sqrtP) * uint256(sqrtP) / (1 << 96)) / (1 << 96);
    }

    function _amount(bool zeroForOne, uint256 usd) internal view returns (uint256) {
        return zeroForOne ? usd * 1e6 : _cbbtcFor(usd);
    }

    struct Out {
        bool ok;
        bytes err;
        uint256 gas;
        uint256 v3Quote;
        uint256 firstOut;
        uint256 shortfall;
        uint256 v4Quote;
        uint8 venue;
        uint256 hookV3;
        uint256 hookV4;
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
                (,, o.v3Quote, o.firstOut,, o.shortfall) =
                    abi.decode(logs[i].data, (bool, uint256, uint256, uint256, uint256, uint256));
            }
            if (logs[i].emitter == address(probe) && logs[i].topics[0] == FlashProbe.V4Quoted.selector) {
                o.v4Quote = abi.decode(logs[i].data, (uint256));
            }
            if (logs[i].emitter == address(vault) && logs[i].topics[0] == PATH_FILLED) {
                (o.venue, o.hookV3, o.hookV4) = abi.decode(logs[i].data, (uint8, uint256, uint256));
            }
        }
    }

    function _fund(bool zeroForOne) internal {
        // The loss budget, token A: 100 USDC or 0.002 cbBTC.
        deal(zeroForOne ? USDC : CBBTC, address(probe), zeroForOne ? 100e6 : 0.002e8);
    }

    function _case(bool zeroForOne, uint256 usd) internal {
        _applyOverrides(fixture);
        _fund(zeroForOne);
        uint256 amountIn = _amount(zeroForOne, usd);
        address a = zeroForOne ? USDC : CBBTC;
        address b = zeroForOne ? CBBTC : USDC;
        uint256 balA = IERC20(a).balanceOf(address(probe));
        Out memory o = _run(zeroForOne, amountIn, type(uint256).max);
        if (!o.ok) console2.logBytes(o.err);
        assertTrue(o.ok, "the probe fills through the makers");
        assertEq(o.venue, 0, "PathFilled says makers");
        assertEq(o.hookV3, o.v3Quote, "the probe's v3 quote is the hook's");
        assertEq(o.hookV4, o.v4Quote, "the probe's v4 quote is the hook's");
        assertGt(o.v4Quote, 0, "the hookless v4 venue answers");
        uint256 best = o.v4Quote > o.v3Quote ? o.v4Quote : o.v3Quote;
        assertGt(o.firstOut, best);
        console2.log(zeroForOne ? "usdc-in" : "cbbtc-in", usd);
        console2.log("  firstOut", o.firstOut);
        console2.log("  v3Quote ", o.v3Quote);
        console2.log("  v4Quote ", o.v4Quote);
        console2.log("  vs best of the two, bps (floor)", (o.firstOut - best) * 1e4 / best);
        console2.log("  round trip loss (token A raw)", o.shortfall);
        console2.log("  gas", o.gas);
        assertEq(IERC20(a).balanceOf(address(probe)), balA - o.shortfall, "only the shortfall left the probe");
        assertEq(IERC20(b).balanceOf(address(probe)), 0, "no B left");
    }

    function test_fork_cbbtc_fresh_usdcIn_10k() public {
        _case(true, 10_000);
    }

    function test_fork_cbbtc_fresh_cbbtcIn_10k() public {
        _case(false, 10_000);
    }

    /// @dev Stale makers: the hook falls back to the better of the two Uniswap pools and pays exactly that, which
    /// is more than the v3 quote when the v4 pool is better. The probe must not take that for a fill.
    function test_fork_cbbtc_stale_revertsEvenWhenV4PaysMoreThanV3() public {
        _pinBlock(fixture);
        bool sawV4Better;
        for (uint256 d; d < 2; ++d) {
            bool zfo = d == 0;
            _fund(zfo);
            address a = zfo ? USDC : CBBTC;
            uint256 balA = IERC20(a).balanceOf(address(probe));
            Out memory o = _run(zfo, _amount(zfo, 10_000), type(uint256).max);
            assertFalse(o.ok, "stale makers: the probe reverts");
            assertEq(bytes4(o.err), FlashProbe.NotMakerPath.selector);
            bytes memory args = new bytes(o.err.length - 4);
            for (uint256 i; i < args.length; ++i) {
                args[i] = o.err[i + 4];
            }
            (uint256 firstOut, uint256 baseline) = abi.decode(args, (uint256, uint256));
            assertLe(firstOut, baseline, "the hook paid no more than the baseline");
            if (baseline > 0) sawV4Better = true;
            assertEq(IERC20(a).balanceOf(address(probe)), balA);
        }
        assertTrue(sawV4Better);
    }

    function test_fork_cbbtc_constructorChecksThePoolsTokens() public {
        vm.expectRevert(
            abi.encodeWithSelector(FlashProbe.PoolMismatch.selector, 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640)
        );
        new FlashProbe(address(vault), 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640, v4Fee, v4Spacing);
    }
}
