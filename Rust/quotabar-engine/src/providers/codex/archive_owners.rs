use super::sessions::SharedAttribution;
use crate::context::CancelToken;
use crate::scan::reader::read_zstd_chunks;
use crate::scan::{store::StoredFile, DiscoveredFile, Revision, ScanStore};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::io::{self, Read};
use std::path::Path;
use std::sync::Mutex;

const LAYOUT: u32 = 1;
const PREFIX_LIMIT: usize = 16 * 1024;
const OWNER_MARKER: &[u8] = b"\"creator_account_id\":\"";

/// Share immutable archive ownership across cards and fresh scan-worker processes. A successful
/// probe stores only the normalized owner's digest (or an empty record for an unstamped file).
pub(super) fn retain_account_files(
    files: Vec<DiscoveredFile>,
    attribution: &SharedAttribution,
    cancel: &CancelToken,
    store: &ScanStore,
) -> Result<Vec<DiscoveredFile>, ()> {
    let root = attribution
        .home
        .canonicalize()
        .unwrap_or_else(|_| attribution.home.clone());
    let has_archives = files
        .iter()
        .any(|file| file.is_zstd() && file.path.starts_with(&root));
    // Sibling cards in one batch should not decompress the same cold archives at the same time.
    static ARCHIVE_PROBES: Mutex<()> = Mutex::new(());
    let _probes = has_archives.then(|| {
        ARCHIVE_PROBES
            .lock()
            .unwrap_or_else(|error| error.into_inner())
    });
    let partition = format!("codex-archive-owners:{}", root.display());
    let mut cached: HashMap<_, _> = if has_archives {
        store
            .load_partition(&partition, LAYOUT)
            .into_iter()
            .map(|row| (row.path.clone(), row))
            .collect()
    } else {
        HashMap::new()
    };
    let identity = owner_digest(&attribution.identity);
    let mut changed = Vec::new();
    let mut matching = Vec::with_capacity(files.len());
    for file in files {
        cancel.check().map_err(|_| ())?;
        // Discovery already canonicalizes the root and does not follow symlinks below it.
        if !file.path.starts_with(&root) {
            matching.push(file);
            continue;
        }
        let archive_path = file.path.to_str().filter(|_| file.is_zstd());
        let candidate = archive_path.and_then(|path| cached.remove(path));
        let owner = match candidate {
            Some(row)
                if row.revision == file.revision
                    && (row.state.is_empty() || row.state.len() == 32) =>
            {
                row.state.as_slice().try_into().ok()
            }
            _ => {
                let (owner, readable) = probe_owner(&file);
                if let Some(path) = archive_path {
                    if readable && Revision::read(&file.path).ok() == Some(file.revision) {
                        changed.push(StoredFile {
                            path: path.to_owned(),
                            revision: file.revision,
                            committed_end: 0,
                            fragment_len: 0,
                            anchor: None,
                            state: owner.map_or_else(Vec::new, |digest| digest.to_vec()),
                            items: Vec::new(),
                            fragment_items: Vec::new(),
                        });
                    }
                }
                owner
            }
        };
        if owner.map_or(attribution.keeps_unattributed, |owner| owner == identity) {
            matching.push(file);
        }
    }
    // Different accounts can discover different subsets. Remove only archives that no longer exist.
    let removed: Vec<_> = cached
        .into_keys()
        .filter(|path| {
            Revision::read(Path::new(path))
                .is_err_and(|error| error.kind() == io::ErrorKind::NotFound)
        })
        .collect();
    store.commit(&partition, LAYOUT, &changed, &removed);
    Ok(matching)
}

fn owner_digest(owner: &str) -> [u8; 32] {
    Sha256::digest(owner.to_ascii_lowercase()).into()
}

fn probe_owner(file: &DiscoveredFile) -> (Option<[u8; 32]>, bool) {
    let mut head = Vec::with_capacity(PREFIX_LIMIT);
    let read = if file.is_zstd() {
        read_zstd_chunks(&file.path, |chunk| {
            head.extend_from_slice(&chunk[..chunk.len().min(PREFIX_LIMIT - head.len())]);
            Ok(head.len() < PREFIX_LIMIT)
        })
        .map(|_| ())
    } else {
        std::fs::File::open(&file.path)
            .and_then(|source| source.take(PREFIX_LIMIT as u64).read_to_end(&mut head))
            .map(|_| ())
    };
    (creator_digest(&head), read.is_ok())
}

fn creator_digest(head: &[u8]) -> Option<[u8; 32]> {
    let start = memchr::memmem::find(head, OWNER_MARKER)? + OWNER_MARKER.len();
    let rest = &head[start..];
    let end = memchr::memchr(b'"', rest)?;
    let owner = std::str::from_utf8(&rest[..end]).ok()?;
    (!owner.is_empty()).then(|| owner_digest(owner))
}

#[cfg(test)]
mod tests {
    use super::*;
    use ruzstd::encoding::{compress_to_vec, CompressionLevel};

    fn write_archive(path: &Path, metadata: &[u8]) -> DiscoveredFile {
        let mut frames = compress_to_vec(&b"{}\n"[..], CompressionLevel::Uncompressed);
        frames.extend(compress_to_vec(metadata, CompressionLevel::Uncompressed));
        std::fs::write(path, frames).unwrap();
        DiscoveredFile {
            path: path.to_owned(),
            revision: Revision::read(path).unwrap(),
        }
    }

    #[test]
    fn shared_archive_owners_survive_worker_restart_and_follow_file_revisions() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let path = root.join("session.jsonl.zst");
        let cache = root.join("scan-cache.sqlite3");
        let account = SharedAttribution {
            home: root.clone(),
            identity: "ACCOUNT-A".into(),
            keeps_unattributed: false,
        };
        let cancel = CancelToken::new();
        let partition = format!("codex-archive-owners:{}", root.display());

        let original = write_archive(&path, br#"{"creator_account_id":"account-a"}"#);
        let store = ScanStore::at(cache.clone());
        let matched =
            retain_account_files(vec![original.clone()], &account, &cancel, &store).unwrap();
        assert_eq!(matched, vec![original]);
        drop(store);

        let store = ScanStore::at(cache);
        assert_eq!(
            store.load_partition(&partition, LAYOUT)[0].state,
            owner_digest("account-a")
        );
        let replacement = write_archive(&path, br#"{"creator_account_id":"other-account"}"#);
        assert!(
            retain_account_files(vec![replacement.clone()], &account, &cancel, &store)
                .unwrap()
                .is_empty()
        );
        let row = store.load_partition(&partition, LAYOUT).pop().unwrap();
        assert_eq!(row.revision, replacement.revision);
        assert_eq!(row.state, owner_digest("other-account"));

        let unstamped = write_archive(&path, b"{}");
        assert!(
            retain_account_files(vec![unstamped.clone()], &account, &cancel, &store)
                .unwrap()
                .is_empty()
        );
        assert!(store.load_partition(&partition, LAYOUT)[0].state.is_empty());
        let fallback = SharedAttribution {
            keeps_unattributed: true,
            ..account
        };
        assert_eq!(
            retain_account_files(vec![unstamped.clone()], &fallback, &cancel, &store).unwrap(),
            vec![unstamped]
        );
    }
}
