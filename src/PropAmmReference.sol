// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPropAMM} from "./interfaces/IPropAMM.sol";
import {IPriceReference} from "./interfaces/IPriceReference.sol";

interface IERC20Balance {
    function balanceOf(address account) external view returns (uint256);
}

/// @title PropAmmReference
/// @notice A price for one token pair read from proprietary AMMs in the block being executed.
/// @dev Each configured venue is asked for a two-sided quote: the quote-token amount it pays for
/// `baseAmount` of the base token (bid), and the base-token amount it pays for that same quote-token
/// amount (ask). A venue's mid is the average of the two prices. Venues further than
/// `maxDeviationBps` from the median are dropped, and again around the median of those left, until
/// none is: the reference is the median of a set of venues that are all within `maxDeviationBps` of
/// it, and it only exists when that set has at least `minVenues`.
///
/// Prices are quote-token raw units per base-token raw unit, scaled by 1e18 (`PRICE_SCALE`).
///
/// Venue quotes are state-mutating calls into contracts this one does not control, so every call is
/// gas-capped, a failed or malformed answer only drops that venue, and the token balances this
/// contract holds are required not to fall across a read.
///
/// The venues and the aggregation parameters are fixed at deployment and nobody can change them: a
/// vault that points at this contract is bound by exactly this venue set, quorum and tolerance. A
/// different set is a different reference, and a vault for it a different vault.
contract PropAmmReference is IPriceReference {
    /// @dev The two-sided answers of one read, sorted by mid.
    struct Book {
        uint256[] mids;
        uint256[] bids;
        uint256[] asks;
        address[] venues;
    }

    /// @notice Aggregation parameters, packed in one slot.
    /// @param maxDeviationBps Largest distance from the median, in basis points, a venue's mid may have.
    /// @param minVenues Smallest number of surviving venues that makes a reading.
    /// @param venueGasLimit Gas forwarded to each `quote` call.
    struct Config {
        uint16 maxDeviationBps;
        uint8 minVenues;
        uint32 venueGasLimit;
    }

    uint256 public constant PRICE_SCALE = 1e18;
    uint256 public constant MAX_VENUES = 16;
    uint256 internal constant BPS = 10_000;
    /// @dev Amounts above this are treated as a failed quote, so no venue answer can overflow the arithmetic.
    uint256 internal constant MAX_AMOUNT = type(uint128).max;

    /// @inheritdoc IPriceReference
    /// @dev WETH in a WETH/USDC reference.
    address public immutable base;
    /// @inheritdoc IPriceReference
    /// @dev USDC in a WETH/USDC reference.
    address public immutable quote;
    /// @notice The base-token amount every venue is asked to price.
    uint256 public immutable baseAmount;

    /// @notice The aggregation parameters. Written once, by the constructor.
    Config public config;
    /// @dev Written once, by the constructor.
    address[] internal _venues;

    event VenuesSet(address[] venues);
    event ConfigSet(uint16 maxDeviationBps, uint8 minVenues, uint32 venueGasLimit);

    error ZeroAddress();
    error InvalidPair();
    error InvalidBaseAmount();
    error InvalidConfig();
    error TooManyVenues();
    error DuplicateVenue(address venue);
    /// @notice Fewer venues than `minVenues` gave a usable price.
    /// @param quoted Venues that returned a two-sided quote.
    /// @param used Venues left after discarding outliers.
    /// @param required The configured `minVenues`.
    error InsufficientVenues(uint256 quoted, uint256 used, uint256 required);
    /// @notice No venue behind the reference quoted the size asked.
    error NoQuote();
    /// @notice A venue quote reduced a token balance held by this contract.
    error BalanceConsumed(address token);

    constructor(address base_, address quote_, uint256 baseAmount_, address[] memory venues_, Config memory config_) {
        if (base_ == address(0) || quote_ == address(0)) revert ZeroAddress();
        if (base_ == quote_) revert InvalidPair();
        if (baseAmount_ == 0 || baseAmount_ > MAX_AMOUNT) revert InvalidBaseAmount();
        base = base_;
        quote = quote_;
        baseAmount = baseAmount_;

        uint256 n = venues_.length;
        if (n > MAX_VENUES) revert TooManyVenues();
        for (uint256 i; i < n; ++i) {
            if (venues_[i] == address(0)) revert ZeroAddress();
            for (uint256 j; j < i; ++j) {
                if (venues_[j] == venues_[i]) revert DuplicateVenue(venues_[i]);
            }
        }
        _venues = venues_;
        emit VenuesSet(venues_);

        if (config_.minVenues == 0 || config_.maxDeviationBps > BPS || config_.venueGasLimit == 0) {
            revert InvalidConfig();
        }
        config = config_;
        emit ConfigSet(config_.maxDeviationBps, config_.minVenues, config_.venueGasLimit);
    }

    //----------//
    // Reading  //
    //----------//

    /// @notice Reads the reference, reverting `InsufficientVenues` when it does not exist in this block.
    function read() external returns (Reading memory reading) {
        (uint256 baseBalance, uint256 quoteBalance) = _balances();
        uint256 quoted;
        (reading, quoted,) = _read();
        _requireNotConsumed(baseBalance, quoteBalance);
        uint256 required = config.minVenues;
        if (reading.venuesUsed < required) revert InsufficientVenues(quoted, reading.venuesUsed, required);
    }

    /// @inheritdoc IPriceReference
    /// @dev `ok` is false when fewer than `minVenues` venues survived; `reading` then covers whatever did.
    function tryRead() external returns (bool ok, Reading memory reading) {
        (uint256 baseBalance, uint256 quoteBalance) = _balances();
        (reading,,) = _read();
        _requireNotConsumed(baseBalance, quoteBalance);
        ok = reading.venuesUsed >= config.minVenues;
    }

    /// @inheritdoc IPriceReference
    /// @dev Only venues that survived the outlier filter are asked for the size, and an answer worth
    /// more than `maxDeviationBps` above the mid is not a quote.
    function tryReadWithQuote(address tokenIn, uint256 amountIn)
        external
        returns (bool ok, Reading memory reading, Quote memory best)
    {
        if (tokenIn != base && tokenIn != quote) revert InvalidPair();
        (uint256 baseBalance, uint256 quoteBalance) = _balances();
        address[] memory survivors;
        (reading,, survivors) = _read();
        ok = reading.venuesUsed >= config.minVenues;
        if (ok) best = _bestQuote(survivors, reading.mid, tokenIn, amountIn);
        _requireNotConsumed(baseBalance, quoteBalance);
    }

    /// @notice The best exact-size quote for `amountIn` of `tokenIn`, and the venue that gave it.
    /// @dev Reverts `InsufficientVenues` when there is no reference and `NoQuote` when no venue behind
    /// it quotes the size.
    function bestQuote(address tokenIn, address tokenOut, uint256 amountIn)
        external
        returns (uint256 amountOut, address venue)
    {
        if (!((tokenIn == base && tokenOut == quote) || (tokenIn == quote && tokenOut == base))) {
            revert InvalidPair();
        }
        (uint256 baseBalance, uint256 quoteBalance) = _balances();
        (Reading memory reading, uint256 quoted, address[] memory survivors) = _read();
        uint256 required = config.minVenues;
        if (reading.venuesUsed < required) revert InsufficientVenues(quoted, reading.venuesUsed, required);
        Quote memory best = _bestQuote(survivors, reading.mid, tokenIn, amountIn);
        _requireNotConsumed(baseBalance, quoteBalance);
        if (best.venue == address(0)) revert NoQuote();
        return (best.amountOut, best.venue);
    }

    /// @notice The two-sided quote of the configured venue at `index`, as prices.
    /// @dev The same code path `read` runs per venue. `ok` is false for an unusable venue.
    function quoteVenue(uint256 index) external returns (bool ok, uint256 bid, uint256 ask) {
        (ok, bid, ask) = _quoteVenue(_venues[index], config.venueGasLimit);
    }

    function venues() external view returns (address[] memory) {
        return _venues;
    }

    //------------//
    // Internals  //
    //------------//

    /// @dev Quotes every venue, keeps the two-sided answers sorted by mid, and aggregates the ones
    /// within `maxDeviationBps` of their median. Never reverts on a venue's behaviour.
    /// `survivors` are the venues the reading used.
    function _read() internal returns (Reading memory reading, uint256 quoted, address[] memory survivors) {
        Config memory cfg = config;
        address[] memory list = _venues;
        uint256 n = list.length;
        Book memory book = Book(new uint256[](n), new uint256[](n), new uint256[](n), new address[](n));

        for (uint256 i; i < n; ++i) {
            (bool ok, uint256 bid, uint256 ask) = _quoteVenue(list[i], cfg.venueGasLimit);
            if (!ok) continue;
            // Insertion sort by mid. The list is at most MAX_VENUES long.
            uint256 mid = (bid + ask) / 2;
            uint256 j = quoted;
            while (j != 0 && book.mids[j - 1] > mid) {
                book.mids[j] = book.mids[j - 1];
                book.bids[j] = book.bids[j - 1];
                book.asks[j] = book.asks[j - 1];
                book.venues[j] = book.venues[j - 1];
                --j;
            }
            book.mids[j] = mid;
            book.bids[j] = bid;
            book.asks[j] = ask;
            book.venues[j] = list[i];
            ++quoted;
        }
        if (quoted == 0) return (reading, 0, survivors);

        // Survivors are a contiguous run [lo, hi) of the sorted mids around the median. Dropping
        // an outlier moves the median, so the run is filtered again around its own median until
        // nothing more drops: every survivor is then within the tolerance of the price returned.
        // One pass around the median of all would let half the venues, quoting together, pull it
        // to the edge of the tolerance, drop the honest venue furthest from them and move it again.
        // Each pass drops a venue or is the last. With an even count the median lies between the
        // two middle mids and both can be out of tolerance, which leaves the run empty.
        uint256 lo;
        uint256 hi = quoted;
        while (hi > lo) {
            uint256 median = _median(book.mids, lo, hi);
            uint256 tolerance = median * cfg.maxDeviationBps / BPS;
            uint256 newLo = lo;
            while (newLo < hi && book.mids[newLo] < median && median - book.mids[newLo] > tolerance) ++newLo;
            uint256 newHi = hi;
            while (newHi > newLo && book.mids[newHi - 1] > median && book.mids[newHi - 1] - median > tolerance) {
                --newHi;
            }
            if (newLo == lo && newHi == hi) break;
            (lo, hi) = (newLo, newHi);
        }
        if (hi == lo) return (reading, quoted, survivors);

        reading.venuesUsed = hi - lo;
        reading.mid = _median(book.mids, lo, hi);
        reading.bestAsk = type(uint256).max;
        survivors = new address[](hi - lo);
        for (uint256 i = lo; i < hi; ++i) {
            if (book.bids[i] > reading.bestBid) reading.bestBid = book.bids[i];
            if (book.asks[i] < reading.bestAsk) reading.bestAsk = book.asks[i];
            survivors[i - lo] = book.venues[i];
        }
    }

    /// @dev Asks each of `list` for `amountIn` of `tokenIn` and keeps the largest answer. An answer
    /// worth more than the mid plus `maxDeviationBps` is dropped: no venue pays that much above the
    /// price it just quoted, and a floor built on it would never fill.
    function _bestQuote(address[] memory list, uint256 mid, address tokenIn, uint256 amountIn)
        private
        returns (Quote memory best)
    {
        if (amountIn == 0 || amountIn > MAX_AMOUNT) return best;
        Config memory cfg = config;
        bool selling = tokenIn == base;
        address tokenOut = selling ? quote : base;
        // `amountIn` at the mid, raised by the tolerance. `mid` is at most 2^128 * 1e18, by `_quoteVenue`.
        uint256 atMid = selling ? Math.mulDiv(amountIn, mid, PRICE_SCALE) : Math.mulDiv(amountIn, PRICE_SCALE, mid);
        uint256 ceiling = atMid + atMid * cfg.maxDeviationBps / BPS;

        for (uint256 i; i < list.length; ++i) {
            (bool success, uint256 amountOut) = _quote(list[i], tokenIn, tokenOut, amountIn, cfg.venueGasLimit);
            if (!success || amountOut == 0 || amountOut > ceiling) continue;
            ++best.quotes;
            // The three largest answers, in order.
            if (amountOut > best.amountOut) {
                (best.nextVenues[1], best.nextAmountsOut[1]) = (best.nextVenues[0], best.nextAmountsOut[0]);
                (best.nextVenues[0], best.nextAmountsOut[0]) = (best.venue, best.amountOut);
                (best.venue, best.amountOut) = (list[i], amountOut);
            } else if (amountOut > best.nextAmountsOut[0]) {
                (best.nextVenues[1], best.nextAmountsOut[1]) = (best.nextVenues[0], best.nextAmountsOut[0]);
                (best.nextVenues[0], best.nextAmountsOut[0]) = (list[i], amountOut);
            } else if (amountOut > best.nextAmountsOut[1]) {
                (best.nextVenues[1], best.nextAmountsOut[1]) = (list[i], amountOut);
            }
        }
    }

    function _balances() private view returns (uint256 baseBalance, uint256 quoteBalance) {
        baseBalance = IERC20Balance(base).balanceOf(address(this));
        quoteBalance = IERC20Balance(quote).balanceOf(address(this));
    }

    /// @dev A zero balance cannot fall, so the second pair of calls is only paid when something is held.
    function _requireNotConsumed(uint256 baseBalance, uint256 quoteBalance) private view {
        if (baseBalance != 0) {
            if (IERC20Balance(base).balanceOf(address(this)) < baseBalance) revert BalanceConsumed(base);
        }
        if (quoteBalance != 0) {
            if (IERC20Balance(quote).balanceOf(address(this)) < quoteBalance) revert BalanceConsumed(quote);
        }
    }

    /// @dev Median of the sorted slice `[lo, hi)`, `hi > lo`.
    function _median(uint256[] memory sorted, uint256 lo, uint256 hi) private pure returns (uint256) {
        uint256 count = hi - lo;
        uint256 middle = lo + count / 2;
        if (count % 2 == 1) return sorted[middle];
        return (sorted[middle - 1] + sorted[middle]) / 2;
    }

    /// @dev Bid: `baseAmount` of base in, `quoteOut` of quote out. Ask: that `quoteOut` in, `baseOut`
    /// of base out. A venue is unusable when either call fails, returns zero or an amount above
    /// `MAX_AMOUNT`, or when its own ask is below its own bid (a round trip that returns more than it took).
    function _quoteVenue(address venue, uint256 gasLimit) private returns (bool ok, uint256 bid, uint256 ask) {
        (bool success, uint256 quoteOut) = _quote(venue, base, quote, baseAmount, gasLimit);
        if (!success || quoteOut == 0 || quoteOut > MAX_AMOUNT) return (false, 0, 0);

        uint256 baseOut;
        (success, baseOut) = _quote(venue, quote, base, quoteOut, gasLimit);
        if (!success || baseOut == 0 || baseOut > baseAmount) return (false, 0, 0);

        bid = quoteOut * PRICE_SCALE / baseAmount;
        ask = (quoteOut * PRICE_SCALE + baseOut - 1) / baseOut;
        // `quoteOut` so small that the price rounds to zero is not a quote.
        ok = bid != 0;
    }

    /// @dev `IPropAMM(venue).quote(tokenIn, tokenOut, amountIn)` as a gas-capped low-level call that
    /// reads back one word, so neither a revert nor oversized return data from the venue costs more
    /// than `gasLimit`. An address without code returns no data and counts as a failure.
    function _quote(address venue, address tokenIn, address tokenOut, uint256 amountIn, uint256 gasLimit)
        private
        returns (bool success, uint256 amountOut)
    {
        bytes4 selector = IPropAMM.quote.selector;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, selector)
            mstore(add(ptr, 0x04), tokenIn)
            mstore(add(ptr, 0x24), tokenOut)
            mstore(add(ptr, 0x44), amountIn)
            success := call(gasLimit, venue, 0, ptr, 0x64, 0x00, 0x20)
            success := and(success, gt(returndatasize(), 0x1f))
            amountOut := mload(0x00)
        }
    }
}
