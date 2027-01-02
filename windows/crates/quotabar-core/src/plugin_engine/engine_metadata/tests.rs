use super::*;
use crate::engine_bridge::test_runtime::with_engine;
use crate::plugin_engine::manifest::PluginManifest;
use base64::{Engine as _, engine::general_purpose::STANDARD};
use quotabar_engine::Engine;
use std::{
    fs,
    sync::Arc,
    time::{Duration, SystemTime},
};

fn selected<T>(id: &str, test: impl FnOnce() -> T) -> T {
    with_engine(id, Arc::new(Engine::new(vec![])), test)
}

#[test]
fn fresh_inventory_preserves_canonical_metadata_and_physical_icons_without_scripts() {
    for entry in DESCRIPTORS {
        selected(entry.id, || {
            let data = tempfile::tempdir().unwrap();
            let mut plugins = Vec::new();
            supplement(data.path(), &mut plugins);
            let plugin = plugins.iter().find(|p| p.manifest.id == entry.id).unwrap();
            let expected: PluginManifest = serde_json::from_slice(entry.manifest).unwrap();
            assert_eq!(plugin.manifest, expected);
            assert_eq!(fs::read(&plugin.icon_file_path).unwrap(), entry.icon);
            assert_eq!(
                plugin.icon_data_url,
                format!("data:image/svg+xml;base64,{}", STANDARD.encode(entry.icon))
            );
            assert!(plugin.entry_script.is_empty());
            assert!(!plugin.plugin_dir.join("plugin.js").exists());
            assert!(!data.path().join("plugins").exists());
            if entry.id == "openrouter" {
                assert_eq!(plugin.manifest.brand_color.as_deref(), Some("#6366F1"));
                assert_eq!(plugin.manifest.lines[0].label, "Credits");
                assert_eq!(plugin.manifest.lines[0].primary_order, Some(1));
                assert_eq!(plugin.manifest.lines[5].scope, "detail");
                assert_eq!(
                    plugin.manifest.links[1].url,
                    "https://openrouter.ai/settings/credits"
                );
            }
        });
    }
}

#[test]
fn unselected_entries_do_not_widen_production_rollout() {
    assert_eq!(
        crate::engine_bridge::PROVIDERS,
        ["hermes", "openrouter", "copilot", "zai"]
    );
    let data = tempfile::tempdir().unwrap();
    for id in ["openrouter", "copilot", "zai", "antigravity-ide", "missing"] {
        assert!(!selected_ids().any(|selected| selected == id));
        assert!(load(data.path(), id).is_err());
    }
    assert!(fs::read_dir(data.path()).unwrap().next().is_none());
}

#[test]
fn existing_disk_and_development_descriptors_win_without_asset_writes() {
    selected("hermes", || {
        let data = tempfile::tempdir().unwrap();
        let dev = tempfile::tempdir().unwrap();
        let descriptor = &DESCRIPTORS[0];
        fs::write(dev.path().join("plugin.json"), descriptor.manifest).unwrap();
        fs::write(dev.path().join("icon.svg"), descriptor.icon).unwrap();
        let mut custom = load_single_plugin(dev.path()).unwrap();
        custom.manifest.name = "Custom Hermes".into();
        custom.entry_script = "custom development script".into();
        let mut plugins = vec![custom];
        supplement(data.path(), &mut plugins);
        supplement(data.path(), &mut plugins);
        assert_eq!(plugins.len(), 1);
        assert_eq!(plugins[0].manifest.name, "Custom Hermes");
        assert_eq!(plugins[0].plugin_dir, dev.path());
        assert_eq!(plugins[0].entry_script, "custom development script");
        assert!(!data.path().join("engine-providers").exists());
    });
}

#[test]
fn unchanged_assets_can_be_loaded_read_only_without_rewrites() {
    selected("hermes", || {
        let data = tempfile::tempdir().unwrap();
        let plugin = load(data.path(), "hermes").unwrap();
        let stamp = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000_000_000);
        for name in ["plugin.json", "icon.svg"] {
            let path = plugin.plugin_dir.join(name);
            fs::File::options()
                .write(true)
                .open(&path)
                .unwrap()
                .set_times(fs::FileTimes::new().set_modified(stamp))
                .unwrap();
            let mut permissions = fs::metadata(&path).unwrap().permissions();
            permissions.set_readonly(true);
            fs::set_permissions(&path, permissions).unwrap();
        }
        let again = load(data.path(), "hermes").unwrap();
        assert_eq!(again.manifest, plugin.manifest);
        for name in ["plugin.json", "icon.svg"] {
            let path = again.plugin_dir.join(name);
            assert_eq!(fs::metadata(&path).unwrap().modified().unwrap(), stamp);
            // Windows requires writable files for temp-directory cleanup.
            let mut permissions = fs::metadata(&path).unwrap().permissions();
            #[allow(clippy::permissions_set_readonly_false)]
            permissions.set_readonly(false);
            fs::set_permissions(path, permissions).unwrap();
        }
        assert_eq!(fs::read_dir(&again.plugin_dir).unwrap().count(), 2);
    });
}

#[test]
fn damaged_assets_are_repaired_before_registration() {
    selected("hermes", || {
        let data = tempfile::tempdir().unwrap();
        let plugin = load(data.path(), "hermes").unwrap();
        fs::write(plugin.plugin_dir.join("plugin.json"), b"{broken").unwrap();
        fs::write(&plugin.icon_file_path, b"broken icon").unwrap();
        let repaired = load(data.path(), "hermes").unwrap();
        assert_eq!(repaired.manifest, plugin.manifest);
        assert_eq!(repaired.icon_data_url, plugin.icon_data_url);
    });
}

#[test]
fn asset_failure_is_contextual_and_never_discards_other_providers() {
    selected("hermes", || {
        let data = tempfile::tempdir().unwrap();
        let source = tempfile::tempdir().unwrap();
        let mut other = load(source.path(), "hermes").unwrap();
        other.manifest.id = "codex".into();
        fs::write(data.path().join("engine-providers"), b"blocking file").unwrap();
        let error = load(data.path(), "hermes").unwrap_err();
        assert!(format!("{error:#}").contains("engine-providers"));
        let mut plugins = vec![other];
        supplement(data.path(), &mut plugins);
        assert_eq!(plugins.len(), 1);
        assert_eq!(plugins[0].manifest.id, "codex");
        assert!(
            !data
                .path()
                .join("engine-providers/hermes/plugin.json")
                .exists()
        );
    });
}
