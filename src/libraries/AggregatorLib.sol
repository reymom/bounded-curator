// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {BlockReference} from "../BlockReference.sol";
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
/// makers behind the price reference, from inside `beforeSwap`.
/// @dev Deployed once and called by the vault through delegatecall (its external functions), which
/// keeps the vault under the contract size limit. Inside them `address(this)` is the vault and the
/// PoolManager sees the vault as the caller.
library AggregatorLib {
    using TransientStateLibrary for IPoolManager;

    /// @notice What the vault fixed at deployment, as the library needs it.
    /// @param legGas Gas given to each maker leg.
    struct Config {
        IPoolManager manager;
        BlockReference blockReference;
        uint256 legGas;
    }

    /// @dev Token amounts in a v4 pool fit a signed 128-bit balance change.
    uint256 internal constant MAX_AMOUNT = uint256(uint128(type(int128).max));

    /// @notice The hook's part of a swap, as Uniswap's aggregator hooks report it.
    /// @dev The event of `IAggregatorHook` in Uniswap's v4-hooks-public (MIT), commit c45509f,
    /// src/aggregator-hooks/interfaces/IAggregatorHook.sol.
    /// @param amount0 The swapper's balance change in currency0 from the hook's part: negative when
    /// paid. Same for `amount1`.
    /// @param swapFee The fee on the hook's part, in hundredths of a basis point.
    event HookSwap(PoolId indexed poolId, address indexed sender, int256 amount0, int256 amount1, uint24 swapFee);

    /// @notice The block has no reading of the price reference and one does not form.
    error NoFreshPrice();
    /// @notice The swap names its output. Only swaps of an exact input are filled.
    error ExactOutputNotSupported();
    error AmountTooLarge();
    /// @notice No maker filled the part of the swap that was theirs.
    error NoMakerFill();
    /// @notice A maker left the vault's balance at the PoolManager other than a leg does: the
    /// input taken, at least `minAmountOut` of the output paid in.
    error LegShortfall(uint256 paid, uint256 minAmountOut);

    /// @notice Fills an exact-input swap with the maker that quotes its size best.
    /// @dev Runs inside `beforeSwap`, with the PoolManager unlocked by the swapper. What it returns
    /// closes the vault's balance at the PoolManager: the input the makers took, the output they
    /// paid in.
    /// @param sender The swapper, as the PoolManager names it.
    /// @return specified The input the hook's part took, which the PoolManager takes off the swap.
    /// @return unspecified The output the hook's part owes the swapper, negative.
    function fill(Config memory c, PoolKey calldata key, address sender, SwapParams calldata params)
        external
        returns (int128 specified, int128 unspecified)
    {
        if (params.amountSpecified >= 0) revert ExactOutputNotSupported();
        uint256 amountIn = uint256(-params.amountSpecified);
        if (amountIn > MAX_AMOUNT) revert AmountTooLarge();
        (Currency currencyIn, Currency currencyOut) =
            params.zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);

        (bool ok,, IPriceReference.Quote memory best,) =
            c.blockReference.readWithQuote(Currency.unwrap(currencyIn), amountIn);
        if (!ok) revert NoFreshPrice();
        if (best.venue == address(0)) revert NoMakerFill();

        uint256 paid = IMakerLeg(address(this)).makerLeg{gas: c.legGas}(
            best.venue, currencyIn, currencyOut, amountIn, best.amountOut
        );

        // The construction of the return delta follows `_innerBeforeSwap` of `BaseAggregatorHook`
        // in Uniswap's v4-hooks-public (MIT), commit c45509f,
        // src/aggregator-hooks/BaseAggregatorHook.sol: the specified side cancels what the hook
        // filled, the unspecified side is what it owes for it.
        specified = int128(uint128(amountIn));
        unspecified = -int128(uint128(paid));
        (int256 amount0, int256 amount1) =
            params.zeroForOne ? (-int256(amountIn), int256(paid)) : (int256(paid), -int256(amountIn));
        emit HookSwap(key.toId(), sender, amount0, amount1, 0);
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
        if (
            paid < minAmountOut || paid > MAX_AMOUNT
                || manager.currencyDelta(address(this), currencyIn) != inBefore - int256(amountIn)
        ) revert LegShortfall(paid, minAmountOut);
    }
}
