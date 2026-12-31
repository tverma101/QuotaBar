//! Pi coding-agent local session log scanner (Swift `PiUsageScanner`).
//!
//! Pi is a BYO-key agent that drives other providers' models, so its usage is attributed back to
//! the underlying QuotaBar provider (`claude`, `codex`, ...) rather than rendered on a card of its
//! own. Shared by Claude and Codex in Batch 3C.

use super::claude::util::{expand_home, since_date, stable_fingerprint};
use crate::accounting::{day_key, DailyUsageAccumulator, DayZone, LogUsageScan};
use crate::context::CancelToken;
use crate::host::{self, diagnostic_gate};
use crate::model::ModelUsageEntry;
use crate::paths;
use crate::pricing::{ModelPricing, TokenBreakdown};
use crate::qlog;
use crate::scan::{
    discover, Extensions, FileItems, IncrementalScanner, LineError, LineParser, Reader, Record,
    ScanError, ScanStore, Writer, FUTURE_TOLERANCE_SECONDS,
};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

pub fn card_id_for_pi_provider(provider: &str) -> Option<&'static str> {
    match provider {
        "anthropic" | "claude-agent-sdk" => Some("claude"),
        "openai-codex" => Some("codex"),
        "cursor" => Some("cursor"),
        "zai" | "zhipu" => Some("zai"),
        "google-antigravity" => Some("antigravity"),
        "github-copilot" => Some("copilot"),
        _ => None,
    }
}

pub fn sessions_directory(home: &Path, env: &dyn Fn(&str) -> Option<String>) -> PathBuf {
    if let Some(dir) = env("PI_CODING_AGENT_SESSION_DIR") {
        let trimmed = dir.trim();
        if !trimmed.is_empty() {
            return expand_home(home, trimmed);
        }
    }
    if let Some(cfg) = env("PI_CODING_AGENT_DIR") {
        let trimmed = cfg.trim();
        if !trimmed.is_empty() {
            return expand_home(home, trimmed).join("sessions");
        }
    }
    home.join(".pi/agent/sessions")
}

#[derive(Clone, Debug, PartialEq)]
pub struct PiEntry {
    pub id: Option<Arc<str>>,
    pub timestamp: f64,
    pub card_id: Arc<str>,
    pub model: Arc<str>,
    pub carried_cost: Option<f64>,
    pub tokens: TokenBreakdown,
    pub reported_total_tokens: i64,
}

impl Record for PiEntry {
    fn encode(&self, w: &mut Writer) {
        w.opt_str(self.id.as_deref());
        w.f64(self.timestamp);
        w.str(&self.card_id);
        w.str(&self.model);
        w.opt_f64(self.carried_cost);
        w.i64(self.tokens.input);
        w.i64(self.tokens.cache_write_5m);
        w.i64(self.tokens.cache_write_1h);
        w.i64(self.tokens.cache_read);
        w.i64(self.tokens.output);
        w.i64(self.reported_total_tokens);
    }

    fn decode(r: &mut Reader<'_>) -> Option<Self> {
        Some(PiEntry {
            id: r.opt_str()?,
            timestamp: r.f64()?,
            card_id: r.str()?,
            model: r.str()?,
            carried_cost: r.opt_f64()?,
            tokens: TokenBreakdown {
                input: r.i64()?,
                cache_write_5m: r.i64()?,
                cache_write_1h: r.i64()?,
                cache_read: r.i64()?,
                output: r.i64()?,
                is_fast: false,
            },
            reported_total_tokens: r.i64()?,
        })
    }
}

#[derive(Clone, Default)]
pub struct PiLineParser;

impl LineParser for PiLineParser {
    type Item = PiEntry;
    type State = ();
    const LAYOUT: u32 = 4;

    fn wants(&self, line: &[u8]) -> bool {
        memchr::memmem::find(line, br#""usage""#).is_some()
    }

    fn parse(
        &self,
        _state: &mut (),
        line: &[u8],
        out: &mut Vec<Self::Item>,
    ) -> Result<(), LineError> {
        if line.iter().all(u8::is_ascii_whitespace) {
            return Ok(());
        }
        if let Some(entry) = parse_line(line)? {
            out.push(entry);
        }
        Ok(())
    }

    fn contributing_timestamp(&self, item: &Self::Item) -> Option<f64> {
        if item.reported_total_tokens == 0 && item.carried_cost.unwrap_or(0.0) <= 0.0 {
            return None;
        }
        Some(item.timestamp)
    }
}

pub fn parse_line(line: &[u8]) -> Result<Option<PiEntry>, LineError> {
    // The caller only routes lines carrying the `"usage"` marker here, so a line that is not
    // a JSON object is a corrupt record, not an irrelevant one: fail the scan (last-good
    // history is preserved) instead of silently checkpointing past it.
    let obj = match serde_json::from_slice::<Value>(line) {
        Ok(Value::Object(obj)) => obj,
        Ok(_) => return Err(LineError("line is not a json object")),
        Err(_) => return Err(LineError("invalid json")),
    };
    if obj.get("type").and_then(Value::as_str) != Some("message") {
        return Ok(None);
    }
    let Some(msg) = obj.get("message").and_then(Value::as_object) else {
        return Err(LineError("missing message"));
    };
    if msg.get("role").and_then(Value::as_str) != Some("assistant") {
        return Ok(None);
    }
    let Some(provider_id) = msg.get("provider").and_then(Value::as_str) else {
        return Err(LineError("missing provider"));
    };
    let Some(card_id) = card_id_for_pi_provider(provider_id) else {
        return Ok(None);
    };
    let Some(ts_raw) = obj.get("timestamp").and_then(Value::as_str) else {
        return Err(LineError("missing timestamp"));
    };
    let Some(timestamp) = crate::time::parse_iso8601(ts_raw) else {
        return Err(LineError("invalid timestamp"));
    };
    let Some(usage) = msg.get("usage").and_then(Value::as_object) else {
        return Err(LineError("missing usage"));
    };

    let id = match obj.get("id") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => {
            let trimmed = s.trim();
            (!trimmed.is_empty()).then(|| Arc::from(trimmed))
        }
        Some(_) => return Err(LineError("invalid id")),
    };

    let input = strict_count(usage.get("input"), true).ok_or(LineError("invalid input"))?;
    let output = strict_count(usage.get("output"), true).ok_or(LineError("invalid output"))?;
    let cache_read =
        strict_count(usage.get("cacheRead"), false).ok_or(LineError("invalid cacheRead"))?;
    let cache_write =
        strict_count(usage.get("cacheWrite"), false).ok_or(LineError("invalid cacheWrite"))?;
    let cache_write_1h_raw =
        strict_count(usage.get("cacheWrite1h"), false).ok_or(LineError("invalid cacheWrite1h"))?;
    let reported_total =
        strict_count(usage.get("totalTokens"), true).ok_or(LineError("invalid totalTokens"))?;

    if cache_write_1h_raw > cache_write {
        return Err(LineError("cacheWrite1h exceeds cacheWrite"));
    }
    let bucket_total =
        i128::from(input) + i128::from(output) + i128::from(cache_read) + i128::from(cache_write);
    if bucket_total != i128::from(reported_total) {
        return Err(LineError("totalTokens does not match token buckets"));
    }
    let cache_write_1h = cache_write_1h_raw;
    let cache_write_5m = cache_write - cache_write_1h;

    let carried_cost = match usage.get("cost") {
        None | Some(Value::Null) => None,
        Some(Value::Object(cost)) => match cost.get("total") {
            None | Some(Value::Null) => None,
            Some(v) => {
                let Some(num) = crate::parse::number(Some(v)) else {
                    return Err(LineError("invalid carried cost"));
                };
                if !num.is_finite() || num < 0.0 || num > 1e12 {
                    return Err(LineError("out-of-range carried cost"));
                }
                Some(num)
            }
        },
        Some(_) => return Err(LineError("invalid cost object")),
    };

    let model: Arc<str> = match msg.get("model") {
        None | Some(Value::Null) => Arc::from(""),
        Some(Value::String(s)) => Arc::from(s.trim()),
        Some(_) => return Err(LineError("invalid model")),
    };

    Ok(Some(PiEntry {
        id,
        timestamp,
        card_id: Arc::from(card_id),
        model,
        carried_cost,
        tokens: TokenBreakdown {
            input,
            cache_write_5m,
            cache_write_1h,
            cache_read,
            output,
            is_fast: false,
        },
        reported_total_tokens: reported_total,
    }))
}

fn strict_count(value: Option<&Value>, required: bool) -> Option<i64> {
    match value {
        None | Some(Value::Null) => (!required).then_some(0),
        Some(Value::Bool(_)) => None,
        Some(Value::Number(n)) => {
            if let Some(i) = n.as_i64() {
                (0..=1_000_000_000_000_000).contains(&i).then_some(i)
            } else {
                let f = n.as_f64()?;
                (f.is_finite() && f >= 0.0 && f <= 1e15 && f.trunc() == f).then_some(f as i64)
            }
        }
        _ => None,
    }
}

pub fn dedup(entries: impl IntoIterator<Item = PiEntry>) -> Vec<PiEntry> {
    let mut seen: HashSet<Arc<str>> = HashSet::new();
    let mut out = Vec::new();
    for entry in entries {
        if let Some(id) = &entry.id {
            if !seen.insert(id.clone()) {
                continue;
            }
        }
        out.push(entry);
    }
    out
}

pub fn aggregate(
    entries: &[PiEntry],
    card_id: &str,
    since: f64,
    pricing: &ModelPricing,
) -> LogUsageScan {
    let mut accumulator = DailyUsageAccumulator::new();
    for entry in entries {
        if entry.card_id.as_ref() != card_id || entry.timestamp < since {
            continue;
        }
        let day = day_key(entry.timestamp);
        let trimmed = (!entry.model.is_empty()).then_some(entry.model.as_ref());
        let model_name = trimmed.unwrap_or(ModelUsageEntry::UNATTRIBUTED);
        let api_estimate = trimmed.and_then(|m| {
            pricing.estimated_cost_dollars(m, &entry.tokens, Some(entry.timestamp), true)
        });
        let cost = entry.carried_cost.filter(|c| *c > 0.0).or(api_estimate);
        if cost.is_none() && entry.reported_total_tokens > 0 {
            accumulator.add_unknown_model(&day, model_name);
        }
        accumulator.record_api_estimate(&day, api_estimate, entry.reported_total_tokens);
        accumulator.place_in_hour(
            &day,
            entry.timestamp,
            DayZone::Local,
            entry.reported_total_tokens,
            cost,
            true,
        );
        accumulator.add(&day, entry.reported_total_tokens, cost, model_name);
    }
    accumulator.build()
}

#[derive(Clone, Debug, PartialEq)]
pub enum PiScanResult {
    Complete(Option<LogUsageScan>),
    Incomplete,
}

pub struct PiUsageScanner {
    home: PathBuf,
    env: Arc<dyn Fn(&str) -> Option<String> + Send + Sync>,
    incremental: Option<Arc<IncrementalScanner<PiLineParser>>>,
}

impl PiUsageScanner {
    pub fn live() -> Self {
        PiUsageScanner {
            home: paths::home(),
            env: Arc::new(host::env_var),
            incremental: None,
        }
    }

    pub fn new(
        home: PathBuf,
        env: Arc<dyn Fn(&str) -> Option<String> + Send + Sync>,
        incremental: Option<Arc<IncrementalScanner<PiLineParser>>>,
    ) -> Self {
        PiUsageScanner {
            home,
            env,
            incremental,
        }
    }

    pub fn scan(
        &self,
        card_id: &str,
        days_back: usize,
        now: f64,
        pricing: &ModelPricing,
        cancel: &CancelToken,
    ) -> Option<LogUsageScan> {
        match self.scan_result(card_id, days_back, now, pricing, cancel) {
            PiScanResult::Complete(scan) => scan,
            PiScanResult::Incomplete => None,
        }
    }

    pub fn scan_result(
        &self,
        card_id: &str,
        days_back: usize,
        now: f64,
        pricing: &ModelPricing,
        cancel: &CancelToken,
    ) -> PiScanResult {
        if cancel.is_cancelled() {
            return PiScanResult::Incomplete;
        }
        let since = since_date(days_back, now);
        let dir = sessions_directory(&self.home, self.env.as_ref());
        let identity = dir.to_string_lossy().into_owned();
        let files = match discover(&dir, Extensions::Jsonl) {
            Ok(files) => files,
            Err(err) => {
                qlog!(
                    Warn,
                    host::plugin_tag("pi"),
                    "session directory could not be completely enumerated: {err}"
                );
                return PiScanResult::Incomplete;
            }
        };
        if cancel.is_cancelled() {
            return PiScanResult::Incomplete;
        }
        let scanner = self.scanner_for(&identity);
        if files.is_empty() {
            let _ = scanner.scan(&[], Some(since), cancel);
            return PiScanResult::Complete(None);
        }
        let scanned: Vec<FileItems<PiEntry>> = match scanner.scan(&files, Some(since), cancel) {
            Ok(s) => s,
            Err(ScanError::Cancelled) => return PiScanResult::Incomplete,
            Err(err) => {
                qlog!(
                    Warn,
                    host::plugin_tag("pi"),
                    "pi session scan incomplete: {err}"
                );
                return PiScanResult::Incomplete;
            }
        };
        // Filter to this card first, then dedup within it: a replayed message id on another
        // card's row must not swallow this card's row, and rows for other cards are never
        // cloned into this scan's working set.
        let mut seen: HashSet<Arc<str>> = HashSet::new();
        let mut filtered: Vec<PiEntry> = Vec::new();
        for file in &scanned {
            for entry in file.iter() {
                if entry.card_id.as_ref() != card_id
                    || entry.timestamp < since
                    || (entry.reported_total_tokens <= 0
                        && entry.carried_cost.unwrap_or(0.0) <= 0.0)
                {
                    continue;
                }
                if let Some(id) = &entry.id {
                    if !seen.insert(id.clone()) {
                        continue;
                    }
                }
                filtered.push(entry.clone());
            }
        }
        // The byte scan and its checkpoint cache are shared across cards, but the
        // future-timestamp guard is per card: a future-dated row holds back only the
        // card it contributes to, so the other folds keep updating.
        let gate = format!(
            "pi.sessions.future-timestamp.{}.{}",
            stable_fingerprint(&identity),
            card_id
        );
        if filtered
            .iter()
            .any(|e| e.timestamp > now + FUTURE_TOLERANCE_SECONDS)
        {
            diagnostic_gate::log_once(&gate, || {
                qlog!(
                    Warn,
                    host::plugin_tag("pi"),
                    "session usage for card {card_id} contains a timestamp more than five minutes ahead; preserving last-good history"
                );
            });
            return PiScanResult::Incomplete;
        }
        diagnostic_gate::clear(&gate);
        if filtered.is_empty() {
            return PiScanResult::Complete(None);
        }
        PiScanResult::Complete(Some(aggregate(&filtered, card_id, since, pricing)))
    }

    fn scanner_for(&self, identity: &str) -> Arc<IncrementalScanner<PiLineParser>> {
        if let Some(scanner) = &self.incremental {
            return scanner.clone();
        }
        scanner_for_identity(identity)
    }
}

fn scanner_for_identity(identity: &str) -> Arc<IncrementalScanner<PiLineParser>> {
    let partition = format!("pi:{}", stable_fingerprint(identity));
    let mut reg = registry().lock().unwrap_or_else(|e| e.into_inner());
    crate::scan::make_room_for_registry(&mut reg, &partition, |scanner| {
        Arc::strong_count(scanner) == 1
    });
    reg.entry(partition.clone())
        .or_insert_with(|| {
            Arc::new(IncrementalScanner::new(
                PiLineParser,
                partition,
                Some(ScanStore::shared()),
            ))
        })
        .clone()
}

fn registry() -> &'static Mutex<HashMap<String, Arc<IncrementalScanner<PiLineParser>>>> {
    static REGISTRY: OnceLock<Mutex<HashMap<String, Arc<IncrementalScanner<PiLineParser>>>>> =
        OnceLock::new();
    REGISTRY.get_or_init(Default::default)
}

#[cfg(test)]
mod cache_bound_tests {
    use super::*;

    #[test]
    fn active_scanner_retains_identity_under_registry_pressure() {
        let held = scanner_for_identity("bound-held");
        for index in 0..=crate::scan::MAX_SCANNER_REGISTRY_ENTRIES {
            let _ = scanner_for_identity(&format!("bound-{index}"));
        }
        assert!(Arc::ptr_eq(&held, &scanner_for_identity("bound-held")));
    }
}

pub fn unload_caches() {
    registry().lock().unwrap_or_else(|e| e.into_inner()).clear();
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pricing::{ModelRates, PricingCatalog, PricingSupplement};

    fn sample_line(
        id: &str,
        provider: &str,
        model: &str,
        cost: Option<&str>,
        cw: i64,
        cw1h: i64,
    ) -> Vec<u8> {
        let cost_json = cost
            .map(|c| format!(r#","cost":{{"total":{c}}}"#))
            .unwrap_or_default();
        let total = 150 + cw;
        format!(
            r#"{{"type":"message","id":"{id}","timestamp":"2026-07-12T10:00:00.000Z","message":{{"role":"assistant","provider":"{provider}","model":"{model}","usage":{{"input":100,"output":50,"cacheRead":0,"cacheWrite":{cw},"cacheWrite1h":{cw1h},"totalTokens":{total}{cost_json}}}}}}}"#
        )
        .into_bytes()
    }

    #[test]
    fn parses_maps_and_splits_cache_write_1h() {
        let entry = parse_line(&sample_line(
            "m1",
            "anthropic",
            "claude-opus-4-8",
            Some("0.5"),
            1000,
            400,
        ))
        .unwrap()
        .unwrap();
        assert_eq!(entry.card_id.as_ref(), "claude");
        assert_eq!(entry.carried_cost, Some(0.5));
        assert_eq!(entry.tokens.cache_write_1h, 400);
        assert_eq!(entry.tokens.cache_write_5m, 600);
        assert_eq!(entry.reported_total_tokens, 1150);

        assert_eq!(
            parse_line(&sample_line("m2", "openai-codex", "gpt-5", None, 0, 0))
                .unwrap()
                .unwrap()
                .card_id
                .as_ref(),
            "codex"
        );
        assert!(
            parse_line(&sample_line("m3", "nvidia-nim", "x", None, 0, 0))
                .unwrap()
                .is_none()
        );
        let user = br#"{"type":"message","timestamp":"2026-07-12T10:00:00.000Z","message":{"role":"user","provider":"anthropic","usage":{}}}"#;
        assert!(parse_line(user).unwrap().is_none());
    }

    #[test]
    fn provider_mapping_and_absurd_counts_safe() {
        assert_eq!(card_id_for_pi_provider("claude-agent-sdk"), Some("claude"));
        assert_eq!(card_id_for_pi_provider("zhipu"), Some("zai"));
        assert_eq!(card_id_for_pi_provider("nvidia-nim"), None);

        let hostile = br#"{"id":"m1","type":"message","timestamp":"2026-09-20T10:00:00.000Z","message":{"role":"assistant","provider":"cursor","model":"composer-2.5","usage":{"input":1e30,"output":1e30,"cacheRead":1e30,"cacheWrite":1e30,"cacheWrite1h":1e30,"totalTokens":1e30}}}"#;
        assert!(parse_line(hostile).is_err());
    }

    #[test]
    fn carried_zero_falls_through_and_dedup_works() {
        let mut entries_map = HashMap::new();
        entries_map.insert(
            "composer-2.5".to_string(),
            ModelRates::new(10.0, 20.0, 10.0, 1.0),
        );
        let pricing = ModelPricing::new(
            PricingSupplement::default(),
            PricingCatalog::from_entries(entries_map),
            PricingCatalog::default(),
            PricingCatalog::default(),
            None,
        );
        let e1 = parse_line(&sample_line(
            "dup",
            "cursor",
            "composer-2.5",
            Some("0"),
            0,
            0,
        ))
        .unwrap()
        .unwrap();
        let e2 = parse_line(&sample_line(
            "dup",
            "cursor",
            "composer-2.5",
            Some("0"),
            0,
            0,
        ))
        .unwrap()
        .unwrap();
        let scan = aggregate(&dedup([e1, e2]), "cursor", 0.0, &pricing);
        assert_eq!(scan.series.daily.len(), 1);
        assert!((scan.series.daily[0].cost_usd.unwrap() - 0.002).abs() < 1e-6);
    }

    #[test]
    fn scan_result_distinguishes_file_root_failure_from_missing_dir() {
        let dir = tempfile::tempdir().unwrap();
        let bad_home = dir.path().join("bad");
        std::fs::create_dir_all(bad_home.join(".pi/agent")).unwrap();
        std::fs::write(bad_home.join(".pi/agent/sessions"), "not a dir").unwrap();
        let scanner_bad = PiUsageScanner::new(
            bad_home,
            Arc::new(|_| None),
            Some(Arc::new(IncrementalScanner::new(
                PiLineParser,
                "test-pi-bad",
                None,
            ))),
        );
        assert_eq!(
            scanner_bad.scan_result(
                "claude",
                30,
                1_800_000_000.0,
                &ModelPricing::default(),
                &CancelToken::new()
            ),
            PiScanResult::Incomplete
        );

        let empty_home = dir.path().join("empty");
        let scanner_empty = PiUsageScanner::new(
            empty_home,
            Arc::new(|_| None),
            Some(Arc::new(IncrementalScanner::new(
                PiLineParser,
                "test-pi-empty",
                None,
            ))),
        );
        assert_eq!(
            scanner_empty.scan_result(
                "claude",
                30,
                1_800_000_000.0,
                &ModelPricing::default(),
                &CancelToken::new()
            ),
            PiScanResult::Complete(None)
        );
    }

    fn assistant_line(
        id: &str,
        ts: &str,
        provider: &str,
        model: &str,
        total: i64,
        cost: f64,
    ) -> String {
        serde_json::json!({
            "type": "message",
            "id": id,
            "timestamp": ts,
            "message": {
                "role": "assistant",
                "provider": provider,
                "model": model,
                "usage": {
                    "input": 100,
                    "output": 50,
                    "cacheRead": 0,
                    "cacheWrite": 0,
                    "cacheWrite1h": 0,
                    "totalTokens": total,
                    "cost": { "total": cost }
                }
            }
        })
        .to_string()
    }

    fn mixed_session_scanner(
        home: &Path,
        partition: &'static str,
        lines: &[String],
    ) -> PiUsageScanner {
        let sessions = home.join(".pi/agent/sessions");
        std::fs::create_dir_all(&sessions).unwrap();
        let mut content = lines.join("\n");
        content.push('\n');
        std::fs::write(sessions.join("session.jsonl"), content).unwrap();
        PiUsageScanner::new(
            home.to_path_buf(),
            Arc::new(|_| None),
            Some(Arc::new(IncrementalScanner::new(
                PiLineParser,
                partition,
                None,
            ))),
        )
    }

    #[test]
    fn future_row_blocks_only_its_own_card_in_mixed_session() {
        // 2026-07-12T12:00:00Z; the well-formed rows sit at 10:00-10:01 and the
        // future-dated row at 13:00, an hour past the five-minute tolerance.
        let now = 1_783_857_600.0;
        let header = r#"{"type":"session","id":"sess-1","timestamp":"2026-07-12T09:59:00.000Z"}"#
            .to_string();
        let user = r#"{"type":"message","id":"u1","timestamp":"2026-07-12T09:59:30.000Z","message":{"role":"user","content":"hello"}}"#.to_string();
        let codex_valid = assistant_line(
            "codex-1",
            "2026-07-12T10:00:00.000Z",
            "openai-codex",
            "gpt-5",
            150,
            0.25,
        );
        let claude_valid = assistant_line(
            "claude-1",
            "2026-07-12T10:01:00.000Z",
            "anthropic",
            "claude-opus-4-8",
            150,
            0.6,
        );

        // Future Anthropic row in the shared session: the Codex fold completes
        // with only its own row, while Claude stays incomplete (last-good).
        let dir_a = tempfile::tempdir().unwrap();
        let scanner_a = mixed_session_scanner(
            dir_a.path(),
            "test-pi-mixed-future-claude",
            &[
                header.clone(),
                user.clone(),
                codex_valid.clone(),
                claude_valid.clone(),
                assistant_line(
                    "claude-future",
                    "2026-07-12T13:00:00.000Z",
                    "anthropic",
                    "claude-opus-4-8",
                    150,
                    9.99,
                ),
            ],
        );
        match scanner_a.scan_result(
            "codex",
            30,
            now,
            &ModelPricing::default(),
            &CancelToken::new(),
        ) {
            PiScanResult::Complete(Some(scan)) => {
                assert_eq!(scan.series.daily.len(), 1);
                assert_eq!(scan.series.daily[0].total_tokens, 150);
                assert!((scan.series.daily[0].cost_usd.unwrap() - 0.25).abs() < 1e-9);
            }
            other => panic!("future Anthropic row must not block the Codex fold: {other:?}"),
        }
        assert_eq!(
            scanner_a.scan_result(
                "claude",
                30,
                now,
                &ModelPricing::default(),
                &CancelToken::new()
            ),
            PiScanResult::Incomplete
        );

        // Vice versa: a future Codex row leaves the Claude fold complete.
        let dir_b = tempfile::tempdir().unwrap();
        let scanner_b = mixed_session_scanner(
            dir_b.path(),
            "test-pi-mixed-future-codex",
            &[
                header,
                user,
                claude_valid,
                codex_valid,
                assistant_line(
                    "codex-future",
                    "2026-07-12T13:00:00.000Z",
                    "openai-codex",
                    "gpt-5",
                    150,
                    8.88,
                ),
            ],
        );
        match scanner_b.scan_result(
            "claude",
            30,
            now,
            &ModelPricing::default(),
            &CancelToken::new(),
        ) {
            PiScanResult::Complete(Some(scan)) => {
                assert_eq!(scan.series.daily.len(), 1);
                assert_eq!(scan.series.daily[0].total_tokens, 150);
                assert!((scan.series.daily[0].cost_usd.unwrap() - 0.6).abs() < 1e-9);
            }
            other => panic!("future Codex row must not block the Claude fold: {other:?}"),
        }
        assert_eq!(
            scanner_b.scan_result(
                "codex",
                30,
                now,
                &ModelPricing::default(),
                &CancelToken::new()
            ),
            PiScanResult::Incomplete
        );
    }

    #[test]
    fn corrupt_usage_line_is_malformed_not_skipped() {
        // A truncated Pi row that was newline-terminated (crash mid-append, then more rows
        // landed after it) must fail loudly instead of being silently skipped and
        // checkpointed past, the way every other malformed mapped row already does.
        let corrupt = br#"{"type":"message","id":"bad1","timestamp":"2026-07-12T10:00:00.000Z","message":{"role":"assistant","provider":"anthropic","model":"claude-opus-4-8","usage":{"input":100,"output":50,"totalTokens":150"#;
        assert!(parse_line(corrupt).is_err());
        // A valid non-usage line that merely mentions the word in prose stays skipped.
        let prose = br#"{"type":"message","id":"u1","timestamp":"2026-07-12T10:00:00.000Z","message":{"role":"user","content":"what does \"usage\" mean?"}}"#;
        assert!(parse_line(prose).unwrap().is_none());
    }

    #[test]
    fn inconsistent_token_counts_are_malformed() {
        // cacheWrite1h is a portion of cacheWrite; a larger 1h portion cannot be split.
        assert!(parse_line(&sample_line(
            "bad-cw",
            "anthropic",
            "claude-opus-4-8",
            None,
            100,
            400,
        ))
        .is_err());
        // totalTokens is the sum of the buckets pi priced from; a disagreeing total means
        // the row's counts cannot all be trusted.
        let mismatched = assistant_line(
            "bad-total",
            "2026-07-12T10:00:00.000Z",
            "anthropic",
            "claude-opus-4-8",
            999,
            0.5,
        );
        assert!(parse_line(mismatched.as_bytes()).is_err());
    }

    #[test]
    fn corrupt_line_keeps_scan_incomplete_until_repaired() {
        let now = 1_783_857_600.0;
        let codex_valid = assistant_line(
            "codex-1",
            "2026-07-12T10:00:00.000Z",
            "openai-codex",
            "gpt-5",
            150,
            0.25,
        );
        let claude_valid = assistant_line(
            "claude-1",
            "2026-07-12T10:01:00.000Z",
            "anthropic",
            "claude-opus-4-8",
            150,
            0.6,
        );
        let corrupt = r#"{"type":"message","id":"bad1","timestamp":"2026-07-12T10:02:00.000Z","message":{"role":"assistant","provider":"anthropic","model":"claude-opus-4-8","usage":{"input":100,"output":50,"totalTokens":150}"#
            .to_string();
        let dir = tempfile::tempdir().unwrap();
        let scanner = mixed_session_scanner(
            dir.path(),
            "test-pi-corrupt-line",
            &[codex_valid.clone(), corrupt, claude_valid.clone()],
        );
        for card in ["claude", "codex"] {
            assert_eq!(
                scanner.scan_result(card, 30, now, &ModelPricing::default(), &CancelToken::new()),
                PiScanResult::Incomplete,
                "corrupt row must keep the {card} fold incomplete"
            );
        }
        // Repair the file in place; the changed revision is re-parsed and both folds complete.
        let sessions = dir.path().join(".pi/agent/sessions");
        std::fs::write(
            sessions.join("session.jsonl"),
            format!("{codex_valid}\n{claude_valid}\n"),
        )
        .unwrap();
        match scanner.scan_result(
            "codex",
            30,
            now,
            &ModelPricing::default(),
            &CancelToken::new(),
        ) {
            PiScanResult::Complete(Some(scan)) => {
                assert_eq!(scan.series.daily[0].total_tokens, 150);
            }
            other => panic!("repaired file must complete the Codex fold: {other:?}"),
        }
    }

    #[test]
    fn same_message_id_on_two_cards_counts_for_both() {
        // Message ids are only unique within a pi session's tree; the same id on a row for a
        // different card is a different message, not a replay. Dedup must run after the
        // per-card filter, as the Swift fold does.
        let now = 1_783_857_600.0;
        let dir = tempfile::tempdir().unwrap();
        let scanner = mixed_session_scanner(
            dir.path(),
            "test-pi-shared-id",
            &[
                assistant_line(
                    "shared-1",
                    "2026-07-12T10:00:00.000Z",
                    "anthropic",
                    "claude-opus-4-8",
                    150,
                    0.6,
                ),
                assistant_line(
                    "shared-1",
                    "2026-07-12T10:01:00.000Z",
                    "openai-codex",
                    "gpt-5",
                    150,
                    0.25,
                ),
            ],
        );
        match scanner.scan_result(
            "claude",
            30,
            now,
            &ModelPricing::default(),
            &CancelToken::new(),
        ) {
            PiScanResult::Complete(Some(scan)) => {
                assert_eq!(scan.series.daily[0].total_tokens, 150);
                assert!((scan.series.daily[0].cost_usd.unwrap() - 0.6).abs() < 1e-9);
            }
            other => panic!("Claude fold must complete with its row: {other:?}"),
        }
        match scanner.scan_result(
            "codex",
            30,
            now,
            &ModelPricing::default(),
            &CancelToken::new(),
        ) {
            PiScanResult::Complete(Some(scan)) => {
                assert_eq!(scan.series.daily[0].total_tokens, 150);
                assert!((scan.series.daily[0].cost_usd.unwrap() - 0.25).abs() < 1e-9);
            }
            other => panic!("Codex row sharing an id must not be deduped away: {other:?}"),
        }
    }
}
