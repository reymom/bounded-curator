// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

/// @notice Loads a fixture written by `script/fetch_fixture.py` and replays Titan's state overrides
/// on a fork of the parent block, pinned to the block and time the overrides target.
abstract contract TitanFixture is Test {
    struct Fixture {
        string json;
        uint256 forkBlock;
        uint256 forkBlockTime;
        uint256 targetBlock;
        uint256 targetTime;
    }

    function _loadFixture(string memory path) internal view returns (Fixture memory f) {
        f.json = vm.readFile(path);
        f.forkBlock = vm.parseJsonUint(f.json, ".forkBlock");
        f.forkBlockTime = vm.parseJsonUint(f.json, ".forkBlockTime");
        f.targetBlock = vm.parseJsonUint(f.json, ".targetBlock");
        f.targetTime = vm.parseJsonUint(f.json, ".targetTime");
    }

    /// @dev The stale case: the target block and time, on the parent block's state.
    function _pinBlock(Fixture memory f) internal {
        vm.roll(f.targetBlock);
        vm.warp(f.targetTime);
    }

    /// @dev Titan's overrides, then the target block and time.
    function _applyOverrides(Fixture memory f) internal {
        // `state` replaces an account's whole storage, which no cheatcode reproduces.
        assertEq(vm.parseJsonAddressArray(f.json, ".fullStateAccounts").length, 0, "fixture has full-state overrides");

        address[] memory accounts = vm.parseJsonAddressArray(f.json, ".storage.accounts");
        bytes32[] memory slots = vm.parseJsonBytes32Array(f.json, ".storage.slots");
        bytes32[] memory values = vm.parseJsonBytes32Array(f.json, ".storage.values");
        for (uint256 i; i < accounts.length; ++i) {
            vm.store(accounts[i], slots[i], values[i]);
        }

        accounts = vm.parseJsonAddressArray(f.json, ".balances.accounts");
        uint256[] memory amounts = vm.parseJsonUintArray(f.json, ".balances.values");
        for (uint256 i; i < accounts.length; ++i) {
            vm.deal(accounts[i], amounts[i]);
        }

        accounts = vm.parseJsonAddressArray(f.json, ".nonces.accounts");
        amounts = vm.parseJsonUintArray(f.json, ".nonces.values");
        for (uint256 i; i < accounts.length; ++i) {
            vm.setNonceUnsafe(accounts[i], uint64(amounts[i]));
        }

        accounts = vm.parseJsonAddressArray(f.json, ".code.accounts");
        bytes[] memory code = vm.parseJsonBytesArray(f.json, ".code.values");
        for (uint256 i; i < accounts.length; ++i) {
            vm.etch(accounts[i], code[i]);
        }

        _pinBlock(f);
    }
}
