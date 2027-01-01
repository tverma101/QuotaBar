use super::*;

const NOW: f64 = 1_780_000_100.0;
const MS: i64 = 1_780_000_000_000;

fn database(path: &Path, unique: bool) {
    let conn = rusqlite::Connection::open(path).unwrap();
    let unique = if unique { "PRIMARY KEY" } else { "" };
    conn.execute_batch(&format!(
        "CREATE TABLE session_message (id TEXT {unique}, type TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);"
    )).unwrap();
}

fn insert(path: &Path, id: &str, tokens: i64) {
    let conn = rusqlite::Connection::open(path).unwrap();
    let data = serde_json::json!({
        "cost": tokens as f64 / 100.0,
        "tokens": { "total": tokens },
        "model": { "id": "test-model", "providerID": "opencode-go" }
    });
    conn.execute(
        "INSERT INTO session_message VALUES (?1, 'assistant', ?2, ?2, ?3)",
        rusqlite::params![id, MS, data.to_string()],
    )
    .unwrap();
}

fn fold(paths: &[PathBuf], store: Option<&ScanStore>) -> NativeFold {
    fold_native_with_store(
        paths,
        NOW - 86_400.0,
        NOW - 86_400.0,
        NOW,
        (NOW + 300.0) * 1000.0,
        &[],
        store,
        &CancelToken::new(),
    )
    .unwrap()
    .0
}

fn assert_totals(fold: &NativeFold, expected: i64) {
    let built = fold.accumulator.build();
    assert_eq!(
        built
            .series
            .daily
            .iter()
            .map(|day| day.total_tokens)
            .sum::<i64>(),
        expected
    );
    assert!(
        (built
            .series
            .daily
            .iter()
            .filter_map(|day| day.cost_usd)
            .sum::<f64>()
            - expected as f64 / 100.0)
            .abs()
            < 1e-9
    );
    assert!(
        (fold.go_costs.iter().map(|(_, cost)| cost).sum::<f64>() - expected as f64 / 100.0).abs()
            < 1e-9
    );
}

#[test]
fn migrated_copies_reconcile_on_cold_warm_and_resumed_scans() {
    let temp = tempfile::tempdir().unwrap();
    let original = temp.path().join("original.db");
    let migrated = temp.path().join("migrated.db");
    database(&original, true);
    insert(&original, "shared", 100);
    std::fs::copy(&original, &migrated).unwrap();
    insert(&original, "original-only", 200);
    insert(&migrated, "migrated-only", 300);
    let store = ScanStore::at(temp.path().join("cache.sqlite"));
    // A previous one-database refresh may have saved an aggregate without message IDs.
    assert_totals(&fold(std::slice::from_ref(&original), Some(&store)), 300);
    let paths = vec![original, migrated.clone()];
    let first = fold(&paths, Some(&store));
    assert_totals(&first, 600);
    let warm = fold(&paths, Some(&store));
    assert_eq!(first.accumulator.build(), warm.accumulator.build());
    assert_eq!(first.rates, warm.rates);
    clear_database_cache();
    let resumed = fold(&paths, Some(&store));
    assert_eq!(first.accumulator.build(), resumed.accumulator.build());
    insert(&migrated, "appended", 400);
    let appended = fold(&paths, Some(&store));
    assert_totals(&appended, 1000);
    assert_eq!(
        appended.accumulator.build(),
        fold(&paths, None).accumulator.build()
    );
}

#[test]
fn fallback_preserves_duplicate_ids_within_one_database_and_reconciles_other_copies() {
    let temp = tempfile::tempdir().unwrap();
    let original = temp.path().join("original.db");
    let migrated = temp.path().join("migrated.db");
    database(&original, false);
    database(&migrated, false);
    insert(&original, "duplicate", 10);
    insert(&original, "duplicate", 20);
    insert(&migrated, "duplicate", 30);
    insert(&migrated, "unique", 40);
    assert_totals(&fold(std::slice::from_ref(&original), None), 30);
    let paths = [original, migrated];
    assert_totals(&fold(&paths, None), 70);
    assert_totals(&fold(&paths, None), 70);
}
