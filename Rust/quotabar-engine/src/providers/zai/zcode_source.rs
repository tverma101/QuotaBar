//! Metadata-only ZCode entitlement revisions, shared by the engine and Windows scanner.

use super::super::zcode_leveldb::LevelDBFile;
use crate::sqlite::{self, SourceSignature};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

const MAX_CACHED_FILES: usize = 512;

/// Local SQL date grouping depends on historical zone rules, not only today's offset.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct CalendarKey {
    pub zone: String,
    pub offset: i32,
}

pub(super) fn calendar_key() -> Option<CalendarKey> {
    Some(CalendarKey {
        zone: local_zone_key()?,
        offset: chrono::Local::now().offset().local_minus_utc(),
    })
}

/// Honor a process-local calendar override as well as the operating system's zone identity.
pub fn local_zone_key() -> Option<String> {
    match std::env::var("TZ") {
        Ok(zone) => Some(format!("TZ={zone}")),
        Err(std::env::VarError::NotPresent) => iana_time_zone::get_timezone().ok(),
        Err(std::env::VarError::NotUnicode(_)) => None,
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LevelDbSignature(Vec<(PathBuf, SourceSignature)>);

impl LevelDbSignature {
    /// Read exactly the inventoried paths so a transient add/read/remove cannot warm a cache.
    pub fn paths(&self) -> impl Iterator<Item = &Path> {
        self.0.iter().map(|(path, _)| path.as_path())
    }

    pub fn is_reusable(&self) -> bool {
        self.0.iter().all(|(_, signature)| signature.is_reusable())
    }
}

/// Keep file names and revisions separately: an aggregate size/latest-mtime loses replacements.
/// Missing directories contain no entitlement; other inventory failures forbid cache reuse.
pub fn leveldb_signature(dir: &Path) -> Option<LevelDbSignature> {
    let entries = match std::fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Some(LevelDbSignature::default());
        }
        Err(_) => return None,
    };
    let mut files = Vec::new();
    for entry in entries {
        let path = entry.ok()?.path();
        if !matches!(
            path.extension().and_then(|value| value.to_str()),
            Some("log" | "ldb")
        ) {
            continue;
        }
        if files.len() == MAX_CACHED_FILES {
            return None;
        }
        let signature = sqlite::source_signature(&path);
        files.push((path, signature));
    }
    files.sort_by(|a, b| a.0.cmp(&b.0));
    Some(LevelDbSignature(files))
}

pub(super) fn load_leveldb_files(
    dir: &Path,
    captured: Option<&LevelDbSignature>,
) -> (Vec<LevelDBFile>, bool) {
    let mut files = Vec::new();
    let paths: Box<dyn Iterator<Item = std::io::Result<PathBuf>> + '_> =
        if let Some(captured) = captured {
            Box::new(captured.paths().map(|path| Ok(path.to_path_buf())))
        } else {
            match std::fs::read_dir(dir) {
                Ok(entries) => Box::new(entries.map(|entry| entry.map(|entry| entry.path()))),
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => return (files, true),
                Err(_) => {
                    inventory_warning();
                    return (files, false);
                }
            }
        };
    let mut complete = true;
    for path in paths {
        let Ok(path) = path else {
            complete = false;
            continue;
        };
        if !matches!(
            path.extension().and_then(|value| value.to_str()),
            Some("log" | "ldb")
        ) {
            continue;
        }
        let Ok(meta) = path.metadata() else {
            complete = false;
            continue;
        };
        if !meta.is_file() {
            complete = false;
            continue;
        }
        let modified_ns = meta
            .modified()
            .ok()
            .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|duration| duration.as_nanos().min(i64::MAX as u128) as i64)
            .unwrap_or(0);
        files.push(LevelDBFile {
            path,
            modified_ns,
            size: meta.len(),
        });
    }
    if !complete {
        inventory_warning();
    }
    (files, complete)
}

fn inventory_warning() {
    crate::qlog!(
        Warn,
        "auth.zai",
        "Couldn't list all ZCode entitlement files; retrying next refresh."
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn absent_and_unavailable_inventories_are_distinct() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("leveldb");
        assert!(leveldb_signature(&path).unwrap().is_reusable());
        std::fs::write(&path, b"not a directory").unwrap();
        assert!(leveldb_signature(&path).is_none());
        let (_, complete) = load_leveldb_files(&path, None);
        assert!(!complete);
    }

    #[test]
    fn large_inventories_disable_caching_without_hiding_readable_grants() {
        let dir = tempfile::tempdir().unwrap();
        for index in 0..=MAX_CACHED_FILES {
            std::fs::write(dir.path().join(format!("{index}.log")), b"fixture").unwrap();
        }
        assert!(leveldb_signature(dir.path()).is_none());
        let (files, complete) = load_leveldb_files(dir.path(), None);
        assert!(complete);
        assert_eq!(files.len(), MAX_CACHED_FILES + 1);
    }
}
