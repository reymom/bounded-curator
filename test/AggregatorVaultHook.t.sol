// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {AggregatorVaultHook} from "../src/AggregatorVaultHook.sol";
import {BlockReference} from "../src/BlockReference.sol";
import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {AggregatorLib} from "../src/libraries/AggregatorLib.sol";
import {MockMaker} from "./mocks/MockMaker.sol";
import {AggregatorSetup} from "./utils/AggregatorSetup.sol";

/// @notice The aggregator vault's swap path on a local PoolManager with mock makers: the hook's
/// permissions, what a filled swap pays and receives, and what it refuses.
contract AggregatorVaultHookTest is AggregatorSetup {
    using TransientStateLibrary for IPoolManager;

    event HookSwap(PoolId indexed poolId, address indexed sender, int256 amount0, int256 amount1, uint24 swapFee);

    function setUp() public {
        _deployAggregator();
        _seed(alice);
    }

    //--------------//
    // Permissions  //
    //--------------//

    function test_permissions_theVaultsPlusBeforeSwapAndItsReturnDelta() public view {
        Hooks.Permissions memory p = vault.getHookPermissions();
        assertTrue(p.beforeInitialize && p.beforeAddLiquidity && p.beforeSwap && p.beforeSwapReturnDelta);
        assertFalse(p.afterInitialize || p.afterAddLiquidity || p.beforeRemoveLiquidity || p.afterRemoveLiquidity);
        assertFalse(p.afterSwap || p.beforeDonate || p.afterDonate || p.afterSwapReturnDelta);
        assertFalse(p.afterAddLiquidityReturnDelta || p.afterRemoveLiquidityReturnDelta);
        // The address carries exactly these.
        assertEq(uint160(address(vault)) & Hooks.ALL_HOOK_MASK, FLAGS);
    }

    function test_permissions_anAddressWithoutTheSwapFlags_isRefused() public {
        CuratedVaultHook.Params memory params = _params(blockRef, currency0, currency1);
        // The base vault's flags: mined for an address this contract cannot be deployed at.
        uint160 baseFlags = uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG);
        (address at, bytes32 salt) = _mine(baseFlags, params);
        vm.expectRevert(abi.encodeWithSelector(Hooks.HookAddressNotValid.selector, at));
        _create(params, salt);
    }

    function test_sizes_everyContractIsUnderTheLimit() public view {
        assertLt(address(vault).code.length, 24_576, "vault");
        assertLt(address(blockRef).code.length, 24_576, "block reference");
        assertLt(vm.getDeployedCode("AggregatorLib.sol:AggregatorLib").length, 24_576, "swap library");
    }

    //-----------------//
    // A filled swap   //
    //-----------------//

    // The block's reading is taken before these swaps, so they sell no dust: see the wake's tests.

    /// @dev Currency0 in: the swapper sells "USDC" for "WETH". The whole size goes to the maker
    /// with the best quote, the PoolManager pays the maker and is paid by it, and the vault ends
    /// with no balance open.
    function test_fill_zeroForOne_theBestMakerFillsAndTheDeltasClose() public {
        _readFirst();
        uint256 amountIn = 1_800e6;
        uint256 expected = amountIn * 1e18 / makers[0].ask();
        uint256 makerIn = token0.balanceOf(address(makers[0]));
        uint256 makerOut = token1.balanceOf(address(makers[0]));
        uint256 swapperIn = token0.balanceOf(address(this));
        uint256 swapperOut = token1.balanceOf(address(this));
        uint256 managerIn = token0.balanceOf(address(manager));
        uint256 managerOut = token1.balanceOf(address(manager));
        uint160 price = _poolPrice();

        vm.expectEmit(address(vault));
        emit HookSwap(poolKey.toId(), address(swapRouter), -int256(amountIn), int256(_net(expected)), 100);
        BalanceDelta delta = _swap(true, amountIn);

        assertEq(delta.amount0(), -int256(amountIn), "swapper pays the input");
        assertEq(delta.amount1(), int256(_net(expected)), "swapper receives the maker's quote less the share");
        assertEq(swapperIn - token0.balanceOf(address(this)), amountIn);
        assertEq(token1.balanceOf(address(this)) - swapperOut, _net(expected));
        assertEq(token0.balanceOf(address(makers[0])) - makerIn, amountIn, "maker paid");
        assertEq(makerOut - token1.balanceOf(address(makers[0])), expected, "maker delivered");
        assertEq(token0.balanceOf(address(manager)), managerIn, "the input is not at the PoolManager");
        assertEq(token1.balanceOf(address(manager)) - managerOut, expected - _net(expected), "the depositors' share is");
        assertEq(_poolPrice(), price, "the curve did not trade");
        assertEq(makers[0].swaps(), 1);
        assertEq(_swapsOf(1, MAKERS), 0);
    }

    function test_fill_oneForZero_theBestMakerFillsAndTheDeltasClose() public {
        _readFirst();
        uint256 amountIn = 1 ether;
        uint256 expected = amountIn * makers[0].bid() / 1e18;
        uint256 swapperOut = token0.balanceOf(address(this));
        uint256 managerIn = token1.balanceOf(address(manager));
        uint256 managerOut = token0.balanceOf(address(manager));

        vm.expectEmit(address(vault));
        emit HookSwap(poolKey.toId(), address(swapRouter), int256(_net(expected)), -int256(amountIn), 100);
        BalanceDelta delta = _swap(false, amountIn);

        assertEq(delta.amount1(), -int256(amountIn));
        assertEq(delta.amount0(), int256(_net(expected)));
        assertEq(token0.balanceOf(address(this)) - swapperOut, _net(expected));
        assertEq(token1.balanceOf(address(manager)), managerIn);
        assertEq(token0.balanceOf(address(manager)) - managerOut, expected - _net(expected));
        assertEq(makers[0].lastAmountIn(), amountIn);
    }

    /// @dev The vault holds nothing of a swap: its token balances and its idle account are as before.
    function test_fill_theVaultHoldsNothingOfTheSwap() public {
        (uint256 idle0, uint256 idle1) = vault.idleBalances();
        uint256 held0 = token0.balanceOf(address(vault));
        uint256 held1 = token1.balanceOf(address(vault));
        _swap(true, 1_800e6);
        _swap(false, 1 ether);

        (uint256 idle0After, uint256 idle1After) = vault.idleBalances();
        assertEq(idle0After, idle0);
        assertEq(idle1After, idle1);
        assertEq(token0.balanceOf(address(vault)), held0);
        assertEq(token1.balanceOf(address(vault)), held1);
    }

    //-----------//
    // Refusals  //
    //-----------//

    /// @dev Two makers are silent: the reference has no quorum, and nothing reverts. Uniswap v3 fills
    /// the whole input and the pool's position does not move.
    function test_noReading_aSwapOfABlockWithoutOneGoesToUniswapV3() public {
        makers[0].setSizeLimit(1);
        makers[1].setSizeLimit(1);
        uint160 price = _poolPrice();
        BalanceDelta delta = _swap(true, 1_800e6);
        assertEq(_received(delta, true), _v3Out(true, 1_800e6));
        assertEq(_poolPrice(), price);
        assertEq(v3.swaps(), 1, "the quote moves nothing; the swap is one");
    }

    /// @dev A reading of an earlier block is not one.
    function test_noReading_aSwapOnAnEarlierBlocksReadingGoesToUniswapV3() public {
        _swap(true, 1_800e6);
        vm.roll(block.number + 1);
        makers[0].setSizeLimit(1);
        makers[1].setSizeLimit(1);
        BalanceDelta delta = _swap(true, 1_800e6);
        assertEq(_received(delta, true), _v3Out(true, 1_800e6));
    }

    function test_refuses_aSwapThatNamesItsOutput() public {
        vm.expectRevert(_hookRevert(abi.encodeWithSelector(AggregatorLib.ExactOutputNotSupported.selector)));
        swapRouter.swap(
            poolKey,
            SwapParams(true, int256(1 ether), TickMath.MIN_SQRT_PRICE + 1),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
    }

    function test_refuses_aMakerLegFromAnyoneButTheVault() public {
        (bool ok, bytes memory ret) = address(vault)
            .call(
                abi.encodeWithSelector(
                    AggregatorLib.leg.selector, manager, address(makers[0]), currency0, currency1, 1, 0
                )
            );
        assertFalse(ok);
        assertEq(bytes4(ret), CuratedVaultHook.OnlySelf.selector);
    }

    function test_refuses_beforeSwapFromAnyoneButThePoolManager() public {
        vm.expectRevert();
        vault.beforeSwap(address(this), poolKey, SwapParams(true, -1, TickMath.MIN_SQRT_PRICE + 1), "");
    }

    //----------//
    // Helpers  //
    //----------//

    function _mine(uint160 flags, CuratedVaultHook.Params memory params) internal view returns (address, bytes32) {
        return _find(flags, _constructorArgs(params));
    }
}
