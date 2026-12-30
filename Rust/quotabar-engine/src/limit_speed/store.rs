use super::{Finding, Reading, Source, LOOKBACK};
use crate::qlog;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs::{File, OpenOptions, TryLockError};
use std::io::{self, Read, Write};
use std::path::PathBuf;

const MAX_STORE_BYTES: u64 = 5 * 1024 * 1024;
const MAX_ACCOUNTS: usize = 16;
const MAX_READINGS: usize = 1152;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Report {
    pub reset: f64,
    pub plan: String,
    pub clock_epoch: Option<String>,
    pub finding: Finding,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Account {
    pub readings: Vec<Reading>,
    pub reports: BTreeMap<String, Report>,
}

#[derive(Default, Serialize, Deserialize)]
struct Saved {
    accounts: BTreeMap<String, Account>,
}

pub struct Store {
    directory: PathBuf,
}

impl Store {
    pub fn new(directory: PathBuf) -> Self {
        Self { directory }
    }

    /// The same bounded store is used by independent app/CLI processes. On a contended lock,
    /// skip this observation. There is another on the normal refresh cadence.
    pub fn update<T>(
        &self,
        provider: &str,
        account: &str,
        f: impl FnOnce(&mut Account) -> T,
    ) -> Option<T> {
        match self.try_update(provider, account, f) {
            Ok(value) => value,
            Err(error) => {
                qlog!(
                    Warn,
                    "limit-speed",
                    "Quota evidence could not be saved: {error}"
                );
                None
            }
        }
    }

    fn try_update<T>(
        &self,
        provider: &str,
        account: &str,
        f: impl FnOnce(&mut Account) -> T,
    ) -> io::Result<Option<T>> {
        std::fs::create_dir_all(&self.directory)?;
        let lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(self.directory.join("samples.lock"))?;
        match lock.try_lock() {
            Ok(()) => {}
            Err(TryLockError::WouldBlock) => return Ok(None),
            Err(TryLockError::Error(error)) => return Err(error),
        }

        let file = self.directory.join("samples-v1.json");
        let (mut saved, needs_repair) = match File::open(&file) {
            Ok(reader) => {
                let mut bytes = Vec::new();
                reader.take(MAX_STORE_BYTES + 1).read_to_end(&mut bytes)?;
                match serde_json::from_slice(&bytes).ok().filter(|saved: &Saved| {
                    bytes.len() as u64 <= MAX_STORE_BYTES
                        && saved.accounts.len() <= MAX_ACCOUNTS
                        && saved.accounts.values().all(Account::valid)
                }) {
                    Some(saved) => (saved, false),
                    None => {
                        qlog!(
                            Warn,
                            "limit-speed",
                            "Invalid quota evidence cache. Starting a new baseline."
                        );
                        (Saved::default(), true)
                    }
                }
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => (Saved::default(), false),
            Err(error) => return Err(error),
        };
        let key = format!("{:x}", Sha256::digest(format!("{provider}\0{account}")));
        let account = saved.accounts.entry(key.clone()).or_default();
        let previous = account.clone();
        let result = f(account);
        if *account == previous && !needs_repair {
            return Ok(Some(result));
        }
        if saved.accounts.len() > MAX_ACCOUNTS {
            if let Some(oldest) = saved
                .accounts
                .iter()
                .filter(|(id, _)| **id != key)
                .min_by(|(_, a), (_, b)| a.latest().total_cmp(&b.latest()))
                .map(|(id, _)| id.clone())
            {
                saved.accounts.remove(&oldest);
            }
        }
        let data = serde_json::to_vec(&saved)?;
        if data.len() as u64 > MAX_STORE_BYTES {
            return Err(io::Error::other("quota evidence exceeds its size limit"));
        }
        let mut pending = tempfile::NamedTempFile::new_in(&self.directory)?;
        pending.write_all(&data)?;
        pending.as_file().sync_data()?;
        pending.persist(&file).map_err(|error| error.error)?;
        Ok(Some(result))
    }
}

impl Account {
    fn valid(&self) -> bool {
        self.readings.len() <= MAX_READINGS
            && self.readings.iter().all(Reading::valid)
            && self.readings.windows(2).all(|r| r[0].at <= r[1].at)
            && self.reports.len() <= 8
            && self.reports.values().all(|r| {
                r.reset.is_finite() && r.finding.at.is_finite() && r.finding.ratio.is_finite()
            })
    }

    fn latest(&self) -> f64 {
        self.readings.last().map_or(0.0, |last| last.at)
    }

    pub fn record(&mut self, reading: Reading) {
        if !reading.valid() {
            return;
        }
        // A backwards wall clock can place new observations behind old ones. Discard that
        // timeline instead of retaining apparently future quota data.
        if self.latest() > reading.at + 60.0 && reading.source != Source::Rollout {
            self.readings.clear();
            self.reports.clear();
        }
        if self.readings.iter().rev().take(12).any(|old| {
            old.window == reading.window
                && old.source == reading.source
                && old.clock_epoch == reading.clock_epoch
                && old.at == reading.at
                && old == &reading
        }) {
            return;
        }
        if let Some(last) = self
            .readings
            .iter()
            .rev()
            .find(|old| old.window == reading.window && old.source != Source::Rollout)
        {
            if last.clock_epoch != reading.clock_epoch
                || last.plan != reading.plan
                || !super::same_reset(last.reset, reading.reset)
                || reading.used < last.used
                || reading.source == Source::Cached
            {
                self.reports.remove(&reading.window);
            }
        }
        let index = self.readings.partition_point(|old| old.at <= reading.at);
        self.readings.insert(index, reading);
        let cutoff = self.latest() - LOOKBACK;
        let expired = self.readings.partition_point(|reading| reading.at < cutoff);
        let overflow = self.readings.len().saturating_sub(MAX_READINGS);
        self.readings.drain(..expired.max(overflow));
    }

    pub fn backfill(&mut self, readings: Vec<Reading>) {
        if readings.is_empty() {
            return;
        }
        let newest = self
            .latest()
            .max(readings.last().map_or(0.0, |reading| reading.at));
        let mut buckets = BTreeMap::new();
        self.readings.retain(|reading| {
            if reading.source != Source::Rollout {
                return true;
            }
            buckets.insert(
                (reading.window.clone(), (reading.at / 900.0) as i64),
                reading.clone(),
            );
            false
        });
        for reading in readings {
            if reading.valid()
                && reading.source == Source::Rollout
                && reading.at >= newest - LOOKBACK
            {
                let bucket = (reading.window.clone(), (reading.at / 900.0) as i64);
                let latest = buckets.entry(bucket).or_insert_with(|| reading.clone());
                if reading.at > latest.at {
                    *latest = reading;
                }
            }
        }
        self.readings.extend(buckets.into_values());
        self.readings.sort_by(|a, b| a.at.total_cmp(&b.at));
        let expired = self
            .readings
            .partition_point(|reading| reading.at < newest - LOOKBACK);
        let overflow = self.readings.len().saturating_sub(MAX_READINGS);
        self.readings.drain(..expired.max(overflow));
    }

    pub fn report_for(&self, reading: &Reading) -> Option<Finding> {
        let report = self.reports.get(&reading.window)?;
        (reading.source == Source::Live
            && reading.clock_epoch == report.clock_epoch
            && super::same_reset(reading.reset, Some(report.reset))
            && reading.plan.as_deref() == Some(report.plan.as_str())
            && reading.at >= report.finding.at
            && reading.at - report.finding.at <= 100.0 * 60.0
            && reading.used < 100.0)
            .then_some(report.finding)
    }
}
