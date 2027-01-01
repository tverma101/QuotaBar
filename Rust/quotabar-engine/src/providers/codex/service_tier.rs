//! Codex service-tier updates and multipliers shared by macOS and Windows.

use serde_json::{Map, Value};
use std::sync::Arc;

/// A present tier update. Invalid values clear the old tier and withhold estimated cost.
pub struct ServiceTierUpdate {
    pub tier: Option<Arc<str>>,
    pub is_valid: bool,
}

const KNOWN_TIERS: [&str; 8] = [
    "auto",
    "default",
    "standard",
    "priority",
    "fast",
    "flex",
    "batch",
    "ultrafast",
];

fn parsed_service_tier(raw: &Value) -> ServiceTierUpdate {
    let Some(text) = raw.as_str() else {
        return ServiceTierUpdate {
            tier: None,
            is_valid: false,
        };
    };
    let tier = text.trim().to_lowercase();
    let is_valid = KNOWN_TIERS.contains(&tier.as_str());
    ServiceTierUpdate {
        tier: (!tier.is_empty()).then(|| Arc::from(tier)),
        is_valid,
    }
}

/// A missing key preserves the previous tier. A present invalid nested value takes precedence
/// over a top-level tier and must clear the old setting rather than reuse its price.
pub fn service_tier_update(payload: &Map<String, Value>) -> Option<ServiceTierUpdate> {
    if let Some(raw_settings) = payload.get("thread_settings") {
        let Some(settings) = raw_settings.as_object() else {
            return Some(ServiceTierUpdate {
                tier: None,
                is_valid: false,
            });
        };
        if let Some(raw_tier) = settings.get("service_tier") {
            return Some(parsed_service_tier(raw_tier));
        }
    }
    payload.get("service_tier").map(parsed_service_tier)
}

/// GPT-6.2's promotional Ultrafast price ends when March 1, 2027 starts in Pacific time.
pub(super) const GPT62_ULTRAFAST_PROMOTION_END: f64 = 1_803_888_000.0;

/// OpenAI publishes service-tier multipliers for the models that offer Ultrafast
/// (https://developers.openai.com/api/docs/pricing). Other models and tiers have no override here;
/// callers must withhold cost for invalid settings before reaching this pricing helper.
pub fn codex_service_tier_multiplier(
    model: &str,
    service_tier: Option<&str>,
    timestamp: f64,
) -> Option<f64> {
    let base = dated_base_model(model);
    let slug = base
        .split('/')
        .filter(|s| !s.is_empty())
        .next_back()
        .unwrap_or(&base);
    let ultrafast = match slug {
        "gpt-6.1-sol" | "gpt-6-astra" => 6.0,
        "gpt-6.2-sol" | "gpt-6.2-astra" if timestamp < GPT62_ULTRAFAST_PROMOTION_END => 3.0,
        "gpt-6.2-sol" | "gpt-6.2-astra" => 6.0,
        _ => return None,
    };
    match service_tier?.to_lowercase().as_str() {
        "fast" | "priority" => Some(2.0),
        "flex" | "batch" => Some(0.5),
        "ultrafast" => Some(ultrafast),
        _ => None,
    }
}

pub(super) fn dated_base_model(model: &str) -> String {
    strip_dated_suffix(model, true)
        .or_else(|| strip_dated_suffix(model, false))
        .unwrap_or_else(|| model.to_string())
}

fn strip_dated_suffix(model: &str, separated: bool) -> Option<String> {
    let bytes = model.as_bytes();
    let suffix_len = if separated { 11 } else { 9 };
    if bytes.len() < suffix_len {
        return None;
    }
    let start = bytes.len() - suffix_len;
    if bytes[start] != b'-' {
        return None;
    }
    if separated {
        for offset in 1..=10 {
            if offset == 5 || offset == 8 {
                if bytes[start + offset] != b'-' {
                    return None;
                }
            } else if !bytes[start + offset].is_ascii_digit() {
                return None;
            }
        }
    } else if !(1..=8).all(|offset| bytes[start + offset].is_ascii_digit()) {
        return None;
    }
    Some(model[..start].to_string())
}
