//! Parsed Token Speed timing kept in the scan cache, so a restart does not read unchanged history
//! again. Each entry holds the timing from one file and the revision it was read at. Entries nobody
//! asks for age out with the rest of the cache.

use super::{Prompt, Sample};
use crate::providers::antigravity::timing::AntigravityResponse;
use crate::scan::{Reader, Record, Revision, ScanStore, Writer};
use std::io;
use std::path::Path;

/// Raise this whenever any source's parsing changes: entries read under other rules are ignored.
const RULES: &[u8] = b"4";

/// Where timing is saved. `None` when the scan was pointed at another home folder, such as a test's
/// temporary one: its files must not leave entries in the app's cache.
pub(crate) type SavedTiming = Option<&'static ScanStore>;

/// Timing parsed from one file, with the revision it was parsed at.
pub(crate) struct Entry<S, T> {
    pub stamp: S,
    pub rows: Vec<T>,
}

fn key(source: &str, path: &Path) -> String {
    format!("speed-timing:{source}:{}", path.to_string_lossy())
}

/// The last saved timing for `path`. The caller decides whether its stamp is still current.
pub(crate) fn load<S: Record, T: Record>(
    saved: SavedTiming,
    source: &str,
    path: &Path,
) -> Option<Entry<S, T>> {
    let bytes = saved?.load_result(&key(source, path), RULES)?;
    let mut reader = Reader::new(&bytes);
    let stamp = S::decode(&mut reader)?;
    let rows = reader.seq()?;
    reader.is_empty().then_some(Entry { stamp, rows })
}

pub(crate) fn save<S: Record, T: Record>(
    saved: SavedTiming,
    source: &str,
    path: &Path,
    stamp: &S,
    rows: &[T],
) {
    let Some(saved) = saved else { return };
    let mut writer = Writer::new();
    stamp.encode(&mut writer);
    writer.seq(rows);
    saved.store_result(&key(source, path), RULES, &writer.into_bytes());
}

/// The revision of a SQLite database and the start of the window read from it.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct DatabaseRead {
    pub stamp: DatabaseStamp,
    pub since_ms: i64,
}

impl DatabaseRead {
    /// Whether rows read this way answer a request at `stamp` for everything since `since_ms`.
    pub fn covers(&self, stamp: DatabaseStamp, since_ms: i64) -> bool {
        self.stamp == stamp && self.since_ms <= since_ms
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct DatabaseStamp {
    main: Revision,
    wal: Option<Revision>,
    journal: Option<Revision>,
}

impl DatabaseStamp {
    /// An empty sidecar holds no frames, so it counts as missing: Antigravity resets every
    /// conversation's WAL on launch, which would otherwise make the whole history look fresh and
    /// force a full re-read. Content that left a sidecar moved the main file's own revision.
    pub(crate) fn read(path: &Path) -> io::Result<Self> {
        fn sidecar(path: &Path, suffix: &str) -> io::Result<Option<Revision>> {
            let mut name = path.as_os_str().to_owned();
            name.push(suffix);
            match Revision::read(Path::new(&name)) {
                Ok(revision) => Ok(Some(revision).filter(|revision| revision.size > 0)),
                Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
                Err(error) => Err(error),
            }
        }
        Ok(Self {
            main: Revision::read(path)?,
            wal: sidecar(path, "-wal")?,
            journal: sidecar(path, "-journal")?,
        })
    }

    /// Whether any write could have landed since `since_ms`.
    pub(crate) fn updated_since(self, since_ms: i64) -> bool {
        [Some(self.main), self.wal, self.journal]
            .into_iter()
            .flatten()
            .any(|revision| revision.mtime_ns / 1_000_000 >= since_ms)
    }
}

impl Record for Revision {
    fn encode(&self, writer: &mut Writer) {
        writer.varint(self.size);
        writer.i64(self.mtime_ns);
        writer.i64(self.ctime_ns);
        writer.varint(self.dev);
        writer.varint(self.ino);
    }

    fn decode(reader: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            size: reader.varint()?,
            mtime_ns: reader.i64()?,
            ctime_ns: reader.i64()?,
            dev: reader.varint()?,
            ino: reader.varint()?,
        })
    }
}

fn encode_optional<T: Record>(value: &Option<T>, writer: &mut Writer) {
    writer.bool(value.is_some());
    if let Some(value) = value {
        value.encode(writer);
    }
}

fn decode_optional<T: Record>(reader: &mut Reader<'_>) -> Option<Option<T>> {
    Some(if reader.bool()? {
        Some(T::decode(reader)?)
    } else {
        None
    })
}

impl Record for DatabaseRead {
    fn encode(&self, writer: &mut Writer) {
        self.stamp.main.encode(writer);
        encode_optional(&self.stamp.wal, writer);
        encode_optional(&self.stamp.journal, writer);
        writer.i64(self.since_ms);
    }

    fn decode(reader: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            stamp: DatabaseStamp {
                main: Revision::decode(reader)?,
                wal: decode_optional(reader)?,
                journal: decode_optional(reader)?,
            },
            since_ms: reader.i64()?,
        })
    }
}

impl Record for Prompt {
    fn encode(&self, writer: &mut Writer) {
        writer.i64(self.uncached);
        writer.i64(self.cached);
    }

    fn decode(reader: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            uncached: reader.i64()?,
            cached: reader.i64()?,
        })
    }
}

impl Record for Sample {
    fn encode(&self, writer: &mut Writer) {
        writer.i64(self.finished_ms);
        writer.i64(self.duration_ms);
        writer.i64(self.output_tokens);
        writer.opt_str(self.model.as_deref());
        encode_optional(&self.prompt, writer);
    }

    fn decode(reader: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            finished_ms: reader.i64()?,
            duration_ms: reader.i64()?,
            output_tokens: reader.i64()?,
            model: reader.opt_str()?.map(|name| name.to_string()),
            prompt: decode_optional(reader)?,
        })
    }
}

/// A transcript response: its id and timing.
impl Record for (String, Sample) {
    fn encode(&self, writer: &mut Writer) {
        writer.str(&self.0);
        self.1.encode(writer);
    }

    fn decode(reader: &mut Reader<'_>) -> Option<Self> {
        Some((reader.str()?.to_string(), Sample::decode(reader)?))
    }
}

impl Record for AntigravityResponse {
    fn encode(&self, writer: &mut Writer) {
        writer.str(&self.key);
        writer.i64(self.start_ms);
        writer.i64(self.end_ms);
        writer.i64(self.output_tokens);
        writer.opt_str(self.model.as_deref());
    }

    fn decode(reader: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            key: reader.str()?.to_string(),
            start_ms: reader.i64()?,
            end_ms: reader.i64()?,
            output_tokens: reader.i64()?,
            model: reader.opt_str()?.map(|name| name.to_string()),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::DatabaseStamp;
    use std::fs::{self, File};
    use std::time::{Duration, SystemTime, UNIX_EPOCH};

    fn write(path: &std::path::Path, bytes: &[u8], age: Duration) {
        fs::write(path, bytes).unwrap();
        File::options()
            .write(true)
            .open(path)
            .unwrap()
            .set_modified(SystemTime::now() - age)
            .unwrap();
    }

    #[test]
    fn an_empty_wal_touched_this_week_does_not_make_an_old_database_fresh() {
        let dir = tempfile::TempDir::new().unwrap();
        let db = dir.path().join("a.db");
        let wal = dir.path().join("a.db-wal");
        let week_ago = SystemTime::now() - Duration::from_secs(7 * 86_400);
        let since_ms = week_ago.duration_since(UNIX_EPOCH).unwrap().as_millis() as i64;
        write(&db, b"main", Duration::from_secs(30 * 86_400));
        write(&wal, b"", Duration::from_secs(3_600));
        let before = DatabaseStamp::read(&db).unwrap();
        assert!(!before.updated_since(since_ms));
        write(&wal, b"", Duration::ZERO);
        assert!(DatabaseStamp::read(&db).unwrap() == before);

        // A WAL with frames written this week does mean new content.
        write(&wal, b"frames", Duration::from_secs(3_600));
        assert!(DatabaseStamp::read(&db).unwrap().updated_since(since_ms));
    }
}
