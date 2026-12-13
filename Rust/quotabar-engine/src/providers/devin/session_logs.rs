//! Append-only Devin CLI session logs. A node can be rewritten before its request completes.

use super::sessions::DevinSessionEntry;
use crate::context::CancelToken;
use crate::model::ModelUsageEntry;
use crate::pricing::TokenBreakdown;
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

#[derive(Default)]
pub(super) struct SessionLogs {
    files: Vec<DiscoveredFile>,
    by_file: HashMap<PathBuf, (Revision, Vec<DevinSessionEntry>)>,
    entries: Arc<Vec<DevinSessionEntry>>,
}

impl SessionLogs {
    pub(super) fn scan(
        &mut self,
        directory: &Path,
        cancel: &CancelToken,
    ) -> io::Result<Arc<Vec<DevinSessionEntry>>> {
        let files = discover(directory, cancel)?;
        if files == self.files {
            return Ok(self.entries.clone());
        }
        for file in &files {
            check_cancelled(cancel)?;
            if self
                .by_file
                .get(&file.path)
                .is_some_and(|(revision, _)| *revision == file.revision)
            {
                continue;
            }
            self.by_file
                .insert(file.path.clone(), (file.revision, read_file(file, cancel)?));
        }
        let paths: HashSet<_> = files.iter().map(|file| file.path.as_path()).collect();
        self.by_file
            .retain(|path, _| paths.contains(path.as_path()));
        // Walk latest copies first. A request shared by multiple nodes still counts once.
        let mut seen = HashSet::new();
        let entries = files
            .iter()
            .rev()
            .flat_map(|file| self.by_file[&file.path].1.iter().rev())
            .filter(|entry| entry.request_id.as_deref().is_none_or(|id| seen.insert(id)))
            .cloned()
            .collect();
        self.files = files;
        self.entries = Arc::new(entries);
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

fn read_file(file: &DiscoveredFile, cancel: &CancelToken) -> io::Result<Vec<DevinSessionEntry>> {
    let mut nodes = HashMap::new();
    let mut line_number = 0;
    let mut damaged = false;
    reader::read_lines(&file.path, 0, file.revision.size, |line| {
        if cancel.is_cancelled() {
            return false;
        }
        if line.iter().all(u8::is_ascii_whitespace) {
            return true;
        }
        line_number += 1;
        match serde_json::from_slice::<Value>(line)
            .ok()
            .and_then(parse_record)
        {
            Some(Some((node, entry))) => {
                nodes.insert(node, (line_number, entry));
            }
            Some(None) => {}
            None => {
                damaged = true;
            }
        }
        !damaged
    })?;
    check_cancelled(cancel)?;
    if damaged {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "invalid Devin session log record",
        ));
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
    let mut entries: Vec<_> = nodes
        .into_values()
        .filter_map(|(line, entry)| entry.map(|entry| (line, entry)))
        .collect();
    entries.sort_unstable_by_key(|(line, _)| *line);
    Ok(entries.into_iter().map(|(_, entry)| entry).collect())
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
