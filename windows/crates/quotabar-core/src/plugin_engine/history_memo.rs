//! Reuse of derived local history between probes while its SQLite source is unchanged.

use quotabar_engine::scan::Revision;
use std::collections::HashMap;
#[cfg(windows)]
use std::io::Read;
use std::path::Path;
use std::sync::{Mutex, OnceLock};

const MAX_ENTRY_BYTES: usize = 8 * 1024 * 1024;
const MAX_TOTAL_BYTES: usize = 32 * 1024 * 1024;

fn revision_text(revision: Revision) -> String {
    format!(
        "{}:{}:{}:{}:{}",
        revision.size, revision.mtime_ns, revision.ctime_ns, revision.dev, revision.ino
    )
}

fn sidecar(path: &Path, suffix: &str) -> std::path::PathBuf {
    let mut name = path.as_os_str().to_os_string();
    name.push(suffix);
    name.into()
}

fn sidecar_revision(path: &Path, suffix: &str) -> std::io::Result<Option<Revision>> {
    match Revision::read(&sidecar(path, suffix)) {
        Ok(revision) => Ok((revision.size > 0).then_some(revision)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

// Windows may defer last-write timestamps while OpenCode keeps a handle open.
// Include the SQLite change counter and both copies of the live WAL-index header.
// A torn/unavailable index is a cache miss. Never open a raw descriptor on Unix,
// where closing it could release a SQLite connection's process-wide record locks.
#[cfg(windows)]
fn live_revision(path: &Path, wal: bool) -> std::io::Result<String> {
    let mut header = [0u8; 28];
    std::fs::File::open(path)?.read_exact(&mut header)?;
    let mut token = format!("{:x?}", &header[24..]);
    if wal {
        let mut index = [0u8; 96];
        std::fs::File::open(sidecar(path, "-shm"))?.read_exact(&mut index)?;
        if index[..48] != index[48..] || index[12] != 1 {
            return Err(std::io::ErrorKind::WouldBlock.into());
        }
        token.push_str(&format!("{:x?}", &index[..48]));
    }
    Ok(token)
}

/// Empty means unreadable, changing or using a rollback journal. In those cases
/// read through SQLite and do not reuse or save a result.
pub(crate) fn sqlite_stamp(path: &Path) -> String {
    let (Ok(main), Ok(wal), Ok(None)) = (
        Revision::read(path),
        sidecar_revision(path, "-wal"),
        sidecar_revision(path, "-journal"),
    ) else {
        return String::new();
    };
    #[cfg(windows)]
    let Ok(live) = live_revision(path, wal.is_some()) else {
        return String::new();
    };
    #[cfg(not(windows))]
    let live = "";
    format!(
        "{}#{live}|{}",
        revision_text(main),
        wal.map(revision_text).unwrap_or_default()
    )
}

#[derive(Default)]
struct Memo {
    entries: HashMap<(String, String), (String, String)>,
    bytes: usize,
}

fn memo() -> &'static Mutex<Memo> {
    static MEMO: OnceLock<Mutex<Memo>> = OnceLock::new();
    MEMO.get_or_init(Default::default)
}

pub(crate) fn get(plugin: &str, key: &str, stamp: &str) -> String {
    if stamp.is_empty() {
        return String::new();
    }
    let memo = memo().lock().unwrap_or_else(|e| e.into_inner());
    memo.entries
        .get(&(plugin.to_owned(), key.to_owned()))
        .filter(|(saved, _)| saved == stamp)
        .map(|(_, value)| value.clone())
        .unwrap_or_default()
}

pub(crate) fn set(plugin: &str, key: &str, stamp: &str, value: String) {
    let mut memo = memo().lock().unwrap_or_else(|e| e.into_inner());
    let id = (plugin.to_owned(), key.to_owned());
    if let Some((old_stamp, old)) = memo.entries.remove(&id) {
        memo.bytes -= plugin.len() + key.len() + old_stamp.len() + old.len();
    }
    let bytes = plugin.len() + key.len() + stamp.len() + value.len();
    if stamp.is_empty() || value.is_empty() || bytes > MAX_ENTRY_BYTES {
        return;
    }
    if memo.bytes + bytes > MAX_TOTAL_BYTES || memo.entries.len() >= 128 {
        memo.entries.clear();
        memo.bytes = 0;
    }
    memo.bytes += bytes;
    memo.entries.insert(id, (stamp.to_owned(), value));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stamp_follows_writes_and_memo_is_scoped_to_its_plugin() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("history.db");
        assert_eq!(sqlite_stamp(&path), "");
        let conn = rusqlite::Connection::open(&path).unwrap();
        conn.execute_batch("CREATE TABLE t(v); INSERT INTO t VALUES (1);")
            .unwrap();
        let first = sqlite_stamp(&path);
        assert_eq!(sqlite_stamp(&path), first);
        conn.execute_batch("UPDATE t SET v = 2;").unwrap();
        let second = sqlite_stamp(&path);
        assert_ne!(second, first);

        set("memo-test", "k", &second, "value".into());
        assert_eq!(get("memo-test", "k", &second), "value");
        assert_eq!(get("memo-test", "k", &first), "");
        assert_eq!(get("other", "k", &second), "");
    }

    #[test]
    fn stamp_tracks_wal_reuse_and_skips_uncertain_revisions() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("usage.db");
        let conn = rusqlite::Connection::open(&path).unwrap();
        conn.execute_batch(
            "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;
            CREATE TABLE t(v); INSERT INTO t VALUES (1);",
        )
        .unwrap();
        let first = sqlite_stamp(&path);
        assert!(!first.is_empty());
        assert_eq!(sqlite_stamp(&path), first);
        let wal_size = || std::fs::metadata(sidecar(&path, "-wal")).unwrap().len();
        let len = wal_size();
        conn.execute_batch("PRAGMA wal_checkpoint(RESTART); UPDATE t SET v = 2;")
            .unwrap();
        assert_eq!(wal_size(), len);
        let second = sqlite_stamp(&path);
        assert!(!second.is_empty());
        assert_ne!(second, first);
        conn.execute_batch("UPDATE t SET v = 3;").unwrap();
        assert_eq!(wal_size(), len);
        assert_ne!(sqlite_stamp(&path), second);
        drop(conn);
        std::fs::write(sidecar(&path, "-journal"), b"busy").unwrap();
        assert!(sqlite_stamp(&path).is_empty());
    }
}
