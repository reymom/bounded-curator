// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PropAmmReference} from "../PropAmmReference.sol";
import {IPriceReference} from "../interfaces/IPriceReference.sol";

/// @title LiveProbe
/// @notice Measures, inside a real transaction, which venues of a reference quote and whether the reference
/// forms. A propAMM's price only exists in the block it was written for, and makers' updates land only for
/// contracts a transaction touches, so the question "how often does the reference form for the vault's own
/// rebalance" can only be answered by a transaction that touches the venues the way a rebalance does.
/// This contract does exactly that and records the answer in an event.
contract LiveProbe {
    PropAmmReference public immutable priceReference;

    /// @param freshMask Bit i is set when venue i returned a usable two-sided quote in this transaction.
    /// @param formed Whether the reference formed (quorum reached after the outlier filter).
    event Probed(
        uint256 indexed blockNumber, uint256 freshMask, bool formed, uint256 mid, uint256 venuesUsed, uint256 timestamp
    );

    constructor(PropAmmReference priceReference_) {
        priceReference = priceReference_;
    }

    /// @notice Quotes every venue, then reads the reference, and emits the result.
    function probe() external returns (uint256 freshMask, bool formed, IPriceReference.Reading memory reading) {
        uint256 n = priceReference.venues().length;
        for (uint256 i; i < n; ++i) {
            (bool ok,,) = priceReference.quoteVenue(i);
            if (ok) freshMask |= 1 << i;
        }
        (formed, reading) = priceReference.tryRead();
        emit Probed(block.number, freshMask, formed, reading.mid, reading.venuesUsed, block.timestamp);
    }
}
