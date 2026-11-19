// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ICuratedVault} from "../src/interfaces/ICuratedVault.sol";
import {VaultSetup} from "./utils/VaultSetup.sol";

/// @notice The EIP-712 values the keeper's tests (`keeper/tests/eip712.rs`) hold as constants,
/// computed here by the vault. If the intent's fields or the domain change, both sides fail.
contract KeeperVectorsTest is VaultSetup {
    bytes32 constant TYPEHASH = 0x7fed765014e77d1302f6041c61ad67c5cbb42cd1dd38763b5b819b2dfadae8a6;
    bytes32 constant STRUCT_HASH_PLAIN = 0xea2bd77941d3b8c0b5fee11a59c0ad9e2d17a33c0f1d9a1694929b2fde1878b4;
    bytes32 constant STRUCT_HASH_EVERYTHING = 0x091d2dcc6ddfcaa4bbcdacf05308b3f61831eed7e5b35116b55dd0fda8e2eb90;
    /// @dev The domain separator of chain 31337 and the vault below, as the keeper's test has it.
    address constant KEEPER_TEST_VAULT = 0xe5ABae01875D8Ad08336C09371E3A77d8D912800;
    bytes32 constant KEEPER_TEST_SEPARATOR = 0xe3efd5afc9ae3b32f3554b484a08575e1b6e496f6385a2b9cfbf33b866e15180;

    function setUp() public {
        _deployVault(false);
    }

    function _plain() internal pure returns (ICuratedVault.RebalanceIntent memory) {
        return ICuratedVault.RebalanceIntent({
            tickLower: 200_960,
            tickUpper: 201_560,
            boundMode: ICuratedVault.BoundMode.Centre,
            maxDeviationBps: 30,
            swapZeroForOne: false,
            swapAmountIn: 0,
            maxShortfallBps: 0,
            deadline: 1_794_874_319,
            nonce: 0
        });
    }

    function _everything() internal pure returns (ICuratedVault.RebalanceIntent memory) {
        return ICuratedVault.RebalanceIntent({
            tickLower: -887_270,
            tickUpper: -120,
            boundMode: ICuratedVault.BoundMode.Inside,
            maxDeviationBps: 25,
            swapZeroForOne: true,
            swapAmountIn: 5 ether,
            maxShortfallBps: 7,
            deadline: type(uint48).max,
            nonce: 42
        });
    }

    function _separator(uint256 chainId, address vault) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("CuratedVaultHook"),
                keccak256("1"),
                chainId,
                vault
            )
        );
    }

    function test_typehashAndStructHashes() public view {
        assertEq(hook.REBALANCE_INTENT_TYPEHASH(), TYPEHASH);
        assertEq(keccak256(abi.encode(TYPEHASH, _plain())), STRUCT_HASH_PLAIN);
        assertEq(keccak256(abi.encode(TYPEHASH, _everything())), STRUCT_HASH_EVERYTHING);
    }

    function test_digestIsSeparatorAndStructHash() public view {
        bytes32 separator = _separator(block.chainid, address(hook));
        assertEq(hook.hashIntent(_plain()), keccak256(abi.encodePacked(hex"1901", separator, STRUCT_HASH_PLAIN)));
        assertEq(
            hook.hashIntent(_everything()), keccak256(abi.encodePacked(hex"1901", separator, STRUCT_HASH_EVERYTHING))
        );
        assertEq(_separator(31337, KEEPER_TEST_VAULT), KEEPER_TEST_SEPARATOR);
    }
}
