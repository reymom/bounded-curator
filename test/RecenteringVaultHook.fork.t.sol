// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {BlockReference} from "../src/BlockReference.sol";
import {CuratedVaultHook} from "../src/CuratedVaultHook.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {RecenteringVaultHook} from "../src/RecenteringVaultHook.sol";
import {ICuratedVault} from "../src/interfaces/ICuratedVault.sol";
import {IPriceReference} from "../src/interfaces/IPriceReference.sol";
import {ReferencePrice} from "../src/libraries/ReferencePrice.sol";
import {RebalanceHelper} from "../src/periphery/RebalanceHelper.sol";
import {TitanFixture} from "./utils/TitanFixture.sol";
import {VaultSetup} from "./utils/VaultSetup.sol";

/// @notice The recentering vault on a mainnet fork, on Titan's state for block 26431093 (the block
/// the wake probe and the helper's fork tests run on): five router venues behind the reference, a
/// block reference over it, a new USDC/WETH pool for the recentering vault and another for a base
/// vault with the same deposit and range. One keeper transaction wakes the makers, trades the pool
/// back and recentres; the gas of the reads is measured with and without the block reference.
/// @dev Needs an archive RPC until Foundry has cached the pinned block; see the README. Foundry runs
/// each call a test makes as a transaction of its own (`isolate`), so every gas figure logged here
/// includes the 21,000 of a transaction, and a reading one call stores is, for the next call, a
/// reading taken earlier in the block. Within one transaction the figures are in the call trace
/// (`-vvvv`).
contract RecenteringVaultHookForkTest is TitanFixture, VaultSetup {
    using StateLibrary for IPoolManager;

    string constant FIXTURE = "test/fixtures/titan_26431093.json";
    address constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    /// @dev What the five venues give on this fixture: 1,816.9935 USDC per WETH.
    uint256 constant FIXTURE_MID = 1_816_993_500;
    int24 constant RECENTER_HALF_WIDTH = 300;
    int24 constant RECENTER_MIN_DRIFT = 150;
    /// @dev Both vaults start on a range centred 400 ticks below the reference.
    int24 constant OFF_CENTRE = 400;
    uint256 constant WAKE_AMOUNT = 0.0005 ether;

    Fixture fixture;
    PropAmmReference reference5;
    BlockReference blockRef;
    CuratedVaultHook baseHook;
    RecenteringVaultHook vault;
    RebalanceHelper helper;
    RebalanceHelper baseHelper;
    address keeper = bob;
    address[] venues;

    function setUp() public {
        fixture = _loadFixture(FIXTURE);
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);

        venues.push(0x77047Af6CD8f7f84d96A020a2833d24916b75FDE); // Stelaxis
        venues.push(0x4367985A63063fc970b009c6E599e9225181f551); // Goliath
        venues.push(0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a); // Bebop
        venues.push(0x20861433D9119B866EEB398cb1ad46652A3cF953); // TaurusFi
        venues.push(0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3); // El Zorro
        reference5 = new PropAmmReference(WETH, USDC, 1 ether, venues, PropAmmReference.Config(50, 3, 350_000));
        // Two quotes per venue at 350,000 gas each, the 64th a call keeps back, and room for the
        // reference's own work.
        blockRef = new BlockReference(
            reference5, uint256(5 * 2 * 350_000) * 64 / 63 + 200_000, 0, 0, IPoolManager(address(0))
        );

        manager = IPoolManager(POOL_MANAGER);
        currency0 = Currency.wrap(USDC);
        currency1 = Currency.wrap(WETH);
        curator = vm.addr(curatorKey);
        baseHook = _deployHook(manager, reference5, address(this), curator, currency0, currency1);
        vault = _deployRecentering(_params(blockRef, currency0, currency1), RECENTER_HALF_WIDTH, RECENTER_MIN_DRIFT);
        _use(vault);
        int24 centre = _refTick(FIXTURE_MID) - OFF_CENTRE;
        uint160 start = vault.referenceSqrtPriceX96(FIXTURE_MID);
        baseHook.initializePool(start, centre - HALF_WIDTH, centre + HALF_WIDTH);
        vault.initializePool(start, centre - HALF_WIDTH, centre + HALF_WIDTH);
        helper = new RebalanceHelper(vault);
        baseHelper = new RebalanceHelper(baseHook);

        swapRouter = new PoolSwapTest(manager);
        deal(USDC, alice, 1_000_000e6);
        deal(WETH, alice, 1_000 ether);
        deal(USDC, address(this), 1_000_000e6);
        deal(WETH, address(this), 1_000 ether);
        deal(USDC, keeper, 1_000_000e6);
        deal(WETH, keeper, 1_000 ether);
        address[5] memory spenders =
            [address(baseHook), address(vault), address(helper), address(baseHelper), address(blockRef)];
        for (uint256 i; i < spenders.length; ++i) {
            vm.startPrank(alice);
            IERC20(USDC).approve(spenders[i], type(uint256).max);
            IERC20(WETH).approve(spenders[i], type(uint256).max);
            vm.stopPrank();
            vm.startPrank(keeper);
            IERC20(USDC).approve(spenders[i], type(uint256).max);
            IERC20(WETH).approve(spenders[i], type(uint256).max);
            vm.stopPrank();
        }
        IERC20(USDC).approve(address(swapRouter), type(uint256).max);
        IERC20(WETH).approve(address(swapRouter), type(uint256).max);

        // The same deposit, about 181,700 USDC and 100 WETH, in each vault, on Titan's state.
        _applyOverrides(fixture);
        _storeAnEarlierReading();
        _use(baseHook);
        uint256 shares = _liquidityFor(181_700e6, 100 ether);
        vm.prank(alice);
        baseHook.deposit(shares, type(uint256).max, type(uint256).max, alice);
        _use(vault);
        vm.prank(alice);
        vault.deposit(shares, type(uint256).max, type(uint256).max, alice);
    }

    //----------//
    // Helpers  //
    //----------//

    /// @dev A block reference that has served before holds an earlier block's reading, so storing
    /// this block's overwrites four slots that are not zero: the steady state the gas figures
    /// measure. Without this the first reading also pays for creating them, about 17,100 gas a slot.
    function _storeAnEarlierReading() internal {
        uint256 earlier = block.number - 1;
        uint256 sqrtPriceX96 = _refSqrt();
        vm.store(address(blockRef), bytes32(uint256(0)), bytes32(FIXTURE_MID));
        vm.store(address(blockRef), bytes32(uint256(1)), bytes32(earlier | sqrtPriceX96 << 48 | 5 << 208));
        vm.store(address(blockRef), bytes32(uint256(2)), bytes32(FIXTURE_MID - 1));
        vm.store(address(blockRef), bytes32(uint256(3)), bytes32(FIXTURE_MID + 1));
        (bool ok,) = blockRef.stored();
        assertFalse(ok, "an earlier block's reading is not served");
    }

    function _use(CuratedVaultHook vault_) internal {
        (hook, poolKey) = (vault_, vault_.poolKey());
    }

    function _refSqrt() internal view returns (uint160) {
        return vault.referenceSqrtPriceX96(FIXTURE_MID);
    }

    function _poolSqrt() internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = manager.getSlot0(poolKey.toId());
    }

    /// @dev The wake the keeper sends: 0.0005 WETH to each of the five venues, for no less than 1%
    /// under the fixture's mid.
    function _wake() internal view returns (RebalanceHelper.Wake memory) {
        return RebalanceHelper.Wake({
            venues: venues,
            sellBase: true,
            amount: WAKE_AMOUNT,
            minAmountOut: WAKE_AMOUNT * FIXTURE_MID / 1e18 * 99 / 100
        });
    }

    /// @dev A curator intent for the range a recentre places, so the two paths move the vault alike.
    function _intentOnTheRecentreRange() internal view returns (ICuratedVault.RebalanceIntent memory intent) {
        intent = _intent(0, 0);
        (intent.tickLower, intent.tickUpper) = vault.recenterRange(_refSqrt());
    }

    //------------------------------//
    // The keeper's one transaction //
    //------------------------------//

    /// @dev The pool rests 8 bps above the makers' price and the range is 400 ticks off it. One call
    /// sells to the five makers through the block reference, trades the pool back to the reading
    /// they woke, and recentres the vault on it. The makers are read once.
    function test_fork_wakeTradeBackAndRecenter_oneTransaction() public {
        _movePoolTo(uint160(uint256(_refSqrt()) * (2e6 + 790) / 2e6));
        assertEq(ReferencePrice.deviationBps(_poolSqrt(), _refSqrt()), 8);
        (int24 lower, int24 upper) = vault.recenterRange(_refSqrt());

        (uint256 usdcBefore, uint256 wethBefore) = (IERC20(USDC).balanceOf(keeper), IERC20(WETH).balanceOf(keeper));
        uint256 gasBefore = gasleft();
        vm.prank(keeper);
        (uint256 woken, bool zeroForOne, uint256 amountIn, uint256 amountOut) =
            helper.wakeAndRecenter(_wake(), 0, 10_000e6, 10 ether);
        uint256 gasUsed = gasBefore - gasleft();

        (bool ok, BlockReference.BlockReading memory reading) = blockRef.stored();
        assertTrue(ok);
        assertEq(reading.wokenMask, woken);
        assertEq(woken, 31, "every maker sold to");
        assertEq(reading.venuesUsed, 5);
        assertEq(reading.mid, FIXTURE_MID);
        assertEq(vault.tickLower(), lower);
        assertEq(vault.tickUpper(), upper);
        assertEq(_poolSqrt(), _refSqrt());
        assertGt(vault.positionLiquidity(), 0);
        assertEq(vault.nonce(), 0);
        assertTrue(zeroForOne);
        assertEq(IERC20(USDC).balanceOf(address(helper)), 0);
        assertEq(IERC20(WETH).balanceOf(address(helper)), 0);

        uint256 wethSold = wethBefore + amountOut - IERC20(WETH).balanceOf(keeper);
        uint256 usdcReceived = IERC20(USDC).balanceOf(keeper) + amountIn - usdcBefore;
        assertEq(wethSold, 5 * WAKE_AMOUNT);
        console2.log("wake 5 makers, trade back from 8 bps, recentre, one read: gas", gasUsed);
        console2.log("woken mask", woken);
        console2.log("wake: WETH sold (wei), USDC received (6 dec):", wethSold, usdcReceived);
        console2.log("trade back: USDC paid (6 dec), WETH received (wei):", amountIn, amountOut);
        console2.log("new range:");
        console2.logInt(lower);
        console2.logInt(upper);
    }

    /// @dev A block later the venues' prices are stale and none quotes: no reading, no recentre, and
    /// nothing the keeper sent stays sold.
    function test_fork_staleState_noReading_noRecentre() public {
        vm.roll(fixture.targetBlock + 1);
        vm.warp(fixture.targetTime + 12);
        vm.expectRevert(
            abi.encodeWithSelector(CuratedVaultHook.RebalanceRefused.selector, ICuratedVault.Refusal.NoReference)
        );
        vault.recenter();

        (uint256 usdcBefore, uint256 wethBefore) = (IERC20(USDC).balanceOf(keeper), IERC20(WETH).balanceOf(keeper));
        vm.expectRevert(RebalanceHelper.NoReference.selector);
        vm.prank(keeper);
        helper.wakeAndRecenter(_wake(), 0, 10_000e6, 10 ether);
        assertEq(IERC20(USDC).balanceOf(keeper), usdcBefore);
        assertEq(IERC20(WETH).balanceOf(keeper), wethBefore);
    }

    //---------------------------------------------//
    // Gas: the vault's read, before and after     //
    //---------------------------------------------//

    /// @dev Before: the base vault reads the five venues itself.
    function test_fork_gas_baseVault_rebalance_readsTheVenues() public {
        _use(baseHook);
        ICuratedVault.RebalanceIntent memory intent = _intentOnTheRecentreRange();
        bytes memory signature = _sign(intent);
        uint256 gasBefore = gasleft();
        baseHook.rebalance(intent, signature);
        console2.log("base vault, rebalance, reads the venues: gas", gasBefore - gasleft());
        assertEq(baseHook.nonce(), 1);
    }

    /// @dev After, first read of the block: the block reference reads the venues and stores the
    /// reading.
    function test_fork_gas_rebalance_readsAndStores() public {
        ICuratedVault.RebalanceIntent memory intent = _intentOnTheRecentreRange();
        bytes memory signature = _sign(intent);
        uint256 gasBefore = gasleft();
        vault.rebalance(intent, signature);
        console2.log("recentering vault, rebalance, reads and stores: gas", gasBefore - gasleft());
        assertEq(vault.nonce(), 1);
        (bool ok,) = blockRef.stored();
        assertTrue(ok);
    }

    /// @dev After, a reading taken earlier in the block: the vault's read is served from it.
    function test_fork_gas_rebalance_reusesTheBlocksReading() public {
        blockRef.read();
        ICuratedVault.RebalanceIntent memory intent = _intentOnTheRecentreRange();
        bytes memory signature = _sign(intent);
        uint256 gasBefore = gasleft();
        vault.rebalance(intent, signature);
        console2.log("recentering vault, rebalance, reading of the block: gas", gasBefore - gasleft());
        assertEq(vault.nonce(), 1);
    }

    /// @dev The reads on their own: the reference, read directly.
    function test_fork_gas_reference_tryRead() public {
        uint256 gasBefore = gasleft();
        (bool ok,) = reference5.tryRead();
        console2.log("reference, tryRead: gas", gasBefore - gasleft());
        assertTrue(ok);
    }

    /// @dev The block reference reading and storing, then serving the reading to a later transaction.
    function test_fork_gas_blockReference_readThenServe() public {
        uint256 gasBefore = gasleft();
        (bool ok,) = blockRef.read();
        uint256 storing = gasBefore - gasleft();
        assertTrue(ok);

        gasBefore = gasleft();
        (ok,) = blockRef.read();
        uint256 serving = gasBefore - gasleft();
        assertTrue(ok);
        console2.log("block reference, read and store: gas", storing);
        console2.log("block reference, served from the block's reading: gas", serving);
    }

    /// @dev The keeper's call with a curator intent: the base vault's helper reads the venues for the
    /// trade and the vault reads them again; through the block reference they are read once.
    function test_fork_gas_baseVault_wakeTradeBackAndRebalance_readsTwice() public {
        _use(baseHook);
        _movePoolTo(uint160(uint256(_refSqrt()) * (2e6 + 790) / 2e6));
        ICuratedVault.RebalanceIntent memory intent = _intentOnTheRecentreRange();
        bytes memory signature = _sign(intent);
        uint256 gasBefore = gasleft();
        vm.prank(keeper);
        baseHelper.wakeTradeBackAndRebalance(intent, signature, _wake(), 0, 10_000e6, 10 ether);
        console2.log("base vault, wake + trade back + intent, venues read twice: gas", gasBefore - gasleft());
        assertEq(baseHook.nonce(), 1);
    }

    function test_fork_gas_wakeTradeBackAndRebalance_readsOnce() public {
        _movePoolTo(uint160(uint256(_refSqrt()) * (2e6 + 790) / 2e6));
        ICuratedVault.RebalanceIntent memory intent = _intentOnTheRecentreRange();
        bytes memory signature = _sign(intent);
        uint256 gasBefore = gasleft();
        vm.prank(keeper);
        helper.wakeTradeBackAndRebalance(intent, signature, _wake(), 0, 10_000e6, 10 ether);
        console2.log("recentering vault, wake + trade back + intent, venues read once: gas", gasBefore - gasleft());
        assertEq(vault.nonce(), 1);
    }

    //---------------------//
    // Gas: the recentre   //
    //---------------------//

    function test_fork_gas_recenter_readsAndStores() public {
        uint256 gasBefore = gasleft();
        vault.recenter();
        console2.log("recenter, reads and stores: gas", gasBefore - gasleft());
        (int24 lower,) = vault.recenterRange(_refSqrt());
        assertEq(vault.tickLower(), lower);
    }

    /// @dev The makers woken through the block reference earlier in the block: the recentre reads
    /// nothing more.
    function test_fork_gas_recenter_afterAWakeInTheBlock() public {
        vm.prank(keeper);
        (bool ok, BlockReference.BlockReading memory reading) =
            blockRef.wakeAndRead(venues, true, WAKE_AMOUNT, WAKE_AMOUNT * FIXTURE_MID / 1e18 * 99 / 100);
        assertTrue(ok);
        assertEq(reading.wokenMask, 31);
        uint256 gasBefore = gasleft();
        vault.recenter();
        console2.log("recenter, reading of the block: gas", gasBefore - gasleft());
    }

    /// @dev A recentre and a curator intent for the same range from the same state, on the two
    /// vaults, end with the same position.
    function test_fork_recenter_endsWhereTheSameIntentEndsOnTheBaseVault() public {
        vault.recenter();
        _use(baseHook);
        ICuratedVault.RebalanceIntent memory intent = _intentOnTheRecentreRange();
        baseHook.rebalance(intent, _sign(intent));

        assertEq(vault.tickLower(), baseHook.tickLower());
        assertEq(vault.tickUpper(), baseHook.tickUpper());
        assertEq(vault.positionLiquidity(), baseHook.positionLiquidity());
        (uint256 idle0, uint256 idle1) = vault.idleBalances();
        (uint256 baseIdle0, uint256 baseIdle1) = baseHook.idleBalances();
        assertEq(idle0, baseIdle0);
        assertEq(idle1, baseIdle1);
        (bool ok, IPriceReference.Reading memory reading) = blockRef.tryRead();
        assertTrue(ok);
        assertEq(reading.mid, FIXTURE_MID);
    }
}
