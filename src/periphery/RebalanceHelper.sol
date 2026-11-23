// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";

import {BlockReference} from "../BlockReference.sol";
import {CuratedVaultHook} from "../CuratedVaultHook.sol";
import {RecenteringVaultHook} from "../RecenteringVaultHook.sol";
import {ICuratedVault} from "../interfaces/ICuratedVault.sol";
import {IPriceReference} from "../interfaces/IPriceReference.sol";
import {ReferencePrice} from "../libraries/ReferencePrice.sol";
import {MakerWake} from "./MakerWake.sol";

/// @title RebalanceHelper
/// @notice Trades a vault's pool back towards the price reference and submits a curator intent, in
/// one transaction.
///
/// The vault executes no rebalance while its pool's price is further from the reference than the
/// deployment allows, which is at most the pool's fee. Arbitrage stops paying inside the fee, so a
/// pool often rests a few basis points off and a signed intent waits. Whoever submits the intent can
/// close that distance first. This contract does both: it reads the reference, swaps on the pool up
/// to a price limit derived from it, and then calls the vault's `rebalance`.
///
/// It is a caller of the vault like any other, with no role in it. The vault reads the reference
/// and the pool's price again and applies every check it has; when it refuses, the whole
/// transaction reverts and the trade with it. The only prices this contract can trade the pool to
/// lie between where the pool stands and the reference, so it cannot move the pool away from the
/// reference.
///
/// The caller pays for the trade and keeps what it buys. Where the pool is further off than its
/// fee the trade is arbitrage and pays; inside the fee it costs a little, which is the price of
/// having the rebalance execute now.
///
/// The `wake` variants first sell a small amount to each maker the caller names (see `MakerWake`),
/// so the reference the vault reads forms in this transaction. `wakeAndRecenter` does the same for
/// the `recenter` of a `RecenteringVaultHook`, with the sales going through the vault's
/// `BlockReference`, so the vault, the trade and the record all use the one reading they woke.
/// @dev Bound to one vault at deployment. Holds no tokens between calls. The caller approves this
/// contract for the token it may have to sell.
contract RebalanceHelper is IUnlockCallback, MakerWake {
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;

    uint256 internal constant BPS = 10_000;
    /// @dev sqrt(1e36): the scale of `_sqrtFactor`.
    uint256 internal constant SQRT_SCALE = 1e18;

    CuratedVaultHook public immutable vault;
    IPoolManager public immutable poolManager;
    IPriceReference public immutable priceReference;
    PoolId public immutable poolId;
    address public immutable base;
    address public immutable quote;

    /// @notice What to sell to which makers ahead of a rebalance, so that the transaction is a taker
    /// of each of them.
    /// @param venues The makers, in order. Bit i of the mask the wake returns stands for `venues[i]`.
    /// @param sellBase True to sell the reference's base token, false to sell its quote token.
    /// @param amount What each maker is sold.
    /// @param minAmountOut The least the caller accepts from each maker for `amount`.
    struct Wake {
        address[] venues;
        bool sellBase;
        uint256 amount;
        uint256 minAmountOut;
    }

    /// @notice The pool was traded towards the reference ahead of a rebalance.
    /// @param keeper Who paid `amountIn` and received `amountOut`.
    /// @param zeroForOne True when currency0 was sold for currency1.
    /// @param sqrtPriceX96 The pool's price after the trade.
    event TradedBack(
        address indexed keeper, bool zeroForOne, uint256 amountIn, uint256 amountOut, uint160 sqrtPriceX96
    );

    /// @notice Small sales went to the makers ahead of a rebalance.
    /// @param wokenMask Bit i is set when the sale to the i-th venue named filled.
    event Woken(address indexed keeper, uint256 wokenMask);

    /// @notice There is no reference in this block, so no price to trade towards and no rebalance.
    error NoReference();
    error OnlyPoolManager();

    constructor(CuratedVaultHook vault_) {
        vault = vault_;
        poolManager = vault_.poolManager();
        priceReference = vault_.priceReference();
        poolId = vault_.poolId();
        base = priceReference.base();
        quote = priceReference.quote();
    }

    /// @notice Trades the pool towards the reference, then executes `intent` on the vault.
    /// @dev Reverts with the vault's own error when the vault refuses the intent for any reason,
    /// and the trade is undone with it. When the pool is already within `targetDeviationBps` of
    /// the reference nothing is traded and this is a plain `rebalance`.
    /// @param intent The curator's intent, as `rebalance` takes it.
    /// @param signature The curator's signature over it.
    /// @param targetDeviationBps How far from the reference the trade may stop, on the side the
    /// pool is on. Zero trades to the reference itself. Anything above the vault's
    /// `poolDeviationCeilingBps` leaves the pool where the vault refuses.
    /// @param maxAmount0In The most currency0 the caller pays, when the pool has to be sold
    /// currency0 to reach the target. The swap stops there even short of the target, and then it
    /// is the vault that decides whether the pool is close enough.
    /// @param maxAmount1In The same for currency1, the other direction.
    /// @return zeroForOne Direction of the trade: true when currency0 was sold.
    /// @return amountIn What the caller paid, zero when nothing was traded.
    /// @return amountOut What the caller received.
    function tradeBackAndRebalance(
        ICuratedVault.RebalanceIntent calldata intent,
        bytes calldata signature,
        uint256 targetDeviationBps,
        uint256 maxAmount0In,
        uint256 maxAmount1In
    ) external returns (bool zeroForOne, uint256 amountIn, uint256 amountOut) {
        (zeroForOne, amountIn, amountOut) = _tradeBack(targetDeviationBps, maxAmount0In, maxAmount1In);
        vault.rebalance(intent, signature);
    }

    /// @notice Sells to the makers in `wake`, then executes `intent` on the vault.
    /// @dev A sale that fails is skipped and undone; the vault decides whether the reference
    /// formed. When the vault refuses, everything reverts, the sales with it.
    /// @return wokenMask Bit i is set when the sale to `wake.venues[i]` filled.
    function wakeAndRebalance(
        ICuratedVault.RebalanceIntent calldata intent,
        bytes calldata signature,
        Wake calldata wake
    ) external returns (uint256 wokenMask) {
        wokenMask = _wake(wake);
        vault.rebalance(intent, signature);
    }

    /// @notice `wakeAndRebalance` with the trade of `tradeBackAndRebalance` between the sales and
    /// the rebalance. The trade's price limit comes from the reference the sales woke.
    function wakeTradeBackAndRebalance(
        ICuratedVault.RebalanceIntent calldata intent,
        bytes calldata signature,
        Wake calldata wake,
        uint256 targetDeviationBps,
        uint256 maxAmount0In,
        uint256 maxAmount1In
    ) external returns (uint256 wokenMask, bool zeroForOne, uint256 amountIn, uint256 amountOut) {
        wokenMask = _wake(wake);
        (zeroForOne, amountIn, amountOut) = _tradeBack(targetDeviationBps, maxAmount0In, maxAmount1In);
        vault.rebalance(intent, signature);
    }

    /// @notice Recentres a `RecenteringVaultHook` in one transaction: the sales of `wake` through the
    /// vault's block reference, which stores the reading they wake; the trade of
    /// `tradeBackAndRebalance` towards that reading; then the vault's `recenter`.
    /// @dev For a vault whose reference is a `BlockReference`; on any other it reverts. When the
    /// block already has a reading nothing is sold, and the trade and the vault use that reading.
    /// The caller pays the sales and the trade and receives what they pay. When the vault refuses,
    /// everything reverts.
    /// @return wokenMask Bit i is set when the sale to `wake.venues[i]` filled.
    function wakeAndRecenter(Wake calldata wake, uint256 targetDeviationBps, uint256 maxAmount0In, uint256 maxAmount1In)
        external
        returns (uint256 wokenMask, bool zeroForOne, uint256 amountIn, uint256 amountOut)
    {
        BlockReference blockReference = BlockReference(address(priceReference));
        (bool stored,) = blockReference.stored();
        if (!stored && wake.venues.length != 0) wokenMask = _wakeThrough(blockReference, wake);
        (zeroForOne, amountIn, amountOut) = _tradeBack(targetDeviationBps, maxAmount0In, maxAmount1In);
        RecenteringVaultHook(address(vault)).recenter();
    }

    function _wake(Wake calldata wake) internal returns (uint256 wokenMask) {
        if (wake.venues.length == 0) return 0;
        (address tokenIn, address tokenOut) = wake.sellBase ? (base, quote) : (quote, base);
        (wokenMask,) = _wake(wake.venues, tokenIn, tokenOut, wake.amount, wake.minAmountOut);
        emit Woken(msg.sender, wokenMask);
    }

    /// @dev The block reference sells from its own caller, so the sales' tokens pass through this
    /// contract: taken from the caller first, and what was not sold handed back with what the makers
    /// paid.
    function _wakeThrough(BlockReference blockReference, Wake calldata wake) internal returns (uint256 wokenMask) {
        (IERC20 tokenIn, IERC20 tokenOut) =
            wake.sellBase ? (IERC20(base), IERC20(quote)) : (IERC20(quote), IERC20(base));
        uint256 inBefore = tokenIn.balanceOf(address(this));
        uint256 outBefore = tokenOut.balanceOf(address(this));
        uint256 total = wake.amount * wake.venues.length;
        tokenIn.safeTransferFrom(msg.sender, address(this), total);
        tokenIn.forceApprove(address(blockReference), total);
        (, BlockReference.BlockReading memory reading) =
            blockReference.wakeAndRead(wake.venues, wake.sellBase, wake.amount, wake.minAmountOut);
        wokenMask = reading.wokenMask;

        uint256 unsold = tokenIn.balanceOf(address(this)) - inBefore;
        if (unsold != 0) {
            tokenIn.forceApprove(address(blockReference), 0);
            tokenIn.safeTransfer(msg.sender, unsold);
        }
        uint256 paid = tokenOut.balanceOf(address(this)) - outBefore;
        if (paid != 0) tokenOut.safeTransfer(msg.sender, paid);
        emit Woken(msg.sender, wokenMask);
    }

    function _tradeBack(uint256 targetDeviationBps, uint256 maxAmount0In, uint256 maxAmount1In)
        internal
        returns (bool zeroForOne, uint256 amountIn, uint256 amountOut)
    {
        uint160 target;
        (zeroForOne, target) = _target(targetDeviationBps);
        uint256 maxAmountIn = zeroForOne ? maxAmount0In : maxAmount1In;
        if (target != 0 && maxAmountIn != 0) {
            (amountIn, amountOut) = abi.decode(
                poolManager.unlock(abi.encode(msg.sender, zeroForOne, maxAmountIn, target)), (uint256, uint256)
            );
            (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
            emit TradedBack(msg.sender, zeroForOne, amountIn, amountOut, sqrtPriceX96);
        }
    }

    /// @notice The price limit of the trade for a given reference price and pool price.
    /// @param refSqrtPriceX96 The reference, as a pool sqrt price.
    /// @param sqrtPriceX96 The pool's price.
    /// @return zeroForOne Direction of the trade towards the reference.
    /// @return target The price `targetDeviationBps` from the reference on the pool's side of it,
    /// rounded towards the reference. Zero when the pool is already that close.
    function targetFor(uint160 refSqrtPriceX96, uint160 sqrtPriceX96, uint256 targetDeviationBps)
        public
        pure
        returns (bool zeroForOne, uint160 target)
    {
        if (ReferencePrice.deviationBps(sqrtPriceX96, refSqrtPriceX96) <= targetDeviationBps) return (false, 0);
        zeroForOne = sqrtPriceX96 > refSqrtPriceX96;
        if (targetDeviationBps == 0) return (zeroForOne, refSqrtPriceX96);
        // The price is the square of the sqrt price: a factor of 1 +- d on the price is its root
        // here. Above the reference the root is rounded down, below it up: towards the reference.
        if (zeroForOne) {
            uint256 root = FixedPointMathLib.sqrt((BPS + targetDeviationBps) * 1e32);
            target = uint160(FullMath.mulDiv(refSqrtPriceX96, root, SQRT_SCALE));
        } else {
            uint256 square = (BPS - targetDeviationBps) * 1e32;
            // One above the floor, also when the square is exact (the deviations where 10_000 - d is a
            // perfect square, such as 1,351): `deviationBps` rounds the distance of a price below the
            // reference up, so a target exactly d away would be measured as d + 1.
            uint256 root = FixedPointMathLib.sqrt(square) + 1;
            target = uint160(FullMath.mulDivRoundingUp(refSqrtPriceX96, root, SQRT_SCALE));
        }
        // Rounding can only bring the target to the far side of the pool's price when the two are
        // a rounding error apart.
        if (zeroForOne ? target >= sqrtPriceX96 : target <= sqrtPriceX96) target = 0;
    }

    /// @dev Reads the reference, which calls its venues, and the pool's price after it.
    function _target(uint256 targetDeviationBps) internal returns (bool zeroForOne, uint160 target) {
        (bool ok, IPriceReference.Reading memory reading) = priceReference.tryRead();
        if (!ok) revert NoReference();
        uint160 refSqrtPriceX96 = vault.referenceSqrtPriceX96(reading.mid);
        if (refSqrtPriceX96 == 0) revert NoReference();
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        return targetFor(refSqrtPriceX96, sqrtPriceX96, targetDeviationBps);
    }

    /// @dev The swap, inside the PoolManager's lock: exact input of at most what the keeper allows,
    /// stopped at the target price. The keeper pays the input and receives the output.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        (address keeper, bool zeroForOne, uint256 maxAmountIn, uint160 target) =
            abi.decode(data, (address, bool, uint256, uint160));

        PoolKey memory key = vault.poolKey();
        BalanceDelta delta = poolManager.swap(key, SwapParams(zeroForOne, -int256(maxAmountIn), target), "");
        (int128 deltaIn, int128 deltaOut) =
            zeroForOne ? (delta.amount0(), delta.amount1()) : (delta.amount1(), delta.amount0());
        (Currency currencyIn, Currency currencyOut) =
            zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        uint256 amountIn = uint256(uint128(-deltaIn));
        uint256 amountOut = uint256(uint128(deltaOut));

        if (amountIn != 0) {
            poolManager.sync(currencyIn);
            IERC20(Currency.unwrap(currencyIn)).safeTransferFrom(keeper, address(poolManager), amountIn);
            poolManager.settle();
        }
        if (amountOut != 0) poolManager.take(currencyOut, keeper, amountOut);
        return abi.encode(amountIn, amountOut);
    }
}
