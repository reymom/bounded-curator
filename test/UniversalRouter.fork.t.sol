// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import {Deploy} from "../script/Deploy.s.sol";
import {IPermit2, IUniversalRouter, Swap} from "../script/Swap.s.sol";
import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";

/// @notice Uniswap's own Universal Router swaps on the vault's pool with nothing special: the hook
/// has no swap callbacks, so the pool is a plain v4 pool to a router.
contract UniversalRouterForkTest is Test {
    using StateLibrary for IPoolManager;

    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    uint256 constant FORK_BLOCK = 26_431_092;

    Deploy script;
    Swap swapper;
    CuratedVaultHook hook;
    address trader = makeAddr("trader");

    function setUp() public {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), FORK_BLOCK);
        script = new Deploy();
        swapper = new Swap();
        (, hook) = script.deploy(address(script));

        address lp = makeAddr("lp");
        deal(USDC, lp, 1_000_000e6);
        deal(WETH, lp, 1_000 ether);
        vm.startPrank(lp);
        IERC20(USDC).approve(address(hook), type(uint256).max);
        IERC20(WETH).approve(address(hook), type(uint256).max);
        hook.deposit(1e15, type(uint256).max, type(uint256).max, lp);
        vm.stopPrank();

        deal(USDC, trader, 10_000e6);
        deal(WETH, trader, 10 ether);
    }

    function _swap(bool zeroForOne, uint128 amountIn) internal returns (uint256 paid, uint256 received) {
        (address tokenIn, address tokenOut) = zeroForOne ? (USDC, WETH) : (WETH, USDC);
        uint256 in0 = IERC20(tokenIn).balanceOf(trader);
        uint256 out0 = IERC20(tokenOut).balanceOf(trader);
        (bytes memory commands, bytes[] memory inputs) = swapper.encode(hook.poolKey(), zeroForOne, amountIn, 1);
        vm.startPrank(trader);
        IERC20(tokenIn).approve(swapper.PERMIT2(), type(uint256).max);
        IPermit2(swapper.PERMIT2())
            .approve(tokenIn, swapper.UNIVERSAL_ROUTER(), type(uint160).max, uint48(block.timestamp + 1 days));
        IUniversalRouter(swapper.UNIVERSAL_ROUTER()).execute(commands, inputs, block.timestamp + 300);
        vm.stopPrank();
        paid = in0 - IERC20(tokenIn).balanceOf(trader);
        received = IERC20(tokenOut).balanceOf(trader) - out0;
    }

    function test_fork_universalRouterSwapsOnThePool_bothWays() public {
        IPoolManager manager = IPoolManager(script.POOL_MANAGER());
        (uint160 start,,,) = manager.getSlot0(hook.poolId());

        // USDC in: the pool holds more currency0, so its price (currency1 per currency0) falls.
        (uint256 paid, uint256 received) = _swap(true, 100e6);
        assertEq(paid, 100e6);
        assertGt(received, 0);
        (uint160 afterBuy,,,) = manager.getSlot0(hook.poolId());
        assertLt(afterBuy, start);

        (paid, received) = _swap(false, uint128(received));
        assertGt(received, 99e6);
        (uint160 afterSell,,,) = manager.getSlot0(hook.poolId());
        assertGt(afterSell, afterBuy);
    }
}
