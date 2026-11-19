// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPropAMM} from "../interfaces/IPropAMM.sol";
import {PropAmmReference} from "../PropAmmReference.sol";
import {IPriceReference} from "../interfaces/IPriceReference.sol";

/// @title WakeProbe
/// @notice Does a transaction that trades a little with each maker see the makers' prices?
/// @dev Titan lets each propAMM maker choose whether its quote lands every block or only when a taker in the block
/// trades against its pool; in that mode the latest quote is placed just before the taker. A transaction that only
/// reads a venue is not a taker. This probe sells a dust amount of the base token to each venue (each sale is a
/// taker trade), then reads the reference, and records both. The owner can take the tokens back at any time.
contract WakeProbe {
    using SafeERC20 for IERC20;

    PropAmmReference public immutable priceReference;
    address public immutable owner;

    /// @param tradedMask Bit i is set when the dust sale to venue i filled.
    /// @param freshMask Bit i is set when venue i quoted two-sided in this transaction.
    event WakeProbed(
        uint256 indexed blockNumber, uint256 tradedMask, uint256 freshMask, bool formed, uint256 mid, uint256 venuesUsed
    );

    error NotOwner();

    constructor(PropAmmReference priceReference_) {
        priceReference = priceReference_;
        owner = msg.sender;
    }

    /// @notice Sells `dust` of the base token to each venue (skipping any that fail), then reads every venue and the
    /// reference.
    function probe(uint256 dust)
        external
        returns (uint256 tradedMask, uint256 freshMask, bool formed, IPriceReference.Reading memory reading)
    {
        if (msg.sender != owner) revert NotOwner();
        address base = priceReference.base();
        address quote = priceReference.quote();
        address[] memory venues = priceReference.venues();
        for (uint256 i; i < venues.length; ++i) {
            if (IERC20(base).balanceOf(address(this)) < dust) break;
            try this.sell(venues[i], base, quote, dust) {
                tradedMask |= 1 << i;
            } catch {}
        }
        for (uint256 i; i < venues.length; ++i) {
            (bool ok,,) = priceReference.quoteVenue(i);
            if (ok) freshMask |= 1 << i;
        }
        (formed, reading) = priceReference.tryRead();
        emit WakeProbed(block.number, tradedMask, freshMask, formed, reading.mid, reading.venuesUsed);
    }

    /// @dev One dust sale, as a self-call so a failing venue rolls back only its own transfer.
    function sell(address venue, address base, address quote, uint256 dust) external {
        if (msg.sender != address(this)) revert NotOwner();
        IERC20(base).safeTransfer(venue, dust);
        IPropAMM(venue).swap(base, quote, dust, 1, address(this), block.timestamp);
    }

    /// @notice Sends the probe's whole balance of `token` to the owner.
    function sweep(address token) external {
        if (msg.sender != owner) revert NotOwner();
        IERC20(token).safeTransfer(owner, IERC20(token).balanceOf(address(this)));
    }
}
