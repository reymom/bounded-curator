// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

import {BlockReference} from "./BlockReference.sol";
import {CuratedVaultHook} from "./CuratedVaultHook.sol";
import {PositionLib} from "./libraries/PositionLib.sol";
import {RebalanceLib} from "./libraries/RebalanceLib.sol";
import {RecenterLib} from "./libraries/RecenterLib.sol";

/// @title RecenteringVaultHook
/// @notice `CuratedVaultHook` with one more way to move the range: anyone can recentre the position
/// on the price reference, with no signature, once the reference has moved far enough from the
/// range's centre.
///
/// `recenter` takes no argument. The range it places is centred on the tick of this block's
/// reading, `recenterHalfWidth` ticks either side, both fixed at deployment, and it executes only
/// under the checks a curator intent passes: a reference in this block, the pool's price within
/// `poolDeviationCeilingBps` of it, the most rebalances in a block and the least time since the last
/// executed rebalance. It swaps no inventory: what does not fit the new range at the pool's price
/// stays idle.
///
/// The vault's price reference is a `BlockReference`. The vault, a keeper's helper and any other
/// contract in the block read the makers once and see the same reading. Curator intents execute
/// as in the base vault and read through it too; an intent that swaps still takes its quotes from
/// the venues when it executes.
///
/// What this does not stop:
/// - Anyone chooses when a due recentre executes. It is an executed rebalance: it takes a slot of
///   the block and starts `minRebalanceInterval`, ahead of any curator intent. `recenterMinDrift`
///   bounds how often that can happen: the reference has to have moved that far from the range's
///   centre first.
/// - The range follows this block's reading, which is the reference at the first read in the block
///   (see `BlockReference`). Whoever can move the makers' reference and the pool's price together
///   can have the range placed there, as with a curator intent, now without one, as often as the
///   rate limit and the drift allow: once per block, once per `minRebalanceInterval` when it is set,
///   and only after the reference has moved `recenterMinDrift` from the last range's centre.
/// - Without a swap, a recentre after a large move leaves part of the inventory idle until a
///   curator intent swaps it.
/// - It leaves the curator's nonce alone: an intent signed before a recentre still executes when
///   its checks pass.
contract RecenteringVaultHook is CuratedVaultHook {
    using StateLibrary for IPoolManager;

    /// @notice The vault's price reference, as the block reference it is.
    BlockReference public immutable blockReference;
    /// @notice Ticks either side of the centre of a range `recenter` places. A multiple of the tick
    /// spacing; twice it is at least `minRangeWidth`.
    int24 public immutable recenterHalfWidth;
    /// @notice Least distance, in ticks, between the reference's tick and the current range's centre
    /// for `recenter` to execute.
    int24 public immutable recenterMinDrift;

    /// @dev What the checks of a recentre found.
    struct Recentre {
        int24 lower;
        int24 upper;
        uint256 refMid;
        uint256 venuesUsed;
        uint256 poolDeviationBps;
        uint160 refSqrtPriceX96;
    }

    /// @notice Anyone recentred the position on the reference. No curator intent was involved.
    /// @param caller Who called `recenter`.
    /// @param refMid The reading the range was centred on (quote per base, 1e18 scale).
    /// @param poolDeviationBps Distance of the pool's price from the reference.
    /// @param poolSqrtPriceX96 The pool's price the liquidity was placed at.
    event Recentered(
        address indexed caller,
        uint256 refMid,
        int24 tickLower,
        int24 tickUpper,
        uint256 venuesUsed,
        uint256 poolDeviationBps,
        uint160 poolSqrtPriceX96,
        uint128 liquidity
    );

    error InvalidRecenter();
    /// @notice The recentre would move the range's centre further than this vault allows in one.
    /// @param moveBps How far it would move it, in basis points of price.
    error RecenterTooFar(uint256 moveBps);
    /// @notice The reference is closer than `recenterMinDrift` to the range's centre, or the range
    /// would not change.
    /// @param drift Distance between the reference's tick and the range's centre, rounded down.
    error RecenterNotDue(uint256 drift);

    /// @param recenterHalfWidth_ See `recenterHalfWidth`.
    /// @param recenterMinDrift_ See `recenterMinDrift`. Zero lets any recentre that changes the
    /// range through.
    constructor(Params memory p, int24 recenterHalfWidth_, int24 recenterMinDrift_) CuratedVaultHook(p) {
        // A reading's sqrt price is in the pair's pool order, which is this pool's when its
        // currencies are sorted, as the PoolManager requires.
        if (
            recenterHalfWidth_ <= 0 || recenterHalfWidth_ > TickMath.MAX_TICK || recenterHalfWidth_ % p.tickSpacing != 0
                || 2 * int256(recenterHalfWidth_) < p.minRangeWidth || recenterMinDrift_ < 0
                || !(p.currency0 < p.currency1)
        ) revert InvalidRecenter();
        blockReference = BlockReference(address(p.priceReference));
        if (address(blockReference.priceReference()) == address(0)) revert InvalidRecenter();
        recenterHalfWidth = recenterHalfWidth_;
        recenterMinDrift = recenterMinDrift_;
    }

    /// @notice The range `recenter` places for a reference at `refSqrtPriceX96`: centred on the usable
    /// tick nearest to the reference's, `recenterHalfWidth` either side.
    function recenterRange(uint160 refSqrtPriceX96) external view returns (int24 lower, int24 upper) {
        (lower, upper,,,) = RecenterLib.plan(refSqrtPriceX96, refSqrtPriceX96, tickSpacing, recenterHalfWidth, 0, 0);
    }

    /// @notice Moves the position to the range `recenterRange` gives for this block's reading.
    /// Anyone can call it.
    /// @dev Reverts `RebalanceRefused` with the curator path's reasons (`RateLimited`, `NoReference`,
    /// `InvalidRange`, `PoolOffReference`) and `RecenterNotDue` when the reference has not moved
    /// far enough.
    function recenter() external nonReentrant returns (int24 lower, int24 upper) {
        Recentre memory move = _checkRecenter();

        // Counted as the curator path counts an executed rebalance. The nonce is the curator's.
        if (_lastRebalanceBlock == block.number) {
            ++_rebalancesInBlock;
        } else {
            _lastRebalanceBlock = uint64(block.number);
            _rebalancesInBlock = 1;
            _lastRebalanceTime = uint64(block.timestamp);
        }

        poolManager.unlock(abi.encode(PositionLib.Action.Remove, ""));
        _afterRemoval(move);
        (_position.tickLower, _position.tickUpper) = (move.lower, move.upper);
        (uint160 placedAt, uint128 liquidity) =
            abi.decode(poolManager.unlock(abi.encode(PositionLib.Action.Add, "")), (uint160, uint128));

        emit Recentered(
            msg.sender, move.refMid, move.lower, move.upper, move.venuesUsed, move.poolDeviationBps, placedAt, liquidity
        );
        return (move.lower, move.upper);
    }

    /// @dev The rate limit first, before anything is read; then the reading, and the pool's price
    /// after it, as a curator intent reads them; then the range, the drift and the pool's distance.
    function _checkRecenter() internal returns (Recentre memory move) {
        if (!initialized) revert NotInitialized();
        if (
            (_lastRebalanceBlock == block.number && _rebalancesInBlock >= maxRebalancesPerBlock)
                || (_lastRebalanceTime != 0 && block.timestamp < uint256(_lastRebalanceTime) + minRebalanceInterval)
        ) revert RebalanceRefused(Refusal.RateLimited);

        (bool ok, BlockReference.BlockReading memory reading) = blockReference.read();
        if (!ok) revert RebalanceRefused(Refusal.NoReference);
        (move.refMid, move.venuesUsed, move.refSqrtPriceX96) = (reading.mid, reading.venuesUsed, reading.sqrtPriceX96);

        (int24 tickLower_, int24 tickUpper_) = (_position.tickLower, _position.tickUpper);
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        uint256 drift;
        uint256 poolTicks;
        (move.lower, move.upper, drift, move.poolDeviationBps, poolTicks) = RecenterLib.plan(
            reading.sqrtPriceX96, sqrtPriceX96, tickSpacing, recenterHalfWidth, tickLower_, tickUpper_
        );

        Refusal refusal = RebalanceLib.rangeRefusal(move.lower, move.upper, tickSpacing, minRangeWidth);
        if (refusal != Refusal.None) revert RebalanceRefused(refusal);
        if (
            (drift < uint256(int256(recenterMinDrift)) || (move.lower == tickLower_ && move.upper == tickUpper_))
                && poolTicks <= _recenterPoolBound()
        ) revert RecenterNotDue(drift);
        if (move.poolDeviationBps > _recenterPoolCeilingBps()) revert RebalanceRefused(Refusal.PoolOffReference);
        _checkRecenterMove(move.lower, move.upper, tickLower_, tickUpper_);
    }

    /// @dev Called with the range a recentre would place and the one it replaces, after the other
    /// checks. It reverts `RecenterTooFar` when the move is more than the vault allows. Nothing
    /// here.
    function _checkRecenterMove(int24 lower, int24 upper, int24 tickLower_, int24 tickUpper_) internal view virtual {}

    /// @dev The largest distance of the pool's price from the reference at which a recentre executes.
    function _recenterPoolCeilingBps() internal view virtual returns (uint256) {
        return poolDeviationCeilingBps;
    }

    /// @dev The distance, in ticks, of the pool's price from the reading beyond which a recentre is
    /// due even when the reference has not moved from the range's centre. None here.
    function _recenterPoolBound() internal view virtual returns (uint256) {
        return type(uint256).max;
    }

    /// @dev Runs between the removal of the position and its placement in the new range, with the
    /// pool empty. Nothing here.
    function _afterRemoval(Recentre memory move) internal virtual {}
}
