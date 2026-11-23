// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {RecenteringVaultHook} from "./RecenteringVaultHook.sol";
import {AggregatorLib} from "./libraries/AggregatorLib.sol";

/// @title AggregatorVaultHook
/// @notice The recentering vault with a swap path: a swap of the vault's pool trades with the
/// makers behind the vault's price reference, from inside `beforeSwap`.
///
/// One price path. The vault's `BlockReference` gives the swap path the same reading of the block
/// that `recenter` and the curator's intents use, and whichever of them comes first in a block
/// takes it. A swap that comes first sells a dust amount of its input to every maker before the
/// reference is read. A swap without a reading of its own block reverts `NoFreshPrice`: the
/// pool's liquidity is never a fallback for a missing price.
///
/// The pool's liquidity, which is the vault's position, trades only when the pool's price is
/// already on the side of that reading's mid the swap moves it towards, so it never trades through
/// the mid. Everything else goes to the makers. See `AggregatorLib`.
///
/// `recenter` differs from the recentering vault's in one rule. Swaps of this pool leave its
/// price on the far side of the mid and nothing trades it back, so a recentre does not ask the
/// pool's price to be near the reference. It removes the position, moves the empty pool's price to
/// the block's reading, and places the new range around it. No liquidity is ever placed between a
/// pushed price and the reference, which is what that rule guards against. The other checks stand:
/// a reading of this block, the rate limit, the drift.
///
/// Depositors are paid `lpShareBps` of what the makers pay, donated to the position in the swap.
///
/// Only swaps of an exact input are filled. A swap that names its output reverts.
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
    /// @notice What the swap path is deployed with.
    /// @param lpShareBps See `lpShareBps`.
    /// @param legGas See `legGas`.
    /// @param dust0 See `dust0`. Same for `dust1`.
    struct Aggregation {
        uint256 lpShareBps;
        uint256 legGas;
        uint256 dust0;
        uint256 dust1;
    }

    /// @notice The most `lpShareBps` can be.
    uint256 public constant MAX_LP_SHARE_BPS = 2;

    /// @notice The depositors' share of what the makers pay in a swap, in basis points, fixed at
    /// deployment. It is taken from the swapper's output and donated to the vault's position.
    uint256 public immutable lpShareBps;
    /// @notice Gas given to each maker leg, fixed at deployment, so a maker that burns gas cannot
    /// take the swap's.
    uint256 public immutable legGas;
    /// @notice What the first swap of a block sells to each maker before the reference is read,
    /// when the swap sells currency0. Fixed at deployment.
    uint256 public immutable dust0;
    /// @notice The same, when the swap sells currency1.
    uint256 public immutable dust1;

    error InvalidAggregation();

    constructor(Params memory p, int24 recenterHalfWidth_, int24 recenterMinDrift_, Aggregation memory a)
        RecenteringVaultHook(p, recenterHalfWidth_, recenterMinDrift_)
    {
        // A read that may store starts with `minReadGas` left. When that is at least a leg's gas
        // and the 64th its call keeps back, every dust leg before the read had its full
        // allowance: a swap sent with little gas cannot have the reading formed from fewer makers.
        if (
            a.lpShareBps > MAX_LP_SHARE_BPS || a.legGas == 0 || a.dust0 == 0 || a.dust1 == 0
                || blockReference.minReadGas() < a.legGas * 64 / 63
        ) revert InvalidAggregation();
        (lpShareBps, legGas, dust0, dust1) = (a.lpShareBps, a.legGas, a.dust0, a.dust1);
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
        (int128 specified, int128 unspecified) = AggregatorLib.fill(
            AggregatorLib.Config({
                manager: poolManager,
                blockReference: blockReference,
                lpShareBps: lpShareBps,
                legGas: legGas,
                dust0: dust0,
                dust1: dust1,
                tickLower: _position.tickLower,
                tickUpper: _position.tickUpper
            }),
            key,
            sender,
            params
        );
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
}
