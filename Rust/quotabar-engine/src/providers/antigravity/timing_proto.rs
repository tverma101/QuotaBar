//! Protobuf wire decoding for Antigravity planner-response timing metadata.
//! Derived from the same MIT Agent Speed reader as `timing.rs`.

use super::proto::decode_varint;

pub(super) struct Field<'a> {
    number: u64,
    wire: u8,
    varint: u64,
    payload: &'a [u8],
}

/// A validating protobuf message reader with the same wire rules and last-field semantics as the
/// Agent Speed-derived Swift reader. Unknown fields are skipped; malformed input is rejected.
pub(super) struct Message<'a> {
    fields: Vec<Field<'a>>,
}

impl<'a> Message<'a> {
    pub(super) fn parse(bytes: &'a [u8]) -> Option<Self> {
        let mut fields = Vec::new();
        let mut position = 0;
        while position < bytes.len() {
            let (field, end) = parse_field(bytes, position)?;
            fields.push(field);
            position = end;
        }
        Some(Message { fields })
    }

    pub(super) fn last(&self, number: u64, wire: u8) -> Option<&Field<'a>> {
        self.fields
            .iter()
            .rev()
            .find(|field| field.number == number && field.wire == wire)
    }

    pub(super) fn uint(&self, number: u64) -> u64 {
        self.last(number, 0).map(|field| field.varint).unwrap_or(0)
    }

    pub(super) fn int(&self, number: u64) -> i64 {
        self.uint(number) as i64
    }

    pub(super) fn string(&self, number: u64) -> String {
        self.last(number, 2)
            .map(|field| String::from_utf8_lossy(field.payload).into_owned())
            .unwrap_or_default()
    }

    pub(super) fn message(&self, number: u64) -> Option<Message<'a>> {
        Message::parse(self.last(number, 2)?.payload)
    }

    pub(super) fn repeated_uint(&self, number: u64) -> Option<Vec<u64>> {
        let mut values = Vec::new();
        for field in self.fields.iter().filter(|field| field.number == number) {
            match field.wire {
                0 => values.push(field.varint),
                2 => {
                    let mut position = 0;
                    while position < field.payload.len() {
                        let (value, end) = decode_varint(field.payload, position)?;
                        values.push(value);
                        position = end;
                    }
                }
                _ => {}
            }
        }
        Some(values)
    }

    /// The last `google.protobuf.Timestamp` of `number` in milliseconds. Nil when absent, when
    /// seconds are not positive, or when the result does not fit in 64 bits.
    pub(super) fn timestamp_ms(&self, number: u64) -> Option<i64> {
        let stamp = self.message(number)?;
        let seconds = stamp.int(1);
        let nanos = stamp.int(2);
        if seconds <= 0 {
            return None;
        }
        let whole = seconds.checked_mul(1000)?;
        let millis = if (0..=999_999_999).contains(&nanos) {
            nanos / 1_000_000
        } else {
            0
        };
        whole.checked_add(millis)
    }
}

fn parse_field<'a>(bytes: &'a [u8], position: usize) -> Option<(Field<'a>, usize)> {
    let (key, mut next) = decode_varint(bytes, position)?;
    let number = key >> 3;
    if number == 0 {
        return None;
    }
    let wire = (key & 7) as u8;
    let mut varint = 0;
    let mut payload = &bytes[next..next];
    match wire {
        0 => {
            let (value, end) = decode_varint(bytes, next)?;
            varint = value;
            next = end;
        }
        2 => {
            let (len, start) = decode_varint(bytes, next)?;
            let len = usize::try_from(len).ok()?;
            let end = start.checked_add(len)?;
            if end > bytes.len() {
                return None;
            }
            payload = &bytes[start..end];
            next = end;
        }
        1 | 5 => {
            let width = if wire == 1 { 8 } else { 4 };
            next = next.checked_add(width)?;
            if next > bytes.len() {
                return None;
            }
        }
        _ => return None,
    }
    Some((
        Field {
            number,
            wire,
            varint,
            payload,
        },
        next,
    ))
}
