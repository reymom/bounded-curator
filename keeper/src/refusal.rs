//! Why the vault did not execute an intent, decoded from revert data, and what that means for
//! the keeper: keep trying, or stop.

use std::fmt;

use alloy::{primitives::U256, sol_types::SolError};

use crate::abi::{ICuratedVaultHook, IRebalanceHelper};

/// The vault's `Refusal` enum, in its order.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum Refusal {
    None = 0,
    Expired,
    InvalidRange,
    RangeTooNarrow,
    RateLimited,
    SwapExceedsInventory,
    NoReference,
    RangeOffReference,
    PoolOffReference,
    NoSwapQuote,
    QuoteOffReference,
    SwapBelowFloor,
    SwapFailed,
    PoolPriceMoved,
}

impl Refusal {
    pub const ALL: [Refusal; 14] = [
        Refusal::None,
        Refusal::Expired,
        Refusal::InvalidRange,
        Refusal::RangeTooNarrow,
        Refusal::RateLimited,
        Refusal::SwapExceedsInventory,
        Refusal::NoReference,
        Refusal::RangeOffReference,
        Refusal::PoolOffReference,
        Refusal::NoSwapQuote,
        Refusal::QuoteOffReference,
        Refusal::SwapBelowFloor,
        Refusal::SwapFailed,
        Refusal::PoolPriceMoved,
    ];

    pub fn from_u8(value: u8) -> Option<Self> {
        Self::ALL.get(value as usize).copied()
    }

    /// True for the reasons the vault finds after reading the reference. They describe one block:
    /// the venues' quotes, the pool's price. `tryRebalance` records these instead of reverting.
    pub fn read_the_reference(self) -> bool {
        self as u8 >= Refusal::NoReference as u8
    }
}

impl fmt::Display for Refusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(self, f)
    }
}

/// A revert of `rebalance`, `tryRebalance` or the helper's `tradeBackAndRebalance`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Revert {
    /// The vault's `RebalanceRefused(reason)`.
    Refused(Refusal),
    /// `RebalanceRefused` with a value this build does not know.
    RefusedUnknown(u8),
    /// The signature is not the current curator's over this intent.
    InvalidSignature,
    /// The intent's nonce is not the vault's; `expected` is the vault's.
    InvalidNonce {
        expected: U256,
    },
    NotInitialized,
    Reentrancy,
    /// The helper found no reference to trade towards.
    HelperNoReference,
    /// Anything else: a token transfer that failed, an out-of-gas, another contract's error.
    Other(String),
}

impl Revert {
    /// Decodes revert data by its selector.
    pub fn decode(data: &[u8]) -> Self {
        if let Ok(e) = ICuratedVaultHook::RebalanceRefused::abi_decode(data) {
            return match Refusal::from_u8(e.reason) {
                Some(reason) => Revert::Refused(reason),
                None => Revert::RefusedUnknown(e.reason),
            };
        }
        if let Ok(e) = ICuratedVaultHook::InvalidNonce::abi_decode(data) {
            return Revert::InvalidNonce {
                expected: e.expected,
            };
        }
        if ICuratedVaultHook::InvalidSignature::abi_decode(data).is_ok() {
            return Revert::InvalidSignature;
        }
        if ICuratedVaultHook::NotInitialized::abi_decode(data).is_ok() {
            return Revert::NotInitialized;
        }
        if ICuratedVaultHook::Reentrancy::abi_decode(data).is_ok() {
            return Revert::Reentrancy;
        }
        if IRebalanceHelper::NoReference::abi_decode(data).is_ok() {
            return Revert::HelperNoReference;
        }
        if data.is_empty() {
            return Revert::Other("revert without data".into());
        }
        Revert::Other(format!("0x{}", alloy::hex::encode(data)))
    }

    /// What the revert means for an intent carrying `intent_nonce`.
    pub fn outlook(&self, intent_nonce: U256) -> Outlook {
        match self {
            Revert::Refused(Refusal::Expired) => Outlook::Expired,
            // The range is in the signed intent and the limits are immutable: no block changes them.
            Revert::Refused(Refusal::InvalidRange | Refusal::RangeTooNarrow) => Outlook::Final,
            Revert::InvalidSignature => Outlook::Final,
            Revert::InvalidNonce { expected } if *expected > intent_nonce => Outlook::Final,
            // Signed for a nonce the vault has not reached: executable once the one before it executes.
            Revert::InvalidNonce { .. } => Outlook::NotYet,
            // Found before the reference is read, and not about the makers: a deposit or the next
            // block changes them, a builder's fresher state does not.
            Revert::Refused(Refusal::SwapExceedsInventory) | Revert::NotInitialized => {
                Outlook::NotYet
            }
            // The rest depend on the block the transaction lands in: the makers' quotes, the pool's
            // price, the venues' fills, how many rebalances the block already has.
            Revert::Refused(_) | Revert::RefusedUnknown(_) | Revert::HelperNoReference => {
                Outlook::NextBlock
            }
            Revert::Reentrancy | Revert::Other(_) => Outlook::NextBlock,
        }
    }
}

impl fmt::Display for Revert {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Revert::Refused(reason) => write!(f, "RebalanceRefused({reason})"),
            Revert::RefusedUnknown(value) => write!(f, "RebalanceRefused({value})"),
            Revert::InvalidSignature => f.write_str("InvalidSignature"),
            Revert::InvalidNonce { expected } => write!(f, "InvalidNonce(expected {expected})"),
            Revert::NotInitialized => f.write_str("NotInitialized"),
            Revert::Reentrancy => f.write_str("Reentrancy"),
            Revert::HelperNoReference => f.write_str("NoReference (helper)"),
            Revert::Other(data) => write!(f, "revert {data}"),
        }
    }
}

/// Whether waiting can turn a revert into an execution.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outlook {
    /// No later block executes this intent.
    Final,
    /// The deadline passed.
    Expired,
    /// Not in the next block whatever a builder brings to it, but possibly later.
    NotYet,
    /// The next block may differ: worth an attempt where a failed one is free.
    NextBlock,
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloy::hex;

    #[test]
    fn refusal_values_follow_the_solidity_enum() {
        // ICuratedVault.Refusal, in declaration order.
        let names = [
            "None",
            "Expired",
            "InvalidRange",
            "RangeTooNarrow",
            "RateLimited",
            "SwapExceedsInventory",
            "NoReference",
            "RangeOffReference",
            "PoolOffReference",
            "NoSwapQuote",
            "QuoteOffReference",
            "SwapBelowFloor",
            "SwapFailed",
            "PoolPriceMoved",
        ];
        for (value, name) in names.iter().enumerate() {
            let refusal = Refusal::from_u8(value as u8).unwrap();
            assert_eq!(refusal as u8, value as u8);
            assert_eq!(refusal.to_string(), *name);
        }
        assert_eq!(Refusal::from_u8(14), None);
        assert!(!Refusal::SwapExceedsInventory.read_the_reference());
        assert!(Refusal::NoReference.read_the_reference());
    }

    #[test]
    fn selectors_are_the_ones_cast_computes() {
        // cast sig "RebalanceRefused(uint8)" and so on.
        assert_eq!(
            ICuratedVaultHook::RebalanceRefused::SELECTOR,
            hex!("4624b99b")
        );
        assert_eq!(ICuratedVaultHook::InvalidNonce::SELECTOR, hex!("b1373a6c"));
        assert_eq!(
            ICuratedVaultHook::InvalidSignature::SELECTOR,
            hex!("8baa579f")
        );
        assert_eq!(
            ICuratedVaultHook::NotInitialized::SELECTOR,
            hex!("87138d5c")
        );
        assert_eq!(ICuratedVaultHook::Reentrancy::SELECTOR, hex!("ab143c06"));
        assert_eq!(IRebalanceHelper::NoReference::SELECTOR, hex!("46b4f71d"));
    }

    #[test]
    fn decodes_each_custom_error() {
        let refused =
            hex!("4624b99b0000000000000000000000000000000000000000000000000000000000000007");
        assert_eq!(
            Revert::decode(&refused),
            Revert::Refused(Refusal::RangeOffReference)
        );
        let refused =
            hex!("4624b99b0000000000000000000000000000000000000000000000000000000000000006");
        assert_eq!(
            Revert::decode(&refused),
            Revert::Refused(Refusal::NoReference)
        );
        let unknown =
            hex!("4624b99b0000000000000000000000000000000000000000000000000000000000000063");
        assert_eq!(Revert::decode(&unknown), Revert::RefusedUnknown(99));

        let nonce =
            hex!("b1373a6c0000000000000000000000000000000000000000000000000000000000000005");
        assert_eq!(
            Revert::decode(&nonce),
            Revert::InvalidNonce {
                expected: U256::from(5)
            }
        );
        assert_eq!(Revert::decode(&hex!("8baa579f")), Revert::InvalidSignature);
        assert_eq!(Revert::decode(&hex!("87138d5c")), Revert::NotInitialized);
        assert_eq!(Revert::decode(&hex!("ab143c06")), Revert::Reentrancy);
        assert_eq!(Revert::decode(&hex!("46b4f71d")), Revert::HelperNoReference);

        assert_eq!(
            Revert::decode(&[]),
            Revert::Other("revert without data".into())
        );
        assert_eq!(
            Revert::decode(&hex!("deadbeef")),
            Revert::Other("0xdeadbeef".into())
        );
        // A known selector with a truncated argument is not that error.
        assert_eq!(
            Revert::decode(&hex!("4624b99b00")),
            Revert::Other("0x4624b99b00".into())
        );
    }

    #[test]
    fn outlook_separates_what_waiting_can_change() {
        let nonce = U256::from(5);
        for reason in [Refusal::InvalidRange, Refusal::RangeTooNarrow] {
            assert_eq!(Revert::Refused(reason).outlook(nonce), Outlook::Final);
        }
        assert_eq!(Revert::InvalidSignature.outlook(nonce), Outlook::Final);
        assert_eq!(
            Revert::Refused(Refusal::Expired).outlook(nonce),
            Outlook::Expired
        );

        // The vault moved past the intent's nonce: spent. Behind it: queued.
        assert_eq!(
            Revert::InvalidNonce {
                expected: U256::from(6)
            }
            .outlook(nonce),
            Outlook::Final
        );
        assert_eq!(
            Revert::InvalidNonce {
                expected: U256::from(4)
            }
            .outlook(nonce),
            Outlook::NotYet
        );
        assert_eq!(
            Revert::Refused(Refusal::SwapExceedsInventory).outlook(nonce),
            Outlook::NotYet
        );

        for reason in [
            Refusal::RateLimited,
            Refusal::NoReference,
            Refusal::RangeOffReference,
            Refusal::PoolOffReference,
            Refusal::NoSwapQuote,
            Refusal::QuoteOffReference,
            Refusal::SwapBelowFloor,
            Refusal::SwapFailed,
            Refusal::PoolPriceMoved,
        ] {
            assert_eq!(
                Revert::Refused(reason).outlook(nonce),
                Outlook::NextBlock,
                "{reason}"
            );
        }
        assert_eq!(Revert::HelperNoReference.outlook(nonce), Outlook::NextBlock);
        assert_eq!(
            Revert::Other("0x".into()).outlook(nonce),
            Outlook::NextBlock
        );
    }
}
