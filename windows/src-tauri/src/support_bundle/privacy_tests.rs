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
fn large_log_reads_and_redacts_tail_instead_of_omitting_it() {
    let dir = std::env::temp_dir().join(format!(
        "quotabar-support-tail-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir(&dir).unwrap();
    let log = dir.join("large.log");
    let mut raw = String::new();
    for index in 0..200 {
        raw.push_str(&format!(
            "line-{index:03} Authorization: Bearer SyntheticToken{index:03}\n"
        ));
    }
    std::fs::write(&log, &raw).unwrap();
    let mut aliases = AccountAliases::default();
    let report = super::read_log_tail_redacted_with_limit(&log, 1024, None, &mut aliases).unwrap();
    assert!(report.contains("line-199"), "tail missing: {report}");
    assert!(!report.contains("line-000"));
    assert!(!report.contains("SyntheticToken199"));
    assert!(report.contains("[REDACTED]"));
    assert!(!report.contains("tail omitted"));
    std::fs::remove_dir_all(dir).unwrap();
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
fn oversized_single_log_line_never_publishes_a_secret_suffix() {
    let dir = std::env::temp_dir().join(format!(
        "quotabar-support-partial-line-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir(&dir).unwrap();
    let log = dir.join("single.log");
    // The key is outside the read window; the remaining value has no distinctive prefix.
    let raw = format!("password={}", "SyntheticFixtureValue".repeat(150_000));
    std::fs::write(&log, raw.as_bytes()).unwrap();
    let result = super::read_log_tail_redacted(&log, None, &mut AccountAliases::default());
    std::fs::remove_dir_all(&dir).unwrap();
    assert!(
        result.as_deref() == Some(""),
        "incomplete secret-bearing line must be omitted"
    );
}

#[test]
fn log_tail_snapshot_never_reads_appends_after_captured_length() {
    use std::io::Cursor;
    let original = b"older row\nlatest row\n";
    let mut bytes = original.to_vec();
    bytes.extend(b"appended after snapshot\n");
    let len = original.len() as u64;
    for (limit, expected) in [(1024, "older row\nlatest row\n"), (11, "latest row\n")] {
        let mut input = Cursor::new(bytes.as_slice());
        let result = super::read_log_tail_snapshot(&mut input, len, limit).unwrap();
        assert_eq!(result, expected);
        assert_eq!(input.position(), len);
    }
}

#[test]
fn log_tail_snapshot_discards_cut_line_and_keeps_exact_boundary() {
    use std::io::Cursor;
    let raw = b"password=SyntheticValue\nsafe row\n";
    let len = raw.len() as u64;
    let mut input = Cursor::new(raw.as_slice());
    assert_eq!(
        super::read_log_tail_snapshot(&mut input, len, 16).as_deref(),
        Some("safe row\n")
    );
    assert_eq!(
        super::read_log_tail_snapshot(&mut input, len, 9).as_deref(),
        Some("safe row\n")
    );
}

#[test]
fn log_tail_snapshot_fails_closed_if_file_is_truncated() {
    use std::io::Cursor;
    let raw = b"short replacement";
    let mut input = Cursor::new(raw.as_slice());
    // The captured length no longer exists, even when the seek succeeds.
    assert!(super::read_log_tail_snapshot(&mut input, 64, 16).is_none());
    assert!(super::read_log_tail_snapshot(&mut input, 64, 1024).is_none());
}

#[test]
fn log_tail_snapshot_handles_empty_input_and_zero_limit() {
    use std::io::Cursor;
    let mut input = Cursor::new(b"".as_slice());
    assert_eq!(
        super::read_log_tail_snapshot(&mut input, 0, 1024).as_deref(),
        Some("")
    );
    let mut input = Cursor::new(b"not read".as_slice());
    assert_eq!(
        super::read_log_tail_snapshot(&mut input, 8, 0).as_deref(),
        Some("")
    );
    assert_eq!(input.position(), 0);
}
