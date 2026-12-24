use super::*;
use crate::providers::antigravity::proto::{encode_bytes_field, encode_varint_field};
use rusqlite::params;
use tempfile::TempDir;

fn scan_responses(
    home: &Path,
    since_ms: i64,
    now_ms: i64,
    cancel: &CancelToken,
) -> Result<GenerationResponseScan, Cancelled> {
    let saved = Some(crate::scan::ScanStore::shared());
    super::scan_responses(home, since_ms, now_ms, cancel, saved)
}

const NOW_MS: i64 = 1_795_262_400_000;

fn timestamp(ms: i64) -> Vec<u8> {
    let mut out = encode_varint_field(1, (ms / 1000) as u64);
    out.extend(encode_varint_field(2, 0));
    out
}

fn response_blob(start_ms: i64, end_offset_ms: Option<i64>, output: u64, id: &str) -> Vec<u8> {
    let mut metadata = encode_bytes_field(1, &timestamp(start_ms));
    if let Some(offset) = end_offset_ms {
        metadata.extend(encode_bytes_field(7, &timestamp(start_ms + offset)));
    }
    let mut usage = encode_varint_field(2, 1_000);
    usage.extend(encode_varint_field(3, output));
    usage.extend(encode_bytes_field(11, id.as_bytes()));
    metadata.extend(encode_bytes_field(9, &usage));
    metadata
}

fn create_conversation(path: &Path) -> Connection {
    let connection = Connection::open(path).unwrap();
    connection
        .execute_batch(
            "CREATE TABLE steps (idx integer primary key, step_type integer not null default 0, status integer not null default 0, metadata blob);
             CREATE TABLE gen_metadata (idx integer primary key, data blob, size integer not null default 0);
             CREATE TABLE executor_metadata (idx integer primary key, data blob, size integer not null default 0);",
        )
        .unwrap();
    connection
}

fn insert_response(
    connection: &Connection,
    idx: i64,
    start_ms: i64,
    end_offset_ms: Option<i64>,
    output: u64,
    id: &str,
) {
    let blob = response_blob(start_ms, end_offset_ms, output, id);
    connection
        .execute(
            "INSERT INTO steps (idx, step_type, status, metadata) VALUES (?1, 15, 3, ?2)",
            params![idx, blob],
        )
        .unwrap();
}

fn install_store(home: &Path, root: &str) {
    let directory = home.join(root);
    fs::create_dir_all(&directory).unwrap();
    let path = directory.join("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.db");
    {
        let connection = create_conversation(&path);
        insert_response(
            &connection,
            1,
            NOW_MS - 60_000,
            Some(10_000),
            200,
            "shared-1",
        );
        insert_response(&connection, 2, NOW_MS - 60_000, None, 200, "no-end");
    }
}

#[test]
fn response_scan_requires_explicit_timing_and_deduplicates_copies() {
    let home = TempDir::new().unwrap();
    for root in [
        ".gemini/antigravity/conversations",
        ".config/antigravity/conversations",
    ] {
        install_store(home.path(), root);
    }
    let scan = scan_responses(
        home.path(),
        NOW_MS - 14 * 86_400_000,
        NOW_MS,
        &CancelToken::new(),
    )
    .unwrap();
    assert!(!scan.has_read_failures);
    assert_eq!(scan.responses.len(), 1);
    let response = &scan.responses[0];
    assert_eq!(response.key, "shared-1");
    assert_eq!(response.start_ms, NOW_MS - 60_000);
    assert_eq!(response.end_ms, NOW_MS - 50_000);
    assert_eq!(response.output_tokens, 200);
}

#[test]
fn model_requires_an_explicit_link_and_unambiguous_response_model() {
    let home = TempDir::new().unwrap();
    let root = ".gemini/antigravity/conversations";
    install_store(home.path(), root);
    let path = home
        .path()
        .join(root)
        .join("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.db");
    let connection = Connection::open(&path).unwrap();
    let insert_generation = |index, step, model: &[u8]| {
        let chat = encode_bytes_field(19, model);
        let mut generation = encode_bytes_field(1, &chat);
        generation.extend(encode_varint_field(2, step));
        connection
            .execute(
                "INSERT INTO gen_metadata (idx, data, size) VALUES (?1, ?2, ?3)",
                params![index, generation, generation.len() as i64],
            )
            .unwrap();
    };
    let scan = || {
        scan_responses(
            home.path(),
            NOW_MS - 86_400_000,
            NOW_MS,
            &CancelToken::new(),
        )
        .unwrap()
    };
    insert_generation(1, 2, b"other-step-model");
    assert_eq!(scan().responses[0].model, None);
    insert_generation(2, 1, b"observed-model");
    assert_eq!(scan().responses[0].model.as_deref(), Some("observed-model"));
    insert_generation(3, 1, b"conflicting-model");
    assert_eq!(scan().responses[0].model, None);
}

#[test]
fn cancellation_stops_the_scan() {
    let home = TempDir::new().unwrap();
    install_store(home.path(), ".gemini/antigravity/conversations");
    let cancel = CancelToken::new();
    cancel.cancel();
    assert!(scan_responses(home.path(), 0, NOW_MS, &cancel).is_err());
}

#[test]
fn warm_cache_invalidates_only_the_database_changed_in_a_live_wal() {
    let home = TempDir::new().unwrap();
    let root = home.path().join(".gemini/antigravity/conversations");
    fs::create_dir_all(&root).unwrap();
    let active_path = root.join("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.db");
    let active = create_conversation(&active_path);
    active
        .execute_batch("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        .unwrap();
    insert_response(
        &active,
        1,
        NOW_MS - 15_000,
        Some(5_000),
        100,
        "active-before",
    );
    let idle_path = root.join("bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee.db");
    let idle = create_conversation(&idle_path);
    insert_response(&idle, 1, NOW_MS - 15_000, Some(5_000), 50, "idle");
    drop(idle);

    let scan = || {
        scan_responses(
            home.path(),
            NOW_MS - 86_400_000,
            NOW_MS,
            &CancelToken::new(),
        )
        .unwrap()
    };
    let cold = scan();
    assert_eq!((cold.databases_parsed, cold.database_cache_hits), (2, 0));
    let warm = scan();
    assert_eq!((warm.databases_parsed, warm.database_cache_hits), (0, 2));
    assert_eq!(warm.responses.len(), 2);

    let main_file = crate::scan::Revision::read(&active_path).unwrap();
    insert_response(
        &active,
        2,
        NOW_MS - 10_000,
        Some(5_000),
        300,
        "active-after",
    );
    assert_eq!(
        crate::scan::Revision::read(&active_path).unwrap(),
        main_file
    );
    let refreshed = scan();
    assert_eq!(
        (refreshed.databases_parsed, refreshed.database_cache_hits),
        (1, 1)
    );
    assert_eq!(
        refreshed
            .responses
            .iter()
            .map(|row| row.output_tokens)
            .sum::<i64>(),
        450
    );
    assert!(!refreshed.has_read_failures);
    assert_eq!(scan().database_cache_hits, 2);

    // A restart loses the in-memory copies, and Antigravity's own launch touches empty WALs.
    clear_cache();
    fs::write(idle_path.with_extension("db-wal"), b"").unwrap();
    let restarted = scan();
    assert_eq!(
        (restarted.databases_parsed, restarted.database_cache_hits),
        (0, 2)
    );
    assert_eq!(restarted.responses.len(), 3);
}

#[test]
fn cache_reuses_broader_pruned_results_and_reopens_for_an_earlier_cutoff() {
    let home = TempDir::new().unwrap();
    let root = home.path().join(".gemini/antigravity/conversations");
    fs::create_dir_all(&root).unwrap();
    let db = create_conversation(&root.join("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.db"));
    insert_response(&db, 1, NOW_MS - 100_000, Some(5_000), 100, "earlier");
    insert_response(&db, 2, NOW_MS - 20_000, Some(5_000), 100, "later");
    drop(db);
    let scan = |cutoff| scan_responses(home.path(), cutoff, NOW_MS, &CancelToken::new()).unwrap();

    let narrow = scan(NOW_MS - 30_000);
    assert_eq!((narrow.databases_parsed, narrow.responses.len()), (1, 1));
    let broad = scan(NOW_MS - 200_000);
    assert_eq!((broad.databases_parsed, broad.responses.len()), (1, 2));
    let narrower = scan(NOW_MS - 25_000);
    assert_eq!(
        (narrower.database_cache_hits, narrower.responses.len()),
        (1, 1)
    );
    assert_eq!(narrower.responses[0].key, "later");
}
