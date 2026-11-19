//! Everything the keeper reads from and sends to a node.
//!
//! Three ways out, kept apart: [`Chain::send_titan_bundle`] (Titan's builder, `eth_sendBundle`),
//! [`Chain::send_public`] (the node's mempool) and [`Chain::send_direct`] (a local anvil only).

use alloy::{
    eips::{eip2718::Encodable2718, BlockId, BlockNumberOrTag},
    network::{Ethereum, EthereumWallet, NetworkTransactionBuilder, TransactionBuilder},
    primitives::{keccak256, Address, Bytes, B256, U256},
    providers::{DynProvider, Provider, ProviderBuilder},
    rpc::types::{Filter, TransactionReceipt, TransactionRequest},
    signers::local::PrivateKeySigner,
    sol_types::{SolCall, SolEvent},
};
use anyhow::{anyhow, bail, Context, Result};

use crate::{
    abi::{ICuratedVaultHook, IRebalanceHelper, RebalanceIntent, IERC1271},
    config::{Config, LOCAL_CHAIN_ID},
    intent::{HelperOptions, Record},
    machine::{Call, Simulation},
    refusal::{Refusal, Revert},
};

/// ERC-1271's magic value: `isValidSignature(bytes32,bytes)`'s own selector.
const ERC1271_MAGIC: [u8; 4] = [0x16, 0x26, 0xba, 0x7e];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Head {
    pub number: u64,
    pub timestamp: u64,
    /// The base fee of the block after this one.
    pub next_base_fee: Option<u128>,
}

/// A signed transaction, ready for any route.
#[derive(Debug, Clone)]
pub struct Signed {
    pub raw: Bytes,
    /// keccak256 of `raw`. Titan's RPC returns no hash, so the keeper never asks a route for it.
    pub hash: B256,
}

/// What a mined transaction of the keeper did to an intent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Landed {
    /// The vault emitted `Rebalanced` for the intent.
    Executed { block: u64 },
    /// `tryRebalance` recorded a refusal.
    Refused { block: u64, reason: String },
    /// Mined without either event: reverted, or refused in a block that already had the record.
    Nothing { block: u64, reverted: bool },
}

#[derive(Clone)]
pub struct Chain {
    provider: DynProvider,
    titan: DynProvider,
    wallet: EthereumWallet,
    keeper: Address,
    chain_id: u64,
    vault: Address,
    helper: Option<Address>,
    gas_limit: u64,
    max_fee: u128,
    priority_fee: u128,
    helper_cap0: U256,
    helper_cap1: U256,
}

impl Chain {
    pub fn new(config: &Config, signer: PrivateKeySigner) -> Result<Self> {
        let provider = ProviderBuilder::new()
            .disable_recommended_fillers()
            .connect_http(config.rpc_url.parse().context("rpc_url")?)
            .erased();
        let titan = ProviderBuilder::new()
            .disable_recommended_fillers()
            .connect_http(config.titan_url.parse().context("titan_url")?)
            .erased();
        Ok(Self {
            provider,
            titan,
            keeper: signer.address(),
            wallet: EthereumWallet::from(signer),
            chain_id: config.chain_id,
            vault: config.vault,
            helper: config.helper,
            gas_limit: config.gas_limit,
            max_fee: config.max_fee_wei(),
            priority_fee: config.priority_fee_wei(),
            helper_cap0: config.helper_max_amount0_in,
            helper_cap1: config.helper_max_amount1_in,
        })
    }

    pub fn keeper(&self) -> Address {
        self.keeper
    }

    pub fn vault(&self) -> Address {
        self.vault
    }

    pub fn chain_id(&self) -> u64 {
        self.chain_id
    }

    pub fn has_helper(&self) -> bool {
        self.helper.is_some()
    }

    /// Fails unless the node is on the configured chain, the vault is a vault and the helper is its helper.
    pub async fn check_deployment(&self) -> Result<()> {
        let chain_id = self.provider.get_chain_id().await.context("eth_chainId")?;
        if chain_id != self.chain_id {
            bail!(
                "the RPC is on chain {chain_id}, the configuration says {}",
                self.chain_id
            );
        }
        let vault = ICuratedVaultHook::new(self.vault, &self.provider);
        if !vault
            .initialized()
            .call()
            .await
            .context("reading the vault")?
        {
            bail!("the vault {} has no pool yet", self.vault);
        }
        if let Some(helper) = self.helper {
            let bound = IRebalanceHelper::new(helper, &self.provider)
                .vault()
                .call()
                .await
                .context("reading the helper")?;
            if bound != self.vault {
                bail!(
                    "the helper {helper} is bound to the vault {bound}, not {}",
                    self.vault
                );
            }
        }
        Ok(())
    }

    pub async fn head(&self) -> Result<Head> {
        let block = self
            .provider
            .get_block_by_number(BlockNumberOrTag::Latest)
            .await
            .context("eth_getBlockByNumber")?
            .ok_or_else(|| anyhow!("the node has no latest block"))?;
        let header = &block.header;
        Ok(Head {
            number: header.number,
            timestamp: header.timestamp,
            next_base_fee: header
                .next_block_base_fee(alloy::eips::eip1559::BaseFeeParams::ethereum())
                .map(u128::from),
        })
    }

    pub async fn curator(&self) -> Result<Address> {
        Ok(ICuratedVaultHook::new(self.vault, &self.provider)
            .curator()
            .call()
            .await?)
    }

    pub async fn vault_nonce(&self) -> Result<U256> {
        Ok(ICuratedVaultHook::new(self.vault, &self.provider)
            .nonce()
            .call()
            .await?)
    }

    /// The vault's own `hashIntent`: what the locally computed digest has to equal.
    pub async fn hash_intent(&self, intent: &RebalanceIntent) -> Result<B256> {
        Ok(ICuratedVaultHook::new(self.vault, &self.provider)
            .hashIntent(intent.clone())
            .call()
            .await?)
    }

    pub async fn has_code(&self, address: Address) -> Result<bool> {
        Ok(!self.provider.get_code_at(address).await?.is_empty())
    }

    /// ERC-1271, for a curator that is a contract.
    pub async fn is_valid_contract_signature(
        &self,
        signer: Address,
        digest: B256,
        signature: &Bytes,
    ) -> Result<bool> {
        let contract = IERC1271::new(signer, &self.provider);
        let answer = contract
            .isValidSignature(digest, signature.clone())
            .call()
            .await;
        Ok(matches!(answer, Ok(magic) if magic.0 == ERC1271_MAGIC))
    }

    /// The keeper's nonce: at the latest block, or counting its unmined transactions.
    pub async fn keeper_nonce(&self, pending: bool) -> Result<u64> {
        let count = self.provider.get_transaction_count(self.keeper);
        Ok(if pending {
            count.pending().await?
        } else {
            count.latest().await?
        })
    }

    /// The calldata and target of the transaction that carries `record`'s intent.
    pub fn call_data(&self, record: &Record, call: Call) -> Result<(Address, Bytes)> {
        let intent = record.intent.to_sol()?;
        let signature = record.signature.clone();
        Ok(match call {
            Call::Rebalance => (
                self.vault,
                ICuratedVaultHook::rebalanceCall { intent, signature }
                    .abi_encode()
                    .into(),
            ),
            Call::TryRebalance => (
                self.vault,
                ICuratedVaultHook::tryRebalanceCall { intent, signature }
                    .abi_encode()
                    .into(),
            ),
            Call::Helper => {
                let helper = self.helper.context("no helper is configured")?;
                let options = record
                    .helper
                    .as_ref()
                    .context("the intent did not ask for the helper")?;
                let (max0, max1) = self.helper_amounts(options);
                let call = IRebalanceHelper::tradeBackAndRebalanceCall {
                    intent,
                    signature,
                    targetDeviationBps: U256::from(options.target_deviation_bps),
                    maxAmount0In: max0,
                    maxAmount1In: max1,
                };
                (helper, call.abi_encode().into())
            }
        })
    }

    /// What the keeper is willing to pay in a helper trade: the intent's amounts, never above the
    /// configured caps.
    pub fn helper_amounts(&self, options: &HelperOptions) -> (U256, U256) {
        (
            options
                .max_amount0_in
                .unwrap_or(self.helper_cap0)
                .min(self.helper_cap0),
            options
                .max_amount1_in
                .unwrap_or(self.helper_cap1)
                .min(self.helper_cap1),
        )
    }

    /// An `eth_call` of the transaction from the keeper's address, on the latest block's state or
    /// on the pending block's.
    pub async fn simulate(&self, to: Address, data: Bytes, pending: bool) -> Simulation {
        let request = TransactionRequest::default()
            .with_from(self.keeper)
            .with_to(to)
            .with_input(data);
        let block = if pending {
            BlockId::pending()
        } else {
            BlockId::latest()
        };
        match self.provider.call(request).block(block).await {
            Ok(_) => Simulation::Executes,
            Err(error) => match error.as_error_resp() {
                Some(response) => match response.as_revert_data() {
                    Some(data) => Simulation::Reverts(Revert::decode(&data)),
                    // Nodes word a revert without data in their own ways.
                    None if response.message.to_lowercase().contains("revert") => {
                        Simulation::Reverts(Revert::decode(&[]))
                    }
                    None => Simulation::Unavailable(response.message.to_string()),
                },
                None => Simulation::Unavailable(error.to_string()),
            },
        }
    }

    /// Signs an EIP-1559 transaction with the configured fees and gas limit.
    pub async fn sign(&self, to: Address, data: Bytes, nonce: u64) -> Result<Signed> {
        let request = TransactionRequest::default()
            .with_from(self.keeper)
            .with_to(to)
            .with_input(data)
            .with_nonce(nonce)
            .with_chain_id(self.chain_id)
            .with_gas_limit(self.gas_limit)
            .with_max_fee_per_gas(self.max_fee)
            .with_max_priority_fee_per_gas(self.priority_fee);
        let envelope = NetworkTransactionBuilder::<Ethereum>::build(request, &self.wallet)
            .await
            .context("signing")?;
        let raw: Bytes = envelope.encoded_2718().into();
        let hash = keccak256(&raw);
        Ok(Signed { raw, hash })
    }

    /// Titan: a bundle of this one transaction for block `target`. The transaction is not listed
    /// in `revertingTxHashes`, so a block in which it would revert does not include the bundle.
    pub async fn send_titan_bundle(&self, signed: &Signed, target: u64) -> Result<()> {
        let bundle =
            serde_json::json!({ "txs": [signed.raw], "blockNumber": format!("0x{target:x}") });
        self.titan
            .raw_request::<_, serde_json::Value>("eth_sendBundle".into(), (bundle,))
            .await
            .context("eth_sendBundle")?;
        Ok(())
    }

    /// The public mempool, through the configured node.
    pub async fn send_public(&self, signed: &Signed) -> Result<()> {
        self.send_raw(signed).await
    }

    /// A local anvil. Refuses any other chain id, whatever the configuration let through.
    pub async fn send_direct(&self, signed: &Signed) -> Result<()> {
        if self.chain_id != LOCAL_CHAIN_ID {
            bail!("the direct route only sends to chain id {LOCAL_CHAIN_ID}");
        }
        self.send_raw(signed).await
    }

    async fn send_raw(&self, signed: &Signed) -> Result<()> {
        // The hash is already known; the receipt is looked for by the loop.
        let _ = self
            .provider
            .send_raw_transaction(&signed.raw)
            .await
            .context("eth_sendRawTransaction")?;
        Ok(())
    }

    /// The receipt of one of the keeper's transactions, read for what it did to `intent_hash`.
    pub async fn landed(&self, tx_hash: B256, intent_hash: B256) -> Result<Option<Landed>> {
        let Some(receipt) = self.provider.get_transaction_receipt(tx_hash).await? else {
            return Ok(None);
        };
        Ok(Some(self.read_receipt(&receipt, intent_hash)))
    }

    fn read_receipt(&self, receipt: &TransactionReceipt, intent_hash: B256) -> Landed {
        let block = receipt.block_number.unwrap_or_default();
        let mut refused = None;
        for log in receipt.logs() {
            if log.address() != self.vault || log.topics().get(1) != Some(&intent_hash) {
                continue;
            }
            match log.topics().first() {
                Some(&ICuratedVaultHook::Rebalanced::SIGNATURE_HASH) => {
                    return Landed::Executed { block }
                }
                Some(&ICuratedVaultHook::Refused::SIGNATURE_HASH) => {
                    if let Ok(event) = ICuratedVaultHook::Refused::decode_log_data(log.data()) {
                        refused = Some(match Refusal::from_u8(event.reason) {
                            Some(reason) => reason.to_string(),
                            None => format!("Refusal({})", event.reason),
                        });
                    }
                }
                _ => {}
            }
        }
        match refused {
            Some(reason) => Landed::Refused { block, reason },
            None => Landed::Nothing {
                block,
                reverted: !receipt.status(),
            },
        }
    }

    /// The transaction in which the vault emitted `Rebalanced` for `intent_hash`, from `from_block` on.
    pub async fn find_execution(
        &self,
        intent_hash: B256,
        from_block: u64,
    ) -> Result<Option<(B256, u64)>> {
        let filter = Filter::new()
            .address(self.vault)
            .event_signature(ICuratedVaultHook::Rebalanced::SIGNATURE_HASH)
            .topic1(intent_hash)
            .from_block(from_block);
        let logs = self
            .provider
            .get_logs(&filter)
            .await
            .context("eth_getLogs")?;
        Ok(logs
            .first()
            .and_then(|log| Some((log.transaction_hash?, log.block_number?))))
    }
}
