// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title ICuratedVault
/// @notice The types a curator, a submitter and a track record share with the vault hook.
interface ICuratedVault {
    /// @notice How a new range is held to the reference.
    /// @dev `Centre`: the range's centre tick is within `maxDeviationBps` of the reference.
    /// `Inside`: the reference lies inside the range, at least the deployment's margin away from
    /// both ends; the range may be skewed to one side.
    enum BoundMode {
        Centre,
        Inside
    }

    /// @notice What the curator signs (EIP-712; the domain carries the chain id and the vault).
    /// @param tickLower Lower tick of the range to move the position to.
    /// @param tickUpper Upper tick of that range.
    /// @param boundMode Which rule ties the range to the reference.
    /// @param maxDeviationBps `Centre` mode: largest distance the curator accepts between the range's
    /// centre and the reference. Capped by the deployment's ceiling. Unused in `Inside` mode.
    /// @param swapZeroForOne Direction of the inventory swap: true sells currency0 for currency1.
    /// @param swapAmountIn Amount of the sold currency to swap between removing and re-adding
    /// liquidity. Zero for no swap.
    /// @param maxShortfallBps How far below the venues' best exact-size quote the curator accepts the
    /// fill. Capped by the deployment's ceiling.
    /// @param deadline Last timestamp at which the intent may execute.
    /// @param nonce Must equal the vault's `nonce`. Executing an intent consumes it, which voids
    /// every other intent signed with the same value.
    struct RebalanceIntent {
        int24 tickLower;
        int24 tickUpper;
        BoundMode boundMode;
        uint16 maxDeviationBps;
        bool swapZeroForOne;
        uint256 swapAmountIn;
        uint16 maxShortfallBps;
        uint48 deadline;
        uint256 nonce;
    }

    /// @notice Why a validly signed intent did not execute.
    enum Refusal {
        None,
        Expired,
        InvalidRange,
        RangeTooNarrow,
        RateLimited,
        NoReference,
        RangeOffReference,
        PoolOffReference,
        SwapExceedsInventory,
        NoSwapQuote,
        QuoteOffReference,
        SwapBelowFloor,
        SwapFailed
    }

    /// @notice What the checks of an intent found. Zero where they stopped before reading it.
    /// @param rangeDeviationBps `Centre` mode: distance of the range's centre from the reference.
    /// `Inside` mode: the smaller of the reference's distances to the two ends of the range.
    /// @param poolSqrtPriceX96 The pool's price the checks ran at.
    /// @param swapQuote Best exact-size quote among the venues behind the reference.
    /// @param swapFloor Least the swap must deliver: the quote less the accepted shortfall.
    struct Check {
        bytes32 intentHash;
        Refusal refusal;
        uint256 refMid;
        uint256 venuesUsed;
        uint160 refSqrtPriceX96;
        int24 rangeCentre;
        uint256 rangeDeviationBps;
        uint256 poolDeviationBps;
        uint160 poolSqrtPriceX96;
        address swapVenue;
        uint256 swapQuote;
        uint256 swapFloor;
    }

    /// @notice A venue delivered less than the floor.
    error SwapShortfall(uint256 received, uint256 floor);
    /// @notice A venue swap took more of the sold token than was sent to it.
    error SwapOverspent();
    /// @notice The pool's price changed between the checks and the placing of the new range.
    error PoolPriceMoved();
}
