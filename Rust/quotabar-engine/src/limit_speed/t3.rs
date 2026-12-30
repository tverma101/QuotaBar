//! Read T3's structured native-turn projection. The query never selects conversation text.

use super::{Tokens, MAX_EVENTS};
use crate::time::{format_iso8601, parse_iso8601};
use std::path::Path;
use std::time::Duration;

#[derive(Debug)]
pub(crate) struct Turn {
    pub session: String,
    pub turn: String,
    pub strong: bool,
    pub at: f64,
    pub started: f64,
    pub tokens: Tokens,
    pub model: Option<String>,
    pub account: Option<String>,
    pub effort: Option<String>,
    pub tier: Option<String>,
    pub complete: bool,
}

pub(crate) fn codex_turns(path: &Path, since: f64, now: f64) -> Option<Vec<Turn>> {
    let result = read_turns(path, since, now);
    if result.is_err() {
        crate::qlog!(Warn, "limit-speed", "T3 turn usage could not be read");
    }
    result.ok()
}

fn read_turns(path: &Path, since: f64, now: f64) -> Result<Vec<Turn>, Box<dyn std::error::Error>> {
    let Some(db) = crate::sqlite::open_read_only_within(path, Duration::from_millis(250))? else {
        return Ok(Vec::new());
    };
    let mut query = db.prepare(
        "SELECT json_extract(p.payload_json, '$.nativeThreadRef.nativeId'),
                json_extract(t.payload_json, '$.nativeTurnRef.nativeId'),
                json_extract(t.payload_json, '$.nativeTurnRef.strength'),
                t.completed_at, t.started_at,
                json_extract(t.payload_json, '$.turnTokenUsage.inputTokens'),
                json_extract(t.payload_json, '$.turnTokenUsage.outputTokens'),
                json_extract(t.payload_json, '$.turnTokenUsage.cachedInputTokens'),
                json_extract(t.payload_json, '$.turnTokenUsage.cacheCreationTokens'),
                json_extract(t.payload_json, '$.turnTokenUsage.reasoningTokens'),
                json_extract(t.payload_json, '$.model'),
                json_extract(t.payload_json, '$.turnTokenUsage.servingAccountId'),
                json_extract(t.payload_json, '$.turnTokenUsage.reasoningEffort'),
                json_extract(t.payload_json, '$.turnTokenUsage.serviceTier'),
                json_extract(t.payload_json, '$.turnTokenUsage.usageStatus'),
                json_extract(t.payload_json, '$.turnTokenUsage.usageScope'),
                json_array_length(t.payload_json, '$.turnTokenUsage.models'),
                json_extract(t.payload_json, '$.turnTokenUsage.hasSubagents'),
                json_type(t.payload_json, '$.turnTokenUsage.otherUsage'),
                json_extract(p.payload_json, '$.nativeThreadRef.strength')
         FROM orchestration_v2_projection_provider_turns t
         JOIN orchestration_v2_projection_provider_threads p
           ON p.provider_thread_id = t.provider_thread_id
         WHERE p.driver = 'codex'
           AND json_extract(t.payload_json, '$.nativeTurnRef.driver') = 'codex'
           AND (t.completed_at >= ?1
                OR (t.completed_at IS NULL AND t.started_at >= ?1))
         LIMIT ?2",
    )?;
    let mut rows = query.query((format_iso8601(since), MAX_EVENTS as i64 + 1))?;
    let mut turns = Vec::new();
    while let Some(row) = rows.next()? {
        let completed = row
            .get::<_, Option<String>>(3)?
            .as_deref()
            .and_then(parse_iso8601);
        let at = completed.unwrap_or(now);
        let started = row
            .get::<_, Option<String>>(4)?
            .as_deref()
            .and_then(parse_iso8601)
            .filter(|started| *started <= at)
            .unwrap_or(at);
        let input = row.get::<_, Option<i64>>(5)?;
        let output = row.get::<_, Option<i64>>(6)?;
        let read = row.get::<_, Option<i64>>(7)?.unwrap_or(0);
        let write = row.get::<_, Option<i64>>(8)?.unwrap_or(0);
        let reasoning = row.get::<_, Option<i64>>(9)?.unwrap_or(0);
        let tokens = Tokens {
            input: input.unwrap_or(0).saturating_sub(read).max(0),
            output: output.unwrap_or(0).saturating_sub(reasoning).max(0),
            cache_read: read.max(0),
            cache_write: write.max(0),
            reasoning: reasoning.max(0),
        };
        let strong = row.get::<_, Option<String>>(2)?.as_deref() == Some("strong")
            && row.get::<_, Option<String>>(19)?.as_deref() == Some("strong");
        let complete = completed.is_some()
            && strong
            && input.is_some_and(|input| input >= read && read >= 0)
            && output.is_some_and(|output| output >= reasoning && reasoning >= 0)
            && write >= 0
            && row.get::<_, Option<String>>(14)?.as_deref() == Some("complete")
            && row.get::<_, Option<String>>(15)?.as_deref() == Some("main_agent")
            && row.get::<_, Option<i64>>(16)?.unwrap_or(0) == 1
            && !row.get::<_, Option<bool>>(17)?.unwrap_or(false)
            && row.get::<_, Option<String>>(18)?.is_none();
        turns.push(Turn {
            session: row.get::<_, Option<String>>(0)?.unwrap_or_default(),
            turn: row.get::<_, Option<String>>(1)?.unwrap_or_default(),
            strong,
            at,
            started,
            tokens,
            model: row.get(10)?,
            account: row.get(11)?,
            effort: row.get(12)?,
            tier: row.get(13)?,
            complete,
        });
    }
    if turns.len() > MAX_EVENTS {
        return Err(std::io::Error::other("T3 usage exceeds replay window budget").into());
    }
    Ok(turns)
}
