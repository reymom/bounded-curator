// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPriceReference} from "../../src/interfaces/IPriceReference.sol";

/// @notice A reference whose answer the test sets, and that can try to re-enter its caller.
contract MockReference is IPriceReference {
    address public immutable base;
    address public immutable quote;

    uint256 public mid;
    uint256 public venuesUsed = 5;
    bool public available = true;
    bool public reverting;
    uint256 public reads;

    address public reenterTarget;
    bytes public reenterData;
    bytes public reenterResult;

    error Unavailable();

    constructor(address base_, address quote_, uint256 mid_) {
        base = base_;
        quote = quote_;
        mid = mid_;
    }

    function setMid(uint256 mid_) external {
        mid = mid_;
    }

    function setAvailable(bool available_) external {
        available = available_;
    }

    function setReverting(bool reverting_) external {
        reverting = reverting_;
    }

    /// @dev During the next reads, call `target` with `data` and keep what comes back.
    function setReentry(address target, bytes calldata data) external {
        reenterTarget = target;
        reenterData = data;
    }

    function tryRead() external returns (bool ok, Reading memory reading) {
        ++reads;
        if (reenterTarget != address(0)) {
            (, reenterResult) = reenterTarget.call(reenterData);
        }
        if (reverting) revert Unavailable();
        if (!available) return (false, Reading(mid, 0, 0, 1));
        return (true, Reading(mid, mid - mid / 10_000, mid + mid / 10_000, venuesUsed));
    }
}
