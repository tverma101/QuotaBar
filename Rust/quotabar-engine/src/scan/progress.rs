//! Keeps what a scan has parsed, so an interrupted scan continues instead of starting over.
//!
//! The result of a scan is still all or nothing. Only the per-file cache is saved early: each entry
//! describes bytes already read, which stay true whether or not the rest of the scan finishes.

use super::incremental::{Cached, IncrementalScanner, LineParser};
use super::store::StoredFile;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Save after this much parsing, or this long since the last save, whichever comes first.
const SAVE_BYTES: u64 = 16 * 1024 * 1024;
const SAVE_INTERVAL: Duration = Duration::from_secs(5);

pub(super) struct Progress<'a, P: LineParser> {
    scanner: &'a IncrementalScanner<P>,
    state: Mutex<State<P>>,
}

struct State<P: LineParser> {
    unsaved: Vec<StoredFile>,
    unsaved_bytes: u64,
    saved_at: Instant,
    /// Files a cancelled scan read only in part.
    interrupted: Vec<(PathBuf, Cached<P>)>,
}

impl<'a, P: LineParser> Progress<'a, P> {
    pub fn new(scanner: &'a IncrementalScanner<P>) -> Self {
        Progress {
            scanner,
            state: Mutex::new(State {
                unsaved: Vec::new(),
                unsaved_bytes: 0,
                saved_at: Instant::now(),
                interrupted: Vec::new(),
            }),
        }
    }

    pub fn parsed(&self, path: &Path, cached: &Cached<P>, bytes_read: u64) {
        let Some(store) = self.scanner.store else {
            return;
        };
        let record = self.scanner.encode(path, cached);
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.unsaved.push(record);
        state.unsaved_bytes += bytes_read;
        if state.unsaved_bytes < SAVE_BYTES && state.saved_at.elapsed() < SAVE_INTERVAL {
            return;
        }
        let ready = std::mem::take(&mut state.unsaved);
        state.unsaved_bytes = 0;
        state.saved_at = Instant::now();
        drop(state);
        store.commit(&self.scanner.partition, P::LAYOUT, &ready, &[]);
    }

    /// Keep the part of a file read before cancellation. Its recorded size stops at the last line
    /// read, so the next scan sees the rest of the file as appended rows.
    pub fn interrupted(&self, path: &Path, cached: Cached<P>, bytes_read: u64) {
        self.parsed(path, &cached, bytes_read);
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .interrupted
            .push((path.to_path_buf(), cached));
    }

    /// Records still to save, and the partly read files.
    pub fn finish(self) -> (Vec<StoredFile>, Vec<(PathBuf, Cached<P>)>) {
        let state = self.state.into_inner().unwrap_or_else(|e| e.into_inner());
        (state.unsaved, state.interrupted)
    }
}
