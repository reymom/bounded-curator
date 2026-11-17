// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IPriceReference
/// @notice A price for one token pair that either exists in this block or does not.
interface IPriceReference {
    /// @notice One aggregated reading. Prices are quote-token raw units per base-token raw unit, scaled by 1e18.
    /// @param mid Median of the surviving venues' mids.
    /// @param bestBid Highest bid among the surviving venues.
    /// @param bestAsk Lowest ask among the surviving venues. Can be below `bestBid`: venues cross each other.
    /// @param venuesUsed Number of surviving venues.
    struct Reading {
        uint256 mid;
        uint256 bestBid;
        uint256 bestAsk;
        uint256 venuesUsed;
    }

    /// @notice The token priced.
    function base() external view returns (address);

    /// @notice The token prices are expressed in.
    function quote() external view returns (address);

    /// @notice Reads the reference without reverting when it does not exist.
    /// @return ok False when there is no reference in this block; `reading` is then not a price.
    function tryRead() external returns (bool ok, Reading memory reading);
}
