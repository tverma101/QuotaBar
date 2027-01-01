//! Recognizes one rollout file reached through two paths, such as a hard link shared by two homes.

use crate::scan::DiscoveredFile;
use std::collections::HashMap;
use std::path::{Path, PathBuf};

pub(super) struct PhysicalFiles {
    by_identity: HashMap<(u64, u64), Vec<PathBuf>>,
    is_same: fn(&Path, &Path) -> bool,
}

impl PhysicalFiles {
    pub(super) fn new() -> Self {
        Self {
            by_identity: HashMap::new(),
            is_same: same_physical_file,
        }
    }

    pub(super) fn is_empty(&self) -> bool {
        self.by_identity.is_empty()
    }

    pub(super) fn contains(&self, file: &DiscoveredFile) -> bool {
        self.by_identity
            .get(&identity(file))
            .is_some_and(|paths| paths.iter().any(|path| (self.is_same)(path, &file.path)))
    }

    /// False when the same physical file was already added.
    pub(super) fn insert(&mut self, file: &DiscoveredFile) -> bool {
        if self.contains(file) {
            return false;
        }
        self.by_identity
            .entry(identity(file))
            .or_default()
            .push(file.path.clone());
        true
    }
}

fn identity(file: &DiscoveredFile) -> (u64, u64) {
    (file.revision.dev, file.revision.ino)
}

/// A Unix device and inode already name one file.
#[cfg(unix)]
fn same_physical_file(_: &Path, _: &Path) -> bool {
    true
}

/// Elsewhere the revision only carries a creation time, which unrelated files can share. Two files that
/// can't be compared are kept apart, so usage is never dropped on a guess.
#[cfg(windows)]
fn same_physical_file(a: &Path, b: &Path) -> bool {
    same_file::is_same_file(a, b).unwrap_or(false)
}

#[cfg(not(any(unix, windows)))]
fn same_physical_file(a: &Path, b: &Path) -> bool {
    a == b
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scan::Revision;

    #[test]
    fn files_sharing_a_creation_time_are_kept_unless_they_are_one_file() {
        let revision = Revision {
            size: 1,
            mtime_ns: 1,
            ctime_ns: 0,
            dev: 0,
            ino: 42,
        };
        let file = |path: &str| DiscoveredFile {
            path: path.into(),
            revision,
        };
        let mut seen = PhysicalFiles {
            by_identity: HashMap::new(),
            is_same: |a, b| a.file_name() == b.file_name(),
        };
        assert!(seen.insert(&file("home-a/a.jsonl")));
        assert!(seen.insert(&file("home-b/b.jsonl")));
        assert!(!seen.insert(&file("linked/a.jsonl")));
        assert!(!seen.insert(&file("linked/b.jsonl")));
    }

    #[test]
    fn a_hard_link_counts_once() {
        let temp = tempfile::tempdir().unwrap();
        let (a, b) = (temp.path().join("a.jsonl"), temp.path().join("b.jsonl"));
        std::fs::write(&a, "{}").unwrap();
        std::fs::hard_link(&a, &b).unwrap();
        let file = |path: &PathBuf| DiscoveredFile {
            path: path.clone(),
            revision: Revision::read(path).unwrap(),
        };
        let mut seen = PhysicalFiles::new();
        assert!(seen.insert(&file(&a)));
        assert!(!seen.insert(&file(&b)));
    }
}
