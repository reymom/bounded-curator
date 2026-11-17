// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {ICuratedVault} from "../interfaces/ICuratedVault.sol";
import {IPriceReference} from "../interfaces/IPriceReference.sol";
import {IPropAMM} from "../interfaces/IPropAMM.sol";
import {ReferencePrice} from "./ReferencePrice.sol";

/// @title RebalanceLib
/// @notice The checks a curator intent must pass and the inventory swap it may ask for.
/// @dev Deployed once and called by the vault hook through delegatecall (its external functions),
/// which keeps the hook under the contract size limit. It has no storage of its own: everything it
/// needs arrives as arguments, and the tokens it moves are the hook's.
library RebalanceLib {
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;

    /// @dev The vault's event, emitted from here for the swap that filled.
    event InventorySwapped(
        bytes32 indexed intentHash,
        address indexed venue,
        bool zeroForOne,
        uint256 amountIn,
        uint256 amountOut,
        uint256 quote,
        uint256 floor
    );

    uint256 internal constant BPS = 10_000;
    uint256 internal constant PRICE_SCALE = 1e18;
    uint256 internal constant Q96 = 1 << 96;
    /// @dev The most liquidity one `modifyLiquidity` call takes: its delta is an int128.
    uint128 internal constant MAX_LIQUIDITY = uint128(type(int128).max);

    /// @notice The vault's deployment constants, as the checks need them.
    struct Limits {
        IPoolManager manager;
        PoolId poolId;
        IPriceReference priceReference;
        bool baseIsCurrency0;
        address token0;
        address token1;
        int24 tickSpacing;
        int24 minRangeWidth;
        uint16 deviationCeilingBps;
        uint16 poolDeviationCeilingBps;
        uint16 insideMarginBps;
        uint16 shortfallCeilingBps;
        uint16 swapLossCeilingBps;
        uint8 minSwapQuotes;
    }

    /// @notice What the vault could swap: idle balances plus the position's principal.
    struct PoolState {
        uint256 available0;
        uint256 available1;
    }

    //---------//
    // Checks  //
    //---------//

    /// @notice Checks `intent` against the deployment's limits and the price reference.
    /// @dev The cheap checks run first; the reference is read once, with the exact-size quote when
    /// the intent swaps. Nothing here writes to the vault.
    function check(ICuratedVault.RebalanceIntent calldata intent, Limits memory limits, PoolState memory pool)
        external
        returns (ICuratedVault.Check memory result)
    {
        if (block.timestamp > intent.deadline) {
            result.refusal = ICuratedVault.Refusal.Expired;
            return result;
        }
        result.refusal = rangeRefusal(intent.tickLower, intent.tickUpper, limits.tickSpacing, limits.minRangeWidth);
        if (result.refusal != ICuratedVault.Refusal.None) return result;

        bool swapping = intent.swapAmountIn != 0;
        if (swapping && intent.swapAmountIn > (intent.swapZeroForOne ? pool.available0 : pool.available1)) {
            result.refusal = ICuratedVault.Refusal.SwapExceedsInventory;
            return result;
        }

        // The reference calls venues nobody here controls. The caller holds its lock, the
        // PoolManager is not unlocked by it, and nothing has been written yet.
        IPriceReference.Quote memory best = _read(intent, limits, result);
        if (result.refSqrtPriceX96 == 0) {
            result.refusal = ICuratedVault.Refusal.NoReference;
            return result;
        }

        result.refusal = _rangeBound(intent, limits, result);
        if (result.refusal != ICuratedVault.Refusal.None) return result;

        // No position is placed while the pool's price is off the reference, whatever the new
        // range. A range that holds the pushed price is traded against where it stands. One that
        // does not is one-sided, and is bought through on the price's way back by whoever pushed
        // it, for less than they sold the same inventory into the old range. Whoever submits can
        // trade the pool back first: that is arbitrage where there is liquidity and free where
        // there is none. The price is read here, after the reference called its venues: what one
        // of them did to the pool in its quote is part of what is measured.
        (uint160 sqrtPriceX96,,,) = limits.manager.getSlot0(limits.poolId);
        result.poolDeviationBps = ReferencePrice.deviationBps(sqrtPriceX96, result.refSqrtPriceX96);
        if (result.poolDeviationBps > limits.poolDeviationCeilingBps) {
            result.refusal = ICuratedVault.Refusal.PoolOffReference;
            return result;
        }

        if (swapping) result.refusal = _swapBound(intent, limits, result, best);
    }

    /// @notice Whether `[lower, upper]` is a range the vault may hold.
    function rangeRefusal(int24 lower, int24 upper, int24 tickSpacing, int24 minRangeWidth)
        public
        pure
        returns (ICuratedVault.Refusal)
    {
        if (
            lower >= upper || lower % tickSpacing != 0 || upper % tickSpacing != 0
                || lower < TickMath.minUsableTick(tickSpacing) || upper > TickMath.maxUsableTick(tickSpacing)
        ) return ICuratedVault.Refusal.InvalidRange;
        if (upper - lower < minRangeWidth) return ICuratedVault.Refusal.RangeTooNarrow;
        return ICuratedVault.Refusal.None;
    }

    /// @notice The least a swap must deliver: `quote` less `shortfallBps`, rounded up.
    function floorOf(uint256 quote, uint256 shortfallBps) internal pure returns (uint256) {
        return FullMath.mulDivRoundingUp(quote, BPS - shortfallBps, BPS);
    }

    /// @notice What `amountIn` is worth in the other token at the reference `mid`.
    /// @param sellingBase True when `amountIn` is the reference's base token.
    function valueAtMid(uint256 amountIn, uint256 mid, bool sellingBase) internal pure returns (uint256) {
        return sellingBase ? FullMath.mulDiv(amountIn, mid, PRICE_SCALE) : FullMath.mulDiv(amountIn, PRICE_SCALE, mid);
    }

    function _read(
        ICuratedVault.RebalanceIntent calldata intent,
        Limits memory limits,
        ICuratedVault.Check memory result
    ) private returns (IPriceReference.Quote memory best) {
        bool ok;
        IPriceReference.Reading memory reading;
        if (intent.swapAmountIn != 0) {
            address tokenIn = intent.swapZeroForOne ? limits.token0 : limits.token1;
            try limits.priceReference.tryReadWithQuote(tokenIn, intent.swapAmountIn) returns (
                bool ok_, IPriceReference.Reading memory reading_, IPriceReference.Quote memory best_
            ) {
                (ok, reading, best) = (ok_, reading_, best_);
            } catch {}
        } else {
            try limits.priceReference.tryRead() returns (bool ok_, IPriceReference.Reading memory reading_) {
                (ok, reading) = (ok_, reading_);
            } catch {}
        }
        if (ok) {
            result.refMid = reading.mid;
            result.venuesUsed = reading.venuesUsed;
            result.refSqrtPriceX96 = ReferencePrice.toSqrtPriceX96(reading.mid, limits.baseIsCurrency0);
        }
    }

    /// @dev `Centre`: the centre tick's price is within the smaller of the intent's bound and the
    /// deployment's. `Inside`: the reference is inside the range, the margin away from each end.
    function _rangeBound(
        ICuratedVault.RebalanceIntent calldata intent,
        Limits memory limits,
        ICuratedVault.Check memory result
    ) private pure returns (ICuratedVault.Refusal) {
        result.rangeCentre = (intent.tickLower + intent.tickUpper) / 2;

        if (intent.boundMode == ICuratedVault.BoundMode.Centre) {
            result.rangeDeviationBps =
                ReferencePrice.deviationBps(TickMath.getSqrtPriceAtTick(result.rangeCentre), result.refSqrtPriceX96);
            uint256 bound = intent.maxDeviationBps < limits.deviationCeilingBps
                ? intent.maxDeviationBps
                : limits.deviationCeilingBps;
            return
                result.rangeDeviationBps > bound ? ICuratedVault.Refusal.RangeOffReference : ICuratedVault.Refusal.None;
        }

        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(intent.tickLower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(intent.tickUpper);
        if (result.refSqrtPriceX96 <= sqrtLower || result.refSqrtPriceX96 >= sqrtUpper) {
            return ICuratedVault.Refusal.RangeOffReference;
        }
        uint256 below = ReferencePrice.deviationBps(result.refSqrtPriceX96, sqrtLower);
        uint256 above = ReferencePrice.deviationBps(sqrtUpper, result.refSqrtPriceX96);
        result.rangeDeviationBps = below < above ? below : above;
        return result.rangeDeviationBps < limits.insideMarginBps
            ? ICuratedVault.Refusal.RangeOffReference
            : ICuratedVault.Refusal.None;
    }

    /// @dev The floor is the venues' own best exact-size quote less the shortfall the curator
    /// accepts, capped by the deployment. It is refused outright when it sits further below the
    /// reference mid than the deployment allows: a size the venues only take at a discount is not
    /// a rebalance.
    function _swapBound(
        ICuratedVault.RebalanceIntent calldata intent,
        Limits memory limits,
        ICuratedVault.Check memory result,
        IPriceReference.Quote memory best
    ) private pure returns (ICuratedVault.Refusal) {
        if (best.venue == address(0) || best.quotes < limits.minSwapQuotes) {
            return ICuratedVault.Refusal.NoSwapQuote;
        }

        uint256 shortfall =
            intent.maxShortfallBps < limits.shortfallCeilingBps ? intent.maxShortfallBps : limits.shortfallCeilingBps;
        result.swapVenue = best.venue;
        result.swapQuote = best.amountOut;
        result.swapFloor = floorOf(best.amountOut, shortfall);

        uint256 atMid = valueAtMid(intent.swapAmountIn, result.refMid, intent.swapZeroForOne == limits.baseIsCurrency0);
        uint256 lowestFloor = floorOf(atMid, limits.swapLossCeilingBps);
        if (result.swapFloor < lowestFloor) return ICuratedVault.Refusal.QuoteOffReference;

        // The venues to fall back on when the best does not fill. A quote that is not honoured is
        // not the market's, so each is held to its own quote less the same shortfall, and to the
        // same distance from the reference mid.
        for (uint256 i; i < 2; ++i) {
            uint256 floor = floorOf(best.nextAmountsOut[i], shortfall);
            if (best.nextVenues[i] == address(0) || floor < lowestFloor) break;
            result.swapNextVenues[i] = best.nextVenues[i];
            result.swapNextQuotes[i] = best.nextAmountsOut[i];
            result.swapNextFloors[i] = floor;
        }
        return ICuratedVault.Refusal.None;
    }

    //-----------------//
    // Position maths  //
    //-----------------//

    /// @notice Whether `signature` is `signer`'s over `digest` (ECDSA, or ERC-1271 for a contract).
    function isValidSignature(address signer, bytes32 digest, bytes calldata signature) external view returns (bool) {
        return SignatureChecker.isValidSignatureNow(signer, digest, signature);
    }

    /// @notice The pool sqrt price that equals a reference mid, zero when it cannot be represented.
    function referenceSqrtPriceX96(uint256 refMid, bool baseIsCurrency0) external pure returns (uint160) {
        return ReferencePrice.toSqrtPriceX96(refMid, baseIsCurrency0);
    }

    /// @notice The most liquidity `amount0` and `amount1` buy in `[lower, upper]` at `sqrtPriceX96`,
    /// rounded down and capped at the most a pool takes in one call.
    /// @dev Never reverts for a valid range. Inside the range the smaller of the two sides counts,
    /// so a side that alone would buy more than 128 bits of liquidity (a price one unit from an
    /// end of the range does that) saturates instead of failing the other.
    function liquidityForAmounts(uint160 sqrtPriceX96, int24 lower, int24 upper, uint256 amount0, uint256 amount1)
        external
        pure
        returns (uint128)
    {
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(lower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(upper);
        uint256 liquidity;
        if (sqrtPriceX96 <= sqrtLower) {
            liquidity = _liquidityForAmount0(sqrtLower, sqrtUpper, amount0);
        } else if (sqrtPriceX96 < sqrtUpper) {
            liquidity = _liquidityForAmount0(sqrtPriceX96, sqrtUpper, amount0);
            uint256 liquidity1 = _liquidityForAmount1(sqrtLower, sqrtPriceX96, amount1);
            if (liquidity1 < liquidity) liquidity = liquidity1;
        } else {
            liquidity = _liquidityForAmount1(sqrtLower, sqrtUpper, amount1);
        }
        return liquidity > MAX_LIQUIDITY ? MAX_LIQUIDITY : uint128(liquidity);
    }

    /// @dev `amount0 * sqrtA * sqrtB / (sqrtB - sqrtA)`, for `sqrtA < sqrtB`.
    function _liquidityForAmount0(uint160 sqrtA, uint160 sqrtB, uint256 amount0) private pure returns (uint256) {
        return _mulDivSaturating(amount0, FullMath.mulDiv(sqrtA, sqrtB, Q96), sqrtB - sqrtA);
    }

    /// @dev `amount1 / (sqrtB - sqrtA)`, for `sqrtA < sqrtB`.
    function _liquidityForAmount1(uint160 sqrtA, uint160 sqrtB, uint256 amount1) private pure returns (uint256) {
        return _mulDivSaturating(amount1, Q96, sqrtB - sqrtA);
    }

    /// @dev `x * y / d` rounded down, or `type(uint256).max` when it does not fit 256 bits. `d` is not zero.
    function _mulDivSaturating(uint256 x, uint256 y, uint256 d) private pure returns (uint256) {
        unchecked {
            // The high word of the 512-bit product, as in FullMath: the quotient fits when it is below `d`.
            uint256 mm = mulmod(x, y, type(uint256).max);
            uint256 low = x * y;
            uint256 high = mm - low - (mm < low ? 1 : 0);
            if (high >= d) return type(uint256).max;
        }
        return FullMath.mulDiv(x, y, d);
    }

    /// @notice The principal of `liquidity` in `[lower, upper]` at `sqrtPriceX96`, rounded down.
    /// @dev The pool's own arithmetic, which holds for any range and price a pool can have. The
    /// product of two sqrt prices does not fit 256 bits once their ticks add up to 887,272.
    function amountsForLiquidity(uint160 sqrtPriceX96, int24 lower, int24 upper, uint128 liquidity)
        external
        pure
        returns (uint256 amount0, uint256 amount1)
    {
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(lower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(upper);
        if (sqrtPriceX96 <= sqrtLower) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtLower, sqrtUpper, liquidity, false);
        } else if (sqrtPriceX96 < sqrtUpper) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtPriceX96, sqrtUpper, liquidity, false);
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtLower, sqrtPriceX96, liquidity, false);
        } else {
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtLower, sqrtUpper, liquidity, false);
        }
    }

    //-------//
    // Swap  //
    //-------//

    /// @notice Sells the intent's amount to the venue that quoted it best, then to the next best,
    /// until one fills at its own floor. At most three venues.
    /// @dev Runs as the vault (delegatecall). Each attempt is a call the vault makes to itself, so
    /// one that fails is undone on its own: the tokens sent, and anything the venue did. Reverts
    /// with the best venue's failure when none fills.
    /// @return received The increase of the vault's balance of the bought token.
    function swapAny(ICuratedVault.RebalanceIntent calldata intent, ICuratedVault.Check memory result)
        external
        returns (uint256 received)
    {
        bytes memory failure;
        for (uint256 i; i < 3; ++i) {
            (address venue, uint256 quote, uint256 floor) = i == 0
                ? (result.swapVenue, result.swapQuote, result.swapFloor)
                : (result.swapNextVenues[i - 1], result.swapNextQuotes[i - 1], result.swapNextFloors[i - 1]);
            if (venue == address(0)) break;
            try ICuratedVault(address(this))
                .swapAttempt(venue, intent.swapZeroForOne, intent.swapAmountIn, floor, result.refSqrtPriceX96) returns (
                uint256 received_
            ) {
                emit InventorySwapped(
                    result.intentHash, venue, intent.swapZeroForOne, intent.swapAmountIn, received_, quote, floor
                );
                return received_;
            } catch (bytes memory reason) {
                if (i == 0) failure = reason;
            }
        }
        assembly ("memory-safe") {
            revert(add(failure, 0x20), mload(failure))
        }
    }

    /// @notice One attempt: sells `amountIn` to `venue` and requires at least `floor` back, and the
    /// pool's price still within the deployment's distance of the reference afterwards.
    /// @dev Runs as the vault (delegatecall). Push payment, as the venues expect. The venue's return
    /// value is ignored: what counts is what the vault's balances did. The vault's liquidity is
    /// out of the pool during the call, so the pool's price moves for nothing: it is measured
    /// again before any liquidity goes back.
    /// @return received The increase of the vault's balance of the bought token.
    function swap(
        address venue,
        bool zeroForOne,
        uint256 amountIn,
        uint256 floor,
        uint160 refSqrtPriceX96,
        Limits memory limits
    ) external returns (uint256 received) {
        (address tokenIn, address tokenOut) =
            zeroForOne ? (limits.token0, limits.token1) : (limits.token1, limits.token0);
        uint256 inBefore = IERC20(tokenIn).balanceOf(address(this));
        uint256 outBefore = IERC20(tokenOut).balanceOf(address(this));

        IERC20(tokenIn).safeTransfer(venue, amountIn);
        IPropAMM(venue).swap(tokenIn, tokenOut, amountIn, floor, address(this), block.timestamp);

        uint256 inAfter = IERC20(tokenIn).balanceOf(address(this));
        uint256 outAfter = IERC20(tokenOut).balanceOf(address(this));
        if (inAfter + amountIn < inBefore) revert ICuratedVault.SwapOverspent();
        received = outAfter > outBefore ? outAfter - outBefore : 0;
        if (received < floor) revert ICuratedVault.SwapShortfall(received, floor);

        (uint160 sqrtPriceX96,,,) = limits.manager.getSlot0(limits.poolId);
        if (ReferencePrice.deviationBps(sqrtPriceX96, refSqrtPriceX96) > limits.poolDeviationCeilingBps) {
            revert ICuratedVault.PoolPriceMoved();
        }
    }
}
