use sha2::{Digest, Sha256};
use std::fs::File;
use std::io::{self, Write};
use std::path::Path;

/// File identity, size, and both write and metadata change times for the database and WAL.
/// Journal contents are read by SQLite on a miss. A platform that cannot report this metadata
/// cannot vouch for a cache hit.
pub(super) fn revision(path: &Path) -> io::Result<String> {
    let mut hash = Sha256::new();
    let main = File::open(path)?;
    fingerprint_file(&main, &mut hash)?;
    #[cfg(windows)]
    fingerprint_database_header(main, path, &mut hash)?;
    let mut wal = path.as_os_str().to_owned();
    wal.push("-wal");
    match File::open(wal) {
        Ok(file) => {
            hash.update([1]);
            fingerprint_file(&file, &mut hash)?;
            #[cfg(windows)]
            fingerprint_wal(file, &mut hash)?;
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => hash.update([0]),
        Err(error) => return Err(error),
    }
    use std::fmt::Write as _;
    let mut digest = String::with_capacity(64);
    for byte in hash.finalize() {
        let _ = write!(digest, "{byte:02x}");
    }
    Ok(digest)
}

#[cfg(windows)]
fn fingerprint_database_header(mut file: File, path: &Path, hash: &mut Sha256) -> io::Result<()> {
    use std::io::Read;
    let mut journal = path.as_os_str().to_owned();
    journal.push("-journal");
    if Path::new(&journal).try_exists()? {
        return Err(io::Error::other("SQLite rollback journal is present"));
    }
    // The change counter at offset 24 covers SQLite commits outside WAL mode even if a
    // Windows writer still has the database open and the write time has not been published.
    let mut header = [0; 100];
    file.read_exact(&mut header)?;
    if &header[..16] != b"SQLite format 3\0" {
        return Err(io::Error::other("Unexpected SQLite database header"));
    }
    hash.update(header);
    Ok(())
}

#[cfg(any(windows, test))]
fn fingerprint_wal(file: File, hash: &mut Sha256) -> io::Result<()> {
    use std::io::Read;
    const LIMIT: u64 = 8 * 1024 * 1024;
    let expected = file.metadata()?.len();
    if expected > LIMIT {
        return Err(io::Error::other("SQLite WAL exceeds the fingerprint budget"));
    }
    // SQLite can reuse WAL space while the writer keeps its handle open. Size and file times
    // alone cannot fence that case on Windows. A large or changing WAL uses the live projection.
    let mut reader = file.take(expected + 1);
    let mut remaining = expected;
    let mut buffer = [0; 32 * 1024];
    loop {
        let count = reader.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        remaining = remaining.checked_sub(count as u64)
            .ok_or_else(|| io::Error::other("SQLite WAL length changed during fingerprinting"))?;
        hash.update(&buffer[..count]);
    }
    if remaining != 0 {
        return Err(io::Error::other("SQLite WAL length changed during fingerprinting"));
    }
    Ok(())
}

pub(super) fn write_history(path: &Path, content: &[u8]) -> io::Result<()> {
    if content.len() > 2 * 1024 * 1024 {
        return Err(io::Error::other("Freebuff history cache exceeded its byte budget"));
    }
    let directory = path.parent().ok_or_else(|| io::Error::other("Missing cache directory"))?;
    let mut staged = tempfile::NamedTempFile::new_in(directory)?;
    staged.write_all(content)?;
    staged.persist(path).map_err(|error| error.error)?;
    Ok(())
}

#[cfg(unix)]
fn fingerprint_file(file: &File, hash: &mut Sha256) -> io::Result<()> {
    use std::os::unix::fs::MetadataExt;
    let metadata = file.metadata()?;
    hash.update(metadata.dev().to_le_bytes());
    hash.update(metadata.ino().to_le_bytes());
    hash.update(metadata.len().to_le_bytes());
    hash.update(metadata.mtime().to_le_bytes());
    hash.update(metadata.mtime_nsec().to_le_bytes());
    hash.update(metadata.ctime().to_le_bytes());
    hash.update(metadata.ctime_nsec().to_le_bytes());
    Ok(())
}

#[cfg(windows)]
fn fingerprint_file(file: &File, hash: &mut Sha256) -> io::Result<()> {
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Storage::FileSystem::{
        FILE_BASIC_INFO, FILE_ID_INFO, FileBasicInfo, FileIdInfo, GetFileInformationByHandleEx,
    };
    let mut basic = FILE_BASIC_INFO::default();
    let mut identity = FILE_ID_INFO::default();
    let handle = file.as_raw_handle();
    // The live handle and buffers remain valid for both calls. Each buffer's layout and size
    // match the corresponding Windows information class.
    unsafe {
        if GetFileInformationByHandleEx(
            handle, FileBasicInfo, (&mut basic as *mut FILE_BASIC_INFO).cast(),
            size_of::<FILE_BASIC_INFO>() as u32,
        ) == 0 || GetFileInformationByHandleEx(
            handle, FileIdInfo, (&mut identity as *mut FILE_ID_INFO).cast(),
            size_of::<FILE_ID_INFO>() as u32,
        ) == 0 {
            return Err(io::Error::last_os_error());
        }
    }
    hash.update(identity.VolumeSerialNumber.to_le_bytes());
    hash.update(identity.FileId.Identifier);
    hash.update(file.metadata()?.len().to_le_bytes());
    hash.update(basic.LastWriteTime.to_le_bytes());
    hash.update(basic.ChangeTime.to_le_bytes());
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn revision_changes_for_wal_appearance_and_same_size_replacement() {
        let temp = tempfile::tempdir().unwrap();
        let db = temp.path().join("sample.db");
        let wal = temp.path().join("sample.db-wal");
        let writer = rusqlite::Connection::open(&db).unwrap();
        writer.execute_batch("CREATE TABLE receipt (tokens INTEGER)").unwrap();
        drop(writer);
        let first = revision(&db).unwrap();
        assert_eq!(revision(&db).unwrap(), first);
        fs::write(&wal, b"journal").unwrap();
        assert_ne!(revision(&db).unwrap(), first);
        fs::remove_file(&wal).unwrap();
        assert_eq!(revision(&db).unwrap(), first);

        let retired = temp.path().join("old.db");
        fs::rename(&db, &retired).unwrap();
        fs::copy(retired, &db).unwrap();
        assert_ne!(revision(&db).unwrap(), first);
    }

    #[test]
    fn bounded_wal_fingerprint_detects_rewrites_at_the_same_size() {
        let temp = tempfile::tempdir().unwrap();
        let wal = temp.path().join("sample.db-wal");
        let fingerprint = || {
            let mut hash = Sha256::new();
            fingerprint_wal(File::open(&wal).unwrap(), &mut hash)?;
            Ok::<_, io::Error>(hash.finalize())
        };
        fs::write(&wal, b"journal one").unwrap();
        let first = fingerprint().unwrap();
        fs::write(&wal, b"journal two").unwrap();
        assert_ne!(fingerprint().unwrap(), first);
        File::create(&wal).unwrap().set_len(8 * 1024 * 1024 + 1).unwrap();
        assert!(fingerprint().is_err());
    }

    #[test]
    fn history_cache_replaces_atomically_and_keeps_last_good_on_size_error() {
        let temp = tempfile::tempdir().unwrap();
        let cache = temp.path().join("history-v1.json");
        write_history(&cache, b"old").unwrap();
        write_history(&cache, b"new").unwrap();
        assert!(write_history(&cache, &vec![0; 2 * 1024 * 1024 + 1]).is_err());
        assert_eq!(fs::read(cache).unwrap(), b"new");
    }
}
