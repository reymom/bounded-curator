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
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {IPriceReference} from "../src/interfaces/IPriceReference.sol";
import {ReferencePrice} from "../src/libraries/ReferencePrice.sol";
import {TitanFixture} from "./utils/TitanFixture.sol";
import {VaultSetup} from "./utils/VaultSetup.sol";

/// @notice The vault hook on a mainnet fork: the deployed PoolManager, a new USDC/WETH pool, and
/// the reference reading five router venues on the state Titan was building the next block on.
/// @dev Needs an archive RPC until Foundry has cached the pinned block; see the README.
contract CuratedVaultHookForkTest is TitanFixture, VaultSetup {
    using StateLibrary for IPoolManager;

    string constant FIXTURE = "test/fixtures/titan_26431093.json";
    address constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    /// @dev What the five venues below give on this fixture: 1,816.9935 USDC per WETH.
    uint256 constant FIXTURE_MID = 1_816_993_500;

    event Rebalanced(bytes32 indexed intentHash, uint256 refMid, int24 rangeCentre, uint256 venuesUsed);
    event Refused(bytes32 indexed intentHash, CuratedVaultHook.Refusal reason, uint256 refMid);

    Fixture fixture;
    PropAmmReference reference5;

    function setUp() public {
        fixture = _loadFixture(FIXTURE);
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);

        address[] memory venues = new address[](5);
        venues[0] = 0x77047Af6CD8f7f84d96A020a2833d24916b75FDE; // Stelaxis
        venues[1] = 0x4367985A63063fc970b009c6E599e9225181f551; // Goliath
        venues[2] = 0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a; // Bebop
        venues[3] = 0x20861433D9119B866EEB398cb1ad46652A3cF953; // TaurusFi
        venues[4] = 0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3; // El Zorro
        reference5 =
            new PropAmmReference(address(this), WETH, USDC, 1 ether, venues, PropAmmReference.Config(50, 3, 350_000));

        // USDC sorts below WETH: it is currency0, and the reference's base (WETH) is currency1.
        manager = IPoolManager(POOL_MANAGER);
        currency0 = Currency.wrap(USDC);
        currency1 = Currency.wrap(WETH);
        curator = vm.addr(curatorKey);
        hook = _deployHook(manager, reference5, address(this), curator, currency0, currency1);
        poolKey = hook.poolKey();
        assertFalse(hook.baseIsCurrency0());

        // The pool starts at the reference price, with a range of about 6% either side.
        int24 centre = _refTick(FIXTURE_MID);
        hook.initializePool(hook.referenceSqrtPriceX96(FIXTURE_MID), centre - HALF_WIDTH, centre + HALF_WIDTH);

        swapRouter = new PoolSwapTest(manager);
        deal(USDC, alice, 1_000_000e6);
        deal(WETH, alice, 1_000 ether);
        deal(USDC, address(this), 1_000_000e6);
        deal(WETH, address(this), 1_000 ether);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(hook), type(uint256).max);
        IERC20(WETH).approve(address(hook), type(uint256).max);
        vm.stopPrank();
        IERC20(USDC).approve(address(swapRouter), type(uint256).max);
        IERC20(WETH).approve(address(swapRouter), type(uint256).max);
    }

    /// @dev About 181,700 USDC and 100 WETH into the vault.
    function _deposit() internal returns (uint256 shares) {
        shares = _liquidityFor(181_700e6, 100 ether);
        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = hook.deposit(shares, type(uint256).max, type(uint256).max, alice);
        assertApproxEqRel(paid0, 181_700e6, 3e16);
        assertApproxEqRel(paid1, 100 ether, 3e16);
    }

    function _swapExactIn(bool zeroForOne, uint256 amountIn) internal {
        SwapParams memory params = SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: -int256(amountIn),
            sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        swapRouter.swap(poolKey, params, PoolSwapTest.TestSettings(false, false), "");
    }

    function _poolTick() internal view returns (int24 tick) {
        (, tick,,) = manager.getSlot0(poolKey.toId());
    }

    function _poolDeviationBps() internal view returns (uint256) {
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(poolKey.toId());
        return ReferencePrice.deviationBps(sqrtPriceX96, hook.referenceSqrtPriceX96(FIXTURE_MID));
    }

    //----------------------------------------//
    // Titan's state: the block being built   //
    //----------------------------------------//

    function test_fork_reference_isTheFixtureMid() public {
        _applyOverrides(fixture);
        (bool ok, IPriceReference.Reading memory reading) = reference5.tryRead();
        assertTrue(ok);
        assertEq(reading.mid, FIXTURE_MID);
        assertEq(reading.venuesUsed, 5);
        // 1e18 / 1,816,993,500 wei per USDC unit: tick 201,270.
        assertEq(TickMath.getTickAtSqrtPrice(hook.referenceSqrtPriceX96(reading.mid)), 201_270);
    }

    /// @dev a) An intent centred on the makers' price executes.
    function test_fork_honestIntentExecutes() public {
        _applyOverrides(fixture);
        _deposit();
        int24 centre = _refTick(FIXTURE_MID);
        CuratedVaultHook.RebalanceIntent memory intent = _intent(centre, 300);
        bytes memory signature = _sign(intent);

        vm.expectEmit(true, false, false, true, address(hook));
        emit Rebalanced(hook.hashIntent(intent), FIXTURE_MID, centre, 5);
        uint256 gasBefore = gasleft();
        hook.rebalance(intent, signature);
        uint256 gasUsed = gasBefore - gasleft();

        assertEq(hook.tickLower(), centre - 300);
        assertEq(hook.tickUpper(), centre + 300);
        assertGt(hook.positionLiquidity(), 0);
        (uint256 idle0, uint256 idle1) = hook.idleBalances();
        console2.log("rebalance with 5 venues: gas", gasUsed);
        console2.log("idle after rebalance (USDC 6 dec, WETH wei):", idle0, idle1);
    }

    /// @dev b) An intent centred 40 bps off the makers' price is refused, and the refusal is recorded.
    function test_fork_intentOffTheReferenceIsRefused() public {
        _applyOverrides(fixture);
        _deposit();
        int24 lowerBefore = hook.tickLower();
        CuratedVaultHook.RebalanceIntent memory intent = _intent(_refTick(FIXTURE_MID) + 40, 300);
        bytes memory signature = _sign(intent);

        vm.expectRevert(
            abi.encodeWithSelector(
                CuratedVaultHook.RebalanceRefused.selector, CuratedVaultHook.Refusal.RangeOffReference
            )
        );
        hook.rebalance(intent, signature);

        vm.expectEmit(true, false, false, true, address(hook));
        emit Refused(hook.hashIntent(intent), CuratedVaultHook.Refusal.RangeOffReference, FIXTURE_MID);
        uint256 gasBefore = gasleft();
        (bool executed,) = hook.tryRebalance(intent, signature);
        console2.log("refused intent (reference read, no rebalance): gas", gasBefore - gasleft());

        assertFalse(executed);
        assertEq(hook.tickLower(), lowerBefore);
        assertEq(hook.nonce(), 0);
    }

    /// @dev c) The pool's own price can be pushed; the makers' price cannot. After a large swap,
    /// an intent that follows the pool is refused and one that follows the reference executes.
    function test_fork_pushedPoolPriceDoesNotMoveTheBound() public {
        _applyOverrides(fixture);
        _deposit();

        // 40,000 USDC into a pool holding about 100 WETH: the pool's price of WETH rises about 1%.
        _swapExactIn(true, 40_000e6);
        uint256 pushedBps = _poolDeviationBps();
        int24 pushedTick = _poolTick();
        console2.log("pool price pushed from the reference by (bps):", pushedBps);
        assertGt(pushedBps, 60);

        // The reference did not move.
        uint256 snapshot = vm.snapshotState();
        (, IPriceReference.Reading memory reading) = reference5.tryRead();
        assertEq(reading.mid, FIXTURE_MID);
        vm.revertToState(snapshot);

        // A curator (or whoever pushed the pool) asks for a range around the pushed price.
        CuratedVaultHook.RebalanceIntent memory followsPool = _intent(_floor(pushedTick), 300);
        bytes memory signature = _sign(followsPool);
        vm.expectEmit(true, false, false, true, address(hook));
        emit Refused(hook.hashIntent(followsPool), CuratedVaultHook.Refusal.RangeOffReference, FIXTURE_MID);
        (bool executed,) = hook.tryRebalance(followsPool, signature);
        assertFalse(executed);

        // A range centred on the reference but wide enough to hold the pushed price would place
        // liquidity at the pushed price: refused as well.
        CuratedVaultHook.RebalanceIntent memory holdsPool = _intent(_refTick(FIXTURE_MID), 300);
        signature = _sign(holdsPool);
        CuratedVaultHook.Refusal reason;
        (executed, reason) = hook.tryRebalance(holdsPool, signature);
        assertFalse(executed);
        assertEq(uint8(reason), uint8(CuratedVaultHook.Refusal.PoolOffReference));

        // A range around the reference, clear of the pushed price, executes.
        CuratedVaultHook.RebalanceIntent memory followsReference = _intent(_refTick(FIXTURE_MID), 50);
        signature = _sign(followsReference);
        (executed,) = hook.tryRebalance(followsReference, signature);
        assertTrue(executed);
        assertEq(hook.tickLower(), _refTick(FIXTURE_MID) - 50);
        assertTrue(pushedTick < hook.tickLower() || pushedTick >= hook.tickUpper());
    }

    //------------------------------------------//
    // Stale state: the block without the makers //
    //------------------------------------------//

    /// @dev d) No maker update in the block: no reference, no rebalance. The pool trades and the
    /// depositor leaves with her tokens.
    function test_fork_staleState_rebalanceRefusedWithdrawWorks() public {
        _pinBlock(fixture);
        _deposit();
        int24 lowerBefore = hook.tickLower();
        CuratedVaultHook.RebalanceIntent memory intent = _intent(_refTick(FIXTURE_MID), 300);
        bytes memory signature = _sign(intent);

        vm.expectRevert(
            abi.encodeWithSelector(CuratedVaultHook.RebalanceRefused.selector, CuratedVaultHook.Refusal.NoReference)
        );
        hook.rebalance(intent, signature);

        vm.expectEmit(true, false, false, true, address(hook));
        emit Refused(hook.hashIntent(intent), CuratedVaultHook.Refusal.NoReference, 0);
        uint256 gasBefore = gasleft();
        (bool executed,) = hook.tryRebalance(intent, signature);
        console2.log("refused intent on stale state: gas", gasBefore - gasleft());
        assertFalse(executed);
        assertEq(hook.tickLower(), lowerBefore);

        // The pool keeps trading.
        uint256 wethBefore = IERC20(WETH).balanceOf(address(this));
        _swapExactIn(true, 1_000e6);
        assertGt(IERC20(WETH).balanceOf(address(this)), wethBefore);

        // The depositor exits in kind.
        uint256 shares = hook.balanceOf(alice);
        (uint256 usdcBefore, uint256 wethAliceBefore) = (IERC20(USDC).balanceOf(alice), IERC20(WETH).balanceOf(alice));
        gasBefore = gasleft();
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(shares, 0, 0, alice);
        console2.log("withdraw: gas", gasBefore - gasleft());

        assertEq(IERC20(USDC).balanceOf(alice) - usdcBefore, out0);
        assertEq(IERC20(WETH).balanceOf(alice) - wethAliceBefore, out1);
        // What she put in, plus the 1,000 USDC the swap paid in, less the WETH it took out.
        assertGt(out0, 181_700e6 * 97 / 100);
        assertGt(out1, 99 ether * 97 / 100);
        assertEq(hook.balanceOf(alice), 0);
    }
}
