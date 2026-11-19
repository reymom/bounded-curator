//! The loop: every poll, each pending intent is checked against the chain and, where the rules
//! in [`crate::machine`] say so, signed and sent for the next block.

use std::{
    sync::{Arc, RwLock},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use anyhow::Result;
use serde::Serialize;
use tracing::{debug, info, warn};

use crate::{
    chain::{Chain, Head, Outcome},
    config::Config,
    intent::{Record, Status, Via},
    machine::{decide, precheck, waiting_note, Call, Precheck, Route, Simulation, Step, View},
    store::Store,
};

/// What `GET /health` reports about the loop.
#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Health {
    /// The latest block the loop saw.
    pub head: Option<u64>,
    /// Unix seconds of the last completed pass.
    pub last_tick_at: Option<u64>,
    /// The last pass's error, when it did not complete.
    pub last_error: Option<String>,
}

pub struct Keeper {
    pub config: Arc<Config>,
    pub chain: Chain,
    pub store: Arc<Store>,
    pub health: Arc<RwLock<Health>>,
}

pub fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or_default()
}

impl Keeper {
    /// Runs until the task is dropped.
    pub async fn run(self) {
        let mut interval =
            tokio::time::interval(Duration::from_millis(self.config.poll_interval_ms));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            interval.tick().await;
            match self.tick().await {
                Ok(head) => {
                    let mut health = self.health.write().unwrap();
                    health.head = Some(head.number);
                    health.last_tick_at = Some(now());
                    health.last_error = None;
                }
                Err(error) => {
                    warn!(error = format!("{error:#}"), "pass did not complete");
                    self.health.write().unwrap().last_error = Some(format!("{error:#}"));
                }
            }
        }
    }

    /// One pass over the pending intents.
    pub async fn tick(&self) -> Result<Head> {
        let head = self.chain.head().await?;
        let pending = self.store.pending();
        if pending.is_empty() {
            return Ok(head);
        }
        let vault_nonce = self.chain.vault_nonce().await?;
        for record in pending {
            let hash = record.hash;
            if let Err(error) = self.advance(record, &head, vault_nonce).await {
                warn!(intent = %hash, error = format!("{error:#}"), "intent not advanced in this pass");
            }
        }
        Ok(head)
    }

    async fn advance(
        &self,
        mut record: Record,
        head: &Head,
        vault_nonce: alloy::primitives::U256,
    ) -> Result<()> {
        // 1. Did a transaction of ours land?
        let mut unmined = Vec::with_capacity(record.tx_hashes.len());
        for tx_hash in std::mem::take(&mut record.tx_hashes) {
            let Some(landed) = self.chain.landed(tx_hash, record.hash).await? else {
                unmined.push(tx_hash);
                continue;
            };
            // Whatever it did, the keeper paid for it.
            record.gas_used += landed.gas_used;
            record.gas_cost_wei += landed.cost_wei();
            let block = landed.block;
            match landed.outcome {
                Outcome::Executed => {
                    info!(intent = %record.hash, tx = %tx_hash, block, attempts = record.attempts,
                        gas_used = landed.gas_used, gas_price = landed.effective_gas_price, "executed");
                    record.tx_hashes = unmined;
                    record.waiting_on = None;
                    record.status = Status::Executed {
                        tx_hash,
                        block,
                        by_keeper: true,
                        gas_used: Some(landed.gas_used),
                        effective_gas_price: Some(landed.effective_gas_price as u64),
                        woken_mask: landed.woken_mask,
                    };
                    return self.store.update(&record);
                }
                Outcome::Refused(reason) => {
                    info!(intent = %record.hash, tx = %tx_hash, block, reason, "refused in a mined transaction");
                    record.waiting_on =
                        Some(format!("{reason} in block {block} (transaction {tx_hash})"));
                }
                Outcome::Nothing { reverted } => {
                    let what = if reverted { "reverted" } else { "did nothing" };
                    warn!(intent = %record.hash, tx = %tx_hash, block, "transaction {what}");
                    record.waiting_on =
                        Some(format!("transaction {tx_hash} {what} in block {block}"));
                }
            }
        }
        record.tx_hashes = unmined;

        // 2. Is it still executable at all?
        match precheck(
            record.intent.nonce,
            record.intent.deadline,
            vault_nonce,
            head.timestamp,
        ) {
            Precheck::Proceed => {}
            Precheck::Expired => {
                info!(intent = %record.hash, attempts = record.attempts, "expired");
                record.status = Status::Expired;
                return self.store.update(&record);
            }
            Precheck::NonceSpent => {
                record.status = match self.chain.find_execution(record.hash, record.received_block).await {
                    Ok(Some((tx_hash, block))) => {
                        info!(intent = %record.hash, tx = %tx_hash, block, "executed by another transaction");
                        // Somebody else's transaction: its gas is recorded, and is not the keeper's cost.
                        let theirs = self.chain.landed(tx_hash, record.hash).await.ok().flatten();
                        Status::Executed {
                            tx_hash,
                            block,
                            by_keeper: false,
                            gas_used: theirs.as_ref().map(|l| l.gas_used),
                            effective_gas_price: theirs.as_ref().map(|l| l.effective_gas_price as u64),
                            woken_mask: theirs.as_ref().and_then(|l| l.woken_mask),
                        }
                    }
                    Ok(None) => Status::Refused {
                        reason: format!(
                            "InvalidNonce: the vault is at nonce {vault_nonce}, the intent was signed for {}",
                            record.intent.nonce
                        ),
                    },
                    // Without the logs there is no telling which; ask again next pass.
                    Err(error) => {
                        self.store.update(&record)?;
                        return Err(error);
                    }
                };
                return self.store.update(&record);
            }
        }

        // 3. One bundle per block: this one's was already sent.
        let target = head.number + 1;
        let route = self.config.route;
        if route == Route::Titan && record.last_target_block == Some(target) {
            return self.store.update(&record);
        }

        // 4. Simulate, decide, send.
        let uses_helper = record.via.uses_helper();
        let simulated = Call::Own;
        let (to, data) = self.chain.call_data(&record, simulated)?;
        // Off the Titan route one transaction is out at a time, and nothing is simulated on top of it.
        let in_flight = route != Route::Titan
            && self.chain.keeper_nonce(true).await? > self.chain.keeper_nonce(false).await?;
        let simulation = if in_flight {
            Simulation::Unavailable("a transaction of the keeper is still unmined".into())
        } else {
            // A local anvil mines on demand: the block a transaction would land in is the pending one.
            self.chain.simulate(to, data, route == Route::Direct).await
        };
        let view = View {
            route,
            intent_nonce: record.intent.nonce,
            uses_helper,
            fee_too_low: head
                .next_base_fee
                .is_some_and(|base_fee| base_fee > self.config.max_fee_wei()),
            in_flight,
            throttled: record
                .last_target_block
                .is_some_and(|last| target < last.saturating_add(self.config.public_retry_blocks)),
            simulation,
        };
        match decide(&view) {
            Step::Refuse(reason) => {
                info!(intent = %record.hash, reason, "refused for good");
                record.status = Status::Refused { reason };
            }
            Step::Expire => {
                info!(intent = %record.hash, "expired");
                record.status = Status::Expired;
            }
            Step::Wait(reason) => {
                debug!(intent = %record.hash, reason, "waiting");
                record.waiting_on = Some(reason);
            }
            Step::Submit(call) => {
                let (to, data) = self.chain.call_data(&record, call)?;
                let nonce = self.chain.keeper_nonce(route != Route::Titan).await?;
                let gas_limit = match call {
                    Call::TryRebalance => self.chain.gas_limit_for(&Via::Rebalance),
                    Call::Own => self.chain.gas_limit_for(&record.via),
                };
                let signed = self.chain.sign(to, data, nonce, gas_limit).await?;
                match route {
                    Route::Titan => self.chain.send_titan_bundle(&signed, target).await?,
                    Route::Public => self.chain.send_public(&signed).await?,
                    Route::Direct => self.chain.send_direct(&signed).await?,
                }
                record.attempts += 1;
                record.last_target_block = Some(target);
                if !record.tx_hashes.contains(&signed.hash) {
                    record.tx_hashes.push(signed.hash);
                }
                record.waiting_on = waiting_note(&view.simulation, head.number);
                debug!(intent = %record.hash, tx = %signed.hash, target, route = ?route, "sent");
            }
        }
        self.store.update(&record)
    }
}
