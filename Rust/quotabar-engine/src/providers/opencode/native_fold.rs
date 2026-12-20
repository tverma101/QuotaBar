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
    /// The `now + 5min` upper bound (ms) the fold was checked against. The same rows stay
    /// correct while time only advances — every included row remains in bound — so a stored
    /// fold loads whenever the current bound reaches the stored one. A clock step back below
    /// the stored bound can strand now-future rows in the totals, so load rejects it and the
    /// caller refolds from cached rows instead of re-querying.
    pub maximum_timestamp_ms: f64,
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
    maximum_timestamp_ms: f64,
}

impl FoldCheckpoint {
    pub fn new(
        paths: &[PathBuf],
        since: f64,
        tile_since: f64,
        now: f64,
        maximum_timestamp_ms: f64,
        extra_providers: &[String],
    ) -> Option<Self> {
        let mut revisions = Vec::with_capacity(paths.len());
        let mut key = Sha256::new();
        for path in paths {
            let bytes = path.as_os_str().as_encoded_bytes();
            key.update(bytes.len().to_le_bytes());
            key.update(bytes);
            revisions.push(database_revision(path)?);
        }
        Some(Self {
            // v2 records the future bound the fold was checked against; v1 payloads carry
            // no bound and must never load, so the key changes with the shape.
            key: format!("opencode-native-v2:{:x}", key.finalize()),
            fingerprint: serde_json::to_vec(&(
                since,
                tile_since,
                zone_signature(since, now),
                revisions,
                extra_providers,
            ))
            .ok()?,
            maximum_timestamp_ms,
        })
    }

    pub fn load(&self, store: &ScanStore) -> Option<NativeFold> {
        let bytes = store.load_result(&self.key, &self.fingerprint)?;
        let fold: NativeFold = serde_json::from_slice(&bytes).ok()?;
        // The fingerprint pins the exact rows, so a stored bound at or below the current
        // one still describes them correctly. A clock step back raises the stored bound
        // above the current one: miss, and let the caller refold from cached rows.
        (fold.maximum_timestamp_ms <= self.maximum_timestamp_ms).then_some(fold)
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
        let bound = |at: f64| (at + 300.0) * 1_000.0;
        let checkpoint =
            || FoldCheckpoint::new(&source_paths, since, tile_since, now, bound(now), &[]);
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
            maximum_timestamp_ms: bound(now),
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
        assert!(
            FoldCheckpoint::new(
                &source_paths,
                since,
                tile_since + 86_400.0,
                now,
                bound(now),
                &[],
            )
            .unwrap()
            .load(&reopened)
            .is_none()
        );
        assert!(
            FoldCheckpoint::new(
                &source_paths,
                since,
                tile_since,
                now,
                bound(now),
                &["subq".into()],
            )
            .unwrap()
            .load(&reopened)
            .is_none()
        );
        // Advancing time keeps the stored fold correct (the same rows are all still in
        // bound); a clock step back below the stored bound must miss so now-future rows
        // cached in the totals are refolded instead of served.
        assert!(FoldCheckpoint::new(
            &source_paths,
            since,
            tile_since,
            now + 3_600.0,
            bound(now + 3_600.0),
            &[],
        )
        .unwrap()
        .load(&reopened)
        .is_some());
        assert!(FoldCheckpoint::new(
            &source_paths,
            since,
            tile_since,
            now - 3_600.0,
            bound(now - 3_600.0),
            &[],
        )
        .unwrap()
        .load(&reopened)
        .is_none());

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
