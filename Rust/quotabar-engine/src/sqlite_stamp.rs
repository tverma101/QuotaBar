//! Metadata-only revision checks; never read database pages or credential values.

use std::fs::Metadata;
use std::io;
use std::path::Path;
use std::time::{Duration, SystemTime};

// Filesystem change times can share a clock tick, even though their representation uses ns.
// Capture admission only after a quiet interval; a recent stamp must never age into eligibility.
const REVISION_SETTLE_TIME: Duration = Duration::from_secs(2);

/// File length, content modification time and a platform revision.
#[derive(
    Clone, Copy, Debug, Default, PartialEq, Eq, Hash, serde::Serialize, serde::Deserialize,
)]
pub struct FileStamp {
    pub len: u64,
    pub mtime_ns: i128,
    #[serde(default)]
    revision: Option<FileRevision>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, serde::Serialize, serde::Deserialize)]
struct FileRevision {
    identity: [u64; 2],
    changed_ns: i128,
}

impl FileStamp {
    pub(super) fn is_reliable(&self) -> bool {
        self.revision.is_some()
    }
}

/// None means absent. Unavailable metadata returns an unreliable stamp, preventing a cache hit;
/// the ordinary database reader then reports any access or corruption error.
pub fn file_stamp(path: &Path) -> Option<FileStamp> {
    match platform_stamp(path) {
        Ok(stamp) => Some(stamp),
        Err(error) if error.kind() == io::ErrorKind::NotFound => None,
        Err(_) => Some(FileStamp::default()),
    }
}

fn stamp(meta: &Metadata, revision: Option<FileRevision>) -> FileStamp {
    let mtime_ns = meta.modified().ok().map(system_time_ns);
    FileStamp {
        len: meta.len(),
        mtime_ns: mtime_ns.unwrap_or(0),
        revision: revision
            .filter(|_| meta.is_file() && mtime_ns.is_some())
            .and_then(|revision| settled_revision(revision, system_time_ns(SystemTime::now()))),
    }
}

fn system_time_ns(time: SystemTime) -> i128 {
    match time.duration_since(std::time::UNIX_EPOCH) {
        Ok(duration) => duration.as_nanos() as i128,
        Err(error) => -(error.duration().as_nanos() as i128),
    }
}

fn settled_revision(revision: FileRevision, observed_ns: i128) -> Option<FileRevision> {
    (revision.changed_ns > 0
        && observed_ns.saturating_sub(revision.changed_ns)
            >= REVISION_SETTLE_TIME.as_nanos() as i128)
        .then_some(revision)
}

#[cfg(unix)]
fn platform_stamp(path: &Path) -> io::Result<FileStamp> {
    use std::os::unix::fs::MetadataExt;
    let meta = std::fs::metadata(path)?;
    let revision = FileRevision {
        identity: [meta.dev(), meta.ino()],
        changed_ns: i128::from(meta.ctime()) * 1_000_000_000 + i128::from(meta.ctime_nsec()),
    };
    Ok(stamp(&meta, Some(revision)))
}

#[cfg(windows)]
fn platform_stamp(path: &Path) -> io::Result<FileStamp> {
    use std::os::windows::{fs::OpenOptionsExt, io::AsRawHandle};
    use windows_sys::Win32::Storage::FileSystem::{
        FileBasicInfo, GetFileInformationByHandle, GetFileInformationByHandleEx,
        BY_HANDLE_FILE_INFORMATION, FILE_BASIC_INFO, FILE_READ_ATTRIBUTES, FILE_SHARE_DELETE,
        FILE_SHARE_READ, FILE_SHARE_WRITE,
    };
    let file = std::fs::File::options()
        .access_mode(FILE_READ_ATTRIBUTES)
        .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
        .open(path)?;
    let meta = file.metadata()?;
    let mut identity = BY_HANDLE_FILE_INFORMATION::default();
    let mut basic = FILE_BASIC_INFO::default();
    // SAFETY: The handle stays open and both buffers have their Windows ABI size and alignment.
    let available = unsafe {
        GetFileInformationByHandle(file.as_raw_handle(), &mut identity) != 0
            && GetFileInformationByHandleEx(
                file.as_raw_handle(),
                FileBasicInfo,
                (&mut basic as *mut FILE_BASIC_INFO).cast(),
                std::mem::size_of::<FILE_BASIC_INFO>() as u32,
            ) != 0
    };
    let revision = available.then_some(FileRevision {
        identity: [
            u64::from(identity.dwVolumeSerialNumber),
            (u64::from(identity.nFileIndexHigh) << 32) | u64::from(identity.nFileIndexLow),
        ],
        // FILETIME uses 100ns ticks since 1601; SystemTime uses the Unix epoch.
        changed_ns: i128::from(basic.ChangeTime) * 100 - 11_644_473_600_000_000_000,
    });
    Ok(stamp(&meta, revision))
}

#[cfg(not(any(unix, windows)))]
fn platform_stamp(path: &Path) -> io::Result<FileStamp> {
    Ok(stamp(&std::fs::metadata(path)?, None))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sqlite::source_signature;
    use std::fs::{File, FileTimes};

    fn rewrite_with_original_mtime(path: &Path) {
        let before = std::fs::metadata(path).unwrap();
        std::fs::write(path, b"after!").unwrap();
        File::options()
            .write(true)
            .open(path)
            .unwrap()
            .set_times(FileTimes::new().set_modified(before.modified().unwrap()))
            .unwrap();
        let after = std::fs::metadata(path).unwrap();
        assert_eq!(before.len(), after.len());
        assert_eq!(before.modified().unwrap(), after.modified().unwrap());
    }

    #[test]
    fn main_wal_and_journal_rewrites_invalidate_preserved_size_and_mtime() {
        for suffix in ["", "-wal", "-journal"] {
            let temp = tempfile::tempdir().unwrap();
            let db = temp.path().join("state.db");
            std::fs::write(&db, b"before").unwrap();
            let changed = temp.path().join(format!("state.db{suffix}"));
            std::fs::write(&changed, b"before").unwrap();
            let before = source_signature(&db);
            rewrite_with_original_mtime(&changed);
            let after = source_signature(&db);
            assert!(
                before != after || !before.is_reusable() || !after.is_reusable(),
                "equal reusable signatures must never hide a rewrite: {suffix}"
            );
        }
    }

    #[test]
    fn captured_recent_stamps_cannot_age_into_eligible_cache_entries() {
        let revision = FileRevision {
            identity: [1, 2],
            changed_ns: 100_000_000_000,
        };
        let captured = |observed_ns| FileStamp {
            len: 6,
            mtime_ns: 100_000_000_000,
            revision: settled_revision(revision, observed_ns),
        };
        let recent = captured(100_000_000_000);
        let same_tick_rewrite = captured(100_000_000_001);
        assert_eq!(recent, same_tick_rewrite);
        assert!(!recent.is_reliable());
        assert!(!captured(101_999_999_999).is_reliable());
        let settled = captured(102_000_000_000);
        assert!(settled.is_reliable());
        assert_ne!(settled, recent, "admission must force a new read");
        assert_eq!(settled, captured(200_000_000_000));
        assert!(
            !recent.is_reliable(),
            "an old captured stamp stays ineligible"
        );
        assert!(
            !captured(99_000_000_000).is_reliable(),
            "future-dated sources cannot cache"
        );
        assert!(settled_revision(
            FileRevision {
                changed_ns: 0,
                ..revision
            },
            200_000_000_000
        )
        .is_none());
    }

    #[test]
    fn missing_legacy_and_unavailable_stamps_cannot_reuse_cached_facts() {
        let temp = tempfile::tempdir().unwrap();
        let db = temp.path().join("state.db");
        assert!(!source_signature(&db).is_reusable());
        std::fs::create_dir(&db).unwrap();
        assert!(!source_signature(&db).is_reusable());
        let old: FileStamp = serde_json::from_str(r#"{"len": 123, "mtime_ns": 456}"#).unwrap();
        assert!(!old.is_reliable());
        let old = crate::sqlite::SourceSignature(vec![Some(old), None, None]);
        assert!(!old.is_reusable());
    }
}
