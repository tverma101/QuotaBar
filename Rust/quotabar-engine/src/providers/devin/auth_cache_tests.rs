use super::DevinAuthStore;
use std::fs::{File, FileTimes};
use std::path::Path;

fn write(path: &Path, key: &str) {
    let conn = rusqlite::Connection::open(path).unwrap();
    conn.execute_batch("CREATE TABLE IF NOT EXISTS ItemTable (key TEXT PRIMARY KEY, value TEXT);")
        .unwrap();
    conn.execute(
        "INSERT OR REPLACE INTO ItemTable VALUES ('windsurfAuthStatus', ?1)",
        [serde_json::json!({"apiKey": key}).to_string()],
    )
    .unwrap();
}

#[test]
fn saved_database_replacement_and_rewrite_do_not_keep_the_old_key() {
    for replace in [true, false] {
        let temp = tempfile::tempdir().unwrap();
        let db = temp.path().join("state.vscdb");
        write(&db, "fixture-one");
        let before = std::fs::metadata(&db).unwrap();
        let store = DevinAuthStore::new(vec![], vec![db.clone()]);
        assert_eq!(
            store.load_app_auth(&db).unwrap().unwrap().api_key,
            "fixture-one"
        );
        if replace {
            let replacement = temp.path().join("replacement.vscdb");
            write(&replacement, "fixture-two");
            std::fs::rename(&db, temp.path().join("previous.vscdb")).unwrap();
            std::fs::rename(replacement, &db).unwrap();
        } else {
            write(&db, "fixture-two");
        }
        File::options()
            .write(true)
            .open(&db)
            .unwrap()
            .set_times(FileTimes::new().set_modified(before.modified().unwrap()))
            .unwrap();
        let after = std::fs::metadata(&db).unwrap();
        assert_eq!(before.len(), after.len());
        assert_eq!(before.modified().unwrap(), after.modified().unwrap());
        for _ in 0..2 {
            assert_eq!(
                store.load_app_auth(&db).unwrap().unwrap().api_key,
                "fixture-two"
            );
        }
    }
}
