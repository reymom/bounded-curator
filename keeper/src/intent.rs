//! Intents as the API takes them, their EIP-712 digest, and the record the keeper keeps of each.

use alloy::{
    primitives::{
        aliases::{I24, U48},
        Address, Bytes, Signature, B256, U256,
    },
    sol_types::{eip712_domain, Eip712Domain, SolStruct},
};
use serde::{Deserialize, Serialize};

use crate::{
    abi::{RebalanceIntent, DOMAIN_NAME, DOMAIN_VERSION},
    wake::WakeRequest,
};

/// The vault's `RebalanceIntent`, in JSON. Field names are the Solidity ones.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Intent {
    pub tick_lower: i32,
    pub tick_upper: i32,
    /// 0: `Centre`, 1: `Inside`.
    pub bound_mode: u8,
    pub max_deviation_bps: u16,
    pub swap_zero_for_one: bool,
    pub swap_amount_in: U256,
    pub max_shortfall_bps: u16,
    /// Last timestamp at which the intent may execute.
    pub deadline: u64,
    pub nonce: U256,
}

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum IntentError {
    #[error("tick {0} does not fit int24")]
    Tick(i32),
    #[error("boundMode {0} is neither 0 (Centre) nor 1 (Inside)")]
    BoundMode(u8),
    #[error("deadline {0} does not fit uint48")]
    Deadline(u64),
}

impl Intent {
    /// The ABI struct, or the first field that does not fit its Solidity type.
    pub fn to_sol(&self) -> Result<RebalanceIntent, IntentError> {
        if self.bound_mode > 1 {
            return Err(IntentError::BoundMode(self.bound_mode));
        }
        Ok(RebalanceIntent {
            tickLower: I24::try_from(self.tick_lower)
                .map_err(|_| IntentError::Tick(self.tick_lower))?,
            tickUpper: I24::try_from(self.tick_upper)
                .map_err(|_| IntentError::Tick(self.tick_upper))?,
            boundMode: self.bound_mode,
            maxDeviationBps: self.max_deviation_bps,
            swapZeroForOne: self.swap_zero_for_one,
            swapAmountIn: self.swap_amount_in,
            maxShortfallBps: self.max_shortfall_bps,
            deadline: U48::try_from(self.deadline)
                .map_err(|_| IntentError::Deadline(self.deadline))?,
            nonce: self.nonce,
        })
    }

    /// `keccak256(abi.encode(REBALANCE_INTENT_TYPEHASH, intent))`.
    pub fn struct_hash(&self) -> Result<B256, IntentError> {
        Ok(self.to_sol()?.eip712_hash_struct())
    }

    /// The digest the curator signs: what the vault's `hashIntent` returns.
    pub fn digest(&self, chain_id: u64, vault: Address) -> Result<B256, IntentError> {
        Ok(self.to_sol()?.eip712_signing_hash(&domain(chain_id, vault)))
    }
}

/// The vault's EIP-712 domain: name, version, chain id and the vault's address, no salt.
pub fn domain(chain_id: u64, vault: Address) -> Eip712Domain {
    eip712_domain! {
        name: DOMAIN_NAME,
        version: DOMAIN_VERSION,
        chain_id: chain_id,
        verifying_contract: vault,
    }
}

/// The address an ECDSA signature over `digest` recovers to. `None` when the bytes are not a
/// 65-byte signature or do not recover.
pub fn recover(digest: B256, signature: &[u8]) -> Option<Address> {
    // OpenZeppelin's ECDSA takes 65 bytes with v of 27 or 28, and refuses the upper half of the curve.
    if signature.len() != 65 || !matches!(signature[64], 27 | 28) {
        return None;
    }
    let signature = Signature::from_raw(signature).ok()?;
    if signature.normalize_s().is_some() {
        return None;
    }
    signature.recover_address_from_prehash(&digest).ok()
}

/// The transaction that carries an intent to the vault. One variant per way of submitting; the
/// call itself is built in [`crate::chain::Chain::call_data`].
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub enum Via {
    /// `vault.rebalance(intent, signature)`.
    #[default]
    Rebalance,
    /// `helper.tradeBackAndRebalance`: trade the pool back towards the reference, then rebalance.
    /// The keeper pays for the trade from its own balances and keeps what it buys.
    #[serde(rename_all = "camelCase")]
    TradeBack {
        /// How far from the reference the trade may stop. Zero trades to the reference itself.
        #[serde(default)]
        target_deviation_bps: u16,
        /// Most currency0 the keeper pays. Never above the keeper's configured cap; the cap when absent.
        #[serde(default)]
        max_amount0_in: Option<U256>,
        /// The same for currency1.
        #[serde(default)]
        max_amount1_in: Option<U256>,
    },
    /// `helper.wakeAndRebalance`: sell a little to each maker first, so the transaction is their
    /// taker and a builder places their quotes before it, then rebalance. The keeper pays for the
    /// sales. Every field narrows the keeper's configured wake and is optional.
    #[serde(rename_all = "camelCase")]
    Wake {
        /// Some of the keeper's venues, in the order to sell to them. All of them when absent.
        #[serde(default)]
        venues: Option<Vec<Address>>,
        /// What each maker is sold. Never above the keeper's amount.
        #[serde(default)]
        amount: Option<U256>,
        /// The least accepted from each maker. Never below the keeper's price for the amount.
        #[serde(default)]
        min_amount_out: Option<U256>,
    },
    /// `helper.wakeTradeBackAndRebalance`: the sales, then the trade back, then the rebalance.
    #[serde(rename_all = "camelCase")]
    WakeTradeBack {
        #[serde(default)]
        venues: Option<Vec<Address>>,
        #[serde(default)]
        amount: Option<U256>,
        #[serde(default)]
        min_amount_out: Option<U256>,
        #[serde(default)]
        target_deviation_bps: u16,
        #[serde(default)]
        max_amount0_in: Option<U256>,
        #[serde(default)]
        max_amount1_in: Option<U256>,
    },
}

impl Via {
    /// True when the call goes through `RebalanceHelper`.
    pub fn uses_helper(&self) -> bool {
        !matches!(self, Via::Rebalance)
    }

    pub fn name(&self) -> &'static str {
        match self {
            Via::Rebalance => "rebalance",
            Via::TradeBack { .. } => "tradeBack",
            Via::Wake { .. } => "wake",
            Via::WakeTradeBack { .. } => "wakeTradeBack",
        }
    }

    /// What the request asks of the wake, when the call has one.
    pub fn wake(&self) -> Option<WakeRequest<'_>> {
        match self {
            Via::Wake {
                venues,
                amount,
                min_amount_out,
            }
            | Via::WakeTradeBack {
                venues,
                amount,
                min_amount_out,
                ..
            } => Some(WakeRequest {
                venues: venues.as_deref(),
                amount: *amount,
                min_amount_out: *min_amount_out,
            }),
            _ => None,
        }
    }

    /// The trade back's target and the most the request lets the keeper pay, when the call has one.
    pub fn trade_back(&self) -> Option<(u16, Option<U256>, Option<U256>)> {
        match self {
            Via::TradeBack {
                target_deviation_bps,
                max_amount0_in,
                max_amount1_in,
            }
            | Via::WakeTradeBack {
                target_deviation_bps,
                max_amount0_in,
                max_amount1_in,
                ..
            } => Some((*target_deviation_bps, *max_amount0_in, *max_amount1_in)),
            _ => None,
        }
    }
}

/// The body of `POST /intents`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Submission {
    pub vault: Address,
    pub intent: Intent,
    pub signature: Bytes,
    /// How to submit it. A plain `rebalance` when absent.
    #[serde(default)]
    pub via: Via,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "camelCase")]
pub enum Status {
    /// Held and submitted block after block.
    Pending,
    /// A transaction carrying the intent emitted the vault's `Rebalanced` for it.
    #[serde(rename_all = "camelCase")]
    Executed {
        tx_hash: B256,
        block: u64,
        /// False when somebody else's transaction executed it.
        by_keeper: bool,
        /// Gas the executing transaction used.
        #[serde(default)]
        gas_used: Option<u64>,
        /// What it paid per gas, in wei.
        #[serde(default)]
        effective_gas_price: Option<u64>,
        /// The helper's `Woken` mask: bit i is set when the sale to the i-th venue filled.
        #[serde(default)]
        woken_mask: Option<u64>,
    },
    /// Refused for a reason waiting cannot change.
    Refused { reason: String },
    /// The deadline passed before it executed.
    Expired,
}

impl Status {
    pub fn is_pending(&self) -> bool {
        matches!(self, Status::Pending)
    }

    pub fn name(&self) -> &'static str {
        match self {
            Status::Pending => "pending",
            Status::Executed { .. } => "executed",
            Status::Refused { .. } => "refused",
            Status::Expired => "expired",
        }
    }
}

/// Everything the keeper knows about one intent. This is what the store persists and the API returns.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Record {
    /// The EIP-712 digest: the intent's identity here and in the vault's events.
    pub hash: B256,
    pub vault: Address,
    pub intent: Intent,
    pub signature: Bytes,
    #[serde(default)]
    pub via: Via,
    /// Unix seconds.
    pub received_at: u64,
    /// The chain's head when it was accepted.
    pub received_block: u64,
    pub status: Status,
    /// Transactions sent for it, a bundle or a raw transaction each.
    pub attempts: u64,
    /// The last block an attempt targeted.
    pub last_target_block: Option<u64>,
    /// Why it has not executed yet, as far as the keeper can tell.
    pub waiting_on: Option<String>,
    /// Gas used by the keeper's mined transactions for it, the executing one and any before it.
    #[serde(default)]
    pub gas_used: u64,
    /// What those paid, in wei.
    #[serde(default, with = "decimal")]
    pub gas_cost_wei: u128,
    /// Hashes of the distinct transactions signed for it. The same transaction is offered to
    /// several blocks, so there are fewer of these than attempts.
    pub tx_hashes: Vec<B256>,
}

impl Record {
    pub fn new(hash: B256, submission: Submission, received_at: u64, received_block: u64) -> Self {
        Self {
            hash,
            vault: submission.vault,
            intent: submission.intent,
            signature: submission.signature,
            via: submission.via,
            received_at,
            received_block,
            status: Status::Pending,
            attempts: 0,
            last_target_block: None,
            waiting_on: None,
            gas_used: 0,
            gas_cost_wei: 0,
            tx_hashes: Vec::new(),
        }
    }
}

/// A `u128` as a decimal string: wei amounts are past what a JSON number holds exactly.
mod decimal {
    use serde::{Deserialize, Deserializer, Serializer};

    pub fn serialize<S: Serializer>(value: &u128, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_str(value)
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<u128, D::Error> {
        String::deserialize(deserializer)?
            .parse()
            .map_err(serde::de::Error::custom)
    }
}
