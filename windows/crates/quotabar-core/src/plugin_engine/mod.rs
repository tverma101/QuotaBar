pub mod engine_providers;
pub(crate) mod history_memo;
pub mod host_api;
mod local_scan;
pub mod manifest;
pub mod runtime;

use manifest::LoadedPlugin;
use std::path::{Path, PathBuf};

const RETIRED_BUNDLED_PLUGIN_IDS: &[&str] = &["windsurf"];

pub fn initialize_plugins(
    app_data_dir: &Path,
    resource_dir: Option<&Path>,
) -> (PathBuf, Vec<LoadedPlugin>) {
    let install_dir = app_data_dir.join("plugins");
    if let Err(err) = std::fs::create_dir_all(&install_dir) {
        log::warn!(
            "failed to create install dir {}: {}",
            install_dir.display(),
            err
        );
    }

    if let Some(dev_dir) = find_dev_plugins_dir() {
        if !is_dir_empty(&dev_dir) {
            let plugins = materialize_engine_icons(
                &install_dir,
                load_active_plugins_from_dir(&dev_dir),
            );
            return (dev_dir, plugins);
        }
    }

    if let Some(res) = resource_dir {
        let bundled_dir = resolve_bundled_dir(res);
        if bundled_dir.exists() {
            let new_plugins = list_missing_plugin_dirs(&bundled_dir, &install_dir);
            copy_dir_recursive(&bundled_dir, &install_dir);
            remove_retired_bundled_plugins(&install_dir);
            if !new_plugins.is_empty() {
                log::info!(
                    "synced {} new bundled plugin(s) into {}: {}",
                    new_plugins.len(),
                    install_dir.display(),
                    new_plugins.join(", ")
                );
            }
        } else {
            log::warn!(
                "bundled plugins dir missing at {}",
                bundled_dir.display()
            );
        }
    }

    remove_stale_engine_provider_plugins(&install_dir);
    let plugins = materialize_engine_icons(
        &install_dir,
        load_active_plugins_from_dir(&install_dir),
    );
    (install_dir, plugins)
}

fn remove_stale_engine_provider_plugins(install_dir: &Path) {
    let ids = engine_providers::ids();
    let Ok(entries) = std::fs::read_dir(install_dir) else {
        return;
    };
    let stale: Vec<PathBuf> = entries
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.is_dir())
        .filter(|path| {
            std::fs::read_to_string(path.join("plugin.json"))
                .ok()
                .and_then(|text| serde_json::from_str::<serde_json::Value>(&text).ok())
                .and_then(|value| {
                    value
                        .get("id")
                        .and_then(|id| id.as_str())
                        .map(str::to_string)
                })
                .is_some_and(|id| ids.contains(&id.as_str()))
        })
        .collect();
    for path in stale {
        if let Err(err) = std::fs::remove_dir_all(&path) {
            log::warn!(
                "failed to remove legacy shared provider plugin {}: {}",
                path.display(),
                err
            );
        }
    }
}

fn materialize_engine_icons(install_dir: &Path, plugins: Vec<LoadedPlugin>) -> Vec<LoadedPlugin> {
    plugins
        .into_iter()
        .map(|mut plugin| {
            let id = plugin.manifest.id.clone();
            let embedded_dir = PathBuf::from("engine-provider").join(&id);
            if plugin.plugin_dir != embedded_dir {
                return plugin;
            }
            let icon_path = install_dir
                .join("engine-provider")
                .join(&id)
                .join("icon.svg");
            let written = engine_providers::icon_bytes(&id).and_then(|bytes| {
                icon_path
                    .parent()
                    .ok_or_else(|| std::io::Error::other("icon path has no parent"))
                    .and_then(std::fs::create_dir_all)
                    .and_then(|_| std::fs::write(&icon_path, bytes))
                    .map_err(|err| err.to_string())
                    .ok()
            });
            if written.is_some() {
                plugin.icon_file_path = icon_path;
            } else {
                log::warn!("failed to write shared engine provider icon for {id}");
                plugin.icon_file_path = PathBuf::new();
            }
            plugin
        })
        .collect()
}

pub fn discover_plugin_dirs(
    app_data_dir: &Path,
    resource_dir: Option<&Path>,
) -> std::collections::BTreeMap<String, PathBuf> {
    fn index(root: &Path) -> std::collections::BTreeMap<String, PathBuf> {
        std::fs::read_dir(root).into_iter().flatten().flatten().filter_map(|entry| {
            let dir = entry.path();
            let definition = std::fs::read(dir.join("plugin.json")).ok()?;
            let manifest: manifest::PluginManifest = serde_json::from_slice(&definition).ok()?;
            (!is_retired_bundled_plugin_id(&manifest.id) && manifest.id != "antigravity-cli").then_some((manifest.id, dir))
        }).collect()
    }

    if resource_dir.is_none() {
        if let Some(dev_dir) = find_dev_plugins_dir() {
            let plugins = index(&dev_dir);
            if !plugins.is_empty() {
                return plugins;
            }
        }
    }
    let mut plugins = index(&app_data_dir.join("plugins"));
    if let Some(root) = resource_dir {
        plugins.extend(index(&resolve_bundled_dir(root)));
    }
    plugins
}

fn load_active_plugins_from_dir(plugins_dir: &Path) -> Vec<LoadedPlugin> {
    manifest::load_plugins_from_dir(plugins_dir)
        .into_iter()
        .filter(|plugin| !is_retired_bundled_plugin_id(&plugin.manifest.id) && plugin.manifest.id != "antigravity-cli")
        .collect()
}

fn is_retired_bundled_plugin_id(id: &str) -> bool {
    RETIRED_BUNDLED_PLUGIN_IDS.contains(&id)
}

fn find_dev_plugins_dir() -> Option<PathBuf> {
    if let Some(explicit) = std::env::var_os("QUOTABAR_PLUGINS_DIR") {
        let dir = PathBuf::from(explicit);
        if dir.is_dir() {
            return Some(dir);
        }
        log::warn!("QUOTABAR_PLUGINS_DIR is not a directory: {}", dir.display());
        return None;
    }
    if !cfg!(debug_assertions) {
        return None;
    }
    let cwd = std::env::current_dir().ok()?;
    let direct = cwd.join("plugins");
    if direct.exists() {
        return Some(direct);
    }
    let parent = cwd.join("..").join("plugins");
    if parent.exists() {
        return Some(parent);
    }
    None
}

fn resolve_bundled_dir(resource_dir: &Path) -> PathBuf {
    let nested = resource_dir.join("resources/bundled_plugins");
    if nested.exists() {
        nested
    } else {
        resource_dir.join("bundled_plugins")
    }
}

fn is_dir_empty(path: &Path) -> bool {
    match std::fs::read_dir(path) {
        Ok(mut entries) => entries.next().is_none(),
        Err(err) => {
            log::warn!("failed to read dir {}: {}", path.display(), err);
            true
        }
    }
}

fn remove_retired_bundled_plugins(install_dir: &Path) {
    for id in RETIRED_BUNDLED_PLUGIN_IDS {
        let plugin_dir = install_dir.join(id);
        if !plugin_dir.is_dir() || !plugin_dir_has_id(&plugin_dir, id) {
            continue;
        }

        if let Err(err) = std::fs::remove_dir_all(&plugin_dir) {
            log::warn!(
                "failed to remove retired bundled plugin {}: {}",
                plugin_dir.display(),
                err
            );
        }
    }
}

fn plugin_dir_has_id(plugin_dir: &Path, expected_id: &str) -> bool {
    let manifest_path = plugin_dir.join("plugin.json");
    let Ok(text) = std::fs::read_to_string(&manifest_path) else {
        return false;
    };
    let Ok(value) = serde_json::from_str::<serde_json::Value>(&text) else {
        return false;
    };
    value
        .get("id")
        .and_then(|id| id.as_str())
        .is_some_and(|id| id == expected_id)
}

fn list_missing_plugin_dirs(bundled_dir: &Path, install_dir: &Path) -> Vec<String> {
    let entries = match std::fs::read_dir(bundled_dir) {
        Ok(entries) => entries,
        Err(err) => {
            log::warn!("failed to read bundled plugins dir {}: {}", bundled_dir.display(), err);
            return Vec::new();
        }
    };

    let mut missing = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_dir() {
            continue;
        }
        if !path.join("plugin.json").is_file() {
            continue;
        }
        let dst = install_dir.join(entry.file_name());
        if !dst.exists() {
            missing.push(entry.file_name().to_string_lossy().into_owned());
        }
    }
    missing.sort();
    missing
}

fn copy_dir_recursive(src: &Path, dst: &Path) -> usize {
    let entries = match std::fs::read_dir(src) {
        Ok(entries) => entries,
        Err(err) => {
            log::warn!("failed to read dir {}: {}", src.display(), err);
            return 0;
        }
    };

    let mut copied = 0usize;
    for entry in entries {
        let entry = match entry {
            Ok(entry) => entry,
            Err(err) => {
                log::warn!("failed to read entry in {}: {}", src.display(), err);
                continue;
            }
        };
        let src_path = entry.path();
        let dst_path = dst.join(entry.file_name());
        let file_type = match entry.file_type() {
            Ok(file_type) => file_type,
            Err(err) => {
                log::warn!(
                    "failed to read file type for {}: {}",
                    src_path.display(),
                    err
                );
                continue;
            }
        };
        if file_type.is_symlink() {
            continue;
        }
        if file_type.is_dir() {
            if let Err(err) = std::fs::create_dir_all(&dst_path) {
                log::warn!("failed to create dir {}: {}", dst_path.display(), err);
                continue;
            }
            copied += copy_dir_recursive(&src_path, &dst_path);
        } else if file_type.is_file() {
            if copy_file_if_changed(&src_path, &dst_path) {
                copied += 1;
            }
        }
    }
    copied
}

fn copy_file_if_changed(src_path: &Path, dst_path: &Path) -> bool {
    let needs_copy = match (std::fs::metadata(src_path), std::fs::metadata(dst_path)) {
        (Ok(src_meta), Ok(dst_meta)) if src_meta.len() == dst_meta.len() => {
            match (std::fs::read(src_path), std::fs::read(dst_path)) {
                (Ok(src_bytes), Ok(dst_bytes)) => src_bytes != dst_bytes,
                _ => true,
            }
        }
        (Ok(_), _) => true,
        _ => false,
    };
    if !needs_copy {
        return false;
    }
    if let Err(err) = std::fs::copy(src_path, dst_path) {
        log::warn!(
            "failed to copy {} to {}: {}",
            src_path.display(),
            dst_path.display(),
            err
        );
        return false;
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use serial_test::serial;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    struct TempDir {
        path: PathBuf,
    }

    impl TempDir {
        fn new(name: &str) -> Self {
            let suffix = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .expect("system clock before unix epoch")
                .as_nanos();
            let path = std::env::temp_dir().join(format!(
                "quotabar-plugin-engine-{}-{}-{}",
                name,
                std::process::id(),
                suffix
            ));
            fs::create_dir_all(&path).expect("create temp dir");
            Self { path }
        }

        fn path(&self) -> &Path {
            &self.path
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.path);
        }
    }

    struct CurrentDirGuard {
        original: PathBuf,
    }

    impl CurrentDirGuard {
        fn enter(path: &Path) -> Self {
            let original = std::env::current_dir().expect("read current dir");
            std::env::set_current_dir(path).expect("set current dir");
            Self { original }
        }
    }

    impl Drop for CurrentDirGuard {
        fn drop(&mut self) {
            let _ = std::env::set_current_dir(&self.original);
        }
    }

    fn write_plugin(parent: &Path, id: &str, name: &str) {
        let plugin_dir = parent.join(id);
        write_plugin_at(&plugin_dir, id, name);
    }

    fn write_plugin_at(plugin_dir: &Path, id: &str, name: &str) {
        fs::create_dir_all(plugin_dir).expect("create plugin dir");
        fs::write(
            plugin_dir.join("plugin.json"),
            format!(
                r##"{{
  "schemaVersion": 1,
  "id": "{}",
  "name": "{}",
  "version": "0.0.1",
  "entry": "plugin.js",
  "icon": "icon.svg",
  "brandColor": "#000000",
  "lines": []
}}"##,
                id, name
            ),
        )
        .expect("write plugin manifest");
        fs::write(
            plugin_dir.join("plugin.js"),
            format!(
                r#"globalThis.__openusage_plugin = {{ id: "{}", probe: () => ({{ lines: [] }}) }}"#,
                id
            ),
        )
        .expect("write plugin script");
        fs::write(
            plugin_dir.join("icon.svg"),
            r#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1 1"></svg>"#,
        )
        .expect("write plugin icon");
    }

    #[test]
    #[serial]
    fn combined_antigravity_registers_once_without_deleting_legacy_plugin_or_history() {
        let root = TempDir::new("antigravity-alias");
        let _cwd = CurrentDirGuard::enter(root.path());
        let app_data_dir = root.path().join("app-data");
        let install_dir = app_data_dir.join("plugins");
        let resource_dir = root.path().join("resources");
        let bundled_dir = resource_dir.join("bundled_plugins");
        write_plugin(&install_dir, "antigravity-cli", "Antigravity CLI");
        write_plugin(&bundled_dir, "antigravity", "Antigravity");
        let history_dir = app_data_dir.join("plugins_data/antigravity-cli");
        fs::create_dir_all(&history_dir).unwrap();
        fs::write(history_dir.join("fixture"), "retained").unwrap();
        let (_, plugins) = initialize_plugins(&app_data_dir, Some(&resource_dir));
        let ids: Vec<_> = plugins.iter().map(|plugin| plugin.manifest.id.as_str()).collect();
        assert!(ids.contains(&"antigravity"));
        assert!(!ids.contains(&"antigravity-cli"));
        assert!(install_dir.join("antigravity-cli/plugin.js").exists());
        assert_eq!(fs::read_to_string(history_dir.join("fixture")).unwrap(), "retained");
        let discovered = discover_plugin_dirs(&app_data_dir, Some(&resource_dir));
        assert_eq!(discovered.keys().map(String::as_str).collect::<Vec<_>>(), ["antigravity"]);
    }

    #[test]
    #[serial]
    fn initialize_plugins_removes_retired_windsurf_without_removing_custom_plugins() {
        let root = TempDir::new("retired");
        let _cwd = CurrentDirGuard::enter(root.path());
        let app_data_dir = root.path().join("app-data");
        let install_dir = app_data_dir.join("plugins");
        let resource_dir = root.path().join("resources");
        let bundled_dir = resource_dir.join("bundled_plugins");

        write_plugin(&install_dir, "windsurf", "Windsurf");
        write_plugin(&install_dir, "custom", "Custom");
        write_plugin(&bundled_dir, "bundled-fixture", "Bundled Fixture");

        let (loaded_dir, plugins) = initialize_plugins(&app_data_dir, Some(&resource_dir));
        let ids: Vec<_> = plugins
            .iter()
            .map(|plugin| plugin.manifest.id.as_str())
            .collect();

        assert_eq!(loaded_dir, install_dir);
        assert!(!loaded_dir.join("windsurf").exists());
        assert!(loaded_dir.join("custom").exists());
        assert!(loaded_dir.join("bundled-fixture").exists());
        assert!(ids.contains(&"custom"));
        assert!(ids.contains(&"bundled-fixture"));
        assert!(!ids.contains(&"windsurf"));
    }

    #[test]
    #[serial]
    fn initialize_plugins_replaces_legacy_engine_provider_dir_with_embedded_metadata() {
        let root = TempDir::new("legacy-engine-provider");
        let _cwd = CurrentDirGuard::enter(root.path());
        let app_data_dir = root.path().join("app-data");
        let install_dir = app_data_dir.join("plugins");
        let resource_dir = root.path().join("resources");
        write_plugin(&install_dir, "claude", "Claude Legacy");

        let (_, plugins) = initialize_plugins(&app_data_dir, Some(&resource_dir));
        assert!(!install_dir.join("claude").exists());
        let claude = plugins
            .iter()
            .find(|plugin| plugin.manifest.id == "claude")
            .expect("embedded Claude provider");
        assert!(claude.entry_script.is_empty());
        let expected_icon = install_dir
            .join("engine-provider")
            .join("claude")
            .join("icon.svg");
        assert_eq!(claude.icon_file_path, expected_icon);
        assert!(expected_icon.is_file());
    }

    #[test]
    #[serial]
    fn initialize_plugins_skips_retired_plugin_even_when_cleanup_does_not_remove_it() {
        let root = TempDir::new("retired-skip");
        let _cwd = CurrentDirGuard::enter(root.path());
        let app_data_dir = root.path().join("app-data");
        let install_dir = app_data_dir.join("plugins");
        let resource_dir = root.path().join("resources");
        fs::create_dir_all(&resource_dir).expect("create resource dir");

        let mismatched_dir = install_dir.join("legacy-name");
        write_plugin_at(&mismatched_dir, "windsurf", "Windsurf");

        let (_loaded_dir, plugins) = initialize_plugins(&app_data_dir, Some(&resource_dir));

        assert!(mismatched_dir.exists());
        assert!(!plugins.iter().any(|plugin| plugin.manifest.id == "windsurf"));
    }

    #[test]
    fn copy_dir_recursive_skips_unchanged_files_and_updates_changed_files() {
        let root = TempDir::new("incremental-copy");
        let src = root.path().join("src");
        let dst = root.path().join("dst");
        write_plugin(&src, "devin", "Devin");

        let first = copy_dir_recursive(&src, &dst);
        assert!(first >= 3);
        assert_eq!(copy_dir_recursive(&src, &dst), 0);

        fs::write(
            src.join("devin").join("plugin.js"),
            r#"globalThis.__openusage_plugin = { id: "devin", probe: () => ({ lines: [1] }) }"#,
        )
        .expect("change plugin");
        assert_eq!(copy_dir_recursive(&src, &dst), 1);
        assert_eq!(copy_dir_recursive(&src, &dst), 0);
    }

}
