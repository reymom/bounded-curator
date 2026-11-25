// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2, Vm} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PropAmmReference} from "../src/PropAmmReference.sol";
import {IPropAMM} from "../src/interfaces/IPropAMM.sol";
import {UnlockProbe} from "../script/probe/UnlockProbe.sol";
import {TitanFixture} from "./utils/TitanFixture.sol";

/// @dev Sells to one maker inside the lock with the PoolManager as the recipient of what the maker pays.
contract RecipientProbe is IUnlockCallback {
    IPoolManager constant PM = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    function sellTo(address venue, uint256 dust) external returns (bool filled, uint256 pmReceived) {
        (filled, pmReceived) = abi.decode(PM.unlock(abi.encode(venue, dust)), (bool, uint256));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (address venue, uint256 dust) = abi.decode(data, (address, uint256));
        uint256 before = IERC20(USDC).balanceOf(address(PM));
        bool filled;
        try this.sale(venue, dust) {
            filled = true;
        } catch {}
        return abi.encode(filled, IERC20(USDC).balanceOf(address(PM)) - before);
    }

    function sale(address venue, uint256 dust) external {
        require(msg.sender == address(this));
        IERC20(WETH).transfer(venue, dust);
        IPropAMM(venue).swap(WETH, USDC, dust, 1, address(PM), block.timestamp);
    }
}

/// @notice The unlock probe on the builder's prepared state (block 26,431,093), and which makers accept
/// the PoolManager as the recipient of a sale.
contract UnlockProbeForkTest is TitanFixture {
    string constant FIXTURE = "test/fixtures/titan_26431093.json";
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    string[7] NAMES = ["Stelaxis", "Goliath", "Bebop", "ElZorro", "Metric", "Kipseli", "Tempest"];

    function _fork() internal returns (Fixture memory fixture, PropAmmReference ref) {
        fixture = _loadFixture(FIXTURE);
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);
        // The deployed reference does not exist at this block; this is the same one: the nine venues and
        // the same configuration.
        address[] memory list = new address[](9);
        list[0] = 0x77047Af6CD8f7f84d96A020a2833d24916b75FDE;
        list[1] = 0x4367985A63063fc970b009c6E599e9225181f551;
        list[2] = 0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a;
        list[3] = 0x20861433D9119B866EEB398cb1ad46652A3cF953;
        list[4] = 0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3;
        list[5] = 0x99Ab7c1C5eab47801F7937075998527a550fbA8a;
        list[6] = 0x71e790dd841c8A9061487cb3E78C288E75cE0B3d;
        list[7] = 0x5979458912F80B96d30D4220af8E2e4925A33320;
        list[8] = 0x00000003f1ec2379e79F58E12EC6C4F51Ee92149;
        ref = new PropAmmReference(WETH, USDC, 1e18, list, PropAmmReference.Config(50, 3, 350_000));
    }

    function test_fork_probeInsideUnlock() public {
        (Fixture memory fixture, PropAmmReference ref) = _fork();
        uint256 g = gasleft();
        UnlockProbe probe = new UnlockProbe(ref);
        console2.log("deploy gas", g - gasleft());
        console2.log("deployed code bytes", address(probe).code.length);
        deal(WETH, address(probe), 0.001 ether);
        _applyOverrides(fixture);

        vm.recordLogs();
        g = gasleft();
        probe.probe(0.00005 ether, 82_500);
        console2.log("probe call gas (internal)", g - gasleft());

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(probe) && logs[i].topics[0] == UnlockProbe.UnlockProbed.selector) {
                (uint256 mask, bool formed, uint256 mid, uint256 used, uint256 cbGas) =
                    abi.decode(logs[i].data, (uint256, bool, uint256, uint256, uint256));
                console2.log("woken mask", mask);
                console2.log("formed", formed);
                console2.log("mid (1e18, raw)", mid);
                console2.log("venues used", used);
                console2.log("callback gas", cbGas);
                assertEq(mask, 127, "all seven sales fill");
                assertTrue(formed);
                assertGe(used, 3);
                seen = true;
            }
        }
        assertTrue(seen);
        assertEq(IERC20(WETH).balanceOf(address(probe)), 0.001 ether - 7 * 0.00005 ether);
        assertGt(IERC20(USDC).balanceOf(address(probe)), 0);
    }

    function test_fork_probeDoesNotRevertWithoutAReference() public {
        // Without the builder's prepared state the quotes are stale and the reference does not form.
        (, PropAmmReference ref) = _fork();
        UnlockProbe probe = new UnlockProbe(ref);
        deal(WETH, address(probe), 0.001 ether);
        vm.recordLogs();
        probe.probe(0.00005 ether, 82_500);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(probe)) {
                (uint256 mask, bool formed,,,) = abi.decode(logs[i].data, (uint256, bool, uint256, uint256, uint256));
                console2.log("stale state: woken mask", mask);
                console2.log("stale state: formed", formed);
            }
        }
    }

    function test_fork_onlyTheOwnerCanProbeOrSweep() public {
        (, PropAmmReference ref) = _fork();
        UnlockProbe probe = new UnlockProbe(ref);
        deal(WETH, address(probe), 1 ether);
        vm.prank(address(0xBEEF));
        vm.expectRevert(UnlockProbe.NotOwner.selector);
        probe.probe(1, 1);
        vm.prank(address(0xBEEF));
        vm.expectRevert(UnlockProbe.NotOwner.selector);
        probe.sweep(WETH);
        vm.expectRevert(UnlockProbe.NotPoolManager.selector);
        probe.unlockCallback("");
        uint256 before = IERC20(WETH).balanceOf(address(this));
        probe.sweep(WETH);
        assertEq(IERC20(WETH).balanceOf(address(this)) - before, 1 ether);
        assertEq(IERC20(WETH).balanceOf(address(probe)), 0);
    }

    /// @dev Open question 3, on the fork only: does each maker pay out when the PoolManager is the recipient?
    function test_fork_whichMakersAcceptThePoolManagerAsRecipient() public {
        (Fixture memory fixture,) = _fork();
        RecipientProbe rp = new RecipientProbe();
        deal(WETH, address(rp), 1 ether);
        _applyOverrides(fixture);
        address[7] memory m = new UnlockProbe(PropAmmReference(address(0))).makers();
        for (uint256 i; i < 7; ++i) {
            uint256 snap = vm.snapshotState();
            (bool filled, uint256 received) = rp.sellTo(m[i], 0.00005 ether);
            console2.log(NAMES[i], filled ? "accepts PoolManager as recipient" : "refuses", received);
            vm.revertToState(snap);
        }
    }
}
