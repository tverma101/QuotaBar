//! Windows Z.ai plugin adapter over the shared engine ZCode scanner.
//!
//! History SQL, pricing, entitlement parsing, source signatures and the persistent scan cache all
//! live in `quotabar_engine::providers::zai::zcode`. This module only maps the engine result to the
//! JSON shape consumed by `windows/plugins/zai/plugin.js`.

use crate::model_pricing::default_pricing;
use quotabar_engine::pricing::ModelPricing as EngineModelPricing;
use quotabar_engine::providers::zai::zcode::{ZCodeUsageResult, ZCodeUsageScanner};
use serde_json::{Value, json};
use std::sync::OnceLock;

static SCANNER: OnceLock<ZCodeUsageScanner> = OnceLock::new();

pub fn scan() -> Value {
    let scanner = SCANNER.get_or_init(ZCodeUsageScanner::live);
    let pricing = default_pricing().engine_snapshot();
    scan_result(scanner, &pricing)
}

fn scan_result(scanner: &ZCodeUsageScanner, pricing: &EngineModelPricing) -> Value {
    match scanner.usage(None, pricing) {
        Ok(Some(result)) => render(result),
        Ok(None) => empty_scan(),
        Err(error) => {
            log::warn!("ZCode usage could not be scanned: {error}");
            empty_scan()
        }
    }
}

fn empty_scan() -> Value {
    json!({ "daily": [], "plan": null, "damagedRows": 0, "entitlement": null })
}

fn render(result: ZCodeUsageResult) -> Value {
    let mut daily: Vec<Value> = result
        .log_scan
        .map(|scan| {
            scan.series
                .daily
                .into_iter()
                .map(|entry| {
                    let total_cost = entry.cost_is_complete.then_some(entry.cost_usd).flatten();
                    json!({
                        "date": entry.date,
                        "totalTokens": entry.total_tokens,
                        "totalCost": total_cost,
                    })
                })
                .collect()
        })
        .unwrap_or_default();
    // The engine orders days newest-first; the plugin keeps oldest-first history rows.
    daily.sort_by(|left, right| left["date"].as_str().cmp(&right["date"].as_str()));
    json!({
        "daily": daily,
        "plan": result.plan_name,
        "damagedRows": result.damaged_rows,
        "entitlement": result.entitlement,
    })
}

#[cfg(test)]
#[path = "zcode_usage_tests.rs"]
mod tests;
