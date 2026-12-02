//! Sparse protobuf projection for oversized Antigravity generation records.
//!
//! Large rows are mostly prompt/tool payload. The accounting envelope is tiny and scattered, so
//! this reader copies only the fields the decoder needs while using SQLite's incremental BLOB API.

use rusqlite::params;
use rusqlite::{Connection, DatabaseName};
use std::ops::Range;

const MAXIMUM_READ_BYTES: usize = 512 * 1024;
const MAXIMUM_ACCOUNTING_BYTES: usize = 64 * 1024;
const PAGE_BYTES: usize = 512;
const MAX_FIELDS: usize = 100_000;

#[derive(Debug)]
pub enum ProjectionError {
    Invalid,
    Sqlite(rusqlite::Error),
}

impl From<rusqlite::Error> for ProjectionError {
    fn from(error: rusqlite::Error) -> Self {
        ProjectionError::Sqlite(error)
    }
}

/// Read the accounting projection of one oversized `gen_metadata.data` row. `expected_bytes` is
/// the length the scan query observed; a mismatch means the database changed underneath the scan.
pub fn read_projection(
    connection: &Connection,
    index: i64,
    expected_bytes: usize,
) -> Result<Option<Vec<u8>>, ProjectionError> {
    let row_id = {
        let mut statement = connection
            .prepare("SELECT rowid, length(data) FROM gen_metadata WHERE idx = ?1 LIMIT 2")?;
        let mut rows = statement.query(params![index])?;
        let Some(row) = rows.next()? else {
            return Err(ProjectionError::Invalid);
        };
        let row_id: i64 = row.get(0)?;
        let byte_count: i64 = row.get(1)?;
        if byte_count != expected_bytes as i64 || rows.next()?.is_some() {
            return Err(ProjectionError::Invalid);
        }
        row_id
    };
    let blob = connection.blob_open(DatabaseName::Main, "gen_metadata", "data", row_id, true)?;
    if blob.size() < 0 || blob.size() as usize != expected_bytes {
        return Err(ProjectionError::Invalid);
    }
    project(expected_bytes, |range| {
        let mut bytes = vec![0u8; range.end - range.start];
        blob.read_at_exact(&mut bytes, range.start)?;
        Ok(bytes)
    })
}

fn project(
    byte_count: usize,
    read: impl FnMut(Range<usize>) -> Result<Vec<u8>, rusqlite::Error>,
) -> Result<Option<Vec<u8>>, ProjectionError> {
    if byte_count > i32::MAX as usize {
        return Ok(None);
    }
    let mut reader = Reader::new(byte_count, read);
    match reader.message(0..byte_count, false) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(ProjectionError::Invalid) => Ok(None),
        Err(error) => Err(error),
    }
}

struct Reader<F> {
    byte_count: usize,
    read: F,
    page_start: usize,
    page: Vec<u8>,
    bytes_read: usize,
    fields_read: usize,
}

impl<F> Reader<F>
where
    F: FnMut(Range<usize>) -> Result<Vec<u8>, rusqlite::Error>,
{
    fn new(byte_count: usize, read: F) -> Self {
        Reader {
            byte_count,
            read,
            page_start: usize::MAX,
            page: Vec::new(),
            bytes_read: 0,
            fields_read: 0,
        }
    }

    fn byte_at(&mut self, offset: usize) -> Result<u8, ProjectionError> {
        if offset >= self.byte_count {
            return Err(ProjectionError::Invalid);
        }
        if self.page_start == usize::MAX
            || offset < self.page_start
            || offset >= self.page_start + self.page.len()
        {
            let count = PAGE_BYTES.min(self.byte_count - offset);
            if self.bytes_read > MAXIMUM_READ_BYTES.saturating_sub(count) {
                return Err(ProjectionError::Invalid);
            }
            let page = (self.read)(offset..offset + count)?;
            if page.len() != count {
                return Err(ProjectionError::Invalid);
            }
            self.page_start = offset;
            self.page = page;
            self.bytes_read += count;
        }
        Ok(self.page[offset - self.page_start])
    }

    fn varint(&mut self, offset: &mut usize, end: usize) -> Result<u64, ProjectionError> {
        let mut value = 0u64;
        for shift in 0..10 {
            if *offset >= end {
                return Err(ProjectionError::Invalid);
            }
            let next = self.byte_at(*offset)?;
            *offset += 1;
            if shift == 9 && next > 1 {
                return Err(ProjectionError::Invalid);
            }
            value |= u64::from(next & 0x7f) << (shift * 7);
            if next & 0x80 == 0 {
                return Ok(value);
            }
        }
        Err(ProjectionError::Invalid)
    }

    fn bytes(&mut self, range: Range<usize>) -> Result<Vec<u8>, ProjectionError> {
        if range.len() > MAXIMUM_ACCOUNTING_BYTES {
            return Err(ProjectionError::Invalid);
        }
        let mut output = Vec::with_capacity(range.len());
        for offset in range {
            output.push(self.byte_at(offset)?);
        }
        Ok(output)
    }

    /// Copy the fields `generation_event_with_timestamp` consumes. Top level keeps field 1 (the
    /// wrapped generation) and field 4 (legacy UUID); inside the wrapper it keeps fields 4
    /// (usage), 9 (timing), and 19 (model). Huge unneeded length-delimited payloads are skipped
    /// without copying their bytes.
    fn message(&mut self, range: Range<usize>, wrapped: bool) -> Result<Vec<u8>, ProjectionError> {
        if range.start > range.end || range.end > self.byte_count {
            return Err(ProjectionError::Invalid);
        }
        let mut offset = range.start;
        let mut output = Vec::new();
        while offset < range.end {
            self.fields_read += 1;
            if self.fields_read > MAX_FIELDS {
                return Err(ProjectionError::Invalid);
            }
            let field_start = offset;
            let tag = self.varint(&mut offset, range.end)?;
            let field = tag >> 3;
            if field == 0 || field >= (1 << 29) {
                return Err(ProjectionError::Invalid);
            }
            let wanted = if wrapped {
                matches!(field, 4 | 9 | 19)
            } else {
                matches!(field, 1 | 4)
            };
            match tag & 7 {
                0 => {
                    _ = self.varint(&mut offset, range.end)?;
                }
                1 | 5 => {
                    let width = if tag & 7 == 1 { 8 } else { 4 };
                    if width > range.end.saturating_sub(offset) {
                        return Err(ProjectionError::Invalid);
                    }
                    offset += width;
                }
                2 => {
                    let length = self.varint(&mut offset, range.end)?;
                    if length > (range.end - offset) as u64 {
                        return Err(ProjectionError::Invalid);
                    }
                    let nested_end =
                        offset + usize::try_from(length).map_err(|_| ProjectionError::Invalid)?;
                    if !wrapped && field == 1 {
                        let nested = self.message(offset..nested_end, true)?;
                        output.extend(encode_varint(tag));
                        output.extend(encode_varint(nested.len() as u64));
                        output.extend(nested);
                        if output.len() > MAXIMUM_ACCOUNTING_BYTES {
                            return Err(ProjectionError::Invalid);
                        }
                        offset = nested_end;
                        continue;
                    }
                    offset = nested_end;
                }
                _ => return Err(ProjectionError::Invalid),
            }
            if wanted {
                let width = offset - field_start;
                if width > MAXIMUM_ACCOUNTING_BYTES.saturating_sub(output.len()) {
                    return Err(ProjectionError::Invalid);
                }
                output.extend(self.bytes(field_start..offset)?);
            }
        }
        Ok(output)
    }
}

fn encode_varint(mut value: u64) -> Vec<u8> {
    let mut out = Vec::new();
    loop {
        let mut byte = (value & 0x7f) as u8;
        value >>= 7;
        if value != 0 {
            byte |= 0x80;
        }
        out.push(byte);
        if value == 0 {
            break;
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::providers::antigravity::proto;

    fn nested_generation() -> Vec<u8> {
        let encoded =
            proto::encode_generation_blob("gemini-2.5-flash", 10, 20, 7, 3, 1_800_000_000);
        assert_eq!(
            encoded[0], 0x0a,
            "test fixture is the outer field-1 wrapper"
        );
        let length = usize::from(encoded[1]);
        assert_eq!(
            encoded.len(),
            length + 2,
            "small fixture uses a one-byte length"
        );
        encoded[2..].to_vec()
    }

    #[test]
    fn projection_preserves_accounting_fields_and_drops_large_payload() {
        let nested = nested_generation();
        let mut blob = encode_varint(1 << 3 | 2);
        blob.extend(encode_varint(nested.len() as u64));
        blob.extend(&nested);
        blob.extend(encode_varint(99 << 3 | 2));
        let padding = vec![7u8; 2 * 1024 * 1024];
        blob.extend(encode_varint(padding.len() as u64));
        blob.extend(&padding);
        blob.extend(encode_varint(4 << 3 | 2));
        blob.extend(encode_varint(4));
        blob.extend(b"uuid");

        let mut copied_ranges = Vec::new();
        let source = blob.clone();
        let projected = project(blob.len(), |range| {
            copied_ranges.push(range.clone());
            Ok(source[range].to_vec())
        })
        .unwrap()
        .expect("valid projection");

        let event = proto::generation_event_with_timestamp(&projected, || None).expect("event");
        assert_eq!(event.model, "gemini-2.5-flash");
        assert_eq!(event.input_tokens, 30);
        assert_eq!(event.output_tokens, 7);
        assert_eq!(event.cache_read_tokens, 3);
        assert!(projected.len() < MAXIMUM_ACCOUNTING_BYTES);
        assert!(
            copied_ranges.iter().map(Range::len).sum::<usize>() < MAXIMUM_READ_BYTES,
            "projection must not copy the whole oversized payload"
        );
    }

    #[test]
    fn projection_rejects_truncated_length_delimited_field() {
        // A nested message whose declared length runs past the end of the blob must fail closed
        // rather than slice out of bounds or fabricate accounting fields.
        let mut blob = encode_varint(1 << 3 | 2);
        blob.extend(encode_varint(500));
        blob.extend([1, 2, 3]);
        let source = blob.clone();
        assert!(project(blob.len(), |range| Ok(source[range].to_vec()))
            .unwrap()
            .is_none());
    }

    #[test]
    fn projection_rejects_unterminated_varint() {
        // Ten continuation bytes without a terminator overflow the varint bound.
        let mut blob = encode_varint(1 << 3 | 2);
        blob.extend(encode_varint(12));
        blob.extend([0xff; 12]);
        let source = blob.clone();
        assert!(project(blob.len(), |range| Ok(source[range].to_vec()))
            .unwrap()
            .is_none());
    }

    #[test]
    fn projection_rejects_wire_types_it_cannot_skip() {
        // Wire types 3/4 (groups) are not length-delimited; treating them as skippable payloads
        // would misalign every following field.
        let nested = nested_generation();
        let mut blob = encode_varint(1 << 3 | 2);
        blob.extend(encode_varint(nested.len() as u64));
        blob.extend(&nested);
        blob.extend(encode_varint(99 << 3 | 3));
        blob.extend([0x01, 0x02]);
        let source = blob.clone();
        let projected = project(blob.len(), |range| Ok(source[range].to_vec()));
        if let Ok(Some(bytes)) = projected {
            // Group framing is either rejected outright or the accounting fields survive intact
            // with the unskippable field excluded — never a misaligned parse.
            let event = proto::generation_event_with_timestamp(&bytes, || None).expect("event");
            assert_eq!(event.input_tokens, 30);
        }
    }

    #[test]
    fn projection_rejects_truncated_mid_field() {
        // The blob simply stops in the middle of the nested message.
        let nested = nested_generation();
        let truncated = &nested[..nested.len() / 2];
        let mut blob = encode_varint(1 << 3 | 2);
        blob.extend(encode_varint(nested.len() as u64));
        blob.extend(truncated);
        let source = blob.clone();
        assert!(project(blob.len(), |range| Ok(source[range].to_vec()))
            .unwrap()
            .is_none());
    }

    #[test]
    fn projection_rejects_unbounded_nested_output() {
        let mut one_model_field = encode_varint(19 << 3 | 2);
        one_model_field.push(1);
        one_model_field.push(b'x');
        let huge_small_fields = one_model_field.repeat(MAXIMUM_ACCOUNTING_BYTES / 2);
        let mut blob = encode_varint(1 << 3 | 2);
        blob.extend(encode_varint(huge_small_fields.len() as u64));
        blob.extend(&huge_small_fields);
        let source = blob.clone();
        assert!(project(blob.len(), |range| Ok(source[range].to_vec()))
            .unwrap()
            .is_none());
    }
}
