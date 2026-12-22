use super::super::proto::GenerationEvent;
use crate::scan::store::StoredFile;
use crate::scan::{codec, Reader, Record, Revision, ScanStore, Writer};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::io::{self, ErrorKind};
use std::path::{Path, PathBuf};

const PARTITION: &str = "antigravity-conversations";
const LAYOUT: u32 = 3;
const MAX_BYTES: usize = 8 * 1024 * 1024;
const MAX_DATABASES: usize = 1_024;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) struct DatabaseRevision {
    pub main: Revision,
    pub(super) wal: Option<Revision>,
    pub(super) journal: Option<Revision>,
    pub acp_steps: bool,
}

impl DatabaseRevision {
    pub fn read(path: &Path) -> io::Result<Self> {
        fn sidecar(path: &Path, suffix: &str) -> io::Result<Option<Revision>> {
            let mut sibling = path.as_os_str().to_owned();
            sibling.push(suffix);
            match Revision::read(Path::new(&sibling)) {
                Ok(revision) => Ok(Some(revision)),
                Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
                Err(error) => Err(error),
            }
        }

        Ok(Self {
            main: Revision::read(path)?,
            wal: sidecar(path, "-wal")?,
            journal: sidecar(path, "-journal")?,
            acp_steps: false,
        })
    }

    pub fn allows_immutable_read(self) -> bool {
        self.wal.is_none_or(|sidecar| sidecar.size == 0)
            && self.journal.is_none_or(|sidecar| sidecar.size == 0)
    }

    pub(super) fn sidecar_state(self) -> Vec<u8> {
        let mut writer = Writer::new();
        for sidecar in [self.wal, self.journal] {
            writer.bool(sidecar.is_some());
            if let Some(revision) = sidecar {
                writer.varint(revision.size);
                writer.i64(revision.mtime_ns);
                writer.i64(revision.ctime_ns);
                writer.varint(revision.dev);
                writer.varint(revision.ino);
            }
        }
        writer.bool(self.acp_steps);
        writer.into_bytes()
    }
}

/// Bounded, per-database parse results. Dates and prices are assembled in the current
/// worker, so a cache hit cannot freeze a local time zone or a model rate.
pub(super) struct Checkpoint {
    store: ScanStore,
    existing: HashMap<String, StoredFile>,
    retained: HashSet<String>,
    changed: Vec<StoredFile>,
    bytes: usize,
}

impl Checkpoint {
    pub fn open(path: PathBuf) -> Self {
        let store = ScanStore::at(path);
        let existing = store
            .load_partition(PARTITION, LAYOUT)
            .into_iter()
            .map(|entry| (entry.path.clone(), entry))
            .collect();
        Self {
            store,
            existing,
            retained: HashSet::new(),
            changed: Vec::new(),
            bytes: 0,
        }
    }

    pub fn read(&self, path: &Path, revision: DatabaseRevision) -> Option<Vec<GenerationEvent>> {
        let entry = self.existing.get(path.to_str()?)?;
        if entry.revision != revision.main || entry.state != revision.sidecar_state() {
            return None;
        }
        Self::decode(entry)
    }

    fn decode(entry: &StoredFile) -> Option<Vec<GenerationEvent>> {
        let events = (entry.anchor == Some(checksum(&entry.items)))
            .then(|| codec::seq_from_bytes(&entry.items))
            .flatten();
        if events.is_none() {
            crate::qlog!(
                Warn,
                "scan-cache",
                "invalid Antigravity cache record; reading the conversation database"
            );
        }
        events
    }

    pub fn last_good(
        &self,
        path: &Path,
        revision: DatabaseRevision,
    ) -> Option<Vec<GenerationEvent>> {
        let entry = self.existing.get(path.to_str()?)?;
        if (entry.revision.dev, entry.revision.ino) != (revision.main.dev, revision.main.ino)
            || revision.main.ino == 0
            || entry.state.last().copied() != Some(u8::from(revision.acp_steps))
        {
            return None;
        }
        Self::decode(entry)
    }

    pub fn keep_previous(&mut self, path: &Path) {
        let Some(path) = path.to_str() else { return };
        let Some(entry) = self.existing.get(path) else {
            return;
        };
        let size = path.len() + entry.state.len() + entry.items.len();
        if self.retained.len() < MAX_DATABASES
            && size <= MAX_BYTES - self.bytes
            && self.retained.insert(path.to_owned())
        {
            self.bytes += size;
        }
    }

    pub fn retain(
        &mut self,
        path: &Path,
        revision: DatabaseRevision,
        events: &[GenerationEvent],
        from_checkpoint: bool,
    ) {
        let Some(path) = path.to_str() else { return };
        if self.retained.len() >= MAX_DATABASES {
            return;
        }
        let state = revision.sidecar_state();
        let mut items = None;
        let item_bytes = match self.existing.get(path) {
            Some(entry) if from_checkpoint => entry.items.len(),
            // A freshly decoded source must be able to replace an unreadable cache record, even
            // when its source revision is the same. For a memory hit, compare the encoded bytes.
            entry => {
                let encoded = codec::seq_to_bytes(events);
                let size = encoded.len();
                if !entry.is_some_and(|entry| {
                    entry.revision == revision.main
                        && entry.state == state
                        && entry.items == encoded
                }) {
                    items = Some(encoded);
                }
                size
            }
        };
        let size = path.len() + state.len() + item_bytes;
        if size > MAX_BYTES - self.bytes {
            return;
        }
        self.bytes += size;
        self.retained.insert(path.to_owned());
        if let Some(items) = items {
            self.changed.push(StoredFile {
                path: path.to_owned(),
                revision: revision.main,
                committed_end: 0,
                fragment_len: 0,
                anchor: Some(checksum(&items)),
                state,
                items,
                fragment_items: Vec::new(),
            });
        }
    }

    pub fn store(&self) -> &ScanStore {
        &self.store
    }

    pub fn commit(self) {
        let removed: Vec<_> = self
            .existing
            .into_keys()
            .filter(|path| !self.retained.contains(path))
            .collect();
        self.store
            .commit(PARTITION, LAYOUT, &self.changed, &removed);
    }
}

fn checksum(bytes: &[u8]) -> [u8; 16] {
    let digest = Sha256::digest(bytes);
    let mut result = [0; 16];
    result.copy_from_slice(&digest[..16]);
    result
}

impl Record for GenerationEvent {
    fn encode(&self, writer: &mut Writer) {
        writer.str(&self.model);
        writer.i64(self.input_tokens);
        writer.i64(self.output_tokens);
        writer.i64(self.cache_read_tokens);
        writer.i64(self.timestamp_seconds);
    }

    fn decode(reader: &mut Reader<'_>) -> Option<Self> {
        let model = reader.str()?;
        let input_tokens = reader.i64()?;
        let output_tokens = reader.i64()?;
        let cache_read_tokens = reader.i64()?;
        let timestamp_seconds = reader.i64()?;
        if model.is_empty()
            || input_tokens < 0
            || output_tokens < 0
            || cache_read_tokens < 0
            || timestamp_seconds <= 0
        {
            return None;
        }
        Some(Self {
            model: model.to_string(),
            input_tokens,
            output_tokens,
            cache_read_tokens,
            timestamp_seconds,
        })
    }
}
