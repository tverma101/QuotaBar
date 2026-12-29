use std::collections::HashSet;

use super::{
    AccountAliases, OUT_MAX_CHARS, collapse_consecutive_identical_runs,
    is_support_bundle_log_noise, process_log_tail_for_bundle, redact_sensitive_text,
};

#[test]
fn redacts_bearer() {
    let s = redact_sensitive_text("Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.xxx");
    assert!(!s.contains("eyJ"));
    assert!(s.contains("Bearer [REDACTED]"));
}

#[test]
fn redacts_sk_prefix() {
    let s = redact_sensitive_text("key sk-proj-abcdefghijklmnopqrstuvwxyz0123456789AB end");
    assert!(s.contains("[REDACTED]"));
    assert!(!s.contains("sk-proj-abc"));
}

#[test]
fn redacts_json_and_equals_token_values() {
    let jwt = [
        "eyJ",
        "hbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9",
        "eyJzdWIiOiIxMjM0NTY3ODkwIn0",
        "signaturepart123",
    ]
    .join(".");
    let plain = "tokAbC123xYz9secretvalue";
    let line = format!(
        "{{\"access_token\":\"{jwt}\",\"refresh_token\": \"{plain}\"}} access_token={plain} api_key={jwt}"
    );
    let s = redact_sensitive_text(&line);
    assert!(!s.contains(&jwt), "jwt leaked in: {s}");
    assert!(!s.contains(plain), "plain token leaked in: {s}");
    assert!(
        s.contains("[REDACTED]"),
        "expected redaction marker in: {s}"
    );
}

#[test]
fn redacts_escaped_json_and_keeps_prose() {
    let s = redact_sensitive_text(r#"body "{\"client_secret\": \"tokAbC123\"}" password not set"#);
    assert!(!s.contains("tokAbC123"), "token leaked in: {s}");
    assert!(s.ends_with("password not set"), "prose changed in: {s}");
}

#[test]
fn redacts_case_variant_token_keys() {
    let token = "CaseVariantTokenValue123";
    let line = format!("Access_Token: {token} AUTHORIZATION: Bearer {token}");
    let s = redact_sensitive_text(&line);
    assert!(!s.contains(token), "token leaked in: {s}");
}

#[test]
fn detects_updater_noise() {
    let line = "[2026-05-08][13:07:39][tauri_plugin_updater::updater][ERROR] update endpoint did not respond with a successful status code";
    assert!(is_support_bundle_log_noise(line));
}

#[test]
fn keeps_cursor_probe_errors() {
    let line = "[2026-05-13][03:57:25][quotabar_core::plugin_engine::host_api][ERROR] [plugin:cursor:work] refresh response indicates shouldLogout=true";
    assert!(!is_support_bundle_log_noise(line));
}

#[test]
fn collapses_runs() {
    let v = vec![
        "a".to_string(),
        "a".to_string(),
        "a".to_string(),
        "b".to_string(),
    ];
    let out = collapse_consecutive_identical_runs(v);
    assert_eq!(out, vec!["a  (×3)".to_string(), "b".to_string()]);
}

#[test]
fn filters_quotabar_startup_chatter() {
    let line = "[2026-05-08][13:38:51][quotabar_lib][INFO] QuotaBar v1.0.8 starting";
    assert!(is_support_bundle_log_noise(line));
    assert!(is_support_bundle_log_noise(
        "[x][quotabar_lib][DEBUG] app_data_dir: \"/home/u/.local/share/com.tverma101.quotabar\""
    ));
    assert!(is_support_bundle_log_noise(
        "[x][quotabar_lib::local_http_api::server][INFO] local HTTP API listening on 127.0.0.1:6736"
    ));
}

#[test]
fn process_tail_drops_updater_and_collapses() {
    let raw = "\
line-keep\n\
[up][tauri_plugin_updater::updater][ERROR] update endpoint did not respond with a successful status code\n\
[up][tauri_plugin_updater::updater][ERROR] update endpoint did not respond with a successful status code\n\
same\n\
same\n\
same\n\
cursor-error\n\
";
    let out = process_log_tail_for_bundle(raw, None, &mut AccountAliases::default());
    assert!(out.contains("line-keep"));
    assert!(!out.contains("update endpoint did not respond"));
    assert!(out.contains("same  (×3)"));
    assert!(out.contains("cursor-error"));
}

#[test]
fn process_tail_drops_lines_for_disabled_plugin_instances() {
    let enabled: HashSet<String> = std::iter::once("cursor".to_string()).collect();
    let raw = "\
[x][quotabar_core::plugin_engine::host_api][ERROR] [plugin:claude] probe failed: not logged in\n\
[x][quotabar_core::plugin_engine::host_api][ERROR] [plugin:cursor] probe failed: no token\n\
";
    let out = process_log_tail_for_bundle(raw, Some(&enabled), &mut AccountAliases::default());
    assert!(!out.contains("claude"));
    assert!(out.contains("cursor"));
}

#[test]
fn process_tail_keeps_all_plugin_lines_when_enabled_set_empty() {
    let enabled: HashSet<String> = HashSet::new();
    let raw = "[x][host][ERROR] [plugin:claude] probe failed\n";
    let out = process_log_tail_for_bundle(raw, Some(&enabled), &mut AccountAliases::default());
    assert!(out.contains("claude"));
}
#[test]
fn aliases_named_accounts_in_header_and_tail_without_losing_provider_identity() {
    let settings = serde_json::json!({
        "providerInstances": {
            "cursor:private-client": {"baseProviderId": "cursor"},
            "cursor:private-client-eu": {"baseProviderId": "cursor"},
            "codex-legacy-name": {"baseProviderId": "codex"}
        }
    });
    let enabled = vec![
        "cursor:private-client".into(),
        "cursor:private-client-eu".into(),
        "codex".into(),
        "codex-legacy-name".into(),
    ];
    let mut aliases = AccountAliases::from_settings(Some(&settings), &enabled);
    let raw = "[plugin:cursor:private-client] failed\nprobe cursor:private-client-eu failed\nprobe codex-legacy-name failed\n[plugin:codex] OK\n";
    let out = process_log_tail_for_bundle(raw, None, &mut aliases);
    assert!(out.contains(&aliases.alias("cursor:private-client")));
    assert!(out.contains(&aliases.alias("cursor:private-client-eu")));
    assert!(out.contains(&aliases.alias("codex-legacy-name")));
    assert_ne!(
        aliases.alias("cursor:private-client"),
        aliases.alias("cursor:private-client-eu")
    );
    assert_eq!(aliases.alias("codex"), "codex");
    assert!(out.contains("[plugin:codex] OK"));
    assert!(!out.contains("private-client"));
    assert!(!out.contains("legacy-name"));
}

#[test]
fn preserves_real_id_filtering_and_masks_removed_account_tags_when_no_accounts_enabled() {
    let raw = "[plugin:cursor:confidential] kept\n[plugin:cursor:removed-name] hidden\n";
    let enabled = HashSet::from(["cursor:confidential".into()]);
    let mut aliases = AccountAliases::from_settings(None, &["cursor:confidential".into()]);
    let out = process_log_tail_for_bundle(raw, Some(&enabled), &mut aliases);
    assert!(out.contains("kept"));
    assert!(!out.contains("hidden"));
    assert!(!out.contains("confidential"));
    let out = process_log_tail_for_bundle(raw, Some(&HashSet::new()), &mut aliases);
    assert!(out.contains("hidden"));
    assert!(!out.contains("removed-name"));
}

#[test]
fn redacts_sensitive_data_before_truncating_log_tail() {
    // An ID which crosses the unredacted output limit must not leak a partial account name.
    let id = format!("cursor:private-client-{}", "s".repeat(100));
    let mut aliases = AccountAliases::from_settings(None, &[id.clone()]);
    let raw = format!("{}{}", "x".repeat(OUT_MAX_CHARS - 60), id);
    let out = process_log_tail_for_bundle(&raw, None, &mut aliases);
    assert!(!out.contains("private-client"));
    assert!(out.ends_with("cursor:account#1"));
    assert!(!out.contains("log tail truncated"));
}

#[test]
fn token_followed_by_redaction_marker_still_gets_redacted() {
    let token = "SyntheticToken123";
    let redacted = redact_sensitive_text(&format!("Authorization: Bearer {token}[REDACTED]"));
    assert!(!redacted.contains(token));
}
#[test]
fn real_log_read_anonymizes_account_ids_without_rewriting_disk() {
    use std::io::Write;
    let dir = std::env::temp_dir().join(format!(
        "quotabar-support-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir(&dir).unwrap();
    let log = dir.join("test.log");
    let raw = r#"[plugin:cursor:private-client] failed; Authorization: Bearer SyntheticToken123
[quotabar_lib][INFO] Created default user config at C:\Users\Fixture User\.quotabar\config.json
[quotabar_lib][ERROR] publishing probe cursor:private-client-removed panicked
[quotabar_lib][ERROR] open /home/Fixture User/.config/example failed
[quotabar_lib][ERROR] GET https://example.test/v1/usage failed
"#;
    {
        let mut file = std::fs::File::create(&log).unwrap();
        file.write_all(raw.as_bytes()).unwrap();
    }
    let settings = serde_json::json!({
        "order": ["cursor:private-client", "claude"],
        "disabled": ["claude"],
        "providerInstances": {"cursor:private-client": {"baseProviderId": "cursor"}}
    });
    let enabled = super::enabled_instance_ids(Some(&settings));
    assert_eq!(super::provider_instance_key_count(Some(&settings)), 1);
    let mut aliases = AccountAliases::from_settings(Some(&settings), &enabled);
    let enabled_set = enabled.iter().cloned().collect::<HashSet<_>>();
    let report = super::read_log_tail_redacted(&log, Some(&enabled_set), &mut aliases).unwrap();
    assert_eq!(aliases.alias(&enabled[0]), "cursor:account#1");
    assert!(report.contains("[plugin:cursor:account#1] failed"));
    assert!(!report.contains("private-client"));
    assert!(!report.contains("SyntheticToken123"));
    assert!(!report.contains("Fixture User"));
    assert!(report.contains("Created default user config at [PATH]"));
    assert!(report.contains("publishing probe cursor:account#2 panicked"));
    assert!(!report.contains("removed"));
    assert!(report.contains("open [PATH] failed"));
    assert!(report.contains("GET https://example.test/v1/usage failed"));
    assert_eq!(std::fs::read_to_string(&log).unwrap(), raw);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn captured_partial_final_log_row_is_never_exported() {
    let dir = std::env::temp_dir().join(format!(
        "quotabar-support-partial-final-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir(&dir).unwrap();
    let log = dir.join("partial-final.log");
    let raw = "[plugin:cursor:finished-fixture] probe finished\n[plugin:cursor:unfinished-fixture";
    std::fs::write(&log, raw).unwrap();
    let report = super::read_log_tail_redacted(&log, None, &mut AccountAliases::default()).unwrap();
    std::fs::remove_dir_all(&dir).unwrap();
    assert!(report.contains("[plugin:cursor:account#1] probe finished"));
    assert!(
        !report.contains("unfinished-fixture"),
        "partial row must be omitted"
    );
}

#[test]
fn snapshot_is_bounded_and_omits_appended_or_incomplete_rows() {
    use std::io::Cursor;
    let captured = b"one row\npartial";
    let mut bytes = captured.to_vec();
    bytes.extend_from_slice(b" appended after capture\n");
    let mut input = Cursor::new(bytes.as_slice());
    assert_eq!(
        super::read_complete_log_snapshot(&mut input, captured.len() as u64).as_deref(),
        Some("one row\n")
    );
    assert_eq!(input.position(), captured.len() as u64);
    let mut input = Cursor::new(bytes.as_slice());
    assert!(super::read_complete_log_snapshot(&mut input, 2 * 1024 * 1024 + 1).is_none());
    assert_eq!(input.position(), 0);
}

#[test]
fn snapshot_rejects_truncation_or_invalid_utf8_and_honors_empty_input() {
    use std::io::Cursor;
    let mut input = Cursor::new(b"short\n".as_slice());
    assert!(super::read_complete_log_snapshot(&mut input, 100).is_none());
    let raw = b"bad\xff data\n";
    let mut input = Cursor::new(raw.as_slice());
    assert!(super::read_complete_log_snapshot(&mut input, raw.len() as u64).is_none());
    let mut input = Cursor::new(b"".as_slice());
    assert_eq!(
        super::read_complete_log_snapshot(&mut input, 0).as_deref(),
        Some("")
    );
}

#[test]
fn oversized_logs_remain_omitted() {
    let dir = std::env::temp_dir().join(format!(
        "quotabar-support-oversize-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir(&dir).unwrap();
    let log = dir.join("oversized.log");
    let mut raw = "filler\n".repeat(350_000);
    raw.push_str("fixture that must not be shared\n");
    std::fs::write(&log, raw).unwrap();
    let report = super::read_log_tail_redacted(&log, None, &mut AccountAliases::default()).unwrap();
    std::fs::remove_dir_all(&dir).unwrap();
    assert!(report.contains("tail omitted"));
    assert!(!report.contains("fixture that must not be shared"));
}

#[test]
fn bounded_line_selection_preserves_newest_rows_in_order() {
    let raw = (0..13_000)
        .map(|i| format!("row-{i:05}\n"))
        .collect::<String>();
    let report = process_log_tail_for_bundle(&raw, None, &mut AccountAliases::default());
    assert!(!report.contains("row-12799"));
    let first = report.find("row-12800").unwrap();
    let last = report.find("row-12999").unwrap();
    assert!(first < last);
}
