// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IPropAMM} from "../interfaces/IPropAMM.sol";

/// @title MakerWake
/// @notice Small sales to proprietary-AMM makers ahead of a read of their prices.
///
/// A builder that lands a maker's quote only for transactions that trade against it places the
/// quote before such a transaction. A sale to each maker makes the transaction their taker, so a
/// reference read after the sales sees the makers' prices of this block. Measured on mainnet, 19 Nov
/// 2026: with such sales the reference formed in every Titan-built block probed, against one
/// transaction in twenty that only read.
/// @dev The caller of the contract that inherits this pays every sale from its own balance and
/// receives what the makers pay. Each sale is a gas-capped call the contract makes to itself, so a
/// sale that fails is undone on its own and skipped.
abstract contract MakerWake {
    using SafeERC20 for IERC20;

    /// @dev Gas for one sale to a maker, so one that burns gas cannot take the transaction's.
    uint256 public constant WAKE_GAS = 500_000;

    error OnlySelf();
    /// @notice A call out left a balance open at the PoolManager that was not there before.
    error ForeignDelta();
    /// @notice A maker delivered less than the caller accepts.
    error WakeShortfall(uint256 amountOut);

    /// @notice One sale of a wake. Only this contract calls it, so that a failing sale is undone on
    /// its own.
    /// @dev The payer is always the caller of the wake: this contract passes it, nobody else can.
    /// @return received What the payer's balance of `tokenOut` rose by.
    function sellToVenue(
        address payer,
        address venue,
        address tokenIn,
        address tokenOut,
        uint256 amount,
        uint256 minAmountOut
    ) external returns (uint256 received) {
        if (msg.sender != address(this)) revert OnlySelf();
        uint256 before = IERC20(tokenOut).balanceOf(payer);
        uint256 deltas = _deltaCount();
        IERC20(tokenIn).safeTransferFrom(payer, venue, amount);
        IPropAMM(venue).swap(tokenIn, tokenOut, amount, minAmountOut, payer, block.timestamp);
        // A venue's own `minAmountOut` check is its word; the balance is the fact.
        received = IERC20(tokenOut).balanceOf(payer) - before;
        if (received < minAmountOut) revert WakeShortfall(received);
        // While a PoolManager is unlocked a venue can also leave a balance open in its own name,
        // which would revert the unlock at its end. The sale is undone instead.
        if (_deltaCount() != deltas) revert ForeignDelta();
    }

    /// @dev The number of non-zero balances open at the PoolManager this contract guards a sale
    /// against, zero when it guards none.
    function _deltaCount() internal view virtual returns (uint256) {
        return 0;
    }

    /// @dev Sells `amount` of `tokenIn` to each of `venues` in turn, paid by the caller, who accepts
    /// no less than `minAmountOut` of `tokenOut` from each. A sale that fails is skipped.
    /// @return wokenMask Bit i is set when the sale to `venues[i]` filled.
    /// @return paid What the makers paid the caller in all.
    function _wake(address[] memory venues, address tokenIn, address tokenOut, uint256 amount, uint256 minAmountOut)
        internal
        returns (uint256 wokenMask, uint256 paid)
    {
        uint256 n = venues.length;
        for (uint256 i; i < n; ++i) {
            try this.sellToVenue{gas: WAKE_GAS}(
                msg.sender, venues[i], tokenIn, tokenOut, amount, minAmountOut
            ) returns (
                uint256 received
            ) {
                wokenMask |= 1 << i;
                paid += received;
            } catch {}
        }
    }
}
