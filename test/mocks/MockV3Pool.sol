// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IV3SwapCallback {
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external;
}

/// @notice The swap of a Uniswap v3 pool at a fixed price, with the callback and the payment check
/// of the real one: the output is sent to the recipient, the callback is asked for the input, and
/// the pool's balance must have grown by it. Prices are as the makers': quote raw units per 1e18
/// base raw units, with token1 the base. `feeBps` is taken off the output.
contract MockV3Pool {
    address public immutable token0;
    address public immutable token1;
    uint256 public mid;
    uint256 public feeBps;
    /// @notice The most input a swap takes before it stops at its price limit. Zero: no limit.
    uint256 public maxIn;
    uint256 public swaps;
    /// @notice Units taken off every output, for tests that need the price to the unit.
    uint256 public shave;
    /// @notice The price limit of the last swap, as the caller gave it.
    uint160 public lastLimit;

    constructor(address token0_, address token1_, uint256 mid_, uint256 feeBps_) {
        token0 = token0_;
        token1 = token1_;
        mid = mid_;
        feeBps = feeBps_;
    }

    function set(uint256 mid_, uint256 feeBps_) external {
        (mid, feeBps) = (mid_, feeBps_);
    }

    function setShave(uint256 shave_) external {
        shave = shave_;
    }

    function setMaxIn(uint256 maxIn_) external {
        maxIn = maxIn_;
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 limit, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1)
    {
        require(amountSpecified > 0, "exact input only");
        uint256 amountIn = uint256(amountSpecified);
        if (maxIn != 0 && amountIn > maxIn) amountIn = maxIn;
        uint256 out = zeroForOne ? amountIn * 1e18 / mid : amountIn * mid / 1e18;
        out -= out * feeBps / 10_000;
        out = out > shave ? out - shave : 0;
        lastLimit = limit;
        (address tokenIn, address tokenOut) = zeroForOne ? (token0, token1) : (token1, token0);
        (amount0, amount1) = zeroForOne ? (int256(amountIn), -int256(out)) : (-int256(out), int256(amountIn));
        ++swaps;
        IERC20(tokenOut).transfer(recipient, out);
        uint256 before = IERC20(tokenIn).balanceOf(address(this));
        IV3SwapCallback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
        require(IERC20(tokenIn).balanceOf(address(this)) >= before + amountIn, "IIA");
    }
}
