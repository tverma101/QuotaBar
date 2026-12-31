//! Cross-platform deterministic customization engine shared by macOS (`CQuotabarCore` JSON-RPC)
//! and Windows (`quotabar-core` / Tauri commands).
//!
//! All operations here are pure and side-effect-free: no filesystem, network, clock, or OS calls.

pub mod catalog;
pub mod envelope;
pub mod fixtures;
pub mod merge;
pub mod migrate;
pub mod model;
pub mod portable;
pub mod reconcile;

use serde::Deserialize;
use serde_json::Value;

pub use catalog::{catalog, catalog_reply, CustomizationCatalog};
pub use envelope::{
    decode_envelope, encode_envelope, validate_settings_json_bytes, BackupReason, BackupSnapshot,
    CustomizationBackupRing, CustomizationEnvelope, EnvelopeDecodeResult, EnvelopeEncodeRequest,
};
pub use merge::{merge_preserved_ids, normalize_metric_ids, reorder_subset_preserving_rest};
pub use migrate::{
    migrate_identities, IdentityMigrationRequest, IdentityMigrationResult, IdentityTransition,
    TransitionKind,
};
pub use model::{
    ActiveCatalog, ActiveMetric, ActiveProvider, CustomizationState, DerivedProjection,
    MetricSeparator, PersistFlags, Platform, PreservedState, ReconcileDiagnostic, ReconcilePolicy,
    ReconcileResult, SeededMarkers,
};
pub use portable::{
    export_portable, parse_portable, preview_portable, PortableDocument, PortableExportRequest,
    PortableMetric, PortablePreview, PortablePreviewRequest, PortableProvider,
};
pub use reconcile::{reconcile, trim_pins_to_cap};

/// Dispatch synchronous `customization*` JSON-RPC methods from `Engine::dispatch`.
/// Returns `None` if `method` is not a customization method.
pub fn dispatch(method: &str, params: Value) -> Option<Result<Value, String>> {
    match method {
        "customizationCatalog" => Some(to_value(catalog_reply())),
        "customizationReconcile" => Some(handle_reconcile(params)),
        "customizationMergePreservedIDs" => Some(handle_merge(params)),
        "customizationReorderSubset" => Some(handle_reorder_subset(params)),
        "customizationMigrateIdentities" => Some(handle_migrate(params)),
        "customizationEnvelopeEncode" => Some(handle_envelope_encode(params)),
        "customizationEnvelopeDecode" => Some(handle_envelope_decode(params)),
        "customizationPortableParse" => Some(handle_portable_parse(params)),
        "customizationPortableExport" => Some(handle_portable_export(params)),
        "customizationPortablePreview" => Some(handle_portable_preview(params)),
        _ => None,
    }
}

fn to_value<T: serde::Serialize>(value: T) -> Result<Value, String> {
    serde_json::to_value(value).map_err(|e| e.to_string())
}

fn from_params<T: for<'de> Deserialize<'de>>(params: Value) -> Result<T, String> {
    serde_json::from_value(params).map_err(|e| format!("invalid params: {e}"))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReconcileParams {
    state: CustomizationState,
    active_catalog: ActiveCatalog,
    #[serde(default)]
    policy: ReconcilePolicy,
}

fn handle_reconcile(params: Value) -> Result<Value, String> {
    let p: ReconcileParams = from_params(params)?;
    to_value(reconcile(&p.state, &p.active_catalog, &p.policy))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MergeParams {
    ordered: Vec<String>,
    previous: Vec<String>,
}

fn handle_merge(params: Value) -> Result<Value, String> {
    let p: MergeParams = from_params(params)?;
    to_value(merge_preserved_ids(&p.ordered, &p.previous))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReorderSubsetParams {
    full_order: Vec<String>,
    reordered_subset: Vec<String>,
}

fn handle_reorder_subset(params: Value) -> Result<Value, String> {
    let p: ReorderSubsetParams = from_params(params)?;
    to_value(reorder_subset_preserving_rest(
        &p.full_order,
        &p.reordered_subset,
    ))
}

fn handle_migrate(params: Value) -> Result<Value, String> {
    let req: IdentityMigrationRequest = from_params(params)?;
    to_value(migrate_identities(&req))
}

fn handle_envelope_encode(params: Value) -> Result<Value, String> {
    let req: EnvelopeEncodeRequest = from_params(params)?;
    to_value(encode_envelope(&req))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DecodeParams {
    raw: String,
}

fn handle_envelope_decode(params: Value) -> Result<Value, String> {
    let p: DecodeParams = from_params(params)?;
    to_value(decode_envelope(&p.raw))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ParseParams {
    text: String,
}

fn handle_portable_parse(params: Value) -> Result<Value, String> {
    let p: ParseParams = from_params(params)?;
    to_value(parse_portable(&p.text)?)
}

fn handle_portable_export(params: Value) -> Result<Value, String> {
    let req: PortableExportRequest = from_params(params)?;
    to_value(export_portable(&req))
}

fn handle_portable_preview(params: Value) -> Result<Value, String> {
    let req: PortablePreviewRequest = from_params(params)?;
    to_value(preview_portable(&req)?)
}
