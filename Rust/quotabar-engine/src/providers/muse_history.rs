//! Native Muse Code session receipts and owner-local extra folder settings.

use super::muse::{discover_session_files, sessions_directory};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

const LIMIT: u64 = 65_536;

#[derive(Serialize, Deserialize)]
struct Config {
    version: u32,
    directories: Vec<PathBuf>,
}

fn config_file(home: &Path) -> PathBuf {
    home.join(".quotabar/muse-history.json")
}

fn read_bounded<T: serde::de::DeserializeOwned>(file: File) -> io::Result<T> {
    let mut bytes = Vec::new();
    file.take(LIMIT + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > LIMIT {
        return Err(invalid("Muse Code history settings are too large"));
    }
    serde_json::from_slice(&bytes).map_err(io::Error::other)
}

pub fn directories(home: &Path) -> io::Result<Vec<PathBuf>> {
    let file = match File::open(config_file(home)) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error),
    };
    let settings: Config = read_bounded(file)?;
    if settings.version != 1 || !settings.directories.iter().all(|p| valid_path(p)) {
        return Err(invalid("Invalid Muse Code history settings"));
    }
    Ok(settings.directories)
}

pub fn set_directories(home: &Path, values: &[String]) -> io::Result<Vec<PathBuf>> {
    let mut unique = BTreeSet::new();
    for value in values {
        let path = match value
            .strip_prefix("~/")
            .or_else(|| value.strip_prefix("~\\"))
        {
            Some(relative) => home.join(relative),
            None => PathBuf::from(value),
        };
        if !valid_path(&path) || !path.is_dir() {
            return Err(invalid(
                "Enter an absolute path to an existing Muse Code sessions folder",
            ));
        }
        let path = fs::canonicalize(path)?;
        if !valid_path(&path) {
            return Err(invalid("Invalid Muse Code sessions folder"));
        }
        unique.insert(path);
    }
    let directories = Vec::from_iter(unique);
    let data = serde_json::to_vec(&Config {
        version: 1,
        directories: directories.clone(),
    })?;
    if data.len() as u64 > LIMIT {
        return Err(invalid("Muse Code history settings are too large"));
    }
    let dest = config_file(home);
    let parent = dest.parent().expect("Muse settings file has a parent");
    fs::create_dir_all(parent)?;
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(io::Error::other)?
        .as_nanos();
    let temp = parent.join(format!(".muse-history-{}-{nonce}.tmp", std::process::id()));
    let mut options = OpenOptions::new();
    options.create_new(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(&temp)?;
    let result = (|| {
        file.write_all(&data)?;
        file.sync_all()?;
        drop(file);
        fs::rename(&temp, &dest)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result?;
    Ok(directories)
}

fn valid_path(path: &Path) -> bool {
    path.is_absolute()
        && path
            .to_str()
            .is_some_and(|s| !s.chars().any(char::is_control))
}

pub(crate) fn t3_roots(home: &Path, native: &Path) -> Vec<PathBuf> {
    #[derive(Deserialize)]
    struct Cache {
        version: u32,
        entries: HashMap<String, String>,
    }
    let Ok(file) = File::open(home.join(".t3/userdata/usage-muse-home-cache-v1.json")) else {
        return Vec::new();
    };
    let Ok(cache) = read_bounded::<Cache>(file) else {
        return Vec::new();
    };
    if cache.version != 1 {
        return Vec::new();
    }
    let native = native.canonicalize().ok();
    let roots = cache
        .entries
        .into_values()
        .map(PathBuf::from)
        .filter(|path| valid_path(path))
        .filter_map(|path| path.join("sessions").canonicalize().ok())
        .filter(|path| native.as_ref() != Some(path))
        .collect::<BTreeSet<_>>();
    roots.into_iter().collect()
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Day {
    pub date: String,
    pub total_tokens: i64,
    pub models: BTreeMap<String, i64>,
}

type ReceiptId = (bool, String);
#[derive(Clone)]
struct Receipt {
    id: ReceiptId,
    date: String,
    model: String,
    tokens: i64,
}

pub fn scan(
    home: &Path,
    now: f64,
    cutoff: f64,
    expired: impl Fn() -> bool,
) -> io::Result<Vec<Day>> {
    let native = std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .filter(|p| valid_path(p))
        .map(|path| path.join("muse/sessions"))
        .unwrap_or_else(|| sessions_directory(home));
    let bridge = std::env::var_os("QUOTABAR_OPENCODE_MUSE_SESSIONS")
        .map(PathBuf::from)
        .filter(|p| valid_path(p))
        .and_then(|p| p.canonicalize().ok());
    let mut seen = HashSet::new();
    let mut days = BTreeMap::<String, Day>::new();
    let zone = (
        crate::accounting::day_key(cutoff),
        chrono::Local::now().offset().local_minus_utc(),
    );
    let mut visited = HashSet::new();
    let mut fold = |roots: &[PathBuf]| -> io::Result<bool> {
        let mut found = false;
        let mut line = Vec::new();
        for file in discover_session_files(roots)? {
            if bridge
                .as_ref()
                .is_some_and(|root| file.path.starts_with(root))
            {
                continue;
            }
            visited.insert(file.path.clone());
            let cached = file_cache()
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get(&file.path)
                .filter(|entry| {
                    entry.revision == file.revision && entry.cutoff == cutoff && entry.zone == zone
                })
                .map(|entry| entry.receipts.clone());
            let receipts = match cached {
                Some(receipts) => receipts,
                None => {
                    let mut reader = BufReader::new(File::open(&file.path)?);
                    let mut receipts = Vec::new();
                    let mut ahead = false;
                    loop {
                        if expired() {
                            return Err(io::Error::new(
                                io::ErrorKind::TimedOut,
                                "Muse Code history scan timed out",
                            ));
                        }
                        line.clear();
                        if reader.read_until(b'\n', &mut line)? == 0 || !line.ends_with(b"\n") {
                            break;
                        }
                        if let Some(receipt) = parse(&line, cutoff, now + 300.0, &mut ahead)? {
                            receipts.push(receipt);
                        }
                    }
                    let receipts = std::sync::Arc::new(receipts);
                    if !ahead && crate::scan::Revision::read(&file.path).ok() == Some(file.revision)
                    {
                        file_cache()
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .insert(
                                file.path.clone(),
                                CachedFile {
                                    revision: file.revision,
                                    cutoff,
                                    zone: zone.clone(),
                                    receipts: receipts.clone(),
                                },
                            );
                    }
                    receipts
                }
            };
            for receipt in receipts.iter() {
                found = true;
                if seen.insert(receipt.id.clone()) {
                    let day = days.entry(receipt.date.clone()).or_insert_with(|| Day {
                        date: receipt.date.clone(),
                        total_tokens: 0,
                        models: BTreeMap::new(),
                    });
                    day.total_tokens = day.total_tokens.saturating_add(receipt.tokens);
                    let count = day.models.entry(receipt.model.clone()).or_default();
                    *count = count.saturating_add(receipt.tokens);
                }
            }
        }
        Ok(found)
    };
    if !fold(std::slice::from_ref(&native))? {
        fold(&t3_roots(home, &native))?;
    }
    fold(&directories(home)?)?;
    file_cache()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .retain(|path, _| visited.contains(path));
    Ok(days.into_values().collect())
}

/// Receipts already read from one unchanged session file.
struct CachedFile {
    revision: crate::scan::Revision,
    cutoff: f64,
    zone: (String, i32),
    receipts: std::sync::Arc<Vec<Receipt>>,
}

fn file_cache() -> &'static std::sync::Mutex<HashMap<PathBuf, CachedFile>> {
    static CACHE: std::sync::OnceLock<std::sync::Mutex<HashMap<PathBuf, CachedFile>>> =
        std::sync::OnceLock::new();
    CACHE.get_or_init(Default::default)
}

fn parse(line: &[u8], cutoff: f64, max: f64, ahead: &mut bool) -> io::Result<Option<Receipt>> {
    let marker = |word: &[u8]| memchr::memmem::find(line, word).is_some();
    if !marker(br#""model_completed""#)
        && !marker(br#""automated_review_completed""#)
        && !(marker(br#""goal_usage_attribution""#)
            && (marker(br#""reminder_child""#) || marker(br#""compaction""#)))
    {
        return Ok(None);
    }
    let entry: Value = serde_json::from_slice(line)?;
    if entry["schema_version"] != 1
        || entry["record_type"] != "event"
        || entry["payload_type"] != "runtime.session"
        || !matches!(entry["payload_schema_version"].as_i64(), Some(1 | 3))
        || entry["stream"]["kind"] != "session"
    {
        return Ok(None);
    }
    let payload = &entry["payload"];
    let event = &payload["event"];
    let record = &event["record"];
    let (kind, totals, key, model) = match event["kind"].as_str() {
        Some("model_completed" | "automated_review_completed") => (
            false,
            &event["usage"],
            payload["source_run_record_id"]
                .as_str()
                .or_else(|| entry["id"].as_str()),
            event["model"]
                .as_str()
                .or_else(|| event["model"]["model_id"].as_str()),
        ),
        Some("goal_usage_attribution")
            if record["usage_family"] == "compaction"
                || (record["usage_family"] == "provider"
                    && record["owner"]["owner_type"] == "reminder_child") =>
        {
            let quantity = &record["quantity"];
            if record["schema_version"] != 1
                || quantity["reported"] != true
                || quantity["unit"] != "tokens"
            {
                return Ok(None);
            }
            (true, quantity, record["usage_id"].as_str(), None)
        }
        _ => return Ok(None),
    };
    let timestamp = entry["recorded_at"]
        .as_i64()
        .filter(|value| (1..=9_000_000_000_000_000).contains(value))
        .ok_or_else(|| invalid("Invalid Muse Code receipt timestamp"))? as f64
        / 1_000_000.0;
    if timestamp > max {
        *ahead = true;
        return Ok(None);
    }
    if timestamp < cutoff {
        return Ok(None);
    }
    let count = |field: &str| {
        if totals[field].is_null() {
            return Ok(0);
        }
        totals[field]
            .as_i64()
            .filter(|value| (0..=1_000_000_000_000_000).contains(value))
            .ok_or_else(|| invalid("Invalid Muse Code token count"))
    };
    let tokens = count("input_tokens")? + count("output_tokens")?;
    if tokens == 0 {
        return Ok(None);
    }
    let id = key
        .filter(|key| !key.is_empty())
        .ok_or_else(|| invalid("Invalid Muse Code receipt ID"))?;
    Ok(Some(Receipt {
        id: (kind, id.to_string()),
        date: crate::accounting::day_key(timestamp),
        model: model
            .filter(|name| !name.is_empty())
            .unwrap_or("Unattributed")
            .to_string(),
        tokens,
    }))
}

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn deduplicates_copied_completions_and_counts_auxiliary_tokens() {
        let home = tempfile::tempdir().unwrap();
        let stock = sessions_directory(home.path()).join("stock");
        let extra = home.path().join("extra").join("sessions").join("archive");
        fs::create_dir_all(&stock).unwrap();
        fs::create_dir_all(&extra).unwrap();
        let config = extra.parent().unwrap().to_string_lossy().to_string();
        set_directories(home.path(), &[config.clone(), config]).unwrap();
        assert_eq!(directories(home.path()).unwrap().len(), 1);
        let now = chrono::Utc::now().timestamp() as f64;
        let at = (now * 1_000_000.0) as i64;
        let main = json!({"schema_version":1,"record_type":"event","payload_type":"runtime.session","payload_schema_version":1,"stream":{"kind":"session"},"id":"one", "recorded_at": at, "payload": { "event": {
            "kind":"model_completed", "model":"ember", "usage":{"input_tokens":120,"output_tokens":30}
        }}});
        let auxiliary = json!({"schema_version":1,"record_type":"event","payload_type":"runtime.session","payload_schema_version":1,"stream":{"kind":"session"},"recorded_at": at, "payload":{"event":{"kind":"goal_usage_attribution","record": {
            "schema_version":1,"usage_id":"one", "usage_family":"compaction", "quantity":{"reported":true,"unit":"tokens","input_tokens":40,"output_tokens":10}
        }}}});
        fs::write(stock.join("session.jsonl"), format!("{main}\n")).unwrap();
        fs::write(
            extra.join("session.jsonl"),
            format!("{main}\n{auxiliary}\n{auxiliary}\n"),
        )
        .unwrap();
        let days = scan(home.path(), now, now - 86400.0, || false).unwrap();
        assert_eq!(days[0].total_tokens, 200);
        assert_eq!(days[0].models["Unattributed"], 50);
        let again = scan(home.path(), now, now - 86400.0, || false).unwrap();
        assert_eq!(again[0].total_tokens, 200);

        let mut later = main.clone();
        later["id"] = json!("two");
        later["recorded_at"] = json!(at + 600_000_000);
        fs::write(stock.join("session.jsonl"), format!("{main}\n{later}\n")).unwrap();
        let early = scan(home.path(), now, now - 86400.0, || false).unwrap();
        assert_eq!(early.iter().map(|day| day.total_tokens).sum::<i64>(), 200);
        let due = scan(home.path(), now + 600.0, now - 86400.0, || false).unwrap();
        assert_eq!(due.iter().map(|day| day.total_tokens).sum::<i64>(), 350);
    }
}
