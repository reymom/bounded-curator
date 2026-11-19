//! The intents the keeper holds, in memory and in a JSON-lines file.
//!
//! Every change appends the whole record as one line; the last line of a hash is its state. On
//! start the file is read and rewritten with one line per intent.

use std::{
    collections::HashMap,
    fs::{File, OpenOptions},
    io::{BufRead, BufReader, Write},
    path::{Path, PathBuf},
    sync::Mutex,
};

use alloy::primitives::B256;
use anyhow::{Context, Result};

use crate::intent::Record;

pub struct Store {
    inner: Mutex<Inner>,
}

struct Inner {
    /// In the order they were first accepted.
    records: Vec<Record>,
    index: HashMap<B256, usize>,
    file: File,
}

impl Store {
    pub fn open(path: &Path) -> Result<Self> {
        let mut records: Vec<Record> = Vec::new();
        let mut index = HashMap::new();
        if path.exists() {
            let file = File::open(path).with_context(|| format!("opening {}", path.display()))?;
            for (number, line) in BufReader::new(file).lines().enumerate() {
                let line = line?;
                if line.trim().is_empty() {
                    continue;
                }
                // A line cut short by a crash is the last one, and the line before it still stands.
                let Ok(record) = serde_json::from_str::<Record>(&line) else {
                    tracing::warn!(
                        line = number + 1,
                        "skipping an unreadable line of the intents file"
                    );
                    continue;
                };
                match index.get(&record.hash) {
                    Some(&at) => records[at] = record,
                    None => {
                        index.insert(record.hash, records.len());
                        records.push(record);
                    }
                }
            }
        } else if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
            std::fs::create_dir_all(parent)?;
        }

        // Compact: one line per intent, written aside and renamed over the old file.
        let aside = aside(path);
        let mut compacted =
            File::create(&aside).with_context(|| format!("writing {}", aside.display()))?;
        for record in &records {
            writeln!(compacted, "{}", serde_json::to_string(record)?)?;
        }
        compacted.sync_all()?;
        std::fs::rename(&aside, path)?;

        let file = OpenOptions::new().append(true).open(path)?;
        Ok(Self {
            inner: Mutex::new(Inner {
                records,
                index,
                file,
            }),
        })
    }

    /// Adds a new intent. Returns the record already held when its hash is known.
    pub fn insert(&self, record: Record) -> Result<Option<Record>> {
        let mut inner = self.inner.lock().unwrap();
        if let Some(&at) = inner.index.get(&record.hash) {
            return Ok(Some(inner.records[at].clone()));
        }
        inner.append(&record)?;
        let at = inner.records.len();
        inner.index.insert(record.hash, at);
        inner.records.push(record);
        Ok(None)
    }

    /// Replaces a held intent's record.
    pub fn update(&self, record: &Record) -> Result<()> {
        let mut inner = self.inner.lock().unwrap();
        let at = *inner
            .index
            .get(&record.hash)
            .context("updating an intent the store does not hold")?;
        if inner.records[at] == *record {
            return Ok(());
        }
        inner.append(record)?;
        inner.records[at] = record.clone();
        Ok(())
    }

    pub fn get(&self, hash: &B256) -> Option<Record> {
        let inner = self.inner.lock().unwrap();
        inner.index.get(hash).map(|&at| inner.records[at].clone())
    }

    pub fn list(&self) -> Vec<Record> {
        self.inner.lock().unwrap().records.clone()
    }

    pub fn pending(&self) -> Vec<Record> {
        self.inner
            .lock()
            .unwrap()
            .records
            .iter()
            .filter(|r| r.status.is_pending())
            .cloned()
            .collect()
    }
}

impl Inner {
    fn append(&mut self, record: &Record) -> Result<()> {
        writeln!(self.file, "{}", serde_json::to_string(record)?)?;
        self.file.sync_data()?;
        Ok(())
    }
}

fn aside(path: &Path) -> PathBuf {
    let mut name = path.file_name().unwrap_or_default().to_os_string();
    name.push(".tmp");
    path.with_file_name(name)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::intent::{Intent, Status, Submission};
    use alloy::primitives::{Address, Bytes, U256};

    fn record(byte: u8) -> Record {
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
            signature: Bytes::from(vec![byte; 65]),
            via: Default::default(),
        };
        Record::new(B256::repeat_byte(byte), submission, 1, 2)
    }

    #[test]
    fn a_restart_resumes_what_was_pending() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("intents.jsonl");
        {
            let store = Store::open(&path).unwrap();
            assert!(store.insert(record(1)).unwrap().is_none());
            assert!(store.insert(record(2)).unwrap().is_none());
            assert!(store.insert(record(3)).unwrap().is_none());
            // The same hash again changes nothing and hands back what is held.
            assert_eq!(store.insert(record(2)).unwrap(), Some(record(2)));

            let mut executed = record(1);
            executed.attempts = 58;
            executed.status = Status::Executed {
                tx_hash: B256::repeat_byte(9),
                block: 77,
                by_keeper: true,
                gas_used: Some(645_618),
                effective_gas_price: Some(432_000_000),
                woken_mask: None,
            };
            (executed.gas_used, executed.gas_cost_wei) = (645_618, 278_906_976_000_000);
            store.update(&executed).unwrap();
            let mut waiting = record(3);
            waiting.attempts = 4;
            waiting.waiting_on = Some("RebalanceRefused(NoReference)".into());
            store.update(&waiting).unwrap();
        }
        // Five lines were written; the reopened file holds three.
        let store = Store::open(&path).unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap().lines().count(), 3);
        let all = store.list();
        assert_eq!(
            all.iter().map(|r| r.hash).collect::<Vec<_>>(),
            [1u8, 2, 3].map(B256::repeat_byte)
        );
        assert_eq!(all[0].status.name(), "executed");
        assert_eq!(all[0].attempts, 58);
        assert_eq!(all[0].gas_cost_wei, 278_906_976_000_000);
        let pending = store.pending();
        assert_eq!(pending.len(), 2);
        assert_eq!(pending[1].attempts, 4);
        assert_eq!(
            store
                .get(&B256::repeat_byte(3))
                .unwrap()
                .waiting_on
                .as_deref(),
            Some("RebalanceRefused(NoReference)")
        );
        assert!(store.get(&B256::repeat_byte(4)).is_none());
    }

    #[test]
    fn a_line_cut_short_does_not_lose_the_rest() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("intents.jsonl");
        {
            let store = Store::open(&path).unwrap();
            store.insert(record(1)).unwrap();
        }
        let mut file = OpenOptions::new().append(true).open(&path).unwrap();
        write!(file, "{{\"hash\":\"0x02").unwrap();
        drop(file);
        let store = Store::open(&path).unwrap();
        assert_eq!(store.list(), vec![record(1)]);
    }
}
