// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {IPriceReference} from "../src/interfaces/IPriceReference.sol";
import {MockToken} from "./mocks/MockToken.sol";
import {MockVenue} from "./mocks/MockVenue.sol";

contract PropAmmReferenceTest is Test {
    uint256 constant BASE_AMOUNT = 1 ether;
    // 1,800 USDC (6 decimals) per WETH (18 decimals), in the reference's price units.
    uint256 constant PX = 1800e6;
    uint16 constant MAX_DEVIATION_BPS = 50;
    uint8 constant MIN_VENUES = 3;
    uint32 constant VENUE_GAS = 300_000;

    MockToken base;
    MockToken quote;
    PropAmmReference ref;
    MockVenue[] venues;

    function setUp() public {
        base = new MockToken();
        quote = new MockToken();
    }

    /// @dev Deploys one honest venue per mid, each with a 2 bps spread around it, and the reference over them.
    function _deploy(uint256[] memory mids) internal {
        address[] memory list = new address[](mids.length);
        for (uint256 i; i < mids.length; ++i) {
            MockVenue venue = new MockVenue(address(base), mids[i] - mids[i] / 10_000, mids[i] + mids[i] / 10_000);
            venues.push(venue);
            list[i] = address(venue);
        }
        _deployOver(list, PropAmmReference.Config(MAX_DEVIATION_BPS, MIN_VENUES, VENUE_GAS));
    }

    /// @dev The venues and the parameters of a reference are its constructor's: another set is another reference.
    function _deployOver(address[] memory list, PropAmmReference.Config memory cfg) internal {
        ref = new PropAmmReference(address(base), address(quote), BASE_AMOUNT, list, cfg);
    }

    function _mids(uint256 a, uint256 b, uint256 c) internal pure returns (uint256[] memory m) {
        m = new uint256[](3);
        (m[0], m[1], m[2]) = (a, b, c);
    }

    function _mids(uint256 a, uint256 b, uint256 c, uint256 d, uint256 e) internal pure returns (uint256[] memory m) {
        m = new uint256[](5);
        (m[0], m[1], m[2], m[3], m[4]) = (a, b, c, d, e);
    }

    function _bps(uint256 px, uint256 bps) internal pure returns (uint256) {
        return px * bps / 10_000;
    }

    //-------------//
    // Aggregation //
    //-------------//

    function test_read_medianOfThree() public {
        _deploy(_mids(PX + 2e6, PX - 1e6, PX));
        PropAmmReference.Reading memory r = ref.read();

        assertEq(r.venuesUsed, 3);
        assertApproxEqAbs(r.mid, PX, 1);
        // Best bid comes from the highest venue, best ask from the lowest.
        assertApproxEqAbs(r.bestBid, PX + 2e6 - _bps(PX + 2e6, 1), 1);
        assertApproxEqAbs(r.bestAsk, PX - 1e6 + _bps(PX - 1e6, 1), 1);
        assertLt(r.bestAsk, r.bestBid, "venues cross each other");
    }

    function test_read_medianOfEvenCountAveragesTheMiddlePair() public {
        uint256[] memory m = new uint256[](4);
        (m[0], m[1], m[2], m[3]) = (PX + 3e6, PX - 1e6, PX + 1e6, PX - 3e6);
        _deploy(m);
        PropAmmReference.Reading memory r = ref.read();

        assertEq(r.venuesUsed, 4);
        assertApproxEqAbs(r.mid, PX, 1);
    }

    function test_read_bidIsTheVenueQuote() public {
        _deploy(_mids(PX, PX, PX));
        PropAmmReference.Reading memory r = ref.read();

        // One base amount in, `bestBid` quote units out; that many quote units in buys back less than one base.
        uint256 quoteOut = venues[0].quote(address(base), address(quote), BASE_AMOUNT);
        uint256 baseOut = venues[0].quote(address(quote), address(base), quoteOut);
        assertEq(r.bestBid, quoteOut * 1e18 / BASE_AMOUNT);
        assertEq(r.bestAsk, (quoteOut * 1e18 + baseOut - 1) / baseOut);
        assertLt(baseOut, BASE_AMOUNT);
    }

    function test_read_discardsOutlierAbove() public {
        // 120 bps above the rest.
        _deploy(_mids(PX, PX + 1e6, PX - 1e6, PX + 2e6, PX + _bps(PX, 120)));
        PropAmmReference.Reading memory r = ref.read();

        assertEq(r.venuesUsed, 4);
        assertApproxEqAbs(r.mid, PX + 0.5e6, 1);
        assertLt(r.bestBid, PX + 3e6, "outlier's bid is not the best bid");
    }

    function test_read_discardsOutliersOnBothSides() public {
        _deploy(_mids(PX - _bps(PX, 300), PX + 1e6, PX, PX - 1e6, PX + _bps(PX, 300)));
        PropAmmReference.Reading memory r = ref.read();

        assertEq(r.venuesUsed, 3);
        assertApproxEqAbs(r.mid, PX, 1);
        assertGt(r.bestAsk, PX - 2e6, "outlier's ask is not the best ask");
    }

    function test_read_keepsVenueAtTheDeviationEdge() public {
        _deploy(_mids(PX, PX, PX + _bps(PX, MAX_DEVIATION_BPS) - 1e3));
        assertEq(ref.read().venuesUsed, 3);

        venues[2].setPrices(PX + _bps(PX, MAX_DEVIATION_BPS) + 1e6, PX + _bps(PX, MAX_DEVIATION_BPS) + 2e6);
        vm.expectRevert(abi.encodeWithSelector(PropAmmReference.InsufficientVenues.selector, 3, 2, MIN_VENUES));
        ref.read();
    }

    function test_read_absurdPriceIsAnOutlier() public {
        _deploy(_mids(PX, PX + 1e6, PX - 1e6, PX + 2e6, PX));
        // Ten times the price, with a consistent spread: a two-sided quote, nowhere near the others.
        venues[4].setPrices(PX * 10, PX * 10 + 1e6);
        PropAmmReference.Reading memory r = ref.read();

        assertEq(r.venuesUsed, 4);
        assertApproxEqAbs(r.mid, PX + 0.5e6, 1);
    }

    //---------//
    // Quorum  //
    //---------//

    function test_read_revertsBelowQuorum() public {
        _deploy(_mids(PX, PX + 1e6, PX - 1e6));
        venues[0].setMode(MockVenue.Mode.Revert);

        vm.expectRevert(abi.encodeWithSelector(PropAmmReference.InsufficientVenues.selector, 2, 2, MIN_VENUES));
        ref.read();
    }

    function test_tryRead_reportsBelowQuorumWithoutReverting() public {
        _deploy(_mids(PX, PX + 1e6, PX - 1e6));
        venues[0].setMode(MockVenue.Mode.Revert);

        (bool ok, PropAmmReference.Reading memory r) = ref.tryRead();
        assertFalse(ok);
        assertEq(r.venuesUsed, 2);
    }

    function test_read_revertsWhenEveryVenueReverts() public {
        _deploy(_mids(PX, PX, PX));
        for (uint256 i; i < 3; ++i) {
            venues[i].setMode(MockVenue.Mode.Revert);
        }

        vm.expectRevert(abi.encodeWithSelector(PropAmmReference.InsufficientVenues.selector, 0, 0, MIN_VENUES));
        ref.read();

        (bool ok, PropAmmReference.Reading memory r) = ref.tryRead();
        assertFalse(ok);
        assertEq(r.mid, 0);
    }

    function test_read_revertsWithNoVenuesConfigured() public {
        _deploy(new uint256[](0));
        vm.expectRevert(abi.encodeWithSelector(PropAmmReference.InsufficientVenues.selector, 0, 0, MIN_VENUES));
        ref.read();
    }

    function test_read_quorumCountsSurvivorsNotAnswers() public {
        // Four answer, two agree: the other two are discarded and the quorum of three fails.
        uint256[] memory m = new uint256[](4);
        (m[0], m[1], m[2], m[3]) = (PX - _bps(PX, 400), PX, PX + 1e6, PX + _bps(PX, 400));
        _deploy(m);

        vm.expectRevert(abi.encodeWithSelector(PropAmmReference.InsufficientVenues.selector, 4, 2, MIN_VENUES));
        ref.read();
    }

    function test_read_evenSplitLeavesNoSurvivors() public {
        // Two venues at each of two prices 500 bps apart: the median falls in the gap, out of
        // tolerance of all four.
        uint256[] memory m = new uint256[](4);
        (m[0], m[1], m[2], m[3]) = (PX, PX + _bps(PX, 500), PX, PX + _bps(PX, 500));
        _deploy(m);

        vm.expectRevert(abi.encodeWithSelector(PropAmmReference.InsufficientVenues.selector, 4, 0, MIN_VENUES));
        ref.read();

        (bool ok, PropAmmReference.Reading memory r) = ref.tryRead();
        assertFalse(ok);
        assertEq(r.venuesUsed, 0);
        assertEq(r.mid, 0);
    }

    //--------------------//
    // Misbehaving venues //
    //--------------------//

    /// @dev Five venues, the last one in `mode`: it is dropped and the other four make the reading.
    function _assertDropped(MockVenue.Mode mode) internal {
        _deploy(_mids(PX, PX + 1e6, PX - 1e6, PX + 2e6, PX));
        venues[4].setMode(mode);
        PropAmmReference.Reading memory r = ref.read();

        assertEq(r.venuesUsed, 4);
        assertApproxEqAbs(r.mid, PX + 0.5e6, 1);

        (bool ok,,) = ref.quoteVenue(4);
        assertFalse(ok);
    }

    function test_read_skipsVenueThatReverts() public {
        _assertDropped(MockVenue.Mode.Revert);
    }

    function test_read_skipsVenueThatOnlyQuotesOneSide() public {
        _assertDropped(MockVenue.Mode.RevertAskOnly);
    }

    function test_read_skipsVenueThatReturnsZero() public {
        _assertDropped(MockVenue.Mode.ReturnZero);
    }

    function test_read_skipsVenueThatReturnsMaxUint() public {
        _assertDropped(MockVenue.Mode.ReturnMax);
    }

    function test_read_skipsVenueThatReturnsNoData() public {
        _assertDropped(MockVenue.Mode.ReturnNothing);
    }

    function test_read_skipsVenueThatReturnsOversizedData() public {
        _assertDropped(MockVenue.Mode.ReturnBomb);
    }

    function test_read_skipsVenueThatBurnsAllItsGas() public {
        _deploy(_mids(PX, PX + 1e6, PX - 1e6, PX + 2e6, PX));
        venues[4].setMode(MockVenue.Mode.BurnGas);

        uint256 gasBefore = gasleft();
        PropAmmReference.Reading memory r = ref.read();
        uint256 used = gasBefore - gasleft();

        assertEq(r.venuesUsed, 4);
        // The burner costs its cap once (the bid call); it never gets an ask call.
        assertGt(used, VENUE_GAS);
        assertLt(used, 2 * uint256(VENUE_GAS));
    }

    /// @dev Two honest venues a basis point apart and two quoting together 100 bps above them, at
    /// a tolerance of 50. The median of the four is half way, which keeps the pair and one honest
    /// venue; around the median of those three the honest one is 100 bps off. What is left is the
    /// pair, and two venues are not a reference. Filtering once returned the pair's price.
    function test_read_halfTheVenuesCannotCarryTheMedian() public {
        uint256 high = PX + _bps(PX, 100);
        uint256[] memory mids = new uint256[](4);
        (mids[0], mids[1], mids[2], mids[3]) = (PX - _bps(PX, 1), PX, high, high);
        _deploy(mids);

        vm.expectRevert(abi.encodeWithSelector(PropAmmReference.InsufficientVenues.selector, 4, 2, 3));
        ref.read();
        (bool ok, IPriceReference.Reading memory r) = ref.tryRead();
        assertFalse(ok);
        assertEq(r.venuesUsed, 2);
    }

    /// @dev With a third honest venue the median of all five is honest, the pair drops in the
    /// first pass and the second changes nothing.
    function test_read_outliersDropAndTheRestStand() public {
        uint256 high = PX + _bps(PX, 100);
        _deploy(_mids(PX - _bps(PX, 1), PX, PX + _bps(PX, 1), high, high));
        PropAmmReference.Reading memory r = ref.read();
        assertEq(r.venuesUsed, 3);
        assertApproxEqAbs(r.mid, PX, 1);
    }

    /// @dev A chain of venues each within the tolerance of the next: the two ends are outside
    /// the tolerance of the median and drop, and the three left stand.
    function test_read_chainOfVenuesKeepsItsMiddle() public {
        _deploy(_mids(PX - _bps(PX, 80), PX - _bps(PX, 40), PX, PX + _bps(PX, 45), PX + _bps(PX, 95)));
        PropAmmReference.Reading memory r = ref.read();
        assertEq(r.venuesUsed, 3);
        assertApproxEqAbs(r.mid, PX, 1);
    }

    function testFuzz_read_survivorsAreWithinTheToleranceOfTheMid(uint256[5] memory offsets) public {
        uint256[] memory mids = new uint256[](5);
        for (uint256 i; i < 5; ++i) {
            mids[i] = PX - _bps(PX, 300) + _bps(PX, bound(offsets[i], 0, 600));
        }
        _deploy(mids);
        (, IPriceReference.Reading memory r) = ref.tryRead();
        if (r.venuesUsed == 0) return;

        // Count the venues within the tolerance of the mid returned: all the survivors are.
        uint256 within;
        for (uint256 i; i < 5; ++i) {
            uint256 distance = mids[i] > r.mid ? mids[i] - r.mid : r.mid - mids[i];
            if (distance <= _bps(r.mid, MAX_DEVIATION_BPS) + 2) ++within;
        }
        assertGe(within, r.venuesUsed);
        // The best bid and ask come from survivors, so they are that close as well.
        assertLe(r.bestBid, r.mid + _bps(r.mid, MAX_DEVIATION_BPS) + 2);
        assertGe(r.bestAsk + _bps(r.mid, MAX_DEVIATION_BPS) + 2, r.mid);
    }

    function test_read_skipsAddressWithoutCode() public {
        _deploy(_mids(PX, PX + 1e6, PX - 1e6));
        address[] memory list = ref.venues();
        address[] memory extended = new address[](4);
        (extended[0], extended[1], extended[2], extended[3]) = (list[0], list[1], list[2], makeAddr("no code"));
        _deployOver(extended, PropAmmReference.Config(MAX_DEVIATION_BPS, MIN_VENUES, VENUE_GAS));

        assertEq(ref.read().venuesUsed, 3);
    }

    function test_read_skipsVenueWhoseOwnQuotesCross() public {
        _deploy(_mids(PX, PX + 1e6, PX - 1e6, PX + 2e6, PX));
        // Ask below bid: selling one base and buying it back returns more than one base.
        venues[4].setPrices(PX + 1e6, PX - 1e6);

        assertEq(ref.read().venuesUsed, 4);
    }

    function test_read_revertsWhenVenueTakesHeldBalance() public {
        _deploy(_mids(PX, PX, PX));
        base.mint(address(ref), 1 ether);
        venues[1].setMode(MockVenue.Mode.Steal);

        vm.expectRevert(abi.encodeWithSelector(PropAmmReference.BalanceConsumed.selector, address(base)));
        ref.read();
    }

    function test_read_toleratesTokensSentIn() public {
        _deploy(_mids(PX, PX, PX));
        base.mint(address(ref), 1 ether);
        quote.mint(address(ref), 1);
        assertEq(ref.read().venuesUsed, 3);
    }

    //--------------------//
    // Exact-size quotes  //
    //--------------------//

    uint256 constant SIZE = 20 ether;

    function _expectedOut(uint256 mid, uint256 amountIn) internal pure returns (uint256) {
        // Selling base at a venue's bid, one basis point under its mid.
        return amountIn * (mid - mid / 10_000) / 1e18;
    }

    function test_bestQuote_picksTheBestVenueForTheSize() public {
        _deploy(_mids(PX, PX + 2e6, PX - 1e6));
        (uint256 amountOut, address venue) = ref.bestQuote(address(base), address(quote), SIZE);

        assertEq(venue, address(venues[1]));
        assertEq(amountOut, _expectedOut(PX + 2e6, SIZE));
        assertEq(amountOut, venues[1].quote(address(base), address(quote), SIZE));
    }

    function test_bestQuote_otherDirection() public {
        _deploy(_mids(PX, PX + 2e6, PX - 1e6));
        // Buying base with the quote token: the lowest ask gives the most.
        uint256 amountIn = 36_000e6;
        (uint256 amountOut, address venue) = ref.bestQuote(address(quote), address(base), amountIn);

        assertEq(venue, address(venues[2]));
        assertEq(amountOut, venues[2].quote(address(quote), address(base), amountIn));
        assertApproxEqRel(amountOut, amountIn * 1e18 / (PX - 1e6), 2e14);
    }

    function test_bestQuote_ignoresAnOutliersBetterQuote() public {
        // The fifth venue pays 3% more, and is an outlier on the 1-base read.
        _deploy(_mids(PX, PX + 1e6, PX - 1e6, PX + 2e6, PX + _bps(PX, 300)));
        (uint256 amountOut, address venue) = ref.bestQuote(address(base), address(quote), SIZE);

        assertEq(venue, address(venues[3]));
        assertEq(amountOut, _expectedOut(PX + 2e6, SIZE));
    }

    function test_bestQuote_skipsVenueThatDoesNotQuoteTheSize() public {
        _deploy(_mids(PX, PX + 2e6, PX - 1e6));
        // The best venue at one base unit has no depth for twenty.
        venues[1].setSizeLimit(5 ether);
        (uint256 amountOut, address venue) = ref.bestQuote(address(base), address(quote), SIZE);

        assertEq(venue, address(venues[0]));
        assertEq(amountOut, _expectedOut(PX, SIZE));

        (bool ok,, IPriceReference.Quote memory best) = ref.tryReadWithQuote(address(base), SIZE);
        assertTrue(ok);
        assertEq(best.quotes, 2);
    }

    function test_bestQuote_dropsAQuoteFarAboveTheMid() public {
        _deploy(_mids(PX, PX + 2e6, PX - 1e6));
        // In line at one base unit, 2% above everyone for this size: not a price it would fill at.
        venues[2].setSizeSkew(SIZE, 10_200);
        (uint256 amountOut, address venue) = ref.bestQuote(address(base), address(quote), SIZE);

        assertEq(venue, address(venues[1]));
        assertEq(amountOut, _expectedOut(PX + 2e6, SIZE));
    }

    function test_bestQuote_revertsWithoutReferenceOrQuote() public {
        _deploy(_mids(PX, PX + 1e6, PX - 1e6));

        vm.expectRevert(PropAmmReference.InvalidPair.selector);
        ref.bestQuote(address(base), address(base), SIZE);
        vm.expectRevert(PropAmmReference.InvalidPair.selector);
        ref.tryReadWithQuote(address(this), SIZE);

        for (uint256 i; i < 3; ++i) {
            venues[i].setSizeLimit(5 ether);
        }
        vm.expectRevert(PropAmmReference.NoQuote.selector);
        ref.bestQuote(address(base), address(quote), SIZE);

        venues[0].setMode(MockVenue.Mode.Revert);
        vm.expectRevert(abi.encodeWithSelector(PropAmmReference.InsufficientVenues.selector, 2, 2, MIN_VENUES));
        ref.bestQuote(address(base), address(quote), SIZE);

        (bool ok, PropAmmReference.Reading memory r, IPriceReference.Quote memory best) =
            ref.tryReadWithQuote(address(base), SIZE);
        assertFalse(ok);
        assertEq(r.venuesUsed, 2);
        assertEq(best.venue, address(0));
        assertEq(best.amountOut, 0);
    }

    function test_tryReadWithQuote_readingMatchesTryRead() public {
        _deploy(_mids(PX, PX + 1e6, PX - 1e6, PX + 2e6, PX + _bps(PX, 300)));
        (bool ok, PropAmmReference.Reading memory r, IPriceReference.Quote memory best) =
            ref.tryReadWithQuote(address(base), SIZE);
        (bool plainOk, PropAmmReference.Reading memory plain) = ref.tryRead();

        assertTrue(ok && plainOk);
        assertEq(r.mid, plain.mid);
        assertEq(r.bestBid, plain.bestBid);
        assertEq(r.bestAsk, plain.bestAsk);
        assertEq(r.venuesUsed, 4);
        assertEq(best.quotes, 4);
    }

    function testFuzz_bestQuote_isTheMaximumOverTheVenuesUsed(uint256[5] memory offsets, uint256 amountIn) public {
        uint256[] memory m = new uint256[](5);
        uint256 highest;
        for (uint256 i; i < 5; ++i) {
            m[i] = PX - _bps(PX, 20) + bound(offsets[i], 0, _bps(PX, 40));
            if (m[i] > highest) highest = m[i];
        }
        _deploy(m);
        amountIn = bound(amountIn, 1e12, 1e24);
        (uint256 amountOut,) = ref.bestQuote(address(base), address(quote), amountIn);
        assertEq(amountOut, _expectedOut(highest, amountIn));
    }

    //--------//
    // Fuzz   //
    //--------//

    function testFuzz_read_midStaysInsideTheVenuesItUsed(uint256[5] memory offsets) public {
        uint256[] memory m = new uint256[](5);
        uint256 lowest = type(uint256).max;
        uint256 highest;
        for (uint256 i; i < 5; ++i) {
            // Within +-20 bps of PX: closer together than the 50 bps tolerance, so nothing is discarded.
            m[i] = PX - _bps(PX, 20) + bound(offsets[i], 0, _bps(PX, 40));
            if (m[i] < lowest) lowest = m[i];
            if (m[i] > highest) highest = m[i];
        }
        _deploy(m);
        PropAmmReference.Reading memory r = ref.read();

        assertEq(r.venuesUsed, 5);
        assertGe(r.mid + 1, lowest);
        assertLe(r.mid, highest + 1);
        assertLe(r.bestBid, highest);
        assertGe(r.bestAsk, lowest);
    }

    function testFuzz_tryRead_neverRevertsAndSurvivorsAgree(uint256[5] memory prices, uint8 modes) public {
        uint256[] memory m = new uint256[](5);
        for (uint256 i; i < 5; ++i) {
            m[i] = bound(prices[i], 1e6, 1e30);
        }
        _deploy(m);
        for (uint256 i; i < 5; ++i) {
            // Bit i set: venue i reverts.
            if (modes >> i & 1 == 1) venues[i].setMode(MockVenue.Mode.Revert);
        }

        (bool ok, PropAmmReference.Reading memory r) = ref.tryRead();

        assertEq(ok, r.venuesUsed >= MIN_VENUES);
        assertLe(r.venuesUsed, 5);
        if (r.venuesUsed == 0) return;

        // Each survivor is within the tolerance of the median of all answers, and so is the returned
        // mid: at least `venuesUsed` answering venues sit within three tolerances of it.
        uint256 lowest = type(uint256).max;
        uint256 highest;
        uint256 inside;
        for (uint256 i; i < 5; ++i) {
            if (modes >> i & 1 == 1) continue;
            uint256 distance = m[i] > r.mid ? m[i] - r.mid : r.mid - m[i];
            if (distance * 10_000 <= r.mid * 3 * MAX_DEVIATION_BPS) ++inside;
            if (m[i] < lowest) lowest = m[i];
            if (m[i] > highest) highest = m[i];
        }
        assertGe(inside, r.venuesUsed);
        // The mock's integer division shows at the top of the price range: one part in 1e12 of slack.
        assertGe(r.mid + 1, lowest);
        assertLe(r.mid, highest + highest / 1e12 + 1);
        assertLe(r.bestBid, highest);
        assertGe(r.bestAsk, lowest);
    }

    //---------//
    // Config  //
    //---------//

    /// @dev Nothing outside the constructor writes the venues or the parameters: the contract has
    /// no owner and no function that takes either.
    function test_config_isFixedAtDeployment() public {
        _deploy(_mids(PX, PX + 1e6, PX - 1e6));
        address[] memory list = ref.venues();
        (uint16 maxDeviationBps, uint8 minVenues, uint32 venueGasLimit) = ref.config();
        assertEq(maxDeviationBps, MAX_DEVIATION_BPS);
        assertEq(minVenues, MIN_VENUES);
        assertEq(venueGasLimit, VENUE_GAS);

        bytes[] memory calls = new bytes[](4);
        calls[0] = abi.encodeWithSignature("setVenues(address[])", new address[](0));
        calls[1] = abi.encodeWithSignature("setConfig((uint16,uint8,uint32))", PropAmmReference.Config(10_000, 1, 1));
        calls[2] = abi.encodeWithSignature("transferOwnership(address)", address(this));
        calls[3] = abi.encodeWithSignature("owner()");
        for (uint256 i; i < calls.length; ++i) {
            (bool ok,) = address(ref).call(calls[i]);
            assertFalse(ok);
        }
        assertEq(ref.venues(), list);
    }

    function test_config_quorumOfTwo() public {
        _deploy(_mids(PX, PX + 1e6, PX - 1e6));
        _deployOver(ref.venues(), PropAmmReference.Config(MAX_DEVIATION_BPS, 2, VENUE_GAS));
        venues[0].setMode(MockVenue.Mode.Revert);

        assertEq(ref.read().venuesUsed, 2);
    }

    function test_constructor_rejectsInvalidValues() public {
        _deploy(_mids(PX, PX, PX));
        address[] memory list = ref.venues();

        vm.expectRevert(PropAmmReference.InvalidConfig.selector);
        _deployOver(list, PropAmmReference.Config(MAX_DEVIATION_BPS, 0, VENUE_GAS));
        vm.expectRevert(PropAmmReference.InvalidConfig.selector);
        _deployOver(list, PropAmmReference.Config(10_001, MIN_VENUES, VENUE_GAS));
        vm.expectRevert(PropAmmReference.InvalidConfig.selector);
        _deployOver(list, PropAmmReference.Config(MAX_DEVIATION_BPS, MIN_VENUES, 0));

        PropAmmReference.Config memory cfg = PropAmmReference.Config(MAX_DEVIATION_BPS, MIN_VENUES, VENUE_GAS);
        list = new address[](2);
        (list[0], list[1]) = (address(venues[0]), address(venues[0]));
        vm.expectRevert(abi.encodeWithSelector(PropAmmReference.DuplicateVenue.selector, address(venues[0])));
        _deployOver(list, cfg);

        list[1] = address(0);
        vm.expectRevert(PropAmmReference.ZeroAddress.selector);
        _deployOver(list, cfg);

        vm.expectRevert(PropAmmReference.TooManyVenues.selector);
        _deployOver(new address[](17), cfg);
    }

    function test_constructor_rejectsInvalidPair() public {
        PropAmmReference.Config memory cfg = PropAmmReference.Config(MAX_DEVIATION_BPS, MIN_VENUES, VENUE_GAS);
        address[] memory none = new address[](0);

        vm.expectRevert(PropAmmReference.InvalidPair.selector);
        new PropAmmReference(address(base), address(base), BASE_AMOUNT, none, cfg);
        vm.expectRevert(PropAmmReference.InvalidBaseAmount.selector);
        new PropAmmReference(address(base), address(quote), 0, none, cfg);
        vm.expectRevert(PropAmmReference.ZeroAddress.selector);
        new PropAmmReference(address(0), address(quote), BASE_AMOUNT, none, cfg);
    }
}
