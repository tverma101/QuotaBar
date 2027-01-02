//! Windows pricing adapter over the shared `quotabar_engine::pricing` store.
//!
//! Resolution, supplement and catalogue decoding/merging, cost math, on-disk caches, refresh,
//! and OpenRouter discovery all live in the engine so Windows and macOS price identically. This
//! module only converts Windows token/date types and preserves the Windows call shape.

use crate::log_usage_types::TokenBreakdown as LogTokenBreakdown;
use chrono::{DateTime, Utc};
use quotabar_engine::pricing::{
    ModelPricing as EngineModelPricing, PricingStore, StoreConfig, TokenBreakdown,
    migrate_legacy_windows_caches,
};
use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, OnceLock};

pub use quotabar_engine::pricing::ModelRates;

static BUNDLED: OnceLock<Arc<EngineModelPricing>> = OnceLock::new();
static LIVE_STORE: OnceLock<Arc<PricingStore>> = OnceLock::new();
static OFFLINE_PRICING: OnceLock<Arc<EngineModelPricing>> = OnceLock::new();
static DEFAULT_PRICING: OnceLock<ModelPricing> = OnceLock::new();

enum Source {
    Snapshot(Arc<EngineModelPricing>),
    #[cfg(test)]
    Store(Arc<PricingStore>),
    Default,
}

/// Windows-facing pricing handle backed by shared engine snapshots.
pub struct ModelPricing {
    source: Source,
}

pub fn default_pricing() -> &'static ModelPricing {
    DEFAULT_PRICING.get_or_init(|| ModelPricing {
        source: Source::Default,
    })
}

/// Enable hourly refresh and unknown-model discovery through the shared engine store.
pub fn enable_live_pricing(directory: &Path) {
    let cache_dir = directory.join("pricing");
    migrate_legacy_windows_caches(&cache_dir);
    let store = LIVE_STORE.get_or_init(|| {
        PricingStore::new(StoreConfig {
            cache_dir: Some(cache_dir.clone()),
            ..StoreConfig::default()
        })
    });
    let _ = store.current(false);
}

impl ModelPricing {
    /// An isolated snapshot loaded only from the bundled supplement and compact catalogues.
    pub fn from_bundled() -> Self {
        let snapshot = BUNDLED
            .get_or_init(|| Arc::new(EngineModelPricing::from_bundled()))
            .clone();
        Self {
            source: Source::Snapshot(snapshot),
        }
    }

    fn current_snapshot(&self) -> Arc<EngineModelPricing> {
        match &self.source {
            Source::Snapshot(snapshot) => snapshot.clone(),
            #[cfg(test)]
            Source::Store(store) => store.current(false),
            Source::Default => {
                if let Some(store) = LIVE_STORE.get() {
                    return store.current(false);
                }
                OFFLINE_PRICING
                    .get_or_init(|| {
                        let Some(directory) = crate::paths::app_data_dir() else {
                            return Arc::new(EngineModelPricing::from_bundled());
                        };
                        let cache_dir = directory.join("pricing");
                        migrate_legacy_windows_caches(&cache_dir);
                        let store = PricingStore::new(StoreConfig {
                            cache_dir: Some(cache_dir),
                            source_urls: HashMap::new(),
                            ..StoreConfig::default()
                        });
                        store.current(true)
                    })
                    .clone()
            }
        }
    }

    /// Shared catalogue snapshot for adapters that call engine scanners directly.
    pub(crate) fn engine_snapshot(&self) -> Arc<EngineModelPricing> {
        self.current_snapshot()
    }

    pub fn can_price(&self, model: &str) -> bool {
        self.resolve(model).is_some()
    }

    pub fn estimated_cost_dollars(
        &self,
        model: &str,
        tokens: &LogTokenBreakdown,
    ) -> Option<f64> {
        let tokens = pricing_tokens(tokens);
        self.current_snapshot()
            .estimated_cost_dollars(model, &tokens, None, true)
    }

    pub fn estimated_cost_dollars_at(
        &self,
        model: &str,
        tokens: &LogTokenBreakdown,
        at: DateTime<Utc>,
    ) -> Option<f64> {
        let tokens = pricing_tokens(tokens);
        self.current_snapshot().estimated_cost_dollars(
            model,
            &tokens,
            Some(at.timestamp() as f64),
            true,
        )
    }

    /// Stable fingerprint of the current catalogue snapshot, used in scan-cache keys.
    pub fn revision(&self) -> u64 {
        let snapshot = self.current_snapshot();
        let token = snapshot.aggregate_cache_token();
        u64::from_str_radix(token.get(..16).unwrap_or(token), 16).unwrap_or(0)
    }

    pub fn canonical_name(&self, model: &str) -> Option<String> {
        self.current_snapshot().canonical_name(model)
    }

    pub fn cursor_canonical_name(&self, model: &str) -> Option<String> {
        self.current_snapshot().cursor_canonical_name(model)
    }

    pub fn resolve(&self, model: &str) -> Option<Arc<ModelRates>> {
        let resolved = self.current_snapshot().resolve(model);
        self.schedule_discovery_if_live();
        resolved
    }

    /// Resolve a Cursor usage model with Cursor-scoped aliases first.
    pub fn resolve_cursor(&self, model: &str) -> Option<Arc<ModelRates>> {
        let resolved = self.current_snapshot().resolve_cursor(model);
        self.schedule_discovery_if_live();
        resolved
    }

    /// Unknown and fallback-priced names queue a catalogue recheck during resolution; start the
    /// store's bounded discovery round now instead of waiting for another adapter call.
    fn schedule_discovery_if_live(&self) {
        if matches!(self.source, Source::Default)
            && let Some(store) = LIVE_STORE.get()
        {
            store.schedule_discovery_if_queued(false);
        }
    }
}

pub(crate) fn pricing_tokens(tokens: &LogTokenBreakdown) -> TokenBreakdown {
    TokenBreakdown {
        input: i64::from(tokens.input),
        cache_write_5m: i64::from(tokens.cache_write5m),
        cache_write_1h: i64::from(tokens.cache_write1h),
        cache_read: i64::from(tokens.cache_read),
        output: i64::from(tokens.output),
        is_fast: tokens.is_fast,
    }
}

pub(crate) fn write_atomic(path: &Path, data: &[u8]) -> anyhow::Result<()> {
    quotabar_engine::paths::write_atomic(path, data).map_err(Into::into)
}

#[cfg(test)]
#[path = "pricing_tests.rs"]
mod tests;
