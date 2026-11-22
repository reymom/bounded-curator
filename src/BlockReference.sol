// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPriceReference} from "./interfaces/IPriceReference.sol";
import {ReferencePrice} from "./libraries/ReferencePrice.sol";
import {MakerWake} from "./periphery/MakerWake.sol";

/// @title BlockReference
/// @notice The first reading of a price reference in each block, kept for every caller in that block.
///
/// Bound at deployment to one reference, a `PropAmmReference`. A reading is written only by reading
/// that reference in the block being executed: `wakeAndRead` sells to the makers first and then reads
/// it, `read` and `tryRead` read it plainly, and each stores what it returns when the reference
/// forms. Nothing else writes a price. A stored reading is served to every later caller in its block,
/// who pays neither the wake nor the read again, and to nobody after it.
///
/// What it does not stop:
/// - A stored reading is the reference's state at the first read in the block, not after later
///   transactions in it. A maker whose quote lands later in the block is not in it, and a later
///   wake changes nothing.
/// - Whoever reads first picks the moment, and with `wakeAndRead` which makers are sold to and how
///   much. The reading is still the reference's own answer at that moment: its quorum, its median
///   and its outlier filter, and whatever they let through.
/// - A block without a reading stays without one until somebody reads and the reference forms.
///   No reading is carried over from an earlier block.
///
/// A read starved of gas would drop the venues the reference asks last and store what the others
/// said for the whole block, so a read that may store must start with `minReadGas` left: enough
/// for every venue's full allowance.
///
/// It is an `IPriceReference` as well, so a contract built for one can point at this one unchanged.
/// `tryRead` is `read` in the reference's own types. `tryReadWithQuote` passes through: a quote for
/// an exact size is taken from the venues when it is asked for, so it reads the reference again and
/// stores nothing.
/// @dev Holds no tokens: the sales of a wake go from the caller to each maker and back (`MakerWake`).
/// Every entry point that calls out holds one lock, in transient storage, so a venue or a maker
/// called during a read or a wake cannot read, wake or store through this contract.
contract BlockReference is IPriceReference, MakerWake {
    /// @notice One block's reading.
    /// @param blockNumber The block it was taken in.
    /// @param mid The reference's mid, quote per base, 1e18 scale.
    /// @param sqrtPriceX96 That mid as a Uniswap pool's sqrt price, in the pair's pool order:
    /// currency0 is the token with the lower address.
    /// @param venuesUsed Venues behind the reading.
    /// @param wokenMask Bit i is set when the wake that preceded the read sold to the i-th maker it
    /// named. Zero for a reading taken without a wake.
    struct BlockReading {
        uint256 blockNumber;
        uint256 mid;
        uint160 sqrtPriceX96;
        uint256 venuesUsed;
        uint256 wokenMask;
    }

    /// @dev The last stored reading, in four slots: the mid, then the block, the sqrt price, the
    /// venue count and the mask packed in one, then the reference's best bid and ask.
    struct Stored {
        uint256 mid;
        uint48 blockNumber;
        uint160 sqrtPriceX96;
        uint16 venuesUsed;
        uint32 wokenMask;
        uint256 bestBid;
        uint256 bestAsk;
    }

    /// @notice Most makers one wake can name: the mask is kept in 32 bits.
    uint256 public constant MAX_WAKE_VENUES = 32;
    /// @dev keccak256("BlockReference.lock"), a transient storage slot.
    bytes32 internal constant LOCK_SLOT = 0x09a2261f2dcf1de51383f5fd9caeb47522b6a65ea167419ed16bf5038b7379d3;

    /// @notice The reference every reading comes from.
    IPriceReference public immutable priceReference;
    /// @notice Least gas left at the start of a read that may store, fixed at deployment.
    uint256 public immutable minReadGas;
    /// @inheritdoc IPriceReference
    address public immutable base;
    /// @inheritdoc IPriceReference
    address public immutable quote;
    bool internal immutable _baseIsToken0;

    Stored internal _last;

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
    /// `venueGasLimit`, each with the 64th a call keeps back, plus the reference's own work.
    constructor(IPriceReference priceReference_, uint256 minReadGas_) {
        priceReference = priceReference_;
        minReadGas = minReadGas_;
        base = priceReference_.base();
        quote = priceReference_.quote();
        _baseIsToken0 = base < quote;
    }

    //----------//
    // Reading  //
    //----------//

    /// @notice Sells `amount` of the base token (`sellBase`) or of the quote token to each of `venues`,
    /// paid by the caller, then reads the reference and stores the reading for this block.
    /// @dev A sale that fails, or delivers less than `minAmountOut`, is skipped and undone. When the
    /// block already has a reading, it is returned and nothing is sold. When the reference does not
    /// form after the sales, `ok` is false, the sales stand, and `reading` carries only the mask: a
    /// caller that wants nothing sold without a reading reverts.
    /// @param venues The makers, in order; bit i of the mask stands for `venues[i]`.
    /// @param minAmountOut The least the caller accepts from each maker for `amount`.
    function wakeAndRead(address[] calldata venues, bool sellBase, uint256 amount, uint256 minAmountOut)
        external
        nonReentrant
        returns (bool ok, BlockReading memory reading)
    {
        (ok, reading) = _stored();
        if (ok) return (ok, reading);
        if (venues.length > MAX_WAKE_VENUES) revert TooManyVenues();

        (address tokenIn, address tokenOut) = sellBase ? (base, quote) : (quote, base);
        uint256 wokenMask = _wake(venues, tokenIn, tokenOut, amount, minAmountOut);
        (ok,) = _readAndStore(wokenMask);
        if (ok) (ok, reading) = _stored();
        else reading.wokenMask = wokenMask;
    }

    /// @notice The reading of this block: the stored one, or else a plain read of the reference,
    /// stored when it forms.
    /// @return ok False when the reference does not form in this block, so far.
    function read() external nonReentrant returns (bool ok, BlockReading memory reading) {
        (ok, reading) = _stored();
        if (ok) return (ok, reading);
        (ok,) = _readAndStore(0);
        if (ok) (ok, reading) = _stored();
    }

    /// @notice The reading stored in this block, without reading the reference.
    function stored() external view returns (bool ok, BlockReading memory reading) {
        return _stored();
    }

    /// @inheritdoc IPriceReference
    /// @dev `read`, in the reference's types: the stored reading of this block, or else a plain read
    /// of the reference, stored when it forms. When it does not, `reading` is what the reference said.
    function tryRead() external nonReentrant returns (bool ok, Reading memory reading) {
        Stored storage last = _last;
        if (last.blockNumber == block.number && last.sqrtPriceX96 != 0) {
            return (true, Reading(last.mid, last.bestBid, last.bestAsk, last.venuesUsed));
        }
        return _readAndStore(0);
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
        return (true, BlockReading(block.number, last.mid, last.sqrtPriceX96, last.venuesUsed, last.wokenMask));
    }

    /// @dev Reads the reference and stores the reading when it forms and its mid is a price a pool can
    /// hold. A reference that reverts has not formed.
    function _readAndStore(uint256 wokenMask) internal returns (bool ok, Reading memory reading) {
        if (gasleft() < minReadGas) revert ReadGasTooLow(gasleft(), minReadGas);
        try priceReference.tryRead() returns (bool ok_, Reading memory reading_) {
            (ok, reading) = (ok_, reading_);
        } catch {
            return (false, reading);
        }
        if (!ok) return (false, reading);

        uint160 sqrtPriceX96 = ReferencePrice.toSqrtPriceX96(reading.mid, _baseIsToken0);
        if (sqrtPriceX96 == 0 || reading.venuesUsed > type(uint16).max) return (false, reading);
        _last = Stored({
            mid: reading.mid,
            blockNumber: uint48(block.number),
            sqrtPriceX96: sqrtPriceX96,
            venuesUsed: uint16(reading.venuesUsed),
            wokenMask: uint32(wokenMask),
            bestBid: reading.bestBid,
            bestAsk: reading.bestAsk
        });
        emit ReadingStored(block.number, msg.sender, reading.mid, reading.venuesUsed, wokenMask);
    }
}
