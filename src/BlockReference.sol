// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";

import {IPriceReference} from "./interfaces/IPriceReference.sol";
import {IPropAMM} from "./interfaces/IPropAMM.sol";
import {ReferencePrice} from "./libraries/ReferencePrice.sol";
import {MakerWake} from "./periphery/MakerWake.sol";

/// @notice The aggregation parameters of a `PropAmmReference`, as its `config` getter returns them.
interface IReferenceConfig {
    function config() external view returns (uint16 maxDeviationBps, uint8 minVenues, uint32 venueGasLimit);
}

/// @notice The venues of a `PropAmmReference`, as its `venues` getter returns them.
interface IReferenceVenues {
    function venues() external view returns (address[] memory);
}

/// @title BlockReference
/// @notice The first reading of a price reference in each block, kept for every caller in that block.
///
/// Bound at deployment to one reference, a `PropAmmReference`. A reading is written only by reading
/// that reference in the block being executed: `wakeAndRead` and `wakeAndReadWithQuote` sell to the
/// makers first and then read it, `read` and `tryRead` read it plainly, and each stores what it
/// returns when the reference forms. Nothing else writes a price. A stored reading is served to every
/// later caller in its block, who pays neither the wake nor the read again, and to nobody after it.
///
/// A reading is woken when the sales before it went to every venue of the reference, each for at
/// least `minWakeBase` of the base token or `minWakeQuote` of the quote token: every maker was a
/// taker in this block before the reference read its price. A plain read stores an unwoken one.
/// A woken reading replaces an unwoken one of the same block, and nothing else replaces a stored
/// reading. The sales run inside this contract's lock, which every call out holds, so a maker
/// cannot read or store while they run. Whoever relies on makers having been woken (the aggregator
/// vault's gate does) asks for `woken`.
///
/// What it does not stop:
/// - A stored reading is the reference's state at the first read in the block, not after later
///   transactions in it. A maker whose quote lands later in the block is not in it, and a later
///   wake changes nothing once the reading is woken.
/// - Whoever wakes first picks the moment, how much is sold above the minimum and who pays. The
///   reading is still the reference's own answer at that moment: its quorum, its median and its
///   outlier filter, and whatever they let through.
/// - A block without a reading stays without one until somebody reads and the reference forms.
///   No reading is carried over from an earlier block.
///
/// A read starved of gas would drop the venues the reference asks last and store what the others
/// said for the whole block, so a read that may store must start with `minReadGas` left: enough
/// for every venue's full allowance.
///
/// `readWithQuote` is the block's reading plus quotes for one exact size. The price is always the
/// block's one reading; the size quotes are taken from the venues when they are asked for. The
/// first size quote of a block comes from the reference, which asks every venue behind it, and the
/// three venues that answered best are kept for the block. Later size quotes ask only those three.
///
/// It is an `IPriceReference` as well, so a contract built for one can point at this one unchanged.
/// `tryRead` is `read` in the reference's own types. `tryReadWithQuote` passes through: it reads
/// the reference again and stores nothing.
/// @dev Holds no tokens: the sales of a wake go from the caller to each maker and back (`MakerWake`).
/// Every entry point that calls out holds one lock, in transient storage, so a venue or a maker
/// called during a read or a wake cannot read, wake or store through this contract.
contract BlockReference is IPriceReference, MakerWake {
    using TransientStateLibrary for IPoolManager;

    /// @notice One block's reading.
    /// @param blockNumber The block it was taken in.
    /// @param mid The reference's mid, quote per base, 1e18 scale.
    /// @param sqrtPriceX96 That mid as a Uniswap pool's sqrt price, in the pair's pool order:
    /// currency0 is the token with the lower address.
    /// @param venuesUsed Venues behind the reading.
    /// @param wokenMask Bit i is set when the wake that preceded the read sold to the i-th maker it
    /// named. Zero for a reading taken without a wake.
    /// @param woken Whether the wake sold to every venue of the reference, each for at least the
    /// minimum. False for a plain read.
    struct BlockReading {
        uint256 blockNumber;
        uint256 mid;
        uint160 sqrtPriceX96;
        uint256 venuesUsed;
        uint256 wokenMask;
        bool woken;
    }

    /// @dev The last stored reading, in four slots: the mid, then the block, the sqrt price, the
    /// venue count, the woken flag and the mask packed in one, then the reference's best bid and ask.
    struct Stored {
        uint256 mid;
        uint48 blockNumber;
        uint160 sqrtPriceX96;
        uint8 venuesUsed;
        bool woken;
        uint32 wokenMask;
        uint256 bestBid;
        uint256 bestAsk;
    }

    /// @dev The venues that quoted a size best the first time one was asked for in `blockNumber`.
    struct QuoteVenues {
        uint48 blockNumber;
        address first;
        address second;
        address third;
    }

    uint256 internal constant PRICE_SCALE = 1e18;
    uint256 internal constant BPS = 10_000;
    /// @dev Sizes and answers above this are not quotes, as in the reference.
    uint256 internal constant MAX_AMOUNT = type(uint128).max;
    /// @notice Most makers one wake can name: the mask is kept in 32 bits.
    uint256 public constant MAX_WAKE_VENUES = 32;
    /// @dev keccak256("BlockReference.lock"), a transient storage slot.
    bytes32 internal constant LOCK_SLOT = 0x09a2261f2dcf1de51383f5fd9caeb47522b6a65ea167419ed16bf5038b7379d3;

    /// @notice The reference every reading comes from.
    IPriceReference public immutable priceReference;
    /// @notice Least gas left at the start of a read that may store, fixed at deployment.
    uint256 public immutable minReadGas;
    /// @notice The PoolManager whose open balances the sales and the size quotes are checked
    /// against, or zero for none.
    IPoolManager public immutable poolManager;
    /// @notice Least a wake sells to each venue, in the base token, for the reading to count as woken.
    uint256 public immutable minWakeBase;
    /// @notice The same in the quote token.
    uint256 public immutable minWakeQuote;
    /// @inheritdoc IPriceReference
    address public immutable base;
    /// @inheritdoc IPriceReference
    address public immutable quote;
    bool internal immutable _baseIsToken0;
    /// @notice Gas given to each size quote asked of a kept venue: the reference's `venueGasLimit`.
    uint256 public immutable venueGasLimit;
    /// @notice A size quote worth more than the block's mid plus this is dropped: the reference's
    /// `maxDeviationBps`.
    uint256 public immutable maxDeviationBps;

    Stored internal _last;
    QuoteVenues internal _quoteVenues;

    /// @notice A reading was taken and stored for `blockNumber`.
    /// @param caller Who asked for it.
    /// @param wokenMask Bit i is set when the wake before the read sold to the i-th maker named; zero
    /// without a wake.
    event ReadingStored(
        uint256 indexed blockNumber, address indexed caller, uint256 mid, uint256 venuesUsed, uint256 wokenMask
    );

    error Reentrancy();
    error TooManyVenues();
    /// @notice A read that may store started with less than `minReadGas`.
    error ReadGasTooLow(uint256 gasLeft, uint256 minReadGas);
    /// @notice `tokenIn` is neither the base nor the quote token.
    error InvalidPair();

    /// @dev Held across every call out: to the reference, its venues and the makers of a wake.
    modifier nonReentrant() {
        bytes32 slot = LOCK_SLOT;
        bool locked;
        assembly ("memory-safe") {
            locked := tload(slot)
        }
        if (locked) revert Reentrancy();
        assembly ("memory-safe") {
            tstore(slot, 1)
        }
        _;
        assembly ("memory-safe") {
            tstore(slot, 0)
        }
    }

    /// @param minReadGas_ For a `PropAmmReference`, at least two quote calls per venue at its
    /// `venueGasLimit`, each with the 64th a call keeps back, plus the reference's own work. At
    /// least the gas of one sale of a wake and the 64th a call keeps back, so that a read that
    /// stores follows sales that each had their full allowance.
    /// @param minWakeBase_ See `minWakeBase`.
    /// @param minWakeQuote_ See `minWakeQuote`.
    /// @param poolManager_ See `poolManager`.
    constructor(
        IPriceReference priceReference_,
        uint256 minReadGas_,
        uint256 minWakeBase_,
        uint256 minWakeQuote_,
        IPoolManager poolManager_
    ) {
        priceReference = priceReference_;
        minReadGas = minReadGas_;
        (minWakeBase, minWakeQuote) = (minWakeBase_, minWakeQuote_);
        poolManager = poolManager_;
        base = priceReference_.base();
        quote = priceReference_.quote();
        _baseIsToken0 = base < quote;
        (uint16 maxDeviationBps_,, uint32 venueGasLimit_) = IReferenceConfig(address(priceReference_)).config();
        (maxDeviationBps, venueGasLimit) = (maxDeviationBps_, venueGasLimit_);
    }

    //----------//
    // Reading  //
    //----------//

    /// @notice Sells `amount` of the base token (`sellBase`) or of the quote token to each of `venues`,
    /// paid by the caller, then reads the reference and stores the reading for this block.
    /// @dev A sale that fails, or delivers less than `minAmountOut`, is skipped and undone. When the
    /// block already has a woken reading, it is returned and nothing is sold. When it has an unwoken
    /// one, the sales are made, and the reading they wake replaces it if they went to every venue of
    /// the reference. When the reference does not form after the sales, `ok` is false, the sales
    /// stand, and `reading` carries only the mask: a caller that wants nothing sold without a
    /// reading reverts.
    /// @param venues The makers, in order; bit i of the mask stands for `venues[i]`.
    /// @param minAmountOut The least the caller accepts from each maker for `amount`.
    function wakeAndRead(address[] calldata venues, bool sellBase, uint256 amount, uint256 minAmountOut)
        external
        nonReentrant
        returns (bool ok, BlockReading memory reading)
    {
        bool had;
        (had, reading) = _stored();
        if (had && reading.woken) return (true, reading);
        if (venues.length > MAX_WAKE_VENUES) revert TooManyVenues();

        // An unwoken reading is only replaced by a woken one: nothing is sold for a wake that
        // cannot be one.
        bool eligible = amount >= (sellBase ? minWakeBase : minWakeQuote) && _coversReference(venues, type(uint256).max);
        if (had && !eligible) return (true, reading);

        (address tokenIn, address tokenOut) = sellBase ? (base, quote) : (quote, base);
        (uint256 wokenMask,) = _wake(venues, tokenIn, tokenOut, amount, minAmountOut);
        bool woken = eligible && _coversReference(venues, wokenMask);
        if (had && !woken) return (true, reading);

        (ok,) = _readAndStore(wokenMask, woken);
        if (ok) (ok, reading) = _stored();
        else if (!had) reading.wokenMask = wokenMask;
        else ok = true;
    }

    /// @notice The reading of this block and the best quotes for selling `amountIn` of `tokenIn`
    /// (the base or the quote token) for the other one, after a wake of the caller's own: `dust` of
    /// `tokenIn` is sold to every venue of the reference, paid by the caller, and the quotes are
    /// for what is left of `amountIn`.
    /// @dev The caller pays the sales from its balance of `tokenIn` and receives what the makers pay.
    /// Nothing is sold when `dust` is zero, when the block already has a woken reading, or when
    /// `dust` for every venue is more than `amountIn`. After the sales the reading is the stored
    /// one, or the reference read now; a woken reading replaces an unwoken one, and the reading
    /// is stored woken only when every sale filled and `dust` is at least the minimum.
    /// @return ok False when the block has no reading and the reference does not form.
    /// @return reading The block's reading.
    /// @return best Empty when no venue quoted the size.
    /// @return sold How many sales filled.
    /// @return paid What the makers paid the caller in all.
    function wakeAndReadWithQuote(address tokenIn, uint256 amountIn, uint256 dust)
        external
        nonReentrant
        returns (bool ok, BlockReading memory reading, Quote memory best, uint256 sold, uint256 paid)
    {
        if (tokenIn != base && tokenIn != quote) revert InvalidPair();
        uint256 wokenMask;
        bool woken;
        (wokenMask, sold, paid, woken) = _wakeEvery(tokenIn, amountIn, dust);
        (ok, reading, best,) = _readWithQuote(tokenIn, amountIn - sold * dust, wokenMask, woken);
    }

    /// @dev The sales of `wakeAndReadWithQuote`: `dust` of `tokenIn` to every venue of the reference,
    /// unless the block already has a woken reading or `dust` for every venue is more than `amountIn`.
    /// @return wokenMask Bit i is set when the sale to the i-th venue of the reference filled.
    /// @return sold How many sales filled.
    /// @return paid What the makers paid the caller in all.
    /// @return woken Whether every sale filled and `dust` is at least the minimum.
    function _wakeEvery(address tokenIn, uint256 amountIn, uint256 dust)
        internal
        returns (uint256 wokenMask, uint256 sold, uint256 paid, bool woken)
    {
        (bool had, BlockReading memory current) = _stored();
        if (had && current.woken) return (0, 0, 0, false);
        address[] memory venues = _referenceVenues();
        uint256 n = venues.length;
        if (dust == 0 || n == 0 || n > MAX_WAKE_VENUES || dust * n > amountIn) return (0, 0, 0, false);

        (wokenMask, paid) = _wake(venues, tokenIn, tokenIn == base ? quote : base, dust, 1);
        for (uint256 i; i < n; ++i) {
            if (wokenMask >> i & 1 == 1) ++sold;
        }
        woken = sold == n && dust >= (tokenIn == base ? minWakeBase : minWakeQuote);
    }

    /// @notice The reading of this block: the stored one, or else a plain read of the reference,
    /// stored when it forms.
    /// @return ok False when the reference does not form in this block, so far.
    function read() external nonReentrant returns (bool ok, BlockReading memory reading) {
        (ok, reading) = _stored();
        if (ok) return (ok, reading);
        (ok,) = _readAndStore(0, false);
        if (ok) (ok, reading) = _stored();
    }

    /// @notice The reading of this block and the best quotes for selling exactly `amountIn` of
    /// `tokenIn` (the base or the quote token) for the other one.
    /// @dev The reading is the stored one, or else the reference read now and stored when it forms,
    /// as `read` does. The quotes are always asked now. With the block's three venues kept, only
    /// they are asked. Otherwise the reference is: it asks every venue behind its own reading, and
    /// its best three are kept for the block. An answer worth more than the block's mid plus
    /// `maxDeviationBps` is not a quote. A zero `amountIn` returns the reading and no quote.
    /// @return ok False when the block has no reading and the reference does not form.
    /// @return reading The block's reading.
    /// @return best Empty when no venue quoted the size.
    /// @return wasStored True when the reading was stored before this call.
    function readWithQuote(address tokenIn, uint256 amountIn)
        external
        nonReentrant
        returns (bool ok, BlockReading memory reading, Quote memory best, bool wasStored)
    {
        if (tokenIn != base && tokenIn != quote) revert InvalidPair();
        return _readWithQuote(tokenIn, amountIn, 0, false);
    }

    /// @dev `readWithQuote`, with the reading stored under `wokenMask` and `woken` when the block
    /// has none, or has an unwoken one and this is woken.
    function _readWithQuote(address tokenIn, uint256 amountIn, uint256 wokenMask, bool woken)
        internal
        returns (bool ok, BlockReading memory reading, Quote memory best, bool wasStored)
    {
        (wasStored, reading) = _stored();
        bool replace = wasStored && !reading.woken && woken;
        if (wasStored && !replace && _quoteVenues.blockNumber == block.number) {
            return (true, reading, _askKept(reading.mid, tokenIn, amountIn), true);
        }

        if (gasleft() < minReadGas) revert ReadGasTooLow(gasleft(), minReadGas);
        Reading memory fresh;
        Quote memory asked;
        try priceReference.tryReadWithQuote(tokenIn, amountIn) returns (
            bool ok_, Reading memory fresh_, Quote memory asked_
        ) {
            (ok, fresh, asked) = (ok_, fresh_, asked_);
        } catch {}

        if (!wasStored || replace) {
            if (!ok || !_store(fresh, wokenMask, woken)) {
                // A reading the block already has stays; the reference no longer forms for it.
                return (wasStored, reading, best, wasStored);
            }
            (, reading) = _stored();
        } else if (!ok) {
            // The block keeps its reading; the reference no longer forms, so nobody quotes the size.
            return (true, reading, best, true);
        }

        // The reference dropped answers above its own mid of this read. The block's mid is the
        // one that counts, and it is another when the reading was stored earlier.
        uint256 ceiling = _ceiling(reading.mid, tokenIn, amountIn);
        if (ceiling != 0) {
            _rank(best, asked.venue, asked.amountOut, ceiling);
            _rank(best, asked.nextVenues[0], asked.nextAmountsOut[0], ceiling);
            _rank(best, asked.nextVenues[1], asked.nextAmountsOut[1], ceiling);
            // The reference's count of venues that quoted, less the ones dropped here.
            uint256 named = asked.quotes < 3 ? asked.quotes : 3;
            best.quotes = asked.quotes - (named > best.quotes ? named - best.quotes : 0);
        }
        if (asked.venue != address(0)) {
            _quoteVenues = QuoteVenues(uint48(block.number), asked.venue, asked.nextVenues[0], asked.nextVenues[1]);
        }
        return (true, reading, best, wasStored);
    }

    /// @notice The reading stored in this block, without reading the reference.
    function stored() external view returns (bool ok, BlockReading memory reading) {
        return _stored();
    }

    /// @notice The last reading stored, with the block it was taken in: this block's or an earlier
    /// one's. Empty when there has been none.
    /// @dev Not a price for the block being executed unless `blockNumber` says so. It is for views
    /// that state how old their price is; nothing that moves funds reads it.
    function lastReading() external view returns (BlockReading memory) {
        Stored storage stored_ = _last;
        return BlockReading(
            stored_.blockNumber, stored_.mid, stored_.sqrtPriceX96, stored_.venuesUsed, stored_.wokenMask, stored_.woken
        );
    }

    /// @inheritdoc IPriceReference
    /// @dev `read`, in the reference's types: the stored reading of this block, or else a plain read
    /// of the reference, stored when it forms. When it does not, `reading` is what the reference said.
    function tryRead() external nonReentrant returns (bool ok, Reading memory reading) {
        Stored storage last = _last;
        if (last.blockNumber == block.number && last.sqrtPriceX96 != 0) {
            return (true, Reading(last.mid, last.bestBid, last.bestAsk, last.venuesUsed));
        }
        return _readAndStore(0, false);
    }

    /// @inheritdoc IPriceReference
    /// @dev The reference's own answer, read now: neither served from nor stored in this block's reading.
    function tryReadWithQuote(address tokenIn, uint256 amountIn)
        external
        nonReentrant
        returns (bool ok, Reading memory reading, Quote memory best)
    {
        return priceReference.tryReadWithQuote(tokenIn, amountIn);
    }

    //------------//
    // Internals  //
    //------------//

    function _stored() internal view returns (bool ok, BlockReading memory reading) {
        Stored storage last = _last;
        // A stored price is never zero: it is how an empty slot is told from a reading.
        if (last.blockNumber != block.number || last.sqrtPriceX96 == 0) return (false, reading);
        return
            (true, BlockReading(block.number, last.mid, last.sqrtPriceX96, last.venuesUsed, last.wokenMask, last.woken));
    }

    /// @dev Reads the reference and stores the reading when it forms and its mid is a price a pool can
    /// hold. A reference that reverts has not formed.
    function _readAndStore(uint256 wokenMask, bool woken) internal returns (bool ok, Reading memory reading) {
        if (gasleft() < minReadGas) revert ReadGasTooLow(gasleft(), minReadGas);
        try priceReference.tryRead() returns (bool ok_, Reading memory reading_) {
            (ok, reading) = (ok_, reading_);
        } catch {
            return (false, reading);
        }
        if (!ok) return (false, reading);
        ok = _store(reading, wokenMask, woken);
    }

    /// @dev Stores a reading the reference formed, when its mid is a price a pool can hold.
    function _store(Reading memory reading, uint256 wokenMask, bool woken) internal returns (bool) {
        uint160 sqrtPriceX96 = ReferencePrice.toSqrtPriceX96(reading.mid, _baseIsToken0);
        if (sqrtPriceX96 == 0 || reading.venuesUsed > type(uint8).max) return false;
        _last = Stored({
            mid: reading.mid,
            blockNumber: uint48(block.number),
            sqrtPriceX96: sqrtPriceX96,
            venuesUsed: uint8(reading.venuesUsed),
            woken: woken,
            wokenMask: uint32(wokenMask),
            bestBid: reading.bestBid,
            bestAsk: reading.bestAsk
        });
        emit ReadingStored(block.number, msg.sender, reading.mid, reading.venuesUsed, wokenMask);
        return true;
    }

    /// @dev The reference's venues; none when it does not list them.
    function _referenceVenues() internal view returns (address[] memory venues) {
        try IReferenceVenues(address(priceReference)).venues() returns (address[] memory venues_) {
            venues = venues_;
        } catch {}
    }

    /// @dev Whether the sales marked in `wokenMask` went to every venue of the reference: each of the
    /// reference's venues is one of the `venues` whose bit is set.
    function _coversReference(address[] calldata venues, uint256 wokenMask) internal view returns (bool) {
        address[] memory all = _referenceVenues();
        if (all.length == 0) return false;
        for (uint256 j; j < all.length; ++j) {
            bool found;
            for (uint256 i; i < venues.length && !found; ++i) {
                found = wokenMask >> i & 1 == 1 && venues[i] == all[j];
            }
            if (!found) return false;
        }
        return true;
    }

    /// @dev Asks the block's kept venues for the size, now.
    function _askKept(uint256 mid, address tokenIn, uint256 amountIn) internal returns (Quote memory best) {
        uint256 ceiling = _ceiling(mid, tokenIn, amountIn);
        if (ceiling == 0) return best;
        QuoteVenues memory kept = _quoteVenues;
        address[3] memory venues = [kept.first, kept.second, kept.third];
        address tokenOut = tokenIn == base ? quote : base;
        for (uint256 i; i < 3 && venues[i] != address(0); ++i) {
            _rank(best, venues[i], _quote(venues[i], tokenIn, tokenOut, amountIn), ceiling);
        }
    }

    /// @dev The most a venue's answer for `amountIn` can be and still count: its worth at `mid`,
    /// raised by `maxDeviationBps`. Zero when the size is not one a venue is asked for.
    function _ceiling(uint256 mid, address tokenIn, uint256 amountIn) internal view returns (uint256) {
        if (amountIn == 0 || amountIn > MAX_AMOUNT) return 0;
        uint256 atMid =
            tokenIn == base ? FullMath.mulDiv(amountIn, mid, PRICE_SCALE) : FullMath.mulDiv(amountIn, PRICE_SCALE, mid);
        return atMid + atMid * maxDeviationBps / BPS;
    }

    /// @dev Places one answer among the three largest of `best`, in order. Zero, and anything above
    /// `ceiling`, is not an answer.
    function _rank(Quote memory best, address venue, uint256 amountOut, uint256 ceiling) internal pure {
        if (venue == address(0) || amountOut == 0 || amountOut > ceiling) return;
        ++best.quotes;
        if (amountOut > best.amountOut) {
            (best.nextVenues[1], best.nextAmountsOut[1]) = (best.nextVenues[0], best.nextAmountsOut[0]);
            (best.nextVenues[0], best.nextAmountsOut[0]) = (best.venue, best.amountOut);
            (best.venue, best.amountOut) = (venue, amountOut);
        } else if (amountOut > best.nextAmountsOut[0]) {
            (best.nextVenues[1], best.nextAmountsOut[1]) = (best.nextVenues[0], best.nextAmountsOut[0]);
            (best.nextVenues[0], best.nextAmountsOut[0]) = (venue, amountOut);
        } else if (amountOut > best.nextAmountsOut[1]) {
            (best.nextVenues[1], best.nextAmountsOut[1]) = (venue, amountOut);
        }
    }

    /// @dev The number of non-zero balances open at the PoolManager, zero without one.
    function _deltaCount() internal view override returns (uint256) {
        return address(poolManager) == address(0) ? 0 : poolManager.getNonzeroDeltaCount();
    }

    /// @dev `_rawQuote`, and when the block reference guards a PoolManager, undone and dropped if it
    /// left a balance open there: a quote taken while the manager is unlocked is a call into a
    /// venue like a sale is. Zero when the quote fails.
    function _quote(address venue, address tokenIn, address tokenOut, uint256 amountIn)
        internal
        returns (uint256 amountOut)
    {
        if (address(poolManager) == address(0)) return _rawQuote(venue, tokenIn, tokenOut, amountIn);
        try this.checkedQuote{gas: venueGasLimit * 65 / 64 + 20_000}(venue, tokenIn, tokenOut, amountIn) returns (
            uint256 amountOut_
        ) {
            amountOut = amountOut_;
        } catch {}
    }

    /// @notice One guarded quote. Only this contract calls it, so that a quote that leaves a
    /// balance open at the PoolManager is undone on its own.
    function checkedQuote(address venue, address tokenIn, address tokenOut, uint256 amountIn)
        external
        returns (uint256 amountOut)
    {
        if (msg.sender != address(this)) revert OnlySelf();
        uint256 deltas = _deltaCount();
        amountOut = _rawQuote(venue, tokenIn, tokenOut, amountIn);
        if (_deltaCount() != deltas) revert ForeignDelta();
    }

    /// @dev `IPropAMM(venue).quote`, capped at `venueGasLimit`, reading back one word: neither a
    /// revert nor oversized return data costs more than the cap. Zero when the call fails.
    function _rawQuote(address venue, address tokenIn, address tokenOut, uint256 amountIn)
        internal
        returns (uint256 amountOut)
    {
        bytes4 selector = IPropAMM.quote.selector;
        uint256 gasLimit = venueGasLimit;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, selector)
            mstore(add(ptr, 0x04), tokenIn)
            mstore(add(ptr, 0x24), tokenOut)
            mstore(add(ptr, 0x44), amountIn)
            let success := call(gasLimit, venue, 0, ptr, 0x64, 0x00, 0x20)
            if and(success, gt(returndatasize(), 0x1f)) { amountOut := mload(0x00) }
        }
    }
}
