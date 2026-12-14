//! The database contribution is independent of hosted gateways and pricing catalog changes.
//! Keep its daily totals, observed rates, and charged Go entries across scan-worker launches.

use crate::accounting::DailyUsageAccumulator;
use crate::providers::claude::util::zone_signature;
use crate::scan::{Revision, ScanStore};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

pub(super) type DatabaseRevision = [Option<Revision>; 3];

pub(super) fn database_revision(path: &Path) -> Option<DatabaseRevision> {
    let sidecar = |suffix: &str| {
        let mut name = path.as_os_str().to_owned();
        name.push(suffix);
        match Revision::read(Path::new(&name)) {
            Ok(revision) => Some(Some(revision)),
            Err(error) if error.kind() == ErrorKind::NotFound => Some(None),
            Err(_) => None,
        }
    };
    Some([
        Some(Revision::read(path).ok()?),
        sidecar("-wal")?,
        sidecar("-journal")?,
    ])
}

#[derive(Serialize, Deserialize)]
pub(super) struct NativeFold {
    pub accumulator: DailyUsageAccumulator,
    #[serde(with = "rate_entries")]
    pub rates: HashMap<(String, String), f64>,
    pub go_costs: Vec<(f64, f64)>,
    pub anchor_ms: Option<f64>,
    pub latest_timestamp: Option<f64>,
}

// JSON objects require string keys. Keep the model/provider pair as two typed values.
mod rate_entries {
    use serde::{Deserialize, Deserializer, Serialize, Serializer};
    use std::collections::HashMap;

    type Rates = HashMap<(String, String), f64>;

    pub fn serialize<S: Serializer>(rates: &Rates, serializer: S) -> Result<S::Ok, S::Error> {
        rates.iter().collect::<Vec<_>>().serialize(serializer)
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Rates, D::Error> {
        Ok(Vec::<((String, String), f64)>::deserialize(deserializer)?
            .into_iter()
            .collect())
    }
}

pub(super) struct FoldCheckpoint {
    key: String,
    fingerprint: Vec<u8>,
}

impl FoldCheckpoint {
    pub fn new(paths: &[PathBuf], since: f64, tile_since: f64, now: f64) -> Option<Self> {
        let mut revisions = Vec::with_capacity(paths.len());
        let mut key = Sha256::new();
        for path in paths {
            let bytes = path.as_os_str().as_encoded_bytes();
            key.update(bytes.len().to_le_bytes());
            key.update(bytes);
            revisions.push(database_revision(path)?);
        }
        Some(Self {
            key: format!("opencode-native-v2:{:x}", key.finalize()),
            fingerprint: serde_json::to_vec(&(
                since,
                tile_since,
                zone_signature(since, now),
                revisions,
            ))
            .ok()?,
        })
    }

    pub fn load(&self, store: &ScanStore) -> Option<NativeFold> {
        let bytes = store.load_result(&self.key, &self.fingerprint)?;
        serde_json::from_slice(&bytes).ok()
    }

    pub fn save_if_current(&self, current: Option<Self>, fold: &NativeFold, store: &ScanStore) {
        let Some(current) = current else { return };
        if self.key == current.key && self.fingerprint == current.fingerprint {
            if let Ok(bytes) = serde_json::to_vec(fold) {
                store.store_result(&self.key, &self.fingerprint, &bytes);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unchanged_native_totals_survive_restart_until_window_or_wal_changes() {
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("opencode.db");
        std::fs::write(&source, b"database fixture").unwrap();
        let source_paths = [source.clone()];
        let cache_path = dir.path().join("scan-cache.sqlite");
        let now = 1_800_000_000.0;
        let since = now - 864_000.0;
        let tile_since = now - 172_800.0;
        let checkpoint = || FoldCheckpoint::new(&source_paths, since, tile_since, now);
        let mut accumulator = DailyUsageAccumulator::new();
        accumulator.add("2027-01-14", 200, Some(0.008), "fixture-model");
        let fold = NativeFold {
            accumulator,
            rates: HashMap::from([(
                ("fixture-model".into(), "opencode-go".into()),
                0.008 / 200.0,
            )]),
            go_costs: vec![(now * 1_000.0, 0.008)],
            anchor_ms: Some(now * 1_000.0),
            latest_timestamp: Some(now),
        };

        checkpoint().unwrap().save_if_current(
            checkpoint(),
            &fold,
            &ScanStore::at(cache_path.clone()),
        );
        let reopened = ScanStore::at(cache_path);
        let cached = checkpoint().unwrap().load(&reopened).unwrap();
        assert_eq!(cached.accumulator.build(), fold.accumulator.build());
        assert_eq!(cached.rates, fold.rates);
        assert_eq!(cached.go_costs, fold.go_costs);
        assert_eq!(cached.anchor_ms, fold.anchor_ms);
        assert_eq!(cached.latest_timestamp, fold.latest_timestamp);
        assert!(
            FoldCheckpoint::new(&source_paths, since, tile_since + 86_400.0, now)
                .unwrap()
                .load(&reopened)
                .is_none()
        );

        let earlier = checkpoint().unwrap();
        std::fs::write(
            dir.path().join("opencode.db-wal"),
            b"new committed revision",
        )
        .unwrap();
        assert!(checkpoint().unwrap().load(&reopened).is_none());
        earlier.save_if_current(checkpoint(), &fold, &reopened);
        assert!(checkpoint().unwrap().load(&reopened).is_none());
    }
}
