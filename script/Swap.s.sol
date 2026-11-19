// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IV4Router} from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";

import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";

interface IUniversalRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

interface IPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
    function allowance(address user, address token, address spender)
        external
        view
        returns (uint160 amount, uint48 expiration, uint48 nonce);
}

/// @notice Swaps on the vault's pool through Uniswap's Universal Router, the way a wallet or an
/// aggregator reaches a v4 pool: Permit2 for the allowance, one `V4_SWAP` command.
/// @dev `HOOK`, `ZERO_FOR_ONE`, `AMOUNT_IN` and optionally `MIN_OUT` from the environment.
contract Swap is Script {
    address public constant UNIVERSAL_ROUTER = 0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af;
    address public constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    uint8 internal constant V4_SWAP = 0x10;

    function run() external {
        CuratedVaultHook hook = CuratedVaultHook(vm.envAddress("HOOK"));
        bool zeroForOne = vm.envBool("ZERO_FOR_ONE");
        uint128 amountIn = uint128(vm.envUint("AMOUNT_IN"));
        uint128 minOut = uint128(vm.envOr("MIN_OUT", uint256(0)));
        PoolKey memory key = hook.poolKey();
        address tokenIn = Currency.unwrap(zeroForOne ? key.currency0 : key.currency1);

        vm.startBroadcast();
        if (IERC20(tokenIn).allowance(msg.sender, PERMIT2) < amountIn) {
            IERC20(tokenIn).approve(PERMIT2, type(uint256).max);
        }
        (uint160 allowed, uint48 expiration,) = IPermit2(PERMIT2).allowance(msg.sender, tokenIn, UNIVERSAL_ROUTER);
        if (allowed < amountIn || expiration <= block.timestamp) {
            IPermit2(PERMIT2).approve(tokenIn, UNIVERSAL_ROUTER, type(uint160).max, uint48(block.timestamp + 1 days));
        }
        (bytes memory commands, bytes[] memory inputs) = encode(key, zeroForOne, amountIn, minOut);
        IUniversalRouter(UNIVERSAL_ROUTER).execute(commands, inputs, block.timestamp + 300);
        vm.stopBroadcast();
        console2.log("swapped through the Universal Router; amount in:", amountIn);
    }

    /// @notice The Universal Router call for an exact-input swap on one v4 pool: swap, pay what is
    /// owed, take what is due.
    function encode(PoolKey memory key, bool zeroForOne, uint128 amountIn, uint128 minOut)
        public
        pure
        returns (bytes memory commands, bytes[] memory inputs)
    {
        (Currency currencyIn, Currency currencyOut) =
            zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        bytes memory actions =
            abi.encodePacked(uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE_ALL));
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(IV4Router.ExactInputSingleParams(key, zeroForOne, amountIn, minOut, ""));
        params[1] = abi.encode(currencyIn, uint256(amountIn));
        params[2] = abi.encode(currencyOut, uint256(minOut));
        commands = abi.encodePacked(V4_SWAP);
        inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
    }
}
