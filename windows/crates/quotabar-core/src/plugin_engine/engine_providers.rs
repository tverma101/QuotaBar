//! Metadata and icons for providers whose refresh runs in the shared Rust engine.
//!
//! These providers ship no plugin script on Windows. Keeping their manifest and icon in the core
//! crate lets the app list them, show their icon and use their line layout without a plugin
//! directory on disk.

use super::manifest::{LoadedPlugin, PluginManifest};
use std::path::PathBuf;

/// `(plugin ID, manifest JSON, icon bytes)` embedded at compile time.
const PROVIDERS: &[(&str, &str, &[u8])] = &[
    (
        "antigravity",
        include_str!("../../resources/engine_providers/antigravity/plugin.json"),
        include_bytes!("../../resources/engine_providers/antigravity/icon.svg"),
    ),
    (
        "claude",
        include_str!("../../resources/engine_providers/claude/plugin.json"),
        include_bytes!("../../resources/engine_providers/claude/icon.svg"),
    ),
    (
        "codex",
        include_str!("../../resources/engine_providers/codex/plugin.json"),
        include_bytes!("../../resources/engine_providers/codex/icon.svg"),
    ),
    (
        "copilot",
        include_str!("../../resources/engine_providers/copilot/plugin.json"),
        include_bytes!("../../resources/engine_providers/copilot/icon.svg"),
    ),
    (
        "cursor",
        include_str!("../../resources/engine_providers/cursor/plugin.json"),
        include_bytes!("../../resources/engine_providers/cursor/icon.svg"),
    ),
    (
        "devin",
        include_str!("../../resources/engine_providers/devin/plugin.json"),
        include_bytes!("../../resources/engine_providers/devin/icon.svg"),
    ),
    (
        "grok",
        include_str!("../../resources/engine_providers/grok/plugin.json"),
        include_bytes!("../../resources/engine_providers/grok/icon.svg"),
    ),
    (
        "hermes",
        include_str!("../../resources/engine_providers/hermes/plugin.json"),
        include_bytes!("../../resources/engine_providers/hermes/icon.svg"),
    ),
    (
        "opencode-go",
        include_str!("../../resources/engine_providers/opencode-go/plugin.json"),
        include_bytes!("../../resources/engine_providers/opencode-go/icon.svg"),
    ),
    (
        "openrouter",
        include_str!("../../resources/engine_providers/openrouter/plugin.json"),
        include_bytes!("../../resources/engine_providers/openrouter/icon.svg"),
    ),
    (
        "zai",
        include_str!("../../resources/engine_providers/zai/plugin.json"),
        include_bytes!("../../resources/engine_providers/zai/icon.svg"),
    ),
];

/// Every engine provider ID, sorted, including providers blocked in a public build. Callers use
/// this to resolve a provider ID to user-facing metadata; [`all`] applies the build policy.
pub fn ids() -> Vec<&'static str> {
    let mut ids: Vec<_> = PROVIDERS.iter().map(|(id, _, _)| *id).collect();
    ids.sort_unstable();
    ids
}

/// Embedded icon bytes for an engine provider ID.
pub fn icon_bytes(id: &str) -> Option<&'static [u8]> {
    PROVIDERS
        .iter()
        .find(|(candidate, _, _)| *candidate == id)
        .map(|(_, _, icon)| *icon)
}

/// Engine providers that this build may present.
pub fn all() -> Vec<LoadedPlugin> {
    let mut plugins: Vec<_> = PROVIDERS
        .iter()
        .filter(|(id, _, _)| !crate::google_terms::blocks(
            crate::google_terms::GOOGLE_ONLY_PLUGIN_IDS.contains(id),
        ))
        .filter_map(|(id, manifest, icon)| build(id, manifest, icon))
        .collect();
    plugins.sort_by(|a, b| a.manifest.id.cmp(&b.manifest.id));
    plugins
}

/// One engine provider's metadata and icon, or `None` when the ID is not an engine provider or
/// this build blocks it.
pub fn get(id: &str) -> Option<LoadedPlugin> {
    let (_, manifest, icon) = PROVIDERS.iter().find(|(candidate, _, _)| *candidate == id)?;
    if crate::google_terms::blocks(crate::google_terms::GOOGLE_ONLY_PLUGIN_IDS.contains(&id)) {
        return None;
    }
    build(id, manifest, icon)
}

fn build(id: &str, manifest_json: &str, icon: &[u8]) -> Option<LoadedPlugin> {
    let mut manifest: PluginManifest = serde_json::from_str(manifest_json).ok()?;
    if manifest.id != id {
        log::warn!("embedded provider {id} has mismatched manifest ID {}", manifest.id);
        return None;
    }
    manifest.links = super::manifest::sanitize_plugin_links(&manifest.id, manifest.links);
    let plugin_dir = PathBuf::from("engine-provider").join(id);
    Some(LoadedPlugin {
        manifest,
        plugin_dir: plugin_dir.clone(),
        entry_script: String::new(),
        icon_data_url: super::manifest::svg_data_url(icon),
        icon_file_path: plugin_dir.join("icon.svg"),
    })
}
