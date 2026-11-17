// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {LiveProbe} from "../src/probe/LiveProbe.sol";
import {MockToken} from "./mocks/MockToken.sol";
import {MockVenue} from "./mocks/MockVenue.sol";

contract LiveProbeTest is Test {
    MockToken base;
    MockToken quote;
    MockVenue[] venues;
    LiveProbe probe;

    event Probed(
        uint256 indexed blockNumber, uint256 freshMask, bool formed, uint256 mid, uint256 venuesUsed, uint256 timestamp
    );

    function setUp() public {
        base = new MockToken();
        quote = new MockToken();
        address[] memory list = new address[](3);
        for (uint256 i; i < 3; ++i) {
            MockVenue venue = new MockVenue(address(base), 1999e18, 2001e18);
            venues.push(venue);
            list[i] = address(venue);
        }
        PropAmmReference ref =
            new PropAmmReference(address(base), address(quote), 1e18, list, PropAmmReference.Config(50, 3, 300_000));
        probe = new LiveProbe(ref);
    }

    function test_probe_recordsEveryVenueAndTheReading() public {
        vm.expectEmit(true, false, false, false);
        emit Probed(block.number, 0, false, 0, 0, 0);
        (uint256 mask, bool formed,) = probe.probe();
        assertEq(mask, 0x7);
        assertTrue(formed);
    }

    function test_probe_aMissingVenueClearsItsBitAndBreaksTheQuorum() public {
        venues[1].setMode(MockVenue.Mode.Revert);
        (uint256 mask, bool formed,) = probe.probe();
        assertEq(mask, 0x5);
        assertFalse(formed);
    }
}
