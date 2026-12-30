//! Local usage-log scanning shared by every log-based provider (Claude, Codex, Grok, pi, …).
//!
//! - `discover`: find log files and their cheap revision (size, mtimes, inode).
//! - `reader`: stream lines with bounded memory, plain or zstd-compressed (pure Rust, no `zstd`
//!   executable needed), and fingerprint an append-only prefix.
//! - `incremental`: per-file parse cache with append-resume and resumable parser state.
//! - `progress`: saves parsed files during a scan, so an interrupted one continues.
//! - `store`: the on-disk cache (one SQLite file) so a cold start does not re-parse gigabytes.
//! - `codec`: the compact record encoding the store uses.

use sha2::{Digest, Sha256};

pub mod codec;
pub mod discover;
pub mod incremental;
mod progress;
pub mod reader;
pub mod store;
mod store_maintenance;

pub use codec::{Reader, Record, Writer};
pub use discover::{discover, discover_all, DiscoveredFile, Extensions, Revision};
pub use incremental::{
    file_label, first_future_dated, FileItems, IncrementalScanner, LineError, LineParser,
    ScanError, ScanStats, FUTURE_TOLERANCE_SECONDS,
};
pub use store::ScanStore;

/// Target number of entries retained by each provider's process-wide scanner registry.
/// An actively held scanner may exceed this limit until the next registry access after release.
pub(crate) const MAX_SCANNER_REGISTRY_ENTRIES: usize = 32;

/// Evict only idle scanners. An external owner may be scanning or still hold its partition's
/// synchronization state; replacing that scanner would create a second writer for the same
/// persisted partition. Call under the registry mutex, before looking up/inserting the key.
/// Protected active entries may temporarily exceed the target, then become eligible on release.
pub(crate) fn make_room_for_registry<K: Eq + std::hash::Hash, V>(
    registry: &mut std::collections::HashMap<K, V>,
    key: &K,
    is_idle: impl Fn(&V) -> bool,
) {
    let inserting = usize::from(!registry.contains_key(key));
    let mut excess = (registry.len() + inserting).saturating_sub(MAX_SCANNER_REGISTRY_ENTRIES);
    if excess == 0 {
        return;
    }
    registry.retain(|candidate, value| {
        if excess > 0 && candidate != key && is_idle(value) {
            excess -= 1;
            false
        } else {
            true
        }
    });
}

#[cfg(test)]
mod registry_tests {
    use super::*;
    use std::collections::HashMap;
    use std::sync::Arc;

    #[test]
    fn active_partitions_keep_identity_and_idle_entries_are_pruned() {
        let mut registry = HashMap::<usize, Arc<usize>>::new();
        let lookup = |registry: &mut HashMap<usize, Arc<usize>>, key| {
            make_room_for_registry(registry, &key, |value| Arc::strong_count(value) == 1);
            registry.entry(key).or_insert_with(|| Arc::new(key)).clone()
        };
        let held: Vec<_> = (0..=MAX_SCANNER_REGISTRY_ENTRIES)
            .map(|key| lookup(&mut registry, key))
            .collect();
        assert_eq!(
            registry.len(),
            held.len(),
            "active entries may exceed the idle target"
        );
        assert!(Arc::ptr_eq(&held[0], &lookup(&mut registry, 0)));
        drop(held);
        for key in 100..100 + MAX_SCANNER_REGISTRY_ENTRIES * 2 {
            drop(lookup(&mut registry, key));
            assert!(registry.len() <= MAX_SCANNER_REGISTRY_ENTRIES);
        }
    }
}

/// A fingerprint of one scan's inputs: every file's path and revision plus caller context (pricing
/// token, window start, account scope). Equal fingerprints mean a cached fold result is still exact.
pub fn fingerprint<T>(files: &[FileItems<T>], context: &[&str]) -> [u8; 16] {
    let mut hasher = Sha256::new();
    hash_context(&mut hasher, context);
    for file in files {
        hash_file(&mut hasher, &file.path, &file.revision);
    }
    finish(hasher)
}

/// The same fingerprint over discovered files, before any of them is parsed or materialized.
/// Equal to [`fingerprint`] over `FileItems` carrying these paths and revisions, which is what
/// lets a caller prove a persisted fold from stat-only inputs.
pub fn fingerprint_discovered(files: &[DiscoveredFile], context: &[&str]) -> [u8; 16] {
    let mut hasher = Sha256::new();
    hash_context(&mut hasher, context);
    for file in files {
        hash_file(&mut hasher, &file.path, &file.revision);
    }
    finish(hasher)
}

fn hash_context(hasher: &mut Sha256, context: &[&str]) {
    for part in context {
        hasher.update((part.len() as u64).to_le_bytes());
        hasher.update(part.as_bytes());
    }
}

fn hash_file(hasher: &mut Sha256, path: &std::path::Path, revision: &Revision) {
    let path = path.to_string_lossy();
    hasher.update((path.len() as u64).to_le_bytes());
    hasher.update(path.as_bytes());
    let r = *revision;
    for value in [r.size, r.mtime_ns as u64, r.ctime_ns as u64, r.dev, r.ino] {
        hasher.update(value.to_le_bytes());
    }
}

fn finish(hasher: Sha256) -> [u8; 16] {
    let digest = hasher.finalize();
    let mut out = [0u8; 16];
    out.copy_from_slice(&digest[..16]);
    out
}
