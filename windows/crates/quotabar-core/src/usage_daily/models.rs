use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Only retain the fields the desktop uses, never a plugin's raw receipt.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DailyModel {
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    pub total_tokens: i64,
    pub cost_usd: Option<f64>,
    pub cost_incomplete: bool,
}

pub(super) fn validated(raw: &Value, total: Option<i64>) -> Vec<DailyModel> {
    use quotabar_engine::accounting::{ModelBreakdownError, validate_model_breakdown};
    match validate_model_breakdown(raw, total) {
        Ok(models) => models
            .into_iter()
            .map(|model| DailyModel {
                name: model.name,
                display_name: model.display_name,
                total_tokens: model.total_tokens,
                cost_usd: model.cost_usd,
                cost_incomplete: model.cost_incomplete,
            })
            .collect(),
        Err(error) => {
            match error {
                ModelBreakdownError::InvalidTokenCount => {
                    log::warn!("Ignoring a model breakdown with an invalid token count");
                }
                ModelBreakdownError::InconsistentTotal => {
                    log::warn!("Ignoring a model breakdown inconsistent with the daily count");
                }
            }
            Vec::new()
        }
    }
}

pub(super) fn decode(json: Option<&str>) -> Vec<DailyModel> {
    let Some(json) = json else { return Vec::new() };
    serde_json::from_str(json).unwrap_or_else(|error| {
        log::warn!("Couldn't read saved model details, keeping the daily total: {error}");
        Vec::new()
    })
}
