//! Model pricing for spend imputation (Swift `Sources/QuotaBar/Pricing`, see `docs/pricing.md`).
//!
//! Prices are estimates from public catalogues plus QuotaBar's curated supplement, never provider
//! billing. Resolution order and matching rules are documented in [`resolve`].

pub mod catalog;
pub mod codecs;
mod discovery;
mod migration;
pub mod rates;
pub mod resolve;
pub mod store;
pub mod supplement;

pub use catalog::{normalized_key, PricingCatalog};
pub use migration::migrate_legacy_windows_caches;
pub use rates::{ModelRates, PromptRateTier, TokenBreakdown, UtcPriceRateOverride};
pub use resolve::ModelPricing;
pub use store::{shared, shared_if_initialized, PricingStore, SourceId, StoreConfig};
pub use supplement::{AliasRule, PricingSupplement};

/// Snapshot for local-history/CLI scans that must stay offline: bundled plus already-cached
/// catalogues, with no network refresh or unknown-model discovery. The desktop app initializes
/// the shared live store instead, so its probes see refreshed catalogues.
pub fn offline() -> std::sync::Arc<ModelPricing> {
    static OFFLINE: std::sync::OnceLock<std::sync::Arc<ModelPricing>> = std::sync::OnceLock::new();
    OFFLINE
        .get_or_init(|| {
            let cache_dir = crate::paths::app_data().join("pricing");
            migration::migrate_legacy_windows_caches(&cache_dir);
            let store = PricingStore::new(StoreConfig {
                cache_dir: Some(cache_dir),
                source_urls: std::collections::HashMap::new(),
                ..StoreConfig::default()
            });
            store.cached()
        })
        .clone()
}

/// Swift `GatewaySlug.identity`: a slug carrying a routing path (`vendor/openai/model`) groups under
/// the model its suffix resolved to; bare slugs (including deliberately distinct identities such as
/// `gpt-reserve`) keep their own name.
pub fn gateway_identity(slug: &str, resolved_pricing_model: Option<&str>) -> String {
    if !slug.contains('/') {
        return slug.to_string();
    }
    resolved_pricing_model.unwrap_or(slug).to_string()
}

#[cfg(test)]
mod tests;
