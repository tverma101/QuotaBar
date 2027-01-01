//! Native, in-process, read-only SQLite access to other apps' databases.
//!
//! Replaces the Swift backend's `/usr/bin/sqlite3` subprocess per query. Two techniques adapted from
//! rsusage (MIT, © 2026 Coobyk, <https://github.com/coobyk/rsusage>, `src/agents/sqlite.rs`):
//!
//! - open read-only without SQLite's internal mutex (each connection is used by one thread), and
//! - a cheap *source signature* over the database and its `-wal` / `-journal` siblings, so callers can
//!   skip an unchanged database entirely instead of querying it on every refresh.

use crate::context::CancelToken;
use rusqlite::{Connection, ErrorCode, OpenFlags};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

#[path = "sqlite_stamp.rs"]
mod stamp;
pub use stamp::{file_stamp, FileStamp};

#[derive(Debug)]
pub enum SqliteError {
    /// The database exists but could not be opened or queried (locked, corrupt, permission denied).
    Unreadable(String),
}

impl std::fmt::Display for SqliteError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            SqliteError::Unreadable(message) => f.write_str(message),
        }
    }
}

impl std::error::Error for SqliteError {}

impl From<rusqlite::Error> for SqliteError {
    fn from(error: rusqlite::Error) -> Self {
        SqliteError::Unreadable(error.to_string())
    }
}

/// Open `path` read-only. `Ok(None)` when the file does not exist (a truly absent source).
///
pub fn open_read_only(path: &Path) -> Result<Option<Connection>, SqliteError> {
    open_for_query(path, false, deadline_in(QUERY_TIMEOUT), None)
}

const QUERY_TIMEOUT: Duration = Duration::from_secs(5);
const MAX_QUERY_TIMEOUT: Duration = Duration::from_secs(60);

/// [`open_read_only`] with a caller-chosen budget for the connection's whole query sequence. The
/// five-second default suits probes and small stores; a scanner that deliberately chunks a large
/// full-history fold can spend longer in total while keeping every individual statement bounded.
pub fn open_read_only_within(
    path: &Path,
    timeout: Duration,
) -> Result<Option<Connection>, SqliteError> {
    open_read_only_for_scan(path, false, timeout)
}

/// [`open_read_only_within`] with optional WAL shared-memory retry for multi-statement read-only
/// transactions (`BEGIN DEFERRED TRANSACTION`) over another app's live WAL database.
pub fn open_read_only_for_scan(
    path: &Path,
    allow_wal_retry: bool,
    timeout: Duration,
) -> Result<Option<Connection>, SqliteError> {
    let timeout = timeout.clamp(Duration::from_millis(100), MAX_QUERY_TIMEOUT);
    open_for_query(path, allow_wal_retry, deadline_in(timeout), None)
}

fn open_for_query(
    path: &Path,
    allow_wal_retry: bool,
    deadline: Instant,
    cancel: Option<&CancelToken>,
) -> Result<Option<Connection>, SqliteError> {
    open_for_query_mode(path, allow_wal_retry, deadline, cancel, true)
}

fn open_for_query_mode(
    path: &Path,
    allow_wal_retry: bool,
    deadline: Instant,
    cancel: Option<&CancelToken>,
    allow_immutable: bool,
) -> Result<Option<Connection>, SqliteError> {
    match path.metadata() {
        Ok(metadata) if metadata.is_file() => {}
        Ok(_) => {
            return Err(SqliteError::Unreadable(
                "SQLite source is not a regular file.".into(),
            ))
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(SqliteError::Unreadable(error.to_string())),
    }
    let immutable = allow_immutable && is_closed_wal(path)?;
    let open = |name: &Path, access| -> rusqlite::Result<Connection> {
        let conn = Connection::open_with_flags(name, access | OpenFlags::SQLITE_OPEN_NO_MUTEX)?;
        bound_query(&conn, deadline, cancel)?;
        conn.pragma_update(None, "query_only", true)?;
        crate::sqlite_sha3::register(&conn)?;
        // Touch the schema now so WAL open failures surface inside the retry boundary.
        conn.query_row("SELECT count(*) FROM sqlite_master", [], |_| Ok(()))?;
        Ok(conn)
    };
    if immutable {
        // Even a READONLY handle can create WAL sidecars in a writable source directory.
        // A closed WAL database has all committed pages in the main file.
        let absolute =
            std::path::absolute(path).map_err(|e| SqliteError::Unreadable(e.to_string()))?;
        let uri = reqwest::Url::from_file_path(absolute)
            .map_err(|_| SqliteError::Unreadable("Could not encode SQLite source path.".into()))?;
        let uri = immutable_sqlite_uri(uri);
        let connection = open(
            Path::new(&uri),
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_URI,
        )?;
        if !is_closed_wal(path)? {
            return Err(SqliteError::Unreadable(
                "SQLite source changed while opening.".into(),
            ));
        }
        return Ok(Some(connection));
    }
    match open(path, OpenFlags::SQLITE_OPEN_READ_ONLY) {
        Err(ref error)
            if allow_wal_retry
                && error.sqlite_error_code() == Some(ErrorCode::CannotOpen)
                && Instant::now() < deadline =>
        {
            // The read/write handle can initialize WAL shared memory. There is no CREATE flag and
            // query_only prevents writes through this handle.
            open(path, OpenFlags::SQLITE_OPEN_READ_WRITE)
                .map(Some)
                .map_err(Into::into)
        }
        result => result.map(Some).map_err(Into::into),
    }
}

fn immutable_sqlite_uri(mut uri: reqwest::Url) -> String {
    if let Some(host) = uri.host_str() {
        // Keep the UNC server in the path because SQLite rejects remote URI authorities.
        return format!("file:////{host}{}?immutable=1", uri.path());
    }
    uri.set_query(Some("immutable=1"));
    uri.into()
}

fn is_closed_wal(path: &Path) -> Result<bool, SqliteError> {
    for suffix in ["-wal", "-shm", "-journal"] {
        if with_suffix(path, suffix)
            .try_exists()
            .map_err(|e| SqliteError::Unreadable(e.to_string()))?
        {
            return Ok(false);
        }
    }
    let mut file = std::fs::File::open(path).map_err(|e| SqliteError::Unreadable(e.to_string()))?;
    let mut header = [0u8; 20];
    match file.read_exact(&mut header) {
        Ok(()) => Ok(&header[..16] == b"SQLite format 3\0" && header[18..20] == [2, 2]),
        Err(error) if error.kind() == std::io::ErrorKind::UnexpectedEof => Ok(false),
        Err(error) => Err(SqliteError::Unreadable(error.to_string())),
    }
}

fn deadline_in(timeout: Duration) -> Instant {
    Instant::now() + crate::cpu_budget::stretch(timeout)
}

/// Stop a query at `deadline` and charge its CPU time to the scan allowance. Time spent waiting for
/// that allowance does not count against the query, whether the wait came inside a statement or
/// between two rows, when the caller asked its cancel token.
fn bound_query(
    conn: &Connection,
    deadline: Instant,
    cancel: Option<&CancelToken>,
) -> rusqlite::Result<()> {
    conn.busy_timeout(
        Duration::from_secs(1).min(deadline.saturating_duration_since(Instant::now())),
    )?;
    let already_waited = crate::cpu_budget::thread_waited();
    let cancel = cancel.cloned();
    conn.progress_handler(
        1000,
        Some(move || {
            if cancel.as_ref().is_some_and(CancelToken::is_stopped) {
                return true;
            }
            crate::cpu_budget::checkpoint_inherited();
            let waited = crate::cpu_budget::thread_waited().saturating_sub(already_waited);
            cancel.as_ref().is_some_and(CancelToken::is_stopped)
                || Instant::now() >= deadline + waited
        }),
    );
    Ok(())
}

mod query;
mod snapshot;
pub(crate) use query::query_text_with_options;
pub use query::{query_text, query_text_cancellable, query_text_within};
pub(crate) use snapshot::ReadSnapshot;

/// Visit each result row without materializing the query as one text blob. Usage scanners use
/// this for their wide history queries: it avoids SQLite's `json_group_array` encoding and the
/// second JSON decode that would otherwise allocate a `Value` tree for every row.
pub(crate) fn for_each_row_within<F>(
    path: &Path,
    sql: &str,
    allow_wal_retry: bool,
    timeout: Duration,
    mut visit: F,
) -> Result<(), SqliteError>
where
    F: FnMut(&rusqlite::Row<'_>) -> Result<(), String>,
{
    let timeout = timeout.clamp(Duration::from_millis(100), MAX_QUERY_TIMEOUT);
    let Some(conn) = open_for_query(path, allow_wal_retry, deadline_in(timeout), None)? else {
        return Ok(());
    };
    let mut statement = conn.prepare(sql)?;
    if !statement.readonly() {
        return Err(SqliteError::Unreadable(
            "Expected a read-only SQLite query.".into(),
        ));
    }
    let mut rows = statement.query([])?;
    while let Some(row) = rows.next()? {
        visit(row).map_err(SqliteError::Unreadable)?;
    }
    Ok(())
}

/// Run an intentional write, such as persisting Cursor's rotated token. SQL stays inside the
/// process, and errors avoid returning SQL text that could contain a credential.
pub fn execute(path: &Path, sql: &str) -> Result<(), SqliteError> {
    let flags = OpenFlags::SQLITE_OPEN_READ_WRITE
        | OpenFlags::SQLITE_OPEN_CREATE
        | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    (|| {
        let conn = Connection::open_with_flags(path, flags)?;
        bound_query(&conn, deadline_in(QUERY_TIMEOUT), None)?;
        conn.execute_batch(sql)
    })()
    .map_err(|error| {
        SqliteError::Unreadable(match error.sqlite_error_code() {
            Some(code) => format!("SQLite write failed ({code:?})."),
            None => "SQLite write failed.".into(),
        })
    })
}

/// First column of the first row as text. `Ok(None)` when the database or the row is absent.
pub fn query_value(path: &Path, sql: &str) -> Result<Option<String>, SqliteError> {
    let Some(conn) = open_read_only(path)? else {
        return Ok(None);
    };
    let mut statement = conn.prepare(sql)?;
    let mut rows = statement.query([])?;
    match rows.next()? {
        Some(row) => Ok(value_as_text(row.get_ref(0)?)),
        None => Ok(None),
    }
}

/// Like [`query_value`], but a missing table is an absent source rather than an error (an app that
/// was installed but never signed in has an empty database).
pub fn query_value_tolerating_missing_table(
    path: &Path,
    sql: &str,
) -> Result<Option<String>, SqliteError> {
    match query_value(path, sql) {
        Err(SqliteError::Unreadable(message)) if message.contains("no such table") => Ok(None),
        other => other,
    }
}

pub fn value_as_text(value: rusqlite::types::ValueRef<'_>) -> Option<String> {
    use rusqlite::types::ValueRef;
    match value {
        ValueRef::Null => None,
        ValueRef::Integer(i) => Some(i.to_string()),
        ValueRef::Real(f) => Some(f.to_string()),
        ValueRef::Text(t) | ValueRef::Blob(t) => Some(String::from_utf8_lossy(t).into_owned()),
    }
}

/// The revision of a SQLite database: the stamps of the main file, its write-ahead log and its
/// rollback journal, including file identity and metadata-change time.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Default, serde::Serialize, serde::Deserialize)]
pub struct SourceSignature(pub Vec<Option<FileStamp>>);

impl SourceSignature {
    /// Missing sources and unavailable revision metadata must reach the reader instead of
    /// reusing potentially stale facts. Old serialized stamps also require a fresh read.
    pub fn is_reusable(&self) -> bool {
        self.0.first().is_some_and(Option::is_some)
            && self.0.iter().flatten().all(FileStamp::is_reliable)
    }
}

pub fn source_signature(path: &Path) -> SourceSignature {
    SourceSignature(sibling_paths(path).iter().map(|p| file_stamp(p)).collect())
}

fn sibling_paths(path: &Path) -> [PathBuf; 3] {
    let with_suffix = |suffix: &str| {
        let mut os = path.as_os_str().to_owned();
        os.push(suffix);
        PathBuf::from(os)
    };
    [
        path.to_path_buf(),
        with_suffix("-wal"),
        with_suffix("-journal"),
    ]
}

fn with_suffix(path: &Path, suffix: &str) -> PathBuf {
    let mut os = path.as_os_str().to_owned();
    os.push(suffix);
    PathBuf::from(os)
}

/// Recover a sidecarless WAL-mode SQLite database by cloning it into a private temp directory,
/// switching the clone alone to `journal_mode=DELETE`, and opening the clone read-only. Never
/// touches the source file or its directory, so SQLite never leaves `-wal`/`-shm` sidecars behind.
pub fn with_recovered_sidecarless_database<T>(
    path: &Path,
    op: impl FnOnce(&Connection) -> Result<T, SqliteError>,
) -> Result<T, SqliteError> {
    if with_suffix(path, "-wal").exists()
        || with_suffix(path, "-shm").exists()
        || with_suffix(path, "-journal").exists()
    {
        return Err(SqliteError::Unreadable(
            "Database already has journal sidecars.".into(),
        ));
    }
    let mut source = open_pinned_regular_file(path)?;
    let mut header = [0u8; 20];
    source
        .read_exact(&mut header)
        .map_err(|e| SqliteError::Unreadable(e.to_string()))?;
    if &header[..16] != b"SQLite format 3\0" || header[18] != 2 || header[19] != 2 {
        return Err(SqliteError::Unreadable(
            "Database is not a sidecarless WAL SQLite file.".into(),
        ));
    }
    let dir = tempfile::tempdir().map_err(|e| SqliteError::Unreadable(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| SqliteError::Unreadable(e.to_string()))?;
    }
    let snapshot = dir.path().join("snapshot.db");
    clone_or_copy_pinned(&mut source, &snapshot)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&snapshot, std::fs::Permissions::from_mode(0o600))
            .map_err(|e| SqliteError::Unreadable(e.to_string()))?;
    }
    {
        let rw = Connection::open_with_flags(
            &snapshot,
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?;
        bound_query(&rw, deadline_in(QUERY_TIMEOUT), None)?;
        rw.execute_batch("PRAGMA journal_mode=DELETE;")?;
    }
    let ro = open_for_query(&snapshot, false, deadline_in(QUERY_TIMEOUT), None)?
        .ok_or_else(|| SqliteError::Unreadable("Recovered snapshot missing.".into()))?;
    op(&ro)
}

fn open_pinned_regular_file(path: &Path) -> Result<std::fs::File, SqliteError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        // O_NOFOLLOW + O_NONBLOCK | O_CLOEXEC on macOS/Unix (macOS flags: 0x0100 | 0x0004 | 0x1000000).
        #[cfg(target_os = "macos")]
        const FLAGS: i32 = 0x0100 | 0x0004 | 0x1000000;
        #[cfg(not(target_os = "macos"))]
        const FLAGS: i32 = 0x20000 | 0x0800 | 0x80000; // O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC on Linux
        let file = std::fs::OpenOptions::new()
            .read(true)
            .custom_flags(FLAGS)
            .open(path)
            .map_err(|e| SqliteError::Unreadable(e.to_string()))?;
        let meta = file
            .metadata()
            .map_err(|e| SqliteError::Unreadable(e.to_string()))?;
        if !meta.is_file() {
            return Err(SqliteError::Unreadable(
                "Source database is not a regular file.".into(),
            ));
        }
        Ok(file)
    }
    #[cfg(not(unix))]
    {
        let sym =
            std::fs::symlink_metadata(path).map_err(|e| SqliteError::Unreadable(e.to_string()))?;
        if !sym.file_type().is_file() {
            return Err(SqliteError::Unreadable(
                "Source database is not a regular file.".into(),
            ));
        }
        std::fs::File::open(path).map_err(|e| SqliteError::Unreadable(e.to_string()))
    }
}

fn clone_or_copy_pinned(source: &mut std::fs::File, dst: &Path) -> Result<(), SqliteError> {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        use std::os::unix::io::AsRawFd;
        extern "C" {
            fn fclonefileat(
                srcfd: std::os::raw::c_int,
                dst_dirfd: std::os::raw::c_int,
                dst: *const std::os::raw::c_char,
                flags: u32,
            ) -> std::os::raw::c_int;
        }
        const AT_FDCWD: std::os::raw::c_int = -2;
        if let Ok(c_dst) = CString::new(dst.as_os_str().as_bytes()) {
            let rc = unsafe { fclonefileat(source.as_raw_fd(), AT_FDCWD, c_dst.as_ptr(), 0) };
            if rc == 0 {
                return Ok(());
            }
        }
    }
    source
        .seek(SeekFrom::Start(0))
        .map_err(|e| SqliteError::Unreadable(e.to_string()))?;
    let mut out = std::fs::File::create(dst).map_err(|e| SqliteError::Unreadable(e.to_string()))?;
    std::io::copy(source, &mut out).map_err(|e| SqliteError::Unreadable(e.to_string()))?;
    Ok(())
}

#[cfg(test)]
#[path = "sqlite_tests.rs"]
mod tests;
