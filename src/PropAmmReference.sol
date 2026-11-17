// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPropAMM} from "./interfaces/IPropAMM.sol";

interface IERC20Balance {
    function balanceOf(address account) external view returns (uint256);
}

/// @title PropAmmReference
/// @notice A price for one token pair read from proprietary AMMs in the block being executed.
/// @dev Each configured venue is asked for a two-sided quote: the quote-token amount it pays for
/// `baseAmount` of the base token (bid), and the base-token amount it pays for that same quote-token
/// amount (ask). A venue's mid is the average of the two prices. The reference is the median of the
/// mids of the venues that stay within `maxDeviationBps` of the median of all of them, and it only
/// exists when at least `minVenues` of them do.
///
/// Prices are quote-token raw units per base-token raw unit, scaled by 1e18 (`PRICE_SCALE`).
///
/// Venue quotes are state-mutating calls into contracts this one does not control, so every call is
/// gas-capped, a failed or malformed answer only drops that venue, and the token balances this
/// contract holds are required not to fall across a read.
contract PropAmmReference {
    /// @notice One aggregated reading.
    /// @param mid Median of the surviving venues' mids.
    /// @param bestBid Highest bid among the surviving venues.
    /// @param bestAsk Lowest ask among the surviving venues. Can be below `bestBid`: venues cross each other.
    /// @param venuesUsed Number of surviving venues.
    struct Reading {
        uint256 mid;
        uint256 bestBid;
        uint256 bestAsk;
        uint256 venuesUsed;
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

    /// @notice The token priced (WETH in a WETH/USDC reference).
    address public immutable base;
    /// @notice The token prices are expressed in (USDC in a WETH/USDC reference).
    address public immutable quote;
    /// @notice The base-token amount every venue is asked to price.
    uint256 public immutable baseAmount;

    address public owner;
    Config public config;
    address[] internal _venues;

    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event VenuesSet(address[] venues);
    event ConfigSet(uint16 maxDeviationBps, uint8 minVenues, uint32 venueGasLimit);

    error NotOwner();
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
    /// @notice A venue quote reduced a token balance held by this contract.
    error BalanceConsumed(address token);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(
        address owner_,
        address base_,
        address quote_,
        uint256 baseAmount_,
        address[] memory venues_,
        Config memory config_
    ) {
        if (owner_ == address(0) || base_ == address(0) || quote_ == address(0)) {
            revert ZeroAddress();
        }
        if (base_ == quote_) revert InvalidPair();
        if (baseAmount_ == 0 || baseAmount_ > MAX_AMOUNT) revert InvalidBaseAmount();
        base = base_;
        quote = quote_;
        baseAmount = baseAmount_;
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
        _setVenues(venues_);
        _setConfig(config_);
    }

    //----------//
    // Reading  //
    //----------//

    /// @notice Reads the reference, reverting `InsufficientVenues` when it does not exist in this block.
    function read() external returns (Reading memory reading) {
        uint256 quoted;
        (reading, quoted) = _read();
        uint256 required = config.minVenues;
        if (reading.venuesUsed < required) revert InsufficientVenues(quoted, reading.venuesUsed, required);
    }

    /// @notice Reads the reference without reverting when too few venues answer.
    /// @return ok False when fewer than `minVenues` venues survived; `reading` is then not a reference.
    /// @return reading The reading over whatever venues survived.
    function tryRead() external returns (bool ok, Reading memory reading) {
        (reading,) = _read();
        ok = reading.venuesUsed >= config.minVenues;
    }

    /// @notice The two-sided quote of the configured venue at `index`, as prices.
    /// @dev The same code path `read` runs per venue. `ok` is false for an unusable venue.
    function quoteVenue(uint256 index) external returns (bool ok, uint256 bid, uint256 ask) {
        (ok, bid, ask) = _quoteVenue(_venues[index], config.venueGasLimit);
    }

    function venues() external view returns (address[] memory) {
        return _venues;
    }

    //---------//
    // Config  //
    //---------//

    function setVenues(address[] calldata venues_) external onlyOwner {
        _setVenues(venues_);
    }

    function setConfig(Config calldata config_) external onlyOwner {
        _setConfig(config_);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    function _setVenues(address[] memory venues_) internal {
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
    }

    function _setConfig(Config memory config_) internal {
        if (config_.minVenues == 0 || config_.maxDeviationBps > BPS || config_.venueGasLimit == 0) {
            revert InvalidConfig();
        }
        config = config_;
        emit ConfigSet(config_.maxDeviationBps, config_.minVenues, config_.venueGasLimit);
    }

    //------------//
    // Internals  //
    //------------//

    /// @dev Quotes every venue, keeps the two-sided answers sorted by mid, and aggregates the ones
    /// within `maxDeviationBps` of their median. Never reverts on a venue's behaviour, except when a
    /// venue takes tokens this contract holds.
    function _read() internal returns (Reading memory reading, uint256 quoted) {
        Config memory cfg = config;
        address[] memory list = _venues;
        uint256 n = list.length;

        uint256 baseBalance = IERC20Balance(base).balanceOf(address(this));
        uint256 quoteBalance = IERC20Balance(quote).balanceOf(address(this));

        uint256[] memory mids = new uint256[](n);
        uint256[] memory bids = new uint256[](n);
        uint256[] memory asks = new uint256[](n);

        for (uint256 i; i < n; ++i) {
            (bool ok, uint256 bid, uint256 ask) = _quoteVenue(list[i], cfg.venueGasLimit);
            if (!ok) continue;
            // Insertion sort by mid. The list is at most MAX_VENUES long.
            uint256 mid = (bid + ask) / 2;
            uint256 j = quoted;
            while (j != 0 && mids[j - 1] > mid) {
                mids[j] = mids[j - 1];
                bids[j] = bids[j - 1];
                asks[j] = asks[j - 1];
                --j;
            }
            mids[j] = mid;
            bids[j] = bid;
            asks[j] = ask;
            ++quoted;
        }

        // A zero balance cannot fall, so the second pair of calls is only paid when something is held.
        if (baseBalance != 0) {
            if (IERC20Balance(base).balanceOf(address(this)) < baseBalance) revert BalanceConsumed(base);
        }
        if (quoteBalance != 0) {
            if (IERC20Balance(quote).balanceOf(address(this)) < quoteBalance) revert BalanceConsumed(quote);
        }

        if (quoted == 0) return (reading, 0);

        // Survivors are a contiguous run [lo, hi) of the sorted mids around the median. With an even
        // count the median lies between the two middle mids and both can be out of tolerance, which
        // leaves the run empty.
        uint256 median = _median(mids, 0, quoted);
        uint256 tolerance = median * cfg.maxDeviationBps / BPS;
        uint256 lo;
        while (lo < quoted && mids[lo] < median && median - mids[lo] > tolerance) ++lo;
        uint256 hi = quoted;
        while (hi > lo && mids[hi - 1] > median && mids[hi - 1] - median > tolerance) --hi;
        if (hi == lo) return (reading, quoted);

        reading.venuesUsed = hi - lo;
        reading.mid = _median(mids, lo, hi);
        reading.bestAsk = type(uint256).max;
        for (uint256 i = lo; i < hi; ++i) {
            if (bids[i] > reading.bestBid) reading.bestBid = bids[i];
            if (asks[i] < reading.bestAsk) reading.bestAsk = asks[i];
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
