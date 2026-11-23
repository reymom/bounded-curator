// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IPropAMM} from "../../src/interfaces/IPropAMM.sol";

/// @notice A push-payment maker with fixed bid and ask prices (quote raw units per base raw unit,
/// 1e18 scale) that fills only what it was paid for, and can be switched into the ways a maker can
/// misbehave towards a hook that pays it from the PoolManager.
contract MockMaker is IPropAMM {
    enum Mode {
        Honest,
        SwapReverts,
        UnderDeliver,
        PayElsewhere,
        SettleItself,
        SyncOther,
        PayIntoInput,
        BurnGas,
        RevertBomb,
        LeaveDelta,
        QuoteLeavesDelta
    }

    IPoolManager public immutable manager;
    address public immutable base;
    address public immutable quoteToken;
    uint256 public bid;
    uint256 public ask;
    Mode public mode;
    /// @notice Share of the quoted amount a swap delivers in `UnderDeliver`, in basis points.
    uint256 public deliverBps = 9_990;
    /// @notice Sizes above this are neither quoted nor filled. Zero: no limit.
    uint256 public sizeLimit;
    /// @notice Bytes of revert data in `RevertBomb`.
    uint256 public bombSize = 0x10000;

    uint256 public quotes;
    uint256 public swaps;
    uint256 public lastAmountIn;
    uint256 public lastMinAmountOut;
    mapping(address token => uint256) internal _seen;

    address public reenterTarget;
    bytes public reenterData;
    bool public reenterOk;
    bytes public reenterResult;

    error Inactive();
    error NotPaid();

    constructor(IPoolManager manager_, address base_, address quoteToken_, uint256 bid_, uint256 ask_) {
        manager = manager_;
        base = base_;
        quoteToken = quoteToken_;
        bid = bid_;
        ask = ask_;
    }

    /// @dev Forgets the swaps so far: for a test that counts what came after its set-up.
    function resetSwaps() external {
        swaps = 0;
    }

    function setPrices(uint256 bid_, uint256 ask_) external {
        bid = bid_;
        ask = ask_;
    }

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function setDeliverBps(uint256 deliverBps_) external {
        deliverBps = deliverBps_;
    }

    function setBombSize(uint256 bombSize_) external {
        bombSize = bombSize_;
    }

    function setSizeLimit(uint256 sizeLimit_) external {
        sizeLimit = sizeLimit_;
    }

    /// @dev During the next swaps, call `target` with `data` and keep what comes back.
    function setReentry(address target, bytes calldata data) external {
        reenterTarget = target;
        reenterData = data;
    }

    /// @dev Called after the test funds the maker: what it holds now is not a payment.
    function noteBalances() public {
        _seen[base] = IERC20(base).balanceOf(address(this));
        _seen[quoteToken] = IERC20(quoteToken).balanceOf(address(this));
    }

    function quote(address tokenIn, address tokenOut, uint256 amountIn) external returns (uint256) {
        ++quotes;
        // A quote that, while the PoolManager is unlocked, takes one unit of the output in its own name.
        if (mode == Mode.QuoteLeavesDelta) manager.take(Currency.wrap(tokenOut), address(this), 1);
        if (sizeLimit != 0 && amountIn > sizeLimit) revert Inactive();
        return _price(tokenIn, amountIn);
    }

    function _price(address tokenIn, uint256 amountIn) internal view returns (uint256) {
        return tokenIn == base ? amountIn * bid / 1e18 : amountIn * 1e18 / ask;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minAmountOut, address recipient, uint256)
        external
        returns (uint256 amountOut)
    {
        Mode m = mode;
        if (m == Mode.SwapReverts || (sizeLimit != 0 && amountIn > sizeLimit)) revert Inactive();
        if (m == Mode.BurnGas) {
            while (true) {
                ++quotes;
            }
        }
        if (m == Mode.RevertBomb) {
            uint256 size = bombSize;
            assembly {
                revert(0, size)
            }
        }
        // Push payment: the input has to be here already.
        if (IERC20(tokenIn).balanceOf(address(this)) < _seen[tokenIn] + amountIn) revert NotPaid();

        ++swaps;
        (lastAmountIn, lastMinAmountOut) = (amountIn, minAmountOut);
        if (reenterTarget != address(0)) {
            (reenterOk, reenterResult) = reenterTarget.call(reenterData);
        }

        amountOut = _price(tokenIn, amountIn);
        if (m == Mode.UnderDeliver) {
            IERC20(tokenOut).transfer(recipient, amountOut * deliverBps / 10_000);
        } else if (m == Mode.PayElsewhere) {
            IERC20(tokenOut).transfer(address(0xdead), amountOut);
        } else if (m == Mode.SettleItself) {
            // Pays the PoolManager and takes the credit for itself.
            IERC20(tokenOut).transfer(recipient, amountOut);
            manager.settle();
        } else if (m == Mode.SyncOther) {
            // Pays, then points the PoolManager's pending settlement at the other currency.
            IERC20(tokenOut).transfer(recipient, amountOut);
            manager.sync(Currency.wrap(tokenIn));
        } else if (m == Mode.LeaveDelta) {
            // Pays in full, then takes one unit of the input from the PoolManager in its own name:
            // an open balance that makes the whole unlock revert.
            IERC20(tokenOut).transfer(recipient, amountOut);
            manager.take(Currency.wrap(tokenIn), address(this), 1);
        } else if (m == Mode.PayIntoInput) {
            // Pays one unit of the input back in the caller's name, then pays the output in full.
            manager.sync(Currency.wrap(tokenIn));
            IERC20(tokenIn).transfer(address(manager), 1);
            manager.settleFor(msg.sender);
            manager.sync(Currency.wrap(tokenOut));
            IERC20(tokenOut).transfer(recipient, amountOut);
        } else {
            IERC20(tokenOut).transfer(recipient, amountOut);
        }
        noteBalances();
    }
}
