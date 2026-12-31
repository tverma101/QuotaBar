use super::catalog::{canonical_json_bytes, sha256_hex};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

pub const ENVELOPE_KIND: &str = "quotabar.customization.envelope";
pub const ENVELOPE_SCHEMA_VERSION: u32 = 1;
pub const MAX_BACKUP_SNAPSHOTS: usize = 3;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct CustomizationEnvelope {
    pub schema_version: u32,
    pub kind: String,
    pub app_version: String,
    pub updated_at: String,
    pub payload: Value,
    pub checksum_sha256: String,
    #[serde(default)]
    pub metadata: Value,
    #[serde(flatten)]
    pub unknown_fields: Map<String, Value>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum BackupReason {
    PreReset,
    PreMigration,
    PreImport,
    PreUpgrade,
    PreSave,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct BackupSnapshot {
    pub reason: BackupReason,
    pub created_at: String,
    pub envelope: CustomizationEnvelope,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
#[serde(rename_all = "camelCase")]
pub struct CustomizationBackupRing {
    #[serde(default)]
    pub current: Option<CustomizationEnvelope>,
    #[serde(default)]
    pub snapshots: Vec<BackupSnapshot>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum EnvelopeErrorCode {
    Malformed,
    InvalidKind,
    UnknownFutureSchema,
    IntegrityMismatch,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct EnvelopeError {
    pub code: EnvelopeErrorCode,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct EnvelopeDecodeResult {
    pub valid: bool,
    pub schema_version: Option<u32>,
    pub payload: Option<Value>,
    pub envelope: Option<CustomizationEnvelope>,
    #[serde(default)]
    pub unknown_fields: Map<String, Value>,
    pub error: Option<EnvelopeError>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct EnvelopeEncodeRequest {
    pub payload: Value,
    pub app_version: String,
    pub updated_at: String,
    #[serde(default)]
    pub metadata: Value,
}

pub fn encode_envelope(req: &EnvelopeEncodeRequest) -> CustomizationEnvelope {
    let checksum_sha256 = compute_payload_checksum(&req.payload);
    CustomizationEnvelope {
        schema_version: ENVELOPE_SCHEMA_VERSION,
        kind: ENVELOPE_KIND.to_string(),
        app_version: req.app_version.clone(),
        updated_at: req.updated_at.clone(),
        payload: req.payload.clone(),
        checksum_sha256,
        metadata: if req.metadata.is_null() {
            Value::Object(Map::new())
        } else {
            req.metadata.clone()
        },
        unknown_fields: Map::new(),
    }
}

pub fn decode_envelope(raw: &str) -> EnvelopeDecodeResult {
    let parsed: Value = match serde_json::from_str(raw) {
        Ok(value) => value,
        Err(error) => {
            return invalid(
                EnvelopeErrorCode::Malformed,
                format!("Envelope is not valid JSON: {error}"),
            );
        }
    };
    let Some(obj) = parsed.as_object() else {
        return invalid(
            EnvelopeErrorCode::Malformed,
            "Envelope root must be a JSON object.".to_string(),
        );
    };
    // Check future schemaVersion before `kind` so a newer format that also renames `kind`
    // still classifies cleanly as UnknownFutureSchema instead of InvalidKind.
    if let Some(schema_version) = obj.get("schemaVersion").and_then(Value::as_u64) {
        if schema_version > u64::from(ENVELOPE_SCHEMA_VERSION) {
            return EnvelopeDecodeResult {
                valid: false,
                schema_version: u32::try_from(schema_version).ok(),
                payload: None,
                envelope: None,
                unknown_fields: Map::new(),
                error: Some(EnvelopeError {
                    code: EnvelopeErrorCode::UnknownFutureSchema,
                    message: format!(
                        "Envelope schemaVersion {schema_version} is newer than supported version {ENVELOPE_SCHEMA_VERSION}."
                    ),
                }),
            };
        }
    }
    let kind = obj.get("kind").and_then(Value::as_str);
    if kind != Some(ENVELOPE_KIND) {
        return invalid(
            EnvelopeErrorCode::InvalidKind,
            format!("Unsupported envelope kind: {}", kind.unwrap_or("<missing>")),
        );
    }
    if obj.get("schemaVersion").and_then(Value::as_u64).is_none() {
        return invalid(
            EnvelopeErrorCode::Malformed,
            "Envelope schemaVersion is missing or invalid.".to_string(),
        );
    }

    let envelope: CustomizationEnvelope = match serde_json::from_value(parsed) {
        Ok(env) => env,
        Err(error) => {
            return invalid(
                EnvelopeErrorCode::Malformed,
                format!("Envelope failed to decode: {error}"),
            );
        }
    };

    let expected = compute_payload_checksum(&envelope.payload);
    if envelope.checksum_sha256 != expected {
        return EnvelopeDecodeResult {
            valid: false,
            schema_version: Some(envelope.schema_version),
            payload: None,
            envelope: None,
            unknown_fields: envelope.unknown_fields,
            error: Some(EnvelopeError {
                code: EnvelopeErrorCode::IntegrityMismatch,
                message: "Envelope checksum mismatch: payload was corrupted or altered."
                    .to_string(),
            }),
        };
    }

    let unknown_fields = envelope.unknown_fields.clone();
    let payload = envelope.payload.clone();
    let version = envelope.schema_version;
    EnvelopeDecodeResult {
        valid: true,
        schema_version: Some(version),
        payload: Some(payload),
        envelope: Some(envelope),
        unknown_fields,
        error: None,
    }
}

impl CustomizationBackupRing {
    pub fn push_snapshot(
        &mut self,
        reason: BackupReason,
        created_at: String,
        envelope: CustomizationEnvelope,
    ) {
        self.snapshots.push(BackupSnapshot {
            reason,
            created_at,
            envelope,
        });
        if self.snapshots.len() > MAX_BACKUP_SNAPSHOTS {
            let excess = self.snapshots.len() - MAX_BACKUP_SNAPSHOTS;
            self.snapshots.drain(0..excess);
        }
    }

    /// Return the newest valid snapshot (checking checksum integrity) without mutating the ring.
    pub fn latest_valid_snapshot(&self) -> Option<&BackupSnapshot> {
        self.snapshots.iter().rev().find(|snap| {
            snap.envelope.kind == ENVELOPE_KIND
                && snap.envelope.schema_version <= ENVELOPE_SCHEMA_VERSION
                && compute_payload_checksum(&snap.envelope.payload) == snap.envelope.checksum_sha256
        })
    }
}

/// Schema-aware validation for persisted settings JSON files (used by Windows `settings_persistence`
/// and macOS diagnostic validation). Rejects non-objects, empty `{}` files (truncated/wiped),
/// wrong-typed core keys (`plugins`, `modernLayout`), or corrupted customization envelopes.
pub fn validate_settings_json_bytes(bytes: &[u8]) -> Result<(), String> {
    let text = std::str::from_utf8(bytes).map_err(|e| format!("Invalid UTF-8: {e}"))?;
    let parsed: Value =
        serde_json::from_str(text).map_err(|e| format!("Malformed settings JSON: {e}"))?;
    let Some(obj) = parsed.as_object() else {
        return Err("Settings root must be a JSON object.".to_string());
    };
    if obj.is_empty() {
        return Err("Settings object is empty.".to_string());
    }
    if obj.get("kind").and_then(Value::as_str) == Some(ENVELOPE_KIND) {
        let decoded = decode_envelope(text);
        if !decoded.valid {
            return Err(decoded
                .error
                .map(|e| e.message)
                .unwrap_or_else(|| "Invalid customization envelope.".to_string()));
        }
        return Ok(());
    }
    if let Some(plugins) = obj.get("plugins") {
        let Some(plugins_obj) = plugins.as_object() else {
            return Err("settings.plugins must be a JSON object.".to_string());
        };
        if let Some(order) = plugins_obj.get("order") {
            if !order.is_array()
                || !order
                    .as_array()
                    .is_some_and(|arr| arr.iter().all(Value::is_string))
            {
                return Err("settings.plugins.order must be a string array.".to_string());
            }
        }
        if let Some(disabled) = plugins_obj.get("disabled") {
            if !disabled.is_array()
                || !disabled
                    .as_array()
                    .is_some_and(|arr| arr.iter().all(Value::is_string))
            {
                return Err("settings.plugins.disabled must be a string array.".to_string());
            }
        }
    }
    if let Some(modern_layout) = obj.get("modernLayout") {
        if !modern_layout.is_object() {
            return Err("settings.modernLayout must be a JSON object.".to_string());
        }
    }
    Ok(())
}

pub fn compute_payload_checksum(payload: &Value) -> String {
    sha256_hex(&canonical_json_bytes(payload))
}

fn invalid(code: EnvelopeErrorCode, message: String) -> EnvelopeDecodeResult {
    EnvelopeDecodeResult {
        valid: false,
        schema_version: None,
        payload: None,
        envelope: None,
        unknown_fields: Map::new(),
        error: Some(EnvelopeError { code, message }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn envelope_round_trip_detects_tampering_and_future_schema() {
        let env = encode_envelope(&EnvelopeEncodeRequest {
            payload: json!({"b": 2, "a": [1, 3]}),
            app_version: "0.7.0".into(),
            updated_at: "2026-01-01T00:00:00Z".into(),
            metadata: json!({"platform": "macos"}),
        });
        let raw = serde_json::to_string(&env).unwrap();
        let decoded = decode_envelope(&raw);
        assert!(decoded.valid);
        assert_eq!(decoded.payload, Some(json!({"b": 2, "a": [1, 3]})));

        // Corrupt payload breaks checksum.
        let mut tampered = env.clone();
        tampered.payload = json!({"b": 999, "a": [1, 3]});
        let bad = decode_envelope(&serde_json::to_string(&tampered).unwrap());
        assert!(!bad.valid);
        assert_eq!(
            bad.error.unwrap().code,
            EnvelopeErrorCode::IntegrityMismatch
        );

        // Future schema rejected loudly (even when `kind` also changes in a future format).
        let mut future = serde_json::to_value(&env).unwrap();
        future["schemaVersion"] = json!(99);
        let rejected = decode_envelope(&serde_json::to_string(&future).unwrap());
        assert!(!rejected.valid);
        assert_eq!(
            rejected.error.unwrap().code,
            EnvelopeErrorCode::UnknownFutureSchema
        );

        future["kind"] = json!("quotabar.customization.envelope.v2");
        let rejected_renamed = decode_envelope(&serde_json::to_string(&future).unwrap());
        assert!(!rejected_renamed.valid);
        assert_eq!(
            rejected_renamed.error.unwrap().code,
            EnvelopeErrorCode::UnknownFutureSchema
        );
    }

    #[test]
    fn backup_ring_is_bounded_and_returns_newest_valid_snapshot() {
        let mut ring = CustomizationBackupRing::default();
        for i in 1..=5 {
            let env = encode_envelope(&EnvelopeEncodeRequest {
                payload: json!({"step": i}),
                app_version: "0.7.0".into(),
                updated_at: format!("2026-01-0{i}T00:00:00Z"),
                metadata: json!({}),
            });
            ring.push_snapshot(
                BackupReason::PreReset,
                format!("2026-01-0{i}T00:00:00Z"),
                env,
            );
        }
        assert_eq!(ring.snapshots.len(), MAX_BACKUP_SNAPSHOTS);
        assert_eq!(
            ring.latest_valid_snapshot().unwrap().envelope.payload,
            json!({"step": 5})
        );
    }

    #[test]
    fn validate_settings_rejects_empty_object_and_wrong_typed_plugins() {
        assert!(validate_settings_json_bytes(b"{}").is_err());
        assert!(validate_settings_json_bytes(br#"{"plugins":"broken"}"#).is_err());
        assert!(validate_settings_json_bytes(br#"{"plugins":{"order":[1,2]}}"#).is_err());
        assert!(validate_settings_json_bytes(br#"{"plugins":{"order":["claude"]}}"#).is_ok());
    }
}
