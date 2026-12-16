//! Append-only Devin CLI session logs. A node can be rewritten before its request completes.
//!
//! Each file keeps a checkpoint just past the last complete line it folded into its node map,
//! plus a sampled signature of the bytes before that point — the same resumable semantics as
//! `crate::scan::incremental`: an unchanged file is reused, an appended file resumes parsing at
//! the checkpoint, and a rewrite, truncation, or rotation re-parses in full. A trailing line
//! without a newline stays past the checkpoint, so it is re-read (and counted once) when its
//! newline lands. Cancellation keeps the lines already read as progress but publishes nothing:
//! the returned entries and the discovered-file list only change once every file has been read.

use super::sessions::DevinSessionEntry;
use crate::context::CancelToken;
use crate::model::ModelUsageEntry;
use crate::pricing::TokenBreakdown;
use crate::qlog;
use crate::scan::{
    discover::{DiscoveredFile, Revision},
    reader,
};
use crate::time;
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::Arc;

/// One node's latest state: the non-blank line that produced it and its entry, or `None` when
/// the node's latest record carries no measured assistant call (a rewrite retracting the entry).
/// The entry is shared: resuming an append clones the node map, and the per-file fold shares the
/// same allocations, so neither pass deep-copies every retained entry.
type NodeWinner = (u64, Option<Arc<DevinSessionEntry>>);

#[derive(Default, Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct SessionLogStats {
    pub appended: usize,
    pub full: usize,
    pub bytes_read: u64,
}

struct Checkpoint {
    /// The revision this checkpoint describes. After a cancelled read this is the discovered
    /// revision truncated to `committed_end`, so the next scan sees the unread rest as appended.
    revision: Revision,
    /// Offset just past the last complete line folded into `nodes`.
    committed_end: u64,
    /// Sampled signature of `[0, committed_end)`; a mismatch on the next scan proves a rewrite.
    anchor: Option<[u8; 16]>,
    /// Non-blank lines folded into `nodes` so far (the ordering key for node rewrites).
    line_number: u64,
    nodes: HashMap<i64, NodeWinner>,
    /// Winners folded from `nodes` at the last completed read, sharing `nodes`' allocations.
    /// A progress-only checkpoint keeps the previous fold; it is never published until a
    /// completed read replaces it.
    entries: Arc<Vec<Arc<DevinSessionEntry>>>,
}

enum ReadOutcome {
    Completed {
        checkpoint: Checkpoint,
        appended: bool,
        bytes_read: u64,
    },
    Progress {
        checkpoint: Checkpoint,
        bytes_read: u64,
    },
}

#[derive(Default)]
pub(super) struct SessionLogs {
    files: Vec<DiscoveredFile>,
    by_file: HashMap<PathBuf, Checkpoint>,
    entries: Arc<Vec<DevinSessionEntry>>,
    last_stats: SessionLogStats,
}

impl SessionLogs {
    pub(super) fn scan(
        &mut self,
        directory: &Path,
        cancel: &CancelToken,
    ) -> io::Result<Arc<Vec<DevinSessionEntry>>> {
        let files = discover(directory, cancel)?;
        if files == self.files {
            self.last_stats = SessionLogStats::default();
            return Ok(self.entries.clone());
        }
        let mut stats = SessionLogStats::default();
        for file in &files {
            check_cancelled(cancel)?;
            if self
                .by_file
                .get(&file.path)
                .is_some_and(|checkpoint| checkpoint.revision == file.revision)
            {
                continue;
            }
            // Any error leaves the published entries and file list untouched; files already
            // read keep their new checkpoints, so the next scan continues from there.
            let outcome = {
                let base = self.by_file.get(&file.path);
                read_file(file, base, cancel)
            }?;
            match outcome {
                ReadOutcome::Completed {
                    checkpoint,
                    appended,
                    bytes_read,
                } => {
                    if appended {
                        stats.appended += 1;
                    } else {
                        stats.full += 1;
                    }
                    stats.bytes_read += bytes_read;
                    self.by_file.insert(file.path.clone(), checkpoint);
                }
                ReadOutcome::Progress {
                    checkpoint,
                    bytes_read,
                } => {
                    stats.bytes_read += bytes_read;
                    self.by_file.insert(file.path.clone(), checkpoint);
                    self.last_stats = stats;
                    return Err(io::ErrorKind::Interrupted.into());
                }
            }
        }
        let paths: HashSet<_> = files.iter().map(|file| file.path.as_path()).collect();
        self.by_file
            .retain(|path, _| paths.contains(path.as_path()));
        // Walk latest copies first. A request shared by multiple nodes still counts once.
        let mut seen = HashSet::new();
        let entries = files
            .iter()
            .rev()
            .flat_map(|file| self.by_file[&file.path].entries.iter().rev())
            .filter(|entry| entry.request_id.as_deref().is_none_or(|id| seen.insert(id)))
            .map(|entry| (**entry).clone())
            .collect();
        self.files = files;
        self.entries = Arc::new(entries);
        self.last_stats = stats;
        if self.last_stats.appended > 0 {
            qlog!(
                Debug,
                "devin-session-logs",
                "resumed {} appended log(s) from checkpoint; {} full parse(s), {} bytes read",
                self.last_stats.appended,
                self.last_stats.full,
                self.last_stats.bytes_read
            );
        }
        Ok(self.entries.clone())
    }
}

fn discover(directory: &Path, cancel: &CancelToken) -> io::Result<Vec<DiscoveredFile>> {
    let children = match fs::read_dir(directory) {
        Ok(children) => children,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error),
    };
    let mut files = Vec::new();
    for child in children {
        check_cancelled(cancel)?;
        let child = child?;
        if !child.file_type()?.is_dir() {
            continue;
        }
        let path = child.path().join("log.jsonl");
        match fs::symlink_metadata(&path) {
            Ok(meta) if meta.is_file() => files.push(DiscoveredFile {
                path,
                revision: Revision::of(&meta),
            }),
            Ok(_) => continue,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        }
    }
    files.sort_by(|a, b| a.path.cmp(&b.path));
    Ok(files)
}

fn check_cancelled(cancel: &CancelToken) -> io::Result<()> {
    if cancel.is_cancelled() {
        Err(io::ErrorKind::Interrupted.into())
    } else {
        Ok(())
    }
}

/// Whether the checkpointed prefix still describes the file: same inode, grown (never shrunk
/// or same-size rewritten), and the sampled signature of the parsed bytes is unchanged.
fn can_append(file: &DiscoveredFile, base: &Checkpoint) -> bool {
    let Some(anchor) = base.anchor else {
        return false;
    };
    base.revision.same_file(&file.revision)
        && file.revision.size > base.revision.size
        && base.committed_end <= file.revision.size
        && reader::prefix_anchor(&file.path, base.committed_end).is_ok_and(|now| now == anchor)
}

fn progress_checkpoint(
    file: &DiscoveredFile,
    consumed: u64,
    line_number: u64,
    nodes: HashMap<i64, NodeWinner>,
    entries: Arc<Vec<Arc<DevinSessionEntry>>>,
) -> Checkpoint {
    Checkpoint {
        revision: Revision {
            size: consumed,
            ..file.revision
        },
        committed_end: consumed,
        anchor: reader::prefix_anchor(&file.path, consumed).ok(),
        line_number,
        nodes,
        entries,
    }
}

fn read_file(
    file: &DiscoveredFile,
    base: Option<&Checkpoint>,
    cancel: &CancelToken,
) -> io::Result<ReadOutcome> {
    if cancel.is_cancelled() {
        return Err(io::ErrorKind::Interrupted.into());
    }
    let resume = base.filter(|base| can_append(file, base));
    let start = resume.map_or(0, |checkpoint| checkpoint.committed_end);
    let mut line_number = resume.map_or(0, |checkpoint| checkpoint.line_number);
    let mut nodes: HashMap<i64, NodeWinner> =
        resume.map_or_else(HashMap::new, |checkpoint| checkpoint.nodes.clone());
    let mut consumed = start;
    let mut damaged = false;
    let summary = reader::read_lines(&file.path, start, file.revision.size, |line| {
        if cancel.is_cancelled() {
            return false;
        }
        let next = consumed + line.len() as u64 + 1;
        if line.iter().all(u8::is_ascii_whitespace) {
            consumed = next;
            return true;
        }
        line_number += 1;
        match serde_json::from_slice::<Value>(line)
            .ok()
            .and_then(parse_record)
        {
            Some(Some((node, entry))) => {
                nodes.insert(node, (line_number, entry.map(Arc::new)));
                consumed = next;
                true
            }
            Some(None) => {
                consumed = next;
                true
            }
            None => {
                damaged = true;
                false
            }
        }
    })?;
    let bytes_read = summary.bytes_read;
    if damaged {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "invalid Devin session log record",
        ));
    }
    // Cancellation stops the reader early (or lands just after the last line): keep the lines
    // already folded as progress, but publish nothing and leave the last-good cache in place.
    if cancel.is_cancelled() {
        // At EOF a progress-only checkpoint would match the exact file revision. The next
        // scan would skip the file even though its cached entries still describe the old fold.
        if consumed == start || consumed == file.revision.size {
            return Err(io::ErrorKind::Interrupted.into());
        }
        let entries =
            resume.map_or_else(|| Arc::default(), |checkpoint| checkpoint.entries.clone());
        return Ok(ReadOutcome::Progress {
            checkpoint: progress_checkpoint(file, consumed, line_number, nodes, entries),
            bytes_read,
        });
    }
    let after = Revision::read(&file.path)?;
    if after != file.revision
        && (!after.same_file(&file.revision) || after.size <= file.revision.size)
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "Devin session log changed while reading",
        ));
    }
    let anchor = reader::prefix_anchor(&file.path, consumed)?;
    let entries = Arc::new(fold_nodes(&nodes));
    Ok(ReadOutcome::Completed {
        checkpoint: Checkpoint {
            revision: file.revision,
            committed_end: consumed,
            anchor: Some(anchor),
            line_number,
            nodes,
            entries,
        },
        appended: resume.is_some(),
        bytes_read,
    })
}

/// The measured winners in line order; retracted nodes (`None`) drop out.
fn fold_nodes(nodes: &HashMap<i64, NodeWinner>) -> Vec<Arc<DevinSessionEntry>> {
    let mut winners: Vec<&NodeWinner> = nodes.values().collect();
    winners.sort_unstable_by_key(|(line, _)| *line);
    winners
        .into_iter()
        .filter_map(|(_, entry)| entry.clone())
        .collect()
}

fn parse_record(record: Value) -> Option<Option<(i64, Option<DevinSessionEntry>)>> {
    if record.get("kind")?.as_str()? != "node" {
        return Some(None);
    }
    let node = record.get("node")?;
    let id = node.get("id")?.as_i64()?;
    let message = node.get("message")?;
    let metadata = &message["metadata"];
    if message["role"].as_str()? != "assistant" || metadata["metrics"].is_null() {
        return Some(Some((id, None)));
    }
    let metrics = metadata["metrics"].as_object()?;
    let count = |key| match metrics.get(key) {
        None | Some(Value::Null) => Some(0),
        Some(value) => value
            .as_i64()
            .filter(|n| (0..=1_000_000_000_000_000).contains(n)),
    };
    let tokens = TokenBreakdown {
        input: count("input_tokens")?,
        output: count("output_tokens")?,
        cache_read: count("cache_read_tokens")?,
        cache_write_5m: count("cache_creation_tokens")?,
        ..Default::default()
    };
    if tokens.total_tokens() == 0 {
        return Some(Some((id, None)));
    }
    let timestamp = metadata["created_at"]
        .as_str()
        .and_then(time::parse_iso8601)
        .or_else(|| record["at"].as_f64())?;
    let model = metadata["generation_model"]
        .as_str()
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .unwrap_or(ModelUsageEntry::UNATTRIBUTED)
        .to_owned();
    let request_id = metadata["request_id"]
        .as_str()
        .filter(|id| !id.is_empty())
        .map(str::to_owned);
    Some(Some((
        id,
        Some(DevinSessionEntry {
            timestamp,
            model,
            tokens,
            request_id,
        }),
    )))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::io::Write as _;

    const TS: &str = "2026-06-10T10:00:00.000Z";

    /// A worker-style measured node line: an assistant call with metrics, plus the payload noise
    /// a live session carries around it.
    fn node_line(id: i64, request: &str, input: i64, output: i64) -> String {
        json!({
            "kind": "node",
            "at": 1_781_000_000.0,
            "payload": "x".repeat(113),
            "node": {
                "id": id,
                "message": {
                    "role": "assistant",
                    "content": [{"type": "text", "text": "tool result"}],
                    "metadata": {
                        "metrics": {
                            "input_tokens": input,
                            "output_tokens": output,
                            "cache_read_tokens": 7,
                            "cache_creation_tokens": 3
                        },
                        "created_at": TS,
                        "generation_model": "swe-2-max",
                        "request_id": request
                    }
                }
            }
        })
        .to_string()
    }

    /// The node rewritten before its request completes: no metrics, so it retracts the entry.
    fn tombstone_line(id: i64) -> String {
        json!({
            "kind": "node",
            "at": 1_781_000_001.0,
            "node": {
                "id": id,
                "message": {
                    "role": "assistant",
                    "metadata": {"created_at": TS, "generation_model": "swe-2-max"}
                }
            }
        })
        .to_string()
    }

    fn text_of(lines: &[String]) -> String {
        lines.iter().map(|line| format!("{line}\n")).collect()
    }

    fn write_session(root: &Path, name: &str, text: &str) -> PathBuf {
        let dir = root.join(name);
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("log.jsonl");
        fs::write(&path, text).unwrap();
        path
    }

    fn append_text(path: &Path, text: &str) {
        fs::OpenOptions::new()
            .append(true)
            .open(path)
            .unwrap()
            .write_all(text.as_bytes())
            .unwrap();
    }

    fn entry_for<'a>(
        entries: &'a [DevinSessionEntry],
        request: &str,
    ) -> Option<&'a DevinSessionEntry> {
        entries
            .iter()
            .find(|entry| entry.request_id.as_deref() == Some(request))
    }

    fn total_tokens(entries: &[DevinSessionEntry]) -> i64 {
        entries
            .iter()
            .map(|entry| entry.tokens.total_tokens())
            .sum()
    }

    fn scan(logs: &mut SessionLogs, root: &Path) -> Arc<Vec<DevinSessionEntry>> {
        logs.scan(root, &CancelToken::new()).unwrap()
    }

    #[test]
    fn append_resumes_from_checkpoint_and_only_reads_the_append() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("sessions");
        // A live worker log: measured nodes interleaved with events and blank lines.
        let mut lines = Vec::new();
        let mut expected: i64 = 0;
        for i in 0..5_000i64 {
            if i % 500 == 0 {
                lines.push(
                    json!({"kind": "event", "at": 1_781_000_000.0, "payload": "y".repeat(61)})
                        .to_string(),
                );
            }
            if i % 1_000 == 0 {
                lines.push(String::new());
            }
            lines.push(node_line(i, &format!("req-{i}"), 100 + i, 10));
            expected += 120 + i;
        }
        let path = write_session(&root, "aaa", &text_of(&lines));
        let size1 = fs::metadata(&path).unwrap().len();

        let mut logs = SessionLogs::default();
        let entries = scan(&mut logs, &root);
        assert_eq!(entries.len(), 5_000);
        assert_eq!(total_tokens(&entries), expected);
        assert_eq!(logs.last_stats.full, 1);
        assert_eq!(logs.last_stats.bytes_read, size1);

        // One append rewrites node 42, retracts node 43, and adds node 5000. The pre-fix scan
        // re-read all `size1` bytes here; the checkpointed scan reads only the appended chunk.
        let chunk = text_of(&[
            node_line(42, "req-42", 9_999, 1),
            tombstone_line(43),
            json!({"kind": "event", "at": 1_781_000_002.0}).to_string(),
            String::new(),
            node_line(5_000, "req-new", 500, 50),
        ]);
        append_text(&path, &chunk);
        let entries = scan(&mut logs, &root);
        expected += 10_010 - (120 + 42) - (120 + 43) + 560;
        assert_eq!(logs.last_stats.appended, 1);
        assert_eq!(logs.last_stats.full, 0);
        assert_eq!(logs.last_stats.bytes_read, chunk.len() as u64);
        assert!(logs.last_stats.bytes_read < size1 / 10);
        assert_eq!(entries.len(), 5_000);
        assert_eq!(entry_for(&entries, "req-42").unwrap().tokens.input, 9_999);
        assert!(entry_for(&entries, "req-43").is_none());
        assert_eq!(entry_for(&entries, "req-new").unwrap().tokens.input, 500);
        assert_eq!(total_tokens(&entries), expected);

        // A partial tail is not counted until its newline lands, then it is counted once.
        let tail = node_line(5_001, "req-tail", 700, 70);
        let half = tail.len() / 2;
        append_text(&path, &tail[..half]);
        let entries = scan(&mut logs, &root);
        assert_eq!(logs.last_stats.appended, 1);
        assert_eq!(logs.last_stats.bytes_read, half as u64);
        assert_eq!(entries.len(), 5_000);
        assert!(entry_for(&entries, "req-tail").is_none());

        append_text(&path, &format!("{}\n", &tail[half..]));
        let entries = scan(&mut logs, &root);
        expected += 780;
        assert_eq!(logs.last_stats.appended, 1);
        // The completed fragment line is re-read whole from the checkpoint, then counted once.
        assert_eq!(logs.last_stats.bytes_read, (tail.len() + 1) as u64);
        assert_eq!(entries.len(), 5_001);
        assert_eq!(entry_for(&entries, "req-tail").unwrap().tokens.input, 700);
        assert_eq!(total_tokens(&entries), expected);

        // Cross-file dedup walks latest copies first: `bbb`'s copy of req-42 wins.
        let bbb_text = text_of(&[
            node_line(9_000, "req-42", 111, 1),
            node_line(9_001, "req-b", 222, 2),
        ]);
        let bbb = write_session(&root, "bbb", &bbb_text);
        let entries = scan(&mut logs, &root);
        assert_eq!(logs.last_stats.full, 1);
        assert_eq!(logs.last_stats.bytes_read, bbb_text.len() as u64);
        assert_eq!(entries.len(), 5_002);
        assert_eq!(entry_for(&entries, "req-42").unwrap().tokens.input, 111);
        assert_eq!(total_tokens(&entries), expected - 10_010 + 122 + 234);
        expected += -10_010 + 122 + 234;

        // Retracting `bbb`'s copy resurfaces `aaa`'s version of the same request.
        let retract = text_of(&[tombstone_line(9_000)]);
        append_text(&bbb, &retract);
        let entries = scan(&mut logs, &root);
        assert_eq!(logs.last_stats.appended, 1);
        assert_eq!(logs.last_stats.bytes_read, retract.len() as u64);
        assert_eq!(entry_for(&entries, "req-42").unwrap().tokens.input, 9_999);
        assert_eq!(total_tokens(&entries), expected - 122 + 10_010);

        // A rewrite of the checkpointed prefix cannot resume: it re-parses in full.
        let rewritten = text_of(&[node_line(1, "req-rewritten", 1_234, 10)]);
        fs::write(&path, &rewritten).unwrap();
        let entries = scan(&mut logs, &root);
        assert_eq!(logs.last_stats.full, 1);
        assert_eq!(logs.last_stats.bytes_read, rewritten.len() as u64);
        assert_eq!(entries.len(), 2);
        assert!(entry_for(&entries, "req-rewritten").is_some());
        assert!(entry_for(&entries, "req-42").is_none());
        assert!(entry_for(&entries, "req-b").is_some());

        // Rotation (a new inode at the same path) also re-parses in full.
        let rotated = text_of(&[node_line(2, "req-rotated", 4_321, 10)]);
        let staging = path.with_extension("tmp");
        fs::write(&staging, &rotated).unwrap();
        fs::rename(&staging, &path).unwrap();
        let entries = scan(&mut logs, &root);
        assert_eq!(logs.last_stats.full, 1);
        assert_eq!(logs.last_stats.bytes_read, rotated.len() as u64);
        assert_eq!(entries.len(), 2);
        assert!(entry_for(&entries, "req-rotated").is_some());
        assert!(entry_for(&entries, "req-rewritten").is_none());
    }

    #[test]
    fn cancelled_and_malformed_appends_publish_nothing_and_recover() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("sessions");
        let first: Vec<String> = (0..100i64)
            .map(|i| node_line(i, &format!("req-{i}"), 10, 1))
            .collect();
        let path = write_session(&root, "aaa", &text_of(&first));

        let mut logs = SessionLogs::default();
        let published = scan(&mut logs, &root);
        assert_eq!(published.len(), 100);

        let chunk: Vec<String> = (100..110i64)
            .map(|i| node_line(i, &format!("req-{i}"), 20, 1))
            .collect();
        let chunk_text = text_of(&chunk);
        append_text(&path, &chunk_text);

        // A cancelled scan publishes nothing: neither the entries nor the file list move.
        let cancelled = CancelToken::new();
        cancelled.cancel();
        let error = logs.scan(&root, &cancelled).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::Interrupted);
        assert!(Arc::ptr_eq(&logs.entries, &published));
        assert_eq!(logs.files.len(), 1);
        assert_eq!(logs.files[0].revision.size, text_of(&first).len() as u64);

        // The next scan resumes from the checkpoint and reads only the appended chunk.
        let entries = scan(&mut logs, &root);
        assert_eq!(logs.last_stats.appended, 1);
        assert_eq!(logs.last_stats.bytes_read, chunk_text.len() as u64);
        assert_eq!(entries.len(), 110);
        assert_eq!(total_tokens(&entries), 100 * 21 + 10 * 31);
        let published = entries;

        // A malformed appended record fails the scan and keeps the last published entries.
        append_text(
            &path,
            &format!("{{broken\n{}\n", node_line(200, "req-200", 30, 1)),
        );
        let error = logs.scan(&root, &CancelToken::new()).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert!(Arc::ptr_eq(&logs.entries, &published));

        // Dropping the damaged tail (leaving the checkpointed prefix intact) recovers by
        // resuming the append: only the replacement line is read.
        let mut fixed = first.clone();
        fixed.extend(chunk);
        let last = node_line(200, "req-200", 30, 1);
        fixed.push(last.clone());
        fs::write(&path, text_of(&fixed)).unwrap();
        let entries = scan(&mut logs, &root);
        assert_eq!(logs.last_stats.appended, 1);
        assert_eq!(logs.last_stats.bytes_read, (last.len() + 1) as u64);
        assert_eq!(entries.len(), 111);
        assert_eq!(total_tokens(&entries), 100 * 21 + 10 * 31 + 41);
    }
}
