// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PokeProbe} from "../script/probe/PokeProbe.sol";
import {TitanFixture} from "./utils/TitanFixture.sol";

/// @notice PokeProbe where the makers are fresh (the builder's prepared state, block 26,431,093) and where they are stale.
contract PokeProbeForkTest is TitanFixture {
    string constant FIXTURE = "test/fixtures/titan_26431093.json";
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    function _makers() internal pure returns (address[] memory m) {
        m = new address[](5);
        m[0] = 0x4367985A63063fc970b009c6E599e9225181f551; // Goliath
        m[1] = 0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a; // Bebop
        m[2] = 0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3; // El Zorro
        m[3] = 0x71e790dd841c8A9061487cb3E78C288E75cE0B3d; // Kipseli
        m[4] = 0x00000003f1ec2379e79F58E12EC6C4F51Ee92149; // Tempest
    }

    function _run(bool fresh) internal returns (uint256 filledCount, PokeProbe probe) {
        Fixture memory fixture = _loadFixture(FIXTURE);
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);
        probe = new PokeProbe();
        deal(WETH, address(probe), 0.001 ether);
        if (fresh) _applyOverrides(fixture);
        vm.recordLogs();
        probe.poke(_makers(), 0.00005 ether);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(probe)) {
                (bool filled, uint256 out) = abi.decode(logs[i].data, (bool, uint256));
                console2.log(fresh ? "fresh" : "stale", filled, out);
                if (filled) {
                    assertGt(out, 0);
                    ++filledCount;
                } else {
                    assertEq(out, 0);
                }
            }
        }
    }

    function test_fork_fillsWhereTheMakersAreFresh() public {
        (uint256 n, PokeProbe probe) = _run(true);
        assertGe(n, 4, "most makers fill on the prepared state");
        assertEq(IERC20(WETH).balanceOf(address(probe)), 0.001 ether - n * 0.00005 ether);
        assertGt(IERC20(USDC).balanceOf(address(probe)), 0);
    }

    function test_fork_failsCleanlyWhereTheMakersAreStale() public {
        (uint256 n, PokeProbe probe) = _run(false);
        assertEq(n, 0, "stale makers refuse");
        assertEq(IERC20(WETH).balanceOf(address(probe)), 0.001 ether, "nothing left the contract");
    }

    function _probeAt(bool fresh) internal returns (PokeProbe probe) {
        Fixture memory fixture = _loadFixture(FIXTURE);
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);
        probe = new PokeProbe();
        deal(WETH, address(probe), 0.001 ether);
        if (fresh) _applyOverrides(fixture);
    }

    function test_fork_pokeAtLeastRevertsWhereTheMakersAreStale() public {
        PokeProbe probe = _probeAt(false);
        vm.expectRevert(abi.encodeWithSelector(PokeProbe.TooFewFills.selector, 0, 3));
        probe.pokeAtLeast(_makers(), 0.00005 ether, 3);
        assertEq(IERC20(WETH).balanceOf(address(probe)), 0.001 ether, "nothing left the contract");
    }

    function test_fork_pokeAtLeastFillsWhereTheMakersAreFresh() public {
        PokeProbe probe = _probeAt(true);
        probe.pokeAtLeast(_makers(), 0.00005 ether, 3);
        assertLe(IERC20(WETH).balanceOf(address(probe)), 0.001 ether - 3 * 0.00005 ether);
        assertGt(IERC20(USDC).balanceOf(address(probe)), 0);
    }

    function test_fork_onlyTheOwnerPokesOrSweeps() public {
        Fixture memory fixture = _loadFixture(FIXTURE);
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);
        PokeProbe probe = new PokeProbe();
        deal(WETH, address(probe), 1 ether);
        vm.prank(address(0xBEEF));
        vm.expectRevert(PokeProbe.NotOwner.selector);
        probe.poke(_makers(), 1);
        vm.prank(address(0xBEEF));
        vm.expectRevert(PokeProbe.NotOwner.selector);
        probe.pokeAtLeast(_makers(), 1, 0);
        vm.prank(address(0xBEEF));
        vm.expectRevert(PokeProbe.NotOwner.selector);
        probe.sweep(WETH);
        vm.expectRevert(PokeProbe.OnlySelf.selector);
        probe.sale(address(1), 1);
        probe.sweep(WETH);
        assertEq(IERC20(WETH).balanceOf(address(probe)), 0);
    }
}
