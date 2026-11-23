// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPriceReference} from "../../src/interfaces/IPriceReference.sol";
import {IPropAMM} from "../../src/interfaces/IPropAMM.sol";

/// @notice A reference whose answer the test sets, and that can try to re-enter its caller.
contract MockReference is IPriceReference {
    address public immutable base;
    address public immutable quote;

    uint256 public mid;
    uint256 public venuesUsed = 5;
    bool public available = true;
    bool public reverting;
    uint256 public reads;

    address public reenterTarget;
    bytes public reenterData;
    bytes public reenterResult;

    error Unavailable();

    constructor(address base_, address quote_, uint256 mid_) {
        base = base_;
        quote = quote_;
        mid = mid_;
    }

    /// @dev The aggregation parameters a `PropAmmReference` exposes: tolerance, quorum, gas per quote.
    function config() external pure returns (uint16, uint8, uint32) {
        return (50, 3, 300_000);
    }

    address[] internal _venues;

    /// @dev What a `PropAmmReference` lists as its venues.
    function venues() external view returns (address[] memory) {
        return _venues;
    }

    function setVenues(address[] calldata venues_) external {
        _venues = venues_;
    }

    function setMid(uint256 mid_) external {
        mid = mid_;
    }

    function setAvailable(bool available_) external {
        available = available_;
    }

    function setReverting(bool reverting_) external {
        reverting = reverting_;
    }

    /// @dev During the next reads, call `target` with `data` and keep what comes back.
    function setReentry(address target, bytes calldata data) external {
        reenterTarget = target;
        reenterData = data;
    }

    address public swapVenue;
    uint256 public swapQuotes = 2;
    /// @dev Added to the venue's own quote, in basis points: a quote the venue will not honour.
    uint256 public quoteMarkupBps;

    function setSwapVenue(address venue, uint256 quotes) external {
        swapVenue = venue;
        swapQuotes = quotes;
    }

    function setQuoteMarkupBps(uint256 markupBps) external {
        quoteMarkupBps = markupBps;
    }

    /// @dev The best quote is whatever the configured venue quotes for the size.
    function tryReadWithQuote(address tokenIn, uint256 amountIn)
        external
        returns (bool ok, Reading memory reading, Quote memory best)
    {
        (ok, reading) = tryRead();
        if (!ok || swapVenue == address(0)) return (ok, reading, best);
        uint256 amountOut = IPropAMM(swapVenue).quote(tokenIn, tokenIn == base ? quote : base, amountIn);
        best.venue = swapVenue;
        best.amountOut = amountOut + amountOut * quoteMarkupBps / 10_000;
        best.quotes = swapQuotes;
    }

    function tryRead() public returns (bool ok, Reading memory reading) {
        ++reads;
        if (reenterTarget != address(0)) {
            (, reenterResult) = reenterTarget.call(reenterData);
        }
        if (reverting) revert Unavailable();
        if (!available) return (false, Reading(mid, 0, 0, 1));
        return (true, Reading(mid, mid - mid / 10_000, mid + mid / 10_000, venuesUsed));
    }
}
