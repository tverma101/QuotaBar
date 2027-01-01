use crate::plugin_engine::runtime::{MetricLine, PluginOutput};
use chrono::{DateTime, TimeDelta, Utc};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::io;
use std::path::Path;

pub const CACHE_FILE_NAME: &str = "usage-api-cache.json";
const DEFAULT_ENABLED: &[&str] = &["claude", "codex", "cursor"];
const FRESHNESS: TimeDelta = TimeDelta::minutes(5);

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CachedPluginSnapshot {
    pub provider_id: String,
    pub display_name: String,
    pub plan: Option<String>,
    #[serde(default)]
    pub warning: Option<String>,
    pub lines: Vec<MetricLine>,
    pub fetched_at: String,
}

impl CachedPluginSnapshot {
    pub fn from_output(output: PluginOutput, now: DateTime<Utc>) -> Self {
        Self {
            provider_id: output.provider_id,
            display_name: output.display_name,
            plan: output.plan,
            warning: output.warning,
            lines: output.lines,
            fetched_at: now.to_rfc3339_opts(chrono::SecondsFormat::Secs, true),
        }
    }

    pub fn expires_at(&self) -> Option<DateTime<Utc>> {
        self.fetched_at()?.checked_add_signed(FRESHNESS)
    }

    pub fn fetched_at(&self) -> Option<DateTime<Utc>> {
        DateTime::parse_from_rfc3339(&self.fetched_at)
            .ok()
            .map(|date| date.with_timezone(&Utc))
    }

    pub fn is_stale(&self, now: DateTime<Utc>) -> bool {
        self.fetched_at().is_none_or(|fetched_at| {
            fetched_at > now || now.signed_duration_since(fetched_at) >= FRESHNESS
        })
    }
}

#[derive(Debug, Serialize, Deserialize)]
pub struct UsageApiCacheFile {
    pub version: u32,
    pub snapshots: HashMap<String, CachedPluginSnapshot>,
}

pub fn read_cache(dir: &Path) -> io::Result<HashMap<String, CachedPluginSnapshot>> {
    let bytes = match std::fs::read(dir.join(CACHE_FILE_NAME)) {
        Ok(bytes) => bytes,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(HashMap::new()),
        Err(err) => return Err(err),
    };
    let file: UsageApiCacheFile = serde_json::from_slice(&bytes).map_err(io::Error::other)?;
    if file.version != 1 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "unsupported usage cache version",
        ));
    }
    Ok(file.snapshots)
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct PluginSelection {
    pub order: Vec<String>,
    pub disabled: HashSet<String>,
    pub provider_instances: BTreeMap<String, ProviderInstance>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProviderInstance {
    pub base_provider_id: String,
    pub label: String,
}

/// Last complete copy of `settings.json`, rotated atomically before each settings write.
pub const SETTINGS_BACKUP_FILE_NAME: &str = "settings.json.bak";
/// Rolling 3-slot backup ring searched newest-to-oldest when `settings.json` is missing or damaged.
pub const SETTINGS_BACKUP_RING_NAMES: &[&str] = &[
    SETTINGS_BACKUP_FILE_NAME,
    "settings.json.bak.1",
    "settings.json.bak.2",
];

/// Reads `settings.json` and validates its JSON object + customization structure using the shared
/// customization validator. If `settings.json` is damaged or missing, falls back through the
/// rolling backup ring (`settings.json.bak`, `.bak.1`, `.bak.2`). Returns `Ok(None)` only when
/// neither `settings.json` nor any valid backup exists (fresh install).
pub fn read_valid_settings_bytes(dir: &Path) -> io::Result<Option<Vec<u8>>> {
    let primary_path = dir.join("settings.json");
    let primary_err: Option<io::Error> = match std::fs::read(&primary_path) {
        Ok(bytes) => {
            if crate::customization::validate_settings_json_bytes(&bytes).is_ok() {
                return Ok(Some(bytes));
            }
            Some(io::Error::new(
                io::ErrorKind::InvalidData,
                "settings.json failed validation",
            ))
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => None,
        Err(err) => Some(err),
    };

    for backup_name in SETTINGS_BACKUP_RING_NAMES {
        if let Ok(backup) = std::fs::read(dir.join(backup_name)) {
            if crate::customization::validate_settings_json_bytes(&backup).is_ok() {
                return Ok(Some(backup));
            }
        }
    }

    match primary_err {
        Some(err) => Err(err),
        None => Ok(None),
    }
}

impl PluginSelection {
    pub fn read(dir: &Path) -> io::Result<Self> {
        #[derive(Deserialize)]
        struct Settings {
            plugins: Option<PluginSelection>,
        }
        let Some(bytes) = read_valid_settings_bytes(dir)? else {
            return Ok(Self::default());
        };
        let settings: Settings = serde_json::from_slice(&bytes).map_err(io::Error::other)?;
        Ok(settings.plugins.unwrap_or_default())
    }

    pub fn base_id<'a>(&'a self, id: &'a str) -> &'a str {
        self.provider_instances
            .get(id)
            .map_or(id, |instance| instance.base_provider_id.as_str())
    }

    pub fn matching_ids(&self, known_ids: &[String], requested: Option<&str>) -> Vec<String> {
        let known: HashSet<_> = known_ids.iter().map(String::as_str).collect();
        let mut order = self.order.clone();
        let mut disabled = self.disabled.clone();
        let requested = requested.map(|id| {
            if id == "antigravity-cli" {
                "antigravity"
            } else {
                id
            }
        });
        if known.contains("antigravity")
            && !known.contains("antigravity-cli")
            && order.iter().any(|id| id == "antigravity-cli")
        {
            // CLI/API may be first to read the old settings; mirror the desktop migration
            // without writing settings or enabling an absent/default-disabled provider.
            let enabled = ["antigravity", "antigravity-cli"].iter().any(|id| {
                order.iter().any(|stored| stored.as_str() == *id) && !disabled.contains(*id)
            });
            for id in &mut order {
                if id == "antigravity-cli" {
                    *id = "antigravity".into();
                }
            }
            if enabled {
                disabled.remove("antigravity");
            } else {
                disabled.insert("antigravity".into());
            }
        }
        let mut seen = HashSet::new();
        order
            .iter()
            .chain(known_ids)
            .chain(self.provider_instances.keys())
            .filter(|id| known.contains(self.base_id(id)) && seen.insert(id.as_str()))
            .filter(|id| self.base_id(id) != "antigravity" || id.as_str() == "antigravity")
            .filter(|id| {
                let base = self.base_id(id);
                match requested {
                    Some(request) => request == id.as_str() || request == base,
                    None => {
                        !disabled.contains(id.as_str())
                            && (order.contains(id) || DEFAULT_ENABLED.contains(&base))
                    }
                }
            })
            .cloned()
            .collect()
    }
}

/// Only the combined Antigravity provider is affected by this compatibility rule.
/// Ordinary CLI requests keep their existing explicit manual/opt-in behavior.
pub fn combined_antigravity_scan_allowed(app_data: &Path, provider: &str, explicit: bool) -> bool {
    if provider != "antigravity" {
        return true;
    }
    if explicit {
        return true;
    }
    PluginSelection::read(app_data).is_ok_and(|selection| {
        selection
            .matching_ids(&["antigravity".to_string()], None)
            .iter()
            .any(|id| id == "antigravity")
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::limits_export::limits_from_snapshots;

    #[test]
    fn legacy_antigravity_selection_preserves_explicit_visibility_and_alias() {
        let known = ["antigravity".to_string()];
        for (order, disabled, expected) in [
            (vec!["antigravity-cli"], vec![], true),
            (vec!["antigravity", "antigravity-cli"], vec![], true),
            (
                vec!["antigravity", "antigravity-cli"],
                vec!["antigravity"],
                true,
            ),
            (
                vec!["antigravity", "antigravity-cli"],
                vec!["antigravity", "antigravity-cli"],
                false,
            ),
            (vec!["antigravity"], vec!["antigravity"], false),
            (vec![], vec![], false),
        ] {
            let selection = PluginSelection {
                order: order.into_iter().map(str::to_string).collect(),
                disabled: disabled.into_iter().map(str::to_string).collect(),
                ..Default::default()
            };
            assert_eq!(
                selection.matching_ids(&known, None),
                if expected {
                    vec!["antigravity"]
                } else {
                    vec![]
                }
            );
            assert_eq!(
                selection.matching_ids(&known, Some("antigravity-cli")),
                ["antigravity"]
            );
        }
    }

    #[test]
    fn combined_scan_admission_distinguishes_explicit_manual_from_automatic() {
        let dir = tempfile::tempdir().unwrap();
        let settings = dir.path().join("settings.json");
        assert!(!combined_antigravity_scan_allowed(
            dir.path(),
            "antigravity",
            false
        ));
        assert!(combined_antigravity_scan_allowed(
            dir.path(),
            "antigravity",
            true
        ));
        std::fs::write(
            &settings,
            r#"{"plugins":{"order":["antigravity-cli"],"disabled":[]}}"#,
        )
        .unwrap();
        assert!(combined_antigravity_scan_allowed(
            dir.path(),
            "antigravity",
            false
        ));
        std::fs::write(
            &settings,
            r#"{"plugins":{"order":["antigravity"],"disabled":["antigravity"]}}"#,
        )
        .unwrap();
        assert!(!combined_antigravity_scan_allowed(
            dir.path(),
            "antigravity",
            false
        ));
        assert!(combined_antigravity_scan_allowed(
            dir.path(),
            "antigravity",
            true
        ));
        std::fs::write(&settings, "malformed").unwrap();
        assert!(!combined_antigravity_scan_allowed(
            dir.path(),
            "antigravity",
            false
        ));
        assert!(combined_antigravity_scan_allowed(
            dir.path(),
            "claude",
            false
        ));
    }

    #[test]
    fn an_enabled_retired_extra_never_enables_the_disabled_combined_base() {
        let dir = tempfile::tempdir().unwrap();
        let settings = dir.path().join("settings.json");
        let known = ["antigravity".to_string()];
        for (disabled, expected) in [("antigravity", false), ("antigravity:work", true)] {
            std::fs::write(&settings, serde_json::json!({"plugins":{
                "order":["antigravity","antigravity:work"],"disabled":[disabled],
                "providerInstances":{"antigravity:work":{"baseProviderId":"antigravity","label":"Work"}}
            }}).to_string()).unwrap();
            assert_eq!(
                combined_antigravity_scan_allowed(dir.path(), "antigravity", false),
                expected
            );
            let selection = PluginSelection::read(dir.path()).unwrap();
            assert!(
                selection
                    .matching_ids(&known, Some("antigravity:work"))
                    .is_empty()
            );
            assert_eq!(
                selection.matching_ids(&known, Some("antigravity")),
                ["antigravity"]
            );
        }
    }

    #[test]
    fn app_and_cli_expire_the_same_snapshot_at_five_minutes() {
        let output = PluginOutput {
            provider_id: "codex".to_string(),
            display_name: "Codex".to_string(),
            warning: None,
            plan: None,
            lines: Vec::new(),
            icon_url: String::new(),
        };
        let fetched_at = "2026-07-13T09:00:00Z".parse().unwrap();
        let snap = CachedPluginSnapshot::from_output(output, fetched_at);
        let expire = fetched_at + FRESHNESS;
        assert!(snap.is_stale(fetched_at - TimeDelta::seconds(1)));
        assert!(!snap.is_stale(expire - TimeDelta::seconds(1)));
        let limits = limits_from_snapshots([&snap], vec![], expire);
        assert_eq!(limits.providers["codex"].stale, Some(true));
        assert_eq!(
            limits.providers["codex"].expires_at.as_deref(),
            Some("2026-07-13T09:05:00Z")
        );
    }

    #[test]
    fn settings_reader_uses_backup_ring_when_primary_is_missing_or_damaged() {
        let dir = tempfile::tempdir().unwrap();
        assert!(read_valid_settings_bytes(dir.path()).unwrap().is_none());
        let valid = br#"{"plugins":{"order":["codex"],"disabled":[]}}"#;
        std::fs::write(dir.path().join("settings.json"), b"broken").unwrap();
        std::fs::write(dir.path().join(SETTINGS_BACKUP_FILE_NAME), b"also broken").unwrap();
        std::fs::write(dir.path().join(SETTINGS_BACKUP_RING_NAMES[2]), valid).unwrap();
        assert_eq!(
            read_valid_settings_bytes(dir.path()).unwrap().unwrap(),
            valid
        );
        std::fs::remove_file(dir.path().join("settings.json")).unwrap();
        assert_eq!(
            read_valid_settings_bytes(dir.path()).unwrap().unwrap(),
            valid
        );
    }

    #[test]
    fn exact_and_family_matches_include_disabled_accounts_but_default_read_does_not() {
        let settings: PluginSelection = serde_json::from_value(serde_json::json!({
            "order": ["codex:work", "unavailable", "codex"],
            "disabled": ["codex:work"],
            "providerInstances": { "codex:work": { "baseProviderId": "codex", "label": "Work" } }
        }))
        .unwrap();
        let known = ["codex", "freebuff", "cursor", "devin"].map(str::to_string);
        assert_eq!(settings.matching_ids(&known, None), ["codex", "cursor"]);
        assert_eq!(
            settings.matching_ids(&known, Some("codex")),
            ["codex:work", "codex"]
        );
        assert_eq!(
            settings.matching_ids(&known, Some("codex:work")),
            ["codex:work"]
        );
        assert!(
            settings
                .matching_ids(&known, Some("unavailable"))
                .is_empty()
        );

        let saved = PluginSelection {
            order: vec!["freebuff".into()],
            ..Default::default()
        };
        assert_eq!(
            saved.matching_ids(&known, None),
            ["freebuff", "codex", "cursor"]
        );
    }
}
