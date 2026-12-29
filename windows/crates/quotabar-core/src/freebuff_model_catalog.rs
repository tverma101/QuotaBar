//! Saved Freebuff model catalog lookup (`freebuff-model-identities.json`).
//! Mirrors macOS `FreebuffModelCatalog` and `FreebuffModelIdentity`: resolves opaque catalog keys
//! and published legacy-model digests to presentation names without ever guessing unknown or
//! ambiguous identities.

use serde::Deserialize;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

const CATALOG_FILENAME: &str = "freebuff-model-identities.json";
/// Public model identities shared with macOS, so fresh installs name models without a request.
const BUNDLED_CATALOG: &str =
    include_str!("../../../../Sources/QuotaBar/Resources/freebuff_model_catalog.json");

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CatalogFile {
    #[serde(default)]
    entries: Vec<CatalogEntry>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CatalogEntry {
    key: String,
    display_name: String,
    #[serde(default)]
    legacy_digests: Vec<String>,
}

#[derive(Debug, Default)]
pub struct FreebuffModelCatalog {
    entries: HashMap<String, String>,
    legacy_entries: HashMap<String, String>,
}

impl FreebuffModelCatalog {
    /// Loads a saved Freebuff model catalog from `app_data_dir` (and on macOS, falls back to the
    /// shared QuotaBar Application Support directory if absent in `app_data_dir`). Without a saved
    /// catalog, the bundled snapshot is used.
    pub fn load(app_data_dir: &Path) -> Self {
        for path in candidate_paths(app_data_dir) {
            let Ok(text) = std::fs::read_to_string(&path) else {
                continue;
            };
            match Self::from_json(&text) {
                Ok(catalog) if !catalog.is_empty() => return catalog,
                Ok(_) => continue,
                Err(error) => {
                    log::warn!("saved Freebuff model identities could not be decoded: {error}");
                }
            }
        }
        Self::from_json(BUNDLED_CATALOG).unwrap_or_else(|error| {
            log::error!("bundled Freebuff model identities could not be decoded: {error}");
            Self::default()
        })
    }

    pub fn from_json(text: &str) -> Result<Self, serde_json::Error> {
        let parsed: CatalogFile = serde_json::from_str(text)?;
        let mut by_key: HashMap<String, CatalogEntry> = HashMap::new();
        for entry in parsed.entries {
            if entry.key.is_empty() || entry.display_name.trim().is_empty() {
                continue;
            }
            by_key.insert(entry.key.clone(), entry);
        }

        let mut entries = HashMap::with_capacity(by_key.len());
        let mut digest_keys: HashMap<String, HashSet<String>> = HashMap::new();
        let mut digest_names: HashMap<String, String> = HashMap::new();

        for (key, entry) in &by_key {
            let name = presented_name(&entry.display_name);
            entries.insert(key.clone(), name.clone());
            for digest in &entry.legacy_digests {
                if digest.is_empty() {
                    continue;
                }
                digest_keys
                    .entry(digest.clone())
                    .or_default()
                    .insert(key.clone());
                digest_names.entry(digest.clone()).or_insert_with(|| name.clone());
            }
        }

        // A digest collision across distinct keys must never pick an arbitrary model.
        let legacy_entries = digest_keys
            .into_iter()
            .filter_map(|(digest, keys)| {
                (keys.len() == 1)
                    .then(|| digest_names.remove(&digest).map(|name| (digest, name)))
                    .flatten()
            })
            .collect();

        Ok(Self {
            entries,
            legacy_entries,
        })
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty() && self.legacy_entries.is_empty()
    }

    pub fn resolve(&self, model: &str) -> Option<String> {
        let raw = model.strip_prefix('\t').unwrap_or(model);
        if raw.is_empty() {
            return None;
        }
        self.entries
            .get(raw)
            .or_else(|| self.legacy_entries.get(&legacy_digest(raw)))
            .cloned()
    }
}

fn candidate_paths(app_data_dir: &Path) -> Vec<PathBuf> {
    let mut paths = vec![app_data_dir.join(CATALOG_FILENAME)];
    #[cfg(all(target_os = "macos", not(test)))]
    if let Some(home) = dirs::home_dir() {
        let shared = home
            .join("Library/Application Support/QuotaBar")
            .join(CATALOG_FILENAME);
        if shared != paths[0] {
            paths.push(shared);
        }
    }
    paths
}

/// Matches `freebuffLegacyModelDigest` in Freebuff's `common/src/types/freebuff-model-catalog.ts`:
/// two unsigned 32-bit FNV-style accumulators over JavaScript UTF-16 code units.
pub fn legacy_digest(model: &str) -> String {
    let mut first: u32 = 0x811c_9dc5;
    let mut second: u32 = 0x0100_0193 ^ 0x5bd1_e995;
    let input = format!("freebuff-legacy-model:{model}");
    for unit in input.encode_utf16() {
        first = (first ^ u32::from(unit)).wrapping_mul(0x0100_0193);
        second = (second ^ u32::from(unit)).wrapping_mul(0x5bd1_e995);
    }
    format!("{first:08x}{second:08x}")
}

/// Base model name when a display name carries Freebuff's removed "Fast" serving mode, or `None`
/// for every other name. Trailing snapshot dates (`10/17`) sit behind the mode word and are
/// stripped first. Slow remains a separately served mode and keeps its label.
pub fn removed_mode_base_name(display_name: &str) -> Option<String> {
    let trimmed = display_name.trim();
    let date_stripped = strip_trailing_month_day(trimmed);
    let fast_stripped = strip_trailing_word_ignore_ascii_case(date_stripped, "Fast")?;
    let base = fast_stripped.trim();
    (!base.is_empty()).then(|| base.to_string())
}

pub fn presented_name(display_name: &str) -> String {
    removed_mode_base_name(display_name).unwrap_or_else(|| display_name.trim().to_string())
}

fn strip_trailing_month_day(text: &str) -> &str {
    let Some(split) = text.rfind(|ch: char| ch.is_whitespace()) else {
        return text;
    };
    let tail = &text[split + 1..];
    let Some((month, day)) = tail.split_once('/') else {
        return text;
    };
    let valid_part = |part: &str| {
        (1..=2).contains(&part.len()) && part.bytes().all(|byte| byte.is_ascii_digit())
    };
    if valid_part(month) && valid_part(day) {
        text[..split].trim_end()
    } else {
        text
    }
}

fn strip_trailing_word_ignore_ascii_case<'a>(text: &'a str, word: &str) -> Option<&'a str> {
    let split = text.rfind(|ch: char| ch.is_whitespace())?;
    let tail = &text[split + 1..];
    tail.eq_ignore_ascii_case(word)
        .then(|| text[..split].trim_end())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fresh_installs_use_the_bundled_catalog_and_saved_catalogs_win() {
        let dir = tempfile::tempdir().unwrap();
        let bundled = FreebuffModelCatalog::load(dir.path());
        assert_eq!(
            bundled.resolve("deepseek/deepseek-v4-flash").as_deref(),
            Some("DeepSeek V4.1 Flash")
        );
        assert_eq!(bundled.resolve("m-8db1ccbba6").as_deref(), Some("DeepSeek V4.1 Flash"));
        std::fs::write(
            dir.path().join(CATALOG_FILENAME),
            r#"{"entries":[{"key":"m-8db1ccbba6","displayName":"Saved Name"}]}"#,
        )
        .unwrap();
        let saved = FreebuffModelCatalog::load(dir.path());
        assert_eq!(saved.resolve("m-8db1ccbba6").as_deref(), Some("Saved Name"));
        assert_eq!(saved.resolve("deepseek/deepseek-v4-flash"), None);
    }

    #[test]
    fn legacy_digest_matches_freebuff_published_contract() {
        assert_eq!(legacy_digest("deepseek/deepseek-v4-flash"), "1e303ac563a6f9cc");
        assert_ne!(legacy_digest("DEEPSEEK/DEEPSEEK-V4-FLASH"), "1e303ac563a6f9cc");
    }

    #[test]
    fn removed_fast_mode_collapses_while_slow_stays_intact() {
        assert_eq!(presented_name("DeepSeek V4.1 Flash Fast"), "DeepSeek V4.1 Flash");
        assert_eq!(
            presented_name("DeepSeek V4.1 Flash Fast 10/17"),
            "DeepSeek V4.1 Flash"
        );
        assert_eq!(
            presented_name("DeepSeek V4.1 Flash Slow"),
            "DeepSeek V4.1 Flash Slow"
        );
        assert_eq!(
            presented_name("DeepSeek V4.1 Flash 10/17"),
            "DeepSeek V4.1 Flash 10/17"
        );
    }

    #[test]
    fn resolves_opaque_key_and_legacy_digest_and_skips_ambiguous_collisions() {
        let json = r#"{
            "fetchedAt": 817868224.377899,
            "entries": [
                {"key": "m-096e75164d", "displayName": "DeepSeek V4.1 Flash Fast", "legacyDigests": ["1e303ac563a6f9cc"]},
                {"key": "m-a", "displayName": "Model A", "legacyDigests": ["deadbeefcafebabe"]},
                {"key": "m-b", "displayName": "Model B", "legacyDigests": ["deadbeefcafebabe"]}
            ]
        }"#;
        let catalog = FreebuffModelCatalog::from_json(json).unwrap();
        assert_eq!(
            catalog.resolve("deepseek/deepseek-v4-flash").as_deref(),
            Some("DeepSeek V4.1 Flash")
        );
        assert_eq!(
            catalog.resolve("\tdeepseek/deepseek-v4-flash").as_deref(),
            Some("DeepSeek V4.1 Flash")
        );
        assert_eq!(
            catalog.resolve("m-096e75164d").as_deref(),
            Some("DeepSeek V4.1 Flash")
        );
        assert_eq!(catalog.resolve("unknown/model"), None);
        assert!(!catalog.legacy_entries.contains_key("deadbeefcafebabe"));
    }
}
