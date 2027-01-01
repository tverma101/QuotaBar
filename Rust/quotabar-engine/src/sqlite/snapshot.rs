//! One ordinarily locked SQLite snapshot for a sequence of bounded read-only queries.

use super::query::{check_cancelled, query_text_on_connection};
use super::{bound_query, deadline_in, open_for_query_mode, SqliteError, QUERY_TIMEOUT};
use crate::context::CancelToken;
use rusqlite::Connection;
use std::path::Path;

/// Closing the owned connection releases its read transaction on success, failure or cancellation.
/// Normal SQLite locking is essential even for initially sidecarless WAL sources: `immutable=1`
/// disables the coordination that protects a reader against a later writer/checkpoint. SQLite may
/// create its standard WAL/SHM coordination files, but the connection cannot change source data.
pub(crate) struct ReadSnapshot {
    connection: Connection,
    cancel: CancelToken,
}

impl ReadSnapshot {
    pub(crate) fn open(
        path: &Path,
        allow_wal_retry: bool,
        cancel: &CancelToken,
    ) -> Result<Option<Self>, SqliteError> {
        check_cancelled(Some(cancel))?;
        let Some(connection) = open_for_query_mode(
            path,
            allow_wal_retry,
            deadline_in(QUERY_TIMEOUT),
            Some(cancel),
            false,
        )?
        else {
            return Ok(None);
        };
        connection.execute_batch("BEGIN DEFERRED TRANSACTION")?;
        check_cancelled(Some(cancel))?;
        Ok(Some(Self {
            connection,
            cancel: cancel.clone(),
        }))
    }

    pub(crate) fn query_text(&self, sql: &str) -> Result<Option<String>, SqliteError> {
        check_cancelled(Some(&self.cancel))?;
        // Preserve the previous per-statement budget rather than sharing five seconds among
        // all statements in a scan. The caller's cancellation/deadline still bounds the scan.
        bound_query(
            &self.connection,
            deadline_in(QUERY_TIMEOUT),
            Some(&self.cancel),
        )?;
        query_text_on_connection(&self.connection, sql, Some(&self.cancel))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::ErrorCode;
    use std::time::Duration;

    #[test]
    fn initially_sidecarless_wal_snapshot_blocks_checkpoint_and_keeps_old_rows() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("closed # WAL.db");
        {
            let setup = Connection::open(&path).unwrap();
            setup
                .execute_batch(
                    "PRAGMA journal_mode=WAL;
                CREATE TABLE counts(tokens); INSERT INTO counts VALUES (1);",
                )
                .unwrap();
        }
        for suffix in ["-wal", "-shm"] {
            assert!(!super::super::with_suffix(&path, suffix).exists());
        }
        let snapshot = ReadSnapshot::open(&path, true, &CancelToken::new())
            .unwrap()
            .unwrap();
        assert_eq!(
            snapshot
                .query_text("SELECT tokens FROM counts")
                .unwrap()
                .as_deref(),
            Some("1")
        );
        let writer = Connection::open(&path).unwrap();
        writer.busy_timeout(Duration::ZERO).unwrap();
        writer.execute_batch("UPDATE counts SET tokens=2;").unwrap();
        let blocked: i64 = writer
            .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |r| r.get(0))
            .unwrap();
        assert_eq!(
            blocked, 1,
            "read snapshot must prevent checkpointing newer pages"
        );
        assert_eq!(
            snapshot
                .query_text("SELECT tokens FROM counts")
                .unwrap()
                .as_deref(),
            Some("1")
        );
        drop(snapshot);
        let blocked: i64 = writer
            .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |r| r.get(0))
            .unwrap();
        assert_eq!(
            blocked, 0,
            "dropping the snapshot must release its read lock"
        );
        let next = ReadSnapshot::open(&path, true, &CancelToken::new())
            .unwrap()
            .unwrap();
        assert_eq!(
            next.query_text("SELECT tokens FROM counts")
                .unwrap()
                .as_deref(),
            Some("2")
        );
    }

    #[test]
    fn rollback_snapshot_rejects_writes_and_releases_on_cancellation() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("rollback.db");
        let writer = Connection::open(&path).unwrap();
        writer.busy_timeout(Duration::ZERO).unwrap();
        writer
            .execute_batch("CREATE TABLE counts(tokens); INSERT INTO counts VALUES (1);")
            .unwrap();
        let cancel = CancelToken::new();
        let snapshot = ReadSnapshot::open(&path, true, &cancel).unwrap().unwrap();
        assert!(snapshot.query_text("UPDATE counts SET tokens=99").is_err());
        assert_eq!(
            snapshot
                .query_text("SELECT tokens FROM counts")
                .unwrap()
                .as_deref(),
            Some("1")
        );
        writer
            .execute_batch("BEGIN IMMEDIATE; UPDATE counts SET tokens=2;")
            .unwrap();
        assert_eq!(
            writer
                .execute_batch("COMMIT")
                .unwrap_err()
                .sqlite_error_code(),
            Some(ErrorCode::DatabaseBusy)
        );
        cancel.cancel();
        assert!(snapshot.query_text("SELECT tokens FROM counts").is_err());
        drop(snapshot);
        writer.execute_batch("COMMIT").unwrap();
        assert_eq!(
            writer
                .query_row("SELECT tokens FROM counts", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            2
        );
        assert!(ReadSnapshot::open(&path, true, &cancel).is_err());
    }
}
