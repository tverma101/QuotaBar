//! Canonical presentation assets for providers selected for engine refresh.
//! Disk and development descriptors take precedence. No JavaScript is embedded here.

use super::manifest::{LoadedPlugin, load_single_plugin};
use anyhow::{Context, Result, bail};
use std::path::Path;

struct Descriptor {
    id: &'static str,
    manifest: &'static [u8],
    icon: &'static [u8],
}

macro_rules! descriptor {
    ($id:literal) => {
        Descriptor {
            id: $id,
            manifest: include_bytes!(concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../plugins/",
                $id,
                "/plugin.json"
            )),
            icon: include_bytes!(concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../plugins/",
                $id,
                "/icon.svg"
            )),
        }
    };
}

// Preparation is separate from rollout: serves() still enforces the production allowlist.
const DESCRIPTORS: &[Descriptor] = &[
    descriptor!("hermes"),
    descriptor!("openrouter"),
    descriptor!("copilot"),
    descriptor!("zai"),
];

/// IDs available without installed plugin assets. Does not read or write files.
pub fn selected_ids() -> impl Iterator<Item = &'static str> {
    DESCRIPTORS
        .iter()
        .map(|entry| entry.id)
        .filter(|id| crate::engine_bridge::serves(id))
}

/// Load one selected provider, preparing its physical icon for desktop notifications.
pub fn load(app_data: &Path, id: &str) -> Result<LoadedPlugin> {
    let entry = DESCRIPTORS
        .iter()
        .find(|entry| entry.id == id)
        .filter(|entry| crate::engine_bridge::serves(entry.id))
        .with_context(|| format!("Provider {id} is not selected for shared engine refresh"))?;
    let dir = app_data.join("engine-providers").join(entry.id);
    // Publish the manifest last; advertise the descriptor only after both assets load.
    write_if_changed(&dir.join("icon.svg"), entry.icon)?;
    write_if_changed(&dir.join("plugin.json"), entry.manifest)?;
    let plugin = load_single_plugin(&dir).map_err(|error| {
        anyhow::anyhow!(
            "Could not load engine provider {id} at {}: {error}",
            dir.display()
        )
    })?;
    if plugin.manifest.id != id {
        bail!(
            "Engine provider metadata at {} has a different identity",
            dir.display()
        );
    }
    Ok(plugin)
}

fn write_if_changed(path: &Path, bytes: &[u8]) -> Result<()> {
    if std::fs::read(path).is_ok_and(|existing| existing == bytes) {
        return Ok(());
    }
    quotabar_engine::paths::write_atomic(path, bytes).with_context(|| {
        format!(
            "Could not prepare engine provider metadata at {}",
            path.display()
        )
    })
}

/// Add missing selected providers after the host has finished its disk-install fallback.
/// A failed asset write never discards a working disk provider.
pub fn supplement(app_data: &Path, plugins: &mut Vec<LoadedPlugin>) {
    for id in selected_ids() {
        if plugins.iter().any(|plugin| plugin.manifest.id == id) {
            continue;
        }
        match load(app_data, id) {
            Ok(plugin) => plugins.push(plugin),
            Err(error) => log::error!("Could not prepare {id} provider: {error:#}"),
        }
    }
    plugins.sort_by(|a, b| a.manifest.id.cmp(&b.manifest.id));
}

#[cfg(test)]
mod tests;
