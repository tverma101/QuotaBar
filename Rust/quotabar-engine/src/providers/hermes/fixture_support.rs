//! Synthetic database changes replayed through one scanner, with hand-checked shared facts.

use super::{mapper::HermesUsageScan, scanner::HermesUsageScanner, HermesProvider};
use crate::accounting::DayZone;
use crate::context::{RefreshContext, Scope};
use crate::model::ProviderSnapshot;
use crate::providers::ProviderRuntime;
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs::{File, FileTimes};
use std::path::Path;

const SEED: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../fixtures/providers/hermes/state.sql"
));

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Case {
    pub name: String,
    pub posix_tz: Option<String>,
    pub steps: Vec<Step>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Step {
    pub action: Action,
    pub sql: Option<String>,
    pub now: String,
    pub expected: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Action {
    Scan,
    Sql,
    RewritePreservingMtime,
    ReplacePreservingMtime,
    CorruptPreservingMtime,
    Truncate,
    Remove,
    Restore,
    Cancel,
}

pub fn cases() -> Vec<Case> {
    serde_json::from_str(include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../fixtures/providers/hermes/adversarial-cases.json"
    )))
    .expect("valid Hermes cases")
}

pub fn expected() -> BTreeMap<String, Value> {
    serde_json::from_str(include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../fixtures/providers/hermes/adversarial-expected.json"
    )))
    .expect("valid Hermes expectations")
}

fn create(path: &Path) {
    rusqlite::Connection::open(path)
        .unwrap()
        .execute_batch(&format!(
            "{SEED} DELETE FROM sessions WHERE id != 'today';
             DELETE FROM session_model_usage WHERE session_id != 'today';"
        ))
        .unwrap();
}

fn sql(path: &Path, step: &Step) {
    rusqlite::Connection::open(path)
        .unwrap()
        .execute_batch(step.sql.as_deref().expect("SQL action needs SQL"))
        .unwrap();
}

fn mutate(path: &Path, step: &Step) {
    let metadata = std::fs::metadata(path).ok();
    match step.action {
        Action::Scan | Action::Cancel => {}
        Action::Sql | Action::RewritePreservingMtime => sql(path, step),
        Action::ReplacePreservingMtime => {
            let replacement = path.with_extension("replacement.db");
            create(&replacement);
            sql(&replacement, step);
            // Keep the old file alive so an inode cannot be immediately reused. This also works
            // on Windows, whose rename cannot overwrite an existing destination.
            std::fs::rename(path, path.with_extension("previous.db")).unwrap();
            std::fs::rename(replacement, path).unwrap();
        }
        Action::CorruptPreservingMtime => {
            let length = metadata.as_ref().unwrap().len() as usize;
            std::fs::write(path, vec![0xFF; length]).unwrap();
        }
        Action::Truncate => File::options()
            .write(true)
            .open(path)
            .unwrap()
            .set_len(0)
            .unwrap(),
        Action::Remove => std::fs::remove_file(path).unwrap(),
        Action::Restore => {
            if path.exists() {
                std::fs::remove_file(path).unwrap();
            }
            create(path);
        }
    }
    if matches!(
        step.action,
        Action::RewritePreservingMtime
            | Action::ReplacePreservingMtime
            | Action::CorruptPreservingMtime
    ) {
        let before = metadata.unwrap();
        File::options()
            .write(true)
            .open(path)
            .unwrap()
            .set_times(FileTimes::new().set_modified(before.modified().unwrap()))
            .unwrap();
        let after = std::fs::metadata(path).unwrap();
        assert_eq!(before.len(), after.len(), "fixture must preserve size");
        assert_eq!(before.modified().unwrap(), after.modified().unwrap());
    }
}

fn facts(scan: &HermesUsageScan) -> Value {
    let periods: Vec<_> = scan
        .periods
        .iter()
        .map(|p| {
            json!({
                "period": p.period.display_name(),
                "tokens": p.counts.total(),
                "counts": [p.counts.input, p.counts.output, p.counts.cache_read,
                           p.counts.cache_write, p.counts.reasoning],
                "costUSD": p.cost_usd, "calls": p.api_call_count, "partial": p.is_partial,
                "models": scan.model_usage_by_period[&p.period].iter().map(|m|
                    json!({"model": m.model, "tokens": m.tokens, "costUSD": m.cost_usd,
                           "partial": m.is_partial})
                ).collect::<Vec<_>>()
            })
        })
        .collect();
    let daily: Vec<_> = scan
        .daily
        .daily
        .iter()
        .map(|d| {
            assert!(!d.token_count_saturated);
            json!({"date": d.date, "tokens": d.total_tokens, "costUSD": d.cost_usd,
                   "complete": d.cost_is_complete, "partial": scan.partial_days.contains(&d.date)})
        })
        .collect();
    json!({"status": "ok", "periods": periods, "daily": daily})
}

/// Run each step twice: a changed database, then another read of its unchanged state. The callback may
/// check a shell adapter, but receives only a synthetic provider and its snapshot.
pub fn replay(case: &Case, mut check: impl FnMut(&Step, &ProviderSnapshot)) {
    let expected = expected();
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("state.db");
    create(&path);
    let zone = if case.posix_tz.is_some() {
        assert_eq!(std::env::var("TZ").ok().as_ref(), case.posix_tz.as_ref());
        DayZone::Local
    } else {
        DayZone::utc()
    };
    let provider = HermesProvider::with_scanner(HermesUsageScanner::at(path.clone(), zone));
    for step in &case.steps {
        mutate(&path, step);
        let mut ctx = RefreshContext::new(Scope::Full);
        ctx.now = crate::time::parse_iso8601(&step.now).expect("fixed fixture clock");
        if matches!(step.action, Action::Cancel) {
            ctx.cancel.cancel();
        }
        for _ in 0..2 {
            let actual = match provider.scanner.scan(ctx.now, &ctx.cancel) {
                Ok(Some(scan)) => facts(&scan),
                Ok(None) => json!({"status": "not_logged_in"}),
                Err(super::scanner::HermesScanError::Cancelled) => json!({"status": "cancelled"}),
                Err(super::scanner::HermesScanError::DatabaseUnreadable(_)) => {
                    json!({"status": "credential_access"})
                }
            };
            assert_eq!(
                actual, expected[&step.expected],
                "{}: {}",
                case.name, step.expected
            );
            let snapshot = provider.refresh(&ctx);
            let category = snapshot
                .error_category
                .map(|category| serde_json::to_value(category).unwrap());
            if actual["status"] == "ok" {
                assert_eq!(category, None, "{}", case.name);
                assert_eq!(
                    snapshot.usage_history.as_ref().unwrap().series.daily.len(),
                    actual["daily"].as_array().unwrap().len()
                );
            } else {
                assert_eq!(category.as_ref(), Some(&actual["status"]), "{}", case.name);
                assert!(
                    snapshot.usage_history.is_none(),
                    "failed scans must not publish history"
                );
            }
            check(step, &snapshot);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shared_adversarial_fixtures() {
        let cases = cases();
        assert!(cases.iter().filter(|c| c.posix_tz.is_none()).count() >= 8);
        for case in cases.iter().filter(|c| c.posix_tz.is_none()) {
            replay(case, |_, _| {});
        }
    }

    #[cfg(unix)]
    #[test]
    fn shared_dst_fixtures() {
        const CHILD: &str = "QUOTABAR_HERMES_DST_FIXTURE_CHILD";
        const MARKER: &str = "Hermes DST fixtures completed: 2";
        let cases: Vec<_> = cases()
            .into_iter()
            .filter(|c| c.posix_tz.is_some())
            .collect();
        assert_eq!(cases.len(), 2);
        let tz = cases[0].posix_tz.as_ref().unwrap();
        assert!(cases.iter().all(|c| c.posix_tz.as_ref() == Some(tz)));
        if std::env::var_os(CHILD).is_some() {
            for case in &cases {
                replay(case, |_, _| {});
            }
            println!("{MARKER}");
            return;
        }
        let output = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "providers::hermes::fixture_support::tests::shared_dst_fixtures",
                "--nocapture",
            ])
            .env(CHILD, "1")
            .env("TZ", tz)
            .output()
            .unwrap();
        let stdout = String::from_utf8_lossy(&output.stdout);
        assert!(
            output.status.success() && stdout.contains(MARKER),
            "{stdout}\n{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
}
