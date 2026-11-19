//! What `GET /stats` reports: how the intents ended, how long the executed ones waited, and what
//! the keeper's transactions cost.

use serde::Serialize;

use crate::intent::{Record, Status};

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Stats {
    pub total: usize,
    pub pending: usize,
    pub executed: usize,
    /// Of the executed, those a transaction of the keeper executed.
    pub executed_by_keeper: usize,
    pub refused: usize,
    pub expired: usize,
    /// Blocks from the head at which an intent was accepted to the block it executed in, over the
    /// executed intents. `null` while none has executed.
    pub median_blocks_waited: Option<u64>,
    pub p90_blocks_waited: Option<u64>,
    pub max_blocks_waited: Option<u64>,
    /// Attempts (bundles or transactions) sent, over every intent.
    pub attempts: u64,
    /// Gas used by the keeper's mined transactions.
    pub gas_used: u64,
    /// What those transactions paid, in wei, as a decimal string.
    pub gas_cost_wei: String,
    /// The same in ETH.
    pub gas_cost_eth: String,
}

/// The value at or below which `percent` of the sorted samples lie (nearest rank).
fn percentile(sorted: &[u64], percent: usize) -> Option<u64> {
    if sorted.is_empty() {
        return None;
    }
    let rank = (percent * sorted.len()).div_ceil(100).max(1);
    Some(sorted[rank - 1])
}

/// Wei as ETH with 18 decimals, without trailing zeros.
pub fn wei_to_eth(wei: u128) -> String {
    let unit = 1_000_000_000_000_000_000u128;
    let fraction = format!("{:018}", wei % unit);
    let fraction = fraction.trim_end_matches('0');
    if fraction.is_empty() {
        (wei / unit).to_string()
    } else {
        format!("{}.{fraction}", wei / unit)
    }
}

pub fn stats(records: &[Record]) -> Stats {
    let count = |name: &str| records.iter().filter(|r| r.status.name() == name).count();
    let mut waited: Vec<u64> = records
        .iter()
        .filter_map(|r| match r.status {
            Status::Executed { block, .. } => Some(block.saturating_sub(r.received_block)),
            _ => None,
        })
        .collect();
    waited.sort_unstable();
    let gas_cost: u128 = records.iter().map(|r| r.gas_cost_wei).sum();
    Stats {
        total: records.len(),
        pending: count("pending"),
        executed: count("executed"),
        executed_by_keeper: records
            .iter()
            .filter(|r| {
                matches!(
                    r.status,
                    Status::Executed {
                        by_keeper: true,
                        ..
                    }
                )
            })
            .count(),
        refused: count("refused"),
        expired: count("expired"),
        median_blocks_waited: percentile(&waited, 50),
        p90_blocks_waited: percentile(&waited, 90),
        max_blocks_waited: waited.last().copied(),
        attempts: records.iter().map(|r| r.attempts).sum(),
        gas_used: records.iter().map(|r| r.gas_used).sum(),
        gas_cost_wei: gas_cost.to_string(),
        gas_cost_eth: wei_to_eth(gas_cost),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::intent::{Intent, Submission};
    use alloy::primitives::{Address, Bytes, B256, U256};

    fn record(byte: u8, received_block: u64, status: Status) -> Record {
        let submission = Submission {
            vault: Address::repeat_byte(1),
            intent: Intent {
                tick_lower: -100,
                tick_upper: 100,
                bound_mode: 0,
                max_deviation_bps: 30,
                swap_zero_for_one: false,
                swap_amount_in: U256::ZERO,
                max_shortfall_bps: 0,
                deadline: 2_000_000_000,
                nonce: U256::from(byte),
            },
            signature: Bytes::new(),
            via: Default::default(),
        };
        let mut record = Record::new(B256::repeat_byte(byte), submission, 0, received_block);
        record.status = status;
        record
    }

    fn executed(byte: u8, waited: u64, by_keeper: bool) -> Record {
        let status = Status::Executed {
            tx_hash: B256::repeat_byte(byte),
            block: 1_000 + waited,
            by_keeper,
            gas_used: None,
            effective_gas_price: None,
            woken_mask: None,
        };
        record(byte, 1_000, status)
    }

    #[test]
    fn percentiles_are_nearest_rank() {
        assert_eq!(percentile(&[], 50), None);
        assert_eq!(percentile(&[7], 50), Some(7));
        assert_eq!(percentile(&[7], 90), Some(7));
        // The three waits measured live.
        assert_eq!(percentile(&[1, 22, 57], 50), Some(22));
        assert_eq!(percentile(&[1, 22, 57], 90), Some(57));
        let ten: Vec<u64> = (1..=10).collect();
        assert_eq!(percentile(&ten, 50), Some(5));
        assert_eq!(percentile(&ten, 90), Some(9));
    }

    #[test]
    fn wei_prints_as_eth() {
        assert_eq!(wei_to_eth(0), "0");
        assert_eq!(wei_to_eth(1), "0.000000000000000001");
        assert_eq!(wei_to_eth(1_500_000_000_000_000_000), "1.5");
        assert_eq!(wei_to_eth(3_400_000 * 300_000_000), "0.00102");
    }

    #[test]
    fn counts_waits_and_cost() {
        let mut first = executed(1, 57, true);
        (first.attempts, first.gas_used, first.gas_cost_wei) =
            (57, 3_400_000, 1_020_000_000_000_000);
        let mut second = executed(2, 22, true);
        (second.attempts, second.gas_used, second.gas_cost_wei) =
            (22, 600_000, 180_000_000_000_000);
        let third = executed(3, 1, false);
        let mut waiting = record(4, 1_000, Status::Pending);
        waiting.attempts = 9;
        // A refused attempt on the public route was mined and paid.
        (waiting.gas_used, waiting.gas_cost_wei) = (500_000, 100_000_000_000_000);
        let refused = record(
            5,
            1_000,
            Status::Refused {
                reason: "InvalidSignature".into(),
            },
        );
        let expired = record(6, 1_000, Status::Expired);

        let stats = stats(&[first, second, third, waiting, refused, expired]);
        assert_eq!(
            (
                stats.total,
                stats.pending,
                stats.executed,
                stats.refused,
                stats.expired
            ),
            (6, 1, 3, 1, 1)
        );
        assert_eq!(stats.executed_by_keeper, 2);
        assert_eq!(stats.median_blocks_waited, Some(22));
        assert_eq!(stats.p90_blocks_waited, Some(57));
        assert_eq!(stats.max_blocks_waited, Some(57));
        assert_eq!(stats.attempts, 88);
        assert_eq!(stats.gas_used, 4_500_000);
        assert_eq!(stats.gas_cost_wei, "1300000000000000");
        assert_eq!(stats.gas_cost_eth, "0.0013");
    }

    #[test]
    fn nothing_executed_is_null_not_zero() {
        let stats = stats(&[record(1, 5, Status::Pending)]);
        assert_eq!(stats.median_blocks_waited, None);
        assert_eq!(stats.p90_blocks_waited, None);
        assert_eq!(stats.gas_cost_eth, "0");
        let json = serde_json::to_value(&stats).unwrap();
        assert!(json["medianBlocksWaited"].is_null());
        assert_eq!(json["gasCostWei"], "0");
    }
}
