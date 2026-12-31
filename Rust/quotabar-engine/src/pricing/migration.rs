//! One-time import of the pre-engine Windows feed caches into the shared pricing cache format.
//!
//! The Windows desktop app used `windows-*-v1.json` envelopes and a raw OpenRouter map. The shared
//! store owns the target files and `state.json`, so migration lives here next to that format.

use super::catalog::PricingCatalog;
use super::codecs;
use super::rates::ModelRates;
use super::store::{merge_migrated_source_states, SourceId};
use super::supplement::PricingSupplement;
use crate::{paths, qlog, time};
use serde::Deserialize;
use std::collections::HashMap;
use std::io::Read;
use std::path::Path;

const MAX_FEED_BYTES: u64 = 32 * 1024 * 1024;
const MAX_OPEN_ROUTER_BYTES: u64 = 16 * 1024 * 1024;

#[derive(Deserialize)]
struct LegacyCachedSource {
    retrieved_ms: i64,
    #[serde(default)]
    etag: Option<String>,
    body: serde_json::Value,
}

#[derive(Clone, Copy)]
enum LegacyFeed {
    Supplement,
    Litellm,
    ModelsDev,
}

impl LegacyFeed {
    fn legacy_name(self) -> &'static str {
        match self {
            Self::Supplement => "supplement",
            Self::Litellm => "litellm",
            Self::ModelsDev => "models-dev",
        }
    }

    fn source(self) -> SourceId {
        match self {
            Self::Supplement => SourceId::Supplement,
            Self::Litellm => SourceId::Litellm,
            Self::ModelsDev => SourceId::ModelsDev,
        }
    }
}

/// Convert pre-engine Windows feed caches into the shared compact cache format once, before the
/// engine store loads them. Existing shared cache files always win; old files are left alone.
pub fn migrate_legacy_windows_caches(cache_dir: &Path) {
    if !cache_dir.is_dir() {
        return;
    }
    let mut migrated = Vec::new();
    for feed in [
        LegacyFeed::Supplement,
        LegacyFeed::Litellm,
        LegacyFeed::ModelsDev,
    ] {
        let legacy_path = cache_dir.join(format!("windows-{}-v1.json", feed.legacy_name()));
        let target = cache_dir.join(format!("{}.json", feed.source().raw()));
        if target.exists() {
            continue;
        }
        let raw = match read_limited(&legacy_path, MAX_FEED_BYTES) {
            Ok(Some(raw)) => raw,
            Ok(None) => continue,
            Err(error) => {
                qlog!(
                    Warn,
                    "pricing",
                    "Ignoring unreadable legacy {} price cache: {error}",
                    feed.source().raw()
                );
                continue;
            }
        };
        let envelope: LegacyCachedSource = match serde_json::from_slice(&raw) {
            Ok(envelope) => envelope,
            Err(error) => {
                qlog!(
                    Warn,
                    "pricing",
                    "Ignoring invalid legacy {} price cache: {error}",
                    feed.source().raw()
                );
                continue;
            }
        };
        let body = match serde_json::to_vec(&envelope.body) {
            Ok(body) => body,
            Err(error) => {
                qlog!(
                    Warn,
                    "pricing",
                    "Ignoring legacy {} price cache body: {error}",
                    feed.source().raw()
                );
                continue;
            }
        };
        let retrieved_at = envelope.retrieved_ms as f64 / 1000.0;
        let data = match feed {
            LegacyFeed::Supplement => {
                if let Err(error) = PricingSupplement::decode(&body) {
                    qlog!(
                        Warn,
                        "pricing",
                        "Ignoring invalid legacy supplement price cache: {error}"
                    );
                    continue;
                }
                body
            }
            LegacyFeed::Litellm => match codecs::catalog_from_litellm(&body) {
                Ok(mut catalog) => {
                    catalog.retrieved_at = Some(time::format_iso8601(retrieved_at));
                    codecs::compact_data(&catalog)
                }
                Err(error) => {
                    qlog!(
                        Warn,
                        "pricing",
                        "Ignoring invalid legacy LiteLLM price cache: {error}"
                    );
                    continue;
                }
            },
            LegacyFeed::ModelsDev => match codecs::catalog_from_models_dev(&body) {
                Ok(mut catalog) => {
                    catalog.retrieved_at = Some(time::format_iso8601(retrieved_at));
                    codecs::compact_data(&catalog)
                }
                Err(error) => {
                    qlog!(
                        Warn,
                        "pricing",
                        "Ignoring invalid legacy models.dev price cache: {error}"
                    );
                    continue;
                }
            },
        };
        if let Err(error) = paths::write_atomic(&target, &data) {
            qlog!(
                Warn,
                "pricing",
                "Could not migrate legacy {} price cache: {error}",
                feed.source().raw()
            );
            continue;
        }
        migrated.push((feed.source(), envelope.etag, retrieved_at));
    }

    let legacy_open_router = cache_dir.join("windows-openrouter-v1.json");
    let open_router = cache_dir.join("openrouter.json");
    if !open_router.exists() {
        match read_limited(&legacy_open_router, MAX_OPEN_ROUTER_BYTES) {
            Ok(Some(raw)) => match serde_json::from_slice::<HashMap<String, ModelRates>>(&raw) {
                Ok(entries) => {
                    let catalog = PricingCatalog::from_entries(entries);
                    if let Err(error) =
                        paths::write_atomic(&open_router, &codecs::compact_data(&catalog))
                    {
                        qlog!(
                            Warn,
                            "pricing",
                            "Could not migrate legacy OpenRouter price cache: {error}"
                        );
                    }
                }
                Err(error) => qlog!(
                    Warn,
                    "pricing",
                    "Ignoring invalid legacy OpenRouter price cache: {error}"
                ),
            },
            Ok(None) => {}
            Err(error) => qlog!(
                Warn,
                "pricing",
                "Ignoring unreadable legacy OpenRouter price cache: {error}"
            ),
        }
    }

    merge_migrated_source_states(cache_dir, &migrated);
}

fn read_limited(path: &Path, limit: u64) -> std::io::Result<Option<Vec<u8>>> {
    let file = match std::fs::File::open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error),
    };
    let mut bytes = Vec::new();
    file.take(limit + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > limit {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "legacy cache exceeds size limit",
        ));
    }
    Ok(Some(bytes))
}
