// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {ProtocolFeeLibrary} from "@uniswap/v4-core/src/libraries/ProtocolFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SwapMath} from "@uniswap/v4-core/src/libraries/SwapMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";

import {BlockReference, IReferenceVenues} from "../BlockReference.sol";
import {PositionLib} from "./PositionLib.sol";
import {IPriceReference} from "../interfaces/IPriceReference.sol";
import {IPropAMM} from "../interfaces/IPropAMM.sol";

/// @notice The one function of the hook the library calls back: a maker leg as a call the hook makes
/// to itself, so that a leg that fails is undone on its own.
interface IMakerLeg {
    function makerLeg(address venue, Currency currencyIn, Currency currencyOut, uint256 amountIn, uint256 minAmountOut)
        external
        returns (uint256 paid);
}

/// @title AggregatorLib
/// @notice The swap path of the aggregator vault: what a swap of the vault's pool trades with the
/// makers behind the price reference, from inside `beforeSwap`, and what it leaves to the pool's
/// own liquidity.
///
/// The rule for the pool's liquidity, which is the vault's position: it trades only on a reading
/// of the block taken after a wake of every maker, and only when the pool's price is already on
/// the side of the block's reference mid that the swap moves it towards. A swap that sells currency0 lowers the pool's price, so it may trade with the position
/// only while the price is at or below the mid; one that sells currency1, only at or above. A swap
/// moves the price one way, so a position that starts on that side of the mid never trades through
/// it: the vault buys below the mid and sells above it, and the pool's fee is on top. Otherwise the
/// whole swap goes to the makers.
///
/// When the position may trade, the swap is split by what pays the swapper most: the position
/// takes the input up to the price at which one more unit pays less than the best maker's quote,
/// and the maker takes the rest.
///
/// The vault's depositors are paid a share of what the makers pay, `lpShareBps`, fixed at
/// deployment: it is taken from the swapper's output and donated to the pool's in-range liquidity,
/// which is the vault's position, so it reaches depositors as the position's fees do. The swapper
/// receives the makers' price less that share. While the pool has no liquidity in range nothing
/// is taken.
///
/// The makers are the venues of the price reference, and nobody else. A swap
/// of a block whose reading was not taken after a wake sells a fixed dust amount of its own input
/// to each of them before the reference is read: a builder that lands a maker's quote only for a
/// transaction that trades with that maker then lands them all, and the reading is formed from
/// makers the swap has traded with. The sales are the block reference's, made inside its lock, so
/// a maker cannot store a reading while they run. Every later swap, recentre and curator intent of
/// the block uses that reading.
///
/// What a maker can and cannot do to a swap:
/// - Each leg is a call the vault makes to itself with `legGas`, so a maker that reverts, burns
///   gas or returns oversized data costs that leg and no more. The leg is undone and the next
///   best of the venues that quoted the size is tried, for no less than its own quote. The venues
///   are ranked on quotes taken for this swap's own size and direction.
/// - A leg counts only what the PoolManager credited to the vault. A maker that pays short, pays
///   elsewhere, settles its payment in its own name or touches the vault's other balance fails
///   its leg.
/// - A maker's part must pay, on average, no worse than the swapper's price limit.
/// - The position's part is only what its range holds up to the price where it stops paying more
///   than the makers. When no maker fills the rest, the swap reverts `NoMakerFill`, with the gate
///   open or shut: the PoolManager's own swap is never given input the range cannot take.
/// - A leg pays the maker from the PoolManager's balance of the input currency, before the
///   swapper pays in. A leg larger than that balance fails like any other.
/// @dev Deployed once and called by the vault through delegatecall (its external functions), which
/// keeps the vault under the contract size limit. Inside them `address(this)` is the vault and the
/// PoolManager sees the vault as the caller.
library AggregatorLib {
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;
    using CurrencyLibrary for Currency;

    /// @notice What the vault fixed at deployment and where its position is, as the library needs them.
    /// @param lpShareBps The depositors' share of what the makers pay, in basis points.
    /// @param legGas Gas given to each maker leg.
    /// @param dust0 What the first swap of a block sells to each maker when it sells currency0.
    /// Same for `dust1`.
    /// @param tickLower Lower tick of the vault's position. Same for `tickUpper`.
    struct Config {
        IPoolManager manager;
        BlockReference blockReference;
        uint256 lpShareBps;
        uint256 legGas;
        uint256 dust0;
        uint256 dust1;
        int24 tickLower;
        int24 tickUpper;
    }

    /// @notice What the vault passes on each call: its PoolManager and block reference, the swap
    /// path's deployment values packed in one word (`pack`), and where its position is.
    struct Vault {
        IPoolManager manager;
        BlockReference blockReference;
        uint256 aggregation;
        int24 tickLower;
        int24 tickUpper;
    }

    /// @dev A swap as it is being filled.
    /// @param rest Input not yet given to anyone.
    /// @param makerIn Input the makers took. Same for `makerOut`, the output they paid in.
    /// @param open Whether the position may trade: the gate.
    /// @param shareBps The depositors' share charged on this swap: zero with no liquidity in range.
    /// @param curveOut What the position's part would pay, by the pool's swap arithmetic.
    struct Fill {
        Currency currencyIn;
        Currency currencyOut;
        uint256 rest;
        uint256 makerIn;
        uint256 makerOut;
        bool open;
        uint256 shareBps;
        uint256 curveOut;
    }

    /// @dev Token amounts in a v4 pool fit a signed 128-bit balance change.
    uint256 internal constant MAX_AMOUNT = uint256(uint128(type(int128).max));
    uint256 internal constant BPS = 10_000;
    uint256 internal constant PIPS = 1_000_000;
    /// @notice A stored reading older than this many blocks makes the hook not live.
    uint256 internal constant LIVE_BLOCKS = 300;
    /// @notice What `maxGas` declares: the gas of `getIndicativeQuote` measured on a mainnet fork,
    /// 47,925, and half as much again.
    uint32 internal constant QUOTE_GAS = 72_000;
    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant Q192 = 1 << 192;

    /// @notice The hook's part of a swap, as Uniswap's aggregator hooks report it.
    /// @dev The event of `IAggregatorHook` in Uniswap's v4-hooks-public (MIT), commit c45509f,
    /// src/aggregator-hooks/interfaces/IAggregatorHook.sol.
    /// @param amount0 The swapper's balance change in currency0 from the hook's part: negative when
    /// paid. Same for `amount1`.
    /// @param swapFee The depositors' share charged on the hook's part, in hundredths of a basis point.
    event HookSwap(PoolId indexed poolId, address indexed sender, int256 amount0, int256 amount1, uint24 swapFee);

    /// @notice The block has no reading of the price reference and one does not form.
    error NoFreshPrice();
    /// @notice The swap names its output. Only swaps of an exact input are filled.
    error ExactOutputNotSupported();
    error AmountTooLarge();
    /// @notice The pool's price is only moved while the pool has no liquidity.
    error PoolNotEmpty();
    /// @notice No maker filled the part of the swap that was theirs.
    error NoMakerFill();
    /// @notice A maker left the vault's balance at the PoolManager other than a leg does: the
    /// input taken, at least `minAmountOut` of the output paid in.
    error LegShortfall(uint256 paid, uint256 minAmountOut);
    /// @notice A maker left a balance open at the PoolManager in its own name, or changed another
    /// one: that would revert the swap's unlock at its end, so its leg is undone instead.
    error ForeignDelta();

    /// @notice The vault's unlock callback. Data of one word is a pool price: the pool, which must
    /// be empty, is moved to it by a swap of the vault's own. Anything else is `PositionLib`'s.
    /// @dev A swap by the hook itself skips the hook's callbacks. With no liquidity it moves the
    /// price to its limit and trades nothing, so no balance opens at the PoolManager.
    function unlocked(
        PositionLib.State storage position,
        IPoolManager manager,
        PoolKey memory key,
        uint256 supply,
        bytes calldata data
    ) external returns (bytes memory) {
        if (data.length != 32) return PositionLib.callback(position, manager, key, supply, data);

        uint160 target = abi.decode(data, (uint160));
        PoolId poolId = key.toId();
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(poolId);
        if (manager.getLiquidity(poolId) != 0) revert PoolNotEmpty();
        if (target != sqrtPriceX96) {
            manager.swap(key, SwapParams(target < sqrtPriceX96, -1, target), "");
        }
        return "";
    }

    /// @notice Fills what the makers take of an exact-input swap and leaves the rest to the pool.
    /// @dev Runs inside `beforeSwap`, with the PoolManager unlocked by the swapper. What it returns
    /// closes the vault's balance at the PoolManager: the input the makers took, the output they
    /// paid in less the depositors' share, which is donated here. The PoolManager swaps the input
    /// left over against the pool's liquidity, under the swapper's price limit.
    /// @param sender The swapper, as the PoolManager names it.
    /// @return specified The input the hook's part took, which the PoolManager takes off the swap.
    /// @return unspecified The output the hook's part owes the swapper, negative: what the makers
    /// paid less the depositors' share.
    function fill(Vault memory v, PoolKey calldata key, address sender, SwapParams calldata params)
        external
        returns (int128 specified, int128 unspecified)
    {
        return _fill(_config(v), key, sender, params);
    }

    function _fill(Config memory c, PoolKey calldata key, address sender, SwapParams calldata params)
        private
        returns (int128 specified, int128 unspecified)
    {
        if (params.amountSpecified >= 0) revert ExactOutputNotSupported();
        Fill memory f;
        f.rest = uint256(-params.amountSpecified);
        if (f.rest > MAX_AMOUNT) revert AmountTooLarge();
        (f.currencyIn, f.currencyOut) =
            params.zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);

        PoolId poolId = key.toId();
        if (c.manager.getLiquidity(poolId) != 0) f.shareBps = c.lpShareBps;

        (bool ok, BlockReference.BlockReading memory reading, BlockReference.Ranked memory ranked) =
            _wakeAndRead(c, f, params);
        if (!ok) revert NoFreshPrice();

        uint256 toMaker = f.rest
            - _curvePart(c, poolId, params, f, reading, ranked.amountsOut.length == 0 ? 0 : ranked.amountsOut[0]);
        if (toMaker != 0) _makerPart(c, f, ranked, toMaker, _limitFloor(params, toMaker, f.shareBps));
        if (f.makerOut > MAX_AMOUNT) revert AmountTooLarge();

        uint256 share = f.makerOut * f.shareBps / BPS;
        if (share != 0) {
            (uint256 share0, uint256 share1) = params.zeroForOne ? (uint256(0), share) : (share, uint256(0));
            c.manager.donate(key, share0, share1, "");
        }

        // The construction of the return delta follows `_innerBeforeSwap` of `BaseAggregatorHook`
        // in Uniswap's v4-hooks-public (MIT), commit c45509f,
        // src/aggregator-hooks/BaseAggregatorHook.sol: the specified side takes what the hook
        // filled off the swap, the unspecified side is what the hook owes for it.
        uint256 owed = f.makerOut - share;
        specified = int128(uint128(f.makerIn));
        unspecified = -int128(uint128(owed));
        (int256 amount0, int256 amount1) =
            params.zeroForOne ? (-int256(f.makerIn), int256(owed)) : (int256(owed), -int256(f.makerIn));
        emit HookSwap(poolId, sender, amount0, amount1, uint24(f.shareBps * 100));
    }

    /// @notice Whether the hook can be expected to fill swaps: the pool has liquidity in range and
    /// the block reference stored a reading within the last `LIVE_BLOCKS` blocks.
    /// @dev A coarse signal. A swap still needs a reading of its own block, which the swap itself
    /// forms when the makers' quotes land for it.
    function live(Vault memory v, PoolId poolId) external view returns (bool) {
        Config memory c = _config(v);
        return c.manager.getLiquidity(poolId) != 0 && _lastReading(c).sqrtPriceX96 != 0;
    }

    /// @notice A non-binding estimate of what an exact-input swap of the vault's pool pays: the
    /// position's part by the pool's swap arithmetic, under the gate, and the rest at the best
    /// maker's price in the last stored reading less the depositors' share.
    /// @dev A view: it cannot ask the makers, so it prices their part at the best bid or ask of a
    /// reading that may be up to `LIVE_BLOCKS` blocks old, which is what the best maker pays for the
    /// reference's own size. A maker pays no more than that, so the estimate is not the mid, which
    /// is more.
    /// @return Zero for another pool, a swap that names its output, or no recent reading.
    function indicativeQuote(
        Vault memory v,
        PoolId poolId,
        PoolKey calldata key,
        bool zeroForOne,
        int256 amountSpecified
    ) external view returns (uint256) {
        // The most negative amount cannot be negated, and no pool holds it.
        if (
            PoolId.unwrap(key.toId()) != PoolId.unwrap(poolId) || amountSpecified >= 0
                || amountSpecified < -int256(MAX_AMOUNT)
        ) return 0;
        Config memory c = _config(v);
        Fill memory f;
        f.rest = uint256(-amountSpecified);
        BlockReference.BlockReading memory reading = _lastReading(c);
        uint256 ref = reading.sqrtPriceX96;
        if (ref == 0 || f.rest > MAX_AMOUNT) return 0;
        if (c.manager.getLiquidity(poolId) != 0) f.shareBps = c.lpShareBps;

        uint256 makerOut = _makerEstimate(c, zeroForOne ? key.currency0 : key.currency1, zeroForOne, f.rest, ref);
        SwapParams memory params = SwapParams(
            zeroForOne, amountSpecified, zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        );
        // The first swap of a block wakes the makers, so the position may trade on the reading it forms.
        reading.woken = true;
        uint256 toMaker = f.rest - _curvePart(c, poolId, params, f, reading, makerOut);
        makerOut = FullMath.mulDiv(makerOut, toMaker, f.rest);
        return f.curveOut + makerOut - makerOut * f.shareBps / BPS;
    }

    /// @dev What the best maker pays for `amountIn` of `currencyIn` at the last stored reading: its
    /// bid for the base token, or the base token it gives for the quote token at its ask. The
    /// reading's mid, as a pool price, stands in for a price the reference did not give.
    function _makerEstimate(Config memory c, Currency currencyIn, bool zeroForOne, uint256 amountIn, uint256 ref)
        private
        view
        returns (uint256)
    {
        (uint256 bestBid, uint256 bestAsk) = c.blockReference.lastBook();
        if (Currency.unwrap(currencyIn) == c.blockReference.base()) {
            if (bestBid != 0) return FullMath.mulDiv(amountIn, bestBid, 1e18);
        } else if (bestAsk != 0) {
            return FullMath.mulDiv(amountIn, 1e18, bestAsk);
        }
        // The pool price is currency1 per currency0.
        return zeroForOne
            ? FullMath.mulDiv(FullMath.mulDiv(amountIn, ref, Q96), ref, Q96)
            : FullMath.mulDiv(FullMath.mulDiv(amountIn, Q96, ref), Q96, ref);
    }

    /// @notice The swap path's deployment values in one word: the share in the low 16 bits, then
    /// 24 bits of leg gas, 88 bits for each dust amount, 24 bits for the recentre's pool bound and
    /// 16 bits for the most one recentre may move the range.
    /// @dev Reverts when a value does not fit.
    function pack(
        uint256 lpShareBps,
        uint256 legGas,
        uint256 dust0,
        uint256 dust1,
        uint256 poolBound,
        uint256 maxMoveBps
    ) internal pure returns (uint256) {
        if (
            lpShareBps >= 1 << 16 || legGas >= 1 << 24 || dust0 >= 1 << 88 || dust1 >= 1 << 88 || poolBound >= 1 << 24
                || maxMoveBps >= 1 << 16
        ) {
            revert AmountTooLarge();
        }
        return lpShareBps | legGas << 16 | dust0 << 40 | dust1 << 128 | poolBound << 216 | maxMoveBps << 240;
    }

    /// @notice The values of `pack`, apart again.
    function unpack(uint256 aggregation)
        external
        pure
        returns (
            uint256 lpShareBps,
            uint256 legGas,
            uint256 dust0,
            uint256 dust1,
            uint256 poolBound,
            uint256 maxMoveBps
        )
    {
        return (
            uint16(aggregation),
            uint24(aggregation >> 16),
            uint88(aggregation >> 40),
            uint88(aggregation >> 128),
            uint24(aggregation >> 216),
            uint16(aggregation >> 240)
        );
    }

    function _config(Vault memory v) private pure returns (Config memory c) {
        (c.manager, c.blockReference, c.tickLower, c.tickUpper) =
        (v.manager, v.blockReference, v.tickLower, v.tickUpper);
        c.lpShareBps = uint16(v.aggregation);
        c.legGas = uint24(v.aggregation >> 16);
        c.dust0 = uint88(v.aggregation >> 40);
        c.dust1 = uint88(v.aggregation >> 128);
    }

    /// @dev The block reference's last reading, emptied when it is older than `LIVE_BLOCKS`.
    function _lastReading(Config memory c) private view returns (BlockReference.BlockReading memory reading) {
        reading = c.blockReference.lastReading();
        if (reading.blockNumber + LIVE_BLOCKS < block.number) reading.sqrtPriceX96 = 0;
    }

    /// @notice The protocol fee of the pool with `key`'s currencies, fee and tick spacing and no
    /// hook, as the PoolManager holds it: the two directions packed, each in hundredths of a
    /// basis point. Zero for any key but the vault's pool, `poolId`.
    function hooklessProtocolFee(IPoolManager manager, PoolId poolId, PoolKey memory key)
        external
        view
        returns (uint24 protocolFee)
    {
        if (PoolId.unwrap(key.toId()) != PoolId.unwrap(poolId)) return 0;
        key.hooks = IHooks(address(0));
        (,, protocolFee,) = manager.getSlot0(key.toId());
    }

    /// @dev Sets the gate and returns the input the position should take: none when the gate is
    /// shut, and otherwise what moves the pool's price to where one more unit pays the swapper
    /// less than the maker's quote, or to the end of the position's range, or to the swapper's
    /// price limit, whichever comes first.
    /// @param reading The block's reading: its mid as a pool price, and whether it was woken.
    /// @param makerOut The best maker's quote for all of `f.rest`, zero when there is none. The
    /// swapper receives it less the depositors' share, and that is what the pool is compared with.
    function _curvePart(
        Config memory c,
        PoolId poolId,
        SwapParams memory params,
        Fill memory f,
        BlockReference.BlockReading memory reading,
        uint256 makerOut
    ) private view returns (uint256) {
        (uint160 sqrtPriceX96, uint24 swapFee) = _priceAndFee(c.manager, poolId, params.zeroForOne);
        f.open = reading.woken
            && (params.zeroForOne ? sqrtPriceX96 <= reading.sqrtPriceX96 : sqrtPriceX96 >= reading.sqrtPriceX96);
        if (!f.open || f.rest == 0 || swapFee >= PIPS) return 0;

        uint128 liquidity = c.manager
            .getPositionLiquidity(
                poolId, Position.calculatePositionKey(address(this), c.tickLower, c.tickUpper, bytes32(0))
            );
        if (liquidity == 0) return 0;

        // The position is the pool's only liquidity, so the swap trades from the pool's price,
        // or from the near end of the range when the price is outside it, to `end`.
        uint160 start = sqrtPriceX96;
        if (makerOut > MAX_AMOUNT) makerOut = 0;
        uint160 end = _indifference(params.zeroForOne, f.rest, makerOut * (BPS - f.shareBps) / BPS, swapFee);
        uint160 limit = params.sqrtPriceLimitX96;
        if (params.zeroForOne) {
            uint160 lower = TickMath.getSqrtPriceAtTick(c.tickLower);
            if (start > TickMath.getSqrtPriceAtTick(c.tickUpper)) start = TickMath.getSqrtPriceAtTick(c.tickUpper);
            if (end < lower) end = lower;
            if (end < limit) end = limit;
            if (end >= start) return 0;
        } else {
            uint160 upper = TickMath.getSqrtPriceAtTick(c.tickUpper);
            if (start < TickMath.getSqrtPriceAtTick(c.tickLower)) start = TickMath.getSqrtPriceAtTick(c.tickLower);
            if (end > upper) end = upper;
            if (end > limit) end = limit;
            if (end <= start) return 0;
        }
        uint256 amountIn;
        (, amountIn, f.curveOut, makerOut) = SwapMath.computeSwapStep(start, end, liquidity, -int256(f.rest), swapFee);
        // `makerOut` holds the step's fee here.
        return amountIn + makerOut;
    }

    /// @dev The pool's price and the fee the PoolManager's swap charges on the input: the pool's,
    /// with the protocol's for this direction on top.
    function _priceAndFee(IPoolManager manager, PoolId poolId, bool zeroForOne)
        private
        view
        returns (uint160 sqrtPriceX96, uint24 swapFee)
    {
        uint24 protocolFee;
        (sqrtPriceX96,, protocolFee, swapFee) = manager.getSlot0(poolId);
        uint16 protocol = zeroForOne
            ? ProtocolFeeLibrary.getZeroForOneFee(protocolFee)
            : ProtocolFeeLibrary.getOneForZeroFee(protocolFee);
        if (protocol != 0) swapFee = ProtocolFeeLibrary.calculateSwapFee(protocol, swapFee);
    }

    /// @dev The pool price at which the pool's liquidity pays the swapper, for one more unit of
    /// input after `swapFee`, what the maker pays on average: `makerOut` for `amountIn`. With no
    /// quote it is the far end of the price axis, so the position takes all it can.
    function _indifference(bool zeroForOne, uint256 amountIn, uint256 makerOut, uint24 swapFee)
        private
        pure
        returns (uint160)
    {
        // The pool's price is currency1 per currency0. Selling currency0, the pool pays
        // `price * (1 - fee)` per unit; selling currency1, `(1 - fee) / price`.
        (uint256 numerator, uint256 denominator) =
            zeroForOne ? (makerOut * PIPS, amountIn * (PIPS - swapFee)) : (amountIn * (PIPS - swapFee), makerOut * PIPS);
        if (denominator == 0 || numerator / denominator >= 1 << 63) return TickMath.MAX_SQRT_PRICE - 1;
        uint256 root = FixedPointMathLib.sqrt(FullMath.mulDiv(numerator, Q192, denominator));
        if (root <= TickMath.MIN_SQRT_PRICE) return TickMath.MIN_SQRT_PRICE + 1;
        if (root >= TickMath.MAX_SQRT_PRICE) return TickMath.MAX_SQRT_PRICE - 1;
        return uint160(root);
    }

    /// @dev The block's reading and the makers' quotes for the swap, after the wake when the block
    /// has no woken reading. The wake is the block reference's: it sells `dust` of the swap's input
    /// to every venue of the price reference, paid from the vault's balance, inside its lock. The
    /// input comes from the PoolManager first and what is not sold goes back, and what the makers
    /// paid goes in, so that the vault's balance at the PoolManager is what the sales left it:
    /// the dust sold taken, the output paid in. There is no price yet to hold a dust leg to, so
    /// the most a maker can keep of a swap this way is the dust, and what the legs pay is the
    /// swapper's. Nothing is sold when the swap is smaller than the dust for every venue.
    function _wakeAndRead(Config memory c, Fill memory f, SwapParams calldata params)
        private
        returns (bool, BlockReference.BlockReading memory, BlockReference.Ranked memory)
    {
        uint256 dust = params.zeroForOne ? c.dust0 : c.dust1;
        return _sellAndRead(c, f, dust, _dustToTake(c, f, dust), _dustFloor(params, dust, f.shareBps));
    }

    /// @dev `_wakeAndRead` once it is known what the wake takes (`take`, zero for no wake) and what a
    /// sale must pay at least (`floor`).
    function _sellAndRead(Config memory c, Fill memory f, uint256 dust, uint256 take, uint256 floor)
        private
        returns (bool ok, BlockReference.BlockReading memory reading, BlockReference.Ranked memory ranked)
    {
        address tokenIn = Currency.unwrap(f.currencyIn);
        if (take == 0) {
            (ok, reading, ranked,,) = c.blockReference.wakeAndReadWithQuote(tokenIn, f.rest, 0, 0);
            return (ok, reading, ranked);
        }

        c.manager.take(f.currencyIn, address(this), take);
        uint256 sold;
        uint256 paid;
        (ok, reading, ranked, sold, paid) = c.blockReference.wakeAndReadWithQuote(tokenIn, f.rest, dust, floor);
        _settleWake(c, f, take, sold * dust, paid);
    }

    /// @dev What the wake takes from the PoolManager: `dust` for every venue of the reference, or
    /// nothing when the block already has a woken reading or the swap is smaller than that.
    function _dustToTake(Config memory c, Fill memory f, uint256 dust) private view returns (uint256 take) {
        (bool had, BlockReference.BlockReading memory stored) = c.blockReference.stored();
        if (had && stored.woken) return 0;
        take = dust * IReferenceVenues(address(c.blockReference.priceReference())).venues().length;
        if (take > f.rest) take = 0;
    }

    /// @dev Settles a wake with the PoolManager: the input taken and not sold goes back, what the
    /// makers paid goes in, and the swap's account is what the sales left it.
    function _settleWake(Config memory c, Fill memory f, uint256 taken, uint256 sold, uint256 paid) private {
        if (taken != sold) _payIn(c.manager, f.currencyIn, taken - sold);
        if (paid != 0) _payIn(c.manager, f.currencyOut, paid);
        f.rest -= sold;
        f.makerIn += sold;
        f.makerOut += paid;
    }

    /// @dev The least a dust sale must pay: what `_limitFloor` asks of a maker's part of that size,
    /// and at least one unit, so that a sale pays something. A dust sale that pays less is skipped,
    /// so the dust is held to the swapper's price limit like the rest of the swap.
    function _dustFloor(SwapParams calldata params, uint256 dust, uint256 shareBps) private pure returns (uint256) {
        uint256 floor = _limitFloor(params, dust, shareBps);
        return floor == 0 ? 1 : floor;
    }

    /// @dev Pays `amount` of `currency`, which the vault holds, to the PoolManager and settles it.
    function _payIn(IPoolManager manager, Currency currency, uint256 amount) private {
        manager.sync(currency);
        currency.transfer(address(manager), amount);
        manager.settle();
    }

    /// @dev Gives `amountIn` of the swap to the first of the venues that quoted its size, best
    /// first, that fills it, each for no less than its own quote for that part and never for less
    /// than `floor`. Every venue that quoted is tried before the swap gives up. When none fills,
    /// the swap reverts: what the makers do not take and the position's range cannot hold is not
    /// left to the PoolManager's own swap, which would move the pool's price through empty ticks
    /// to the swapper's limit.
    function _makerPart(
        Config memory c,
        Fill memory f,
        BlockReference.Ranked memory ranked,
        uint256 amountIn,
        uint256 floor
    ) private {
        for (uint256 i; i < ranked.venues.length; ++i) {
            uint256 minAmountOut = FullMath.mulDiv(ranked.amountsOut[i], amountIn, f.rest);
            // The quotes only fall from here: one worse than the swapper's price limit is not asked for.
            if (minAmountOut < floor || minAmountOut == 0) break;
            try IMakerLeg(address(this)).makerLeg{gas: c.legGas}(
                ranked.venues[i], f.currencyIn, f.currencyOut, amountIn, minAmountOut
            ) returns (
                uint256 paid
            ) {
                f.makerIn += amountIn;
                f.makerOut += paid;
                return;
            } catch {}
        }
        revert NoMakerFill();
    }

    /// @dev The least a maker must pay for `amountIn` so that what the swapper receives, after the
    /// depositors' share, has an average price within the swapper's price limit. The pool price is
    /// currency1 per currency0, so selling currency0 the swapper is owed `amountIn * limit`, and
    /// selling currency1 `amountIn / limit`.
    function _limitFloor(SwapParams calldata params, uint256 amountIn, uint256 shareBps)
        private
        pure
        returns (uint256 floor)
    {
        uint256 limit = params.sqrtPriceLimitX96;
        if (limit == 0) return type(uint256).max;
        floor = params.zeroForOne
            ? FullMath.mulDivRoundingUp(FullMath.mulDivRoundingUp(amountIn, limit, Q96), limit, Q96)
            : FullMath.mulDivRoundingUp(FullMath.mulDivRoundingUp(amountIn, Q96, limit), Q96, limit);
        floor = FullMath.mulDivRoundingUp(floor, BPS, BPS - shareBps);
    }

    /// @notice One maker leg: `amountIn` goes from the PoolManager to the maker, the maker pays the
    /// PoolManager, and what the vault is credited is what counts.
    /// @dev Take, sync, the maker's swap, settle: the pattern of `UniswapV2Aggregator` in Uniswap's
    /// v4-hooks-public (MIT), commit c45509f,
    /// src/aggregator-hooks/implementations/UniswapV2/UniswapV2Aggregator.sol. Run as a call the
    /// vault makes to itself and checked on what arrived, not on the maker's word, as
    /// `_dispatchVenue` of LambdaClass's propamm-router-contracts (MIT), commit eb8adc7,
    /// src/PropAMMRouter.sol does with the recipient's balance.
    ///
    /// The measure is the vault's balance at the PoolManager, before and after. A maker that
    /// settles its payment itself, syncs another currency, sends the output elsewhere or pays into
    /// the vault's input side leaves a balance other than (input taken, output paid) and the leg
    /// reverts, which undoes the take.
    /// @return paid Output credited to the vault.
    function leg(
        IPoolManager manager,
        address venue,
        Currency currencyIn,
        Currency currencyOut,
        uint256 amountIn,
        uint256 minAmountOut
    ) external returns (uint256 paid) {
        int256 inBefore = manager.currencyDelta(address(this), currencyIn);
        int256 outBefore = manager.currencyDelta(address(this), currencyOut);
        uint256 deltas = manager.getNonzeroDeltaCount();

        manager.take(currencyIn, venue, amountIn);
        manager.sync(currencyOut);
        IPropAMM(venue)
            .swap(
                Currency.unwrap(currencyIn),
                Currency.unwrap(currencyOut),
                amountIn,
                minAmountOut,
                address(manager),
                block.timestamp
            );
        manager.settle();

        int256 credited = manager.currencyDelta(address(this), currencyOut) - outBefore;
        if (credited > 0) paid = uint256(credited);
        int256 inAfter = manager.currencyDelta(address(this), currencyIn);
        if (paid < minAmountOut || paid > MAX_AMOUNT || inAfter != inBefore - int256(amountIn)) {
            revert LegShortfall(paid, minAmountOut);
        }
        // The balances open at the PoolManager are the ones there were, but for the vault's two,
        // which are counted as they stand now.
        int256 expected =
            int256(deltas) + _open(inAfter) - _open(inBefore) + _open(credited + outBefore) - _open(outBefore);
        if (int256(manager.getNonzeroDeltaCount()) != expected) revert ForeignDelta();
    }

    /// @dev 1 for a balance that is open, 0 for one that is not.
    function _open(int256 delta) private pure returns (int256) {
        return delta == 0 ? int256(0) : int256(1);
    }
}
