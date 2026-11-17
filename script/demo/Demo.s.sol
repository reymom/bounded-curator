// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PropAmmReference} from "../../src/PropAmmReference.sol";
import {ICuratedVault} from "../../src/interfaces/ICuratedVault.sol";
import {IPriceReference} from "../../src/interfaces/IPriceReference.sol";
import {PositionLib} from "../../src/libraries/PositionLib.sol";
import {RebalanceLib} from "../../src/libraries/RebalanceLib.sol";
import {ReferencePrice} from "../../src/libraries/ReferencePrice.sol";
import {RebalanceHelper} from "../../src/periphery/RebalanceHelper.sol";
import {TitanFixture} from "../../test/utils/TitanFixture.sol";
import {VaultSetup} from "../../test/utils/VaultSetup.sol";
import {Fmt} from "./Fmt.sol";

interface IUniswapV3Slot0 {
    function slot0() external view returns (uint160 sqrtPriceX96, int24, uint16, uint16, uint16, uint8, bool);
}

/// @notice The vault in three scenes, on forks of mainnet, printed as text. See script/demo/README.md.
/// @dev Nothing is broadcast: every scene runs inside the script's own EVM. Scenes 1 and 2 use the
/// state Titan's builder was preparing for block 26,431,093 (the committed fixture); scene 3 uses
/// two mined blocks of 29 October 2026 with nothing overridden. `SCENE` (1, 2 or 3) runs one scene.
contract Demo is Script {
    function run() external {
        // The scenes deploy with CREATE2 from their own address, which a script may not do itself.
        DemoScenes scenes = new DemoScenes();
        // The hook's two libraries are deployed before any fork is selected: keep them on every fork.
        vm.makePersistent(address(scenes), address(RebalanceLib), address(PositionLib));
        uint256 scene = vm.envOr("SCENE", uint256(0));
        if (scene == 0 || scene == 1) scenes.sceneOne();
        if (scene == 0 || scene == 2) scenes.sceneTwo();
        if (scene == 0 || scene == 3) scenes.sceneThree();
    }
}

/// @notice The scenes themselves: the fork tests' setup, with what happens printed instead of asserted.
contract DemoScenes is TitanFixture, VaultSetup {
    using StateLibrary for IPoolManager;

    string constant FIXTURE = "test/fixtures/titan_26431093.json";
    address constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant UNISWAP_V3_USDC_WETH_005 = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;

    /// @dev 29 Oct 2026, 20:06:11 UTC, eighteen minutes before a Binance hot wallet was drained,
    /// and 20:44:35 UTC, twenty minutes into it. The blocks of test/MinedState.fork.t.sol.
    uint256 constant BLOCK_BEFORE_THE_BREAK = 26_300_679;
    uint256 constant BLOCK_INSIDE_THE_BREAK = 26_300_871;

    bytes32 constant INVENTORY_SWAPPED =
        keccak256("InventorySwapped(bytes32,address,bool,uint256,uint256,uint256,uint256)");

    PropAmmReference priceReference;
    address keeper = makeAddr("keeper");
    address trader = makeAddr("trader");

    struct Fill {
        address venue;
        uint256 amountOut;
        uint256 quote;
        uint256 floor;
    }

    //----------------------------------//
    // Scene 1: the honest curator      //
    //----------------------------------//

    function sceneOne() public {
        Fixture memory fixture = _forkFixture();
        _title("SCENE 1   The honest curator", fixture.targetBlock, "the block Titan's builder was preparing");

        _say("Deploy");
        IPriceReference.Reading memory reading = _deployOnFixture(fixture);
        _row("reference", "5 market makers, quorum 3, tolerance 50 bps");
        _row("vault", "hook and only LP of one USDC/WETH 0.05% pool");
        _row("pool starts", string.concat(Fmt.price(reading.mid), " USDC per WETH, the makers' mid"));
        _logBounds();

        _say("Deposit");
        (uint256 paid0, uint256 paid1) = _depositFor(100 ether);
        _logDeposit(paid0, paid1);

        _say("The reference: 1 WETH quoted by each maker, in this block");
        _logVenues(_fiveNames());
        _logReading(reading);

        _say("The curator signs an intent (EIP-712)");
        int24 centre = _refTick(reading.mid);
        ICuratedVault.RebalanceIntent memory intent = _intent(centre, 300);
        intent.swapZeroForOne = false;
        intent.swapAmountIn = 5 ether;
        intent.maxShortfallBps = 5;
        _logRange("new range", intent);
        _row("range centre", string.concat(_centreGap(intent, reading.mid), " bps from the mid (bound: 30)"));
        _row("inventory", "sell 5.0000 WETH, accept 5 bps under the best quote");

        _say("Anyone submits it");
        _submitAndLogFill(intent, reading.mid);
        _logPosition();
    }

    //----------------------------------//
    // Scene 2: the push                //
    //----------------------------------//

    function sceneTwo() public {
        Fixture memory fixture = _forkFixture();
        _title("SCENE 2   The push", fixture.targetBlock, "same block, same vault, 100 WETH deposited");
        IPriceReference.Reading memory reading = _deployOnFixture(fixture);
        _depositFor(100 ether);
        RebalanceHelper helper = new RebalanceHelper(hook);

        _say("Someone swaps 40,000 USDC into the pool");
        uint256 before = _poolPrice();
        vm.prank(trader);
        _swap(true, -int256(uint256(40_000e6)), TickMath.MIN_SQRT_PRICE + 1);
        uint256 pushed = _poolPrice();
        (, int24 pushedTick,,) = manager.getSlot0(poolKey.toId());
        (, IPriceReference.Reading memory again) = _read();
        _row("pool price before", string.concat(Fmt.right(Fmt.price(before), 11), " USDC per WETH"));
        _row("pool price after", string.concat(Fmt.right(Fmt.price(pushed), 11), "   pushed"));
        _row("reference mid", string.concat(Fmt.right(Fmt.price(again.mid), 11), "   read again: did not move"));
        _row("gap", string.concat(Fmt.right(Fmt.gapBps(pushed, again.mid), 11), " bps"));

        _say("Intent A: a range around the pushed price");
        ICuratedVault.RebalanceIntent memory followsPool = _intent(_floor(pushedTick), 300);
        _logRange("range", followsPool);
        _row("range centre", string.concat(_centreGap(followsPool, reading.mid), " bps from the mid (bound: 30)"));
        _submitAndLogRefusal(followsPool);

        _say("Intent B: a range around the reference, pool still pushed");
        ICuratedVault.RebalanceIntent memory followsReference = _intent(_refTick(reading.mid), 300);
        _logRange("range", followsReference);
        _row("pool price", string.concat(Fmt.gapBps(pushed, again.mid), " bps from the mid (bound: 5, the pool fee)"));
        _submitAndLogRefusal(followsReference);

        _say("A keeper trades the pool back and submits intent B, one transaction");
        deal(WETH, keeper, 100 ether);
        vm.startPrank(keeper);
        IERC20(WETH).approve(address(helper), type(uint256).max);
        (bool zeroForOne, uint256 amountIn, uint256 amountOut) =
            helper.tradeBackAndRebalance(followsReference, _sign(followsReference), 0, 0, 100 ether);
        vm.stopPrank();
        assertFalse(zeroForOne);
        _row("keeper pays", string.concat(Fmt.right(Fmt.weth(amountIn), 11), " WETH"));
        _row("keeper receives", string.concat(Fmt.right(Fmt.usdc(amountOut), 11), " USDC"));
        _row("keeper's price", string.concat(Fmt.right(Fmt.price(amountOut * 1e18 / amountIn), 11), " USDC per WETH"));
        _row(
            "keeper's gain",
            string.concat(
                Fmt.right(Fmt.usdc(amountOut - amountIn * reading.mid / 1e18), 11),
                " USDC at the mid: the pusher's loss"
            )
        );
        _row("pool price", string.concat(Fmt.right(Fmt.price(_poolPrice()), 11), "   back on the reference"));
        _row("result", "EXECUTED");
        _logPosition();
    }

    //----------------------------------//
    // Scene 3: the Binance hour        //
    //----------------------------------//

    function sceneThree() public {
        // Before.
        _forkMined(BLOCK_BEFORE_THE_BREAK);
        _title("SCENE 3   The Binance hour", block.number, "mined state, 29 Oct 2026 20:06:11 UTC");
        _say("18 minutes before a Binance hot wallet is drained");
        uint256 quoting = _logVenues(_nineNames());
        (bool ok, IPriceReference.Reading memory reading) = _read();
        assertTrue(ok);
        _row("makers quoting", string.concat(Fmt.integer(int256(quoting)), " of 9"));
        _logReading(reading);
        uint256 lastMid = reading.mid;
        _row("Uniswap v3 0.05%", string.concat(Fmt.price(_usdcPerWeth(_uniswapV3SqrtPrice())), " USDC per WETH"));

        _deployVault(priceReference, ReferencePrice.toSqrtPriceX96(reading.mid, false));
        _depositFor(100 ether);
        _say("The curator's rebalance: range on the mid, sell 5 WETH");
        ICuratedVault.RebalanceIntent memory intent = _intent(_refTick(reading.mid), 300);
        intent.swapZeroForOne = false;
        intent.swapAmountIn = 5 ether;
        intent.maxShortfallBps = 5;
        _submitAndLogFill(intent, reading.mid);

        // Inside. A fork holds one block's state, so the vault is deployed again here.
        _forkMined(BLOCK_INSIDE_THE_BREAK);
        console2.log(" ");
        _rule();
        console2.log(string.concat(" Block ", Fmt.grouped(block.number), "   mined state, 29 Oct 2026 20:44:35 UTC"));
        _rule();
        _say("20 minutes into it");
        quoting = _logVenues(_nineNames());
        (ok, reading) = _read();
        assertFalse(ok);
        assertEq(quoting, 0);
        uint160 uniswapSqrtPrice = _uniswapV3SqrtPrice();
        uint256 uniswap = _usdcPerWeth(uniswapSqrtPrice);
        _row("makers quoting", "0 of 9");
        _row("reference", "NONE in this block");
        _row("makers' last mid", string.concat(Fmt.right(Fmt.price(lastMid), 11), " USDC per WETH (20:06)"));
        _row(
            "Uniswap v3 0.05%",
            string.concat(Fmt.right(Fmt.price(uniswap), 11), "   ", Fmt.bpsFrom(uniswap, lastMid), " bps from it")
        );

        _say("The same vault on this block: pool at Uniswap's price, 100 WETH in");
        _deployVault(priceReference, uniswapSqrtPrice);
        (uint256 paid0, uint256 paid1) = _depositFor(100 ether);
        _logDeposit(paid0, paid1);
        (, int24 poolTick,,) = manager.getSlot0(poolKey.toId());

        _say("The curator tries to rebalance");
        _row("intent", "a range around the pool's price");
        _submitAndLogRefusal(_intent(_floor(poolTick), 300));
        _row("intent", "a range around the makers' last mid");
        _submitAndLogRefusal(_intent(_refTick(lastMid), 300));
        ICuratedVault.RebalanceIntent memory swapping = _intent(_floor(poolTick), 300);
        swapping.swapAmountIn = 5 ether;
        swapping.maxShortfallBps = 10;
        _row("intent", "around the pool's price, selling 5 WETH");
        _submitAndLogRefusal(swapping);
        _row("position", "where it was; nonce unchanged");
        assertEq(hook.nonce(), 0);

        _say("The pool still trades");
        deal(USDC, trader, 10_000e6);
        vm.startPrank(trader);
        IERC20(USDC).approve(address(swapRouter), type(uint256).max);
        IERC20(WETH).approve(address(swapRouter), type(uint256).max);
        _swap(true, -int256(uint256(10_000e6)), TickMath.MIN_SQRT_PRICE + 1);
        uint256 bought = IERC20(WETH).balanceOf(trader);
        _swap(false, -int256(bought), TickMath.MAX_SQRT_PRICE - 1);
        vm.stopPrank();
        _row("swap 1", string.concat("10,000.00 USDC in, ", Fmt.weth(bought), " WETH out"));
        _row(
            "swap 2",
            string.concat(Fmt.weth(bought), " WETH in, ", Fmt.usdc(IERC20(USDC).balanceOf(trader)), " USDC out")
        );

        _say("The depositor exits, in kind, no signature, no reference");
        uint256 shares = hook.balanceOf(alice);
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(shares, 0, 0, alice);
        assertEq(hook.balanceOf(alice), 0);
        _row(
            "paid in", string.concat(Fmt.right(Fmt.usdc(paid0), 13), " USDC  ", Fmt.right(Fmt.weth(paid1), 9), " WETH")
        );
        _row(
            "withdrawn", string.concat(Fmt.right(Fmt.usdc(out0), 13), " USDC  ", Fmt.right(Fmt.weth(out1), 9), " WETH")
        );
        _row("", "everything she paid in, and the fees of the two swaps");
        _row("shares left", Fmt.integer(int256(hook.balanceOf(alice))));
        console2.log(" ");
    }

    //---------//
    // Setup   //
    //---------//

    function _forkFixture() internal returns (Fixture memory fixture) {
        fixture = _loadFixture(FIXTURE);
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);
    }

    /// @dev The reference over the five venues of the deployment script, Titan's overrides, and the
    /// vault with its pool at the mid the reference reads.
    function _deployOnFixture(Fixture memory fixture) internal returns (IPriceReference.Reading memory reading) {
        address[] memory venues = new address[](5);
        venues[0] = 0x77047Af6CD8f7f84d96A020a2833d24916b75FDE;
        venues[1] = 0x4367985A63063fc970b009c6E599e9225181f551;
        venues[2] = 0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a;
        venues[3] = 0x20861433D9119B866EEB398cb1ad46652A3cF953;
        venues[4] = 0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3;
        priceReference = new PropAmmReference(WETH, USDC, 1 ether, venues, PropAmmReference.Config(50, 3, 350_000));
        _applyOverrides(fixture);
        bool ok;
        (ok, reading) = _read();
        assertTrue(ok, "no reference on the fixture");
        _deployVault(priceReference, ReferencePrice.toSqrtPriceX96(reading.mid, false));
    }

    /// @dev A fork at the end of a mined block, with the reference over the nine router venues.
    function _forkMined(uint256 blockNumber) internal {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), blockNumber);
        address[] memory venues = new address[](9);
        venues[0] = 0x5979458912F80B96d30D4220af8E2e4925A33320;
        venues[1] = 0x71e790dd841c8A9061487cb3E78C288E75cE0B3d;
        venues[2] = 0xB09AAA8933626d7E4C48D65dAd2D77021CFBCA9a;
        venues[3] = 0x00000003f1ec2379e79F58E12EC6C4F51Ee92149;
        venues[4] = 0x20861433D9119B866EEB398cb1ad46652A3cF953;
        venues[5] = 0x99Ab7c1C5eab47801F7937075998527a550fbA8a;
        venues[6] = 0xCF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3;
        venues[7] = 0x77047Af6CD8f7f84d96A020a2833d24916b75FDE;
        venues[8] = 0x4367985A63063fc970b009c6E599e9225181f551;
        priceReference = new PropAmmReference(WETH, USDC, 1 ether, venues, PropAmmReference.Config(50, 3, 600_000));
    }

    /// @dev The hook with the repository's default bounds, its pool at `sqrtPriceX96` with a range
    /// of about 6% either side, and a router for plain swaps.
    function _deployVault(IPriceReference reference_, uint160 sqrtPriceX96) internal {
        manager = IPoolManager(POOL_MANAGER);
        currency0 = Currency.wrap(USDC);
        currency1 = Currency.wrap(WETH);
        curator = vm.addr(curatorKey);
        hook = _deployHook(manager, reference_, address(this), curator, currency0, currency1);
        poolKey = hook.poolKey();
        int24 centre = _floor(TickMath.getTickAtSqrtPrice(sqrtPriceX96));
        hook.initializePool(sqrtPriceX96, centre - HALF_WIDTH, centre + HALF_WIDTH);
        swapRouter = new PoolSwapTest(manager);
        deal(USDC, trader, 1_000_000e6);
        vm.prank(trader);
        IERC20(USDC).approve(address(swapRouter), type(uint256).max);
    }

    /// @dev Alice deposits `wethAmount` and the USDC that goes with it at the pool's price.
    function _depositFor(uint256 wethAmount) internal returns (uint256 paid0, uint256 paid1) {
        deal(USDC, alice, 10_000_000e6);
        deal(WETH, alice, wethAmount * 2);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(hook), type(uint256).max);
        IERC20(WETH).approve(address(hook), type(uint256).max);
        (paid0, paid1) =
            hook.deposit(_liquidityFor(10_000_000e6, wethAmount), type(uint256).max, type(uint256).max, alice);
        vm.stopPrank();
    }

    //----------//
    // Actions  //
    //----------//

    function _read() internal returns (bool ok, IPriceReference.Reading memory reading) {
        uint256 snapshot = vm.snapshotState();
        (ok, reading) = priceReference.tryRead();
        vm.revertToState(snapshot);
    }

    /// @dev A swap on the vault's pool by whoever is pranked.
    function _swap(bool zeroForOne, int256 amountSpecified, uint160 limit) internal {
        swapRouter.swap(
            poolKey, SwapParams(zeroForOne, amountSpecified, limit), PoolSwapTest.TestSettings(false, false), ""
        );
    }

    function _submitAndLogFill(ICuratedVault.RebalanceIntent memory intent, uint256 mid) internal {
        vm.recordLogs();
        (bool executed, ICuratedVault.Refusal reason) = hook.tryRebalance(intent, _sign(intent));
        assertTrue(executed, _refusalName(reason));
        Fill memory fill = _fillFrom(vm.getRecordedLogs());
        uint256 atMid = intent.swapAmountIn * mid / 1e18;
        assertGe(fill.amountOut, fill.floor);
        _row("result", "EXECUTED");
        _row("sold to", string.concat(_name(fill.venue), ", the best quote for the size"));
        _row("best quote", string.concat(Fmt.right(Fmt.usdc(fill.quote), 10), " USDC"));
        _row("floor", string.concat(Fmt.right(Fmt.usdc(fill.floor), 10), " USDC   quote less 5 bps"));
        _row("received", string.concat(Fmt.right(Fmt.usdc(fill.amountOut), 10), " USDC   at or above the floor"));
        _row("5 WETH at mid", string.concat(Fmt.right(Fmt.usdc(atMid), 10), " USDC"));
        _row("fill vs mid", string.concat(Fmt.right(Fmt.bpsFrom(fill.amountOut, atMid), 10), " bps"));
    }

    function _submitAndLogRefusal(ICuratedVault.RebalanceIntent memory intent) internal {
        (bool executed, ICuratedVault.Refusal reason) = hook.tryRebalance(intent, _sign(intent));
        assertFalse(executed, "the intent executed");
        _row("result", string.concat("REFUSED  ", _refusalName(reason)));
        _row("", _refusalWhy(reason));
    }

    function _fillFrom(Vm.Log[] memory logs) internal pure returns (Fill memory fill) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != INVENTORY_SWAPPED) continue;
            fill.venue = address(uint160(uint256(logs[i].topics[2])));
            (,, fill.amountOut, fill.quote, fill.floor) =
                abi.decode(logs[i].data, (bool, uint256, uint256, uint256, uint256));
        }
    }

    //----------//
    // Reading  //
    //----------//

    function _uniswapV3SqrtPrice() internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,,,,) = IUniswapV3Slot0(UNISWAP_V3_USDC_WETH_005).slot0();
    }

    /// @dev USDC per WETH, 6 decimals, from a USDC/WETH pool sqrt price.
    function _usdcPerWeth(uint160 sqrtPriceX96) internal pure returns (uint256) {
        return (uint256(1) << 192) * 1e18 / (uint256(sqrtPriceX96) * uint256(sqrtPriceX96));
    }

    function _poolPrice() internal view returns (uint256) {
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(poolKey.toId());
        return _usdcPerWeth(sqrtPriceX96);
    }

    /// @dev Distance of the range's centre from the reference mid, in basis points, as the vault rounds it.
    function _centreGap(ICuratedVault.RebalanceIntent memory intent, uint256 mid)
        internal
        view
        returns (string memory)
    {
        int24 centre = (intent.tickLower + intent.tickUpper) / 2;
        return
            Fmt.grouped(
                ReferencePrice.deviationBps(TickMath.getSqrtPriceAtTick(centre), hook.referenceSqrtPriceX96(mid))
            );
    }

    //-----------//
    // Printing  //
    //-----------//

    function _rule() internal pure {
        console2.log("========================================================================");
    }

    function _title(string memory title, uint256 blockNumber, string memory note) internal pure {
        console2.log(" ");
        _rule();
        console2.log(string.concat(" ", title));
        console2.log(string.concat(" Mainnet fork, block ", Fmt.grouped(blockNumber), ": ", note));
        _rule();
    }

    function _say(string memory text) internal pure {
        console2.log(" ");
        console2.log(string.concat(" ", text));
    }

    function _row(string memory label, string memory value) internal pure {
        console2.log(string.concat("   ", Fmt.left(label, 18), value));
    }

    function _logBounds() internal view {
        _row(
            "fixed bounds",
            string.concat("range centre within ", Fmt.grouped(hook.deviationCeilingBps()), " bps of the mid")
        );
        _row("", string.concat("pool price within ", Fmt.grouped(hook.poolDeviationCeilingBps()), " bps of the mid"));
        _row("", string.concat("swap floor at most ", Fmt.grouped(hook.shortfallCeilingBps()), " bps under the quote"));
    }

    function _logDeposit(uint256 paid0, uint256 paid1) internal pure {
        _row("Alice pays", string.concat(Fmt.usdc(paid0), " USDC and ", Fmt.weth(paid1), " WETH"));
    }

    function _logReading(IPriceReference.Reading memory reading) internal pure {
        _row(
            "reference",
            string.concat(
                "mid ", Fmt.price(reading.mid), "  from ", Fmt.grouped(reading.venuesUsed), " makers (median)"
            )
        );
        _row("", string.concat("best bid ", Fmt.price(reading.bestBid), "  best ask ", Fmt.price(reading.bestAsk)));
    }

    /// @dev Each venue's two-sided quote for 1 WETH. Returns how many quote.
    function _logVenues(string[9] memory names) internal returns (uint256 quoting) {
        uint256 count = priceReference.venues().length;
        console2.log(string.concat("   ", Fmt.left("maker", 12), Fmt.right("bid", 12), Fmt.right("ask", 14)));
        uint256 snapshot = vm.snapshotState();
        for (uint256 i; i < count; ++i) {
            (bool ok, uint256 bid, uint256 ask) = priceReference.quoteVenue(i);
            if (ok) ++quoting;
            console2.log(
                string.concat(
                    "   ",
                    Fmt.left(names[i], 12),
                    ok
                        ? string.concat(Fmt.right(Fmt.price(bid), 12), Fmt.right(Fmt.price(ask), 14))
                        : string.concat(Fmt.right("-", 12), Fmt.right("-", 14), "   no quote")
                )
            );
        }
        vm.revertToState(snapshot);
    }

    function _logRange(string memory label, ICuratedVault.RebalanceIntent memory intent) internal pure {
        _row(
            label,
            string.concat(
                Fmt.price(_usdcPerWeth(TickMath.getSqrtPriceAtTick(intent.tickUpper))),
                " to ",
                Fmt.price(_usdcPerWeth(TickMath.getSqrtPriceAtTick(intent.tickLower))),
                " USDC per WETH"
            )
        );
    }

    function _logPosition() internal view {
        (uint256 total0, uint256 total1) = hook.totalAssets();
        _row(
            "position now",
            string.concat(
                Fmt.price(_usdcPerWeth(TickMath.getSqrtPriceAtTick(hook.tickUpper()))),
                " to ",
                Fmt.price(_usdcPerWeth(TickMath.getSqrtPriceAtTick(hook.tickLower())))
            )
        );
        _row("vault holds", string.concat(Fmt.usdc(total0), " USDC and ", Fmt.weth(total1), " WETH"));
    }

    function _fiveNames() internal pure returns (string[9] memory names) {
        (names[0], names[1], names[2], names[3], names[4]) = ("Stelaxis", "Goliath", "Bebop", "TaurusFi", "El Zorro");
    }

    function _nineNames() internal pure returns (string[9] memory) {
        return ["Fermi", "Kipseli", "Bebop", "Tempest", "TaurusFi", "Metric", "El Zorro", "Stelaxis", "Goliath"];
    }

    function _name(address venue) internal view returns (string memory) {
        address[] memory venues = priceReference.venues();
        string[9] memory names = venues.length == 5 ? _fiveNames() : _nineNames();
        for (uint256 i; i < venues.length; ++i) {
            if (venues[i] == venue) return names[i];
        }
        return vm.toString(venue);
    }

    function _refusalName(ICuratedVault.Refusal reason) internal pure returns (string memory) {
        string[14] memory names = [
            "None",
            "Expired",
            "InvalidRange",
            "RangeTooNarrow",
            "RateLimited",
            "SwapExceedsInventory",
            "NoReference",
            "RangeOffReference",
            "PoolOffReference",
            "NoSwapQuote",
            "QuoteOffReference",
            "SwapBelowFloor",
            "SwapFailed",
            "PoolPriceMoved"
        ];
        return names[uint8(reason)];
    }

    function _refusalWhy(ICuratedVault.Refusal reason) internal pure returns (string memory) {
        if (reason == ICuratedVault.Refusal.NoReference) return "no maker price in this block, no rebalance";
        if (reason == ICuratedVault.Refusal.RangeOffReference) return "the range is not on the makers' price";
        if (reason == ICuratedVault.Refusal.PoolOffReference) return "the pool's price is not on the makers' price";
        return "";
    }
}
