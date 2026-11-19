//! The vault's and the helper's interfaces, as far as the keeper uses them.
//!
//! `boundMode` is a Solidity enum on chain. It is declared `uint8` here because that is what the
//! vault's EIP-712 type string and the ABI both use for it.

use alloy::sol;

sol! {
    /// What the curator signs. Field order and types are those of `REBALANCE_INTENT_TYPEHASH`.
    #[derive(Debug, PartialEq, Eq)]
    struct RebalanceIntent {
        int24 tickLower;
        int24 tickUpper;
        uint8 boundMode;
        uint16 maxDeviationBps;
        bool swapZeroForOne;
        uint256 swapAmountIn;
        uint16 maxShortfallBps;
        uint48 deadline;
        uint256 nonce;
    }

    #[sol(rpc)]
    interface ICuratedVaultHook {
        event Rebalanced(bytes32 indexed intentHash, uint256 refMid, int24 rangeCentre, uint256 venuesUsed);
        event Refused(bytes32 indexed intentHash, uint8 reason, uint256 refMid);

        error InvalidSignature();
        error InvalidNonce(uint256 expected);
        error RebalanceRefused(uint8 reason);
        error NotInitialized();
        error Reentrancy();

        function curator() external view returns (address);
        function nonce() external view returns (uint256);
        function initialized() external view returns (bool);
        function hashIntent(RebalanceIntent calldata intent) external view returns (bytes32);
        function rebalance(RebalanceIntent calldata intent, bytes calldata signature) external;
        function tryRebalance(RebalanceIntent calldata intent, bytes calldata signature)
            external
            returns (bool executed, uint8 reason);
    }

    #[sol(rpc)]
    interface IRebalanceHelper {
        /// What to sell to which makers ahead of a rebalance.
        struct Wake {
            address[] venues;
            bool sellBase;
            uint256 amount;
            uint256 minAmountOut;
        }

        event Woken(address indexed keeper, uint256 wokenMask);

        /// The helper's own error: no reference in this block, so no price to trade towards.
        error NoReference();

        function vault() external view returns (address);
        function tradeBackAndRebalance(
            RebalanceIntent calldata intent,
            bytes calldata signature,
            uint256 targetDeviationBps,
            uint256 maxAmount0In,
            uint256 maxAmount1In
        ) external returns (bool zeroForOne, uint256 amountIn, uint256 amountOut);

        function wakeAndRebalance(RebalanceIntent calldata intent, bytes calldata signature, Wake calldata wake)
            external
            returns (uint256 wokenMask);
        function wakeTradeBackAndRebalance(
            RebalanceIntent calldata intent,
            bytes calldata signature,
            Wake calldata wake,
            uint256 targetDeviationBps,
            uint256 maxAmount0In,
            uint256 maxAmount1In
        ) external returns (uint256 wokenMask, bool zeroForOne, uint256 amountIn, uint256 amountOut);
    }

    #[sol(rpc)]
    interface IERC1271 {
        function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4);
    }
}

/// The EIP-712 domain name and version the vault is deployed with (`EIP712("CuratedVaultHook", "1")`).
pub const DOMAIN_NAME: &str = "CuratedVaultHook";
pub const DOMAIN_VERSION: &str = "1";
