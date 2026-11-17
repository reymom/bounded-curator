// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {ICuratedVault} from "../interfaces/ICuratedVault.sol";

/// @title PositionLib
/// @notice The vault's one position and its idle balances: what happens inside the PoolManager's
/// lock for a deposit, a withdrawal and the two halves of a rebalance, and the arithmetic of a
/// position.
/// @dev Deployed once and called by the vault hook through delegatecall, which keeps the hook under
/// the contract size limit. It runs as the vault: the position is the vault's, the tokens it moves
/// are the vault's, and its state is the `State` the vault keeps in storage.
library PositionLib {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    /// @notice What the vault asks for inside the PoolManager's lock.
    enum Action {
        Deposit,
        Withdraw,
        Remove,
        Add
    }

    /// @notice The range of the vault's position and the tokens it holds outside it.
    /// @dev `idle0` and `idle1` are what the vault itself put aside: what a deposit paid towards
    /// them, the fees it collected, what a rebalance could not place, what a swap brought. They are
    /// the only idle tokens shares are priced on and paid from. Tokens somebody sends to the vault
    /// are in its balance and in neither number: they change nothing and belong to nobody.
    struct State {
        int24 tickLower;
        int24 tickUpper;
        uint256 idle0;
        uint256 idle1;
    }

    uint256 internal constant MINIMUM_SHARES = 1000;
    uint256 internal constant MINIMUM_FIRST_DEPOSIT = 1e6;
    uint256 internal constant Q96 = 1 << 96;
    /// @dev The most liquidity one `modifyLiquidity` call takes: its delta is an int128.
    uint128 internal constant MAX_LIQUIDITY = uint128(type(int128).max);

    //-----------------//
    // Inside the lock //
    //-----------------//

    /// @notice The vault's `unlockCallback`.
    /// @param supply The share supply. A withdrawal has burned its shares by now and carries the
    /// supply from before in its arguments.
    function callback(
        State storage position,
        IPoolManager manager,
        PoolKey memory key,
        uint256 supply,
        bytes calldata data
    ) external returns (bytes memory) {
        (Action action, bytes memory args) = abi.decode(data, (Action, bytes));
        if (action == Action.Deposit) return _deposit(position, manager, key, supply, args);
        if (action == Action.Withdraw) return _withdraw(position, manager, key, args);
        if (action == Action.Remove) return _remove(position, manager, key);
        return _add(position, manager, key);
    }

    /// @dev The caller's maxima and what a deposit takes, kept off the stack.
    struct Deposit {
        address payer;
        uint256 shares;
        uint256 amount0Max;
        uint256 amount1Max;
        uint256 amount0;
        uint256 amount1;
    }

    function _deposit(
        State storage position,
        IPoolManager manager,
        PoolKey memory key,
        uint256 supply,
        bytes memory args
    ) private returns (bytes memory) {
        Deposit memory d;
        (d.payer, d.shares, d.amount0Max, d.amount1Max) = abi.decode(args, (address, uint256, uint256, uint256));

        (uint256 liquidityDelta, uint256 toIdle0, uint256 toIdle1, bool first) =
            _depositParts(position, manager, key, supply, d.shares);

        if (liquidityDelta != 0) {
            // The cast reverts above `type(int128).max`: a deposit only ever adds liquidity, so
            // neither amount of the delta is positive.
            BalanceDelta delta = _modify(position, manager, key, liquidityDelta.toInt128());
            d.amount0 = uint256(uint128(-delta.amount0()));
            d.amount1 = uint256(uint128(-delta.amount1()));
        }
        if (d.amount0 + toIdle0 > d.amount0Max || d.amount1 + toIdle1 > d.amount1Max) {
            revert ICuratedVault.MaxAmountExceeded(d.amount0 + toIdle0, d.amount1 + toIdle1);
        }

        _settleFrom(manager, key.currency0, d.payer, d.amount0);
        _settleFrom(manager, key.currency1, d.payer, d.amount1);
        if (toIdle0 != 0) {
            IERC20(Currency.unwrap(key.currency0)).safeTransferFrom(d.payer, address(this), toIdle0);
            position.idle0 += toIdle0;
        }
        if (toIdle1 != 0) {
            IERC20(Currency.unwrap(key.currency1)).safeTransferFrom(d.payer, address(this), toIdle1);
            position.idle1 += toIdle1;
        }
        return abi.encode(d.amount0 + toIdle0, d.amount1 + toIdle1, first);
    }

    /// @dev What `shares` add to the position and to each idle balance, rounded up. Collects the
    /// position's fees first, so they belong to the supply that earned them.
    function _depositParts(
        State storage position,
        IPoolManager manager,
        PoolKey memory key,
        uint256 supply,
        uint256 shares
    ) private returns (uint256 liquidityDelta, uint256 toIdle0, uint256 toIdle1, bool first) {
        uint128 liquidity = _liquidity(position, manager, key);
        if (liquidity != 0) _collectFees(position, manager, key);
        (uint256 idle0, uint256 idle1) = (position.idle0, position.idle1);

        // A vault whose only shares are the locked ones, or one that holds nothing, starts over:
        // shares are liquidity. Whatever the locked shares were backed by is the new supply's.
        first = supply <= MINIMUM_SHARES || (liquidity == 0 && idle0 == 0 && idle1 == 0);
        if (first) {
            if (shares < MINIMUM_FIRST_DEPOSIT) revert ICuratedVault.FirstDepositTooSmall();
            liquidityDelta = shares;
        } else {
            liquidityDelta = FullMath.mulDivRoundingUp(liquidity, shares, supply);
            toIdle0 = FullMath.mulDivRoundingUp(idle0, shares, supply);
            toIdle1 = FullMath.mulDivRoundingUp(idle1, shares, supply);
        }
    }

    /// @dev The pro rata part of the idle balances and of the position, in kind, to the recipient.
    function _withdraw(State storage position, IPoolManager manager, PoolKey memory key, bytes memory args)
        private
        returns (bytes memory)
    {
        (address recipient, uint256 shares, uint256 supply) = abi.decode(args, (address, uint256, uint256));

        uint128 liquidity = _liquidity(position, manager, key);
        if (liquidity != 0) _collectFees(position, manager, key);

        uint256 amount0 = FullMath.mulDiv(position.idle0, shares, supply);
        uint256 amount1 = FullMath.mulDiv(position.idle1, shares, supply);
        if (amount0 != 0) {
            position.idle0 -= amount0;
            key.currency0.transfer(recipient, amount0);
        }
        if (amount1 != 0) {
            position.idle1 -= amount1;
            key.currency1.transfer(recipient, amount1);
        }

        uint256 liquidityDelta = FullMath.mulDiv(liquidity, shares, supply);
        if (liquidityDelta != 0) {
            BalanceDelta delta = _modify(position, manager, key, -int256(liquidityDelta));
            amount0 += _takeTo(manager, key.currency0, recipient, delta.amount0());
            amount1 += _takeTo(manager, key.currency1, recipient, delta.amount1());
        }
        return abi.encode(amount0, amount1);
    }

    /// @dev Sends what the PoolManager owes the vault for removed liquidity straight to `recipient`.
    function _takeTo(IPoolManager manager, Currency currency, address recipient, int128 owed)
        private
        returns (uint256 amount)
    {
        amount = uint256(uint128(owed));
        if (amount != 0) manager.take(currency, recipient, amount);
    }

    /// @dev Takes the whole position, with the fees it earned, into the idle balances.
    function _remove(State storage position, IPoolManager manager, PoolKey memory key) private returns (bytes memory) {
        uint128 liquidity = _liquidity(position, manager, key);
        if (liquidity != 0) {
            _resolve(position, manager, key, _modify(position, manager, key, -int256(uint256(liquidity))));
        }
        return "";
    }

    /// @dev Puts as much of the two idle balances as the pool's price allows into the current range.
    function _add(State storage position, IPoolManager manager, PoolKey memory key) private returns (bytes memory) {
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(key.toId());
        uint128 liquidity =
            liquidityForAmounts(sqrtPriceX96, position.tickLower, position.tickUpper, position.idle0, position.idle1);
        if (liquidity != 0) {
            _resolve(position, manager, key, _modify(position, manager, key, int256(uint256(liquidity))));
        }
        return abi.encode(sqrtPriceX96, liquidity);
    }

    function _liquidity(State storage position, IPoolManager manager, PoolKey memory key)
        private
        view
        returns (uint128)
    {
        return manager.getPositionLiquidity(
            key.toId(), Position.calculatePositionKey(address(this), position.tickLower, position.tickUpper, bytes32(0))
        );
    }

    function _modify(State storage position, IPoolManager manager, PoolKey memory key, int256 liquidityDelta)
        private
        returns (BalanceDelta delta)
    {
        (delta,) = manager.modifyLiquidity(
            key, ModifyLiquidityParams(position.tickLower, position.tickUpper, liquidityDelta, bytes32(0)), ""
        );
    }

    /// @dev Moves the position's accrued fees to the idle balances, so they are shared at the supply
    /// that earned them.
    function _collectFees(State storage position, IPoolManager manager, PoolKey memory key) private {
        _resolve(position, manager, key, _modify(position, manager, key, 0));
    }

    /// @dev Closes the vault's delta in both currencies against its idle balances: takes what the
    /// PoolManager owes it, pays what it owes.
    function _resolve(State storage position, IPoolManager manager, PoolKey memory key, BalanceDelta delta) private {
        position.idle0 = _resolveOne(manager, key.currency0, position.idle0, delta.amount0());
        position.idle1 = _resolveOne(manager, key.currency1, position.idle1, delta.amount1());
    }

    function _resolveOne(IPoolManager manager, Currency currency, uint256 idle, int256 delta)
        private
        returns (uint256)
    {
        if (delta > 0) {
            manager.take(currency, address(this), uint256(delta));
            return idle + uint256(delta);
        }
        if (delta < 0) {
            manager.sync(currency);
            currency.transfer(address(manager), uint256(-delta));
            manager.settle();
            return idle - uint256(-delta);
        }
        return idle;
    }

    /// @dev Pays the vault's debt in `currency` with `payer`'s tokens.
    function _settleFrom(IPoolManager manager, Currency currency, address payer, uint256 amount) private {
        if (amount == 0) return;
        manager.sync(currency);
        IERC20(Currency.unwrap(currency)).safeTransferFrom(payer, address(manager), amount);
        manager.settle();
    }

    //-----------------//
    // Position maths  //
    //-----------------//

    /// @notice The most liquidity `amount0` and `amount1` buy in `[lower, upper]` at `sqrtPriceX96`,
    /// rounded down and capped at the most a pool takes in one call.
    /// @dev Never reverts for a valid range. Inside the range the smaller of the two sides counts,
    /// so a side that alone would buy more than 128 bits of liquidity (a price one unit from an
    /// end of the range does that) saturates instead of failing the other.
    function liquidityForAmounts(uint160 sqrtPriceX96, int24 lower, int24 upper, uint256 amount0, uint256 amount1)
        public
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
}
