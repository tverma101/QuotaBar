//! Windows plugin bridge to the shared Devin local token scanner.

use quotabar_engine::accounting::{DayZone, UsageHistoryWindow};
use quotabar_engine::context::{CancelToken, now_timestamp};
use quotabar_engine::pricing::ModelPricing;
use quotabar_engine::providers::devin::transcripts::DevinTranscriptUsageScanner;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

#[derive(Debug, PartialEq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct TokenDay {
    date: String,
    total_tokens: i64,
}

#[derive(Default)]
struct HistoryScanner {
    source: Option<(PathBuf, PathBuf, DevinTranscriptUsageScanner)>,
}

pub(crate) fn scan(cache_dir: &Path, cancel: &CancelToken) -> io::Result<Vec<TokenDay>> {
    static SCANNER: OnceLock<Mutex<HistoryScanner>> = OnceLock::new();
    let roots = data_roots(
        std::env::var_os("XDG_DATA_HOME")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from),
        std::env::var_os("APPDATA")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .or_else(dirs::data_dir),
        dirs::home_dir(),
        dirs::data_local_dir(),
    );
    let Some(cli_dir) = locate_cli(&roots)? else {
        return Ok(Vec::new());
    };
    SCANNER
        .get_or_init(Mutex::default)
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .scan(&cli_dir, cache_dir, now_timestamp(), cancel)
}

fn data_roots(
    xdg: Option<PathBuf>,
    roaming: Option<PathBuf>,
    home: Option<PathBuf>,
    local: Option<PathBuf>,
) -> Vec<PathBuf> {
    [
        xdg,
        roaming,
        home.map(|home| home.join(".local/share")),
        local,
    ]
    .into_iter()
    .flatten()
    .collect()
}

fn locate_cli(roots: &[PathBuf]) -> io::Result<Option<PathBuf>> {
    let mut transcripts = None;
    for root in roots {
        let cli = root.join("devin/cli");
        if cli.join("sessions.db").try_exists()? || cli.join("sessions").try_exists()? {
            return Ok(Some(cli));
        }
        if transcripts.is_none() && cli.join("transcripts").try_exists()? {
            transcripts = Some(cli);
        }
    }
    Ok(transcripts)
}

impl HistoryScanner {
    fn scan(
        &mut self,
        cli: &Path,
        cache_dir: &Path,
        now: f64,
        cancel: &CancelToken,
    ) -> io::Result<Vec<TokenDay>> {
        static PRICING: OnceLock<Arc<ModelPricing>> = OnceLock::new();
        if self
            .source
            .as_ref()
            .is_some_and(|(root, cache, _)| root != cli || cache != cache_dir)
        {
            self.source = None;
        }
        let (_, _, scanner) = self.source.get_or_insert_with(|| {
            (
                cli.to_path_buf(),
                cache_dir.to_path_buf(),
                DevinTranscriptUsageScanner::new(
                    cli.join("transcripts"),
                    Some(cli.join("sessions.db")),
                    Some(cache_dir.to_path_buf()),
                ),
            )
        });
        let days = UsageHistoryWindow::lifetime_days(now, DayZone::Local);
        scanner
            .scan_checked(
                days,
                now,
                &|| PRICING.get_or_init(Arc::default).clone(),
                cancel,
            )
            .map(|scan| {
                scan.into_iter()
                    .flat_map(|scan| scan.series.daily)
                    .filter(|day| day.total_tokens > 0)
                    .map(|day| TokenDay {
                        date: day.date,
                        total_tokens: day.total_tokens,
                    })
                    .collect()
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::{Connection, params};
    use serde_json::json;
    use std::fs;
    use std::io::Write;

    #[test]
    fn roaming_history_combines_sqlite_and_session_logs_without_double_counting() {
        let temp = tempfile::tempdir().unwrap();
        let roaming = temp.path().join("Redirected Roaming");
        let cli = roaming.join("devin/cli");
        let logs = cli.join("sessions/session-a");
        fs::create_dir_all(&logs).unwrap();
        let local = temp.path().join("Local");
        fs::create_dir_all(local.join("devin/cli/transcripts")).unwrap();
        let roots = data_roots(None, Some(roaming), None, Some(local));
        assert_eq!(locate_cli(&roots).unwrap(), Some(cli.clone()));

        let conn = Connection::open(cli.join("sessions.db")).unwrap();
        conn.execute_batch("PRAGMA journal_mode = WAL; CREATE TABLE message_nodes (row_id INTEGER PRIMARY KEY, created_at INTEGER NOT NULL, chat_message TEXT NOT NULL);").unwrap();
        let timestamp = quotabar_engine::time::parse_iso8601("2026-12-10T12:00:00Z").unwrap();
        let message = |id: &str, input| {
            json!({
                "role": "assistant",
                "metadata": {"request_id": id, "metrics": {"input_tokens": input, "cache_read_tokens": 5, "output_tokens": 2}}
            })
        };
        for (id, input) in [("old", 3), ("both", 13)] {
            conn.execute(
                "INSERT INTO message_nodes (created_at, chat_message) VALUES (?1, ?2)",
                params![timestamp as i64, message(id, input).to_string()],
            )
            .unwrap();
        }
        let path = logs.join("log.jsonl");
        let mut log = fs::File::create(&path).unwrap();
        let node = |id, request, input| {
            json!({
                "kind": "node", "at": timestamp as i64,
                "node": {"id": id, "message": message(request, input)}
            })
        };
        writeln!(log, "{}", node(1, "both", 12)).unwrap();
        writeln!(log, "{}", node(1, "both", 13)).unwrap();
        writeln!(log, "{}", node(2, "both", 13)).unwrap();
        write!(log, "{}", node(3, "new", 23)).unwrap();
        let mut scanner = HistoryScanner::default();
        let cache = temp.path().join("cache");
        let now = timestamp + 60.0;
        let cancel = CancelToken::new();
        assert_eq!(
            scanner.scan(&cli, &cache, now, &cancel).unwrap()[0].total_tokens,
            30
        );
        writeln!(log).unwrap();
        assert_eq!(
            scanner.scan(&cli, &cache, now, &cancel).unwrap()[0].total_tokens,
            60
        );
        writeln!(log, "invalid").unwrap();
        assert_eq!(
            scanner.scan(&cli, &cache, now, &cancel).unwrap_err().kind(),
            io::ErrorKind::InvalidData
        );
    }
}
