// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {BlockReference} from "../src/BlockReference.sol";
import {IPriceReference} from "../src/interfaces/IPriceReference.sol";
import {ReferencePrice} from "../src/libraries/ReferencePrice.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {MakerWake} from "../src/periphery/MakerWake.sol";
import {MockReference} from "./mocks/MockReference.sol";
import {MockVenue} from "./mocks/MockVenue.sol";

/// @notice A second contract that reads the block reference: an action that only runs on a reading
/// of this block, and reverts without one. It knows nothing of the vault.
contract ReadingGate {
    BlockReference public immutable blockReference;

    event Acted(uint256 mid, uint256 venuesUsed, uint256 wokenMask);

    error NoReading();

    constructor(BlockReference blockReference_) {
        blockReference = blockReference_;
    }

    function act() external returns (uint256 mid) {
        (bool ok, BlockReference.BlockReading memory reading) = blockReference.read();
        if (!ok) revert NoReading();
        emit Acted(reading.mid, reading.venuesUsed, reading.wokenMask);
        return reading.mid;
    }
}

/// @notice The block reference over a mock reference whose answer the test sets and whose reads it
/// counts, with mock makers to wake.
contract BlockReferenceTest is Test {
    // 1,800 USDC per WETH, in the reference's units.
    uint256 constant MID = 1800e6;
    uint256 constant WAKE_AMOUNT = 0.0001 ether;
    uint256 constant READ_GAS = 1_000_000;
    uint256 constant MIN_WAKE_BASE = WAKE_AMOUNT;
    uint256 constant MIN_WAKE_QUOTE = 0.18e6;
    /// @dev What one honest maker pays for a wake sale at its bid, one bp under MID.
    uint256 constant WAKE_OUT = WAKE_AMOUNT * (MID - MID / 10_000) / 1e18;

    event ReadingStored(
        uint256 indexed blockNumber, address indexed caller, uint256 mid, uint256 venuesUsed, uint256 wokenMask
    );
    event Acted(uint256 mid, uint256 venuesUsed, uint256 wokenMask);

    MockERC20 weth;
    MockERC20 usdc;
    MockReference ref;
    BlockReference blockRef;
    address keeper = makeAddr("keeper");

    function setUp() public {
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        ref = new MockReference(address(weth), address(usdc), MID);
        blockRef = new BlockReference(ref, READ_GAS, MIN_WAKE_BASE, MIN_WAKE_QUOTE, IPoolManager(address(0)));
        weth.mint(keeper, 1_000 ether);
        usdc.mint(keeper, 1_000_000e6);
        vm.startPrank(keeper);
        weth.approve(address(blockRef), type(uint256).max);
        usdc.approve(address(blockRef), type(uint256).max);
        vm.stopPrank();
    }

    //----------//
    // Helpers  //
    //----------//

    function _makers(uint256 n) internal returns (address[] memory list, MockVenue[] memory venues) {
        list = new address[](n);
        venues = new MockVenue[](n);
        for (uint256 i; i < n; ++i) {
            venues[i] = new MockVenue(address(weth), MID - MID / 10_000, MID + MID / 10_000);
            weth.mint(address(venues[i]), 1_000 ether);
            usdc.mint(address(venues[i]), 1_000_000e6);
            list[i] = address(venues[i]);
        }
    }

    function _assertReading(BlockReference.BlockReading memory reading, uint256 mid, uint256 wokenMask) internal view {
        assertEq(reading.blockNumber, block.number, "block");
        assertEq(reading.mid, mid, "mid");
        assertEq(reading.sqrtPriceX96, ReferencePrice.toSqrtPriceX96(mid, address(weth) < address(usdc)), "sqrt");
        assertEq(reading.venuesUsed, ref.venuesUsed(), "venues");
        assertEq(reading.wokenMask, wokenMask, "mask");
    }

    //-----------------------//
    // One reading per block //
    //-----------------------//

    function test_read_storesTheReadingAndServesItForTheRestOfTheBlock() public {
        (bool ok, BlockReference.BlockReading memory reading) = blockRef.read();
        assertTrue(ok);
        _assertReading(reading, MID, 0);
        assertEq(ref.reads(), 1);

        // The reference moves later in the block: callers still get the first reading, and the
        // reference is not read again.
        ref.setMid(MID * 2);
        vm.prank(makeAddr("later"));
        (ok, reading) = blockRef.read();
        assertTrue(ok);
        _assertReading(reading, MID, 0);
        assertEq(ref.reads(), 1);
    }

    function test_read_aNewBlockNeedsANewRead() public {
        blockRef.read();
        ref.setMid(MID + 1e6);
        vm.roll(block.number + 1);

        (bool ok, BlockReference.BlockReading memory stored) = blockRef.stored();
        assertFalse(ok);
        assertEq(stored.mid, 0);

        (bool read, BlockReference.BlockReading memory reading) = blockRef.read();
        assertTrue(read);
        _assertReading(reading, MID + 1e6, 0);
        assertEq(ref.reads(), 2);
    }

    /// @dev A reading is never carried into a block whose own read does not form.
    function test_read_anEarlierBlocksReadingIsNeverServed() public {
        blockRef.read();
        vm.roll(block.number + 1);
        ref.setAvailable(false);

        (bool ok, BlockReference.BlockReading memory reading) = blockRef.read();
        assertFalse(ok);
        assertEq(reading.blockNumber, 0);
        assertEq(reading.mid, 0);
        (bool tried, IPriceReference.Reading memory raw) = blockRef.tryRead();
        assertFalse(tried);
        assertEq(raw.venuesUsed, 1);
    }

    /// @dev A failed read stores nothing, so the next caller in the block reads again and can get
    /// one.
    function test_read_noReference_storesNothing_andTheNextReadTriesAgain() public {
        ref.setAvailable(false);
        vm.recordLogs();
        (bool ok,) = blockRef.read();
        assertFalse(ok);
        assertEq(vm.getRecordedLogs().length, 0);
        (bool stored,) = blockRef.stored();
        assertFalse(stored);

        ref.setAvailable(true);
        (bool read, BlockReference.BlockReading memory reading) = blockRef.read();
        assertTrue(read);
        _assertReading(reading, MID, 0);
        assertEq(ref.reads(), 2);
    }

    function test_read_aReferenceThatReverts_isNoReading() public {
        ref.setReverting(true);
        (bool ok,) = blockRef.read();
        assertFalse(ok);
        (bool tried,) = blockRef.tryRead();
        assertFalse(tried);
        (bool stored,) = blockRef.stored();
        assertFalse(stored);
    }

    /// @dev A mid no pool can hold is not stored: a zero mid, here.
    function test_read_aMidNoPoolCanHold_isNoReading() public {
        ref.setMid(0);
        (bool ok,) = blockRef.read();
        assertFalse(ok);
        (bool tried,) = blockRef.tryRead();
        assertFalse(tried);
    }

    /// @dev A read that may store needs the floor of gas left; one served from storage does not.
    function test_read_belowTheGasFloor_reverts_servingDoesNot() public {
        vm.expectPartialRevert(BlockReference.ReadGasTooLow.selector);
        blockRef.read{gas: READ_GAS / 2}();
        vm.expectPartialRevert(BlockReference.ReadGasTooLow.selector);
        blockRef.tryRead{gas: READ_GAS / 2}();
        (bool stored,) = blockRef.stored();
        assertFalse(stored);

        blockRef.read();
        (bool ok, BlockReference.BlockReading memory reading) = blockRef.read{gas: 50_000}();
        assertTrue(ok);
        assertEq(reading.mid, MID);
        assertEq(blockRef.minReadGas(), READ_GAS);
    }

    function test_read_emitsOneEventWithTheBlockTheMidTheVenuesTheMaskAndTheCaller() public {
        vm.roll(1234);
        vm.expectEmit(address(blockRef));
        emit ReadingStored(1234, keeper, MID, 5, 0);
        vm.prank(keeper);
        blockRef.read();

        // Served from storage: no event.
        vm.recordLogs();
        blockRef.read();
        assertEq(vm.getRecordedLogs().length, 0);
    }

    //---------//
    // Waking  //
    //---------//

    function test_wakeAndRead_sellsToEachMakerThenReadsAndStores() public {
        (address[] memory list,) = _makers(3);
        (uint256 wethBefore, uint256 usdcBefore) = (weth.balanceOf(keeper), usdc.balanceOf(keeper));

        vm.expectEmit(address(blockRef));
        emit ReadingStored(block.number, keeper, MID, 5, 7);
        vm.prank(keeper);
        (bool ok, BlockReference.BlockReading memory reading) = blockRef.wakeAndRead(list, true, WAKE_AMOUNT, WAKE_OUT);

        assertTrue(ok);
        _assertReading(reading, MID, 7);
        assertEq(wethBefore - weth.balanceOf(keeper), 3 * WAKE_AMOUNT);
        assertEq(usdc.balanceOf(keeper) - usdcBefore, 3 * WAKE_OUT);
        assertEq(weth.balanceOf(address(blockRef)), 0);
        assertEq(usdc.balanceOf(address(blockRef)), 0);

        // The mask stays with the reading for the rest of the block.
        (, BlockReference.BlockReading memory again) = blockRef.read();
        _assertReading(again, MID, 7);
    }

    //---------------//
    // Constructor   //
    //---------------//

    /// @dev A read that stores must start with the gas of one sale of a wake and of two quotes of
    /// every venue the reference lists, each with the 64th a call keeps back: below that a read
    /// sent with little gas could store what fewer makers said.
    function test_constructor_refusesAReadFloorBelowOneSaleAndTheVenuesQuotes() public {
        vm.expectPartialRevert(BlockReference.ReadGasFloorTooLow.selector);
        this.deployWithFloor(ref, 0);
        vm.expectPartialRevert(BlockReference.ReadGasFloorTooLow.selector);
        this.deployWithFloor(ref, uint256(500_000) * 64 / 63 - 1);
        this.deployWithFloor(ref, uint256(500_000) * 64 / 63);

        // Five venues quoting at 300,000 gas, two quotes each.
        (address[] memory list,) = _makers(5);
        PropAmmReference five =
            new PropAmmReference(address(weth), address(usdc), 1 ether, list, PropAmmReference.Config(50, 3, 300_000));
        uint256 floor = uint256(5) * 2 * 300_000 * 64 / 63;
        vm.expectPartialRevert(BlockReference.ReadGasFloorTooLow.selector);
        this.deployWithFloor(five, floor - 1);
        this.deployWithFloor(five, floor + 1);
    }

    function deployWithFloor(IPriceReference priceRef, uint256 minReadGas) external {
        new BlockReference(priceRef, minReadGas, MIN_WAKE_BASE, MIN_WAKE_QUOTE, IPoolManager(address(0)));
    }

    //----------------------//
    // Woken readings       //
    //----------------------//

    /// @dev The reference lists three venues. A wake that sold the minimum to each of them stores
    /// a woken reading; a plain read, a wake of fewer venues, a wake below the minimum and a wake
    /// in which one sale failed store one that is not.
    function test_woken_onlyAWakeOfEveryVenueForTheMinimumCounts() public {
        (address[] memory list, MockVenue[] memory venues) = _makers(3);
        ref.setVenues(list);

        (, BlockReference.BlockReading memory reading) = blockRef.read();
        assertFalse(reading.woken, "a plain read");

        vm.roll(block.number + 1);
        address[] memory two = new address[](2);
        (two[0], two[1]) = (list[0], list[1]);
        vm.prank(keeper);
        (, reading) = blockRef.wakeAndRead(two, true, WAKE_AMOUNT, WAKE_OUT);
        assertFalse(reading.woken, "two of three venues");

        vm.roll(block.number + 1);
        vm.prank(keeper);
        (, reading) = blockRef.wakeAndRead(list, true, WAKE_AMOUNT - 1, 0);
        assertFalse(reading.woken, "below the minimum");

        vm.roll(block.number + 1);
        venues[2].setSwapReverts(true);
        vm.prank(keeper);
        (, reading) = blockRef.wakeAndRead(list, true, WAKE_AMOUNT, WAKE_OUT);
        assertFalse(reading.woken, "a sale failed");
        assertEq(reading.wokenMask, 3);

        vm.roll(block.number + 1);
        venues[2].setSwapReverts(false);
        vm.prank(keeper);
        (, reading) = blockRef.wakeAndRead(list, true, WAKE_AMOUNT, WAKE_OUT);
        assertTrue(reading.woken);
        assertEq(reading.wokenMask, 7);
    }

    /// @dev A woken reading replaces an unwoken one of its block, once; nothing replaces a woken one.
    function test_woken_replacesAnUnwokenReadingAndNothingReplacesAWokenOne() public {
        (address[] memory list,) = _makers(3);
        ref.setVenues(list);
        blockRef.read();
        ref.setMid(MID + 1e6);

        vm.prank(keeper);
        (bool ok, BlockReference.BlockReading memory reading) = blockRef.wakeAndRead(list, true, WAKE_AMOUNT, WAKE_OUT);
        assertTrue(ok);
        assertTrue(reading.woken);
        assertEq(reading.mid, MID + 1e6, "the woken reading replaced the unwoken one");

        ref.setMid(MID + 2e6);
        vm.prank(keeper);
        (, reading) = blockRef.wakeAndRead(list, true, WAKE_AMOUNT, WAKE_OUT);
        assertEq(reading.mid, MID + 1e6, "a woken reading stays");
        (, reading) = blockRef.read();
        assertEq(reading.mid, MID + 1e6);
    }

    /// @dev A wake that cannot be woken sells nothing when the block already has a reading.
    function test_woken_aWakeThatCannotBeOneSellsNothingOverAReading() public {
        (address[] memory list,) = _makers(3);
        ref.setVenues(list);
        blockRef.read();
        address[] memory two = new address[](2);
        (two[0], two[1]) = (list[0], list[1]);
        uint256 wethBefore = weth.balanceOf(keeper);

        vm.prank(keeper);
        blockRef.wakeAndRead(two, true, WAKE_AMOUNT, WAKE_OUT);
        vm.prank(keeper);
        blockRef.wakeAndRead(list, true, WAKE_AMOUNT - 1, 0);

        assertEq(weth.balanceOf(keeper), wethBefore);
    }

    /// @dev The caller's own wake with its quotes: the dust is sold to every venue of the reference
    /// and the quotes are for what is left.
    function test_wakeAndReadWithQuote_sellsDustToEveryVenueOfTheReference() public {
        (address[] memory list,) = _makers(3);
        ref.setVenues(list);
        uint256 amountIn = 1 ether;
        (uint256 wethBefore, uint256 usdcBefore) = (weth.balanceOf(keeper), usdc.balanceOf(keeper));

        vm.prank(keeper);
        (
            bool ok,
            BlockReference.BlockReading memory reading,
            BlockReference.Ranked memory ranked,
            uint256 sold,
            uint256 paid
        ) = blockRef.wakeAndReadWithQuote(address(weth), amountIn, WAKE_AMOUNT, 1);

        assertTrue(ok);
        assertTrue(reading.woken);
        assertEq(reading.wokenMask, 7);
        assertEq(sold, 3);
        assertEq(paid, 3 * WAKE_OUT);
        assertEq(wethBefore - weth.balanceOf(keeper), 3 * WAKE_AMOUNT);
        assertEq(usdc.balanceOf(keeper) - usdcBefore, 3 * WAKE_OUT);
        assertEq(ranked.venues.length, 3);
        assertEq(ranked.venues[0], list[0]);
        assertEq(ranked.amountsOut[0], (amountIn - 3 * WAKE_AMOUNT) * (MID - MID / 10_000) / 1e18, "for what is left");

        // The block has a woken reading: no more sales.
        vm.prank(keeper);
        (,,, sold,) = blockRef.wakeAndReadWithQuote(address(weth), amountIn, WAKE_AMOUNT, 1);
        assertEq(sold, 0);
    }

    function test_wakeAndReadWithQuote_aSizeSmallerThanTheDustForEveryVenueSellsNone() public {
        (address[] memory list,) = _makers(3);
        ref.setVenues(list);
        vm.prank(keeper);
        (bool ok, BlockReference.BlockReading memory reading,, uint256 sold,) =
            blockRef.wakeAndReadWithQuote(address(weth), 3 * WAKE_AMOUNT - 1, WAKE_AMOUNT, 1);
        assertTrue(ok);
        assertEq(sold, 0);
        assertFalse(reading.woken);
    }

    /// @dev A maker called during the caller's wake cannot read or store.
    function test_wakeAndReadWithQuote_aMakerCalledDuringTheWakeCannotStore() public {
        (address[] memory list, MockVenue[] memory venues) = _makers(3);
        ref.setVenues(list);
        venues[1].setReentry(address(blockRef), abi.encodeCall(blockRef.read, ()));

        vm.prank(keeper);
        blockRef.wakeAndReadWithQuote(address(weth), 1 ether, WAKE_AMOUNT, 1);

        assertEq(bytes4(venues[1].reenterResult()), BlockReference.Reentrancy.selector);
        (, BlockReference.BlockReading memory reading) = blockRef.stored();
        assertTrue(reading.woken);
        assertEq(reading.wokenMask, 7);
    }

    /// @dev A maker whose swap reverts, and one that delivers less than the caller accepts, are
    /// skipped; the caller pays only for the sales that filled.
    function test_wakeAndRead_aFailingOrShortMakerIsSkipped() public {
        (address[] memory list, MockVenue[] memory venues) = _makers(4);
        venues[1].setSwapReverts(true);
        venues[3].setDeliverBps(9_000);
        uint256 wethBefore = weth.balanceOf(keeper);

        vm.prank(keeper);
        (bool ok, BlockReference.BlockReading memory reading) = blockRef.wakeAndRead(list, true, WAKE_AMOUNT, WAKE_OUT);

        assertTrue(ok);
        _assertReading(reading, MID, 5);
        assertEq(wethBefore - weth.balanceOf(keeper), 2 * WAKE_AMOUNT);
    }

    function test_wakeAndRead_sellsTheQuoteToken() public {
        (address[] memory list,) = _makers(2);
        uint256 amount = 1e6;
        uint256 out = amount * 1e18 / (MID + MID / 10_000);
        (uint256 wethBefore, uint256 usdcBefore) = (weth.balanceOf(keeper), usdc.balanceOf(keeper));

        vm.prank(keeper);
        (bool ok, BlockReference.BlockReading memory reading) = blockRef.wakeAndRead(list, false, amount, out);

        assertTrue(ok);
        assertEq(reading.wokenMask, 3);
        assertEq(usdcBefore - usdc.balanceOf(keeper), 2 * amount);
        assertEq(weth.balanceOf(keeper) - wethBefore, 2 * out);
    }

    /// @dev The block already has a reading: it is returned, nothing is sold, the reference is not
    /// read again.
    function test_wakeAndRead_readingAlreadyStored_sellsNothing() public {
        blockRef.read();
        (address[] memory list,) = _makers(3);
        uint256 wethBefore = weth.balanceOf(keeper);

        vm.prank(keeper);
        (bool ok, BlockReference.BlockReading memory reading) = blockRef.wakeAndRead(list, true, WAKE_AMOUNT, WAKE_OUT);

        assertTrue(ok);
        _assertReading(reading, MID, 0);
        assertEq(weth.balanceOf(keeper), wethBefore);
        assertEq(ref.reads(), 1);
    }

    /// @dev The reference does not form after the sales: nothing is stored, the sales stand, and the
    /// caller learns which filled.
    function test_wakeAndRead_noReference_salesStand_maskReturned() public {
        (address[] memory list,) = _makers(3);
        ref.setAvailable(false);
        uint256 wethBefore = weth.balanceOf(keeper);

        vm.prank(keeper);
        (bool ok, BlockReference.BlockReading memory reading) = blockRef.wakeAndRead(list, true, WAKE_AMOUNT, WAKE_OUT);

        assertFalse(ok);
        assertEq(reading.wokenMask, 7);
        assertEq(reading.mid, 0);
        assertEq(wethBefore - weth.balanceOf(keeper), 3 * WAKE_AMOUNT);
        (bool stored,) = blockRef.stored();
        assertFalse(stored);
    }

    function test_wakeAndRead_tooManyVenues_reverts() public {
        address[] memory list = new address[](33);
        vm.expectRevert(BlockReference.TooManyVenues.selector);
        blockRef.wakeAndRead(list, true, WAKE_AMOUNT, WAKE_OUT);
    }

    /// @dev A caller without tokens or an allowance sells nothing with someone else's, and still
    /// gets a plain reading.
    function test_wakeAndRead_strangerSellsNothingOfTheKeepers() public {
        (address[] memory list,) = _makers(2);
        uint256 wethBefore = weth.balanceOf(keeper);

        vm.prank(makeAddr("stranger"));
        (bool ok, BlockReference.BlockReading memory reading) = blockRef.wakeAndRead(list, true, WAKE_AMOUNT, WAKE_OUT);

        assertTrue(ok);
        assertEq(reading.wokenMask, 0);
        assertEq(weth.balanceOf(keeper), wethBefore);
    }

    //----------------------------------------//
    // No price but the reference's, in block //
    //----------------------------------------//

    /// @dev A venue behind the reference that calls back during the read cannot read, and so cannot
    /// store, through the block reference: the reading stored is the outer one.
    function test_noWriter_aVenueCalledDuringTheReadCannotStore() public {
        ref.setReentry(address(blockRef), abi.encodeCall(BlockReference.read, ()));
        vm.recordLogs();
        (bool ok, BlockReference.BlockReading memory reading) = blockRef.read();

        assertTrue(ok);
        _assertReading(reading, MID, 0);
        assertEq(ref.reenterResult(), abi.encodeWithSelector(BlockReference.Reentrancy.selector));
        assertEq(vm.getRecordedLogs().length, 1);
    }

    /// @dev Nor can a maker named in a wake: its sale fills, its call back fails, and the one reading
    /// stored is taken after all the sales.
    function test_noWriter_aMakerCalledDuringTheWakeCannotStore() public {
        (address[] memory list, MockVenue[] memory venues) = _makers(2);
        venues[0].setReentry(
            address(blockRef), abi.encodeCall(BlockReference.wakeAndRead, (list, true, WAKE_AMOUNT, WAKE_OUT))
        );
        vm.recordLogs();
        vm.prank(keeper);
        (bool ok, BlockReference.BlockReading memory reading) = blockRef.wakeAndRead(list, true, WAKE_AMOUNT, WAKE_OUT);

        assertTrue(ok);
        _assertReading(reading, MID, 3);
        assertEq(venues[0].reenterResult(), abi.encodeWithSelector(BlockReference.Reentrancy.selector));
        assertEq(ref.reads(), 1);
    }

    function test_noWriter_theSaleEntryPointIsOnlyForItself() public {
        vm.expectRevert(MakerWake.OnlySelf.selector);
        vm.prank(keeper);
        blockRef.sellToVenue(keeper, address(1), address(weth), address(usdc), 1, 0);
    }

    //-----------------------//
    // As a price reference  //
    //-----------------------//

    function test_tryRead_isTheBlocksReadingInTheReferencesTypes() public {
        assertEq(blockRef.base(), address(weth));
        assertEq(blockRef.quote(), address(usdc));

        (bool ok, IPriceReference.Reading memory reading) = blockRef.tryRead();
        assertTrue(ok);
        assertEq(reading.mid, MID);
        assertEq(reading.bestBid, MID - MID / 10_000);
        assertEq(reading.bestAsk, MID + MID / 10_000);
        assertEq(reading.venuesUsed, 5);

        // The same reading `read` serves, and the reference read once for both.
        ref.setMid(MID * 2);
        (, BlockReference.BlockReading memory stored) = blockRef.read();
        _assertReading(stored, MID, 0);
        (, reading) = blockRef.tryRead();
        assertEq(reading.mid, MID);
        assertEq(reading.bestBid, MID - MID / 10_000);
        assertEq(ref.reads(), 1);
    }

    /// @dev A quote for an exact size is the reference's, read now: the stored reading neither
    /// answers it nor changes for it.
    function test_tryReadWithQuote_readsTheReferenceAgainAndStoresNothing() public {
        blockRef.read();
        ref.setMid(MID * 2);

        (bool ok, IPriceReference.Reading memory reading,) = blockRef.tryReadWithQuote(address(weth), 1 ether);
        assertTrue(ok);
        assertEq(reading.mid, MID * 2);
        assertEq(ref.reads(), 2);
        (, BlockReference.BlockReading memory stored) = blockRef.stored();
        assertEq(stored.mid, MID);
    }

    //--------------------------//
    // The reading with a quote //
    //--------------------------//

    /// @dev A reference over `n` honest venues whose mids step up by one bp, quorum three, and a
    /// block reference over it.
    function _overVenues(uint256 n) internal returns (BlockReference over, MockVenue[] memory venues) {
        address[] memory list = new address[](n);
        venues = new MockVenue[](n);
        for (uint256 i; i < n; ++i) {
            uint256 mid = MID + i * MID / 10_000;
            venues[i] = new MockVenue(address(weth), mid - mid / 100_000, mid + mid / 100_000);
            list[i] = address(venues[i]);
        }
        PropAmmReference propRef =
            new PropAmmReference(address(weth), address(usdc), 1 ether, list, PropAmmReference.Config(50, 3, 300_000));
        // Two quotes of each venue at 300,000 gas, the 64th a call keeps back, and room.
        over = new BlockReference(
            propRef, n * 2 * 300_000 * 64 / 63 + 200_000, MIN_WAKE_BASE, MIN_WAKE_QUOTE, IPoolManager(address(0))
        );
    }

    function _calls(MockVenue[] memory venues) internal view returns (uint256 total) {
        for (uint256 i; i < venues.length; ++i) {
            total += venues[i].calls();
        }
    }

    function test_readWithQuote_plain_readsStoresAndRanksTheBestThree() public {
        (BlockReference over, MockVenue[] memory venues) = _overVenues(5);
        assertEq(over.venueGasLimit(), 300_000);
        assertEq(over.maxDeviationBps(), 50);

        (bool ok, BlockReference.BlockReading memory reading, IPriceReference.Quote memory best, bool wasStored) =
            over.readWithQuote(address(weth), 1 ether);
        assertTrue(ok);
        assertFalse(wasStored);
        assertEq(reading.blockNumber, block.number);
        assertApproxEqAbs(reading.mid, (venues[2].bid() + venues[2].ask()) / 2, 1);
        assertEq(reading.venuesUsed, 5);
        // The highest bids, in order.
        assertEq(best.venue, address(venues[4]));
        assertEq(best.nextVenues[0], address(venues[3]));
        assertEq(best.nextVenues[1], address(venues[2]));
        assertEq(best.amountOut, venues[4].bid());
        assertEq(best.quotes, 5);
        // Two calls per venue for the reading, one more each for the size.
        assertEq(_calls(venues), 15);

        // The reading is the block's, for every other caller.
        (bool again, BlockReference.BlockReading memory served) = over.read();
        assertTrue(again);
        assertEq(served.mid, reading.mid);
        assertEq(_calls(venues), 15);
    }

    /// @dev Nothing of an earlier quote is kept: every venue is asked, for the size and the
    /// direction asked, and ranked on what it says now.
    function test_readWithQuote_stored_asksEveryVenue_now() public {
        (BlockReference over, MockVenue[] memory venues) = _overVenues(5);
        (, BlockReference.BlockReading memory first,,) = over.readWithQuote(address(weth), 1 ether);

        // Later in the block the best venue moves its price down and the lowest moves up.
        venues[4].setPrices(MID - MID / 1_000, MID + MID / 1_000);
        venues[0].setPrices(MID + MID / 2_000, MID + MID / 1_000);
        (bool ok, BlockReference.BlockReading memory reading, IPriceReference.Quote memory best, bool wasStored) =
            over.readWithQuote(address(weth), 2 ether);
        assertTrue(ok);
        assertTrue(wasStored);
        assertEq(reading.mid, first.mid, "the block's mid");
        assertEq(_calls(venues), 15 + 5, "every venue is asked, and the reference is not read again");
        assertEq(best.venue, address(venues[0]));
        assertEq(best.amountOut, 2 * venues[0].bid());
        assertEq(best.nextVenues[0], address(venues[3]));
        assertEq(best.nextVenues[1], address(venues[2]));
        assertEq(best.quotes, 5);

        // The other side is asked of all of them too.
        (,, best,) = over.readWithQuote(address(usdc), 1800e6);
        assertEq(_calls(venues), 15 + 10);
        assertEq(best.venue, address(venues[1]), "lowest ask");
        assertEq(best.quotes, 5);
    }

    function test_readWithQuote_stored_dropsAnAnswerAboveTheBlocksMid() public {
        (BlockReference over, MockVenue[] memory venues) = _overVenues(5);
        (, BlockReference.BlockReading memory reading,,) = over.readWithQuote(address(weth), 1 ether);

        // More than the tolerance above the block's mid: not a quote. A failing venue is none either.
        venues[4].setPrices(reading.mid + reading.mid * 51 / 10_000, reading.mid * 2);
        venues[3].setMode(MockVenue.Mode.ReturnBomb);
        (,, IPriceReference.Quote memory best,) = over.readWithQuote(address(weth), 1 ether);
        assertEq(best.venue, address(venues[2]));
        assertEq(best.quotes, 3);
        assertEq(best.nextVenues[0], address(venues[1]));

        for (uint256 i; i < 3; ++i) {
            venues[i].setMode(MockVenue.Mode.Revert);
        }
        bool ok;
        (ok,, best,) = over.readWithQuote(address(weth), 1 ether);
        assertTrue(ok, "the reading stands without a quote");
        assertEq(best.venue, address(0));
        assertEq(best.quotes, 0);
    }

    /// @dev A plain read came first. The size quote asks the venues, not the reference, and the
    /// price stays the block's.
    function test_readWithQuote_afterAPlainRead_asksTheVenuesNotTheReference_keepsTheBlocksMid() public {
        (BlockReference over, MockVenue[] memory venues) = _overVenues(5);
        (, BlockReference.BlockReading memory first) = over.read();
        assertEq(_calls(venues), 10);

        // Every venue moves up 20 bps later in the block.
        for (uint256 i; i < 5; ++i) {
            venues[i].setPrices(venues[i].bid() + MID / 500, venues[i].ask() + MID / 500);
        }
        (bool ok, BlockReference.BlockReading memory reading, IPriceReference.Quote memory best, bool wasStored) =
            over.readWithQuote(address(weth), 1 ether);
        assertTrue(ok);
        assertTrue(wasStored);
        assertEq(reading.mid, first.mid, "the block's mid");
        assertEq(best.venue, address(venues[4]));
        assertEq(best.quotes, 5);
        assertEq(_calls(venues), 10 + 5);

        over.readWithQuote(address(weth), 1 ether);
        assertEq(_calls(venues), 10 + 5 + 5);
    }

    /// @dev The venues stop quoting after the block's reading was stored: the reading is still
    /// served, with no quote.
    function test_readWithQuote_afterAPlainRead_venuesGone_servesTheReadingWithNoQuote() public {
        (BlockReference over, MockVenue[] memory venues) = _overVenues(3);
        (, BlockReference.BlockReading memory first) = over.read();
        for (uint256 i; i < 3; ++i) {
            venues[i].setMode(MockVenue.Mode.Revert);
        }

        (bool ok, BlockReference.BlockReading memory reading, IPriceReference.Quote memory best, bool wasStored) =
            over.readWithQuote(address(weth), 1 ether);
        assertTrue(ok);
        assertTrue(wasStored);
        assertEq(reading.mid, first.mid);
        assertEq(best.venue, address(0));
    }

    function test_readWithQuote_noReference_storesNothing() public {
        (BlockReference over, MockVenue[] memory venues) = _overVenues(3);
        venues[0].setMode(MockVenue.Mode.Revert);

        (bool ok, BlockReference.BlockReading memory reading, IPriceReference.Quote memory best, bool wasStored) =
            over.readWithQuote(address(weth), 1 ether);
        assertFalse(ok);
        assertFalse(wasStored);
        assertEq(reading.mid, 0);
        assertEq(best.venue, address(0));
        (ok,) = over.stored();
        assertFalse(ok);

        // The next call in the block tries again.
        venues[0].setMode(MockVenue.Mode.Honest);
        (ok,,,) = over.readWithQuote(address(weth), 1 ether);
        assertTrue(ok);
    }

    function test_readWithQuote_aNewBlockKeepsNothing() public {
        (BlockReference over, MockVenue[] memory venues) = _overVenues(5);
        over.readWithQuote(address(weth), 1 ether);
        vm.roll(block.number + 1);
        venues[0].setPrices(MID * 2, MID * 2 + 1);

        (bool ok,, IPriceReference.Quote memory best, bool wasStored) = over.readWithQuote(address(weth), 1 ether);
        assertTrue(ok);
        assertFalse(wasStored);
        assertEq(best.quotes, 4, "the venue far above the mid is no quote");
        assertEq(_calls(venues), 15 + 10 + 5);
    }

    function test_readWithQuote_zeroSize_isTheReadingAlone() public {
        (BlockReference over,) = _overVenues(3);
        (bool ok, BlockReference.BlockReading memory reading, IPriceReference.Quote memory best,) =
            over.readWithQuote(address(usdc), 0);
        assertTrue(ok);
        assertGt(reading.mid, 0);
        assertEq(best.venue, address(0));
    }

    function test_readWithQuote_anotherToken_reverts() public {
        vm.expectRevert(BlockReference.InvalidPair.selector);
        blockRef.readWithQuote(address(this), 1 ether);
    }

    function test_readWithQuote_belowTheGasFloor_reverts_aStoredReadingDoesNot() public {
        (BlockReference over,) = _overVenues(3);
        uint256 floor = over.minReadGas();
        vm.expectPartialRevert(BlockReference.ReadGasTooLow.selector);
        over.readWithQuote{gas: floor - 1}(address(weth), 1 ether);

        over.readWithQuote(address(weth), 1 ether);
        (bool ok,, IPriceReference.Quote memory best,) = over.readWithQuote{gas: 200_000}(address(weth), 1 ether);
        assertTrue(ok);
        assertEq(best.quotes, 3);
    }

    /// @dev A venue asked for a size cannot read, wake or store through the block reference.
    function test_noWriter_aVenueAskedForASizeCannotStore() public {
        (BlockReference over, MockVenue[] memory venues) = _overVenues(3);
        over.readWithQuote(address(weth), 1 ether);
        venues[2].setReentry(address(over), abi.encodeCall(BlockReference.readWithQuote, (address(weth), 1 ether)));
        venues[2].setReenterOnQuote(true);

        (bool ok,, IPriceReference.Quote memory best,) = over.readWithQuote(address(weth), 1 ether);
        assertTrue(ok);
        assertEq(best.quotes, 3);
        assertEq(venues[2].reenterResult(), abi.encodeWithSelector(BlockReference.Reentrancy.selector));
    }

    //-------------------//
    // A second consumer //
    //-------------------//

    function test_secondConsumer_revertsWithoutAReading() public {
        ReadingGate gate = new ReadingGate(blockRef);
        ref.setAvailable(false);
        vm.expectRevert(ReadingGate.NoReading.selector);
        gate.act();
    }

    /// @dev A keeper wakes the makers; a different contract, later in the block, acts on that
    /// reading without reading the reference again.
    function test_secondConsumer_usesTheReadingAWakeStored() public {
        ReadingGate gate = new ReadingGate(blockRef);
        (address[] memory list,) = _makers(3);
        vm.prank(keeper);
        blockRef.wakeAndRead(list, true, WAKE_AMOUNT, WAKE_OUT);
        ref.setMid(MID * 2);

        vm.expectEmit(address(gate));
        emit Acted(MID, 5, 7);
        assertEq(gate.act(), MID);
        assertEq(ref.reads(), 1);

        // The next block is read again.
        vm.roll(block.number + 1);
        assertEq(gate.act(), MID * 2);
        assertEq(ref.reads(), 2);
    }
}
