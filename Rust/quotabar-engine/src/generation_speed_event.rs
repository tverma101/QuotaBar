//! Transcript envelopes borrow content and decode only the fields needed for timing.

use serde::Deserialize;
use serde_json::value::RawValue;
use std::borrow::Cow;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Event<'a> {
    #[serde(rename = "type")]
    pub(super) kind: Option<&'a str>,
    pub(super) timestamp: Option<&'a str>,
    pub(super) subtype: Option<&'a str>,
    pub(super) request_id: Option<&'a str>,
    #[serde(rename = "isApiErrorMessage")]
    pub(super) is_api_error: Option<bool>,
    #[serde(borrow)]
    pub(super) message: Option<&'a RawValue>,
    #[serde(borrow)]
    pub(super) payload: Option<&'a RawValue>,
}

#[derive(Deserialize)]
pub(super) struct ClaudeMessage<'a> {
    #[serde(borrow)]
    pub(super) model: Option<Cow<'a, str>>,
    pub(super) stop_reason: Option<&'a str>,
    pub(super) usage: Option<Usage>,
}

#[derive(Deserialize)]
pub(super) struct CodexPayload<'a> {
    #[serde(rename = "type")]
    pub(super) kind: Option<&'a str>,
    pub(super) role: Option<&'a str>,
    pub(super) id: Option<&'a str>,
    pub(super) turn_id: Option<&'a str>,
    pub(super) thread_id: Option<&'a str>,
    pub(super) response_id: Option<&'a str>,
    #[serde(borrow)]
    pub(super) model: Option<Cow<'a, str>>,
    pub(super) started_at_ms: Option<i64>,
    pub(super) completed_at_ms: Option<i64>,
    #[serde(borrow)]
    pub(super) item: Option<Item<'a>>,
    pub(super) usage: Option<Usage>,
}

#[derive(Deserialize)]
pub(super) struct Item<'a> {
    #[serde(rename = "type")]
    pub(super) kind: Option<&'a str>,
    pub(super) id: Option<&'a str>,
}

#[derive(Deserialize)]
pub(super) struct Usage {
    pub(super) output_tokens: Option<i64>,
    pub(super) input_tokens: Option<i64>,
    pub(super) cache_creation_input_tokens: Option<i64>,
    pub(super) cache_read_input_tokens: Option<i64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct PiMessage<'a> {
    pub(super) role: Option<&'a str>,
    #[serde(borrow)]
    pub(super) model: Option<Cow<'a, str>>,
    pub(super) stop_reason: Option<&'a str>,
    pub(super) timestamp: Option<f64>,
    pub(super) duration_ms: Option<f64>,
    pub(super) response_id: Option<&'a str>,
    pub(super) usage: Option<PiUsage>,
}

#[derive(Deserialize)]
pub(super) struct PiUsage {
    pub(super) output: Option<i64>,
}
