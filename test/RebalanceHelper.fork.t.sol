// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {ICuratedVault} from "../src/interfaces/ICuratedVault.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {ReferencePrice} from "../src/libraries/ReferencePrice.sol";
import {RebalanceHelper} from "../src/periphery/RebalanceHelper.sol";
import {TitanFixture} from "./utils/TitanFixture.sol";
import {VaultSetup} from "./utils/VaultSetup.sol";

/// @notice The helper on a mainnet fork: the deployed PoolManager, a new USDC/WETH pool, the
/// reference reading five router venues on Titan's state. The helper reads the venues and the
/// vault reads them again in the same transaction.
/// @dev Needs an archive RPC until Foundry has cached the pinned block; see the README.
contract RebalanceHelperForkTest is TitanFixture, VaultSetup {
    using StateLibrary for IPoolManager;

    string constant FIXTURE = "test/fixtures/titan_26431093.json";
    address constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    /// @dev What the five venues give on this fixture: 1,816.9935 USDC per WETH.
    uint256 constant FIXTURE_MID = 1_816_993_500;

    event InventorySwapped(
        bytes32 indexed intentHash,
        address indexed venue,
        bool zeroForOne,
        uint256 amountIn,
        uint256 amountOut,
        uint256 quote,
        uint256 floor
    );

    Fixture fixture;
    PropAmmReference reference5;
    RebalanceHelper helper;
    address keeper = bob;

    function setUp() public {
        fixture = _loadFixture(FIXTURE);
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);

        address[] memory venues = new address[](5);
        venues[0] = 0x77047Af6CD8f7f84d96A020a2833d24916b75FDE; // Stelaxis
        venues[1] = 0x4367985A63063fc970b009c6E599e9225181f551; // Goliath
        venues[2] = 0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a; // Bebop
        venues[3] = 0x20861433D9119B866EEB398cb1ad46652A3cF953; // TaurusFi
        venues[4] = 0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3; // El Zorro
        reference5 = new PropAmmReference(WETH, USDC, 1 ether, venues, PropAmmReference.Config(50, 3, 350_000));

        manager = IPoolManager(POOL_MANAGER);
        currency0 = Currency.wrap(USDC);
        currency1 = Currency.wrap(WETH);
        curator = vm.addr(curatorKey);
        hook = _deployHook(manager, reference5, address(this), curator, currency0, currency1);
        poolKey = hook.poolKey();
        int24 centre = _refTick(FIXTURE_MID);
        hook.initializePool(hook.referenceSqrtPriceX96(FIXTURE_MID), centre - HALF_WIDTH, centre + HALF_WIDTH);
        helper = new RebalanceHelper(hook);

        swapRouter = new PoolSwapTest(manager);
        deal(USDC, alice, 1_000_000e6);
        deal(WETH, alice, 1_000 ether);
        deal(USDC, address(this), 1_000_000e6);
        deal(WETH, address(this), 1_000 ether);
        deal(USDC, keeper, 1_000_000e6);
        deal(WETH, keeper, 1_000 ether);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(hook), type(uint256).max);
        IERC20(WETH).approve(address(hook), type(uint256).max);
        vm.stopPrank();
        vm.startPrank(keeper);
        IERC20(USDC).approve(address(helper), type(uint256).max);
        IERC20(WETH).approve(address(helper), type(uint256).max);
        vm.stopPrank();
        IERC20(USDC).approve(address(swapRouter), type(uint256).max);
        IERC20(WETH).approve(address(swapRouter), type(uint256).max);

        // About 181,700 USDC and 100 WETH into the vault, on Titan's state.
        _applyOverrides(fixture);
        uint256 shares = _liquidityFor(181_700e6, 100 ether);
        vm.prank(alice);
        hook.deposit(shares, type(uint256).max, type(uint256).max, alice);
    }

    function _refSqrt() internal view returns (uint160) {
        return hook.referenceSqrtPriceX96(FIXTURE_MID);
    }

    function _poolSqrt() internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = manager.getSlot0(poolKey.toId());
    }

    function _deviation() internal view returns (uint256) {
        return ReferencePrice.deviationBps(_poolSqrt(), _refSqrt());
    }

    /// @dev Trades the pool to 7.9 bps from the reference: USDC bought with WETH lowers the pool's
    /// price (WETH per USDC), `above` raises it.
    function _setPoolEightBpsOff(bool above) internal {
        _movePoolTo(uint160(uint256(_refSqrt()) * (above ? 2e6 + 790 : 2e6 - 790) / 2e6));
        assertEq(_deviation(), 8);
    }

    function _refused(ICuratedVault.Refusal reason) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(CuratedVaultHook.RebalanceRefused.selector, reason);
    }

    /// @dev What the keeper's trade cost at the reference mid, in USDC (6 decimals).
    function _costAtMid(bool zeroForOne, uint256 amountIn, uint256 amountOut) internal pure returns (int256) {
        (uint256 usdc, uint256 weth) = zeroForOne ? (amountIn, amountOut) : (amountOut, amountIn);
        uint256 wethValue = weth * FIXTURE_MID / 1e18;
        return zeroForOne ? int256(usdc) - int256(wethValue) : int256(wethValue) - int256(usdc);
    }

    /// @dev The pool sits 8 bps off the makers' price, where no arbitrage moves it: the trade back
    /// costs the 5 bps fee and earns less. A plain rebalance is refused. The helper's trade and
    /// the rebalance execute in one transaction, and the keeper has paid for the distance.
    function test_fork_poolEightBpsOff_plainRefused_helperExecutesInOneTransaction() public {
        _setPoolEightBpsOff(true);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(FIXTURE_MID), 300);
        bytes memory signature = _sign(intent);

        vm.expectRevert(_refused(ICuratedVault.Refusal.PoolOffReference));
        hook.rebalance(intent, signature);
        (bool executed, ICuratedVault.Refusal reason) = hook.tryRebalance(intent, signature);
        assertFalse(executed);
        assertEq(uint8(reason), uint8(ICuratedVault.Refusal.PoolOffReference));

        (uint256 usdcBefore, uint256 wethBefore) = (IERC20(USDC).balanceOf(keeper), IERC20(WETH).balanceOf(keeper));
        uint256 gasBefore = gasleft();
        vm.prank(keeper);
        (bool zeroForOne, uint256 amountIn, uint256 amountOut) =
            helper.tradeBackAndRebalance(intent, signature, 0, 10_000e6, 10 ether);
        uint256 gasUsed = gasBefore - gasleft();

        assertTrue(zeroForOne);
        assertEq(hook.nonce(), 1);
        assertEq(hook.tickLower(), intent.tickLower);
        assertEq(_poolSqrt(), _refSqrt());
        assertGt(hook.positionLiquidity(), 0);
        assertEq(usdcBefore - IERC20(USDC).balanceOf(keeper), amountIn);
        assertEq(IERC20(WETH).balanceOf(keeper) - wethBefore, amountOut);
        assertLe(amountIn, 10_000e6);
        assertEq(IERC20(USDC).balanceOf(address(helper)), 0);
        assertEq(IERC20(WETH).balanceOf(address(helper)), 0);

        // Inside the fee the trade back is a cost, and a small one: under 5 bps of what it moved.
        int256 cost = _costAtMid(zeroForOne, amountIn, amountOut);
        assertGt(cost, 0);
        assertLt(uint256(cost), amountIn * 5 / 10_000);
        console2.log("trade back from 8 bps and rebalance, 5 venues read twice: gas", gasUsed);
        console2.log("keeper paid (USDC 6 dec), received (WETH wei):", amountIn, amountOut);
        console2.log("cost of the trade at the reference mid (USDC 6 dec):", cost);
    }

    /// @dev The other side, an intent that also sells inventory to a venue, and a trade that stops
    /// 4 bps from the reference, inside the vault's bound of 5.
    function test_fork_poolEightBpsBelow_helperExecutesASwappingIntent() public {
        _setPoolEightBpsOff(false);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(FIXTURE_MID), 300);
        intent.swapZeroForOne = false;
        intent.swapAmountIn = 5 ether;
        intent.maxShortfallBps = 5;
        bytes memory signature = _sign(intent);

        vm.expectRevert(_refused(ICuratedVault.Refusal.PoolOffReference));
        hook.rebalance(intent, signature);

        uint256 valueBefore = _vaultValueAtMid();
        vm.expectEmit(false, false, false, false, address(hook));
        emit InventorySwapped(bytes32(0), address(0), false, 0, 0, 0, 0);
        vm.prank(keeper);
        (bool zeroForOne, uint256 amountIn, uint256 amountOut) =
            helper.tradeBackAndRebalance(intent, signature, 4, 10_000e6, 10 ether);

        assertFalse(zeroForOne);
        assertEq(hook.nonce(), 1);
        assertLe(_deviation(), 4);
        assertLt(_poolSqrt(), _refSqrt());
        // The vault sold its 5 WETH to a venue within the 30 bps the deployment allows, and the
        // keeper's trade paid it the pool's fee: at the mid it is worth no less than before, less
        // that ceiling on the 5 WETH.
        assertGe(_vaultValueAtMid(), valueBefore - 5 * FIXTURE_MID * 30 / 10_000);
        console2.log("keeper paid (WETH wei), received (USDC 6 dec):", amountIn, amountOut);
        console2.log(
            "cost of the trade at the reference mid (USDC 6 dec):", _costAtMid(zeroForOne, amountIn, amountOut)
        );
    }

    /// @dev The helper is no way around the bound. Someone pushes the pool about 1.3% and sends,
    /// through the helper, a signed intent around the pushed price: the trade goes towards the
    /// makers' price, the vault refuses the range, and nothing has happened. With a target that
    /// leaves the pool pushed, an intent on the reference is refused for the pool's price.
    function test_fork_pushedPrice_helperCannotBypassTheBounds() public {
        _swapExactIn(true, 40_000e6);
        uint160 pushed = _poolSqrt();
        (, int24 pushedTick,,) = manager.getSlot0(poolKey.toId());
        assertGt(_deviation(), 100);
        (uint256 usdcBefore, uint256 wethBefore) = (IERC20(USDC).balanceOf(keeper), IERC20(WETH).balanceOf(keeper));

        ICuratedVault.RebalanceIntent memory followsPool = _intent(_floor(pushedTick), 300);
        bytes memory signature = _sign(followsPool);
        vm.expectRevert(_refused(ICuratedVault.Refusal.RangeOffReference));
        vm.prank(keeper);
        helper.tradeBackAndRebalance(followsPool, signature, 0, 1_000_000e6, 1_000 ether);
        // No trade at all, or one that stops at the pushed price: the same.
        vm.expectRevert(_refused(ICuratedVault.Refusal.RangeOffReference));
        vm.prank(keeper);
        helper.tradeBackAndRebalance(followsPool, signature, 0, 0, 0);
        vm.expectRevert(_refused(ICuratedVault.Refusal.RangeOffReference));
        vm.prank(keeper);
        helper.tradeBackAndRebalance(followsPool, signature, 10_000, 1_000_000e6, 1_000 ether);

        ICuratedVault.RebalanceIntent memory onReference = _intent(_refTick(FIXTURE_MID), 300);
        signature = _sign(onReference);
        vm.expectRevert(_refused(ICuratedVault.Refusal.PoolOffReference));
        vm.prank(keeper);
        helper.tradeBackAndRebalance(onReference, signature, 100, 1_000_000e6, 1_000 ether);

        assertEq(_poolSqrt(), pushed);
        assertEq(hook.nonce(), 0);
        assertEq(hook.tickLower(), _refTick(FIXTURE_MID) - HALF_WIDTH);
        assertEq(IERC20(USDC).balanceOf(keeper), usdcBefore);
        assertEq(IERC20(WETH).balanceOf(keeper), wethBefore);

        // Traded all the way back, the intent on the reference executes, and the keeper has
        // bought the pusher's USDC below the makers' price.
        vm.prank(keeper);
        (bool zeroForOne, uint256 amountIn, uint256 amountOut) =
            helper.tradeBackAndRebalance(onReference, signature, 0, 1_000_000e6, 1_000 ether);
        assertEq(hook.nonce(), 1);
        assertLt(_costAtMid(zeroForOne, amountIn, amountOut), 0);
    }

    /// @dev A block later the venues' prices are stale and none quotes: no reference, nothing to
    /// trade towards, nothing traded.
    function test_fork_staleState_noReference() public {
        _setPoolEightBpsOff(true);
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(FIXTURE_MID), 300);
        vm.roll(fixture.targetBlock + 1);
        vm.warp(fixture.targetTime + 12);
        intent.deadline = uint48(block.timestamp + 60);
        bytes memory signature = _sign(intent);
        uint160 sqrtBefore = _poolSqrt();

        vm.expectRevert(RebalanceHelper.NoReference.selector);
        vm.prank(keeper);
        helper.tradeBackAndRebalance(intent, signature, 0, 10_000e6, 10 ether);
        assertEq(_poolSqrt(), sqrtBefore);
    }

    /// @dev Everything the vault holds, in USDC (6 decimals) at the reference mid.
    function _vaultValueAtMid() internal view returns (uint256) {
        (uint256 usdc, uint256 weth) = hook.totalAssets();
        return usdc + weth * FIXTURE_MID / 1e18;
    }

    function _swapExactIn(bool zeroForOne, uint256 amountIn) internal {
        SwapParams memory params = SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: -int256(amountIn),
            sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        swapRouter.swap(poolKey, params, PoolSwapTest.TestSettings(false, false), "");
    }
}
