//! Replay deduplication (Swift `ClaudeEntryDeduplication`, `dedup`, `shouldReplace`).

use super::entry::ClaudeEntry;
use std::borrow::Borrow;
use std::collections::HashMap;
use std::sync::Arc;

#[derive(Clone, PartialEq, Eq, Hash)]
struct ExactKey {
    message_id: Arc<str>,
    request_id: Option<Arc<str>>,
}

/// Most message IDs have one entry. Allocate a list only when distinct requests share an ID.
enum MessageIndices {
    One(usize),
    Multiple(Vec<usize>),
}

impl MessageIndices {
    fn as_slice(&self) -> &[usize] {
        match self {
            Self::One(index) => std::slice::from_ref(index),
            Self::Multiple(indices) => indices,
        }
    }

    fn push(&mut self, index: usize) {
        match self {
            Self::One(first) => *self = Self::Multiple(vec![*first, index]),
            Self::Multiple(indices) => indices.push(index),
        }
    }
}

/// Drops replayed usage lines, keeping ccusage's preferences. Entries are keyed by
/// `(message.id, requestId)`; a second index on `message.id` alone catches sidechain logs that replay
/// a parent message under a new request id. On a collision the existing entry is replaced only when
/// the candidate wins [`should_replace`]. Entries without a message id are always kept.
pub type ClaudeEntryDeduplication = Deduplication<ClaudeEntry>;

pub struct Deduplication<T> {
    entries: Vec<T>,
    exact_index: HashMap<ExactKey, usize>,
    message_index: HashMap<Arc<str>, MessageIndices>,
}

impl<T> Default for Deduplication<T> {
    fn default() -> Self {
        Self {
            entries: Vec::new(),
            exact_index: HashMap::new(),
            message_index: HashMap::new(),
        }
    }
}

impl<T: Borrow<ClaudeEntry>> Deduplication<T> {
    pub fn entries(&self) -> &[T] {
        &self.entries
    }

    pub fn into_entries(self) -> Vec<T> {
        self.entries
    }

    pub fn append(&mut self, entry: T) {
        let candidate = entry.borrow();
        let Some(message_id) = candidate.message_id.as_ref() else {
            self.entries.push(entry);
            return;
        };
        let key = ExactKey {
            message_id: message_id.clone(),
            request_id: candidate.request_id.clone(),
        };
        let collision = self.exact_index.get(&key).copied().or_else(|| {
            self.message_index
                .get(message_id)?
                .as_slice()
                .iter()
                .copied()
                .find(|&index| candidate.is_sidechain || self.entries[index].borrow().is_sidechain)
        });
        if let Some(index) = collision {
            let old = self.entries[index].borrow();
            if should_replace(candidate, old) {
                if let Some(old_id) = &old.message_id {
                    self.exact_index.remove(&ExactKey {
                        message_id: old_id.clone(),
                        request_id: old.request_id.clone(),
                    });
                }
                self.entries[index] = entry;
                self.exact_index.insert(key, index);
            }
            return;
        }
        let index = self.entries.len();
        self.message_index
            .entry(message_id.clone())
            .and_modify(|indices| indices.push(index))
            .or_insert(MessageIndices::One(index));
        self.entries.push(entry);
        self.exact_index.insert(key, index);
    }
}

pub fn dedup(entries: impl IntoIterator<Item = ClaudeEntry>) -> Vec<ClaudeEntry> {
    let mut deduplication = ClaudeEntryDeduplication::default();
    for entry in entries {
        deduplication.append(entry);
    }
    deduplication.into_entries()
}

/// Preference order on a duplicate: the non-sidechain (parent) entry, then the larger token total,
/// then the entry that carries a `speed` field (richer log shape).
pub fn should_replace(candidate: &ClaudeEntry, existing: &ClaudeEntry) -> bool {
    if candidate.is_sidechain != existing.is_sidechain {
        return existing.is_sidechain;
    }
    let (candidate_total, existing_total) = (
        candidate.tokens.total_tokens(),
        existing.tokens.total_tokens(),
    );
    if candidate_total != existing_total {
        return candidate_total > existing_total;
    }
    candidate.has_speed && !existing.has_speed
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pricing::TokenBreakdown;

    fn entry(request: &str, input: i64, is_sidechain: bool) -> ClaudeEntry {
        ClaudeEntry {
            timestamp: 1.0,
            tokens: TokenBreakdown {
                input,
                ..Default::default()
            },
            message_id: Some("message".into()),
            request_id: Some(request.into()),
            is_sidechain,
            has_speed: false,
            cost_usd: None,
            model: Some("claude-sonnet-4".into()),
        }
    }

    #[test]
    fn borrowed_dedup_keeps_request_order_and_removes_superseded_keys() {
        let source = [
            entry("sidechain", 100, true),
            entry("parent", 10, false),
            entry("separate", 20, false),
            entry("separate", 200, true),
            entry("separate", 30, false),
            entry("sidechain", 40, false),
        ];
        let mut borrowed = Deduplication::default();
        for row in &source {
            borrowed.append(row);
        }

        let expected = [&source[1], &source[4], &source[5]];
        assert_eq!(borrowed.entries().len(), expected.len());
        for (&winner, expected) in borrowed.entries().iter().zip(expected) {
            assert!(std::ptr::eq(winner, expected));
        }
        assert_eq!(
            dedup(source.iter().cloned()),
            expected.into_iter().cloned().collect::<Vec<_>>()
        );
    }
}
