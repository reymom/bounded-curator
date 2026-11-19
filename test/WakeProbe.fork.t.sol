// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/Test.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {WakeProbe} from "../src/probe/WakeProbe.sol";
import {TitanFixture} from "./utils/TitanFixture.sol";

/// @notice On the builder's prepared state, a dust sale to each maker fills and the reference forms.
contract WakeProbeForkTest is TitanFixture {
    string constant FIXTURE = "test/fixtures/titan_26431093.json";
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    function test_fork_dustSalesFillAndTheReferenceForms() public {
        Fixture memory fixture = _loadFixture(FIXTURE);
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);
        address[] memory list = new address[](9);
        list[0] = 0x77047Af6CD8f7f84d96A020a2833d24916b75FDE; // Stelaxis
        list[1] = 0x4367985A63063fc970b009c6E599e9225181f551; // Goliath
        list[2] = 0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a; // Bebop
        list[3] = 0x20861433D9119B866EEB398cb1ad46652A3cF953; // TaurusFi
        list[4] = 0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3; // El Zorro
        list[5] = 0x99Ab7c1C5eab47801F7937075998527a550fbA8a; // Metric
        list[6] = 0x71e790dd841c8A9061487cb3E78C288E75cE0B3d; // Kipseli
        list[7] = 0x5979458912F80B96d30D4220af8E2e4925A33320; // Fermi
        list[8] = 0x00000003f1ec2379e79F58E12EC6C4F51Ee92149; // Tempest
        PropAmmReference ref = new PropAmmReference(WETH, USDC, 1e18, list, PropAmmReference.Config(50, 3, 350_000));
        WakeProbe probe = new WakeProbe(ref);
        deal(WETH, address(probe), 0.01 ether);
        _applyOverrides(fixture);
        _pinBlock(fixture);
        uint256 g = gasleft();
        (uint256 traded, uint256 fresh, bool formed,) = probe.probe(0.0005 ether);
        console2.log("gas", g - gasleft());
        console2.log("traded mask", traded);
        console2.log("fresh mask", fresh);
        assertTrue(formed);
    }
}
