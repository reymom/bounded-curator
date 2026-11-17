// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IPropAMM
/// @notice The quoting and swapping entrypoints every venue of LambdaClass's PropAMMRouter implements.
/// @dev Signatures taken from LambdaClass's propamm-router-contracts (MIT),
/// src/interfaces/IPropAMM.sol at commit eb8adc7. Only `quote` and `swap` are declared.
interface IPropAMM {
    /// @notice Quotes `amountIn` of `tokenIn` and returns the `tokenOut` amount a swap would deliver.
    /// @dev Not a view: some venues price by simulating a swap. Reverts when the venue is inactive for the pair.
    function quote(address tokenIn, address tokenOut, uint256 amountIn) external returns (uint256 amountOut);

    /// @notice Swaps an exact `amountIn` of `tokenIn`, delivering `tokenOut` to `recipient`.
    /// @dev Push payment: `amountIn` of `tokenIn` must already have been transferred to the venue.
    /// Reverts when it cannot deliver `minAmountOut`.
    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        uint256 deadline
    ) external returns (uint256 amountOut);
}
