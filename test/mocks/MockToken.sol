// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Balance bookkeeping only, with an unrestricted `take` so a mock venue can model funds leaving a holder.
contract MockToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function take(address from, uint256 amount) external {
        balanceOf[from] -= amount;
    }
}
