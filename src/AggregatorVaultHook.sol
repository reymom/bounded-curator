// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {RecenteringVaultHook} from "./RecenteringVaultHook.sol";
import {AggregatorLib} from "./libraries/AggregatorLib.sol";
import {RecenterLib} from "./libraries/RecenterLib.sol";

/// @title AggregatorVaultHook
/// @notice The recentering vault with a swap path: a swap of the vault's pool trades with the
/// makers behind the vault's price reference, from inside `beforeSwap`.
///
/// One price path. The vault's `BlockReference` gives the swap path the same reading of the block
/// that `recenter` and the curator's intents use, and whichever of them comes first in a block
/// takes it. A swap sells a dust amount of its input to every maker before the reference is read
/// whenever the block's reading was not taken after such a wake: a reading stored by a plain read,
/// or by a recentre, is replaced by the swap's. The wake runs inside the block reference's lock.
/// A swap without a reading of its own block reverts `NoFreshPrice`: the pool's liquidity is never
/// a fallback for a missing price.
///
/// The pool's liquidity, which is the vault's position, trades only on a reading taken after a
/// wake of every maker, and only when the pool's price is already on the side of that reading's
/// mid the swap moves it towards, so it never trades through the mid. Everything else goes to the
/// makers. See `AggregatorLib`.
///
/// `recenter` differs from the recentering vault's in one rule. Swaps of this pool leave its
/// price on the far side of the mid and nothing trades it back, so a recentre does not ask the
/// pool's price to be near the reference. It removes the position, moves the empty pool's price to
/// the block's reading, and places the new range around it. No liquidity is ever placed between a
/// pushed price and the reference, which is what that rule guards against. The other checks stand:
/// a reading of this block, the rate limit, the drift.
///
/// Depositors are paid a fixed share of what the makers pay, at most 2 basis points, donated to the position in the swap.
///
/// Only swaps of an exact input are filled. A swap that names its output reverts, and
/// `getIndicativeQuote` returns zero for it.
///
/// For routers it has the four views of Uniswap's URC-4 (`IALFHook`): `isLive`,
/// `getIndicativeQuote`, `maxGas` and `swapToPrice`, which is not supported and returns zeros.
///
/// `getProtocolFee` opts the pool into Uniswap's protocol fee at the rate of the pool with the
/// same currencies, fee and tick spacing and no hook. The PoolManager charges the protocol fee it
/// holds for this pool on the part of a swap the position fills; the makers' part does not pass
/// through the PoolManager's swap and pays none.
///
/// @dev Hook permissions: those of the vault, plus `beforeSwap` and `beforeSwapReturnDelta`.
///
/// The swap path is `AggregatorLib`, linked at deployment and run by delegatecall. The vault's lock
/// is held for the whole of `beforeSwap`: a maker called during a swap cannot deposit, withdraw,
/// rebalance, recentre or swap this pool.
contract AggregatorVaultHook is RecenteringVaultHook {
    using SafeERC20 for IERC20;

    /// @notice What the swap path is deployed with. Nobody can change it.
    /// @param lpShareBps The depositors' share of what the makers pay in a swap, in basis points:
    /// 2 at most. It is taken from the swapper's output and donated to the vault's position.
    /// @param legGas Gas given to each maker leg, so a maker that burns gas cannot take the swap's.
    /// @param dust0 What the first swap of a block sells to each maker before the reference is
    /// read, when the swap sells currency0. Same for `dust1` and currency1.
    /// @param recenterPoolBound Ticks between the pool's price and the reading beyond which
    /// `recenter` is due on that alone, whether or not the range would change. At least one.
    /// @param maxRecenterMoveBps The most one `recenter` may move the range's centre, in basis points
    /// of price: a recentre that would move it further reverts. The curator's rebalances are not
    /// bound by it. At least one.
    struct Aggregation {
        uint256 lpShareBps;
        uint256 legGas;
        uint256 dust0;
        uint256 dust1;
        uint256 recenterPoolBound;
        uint256 maxRecenterMoveBps;
    }

    /// @dev The most `lpShareBps` can be.
    uint256 internal constant MAX_LP_SHARE_BPS = 2;

    /// @dev The four values of `Aggregation`, packed by `AggregatorLib.pack`.
    uint256 internal immutable _aggregation;

    error InvalidAggregation();

    constructor(Params memory p, int24 recenterHalfWidth_, int24 recenterMinDrift_, Aggregation memory a)
        RecenteringVaultHook(p, recenterHalfWidth_, recenterMinDrift_)
    {
        // A read that may store starts with `minReadGas` left. When that is at least a sale's gas
        // and the 64th its call keeps back, every dust sale before the read had its full
        // allowance: a swap sent with little gas cannot have the reading formed from fewer makers.
        // The same holds for a maker leg's gas.
        uint256 minReadGas = blockReference.minReadGas();
        // The dust of the base token and of the quote token must be what makes a wake count.
        (uint256 baseDust, uint256 quoteDust) =
            blockReference.base() == Currency.unwrap(p.currency0) ? (a.dust0, a.dust1) : (a.dust1, a.dust0);
        if (
            a.lpShareBps > MAX_LP_SHARE_BPS || a.legGas == 0 || a.dust0 == 0 || a.dust1 == 0 || a.recenterPoolBound == 0
                || a.maxRecenterMoveBps == 0 || minReadGas < a.legGas * 64 / 63
                || minReadGas < blockReference.WAKE_GAS() * 64 / 63 || baseDust < blockReference.minWakeBase()
                || quoteDust < blockReference.minWakeQuote()
        ) revert InvalidAggregation();
        // The block reference sells the dust of a wake from the vault's balance.
        IERC20(Currency.unwrap(p.currency0)).forceApprove(address(blockReference), type(uint256).max);
        IERC20(Currency.unwrap(p.currency1)).forceApprove(address(blockReference), type(uint256).max);
        _aggregation =
            AggregatorLib.pack(a.lpShareBps, a.legGas, a.dust0, a.dust1, a.recenterPoolBound, a.maxRecenterMoveBps);
    }

    /// @notice What the swap path was deployed with, in one word. `AggregatorLib.unpack` gives the
    /// values of `Aggregation` back.
    function aggregation() external view returns (uint256) {
        return _aggregation;
    }

    //-------------------//
    // Hook permissions  //
    //-------------------//

    /// @notice The callbacks this hook has, which are the ones its address carries: the vault's,
    /// `beforeSwap` and its return delta.
    function getHookPermissions() public pure override returns (Hooks.Permissions memory permissions) {
        permissions.beforeInitialize = true;
        permissions.beforeAddLiquidity = true;
        permissions.beforeSwap = true;
        permissions.beforeSwapReturnDelta = true;
    }

    //-----------//
    // Recentre  //
    //-----------//

    /// @dev A recentre of this vault executes at any distance of the pool's price from the
    /// reference, because it does not place liquidity at that price: see `_afterRemoval`.
    function _recenterPoolCeilingBps() internal pure override returns (uint256) {
        return type(uint256).max;
    }

    /// @dev A recentre is also due when the pool's price is further than `recenterPoolBound` ticks
    /// from the reading: a swap's price moves are the position's own, but nothing else brings the
    /// pool back to the reference.
    function _recenterPoolBound() internal view override returns (uint256) {
        return uint24(_aggregation >> 216);
    }

    /// @dev One recentre moves the range's centre `maxRecenterMoveBps` at most. A reference that
    /// moved further than that, which a quorum of makers can make it do in one reading, is the
    /// curator's to follow.
    function _checkRecenterMove(int24 lower, int24 upper, int24 tickLower_, int24 tickUpper_) internal view override {
        uint256 moveBps = RecenterLib.moveBps(lower, upper, tickLower_, tickUpper_);
        if (moveBps > uint16(_aggregation >> 240)) revert RecenterTooFar(moveBps);
    }

    /// @dev With the position removed the pool is empty: the vault is its only liquidity
    /// provider. The pool's price is moved to the reference by a swap the vault makes itself,
    /// which trades nothing and skips `beforeSwap`, and the new range is placed around that price.
    function _afterRemoval(Recentre memory move) internal override {
        poolManager.unlock(abi.encode(move.refSqrtPriceX96));
    }

    /// @dev The vault's unlocks, and the one above: all in the libraries, which run as the vault.
    function unlockCallback(bytes calldata data) external override onlyPoolManager returns (bytes memory) {
        return AggregatorLib.unlocked(_position, poolManager, poolKey(), totalSupply(), data);
    }

    //-------//
    // Swap  //
    //-------//

    function _beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        internal
        override
        nonReentrant
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        (int128 specified, int128 unspecified) = AggregatorLib.fill(_config(), key, sender, params);
        return (this.beforeSwap.selector, toBeforeSwapDelta(specified, unspecified), 0);
    }

    /// @notice One maker leg of a swap. Only this contract calls it, so that a leg that fails is
    /// undone on its own.
    function makerLeg(address venue, Currency currencyIn, Currency currencyOut, uint256 amountIn, uint256 minAmountOut)
        external
        returns (uint256)
    {
        if (msg.sender != address(this)) revert OnlySelf();
        return AggregatorLib.leg(poolManager, venue, currencyIn, currencyOut, amountIn, minAmountOut);
    }

    //---------------//
    // Protocol fee  //
    //---------------//

    /// @notice The protocol fee this hook accepts for its pool: the one the PoolManager holds for
    /// the pool with the same currencies, fee and tick spacing and no hook. The two directions
    /// packed, each in hundredths of a basis point, as the PoolManager keeps a protocol fee. Zero
    /// for any other pool.
    function getProtocolFee(PoolKey calldata key) external view returns (uint24) {
        return AggregatorLib.hooklessProtocolFee(poolManager, poolId, key);
    }

    //----------------------//
    // For routers (URC-4)  //
    //----------------------//

    /// @notice Whether the pool has liquidity in range and the block reference stored a reading
    /// within the last 300 blocks. A coarse signal: a swap needs a reading of its own block.
    function isLive() external view returns (bool) {
        return AggregatorLib.live(_config(), poolId);
    }

    /// @notice A non-binding estimate of what an exact-input swap pays, from the last stored
    /// reading, which may be up to 300 blocks old, and the pool's own arithmetic. Zero for a swap
    /// that names its output, which this hook does not fill, for another pool and without a
    /// recent reading. See `AggregatorLib.indicativeQuote`.
    function getIndicativeQuote(PoolKey calldata key, bool zeroForOne, int256 amountSpecified, bytes calldata)
        external
        view
        returns (uint256)
    {
        return AggregatorLib.indicativeQuote(_config(), poolId, key, zeroForOne, amountSpecified);
    }

    /// @notice The gas `getIndicativeQuote` is declared to use: measured, and half as much again.
    function maxGas() external pure returns (uint32) {
        return AggregatorLib.QUOTE_GAS;
    }

    /// @notice Not supported: zero and zero, as the interface allows.
    function swapToPrice(PoolKey calldata, bool, int256, uint160, bytes calldata)
        external
        pure
        returns (uint256, uint256)
    {
        return (0, 0);
    }

    function _config() internal view returns (AggregatorLib.Vault memory) {
        return AggregatorLib.Vault(poolManager, blockReference, _aggregation, _position.tickLower, _position.tickUpper);
    }
}
