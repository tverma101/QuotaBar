use super::super::zcode_leveldb::scan_leveldb_entitlement_tracked;
use super::*;
use crate::pricing::ModelPricing;
use crate::sqlite::execute;
use std::path::Path;

const NOW: f64 = 1_794_160_000.0;

fn scanner(dir: &Path) -> ZCodeUsageScanner {
    ZCodeUsageScanner::new(dir.join("db.sqlite"), dir.join("leveldb"))
        .with_cache_dir(dir.join("cache"))
}

fn usage(scanner: &ZCodeUsageScanner) -> ZCodeUsageResult {
    scanner
        .usage(Some(NOW), &ModelPricing::default())
        .unwrap()
        .unwrap()
}

#[test]
fn scans_minimal_history_without_counting_invalid_rows() {
    let dir = tempfile::tempdir().unwrap();
    let scanner = scanner(dir.path());
    execute(
        &scanner.sqlite_path,
        "CREATE TABLE model_usage(started_at, input_tokens, output_tokens, provider_id);
         INSERT INTO model_usage VALUES
             (1770206400000, 12, 4, 'account:zai:coding-plan'),
             (1770206400000, 'invalid', 5, NULL);",
    )
    .unwrap();
    let result = usage(&scanner);
    assert_eq!(result.damaged_rows, 1);
    assert_eq!(result.plan_name.as_deref(), Some("Coding Plan"));
    assert_eq!(result.total_tokens, Some(16.0));
    let scan = result.log_scan.unwrap();
    assert_eq!(scan.series.daily.len(), 1);
    assert_eq!(scan.series.daily[0].total_tokens, 16);
    assert!(scan.series.daily[0].cost_usd.is_none());
    assert!(!scan.series.daily[0].cost_is_complete);
}

#[test]
fn malformed_timestamps_are_damaged_not_misdated_to_the_epoch() {
    let dir = tempfile::tempdir().unwrap();
    let scanner = scanner(dir.path());
    execute(
        &scanner.sqlite_path,
        "CREATE TABLE model_usage(started_at, input_tokens, output_tokens, provider_id, model_id);
         INSERT INTO model_usage VALUES
             (1770206400000, 12, 4, 'account:zai:coding-plan', 'glm-5'),
             ('not-a-time', 10, 5, NULL, 'glm-5'),
             (NULL, 7, 3, NULL, 'glm-5'),
             (-1500, 1, 1, NULL, 'glm-5'),
             (9223372036854775807, 2, 2, NULL, 'glm-5');",
    )
    .unwrap();
    let result = usage(&scanner);
    assert_eq!(result.damaged_rows, 4);
    assert_eq!(result.plan_name.as_deref(), Some("Coding Plan"));
    assert_eq!(result.total_tokens, Some(16.0));
    let scan = result.log_scan.unwrap();
    assert_eq!(scan.series.daily.len(), 1);
    assert_eq!(scan.series.daily[0].total_tokens, 16);
}

#[test]
fn non_text_model_and_non_integer_cache_values_do_not_empty_history() {
    let dir = tempfile::tempdir().unwrap();
    let scanner = scanner(dir.path());
    execute(
        &scanner.sqlite_path,
        "CREATE TABLE model_usage(started_at, input_tokens, output_tokens, cache_read_input_tokens, cache_creation_input_tokens, model_id);
         INSERT INTO model_usage VALUES
             (1770206400000, 100, 20, 30, 0, 'glm-5'),
             (1770206400000, 10, 5, 1.5, 0, 42),
             (1770206400000, 3, 2, 0, 0, x'00ff'),
             (1770206400000, 1, 1, 'abc', 0, 'glm-5');",
    )
    .unwrap();
    let result = usage(&scanner);
    assert_eq!(result.damaged_rows, 0);
    assert_eq!(result.total_tokens, Some(142.0));
    let scan = result.log_scan.unwrap();
    assert_eq!(scan.series.daily.len(), 1);
    assert_eq!(scan.series.daily[0].total_tokens, 142);
    assert!(!scan.series.daily[0].cost_is_complete);
}

#[test]
fn overflowing_token_sums_saturate_instead_of_emptying_history() {
    let dir = tempfile::tempdir().unwrap();
    let scanner = scanner(dir.path());
    execute(
        &scanner.sqlite_path,
        "CREATE TABLE model_usage(started_at, input_tokens, output_tokens, model_id);
         INSERT INTO model_usage VALUES
             (1770206400000, 9223372036854775807, 0, 'glm-5'),
             (1770206400000, 9223372036854775807, 0, 'glm-5');",
    )
    .unwrap();
    let result = usage(&scanner);
    let scan = result.log_scan.unwrap();
    assert_eq!(scan.series.daily.len(), 1);
    assert_eq!(scan.series.daily[0].total_tokens, i64::MAX);
    assert!(scan.series.daily[0].cost_usd.is_none());
    assert!(!scan.series.daily[0].cost_is_complete);
}

#[test]
fn selects_latest_entitlement_and_keeps_its_public_projection() {
    let dir = tempfile::tempdir().unwrap();
    let scanner = scanner(dir.path());
    std::fs::create_dir_all(&scanner.leveldb_dir).unwrap();
    let payload = |cached_at: u64, level: &str, ignored: u32| {
        format!(
            "binary\0zcode:usage-entitlement:subscription-v2:account:example\0{}tail",
            serde_json::json!({
                "cachedAt": cached_at,
                "snapshot": {
                    "quota": {
                        "level": level,
                        "limits": [{
                            "planId": "p",
                            "period": "one_time",
                            "unit": 100,
                            "usage": 5,
                            "remaining": 95,
                            "nextResetTime": 1794186000000u64
                        }]
                    },
                    "subscription": {
                        "details": [{
                            "productId": "p",
                            "productName": "Weekend Build",
                            "billingCycle": "one_time",
                            "expireTime": "2026-11-10T01:00:00.000Z",
                            "beginTime": "2026-11-09T00:00:00.000Z",
                            "entitlements": [{
                                "effectiveTime": "2026-11-09T15:00:00.000Z",
                                "ignored": 1
                            }],
                            "ignored": 2
                        }]
                    },
                    "ignored": ignored
                }
            })
        )
    };
    std::fs::write(scanner.leveldb_dir.join("001.log"), payload(11, "Pro", 1)).unwrap();
    std::fs::write(scanner.leveldb_dir.join("002.ldb"), payload(7, "Old", 2)).unwrap();
    let result = usage(&scanner);
    let entitlement = result.entitlement.expect("public entitlement");
    assert_eq!(entitlement["quota"]["level"], "Pro");
    assert_eq!(entitlement["quota"]["limits"][0]["planId"], "p");
    assert!(entitlement["quota"]["limits"][0].get("ignored").is_none());
    assert_eq!(
        entitlement["subscription"]["details"][0]["productName"],
        "Weekend Build"
    );
    assert!(entitlement["subscription"]["details"][0]
        .get("ignored")
        .is_none());
    assert_eq!(
        entitlement["subscription"]["details"][0]["entitlements"][0]["effectiveTime"],
        "2026-11-09T15:00:00.000Z"
    );
    assert!(entitlement["subscription"]["details"][0]["entitlements"][0]
        .get("ignored")
        .is_none());
}

#[test]
fn captured_empty_inventory_cannot_read_a_transient_entitlement() {
    let dir = tempfile::tempdir().unwrap();
    let captured = source::leveldb_signature(dir.path()).unwrap();
    assert!(captured.is_reusable());
    std::fs::write(dir.path().join("001.log"), b"grant").unwrap();
    let (files, complete) = source::load_leveldb_files(dir.path(), Some(&captured));
    assert!(complete);
    assert!(files.is_empty());
    let (snapshot, complete) = scan_leveldb_entitlement_tracked(&files, Some(NOW));
    assert!(complete);
    assert!(snapshot.is_none());
}
