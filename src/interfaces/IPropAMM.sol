// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IPropAMM
/// @notice The quoting entrypoint every venue of LambdaClass's PropAMMRouter implements.
/// @dev Signature taken from LambdaClass's propamm-router-contracts (MIT),
/// src/interfaces/IPropAMM.sol at commit eb8adc7. Only `quote` is declared: the
/// reference never swaps.
interface IPropAMM {
    /// @notice Quotes `amountIn` of `tokenIn` and returns the `tokenOut` amount a swap would deliver.
    /// @dev Not a view: some venues price by simulating a swap. Reverts when the venue is inactive for the pair.
    function quote(address tokenIn, address tokenOut, uint256 amountIn) external returns (uint256 amountOut);
}
