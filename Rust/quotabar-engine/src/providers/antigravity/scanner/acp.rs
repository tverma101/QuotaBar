use super::super::proto::{self, GenerationEvent, StepIdentity};
use std::collections::{btree_map::Entry, BTreeMap};

const MAX_INDEX_BYTES: usize = 8 * 1024 * 1024;

#[derive(Default)]
pub(super) struct AcpSteps {
    by_bot: BTreeMap<String, Option<(StepIdentity, GenerationEvent)>>,
    bytes: usize,
}

impl AcpSteps {
    pub fn record(
        &mut self,
        identity: &StepIdentity,
        timestamp: i64,
        blob: &[u8],
    ) -> rusqlite::Result<()> {
        let (Some(bot_id), Some(uuid)) = (identity.bot_id.as_ref(), identity.uuid.as_ref()) else {
            return Ok(());
        };
        let Some(event) = proto::primary_acp_step_event(blob, timestamp) else {
            return Ok(());
        };
        match self.by_bot.entry(bot_id.clone()) {
            Entry::Vacant(slot) => {
                let size = 256usize
                    .saturating_add(bot_id.len().saturating_mul(2))
                    .saturating_add(uuid.len())
                    .saturating_add(event.model.len());
                if size > MAX_INDEX_BYTES - self.bytes {
                    return Err(rusqlite::Error::SqliteFailure(
                        rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_TOOBIG),
                        Some("Antigravity ACP usage index exceeded its memory budget".into()),
                    ));
                }
                self.bytes += size;
                slot.insert(Some((
                    StepIdentity {
                        uuid: Some(uuid.clone()),
                        bot_id: Some(bot_id.clone()),
                    },
                    event,
                )));
            }
            Entry::Occupied(mut slot) => {
                if let Some((previous_id, previous)) = slot.get_mut() {
                    if previous_id != identity
                        || previous.model != event.model
                        || previous.input_tokens != event.input_tokens
                        || previous.output_tokens != event.output_tokens
                        || previous.cache_read_tokens != event.cache_read_tokens
                    {
                        *slot.get_mut() = None;
                    } else {
                        previous.timestamp_seconds = previous.timestamp_seconds.min(timestamp);
                    }
                }
            }
        }
        Ok(())
    }

    pub fn remove_generation(&mut self, bot_id: &str) {
        self.by_bot.remove(bot_id);
    }

    pub fn into_events(self) -> impl Iterator<Item = GenerationEvent> {
        self.by_bot.into_values().flatten().map(|(_, event)| event)
    }
}
