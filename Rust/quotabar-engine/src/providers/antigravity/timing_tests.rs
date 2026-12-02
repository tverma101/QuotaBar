use super::*;
use crate::providers::antigravity::proto::{encode_bytes_field, encode_varint_field};
use rusqlite::params;
use tempfile::TempDir;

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
    assert_eq!(response.start_ms, Some(NOW_MS - 60_000));
    assert_eq!(response.end_ms, NOW_MS - 50_000);
    assert_eq!(response.output_tokens, 200);
}

#[test]
fn generation_metadata_resolves_the_response_model() {
    let home = TempDir::new().unwrap();
    install_store(home.path(), ".gemini/antigravity/conversations");
    let path = home
        .path()
        .join(".gemini/antigravity/conversations/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.db");
    {
        let connection = Connection::open(&path).unwrap();
        let chat = encode_bytes_field(19, b"gemini-speed-test");
        let mut generation = encode_bytes_field(1, &chat);
        generation.extend(encode_varint_field(2, 1));
        connection
            .execute(
                "INSERT INTO gen_metadata (idx, data, size) VALUES (1, ?1, ?2)",
                params![generation, generation.len() as i64],
            )
            .unwrap();
    }
    let scan = scan_responses(
        home.path(),
        NOW_MS - 14 * 86_400_000,
        NOW_MS,
        &CancelToken::new(),
    )
    .unwrap();
    assert_eq!(scan.responses.len(), 1);
    assert_eq!(
        scan.responses[0].model.as_deref(),
        Some("gemini-speed-test")
    );
}

#[test]
fn cancellation_stops_the_scan() {
    let home = TempDir::new().unwrap();
    install_store(home.path(), ".gemini/antigravity/conversations");
    let cancel = CancelToken::new();
    cancel.cancel();
    assert!(scan_responses(home.path(), 0, NOW_MS, &cancel).is_err());
}
