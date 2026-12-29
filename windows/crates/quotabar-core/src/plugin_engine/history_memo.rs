//! Reuse of derived local history between probes while its SQLite source is unchanged.

use quotabar_engine::scan::Revision;
use std::collections::HashMap;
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

/// Identifies one version of a SQLite database and its write-ahead log. Empty when unreadable.
pub(crate) fn sqlite_stamp(path: &Path) -> String {
    let Ok(main) = Revision::read(path) else {
        return String::new();
    };
    // The change counter moves on every write even where timestamps are coarse.
    let mut header = [0u8; 28];
    let counter = std::fs::File::open(path)
        .and_then(|mut file| file.read_exact(&mut header))
        .map(|()| u32::from_be_bytes([header[24], header[25], header[26], header[27]]))
        .unwrap_or(0);
    let sidecar = |suffix: &str| {
        let mut name = path.as_os_str().to_os_string();
        name.push(suffix);
        Revision::read(Path::new(&name))
            .ok()
            .filter(|revision| revision.size > 0)
            .map(revision_text)
            .unwrap_or_default()
    };
    format!(
        "{}#{counter}|{}|{}",
        revision_text(main),
        sidecar("-wal"),
        sidecar("-journal")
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
    if let Some((_, old)) = memo.entries.remove(&id) {
        memo.bytes -= old.len();
    }
    if stamp.is_empty() || value.len() > MAX_ENTRY_BYTES {
        return;
    }
    if memo.bytes + value.len() > MAX_TOTAL_BYTES {
        memo.entries.clear();
        memo.bytes = 0;
    }
    memo.bytes += value.len();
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
}
