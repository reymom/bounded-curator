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
import {ICuratedVault} from "../src/interfaces/ICuratedVault.sol";
import {IPriceReference} from "../src/interfaces/IPriceReference.sol";
import {IPropAMM} from "../src/interfaces/IPropAMM.sol";
import {ReferencePrice} from "../src/libraries/ReferencePrice.sol";
import {VaultSetup} from "./utils/VaultSetup.sol";

interface IUniswapV3Slot0 {
    function slot0() external view returns (uint160 sqrtPriceX96, int24, uint16, uint16, uint16, uint8, bool);
}

/// @notice The reference and the vault hook on mined mainnet state, with nothing overridden.
///
/// The model. Most tests fork at a mined block N: the state after all of N's transactions, with N's
/// own number and timestamp. That is what a transaction placed at the bottom of block N would have
/// read. Two tests replay N only up to a swap of LambdaClass's router and read at its place. A venue quotes there only if its maker's price update landed in N and was still standing at
/// the end of it; one block later every venue refuses (`PropAmmReference.fork.t.sol` shows that).
///
/// What this proves: on real state, with a real update in the block, the venues quote to a contract
/// they have never seen, the reference forms from them, and the hook rebalances and swaps against
/// them. What it does not prove: that a block would have carried the updates for the hook's own
/// transaction. Mined history only holds the updates that landed for the transactions that were
/// there; which ones a builder would have landed ahead of a different transaction cannot be
/// replayed. `script/scan_mined_state.py` measures how often the bottom-of-block state has a
/// reference at all (`script/scans/`): rarely.
///
/// @dev Needs an archive RPC until Foundry has cached the pinned blocks; see the README.
contract MinedStateForkTest is VaultSetup {
    using StateLibrary for IPoolManager;

    address constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant UNISWAP_V3_USDC_WETH_005 = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    uint256 constant VENUE_COUNT = 9;

    /// @dev 29 Oct 2026, 20:06:11 UTC. Eighteen minutes before a Binance hot wallet was drained.
    uint256 constant BLOCK_BEFORE_THE_BREAK = 26_300_679;
    /// @dev 29 Oct 2026, 20:44:35 UTC. Twenty minutes into it.
    uint256 constant BLOCK_INSIDE_THE_BREAK = 26_300_871;
    /// @dev 5 Nov 2026, 11:13:59 UTC. An ordinary day.
    uint256 constant BLOCK_ORDINARY_WITH_REFERENCE = 26_348_262;
    /// @dev 4 Nov 2026, 13:39:59 UTC. A block in which LambdaClass's router swapped against two
    /// venues whose updates had landed above it.
    uint256 constant BLOCK_ORDINARY_WITHOUT_REFERENCE = 26_341_805;

    /// @dev Two swaps of LambdaClass's router on 5 Nov 2026, early in their blocks.
    bytes32 constant ROUTER_SWAP_IN_26345301 = 0x18127f7a4a3ab99934b8523411b520429338ec2b40c71148b8c2d37d83d7f13c;
    bytes32 constant ROUTER_SWAP_IN_26345457 = 0xa4017517f689df8a826c06320ec500de7133b7fb3d03f525677087dd5144c3ff;

    PropAmmReference priceReference;
    string[] names;

    function _venues() internal returns (address[] memory list) {
        list = new address[](VENUE_COUNT);
        delete names;
        list[0] = 0x5979458912F80B96d30D4220af8E2e4925A33320;
        names.push("Fermi");
        list[1] = 0x71e790dd841c8A9061487cb3E78C288E75cE0B3d;
        names.push("Kipseli");
        list[2] = 0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a;
        names.push("Bebop");
        list[3] = 0x00000003f1ec2379e79F58E12EC6C4F51Ee92149;
        names.push("Tempest");
        list[4] = 0x20861433D9119B866EEB398cb1ad46652A3cF953;
        names.push("TaurusFi");
        list[5] = 0x99Ab7c1C5eab47801F7937075998527a550fbA8a;
        names.push("Metric");
        list[6] = 0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3;
        names.push("El Zorro");
        list[7] = 0x77047Af6CD8f7f84d96A020a2833d24916b75FDE;
        names.push("Stelaxis");
        list[8] = 0x4367985A63063fc970b009c6E599e9225181f551;
        names.push("Goliath");
    }

    /// @dev Forks at the end of `blockNumber`, keeps its number and timestamp, and deploys the
    /// reference over the nine router venues. Nothing is stored, dealt or warped into the venues.
    function _forkAt(uint256 blockNumber) internal {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), blockNumber);
        assertEq(block.number, blockNumber);
        priceReference = new PropAmmReference(
            address(this), WETH, USDC, 1 ether, _venues(), PropAmmReference.Config(50, 3, 600_000)
        );
        console2.log("block, timestamp:", block.number, block.timestamp);
    }

    /// @dev Forks at block `blockNumber` with only the transactions above `transaction` replayed:
    /// the state that transaction ran on.
    function _forkAtTransaction(bytes32 transaction, uint256 blockNumber) internal {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), transaction);
        assertEq(block.number, blockNumber);
        priceReference = new PropAmmReference(
            address(this), WETH, USDC, 1 ether, _venues(), PropAmmReference.Config(50, 3, 600_000)
        );
        console2.log("block, timestamp:", block.number, block.timestamp);
    }

    /// @dev The hook, its pool at `sqrtPriceX96`, and a depositor with 100 WETH and as much USDC.
    function _deployVaultAt(uint160 sqrtPriceX96) internal returns (uint256 shares) {
        manager = IPoolManager(POOL_MANAGER);
        currency0 = Currency.wrap(USDC);
        currency1 = Currency.wrap(WETH);
        curator = vm.addr(curatorKey);
        hook = _deployHook(manager, priceReference, address(this), curator, currency0, currency1);
        poolKey = hook.poolKey();

        int24 centre = _floor(TickMath.getTickAtSqrtPrice(sqrtPriceX96));
        hook.initializePool(sqrtPriceX96, centre - HALF_WIDTH, centre + HALF_WIDTH);

        swapRouter = new PoolSwapTest(manager);
        deal(USDC, alice, 10_000_000e6);
        deal(WETH, alice, 10_000 ether);
        deal(USDC, address(this), 10_000_000e6);
        deal(WETH, address(this), 10_000 ether);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(hook), type(uint256).max);
        IERC20(WETH).approve(address(hook), type(uint256).max);
        vm.stopPrank();
        IERC20(USDC).approve(address(swapRouter), type(uint256).max);
        IERC20(WETH).approve(address(swapRouter), type(uint256).max);

        // 100 WETH and the USDC that goes with it at the pool's price.
        shares = _liquidityFor(1_000_000e6, 100 ether);
        vm.prank(alice);
        hook.deposit(shares, type(uint256).max, type(uint256).max, alice);
    }

    /// @dev Each venue's two-sided 1 WETH quote, or the selector it reverts with. Returns how many quote.
    function _logVenues() internal returns (uint256 quoting) {
        address[] memory list = priceReference.venues();
        uint256 snapshot = vm.snapshotState();
        for (uint256 i; i < list.length; ++i) {
            (bool ok, uint256 bid, uint256 ask) = priceReference.quoteVenue(i);
            if (ok) {
                ++quoting;
                console2.log(string.concat("  ", names[i], ": bid, ask (USDC, 6 dec)"), bid, ask);
            } else {
                try IPropAMM(list[i]).quote(WETH, USDC, 1 ether) {
                    console2.log(string.concat("  ", names[i], ": quotes one side only"));
                } catch (bytes memory reason) {
                    console2.log(string.concat("  ", names[i], ": reverts"));
                    console2.logBytes4(bytes4(reason));
                }
            }
        }
        vm.revertToState(snapshot);
    }

    function _read() internal returns (bool ok, IPriceReference.Reading memory reading) {
        uint256 snapshot = vm.snapshotState();
        (ok, reading) = priceReference.tryRead();
        vm.revertToState(snapshot);
    }

    function _uniswapV3SqrtPrice() internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,,,,) = IUniswapV3Slot0(UNISWAP_V3_USDC_WETH_005).slot0();
    }

    /// @dev USDC per WETH, 6 decimals, from a USDC/WETH pool sqrt price.
    function _usdcPerWeth(uint160 sqrtPriceX96) internal pure returns (uint256) {
        return (uint256(1) << 192) * 1e18 / (uint256(sqrtPriceX96) * uint256(sqrtPriceX96));
    }

    function _swapExactIn(bool zeroForOne, uint256 amountIn) internal {
        SwapParams memory params = SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: -int256(amountIn),
            sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        swapRouter.swap(poolKey, params, PoolSwapTest.TestSettings(false, false), "");
    }

    /// @dev A rebalance on the reference that sells 5 WETH, executed, with what it did logged.
    function _rebalanceWithSwap(uint256 mid) internal {
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(mid), 300);
        intent.swapZeroForOne = false;
        intent.swapAmountIn = 5 ether;
        intent.maxShortfallBps = 5;
        bytes memory signature = _sign(intent);
        (uint256 usdcBefore, uint256 wethBefore) = hook.totalAssets();

        uint256 gasBefore = gasleft();
        hook.rebalance(intent, signature);
        uint256 gasUsed = gasBefore - gasleft();

        (uint256 usdcAfter, uint256 wethAfter) = hook.totalAssets();
        uint256 received = usdcAfter - usdcBefore;
        assertApproxEqAbs(wethAfter, wethBefore - 5 ether, 2);
        // Within the 30 bps the deployment lets a swap give up against the mid.
        assertGe(received + 2, 5 * mid * 9_970 / 10_000);
        assertEq(hook.tickLower(), _refTick(mid) - 300);
        assertGt(hook.positionLiquidity(), 0);
        console2.log("rebalance with a 5 WETH swap: gas", gasUsed);
        console2.log("USDC received, 5 WETH at the mid:", received, 5 * mid);
    }

    function _exitInFull() internal {
        uint256 shares = hook.balanceOf(alice);
        (uint256 total0, uint256 total1) = hook.totalAssets();
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(shares, 0, 0, alice);
        // Everything but the dust behind the 1,000 locked shares, plus the fees not yet collected.
        assertGe(out0 + 1e3, total0);
        assertGe(out1 + 1e9, total1);
        assertEq(hook.balanceOf(alice), 0);
        console2.log("depositor exits with (USDC 6 dec, WETH wei):", out0, out1);
    }

    //--------------------------//
    // Mined state, ordinary day //
    //--------------------------//

    /// @dev A block whose final state carries four venues' updates: the reference forms and a
    /// swapping rebalance executes against a real venue.
    function test_mined_ordinaryBlock_referenceFormsAndRebalanceSwaps() public {
        _forkAt(BLOCK_ORDINARY_WITH_REFERENCE);
        uint256 quoting = _logVenues();
        (bool ok, IPriceReference.Reading memory reading) = _read();
        console2.log("venues quoting, reference ok, venues used:", quoting, ok, reading.venuesUsed);
        console2.log("reference mid, Uniswap v3 0.05% (USDC, 6 dec):", reading.mid, _usdcPerWeth(_uniswapV3SqrtPrice()));

        assertTrue(ok);
        assertEq(quoting, 4);
        assertEq(reading.venuesUsed, 4);
        assertEq(reading.mid, 2_417_393_525);

        _deployVaultAt(_referenceSqrtPrice(reading.mid));
        _rebalanceWithSwap(reading.mid);
    }

    /// @dev A block in which the router filled against two venues with fresh updates. By the end of
    /// the block nothing quotes: no reference, the rebalance is refused, the depositor exits.
    function test_mined_ordinaryBlock_withoutReferenceTheRebalanceIsRefused() public {
        _forkAt(BLOCK_ORDINARY_WITHOUT_REFERENCE);
        uint256 quoting = _logVenues();
        (bool ok, IPriceReference.Reading memory reading) = _read();
        console2.log("venues quoting, reference ok, venues used:", quoting, ok, reading.venuesUsed);
        assertFalse(ok);
        assertEq(quoting, 0);

        _deployVaultAt(_uniswapV3SqrtPrice());
        (, int24 poolTick,,) = manager.getSlot0(poolKey.toId());
        ICuratedVault.RebalanceIntent memory intent = _intent(_floor(poolTick), 300);
        (bool executed, ICuratedVault.Refusal reason) = hook.tryRebalance(intent, _sign(intent));
        assertFalse(executed);
        assertEq(uint8(reason), uint8(ICuratedVault.Refusal.NoReference));
        _exitInFull();
    }

    //-------------------------------------------//
    // Mined state, at the router's place in a block //
    //-------------------------------------------//

    /// @dev The same question at the exact place LambdaClass's router swapped in a mined block.
    /// The block is replayed up to the router's transaction (index 11 of block 26,345,301, 5 Nov
    /// 2026), so the updates that landed above it are in the state and nothing after it is. The
    /// router filled at Goliath there. Three venues quote, the reference forms, and the hook's
    /// rebalance swaps in the router's place.
    function test_mined_atTheRoutersPlace_referenceFormsAndRebalanceSwaps() public {
        _forkAtTransaction(ROUTER_SWAP_IN_26345301, 26_345_301);
        uint256 quoting = _logVenues();
        (bool ok, IPriceReference.Reading memory reading) = _read();
        console2.log("venues quoting, reference ok, venues used:", quoting, ok, reading.venuesUsed);

        assertTrue(ok);
        assertEq(quoting, 3);
        assertEq(reading.venuesUsed, 3);
        assertEq(reading.mid, 2_410_003_113);

        _deployVaultAt(_referenceSqrtPrice(reading.mid));
        _rebalanceWithSwap(reading.mid);
    }

    /// @dev Another router swap (index 10 of block 26,345,457, filled at TaurusFi): two venues
    /// quote two-sided at its place, and a quorum of three is not met.
    function test_mined_atTheRoutersPlace_twoVenuesAreNotAQuorum() public {
        _forkAtTransaction(ROUTER_SWAP_IN_26345457, 26_345_457);
        uint256 quoting = _logVenues();
        (bool ok, IPriceReference.Reading memory reading) = _read();
        console2.log("venues quoting, reference ok, venues used:", quoting, ok, reading.venuesUsed);

        assertEq(quoting, 2);
        assertFalse(ok);
        assertEq(reading.venuesUsed, 2);

        // With a quorum of two the same read is a reference.
        priceReference.setConfig(PropAmmReference.Config(50, 2, 600_000));
        (ok, reading) = _read();
        assertTrue(ok);
        assertEq(reading.mid, 2_431_641_112);
    }

    //------------------------------//
    // 29 October 2026, around 20:24 //
    //------------------------------//

    /// @dev Before the break: five venues quote on the block's final state, the reference forms a
    /// basis point or two from Uniswap v3's pool, and the curator's rebalance executes with a swap.
    function test_binanceHour_before_referenceFormsAndRebalanceExecutes() public {
        _forkAt(BLOCK_BEFORE_THE_BREAK);
        uint256 quoting = _logVenues();
        (bool ok, IPriceReference.Reading memory reading) = _read();
        uint256 uniswap = _usdcPerWeth(_uniswapV3SqrtPrice());
        console2.log("venues quoting, reference ok, venues used:", quoting, ok, reading.venuesUsed);
        console2.log("reference mid, Uniswap v3 0.05% (USDC, 6 dec):", reading.mid, uniswap);

        assertTrue(ok);
        assertEq(quoting, 5);
        assertEq(reading.venuesUsed, 5);
        assertEq(reading.mid, 2_308_291_000);
        // The pool and the makers agree to within 10 bps.
        assertApproxEqRel(uniswap, reading.mid, 1e15);

        _deployVaultAt(_referenceSqrtPrice(reading.mid));
        _rebalanceWithSwap(reading.mid);
    }

    /// @dev Inside the break: no venue quotes, so there is no reference. The vault's pool starts at
    /// the price Uniswap v3's pool had reached. The curator's rebalance is refused, whichever price
    /// it follows; the pool trades; the depositor leaves with everything.
    function test_binanceHour_inside_noReferenceRebalanceRefusedPoolTradesDepositorExits() public {
        _forkAt(BLOCK_INSIDE_THE_BREAK);
        uint256 quoting = _logVenues();
        (bool ok, IPriceReference.Reading memory reading) = _read();
        uint160 uniswapSqrtPrice = _uniswapV3SqrtPrice();
        console2.log("venues quoting, reference ok, venues used:", quoting, ok, reading.venuesUsed);
        // 2,308.291 was the makers' mid at 20:06, in the test above.
        console2.log(
            "Uniswap v3 0.05% now, makers' mid at 20:06 (USDC, 6 dec):", _usdcPerWeth(uniswapSqrtPrice), 2_308_291_000
        );
        assertFalse(ok);
        assertEq(quoting, 0);
        assertEq(reading.venuesUsed, 0);
        // Uniswap's pool is 9.8% above where the makers last quoted.
        assertGt(_usdcPerWeth(uniswapSqrtPrice), uint256(2_308_291_000) * 109 / 100);

        _deployVaultAt(uniswapSqrtPrice);
        (, int24 poolTick,,) = manager.getSlot0(poolKey.toId());
        int24 lowerBefore = hook.tickLower();

        // The curator follows the pool's price: refused.
        ICuratedVault.RebalanceIntent memory followsPool = _intent(_floor(poolTick), 300);
        (bool executed, ICuratedVault.Refusal reason) = hook.tryRebalance(followsPool, _sign(followsPool));
        assertFalse(executed);
        assertEq(uint8(reason), uint8(ICuratedVault.Refusal.NoReference));

        // The curator follows the last price the makers quoted: refused as well. Nothing in this
        // block vouches for any price.
        ICuratedVault.RebalanceIntent memory followsLastQuote = _intent(_refTick(2_308_291_000), 300);
        (executed, reason) = hook.tryRebalance(followsLastQuote, _sign(followsLastQuote));
        assertFalse(executed);
        assertEq(uint8(reason), uint8(ICuratedVault.Refusal.NoReference));

        // And with a swap.
        followsPool.swapAmountIn = 5 ether;
        followsPool.maxShortfallBps = 10;
        (executed, reason) = hook.tryRebalance(followsPool, _sign(followsPool));
        assertFalse(executed);
        assertEq(uint8(reason), uint8(ICuratedVault.Refusal.NoReference));
        assertEq(hook.tickLower(), lowerBefore);
        assertEq(hook.nonce(), 0);

        // The pool still trades, both ways.
        uint256 wethBefore = IERC20(WETH).balanceOf(address(this));
        _swapExactIn(true, 10_000e6);
        uint256 bought = IERC20(WETH).balanceOf(address(this)) - wethBefore;
        assertGt(bought, 0);
        _swapExactIn(false, bought);
        console2.log("pool swaps: WETH bought with 10,000 USDC, then sold back:", bought);

        _exitInFull();
    }

    /// @dev The hook's conversion, before the hook exists: the same library call.
    function _referenceSqrtPrice(uint256 mid) internal pure returns (uint160) {
        return ReferencePrice.toSqrtPriceX96(mid, false);
    }
}
