// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {ProtocolFeeLibrary} from "@uniswap/v4-core/src/libraries/ProtocolFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SwapMath} from "@uniswap/v4-core/src/libraries/SwapMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";

import {BlockReference, IReferenceVenues} from "../BlockReference.sol";
import {PositionLib} from "./PositionLib.sol";
import {IPriceReference} from "../interfaces/IPriceReference.sol";
import {IPropAMM} from "../interfaces/IPropAMM.sol";

/// @notice The swap of a Uniswap v3 pool.
interface IUniswapV3Swap {
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}

/// @notice The price getter of a Uniswap v3 pool.
interface IUniswapV3Price {
    function slot0() external view returns (uint160 sqrtPriceX96, int24, uint16, uint16, uint16, uint8, bool);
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
/// The baseline comes first. The swap is quoted for its whole input (the revert-quote pattern) on the
/// Uniswap v3 pool the vault was deployed with and, when it has one, on a hookless Uniswap v4 pool of
/// the same two currencies, given by fee and tick spacing; the baseline is the larger of the two
/// outputs. Everything above is the fresh path, which runs in a call
/// the vault makes to itself and is kept only when the swapper ends with more than the baseline. It is
/// tried only when the swap's value in wei times `edgeBps` covers `premiumGas` at the transaction's gas
/// price, and only with `gasReserve` gas left. A pair with WETH in it takes the value from the WETH side of
/// the swap; any other pair converts one of its tokens to wei at the spot price of a Uniswap v3 pool. In every other case, including a block whose makers
/// are stale, the whole input is swapped on the venue that gave the baseline and the pool's position does not trade, so the
/// swapper receives at least what the better of the two Uniswap pools pays for the same input at the same state, before gas.
/// The v4 venue's currencies are ERC-20s, like the vault's: a pool of native ETH is out of scope.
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
///   than the makers. When no maker fills the rest, the fresh path reverts `NoMakerFill`, with the gate
///   open or shut, and the swap goes to the baseline venue: the PoolManager's own swap is never given input
///   the range cannot take.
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
    /// @param v3Pool The Uniswap v3 pool the swap is quoted on and falls back to.
    /// @param v4Fee The fee of the hookless Uniswap v4 pool of the vault's two currencies that is the
    /// second baseline venue. Meaningful only when `v4TickSpacing` is not zero.
    /// @param v4TickSpacing That pool's tick spacing: zero when the vault has no second venue.
    /// @param edgeBps The fresh path's expected edge over Uniswap v3, in basis points of the swap.
    /// @param premiumGas The gas the fresh path costs more than the Uniswap v3 path.
    /// @param gasReserve The gas that must be left when the fresh path is tried.
    /// @param ethPool The Uniswap v3 pool that prices one of the pair's tokens in WETH, or zero when
    /// the reference's base token is WETH.
    /// @param ethTokenIsCurrency0 Whether the token that pool prices is the vault's currency0.
    /// @param ethTokenIsPoolToken0 Whether that token is the pool's token0, so WETH is its token1.
    struct Config {
        IPoolManager manager;
        BlockReference blockReference;
        uint256 lpShareBps;
        uint256 legGas;
        uint256 dust0;
        uint256 dust1;
        int24 tickLower;
        int24 tickUpper;
        address v3Pool;
        uint24 v4Fee;
        int24 v4TickSpacing;
        uint256 edgeBps;
        uint256 premiumGas;
        uint256 gasReserve;
        uint256 minNotional;
        address ethPool;
        bool ethTokenIsCurrency0;
        bool ethTokenIsPoolToken0;
    }

    /// @notice What the vault passes on each call: its PoolManager and block reference, the swap
    /// path's deployment values packed in one word (`pack`), the Uniswap v3 side's in another
    /// (`packV3`), the pool that prices the pair in WETH, and the hookless v4 venue, in a third (`packEth`
    /// and `packV4`), and where its position is.
    struct Vault {
        IPoolManager manager;
        BlockReference blockReference;
        uint256 aggregation;
        uint256 v3Config;
        uint256 ethConfig;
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

    /// @notice Who filled a swap.
    /// @param Makers The fresh path: the makers and the vault's own position.
    /// @param V3 The Uniswap v3 pool, the baseline venue that paid at least as much as the v4 one.
    /// @param V4 The hookless Uniswap v4 pool, when it paid more than the v3 one.
    enum Venue {
        Makers,
        V3,
        V4
    }

    /// @dev Token amounts in a v4 pool fit a signed 128-bit balance change.
    uint256 internal constant MAX_AMOUNT = uint256(uint128(type(int128).max));
    uint256 internal constant BPS = 10_000;
    /// @notice The unit of the size floor, in wei: 0.001 ETH.
    uint256 internal constant NOTIONAL_UNIT = 1e15;
    uint256 internal constant PIPS = 1_000_000;
    /// @notice A stored reading older than this many blocks makes the hook not live.
    uint256 internal constant LIVE_BLOCKS = 300;
    /// @notice What `maxGas` declares: the gas of `getIndicativeQuote` measured on a mainnet fork,
    /// 47,925, and half as much again.
    uint32 internal constant QUOTE_GAS = 72_000;
    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant Q192 = 1 << 192;
    /// @dev Where the hook records, transiently, that a swap of its own is in progress on Uniswap v3.
    bytes32 internal constant V3_MODE_SLOT = bytes32(uint256(keccak256("AggregatorVaultHook.v3Mode")) - 1);
    bytes32 internal constant V3_POOL_SLOT = bytes32(uint256(keccak256("AggregatorVaultHook.v3Pool")) - 1);
    uint256 internal constant V3_QUOTING = 1;
    uint256 internal constant V3_SWAPPING = 2;
    /// @notice The most gas the hookless v4 pool's quote may use. A swap that needs more is not
    /// priced on that pool (the quote reads as no venue), and the swap reverts when it starts with
    /// less than this and the 64th a call keeps back, so a gas estimate covers the whole quote.
    uint256 internal constant V4_QUOTE_GAS = 250_000;

    /// @notice The hook's part of a swap, as Uniswap's aggregator hooks report it.
    /// @dev The event of `IAggregatorHook` in Uniswap's v4-hooks-public (MIT), commit c45509f,
    /// src/aggregator-hooks/interfaces/IAggregatorHook.sol.
    /// @param amount0 The swapper's balance change in currency0 from the hook's part: negative when
    /// paid. Same for `amount1`.
    /// @param swapFee The depositors' share charged on the hook's part, in hundredths of a basis point.
    event HookSwap(PoolId indexed poolId, address indexed sender, int256 amount0, int256 amount1, uint24 swapFee);

    /// @notice Which venue filled a swap, and what each baseline venue would have paid for it.
    /// @param venue The makers and the pool's position (the fresh path), the Uniswap v3 pool or the
    /// hookless Uniswap v4 pool. The baseline is the larger of the two quotes below, and the fresh
    /// path fills only when it pays more than that.
    /// @param v3Quote What Uniswap v3's pool pays for the whole input, at the swap's own state. Zero
    /// when the vault has a v4 venue and the v3 pool cannot take the whole input.
    /// @param v4Quote What the hookless Uniswap v4 pool pays for the whole input, at the swap's own
    /// state: zero when the vault has no such venue, or it cannot take the whole input within the
    /// swapper's price limit and the quote's gas.
    event PathFilled(PoolId indexed poolId, address indexed sender, Venue venue, uint256 v3Quote, uint256 v4Quote);

    /// @notice The block has no reading of the price reference and one does not form. Only inside
    /// the fresh path, where it sends the swap to the baseline venue.
    error NoFreshPrice();
    /// @notice The fresh path was to be tried with less gas left than `gasReserve`.
    error GasReserveNotMet(uint256 gasLeft, uint256 gasReserve);
    /// @notice The fresh path pays the swapper no more than the better of the baseline venues would.
    error NotBetterThanBaseline(uint256 net, uint256 baseline);
    /// @notice Uniswap v3's pool did not answer the quote as a quote.
    error V3QuoteFailed();
    /// @notice Uniswap v3's pool cannot take the whole input within the swapper's price limit.
    error V3CannotFill(uint256 filled, uint256 wanted);
    /// @notice What the PoolManager credited or debited the vault for a baseline venue's leg, the
    /// Uniswap v3 pool or the hookless v4 pool, is not what the pool said it paid.
    error V3Shortfall(uint256 credited, uint256 paid);
    /// @notice The vault has a hookless v4 venue and neither it nor the Uniswap v3 pool can take the
    /// whole input within the swapper's price limit.
    error NoBaselineVenue();
    /// @notice The hookless v4 pool cannot take the whole input within the swapper's price limit.
    error V4CannotFill(uint256 filled, uint256 wanted);
    /// @notice The swap starts with less gas than the v4 quote may use.
    error V4QuoteGasTooLow(uint256 gasLeft, uint256 needed);
    /// @notice The configured hookless v4 pool is not a valid, initialised pool of the vault's two currencies.
    error InvalidV4Baseline();
    /// @notice The callback of Uniswap v3's swap came from another contract or outside the vault's swap.
    error UnauthorizedV3Callback();
    error UnexpectedV3Deltas();
    /// @notice How the callback answers a quote: the amounts the pool asked to settle.
    error QuoteRevert(int256 amount0Delta, int256 amount1Delta);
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

    /// @notice Fills an exact-input swap, in `beforeSwap`: from the makers and the pool's own
    /// liquidity when that pays the swapper more than the baseline does, and from the baseline
    /// venue that pays most otherwise.
    /// @dev Runs inside `beforeSwap`, with the PoolManager unlocked by the swapper. First the
    /// baseline for the whole input is taken: Uniswap v3's quote and, when the vault has a hookless
    /// v4 venue, that pool's (`_quoteV4`), whichever is larger, `quote`. The fresh path is tried
    /// only when the swap is large enough to pay for its gas at this transaction's gas price
    /// (`_worthTrying`), and then only with `gasReserve` left, so that a gas limit estimated on a
    /// block whose makers are stale is enough for one whose makers are fresh. The fresh path runs in
    /// a call the hook makes to itself (`freshFill`): when it reverts for any reason, including that
    /// its total does not beat `quote`, everything in it is undone and the whole input goes to the
    /// venue that gave `quote`, Uniswap v3 on a tie.
    /// What it returns closes the vault's balance at the PoolManager: the input the hook's part
    /// took, and the output it paid in less the depositors' share, which is donated.
    /// @param sender The swapper, as the PoolManager names it.
    /// @return specified The input the hook's part took, which the PoolManager takes off the swap.
    /// @return unspecified The output the hook's part owes the swapper, negative.
    function fill(Vault memory v, PoolKey calldata key, address sender, SwapParams calldata params)
        external
        returns (int128 specified, int128 unspecified)
    {
        Config memory c = _config(v);
        if (params.amountSpecified >= 0) revert ExactOutputNotSupported();
        uint256 amountIn = uint256(-params.amountSpecified);
        if (amountIn > MAX_AMOUNT) revert AmountTooLarge();
        (uint256 v3Quote, uint256 v4Quote) = _quotes(c, key, params.zeroForOne, amountIn, _v3Limit(params));
        // The baseline is the better venue's output; Uniswap v3 on a tie.
        uint256 quote = v4Quote > v3Quote ? v4Quote : v3Quote;

        if (_worthTrying(c, params.zeroForOne ? key.currency0 : key.currency1, params.zeroForOne, amountIn, quote)) {
            if (gasleft() < c.gasReserve) revert GasReserveNotMet(gasleft(), c.gasReserve);
            (bool ok, uint256 first, uint256 second) = _callSelf(
                abi.encodeWithSelector(AggregatorLib.freshFill.selector, v, key, sender, params, quote), gasleft()
            );
            if (ok) {
                emit PathFilled(key.toId(), sender, Venue.Makers, v3Quote, v4Quote);
                return (int128(int256(first)), int128(int256(second)));
            }
        }
        (specified, unspecified) = _fillBaseline(c, key, sender, params, amountIn, v4Quote > v3Quote);
        emit PathFilled(key.toId(), sender, v4Quote > v3Quote ? Venue.V4 : Venue.V3, v3Quote, v4Quote);
    }

    /// @dev What each baseline venue pays for `amountIn`: Uniswap v3's, which with a v4 venue is zero
    /// when the pool cannot fill and otherwise reverts, and the v4 venue's, zero without one. Reverts
    /// `NoBaselineVenue` when there is a v4 venue and both are zero.
    function _quotes(Config memory c, PoolKey calldata key, bool zeroForOne, uint256 amountIn, uint160 limit)
        private
        returns (uint256 v3Quote, uint256 v4Quote)
    {
        bool hasV4 = c.v4TickSpacing != 0;
        v3Quote = _quoteV3(c, zeroForOne, amountIn, limit, hasV4);
        if (hasV4) {
            v4Quote = _quoteV4(c, key, zeroForOne, amountIn, limit);
            if (v3Quote == 0 && v4Quote == 0) revert NoBaselineVenue();
        }
    }

    /// @notice The fresh path of `fill`: the makers' dust sales and the reading they wake, the part
    /// the pool's position takes, and the rest from the makers, and a check that the swapper ends
    /// with more than `quote`, the better baseline venue's output for the whole input.
    /// @dev Runs as a call the hook makes to itself, which its fallback passes on to this function
    /// (the hook is at the size limit, so it has no function of its own for it), and reverts when no reading forms,
    /// when no maker fills the rest at no less than what `quote` needs, or when the total does not
    /// beat `quote`. The position's part trades after `beforeSwap`, in the PoolManager's own swap, and
    /// counts here at its exact output (`_curvePart`). The total is checked after the depositors'
    /// share is rounded down, so the swapper's output is at least `quote` plus one.
    function freshFill(Vault memory v, PoolKey calldata key, address sender, SwapParams calldata params, uint256 quote)
        external
        returns (int128 specified, int128 unspecified)
    {
        return _fresh(_config(v), key, sender, params, quote);
    }

    function _fresh(Config memory c, PoolKey calldata key, address sender, SwapParams calldata params, uint256 quote)
        private
        returns (int128 specified, int128 unspecified)
    {
        Fill memory f;
        f.rest = uint256(-params.amountSpecified);
        (f.currencyIn, f.currencyOut) =
            params.zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);

        PoolId poolId = key.toId();
        if (c.manager.getLiquidity(poolId) != 0) f.shareBps = c.lpShareBps;

        (bool ok, BlockReference.BlockReading memory reading, BlockReference.Ranked memory ranked) =
            _wakeAndRead(c, f, params);
        if (!ok) revert NoFreshPrice();

        uint256 toMaker = f.rest
            - _curvePart(c, poolId, params, f, reading, ranked.amountsOut.length == 0 ? 0 : ranked.amountsOut[0]);
        if (toMaker != 0) {
            uint256 floor = _limitFloor(params, toMaker, f.shareBps);
            uint256 needed = _floorForQuote(f, quote);
            _makerPart(c, f, ranked, toMaker, needed > floor ? needed : floor);
        }
        if (f.makerOut > MAX_AMOUNT) revert AmountTooLarge();
        uint256 net = f.makerOut - f.makerOut * f.shareBps / BPS + f.curveOut;
        if (net <= quote) revert NotBetterThanBaseline(net, quote);
        return _close(c, key, sender, params.zeroForOne, f);
    }

    /// @dev Donates the depositors' share and returns the delta that closes the vault's balance at
    /// the PoolManager, and the `HookSwap` event.
    function _close(Config memory c, PoolKey calldata key, address sender, bool zeroForOne, Fill memory f)
        private
        returns (int128 specified, int128 unspecified)
    {
        uint256 share = f.makerOut * f.shareBps / BPS;
        if (share != 0) {
            (uint256 share0, uint256 share1) = zeroForOne ? (uint256(0), share) : (share, uint256(0));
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
            zeroForOne ? (-int256(f.makerIn), int256(owed)) : (int256(owed), -int256(f.makerIn));
        emit HookSwap(key.toId(), sender, amount0, amount1, uint24(f.shareBps * 100));
    }

    /// @dev A call the vault makes to itself, with at most `gas_`: the hook's fallback passes it to the
    /// library function whose selector `data` starts with, and only the vault itself may make it.
    /// What it returns is read as two words and no more, and nothing of a revert is copied, so a
    /// call that fails costs what it burned and no more.
    /// @return ok Whether the call succeeded and returned at least one word.
    function _callSelf(bytes memory data, uint256 gas_) private returns (bool ok, uint256 first, uint256 second) {
        assembly ("memory-safe") {
            let out := mload(0x40)
            ok := call(gas_, address(), 0, add(data, 32), mload(data), out, 64)
            if lt(returndatasize(), 32) { ok := 0 }
            first := mload(out)
            second := mload(add(out, 32))
        }
    }

    /// @dev The least the makers' leg must pay so that the swapper receives more than `quote`: what
    /// the sales already paid and the position's exact output count, the depositors' share comes off
    /// the makers' total, and the sum rounds up so that rounding the share down cannot undo it.
    function _floorForQuote(Fill memory f, uint256 quote) private pure returns (uint256) {
        uint256 target = quote + 1;
        if (target <= f.curveOut) return 0;
        uint256 needed = target - f.curveOut;
        uint256 gross = FullMath.mulDivRoundingUp(needed, BPS, BPS - f.shareBps);
        // The rounding up can be one more than the share's rounding down needs.
        if (gross != 0 && gross - 1 - (gross - 1) * f.shareBps / BPS >= needed) --gross;
        return gross > f.makerOut ? gross - f.makerOut : 0;
    }

    /// @dev Whether the swap is large enough to pay for the fresh path at this transaction's gas
    /// price: its value in wei times `edgeBps` against `premiumGas` at `tx.gasprice`, and at least
    /// `minNotional`, the size below which the makers are never tried, whatever the gas price.
    function _worthTrying(Config memory c, Currency currencyIn, bool zeroForOne, uint256 amountIn, uint256 quote)
        private
        view
        returns (bool)
    {
        uint256 notional;
        if (c.ethPool == address(0)) {
            // The reference's base token is WETH: the swap's value is the input when it sells WETH
            // and Uniswap v3's output for it, which is WETH, otherwise.
            notional = Currency.unwrap(currencyIn) == c.blockReference.base() ? amountIn : quote;
        } else {
            // The swap's value is its amount of the token the ETH pool prices: the input when it
            // sells that token, and Uniswap v3's output for it otherwise.
            notional = _toWei(c, zeroForOne == c.ethTokenIsCurrency0 ? amountIn : quote);
        }
        return notional >= c.minNotional && notional * c.edgeBps / BPS >= c.premiumGas * tx.gasprice;
    }

    /// @dev `amount` of the token the ETH pool prices, in wei, at the pool's spot price. A spot price
    /// is enough for a gate on gas: it only decides whether the fresh path is tried, and a price that
    /// someone moved costs the swapper at most the gas of a try or the saving of one, never output,
    /// because the fresh path is kept only when it pays more than Uniswap v3. Zero, which shuts the
    /// gate, when the pool does not answer or has no price.
    function _toWei(Config memory c, uint256 amount) private view returns (uint256) {
        try IUniswapV3Price(c.ethPool).slot0() returns (
            uint160 sqrtPriceX96, int24, uint16, uint16, uint16, uint8, bool
        ) {
            if (sqrtPriceX96 == 0) return 0;
            // The pool's price is token1 per token0.
            return c.ethTokenIsPoolToken0
                ? FullMath.mulDiv(FullMath.mulDiv(amount, sqrtPriceX96, Q96), sqrtPriceX96, Q96)
                : FullMath.mulDiv(FullMath.mulDiv(amount, Q96, sqrtPriceX96), Q96, sqrtPriceX96);
        } catch {
            return 0;
        }
    }

    //-----------------//
    // Baseline legs   //
    //-----------------//

    /// @dev The swapper's price limit as Uniswap v3 takes it, which must lie strictly inside its
    /// bounds: a limit outside them is the bound. The hookless v4 venue takes the same limit.
    function _v3Limit(SwapParams calldata params) private pure returns (uint160 limit) {
        limit = params.sqrtPriceLimitX96;
        if (params.zeroForOne) {
            if (limit <= TickMath.MIN_SQRT_PRICE) limit = TickMath.MIN_SQRT_PRICE + 1;
        } else if (limit >= TickMath.MAX_SQRT_PRICE) {
            limit = TickMath.MAX_SQRT_PRICE - 1;
        }
    }

    /// @dev What Uniswap v3 pays for `amountIn`, taken by the revert-quote pattern: a swap whose
    /// callback reverts with the amounts it was asked to settle, so nothing moves. The same pattern
    /// as `_quoteViaPoolCallRevertData` of `UniswapV3Aggregator` in Uniswap's v4-hooks-public (MIT),
    /// commit c45509f, src/aggregator-hooks/implementations/UniswapV3/UniswapV3Aggregator.sol.
    /// Reverts when the pool cannot take the whole input within `limit`, unless `soft`, which is
    /// when the vault has another venue: the quote is then zero, no venue.
    function _quoteV3(Config memory c, bool zeroForOne, uint256 amountIn, uint160 limit, bool soft)
        private
        returns (uint256 out)
    {
        _setV3Mode(c.v3Pool, V3_QUOTING);
        (bool success, bytes memory ret) =
            c.v3Pool.call(abi.encodeCall(IUniswapV3Swap.swap, (address(this), zeroForOne, int256(amountIn), limit, "")));
        _setV3Mode(address(0), 0);
        if (success || ret.length != 68 || bytes4(ret) != QuoteRevert.selector) {
            if (soft) return 0;
            revert V3QuoteFailed();
        }
        int256 amount0;
        int256 amount1;
        assembly ("memory-safe") {
            amount0 := mload(add(ret, 36))
            amount1 := mload(add(ret, 68))
        }
        (int256 paidIn, int256 paidOut) = zeroForOne ? (amount0, amount1) : (amount1, amount0);
        if (paidIn != int256(amountIn) || paidOut > 0) {
            if (soft) return 0;
            revert V3CannotFill(uint256(paidIn), amountIn);
        }
        return uint256(-paidOut);
    }

    /// @dev The hookless v4 venue's key: the vault's two currencies at the configured fee and tick spacing.
    function _v4Key(Config memory c, PoolKey calldata key) private pure returns (PoolKey memory) {
        return PoolKey(key.currency0, key.currency1, c.v4Fee, c.v4TickSpacing, IHooks(address(0)));
    }

    /// @dev What the hookless v4 pool pays for `amountIn` at the swap's own state, or zero when it
    /// cannot say: it is not initialised, cannot take the whole input within `limit`, or needs more
    /// than `V4_QUOTE_GAS`. The PoolManager is unlocked by the swapper, so the vault, which is the caller
    /// of a call it makes to itself (`quoteV4`), may swap on any pool; that call reverts with the
    /// deltas, which undoes the swap and every balance it opened. The pattern is the V4Quoter's
    /// (`_quoteExactInputSingle` and `QuoterRevert`) in Uniswap's v4-periphery (MIT), commit
    /// 3779387e5d296f39df543d23524b050f89a62917, src/lens/V4Quoter.sol, with the call to itself in
    /// place of its own unlock. Reverts when the swap starts with less gas than the quote may use,
    /// so a gas estimate covers it; the call is given that much and no more, so a pool that crosses
    /// too many ticks is no venue and never takes the swap's gas.
    function _quoteV4(Config memory c, PoolKey calldata key, bool zeroForOne, uint256 amountIn, uint160 limit)
        private
        returns (uint256)
    {
        if (gasleft() < V4_QUOTE_GAS * 64 / 63) revert V4QuoteGasTooLow(gasleft(), V4_QUOTE_GAS * 64 / 63);
        bytes memory data = abi.encodeWithSelector(
            AggregatorLib.quoteV4.selector, c.manager, _v4Key(c, key), zeroForOne, amountIn, limit
        );
        bool ok;
        uint256 size;
        bytes32 head;
        int256 amount0;
        int256 amount1;
        assembly ("memory-safe") {
            let out := mload(0x40)
            ok := call(V4_QUOTE_GAS, address(), 0, add(data, 32), mload(data), out, 68)
            size := returndatasize()
            head := mload(out)
            amount0 := mload(add(out, 4))
            amount1 := mload(add(out, 36))
        }
        if (ok || size != 68 || bytes4(head) != QuoteRevert.selector) return 0;
        // The swapper's side of a swap: the input is a debit, the output a credit.
        (int256 paidIn, int256 paidOut) = zeroForOne ? (amount0, amount1) : (amount1, amount0);
        if (paidIn != -int256(amountIn) || paidOut <= 0) return 0;
        return uint256(paidOut);
    }

    /// @notice The hookless v4 venue's quote: a swap of `key` for the whole input, which always
    /// reverts with the amounts the PoolManager says the vault owes and is owed.
    /// @dev Only the vault makes this call, to itself, through its fallback; `_quoteV4` reads the
    /// revert. The PoolManager must be unlocked, which it is inside a swap's `beforeSwap`.
    function quoteV4(IPoolManager manager, PoolKey memory key, bool zeroForOne, uint256 amountIn, uint160 limit)
        external
    {
        BalanceDelta delta = manager.swap(key, SwapParams(zeroForOne, -int256(amountIn), limit), "");
        revert QuoteRevert(delta.amount0(), delta.amount1());
    }

    /// @dev Gives the whole input to the baseline venue that quoted most, Uniswap v3 or the hookless
    /// v4 pool, and returns the delta that takes it off the swap, so
    /// the PoolManager's own swap trades nothing and the pool's position does not move. Uniswap v3
    /// sends its output to the PoolManager, which is synced for it first, and takes its input
    /// from the PoolManager in the callback (`uniswapV3SwapCallback`). The v4 pool is swapped through
    /// the PoolManager itself, in the vault's name: the vault owes the input and is owed the output,
    /// which the delta the hook returns then settles, and no token moves. What the PoolManager credited to the vault
    /// and what it was debited are measured, not taken from the pool's word. The take and settle
    /// of the v3 leg follow `_conductSwap` of `UniswapV3Aggregator` in Uniswap's v4-hooks-public (MIT), commit
    /// c45509f, src/aggregator-hooks/implementations/UniswapV3/UniswapV3Aggregator.sol.
    /// No depositors' share is taken: the pools' own liquidity providers are paid by their fee.
    function _fillBaseline(
        Config memory c,
        PoolKey calldata key,
        address sender,
        SwapParams calldata params,
        uint256 amountIn,
        bool viaV4
    ) private returns (int128 specified, int128 unspecified) {
        uint256 out = _swapChecked(c, key, params, amountIn, viaV4);
        specified = int128(uint128(amountIn));
        unspecified = -int128(uint128(out));
        (int256 delta0, int256 delta1) =
            params.zeroForOne ? (-int256(amountIn), int256(out)) : (int256(out), -int256(amountIn));
        emit HookSwap(key.toId(), sender, delta0, delta1, 0);
    }

    /// @dev The swap on the chosen venue, and the check that the vault's balance at the PoolManager
    /// moved by the input and the output, as the PoolManager says. Returns the output.
    function _swapChecked(
        Config memory c,
        PoolKey calldata key,
        SwapParams calldata params,
        uint256 amountIn,
        bool viaV4
    ) private returns (uint256 out) {
        (Currency currencyIn, Currency currencyOut) =
            params.zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        int256 inBefore = c.manager.currencyDelta(address(this), currencyIn);
        int256 outBefore = c.manager.currencyDelta(address(this), currencyOut);
        out = viaV4
            ? _swapOnV4(c, key, params.zeroForOne, amountIn, _v3Limit(params))
            : _swapOnV3(c, key, params.zeroForOne, amountIn, _v3Limit(params));
        _checkCredited(c, currencyIn, currencyOut, inBefore, outBefore, amountIn, out);
    }

    /// @dev The swap on the hookless v4 pool, in the vault's name, for the whole input within `limit`.
    /// Returns what it pays. It reverts when the pool cannot take the whole input.
    function _swapOnV4(Config memory c, PoolKey calldata key, bool zeroForOne, uint256 amountIn, uint160 limit)
        private
        returns (uint256 out)
    {
        BalanceDelta delta = c.manager.swap(_v4Key(c, key), SwapParams(zeroForOne, -int256(amountIn), limit), "");
        (int256 paidIn, int256 paidOut) =
            zeroForOne ? (delta.amount0(), delta.amount1()) : (delta.amount1(), delta.amount0());
        if (paidIn != -int256(amountIn) || paidOut <= 0) {
            revert V4CannotFill(paidIn < 0 ? uint256(-paidIn) : 0, amountIn);
        }
        out = uint256(paidOut);
        if (out > MAX_AMOUNT) revert AmountTooLarge();
    }

    /// @dev The swap on Uniswap v3, which sends its output to the PoolManager and takes its input
    /// from it in the callback, and the settlement of the output. Returns what the pool says it paid.
    function _swapOnV3(Config memory c, PoolKey calldata key, bool zeroForOne, uint256 amountIn, uint160 limit)
        private
        returns (uint256 out)
    {
        bytes memory data = abi.encode(c.manager, key.currency0, key.currency1);
        c.manager.sync(zeroForOne ? key.currency1 : key.currency0);
        _setV3Mode(c.v3Pool, V3_SWAPPING);
        (int256 amount0, int256 amount1) =
            IUniswapV3Swap(c.v3Pool).swap(address(c.manager), zeroForOne, int256(amountIn), limit, data);
        _setV3Mode(address(0), 0);
        (int256 paidIn, int256 paidOut) = zeroForOne ? (amount0, amount1) : (amount1, amount0);
        if (paidIn != int256(amountIn) || paidOut > 0) revert V3CannotFill(uint256(paidIn), amountIn);
        out = uint256(-paidOut);
        if (out > MAX_AMOUNT) revert AmountTooLarge();
        c.manager.settle();
    }

    /// @dev The vault's balance at the PoolManager moved by the input taken and the output paid in,
    /// exactly: what the PoolManager says, not what the pool did.
    function _checkCredited(
        Config memory c,
        Currency currencyIn,
        Currency currencyOut,
        int256 inBefore,
        int256 outBefore,
        uint256 amountIn,
        uint256 out
    ) private view {
        uint256 credited = uint256(c.manager.currencyDelta(address(this), currencyOut) - outBefore);
        if (credited != out || c.manager.currencyDelta(address(this), currencyIn) != inBefore - int256(amountIn)) {
            revert V3Shortfall(credited, out);
        }
    }

    /// @notice The callback of Uniswap v3's swap, which the hook passes on to this function. Called
    /// by the pool only, and only inside a swap of the vault's own. While quoting it reverts with
    /// the amounts; while swapping it pays the pool what it is owed from the PoolManager.
    /// @dev `data` is what `_swapOnV3` passed the pool: the PoolManager and the two currencies.
    /// The input is taken from the PoolManager straight to the pool, as `_processCallback` of
    /// `UniswapV3Aggregator` in Uniswap's v4-hooks-public (MIT), commit c45509f,
    /// src/aggregator-hooks/implementations/UniswapV3/UniswapV3Aggregator.sol, does.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external {
        uint256 mode = _v3Mode();
        if (mode == 0 || msg.sender != _v3PoolInProgress()) revert UnauthorizedV3Callback();
        if (mode == V3_QUOTING) revert QuoteRevert(amount0Delta, amount1Delta);
        (IPoolManager manager, Currency currency0, Currency currency1) =
            abi.decode(data, (IPoolManager, Currency, Currency));
        if (amount0Delta > 0) manager.take(currency0, msg.sender, uint256(amount0Delta));
        else if (amount1Delta > 0) manager.take(currency1, msg.sender, uint256(amount1Delta));
        else revert UnexpectedV3Deltas();
    }

    /// @dev Records, transiently, that a swap of the vault's own is in progress on Uniswap v3 and
    /// which pool it is on, or clears it.
    function _setV3Mode(address pool, uint256 mode) private {
        bytes32 slot = V3_MODE_SLOT;
        bytes32 poolSlot = V3_POOL_SLOT;
        assembly ("memory-safe") {
            tstore(slot, mode)
            tstore(poolSlot, pool)
        }
    }

    function _v3Mode() private view returns (uint256 mode) {
        bytes32 slot = V3_MODE_SLOT;
        assembly ("memory-safe") {
            mode := tload(slot)
        }
    }

    function _v3PoolInProgress() private view returns (address pool) {
        bytes32 slot = V3_POOL_SLOT;
        assembly ("memory-safe") {
            pool := tload(slot)
        }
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

    /// @notice The Uniswap v3 side's deployment values in one word: the pool's address in the low 160
    /// bits, then 16 bits of `edgeBps`, 24 bits each of `premiumGas` and `gasReserve`, and 32 bits of the
    /// size floor `minNotionalUnits`, in units of `NOTIONAL_UNIT` wei.
    /// @dev Reverts when a value does not fit.
    function packV3(
        address v3Pool,
        uint256 edgeBps,
        uint256 premiumGas,
        uint256 gasReserve,
        uint256 minNotionalUnits
    ) internal pure returns (uint256) {
        if (edgeBps >= 1 << 16 || premiumGas >= 1 << 24 || gasReserve >= 1 << 24 || minNotionalUnits >= 1 << 32) {
            revert AmountTooLarge();
        }
        return uint256(uint160(v3Pool)) | edgeBps << 160 | premiumGas << 176 | gasReserve << 200
            | minNotionalUnits << 224;
    }

    /// @notice The ETH pool's deployment values in one word: its address in the low 160 bits, then one
    /// bit for whether the token it prices is the vault's currency0 and one for whether that token is
    /// the pool's token0. All zero when the vault has no ETH pool.
    function packEth(address ethPool, bool tokenIsCurrency0, bool tokenIsPoolToken0) internal pure returns (uint256) {
        return uint256(uint160(ethPool)) | (tokenIsCurrency0 ? 1 << 160 : 0) | (tokenIsPoolToken0 ? 1 << 161 : 0);
    }

    /// @notice The hookless v4 venue's values, to be added to the ETH pool's word (`packEth`) in its
    /// bits 162 and up: 24 bits of tick spacing, then 24 bits of fee. Zero for no venue.
    /// @dev Reverts `InvalidV4Baseline` for a fee or tick spacing a pool cannot have, a fee without a
    /// tick spacing, or a pool of the vault's two currencies that is not initialised.
    function packV4(IPoolManager manager, Currency currency0, Currency currency1, uint24 fee, int24 tickSpacing)
        internal
        view
        returns (uint256)
    {
        if (tickSpacing == 0) {
            if (fee != 0) revert InvalidV4Baseline();
            return 0;
        }
        if (
            tickSpacing < TickMath.MIN_TICK_SPACING || tickSpacing > TickMath.MAX_TICK_SPACING
                || fee > LPFeeLibrary.MAX_LP_FEE
        ) revert InvalidV4Baseline();
        PoolKey memory venue = PoolKey(currency0, currency1, fee, tickSpacing, IHooks(address(0)));
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(venue.toId());
        if (sqrtPriceX96 == 0) revert InvalidV4Baseline();
        return uint256(uint24(tickSpacing)) << 162 | uint256(fee) << 186;
    }

    /// @notice The values of `packV4`, apart again.
    function unpackV4(uint256 ethConfig) external pure returns (uint24 fee, int24 tickSpacing) {
        return (uint24(ethConfig >> 186), int24(uint24(ethConfig >> 162)));
    }

    /// @notice The values of `packEth`, apart again.
    function unpackEth(uint256 ethConfig)
        external
        pure
        returns (address ethPool, bool tokenIsCurrency0, bool tokenIsPoolToken0)
    {
        return (address(uint160(ethConfig)), ethConfig >> 160 & 1 == 1, ethConfig >> 161 & 1 == 1);
    }

    /// @notice The values of `packV3`, apart again.
    function unpackV3(uint256 v3Config)
        external
        pure
        returns (address v3Pool, uint256 edgeBps, uint256 premiumGas, uint256 gasReserve, uint256 minNotional)
    {
        return (
            address(uint160(v3Config)),
            uint16(v3Config >> 160),
            uint24(v3Config >> 176),
            uint24(v3Config >> 200),
            (v3Config >> 224) * NOTIONAL_UNIT
        );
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
        c.v3Pool = address(uint160(v.v3Config));
        c.v4TickSpacing = int24(uint24(v.ethConfig >> 162));
        c.v4Fee = uint24(v.ethConfig >> 186);
        c.edgeBps = uint16(v.v3Config >> 160);
        c.premiumGas = uint24(v.v3Config >> 176);
        c.gasReserve = uint24(v.v3Config >> 200);
        c.minNotional = (v.v3Config >> 224) * NOTIONAL_UNIT;
        c.ethPool = address(uint160(v.ethConfig));
        c.ethTokenIsCurrency0 = v.ethConfig >> 160 & 1 == 1;
        c.ethTokenIsPoolToken0 = v.ethConfig >> 161 & 1 == 1;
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
        // Where the PoolManager's own swap stops if it is given more than the range holds: the near
        // edge of the range, or the swapper's limit.
        uint160 stop;
        if (params.zeroForOne) {
            uint160 lower = TickMath.getSqrtPriceAtTick(c.tickLower);
            if (start > TickMath.getSqrtPriceAtTick(c.tickUpper)) start = TickMath.getSqrtPriceAtTick(c.tickUpper);
            if (end < lower) end = lower;
            if (end < limit) end = limit;
            if (end >= start) return 0;
            stop = lower < limit ? limit : lower;
        } else {
            uint160 upper = TickMath.getSqrtPriceAtTick(c.tickUpper);
            if (start < TickMath.getSqrtPriceAtTick(c.tickLower)) start = TickMath.getSqrtPriceAtTick(c.tickLower);
            if (end > upper) end = upper;
            if (end > limit) end = limit;
            if (end <= start) return 0;
            stop = upper > limit ? limit : upper;
        }
        return _curveStep(f, start, end, stop, liquidity, swapFee);
    }

    /// @dev The input the position takes to move the price from `start` to `end`, or the rest of
    /// the swap if that is less, and sets `f.curveOut` to what the PoolManager's own swap pays for
    /// it. That swap is given this input and no more, so it may stop a rounding short of `end`: the
    /// output counted is that of the step it takes, from `start` towards `stop`.
    function _curveStep(Fill memory f, uint160 start, uint160 end, uint160 stop, uint128 liquidity, uint24 swapFee)
        private
        pure
        returns (uint256 part)
    {
        (, uint256 amountIn,, uint256 feeAmount) =
            SwapMath.computeSwapStep(start, end, liquidity, -int256(f.rest), swapFee);
        part = amountIn + feeAmount;
        (,, f.curveOut,) = SwapMath.computeSwapStep(start, stop, liquidity, -int256(part), swapFee);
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
            (bool ok, uint256 paid,) = _callSelf(
                abi.encodeWithSelector(
                    AggregatorLib.leg.selector,
                    c.manager,
                    ranked.venues[i],
                    f.currencyIn,
                    f.currencyOut,
                    amountIn,
                    minAmountOut
                ),
                c.legGas
            );
            if (ok) {
                f.makerIn += amountIn;
                f.makerOut += paid;
                return;
            }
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
