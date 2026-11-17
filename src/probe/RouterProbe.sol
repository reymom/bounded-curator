// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @dev The quote entry point of LambdaClass's PropAMMRouter (MIT, github.com/lambdaclass/propamm-router-contracts,
/// commit eb8adc7, src/interfaces/IPropAMMRouter.sol).
interface IPropAMMRouterQuote {
    function quoteVenueV1(address venue, address tokenIn, address tokenOut, uint256 amount)
        external
        returns (uint256 amountOut, address quotedVenue);
}

/// @title RouterProbe
/// @notice The same measurement as LiveProbe, but every venue is asked through LambdaClass's propAMM router instead
/// of directly. Makers' updates land only for contracts a transaction touches and only where builders choose to land
/// them; this tells whether a read routed through the router is treated differently from a direct one.
contract RouterProbe {
    IPropAMMRouterQuote public immutable router;
    address public immutable base;
    address public immutable quote;
    address[] internal _venues;

    event RouterProbed(uint256 indexed blockNumber, uint256 freshMask, uint256 timestamp);

    constructor(IPropAMMRouterQuote router_, address base_, address quote_, address[] memory venues_) {
        router = router_;
        base = base_;
        quote = quote_;
        _venues = venues_;
    }

    function venues() external view returns (address[] memory) {
        return _venues;
    }

    /// @notice Bit i is set when venue i answered both a 1-base sell and the matching buy through the router.
    function probe() external returns (uint256 freshMask) {
        for (uint256 i; i < _venues.length; ++i) {
            try router.quoteVenueV1{gas: 600_000}(_venues[i], base, quote, 1e18) returns (uint256 bid, address) {
                if (bid == 0) continue;
                try router.quoteVenueV1{gas: 600_000}(_venues[i], quote, base, bid) returns (uint256 back, address) {
                    if (back != 0) freshMask |= 1 << i;
                } catch {}
            } catch {}
        }
        emit RouterProbed(block.number, freshMask, block.timestamp);
    }
}
