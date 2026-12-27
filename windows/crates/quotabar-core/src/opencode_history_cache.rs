//! Read-side cache for the OpenCode Go plugin's local history projections.

use quotabar_engine::scan::Revision;
use sha2::{Digest, Sha256};
use std::collections::VecDeque;
use std::fs::File;
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

const MAX_WAL_BYTES: u64 = 1024 * 1024;
const MAX_CACHE_BYTES: usize = 8 * 1024 * 1024;
const MAX_ENTRIES: usize = 12;
const MAX_KEY_BYTES: usize = 4096;
const SQLITE_HEADER_BYTES: u64 = 100;

#[derive(PartialEq, Eq)]
struct FileVersion {
    #[cfg(windows)]
    identity: (u64, [u8; 16]),
    revision: Revision,
    digest: [u8; 32],
}

impl FileVersion {
    fn read(path: &Path, limit: u64, entire_file: bool) -> io::Result<Self> {
        let file = File::open(path)?;
        let metadata = file.metadata()?;
        let revision = Revision::of(&metadata);
        if !metadata.is_file() || (entire_file && revision.size > limit) {
            return Err(io::ErrorKind::InvalidData.into());
        }
        let size = if entire_file { revision.size } else { limit };
        let mut bytes = Vec::with_capacity(size as usize);
        (&file).take(limit).read_to_end(&mut bytes)?;
        if bytes.len() as u64 != size || revision != Revision::of(&file.metadata()?) {
            return Err(io::ErrorKind::InvalidData.into());
        }
        Ok(Self {
            #[cfg(windows)]
            identity: windows_file_id(&file)?,
            revision,
            digest: Sha256::digest(&bytes).into(),
        })
    }
}

#[cfg(windows)]
fn windows_file_id(file: &File) -> io::Result<(u64, [u8; 16])> {
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Storage::FileSystem::{
        FILE_ID_INFO, FileIdInfo, GetFileInformationByHandleEx,
    };

    // Copy the file ID so a cache entry never holds a handle that can delay deletion.
    let mut info = FILE_ID_INFO::default();
    // SAFETY: The borrowed file handle is live and the output buffer matches FileIdInfo.
    let ok = unsafe {
        GetFileInformationByHandleEx(
            file.as_raw_handle(),
            FileIdInfo,
            (&mut info as *mut FILE_ID_INFO).cast(),
            size_of::<FILE_ID_INFO>() as u32,
        )
    };
    if ok == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok((info.VolumeSerialNumber, info.FileId.Identifier))
}

#[derive(PartialEq, Eq)]
struct DatabaseVersion {
    main: FileVersion,
    wal: Option<FileVersion>,
}

impl DatabaseVersion {
    fn read(path: &Path) -> Option<Self> {
        let sidecar = |suffix: &str| {
            let mut name = path.as_os_str().to_owned();
            name.push(suffix);
            PathBuf::from(name)
        };
        // An active rollback journal makes the database header an insufficient witness. Skip the
        // cache until rollback or commit. A small WAL can be compared in full, even on Windows
        // filesystems that report the same timestamp for consecutive same-size writes.
        if sidecar("-journal").try_exists().ok()? {
            return None;
        }
        let main = FileVersion::read(path, SQLITE_HEADER_BYTES, false).ok()?;
        let wal = match FileVersion::read(&sidecar("-wal"), MAX_WAL_BYTES, true) {
            Ok(wal) => Some(wal),
            Err(error) if error.kind() == io::ErrorKind::NotFound => None,
            Err(_) => return None,
        };
        Some(Self { main, wal })
    }
}

struct Entry {
    path: PathBuf,
    sql: String,
    version: DatabaseVersion,
    rows: String,
}

#[derive(Default)]
struct Cache {
    entries: VecDeque<Entry>,
    bytes: usize,
}

impl Cache {
    fn take(&mut self, path: &Path, sql: &str) -> Option<Entry> {
        let i = self
            .entries
            .iter()
            .position(|entry| entry.path == path && entry.sql == sql)?;
        let entry = self.entries.remove(i)?;
        self.bytes -= entry.rows.len();
        Some(entry)
    }

    fn keep(&mut self, entry: Entry) {
        if entry.rows.len() > MAX_CACHE_BYTES {
            return;
        }
        self.take(&entry.path, &entry.sql);
        while self.entries.len() >= MAX_ENTRIES || self.bytes + entry.rows.len() > MAX_CACHE_BYTES {
            self.bytes -= self
                .entries
                .pop_front()
                .expect("cache accounts for its entries")
                .rows
                .len();
        }
        self.bytes += entry.rows.len();
        self.entries.push_back(entry);
    }
}

pub(crate) fn query(
    path: &Path,
    sql: &str,
    load: impl FnOnce() -> Result<String, String>,
) -> Result<String, String> {
    static CACHE: OnceLock<Mutex<Cache>> = OnceLock::new();
    query_with(
        CACHE.get_or_init(|| Mutex::new(Cache::default())),
        path,
        sql,
        load,
    )
}

fn query_with(
    cache: &Mutex<Cache>,
    path: &Path,
    sql: &str,
    load: impl FnOnce() -> Result<String, String>,
) -> Result<String, String> {
    if path.as_os_str().len() + sql.len() > MAX_KEY_BYTES {
        return load();
    }
    let version = DatabaseVersion::read(path);
    {
        let mut cache = cache.lock().unwrap_or_else(|error| error.into_inner());
        if let Some(entry) = cache.take(path, sql) {
            if version.as_ref() == Some(&entry.version) {
                let rows = entry.rows.clone();
                cache.keep(entry);
                return Ok(rows);
            }
        }
    }
    let rows = load()?;
    if let Some(version) = version
        && rows.len() <= MAX_CACHE_BYTES
        && DatabaseVersion::read(path).as_ref() == Some(&version)
    {
        cache
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .keep(Entry {
                path: path.to_path_buf(),
                sql: sql.to_owned(),
                version,
                rows: rows.clone(),
            });
    }
    Ok(rows)
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::{Connection, OpenFlags};
    use std::cell::Cell;

    const SQL: &str = "SELECT sum(tokens) FROM message";

    fn create_fixture(path: &Path, tokens: u32) -> Connection {
        let conn = Connection::open(path).unwrap();
        conn.execute_batch("CREATE TABLE message(tokens INTEGER NOT NULL)")
            .unwrap();
        conn.execute("INSERT INTO message VALUES (?1)", [tokens])
            .unwrap();
        conn
    }

    fn read_total(cache: &Mutex<Cache>, path: &Path, reads: &Cell<usize>) -> String {
        query_with(cache, path, SQL, || {
            reads.set(reads.get() + 1);
            let conn = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
            Ok(conn
                .query_row(SQL, [], |row| row.get::<_, u32>(0))
                .unwrap()
                .to_string())
        })
        .unwrap()
    }

    #[test]
    fn unchanged_database_is_read_only_once_and_replacement_refreshes() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("opencode.db");
        let cache = Mutex::new(Cache::default());
        let reads = Cell::new(0);
        drop(create_fixture(&path, 10));
        assert_eq!(read_total(&cache, &path, &reads), "10");
        assert_eq!(read_total(&cache, &path, &reads), "10");
        assert_eq!(reads.get(), 1);

        let replacement = dir.path().join("incoming.db");
        drop(create_fixture(&replacement, 25));
        assert_eq!(
            std::fs::metadata(&path).unwrap().len(),
            std::fs::metadata(&replacement).unwrap().len()
        );
        std::fs::rename(&path, dir.path().join("finished.db")).unwrap();
        std::fs::rename(&replacement, &path).unwrap();
        assert_eq!(read_total(&cache, &path, &reads), "25");
        assert_eq!(reads.get(), 2);
    }

    #[test]
    fn live_wal_edits_and_checkpoints_invalidate_cached_rows() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("opencode.db");
        let cache = Mutex::new(Cache::default());
        let reads = Cell::new(0);
        let conn = create_fixture(&path, 10);
        conn.execute_batch("PRAGMA journal_mode = WAL; PRAGMA wal_autocheckpoint = 0;")
            .unwrap();
        conn.execute("INSERT INTO message VALUES (20)", []).unwrap();
        assert_eq!(read_total(&cache, &path, &reads), "30");
        assert_eq!(read_total(&cache, &path, &reads), "30");
        assert_eq!(reads.get(), 1);
        // Rewrite an existing row, then reset the WAL with a checkpoint.
        conn.execute("UPDATE message SET tokens = 21 WHERE tokens = 20", [])
            .unwrap();
        assert_eq!(read_total(&cache, &path, &reads), "31");
        assert_eq!(reads.get(), 2);
        conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE)")
            .unwrap();
        assert_eq!(read_total(&cache, &path, &reads), "31");
        assert_eq!(reads.get(), 3);

        let wal_path = dir.path().join("opencode.db-wal");
        drop(conn);
        assert!(!wal_path.exists());
        let conn = Connection::open(&path).unwrap();
        conn.execute("INSERT INTO message VALUES (2)", []).unwrap();
        assert_eq!(read_total(&cache, &path, &reads), "33");
        assert_eq!(reads.get(), 4);
    }

    #[test]
    fn unsuccessful_unstable_and_uncacheable_queries_do_not_seed_cache() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("opencode.db");
        let conn = create_fixture(&path, 10);
        let cache = Mutex::new(Cache::default());
        assert!(query_with(&cache, &path, SQL, || Err("failed".to_owned())).is_err());
        assert!(cache.lock().unwrap().entries.is_empty());
        query_with(&cache, &path, SQL, || {
            conn.execute("INSERT INTO message VALUES (5)", []).unwrap();
            Ok("10".to_string())
        })
        .unwrap();
        assert!(cache.lock().unwrap().entries.is_empty());

        let wal = File::create(dir.path().join("opencode.db-wal")).unwrap();
        wal.set_len(MAX_WAL_BYTES + 1).unwrap();
        assert!(DatabaseVersion::read(&path).is_none());
        query_with(&cache, &path, SQL, || Ok("uncached".to_string())).unwrap();
        assert!(cache.lock().unwrap().entries.is_empty());
    }
}
