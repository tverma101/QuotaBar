//! Process-isolated opt-in: never alter the parent test runner's provider selection.
use quotabar_core::paths::{CliPaths, ResourceDirResolution};
use std::{fs, path::Path, process::Command};

#[test]
fn cli_inventory_and_read_preserve_install_fallbacks_and_lazy_metadata() {
    let root = std::env::temp_dir().join(format!(
        "quotabar-metadata-cli-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    fs::create_dir_all(&root).unwrap();
    struct Cleanup(std::path::PathBuf);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    let _cleanup = Cleanup(root.clone());
    for selection in ["", "hermes,openrouter,zai"] {
        let output = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "engine_metadata_tests::isolated_metadata_cases",
                "--nocapture",
                "--test-threads=1",
            ])
            .current_dir(&root)
            .env("QUOTABAR_METADATA_TEST_ROOT", &root)
            .env("QUOTABAR_ENGINE_PROVIDERS", selection)
            .env("HERMES_HOME", root.join("hermes-home"))
            .env_remove("QUOTABAR_PLUGINS_DIR")
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(String::from_utf8_lossy(&output.stdout).contains("metadata cases completed"));
    }
}

fn paths(root: &Path, name: &str) -> CliPaths {
    let app_data = root.join(name);
    fs::create_dir_all(&app_data).unwrap();
    let resource = root.join("missing-resources");
    CliPaths {
        app_data,
        resource_dir: Some(resource.clone()),
        resource_resolution: ResourceDirResolution::Resolved(resource),
    }
}

fn cache(paths: &CliPaths, id: &str) {
    let snapshot = serde_json::json!({
        "providerId": id, "displayName": id, "lines": [],
        "fetchedAt": chrono::Utc::now().to_rfc3339()
    });
    fs::write(
        paths.app_data.join("usage-api-cache.json"),
        serde_json::to_vec(&serde_json::json!({"version":1, "snapshots":{id:snapshot}})).unwrap(),
    )
    .unwrap();
}

// Run only in the child above, with an otherwise empty filesystem and the opt-in set at launch.
#[test]
fn isolated_metadata_cases() {
    let Some(root) = std::env::var_os("QUOTABAR_METADATA_TEST_ROOT") else {
        return;
    };
    let root = Path::new(&root);
    if std::env::var("QUOTABAR_ENGINE_PROVIDERS")
        .unwrap()
        .is_empty()
    {
        assert!(
            quotabar_core::plugin_engine::engine_metadata::selected_ids()
                .next()
                .is_none()
        );
        let mut plugins = Vec::new();
        quotabar_core::plugin_engine::engine_metadata::supplement(root, &mut plugins);
        assert!(plugins.is_empty());
        assert!(fs::read_dir(root).unwrap().next().is_none());
        println!("metadata cases completed");
        return;
    }
    let inventory = paths(root, "inventory");
    let plugins = super::embedded_plugins::load_inventory(
        &inventory.app_data,
        inventory.resource_dir.as_deref(),
    );
    for id in ["hermes", "codex", "claude", "openrouter"] {
        assert!(
            plugins.iter().any(|plugin| plugin.manifest.id == id),
            "missing {id}"
        );
        assert!(inventory
            .app_data
            .join("plugins")
            .join(id)
            .join("plugin.json")
            .is_file());
    }
    // The read path has a separate fallback, which must also install the full inventory.
    let read = paths(root, "read");
    cache(&read, "hermes");
    assert_eq!(
        super::read::run_with_paths(&read, Some("hermes"), false, false).unwrap(),
        0
    );
    assert!(read.app_data.join("plugins/codex/plugin.json").is_file());
    assert!(read
        .app_data
        .join("plugins/openrouter/plugin.json")
        .is_file());

    // Keep an unrelated disk entry to bypass the empty-install fallback, then remove Hermes.
    let descriptor = read.app_data.join("plugins/hermes");
    fs::remove_dir_all(&descriptor).unwrap();
    fs::write(
        read.app_data.join("engine-providers"),
        b"unwritable metadata root",
    )
    .unwrap();
    assert_eq!(
        super::read::run_with_paths(&read, Some("hermes"), false, false).unwrap(),
        0
    );
    cache(&read, "codex");
    assert_eq!(
        super::read::run_with_paths(&read, Some("codex"), false, false).unwrap(),
        0
    );
    // A selected refresh surfaces its own metadata failure instead of falling through to JS.
    assert_eq!(
        super::read::run_with_paths(&read, Some("hermes"), true, false).unwrap(),
        4
    );
    fs::remove_file(read.app_data.join("engine-providers")).unwrap();
    let loaded =
        super::embedded_plugins::load_inventory(&read.app_data, read.resource_dir.as_deref());
    let hermes = loaded
        .iter()
        .find(|plugin| plugin.manifest.id == "hermes")
        .unwrap();
    assert!(hermes.entry_script.is_empty());
    assert!(hermes.icon_file_path.is_file());
    assert_eq!(
        loaded
            .iter()
            .filter(|plugin| plugin.manifest.id == "hermes")
            .count(),
        1
    );
    // A partial disk descriptor must also reach canonical metadata through CLI read.
    fs::create_dir_all(&descriptor).unwrap();
    fs::copy(
        inventory.app_data.join("plugins/hermes/plugin.json"),
        descriptor.join("plugin.json"),
    )
    .unwrap();
    let hermes_home = root.join("hermes-home");
    fs::create_dir_all(&hermes_home).unwrap();
    let database = rusqlite::Connection::open(hermes_home.join("state.db")).unwrap();
    database
        .execute_batch(include_str!(
            "../../../../fixtures/providers/hermes/state.sql"
        ))
        .unwrap();
    drop(database);

    // Explicit development entries retain their own name and script.
    let dev = root.join("custom-plugins");
    fs::create_dir_all(dev.join("hermes")).unwrap();
    for name in ["plugin.json", "plugin.js", "icon.svg"] {
        fs::copy(
            inventory.app_data.join("plugins/hermes").join(name),
            dev.join("hermes").join(name),
        )
        .unwrap();
    }
    let manifest = dev.join("hermes/plugin.json");
    let contents = fs::read_to_string(&manifest)
        .unwrap()
        .replace("\"Hermes\"", "\"My Hermes\"");
    fs::write(manifest, contents).unwrap();
    // SAFETY: this child has one serial test; it has no background refresh threads.
    unsafe { std::env::set_var("QUOTABAR_PLUGINS_DIR", &dev) };
    let custom =
        super::embedded_plugins::load_inventory(&read.app_data, read.resource_dir.as_deref());
    assert_eq!(custom.len(), 2);
    let hermes = custom
        .iter()
        .find(|plugin| plugin.manifest.id == "hermes")
        .unwrap();
    assert_eq!(hermes.manifest.name, "My Hermes");
    assert!(!hermes.entry_script.is_empty());
    let openrouter = custom
        .iter()
        .find(|plugin| plugin.manifest.id == "openrouter")
        .unwrap();
    assert_eq!(openrouter.manifest.name, "OpenRouter");
    assert!(openrouter.entry_script.is_empty());
    assert!(openrouter.icon_file_path.is_file());
    let discovered = quotabar_core::plugin_engine::discover_plugin_dirs(
        &read.app_data,
        read.resource_dir.as_deref(),
    );
    assert_eq!(discovered["hermes"], dev.join("hermes"));
    // Finish environment mutation before dispatch starts any refresh threads.
    unsafe { std::env::remove_var("QUOTABAR_PLUGINS_DIR") };
    quotabar_core::engine_bridge::configure_once(&read.app_data);
    assert_eq!(
        super::read::run_with_paths(&read, Some("hermes"), true, false).unwrap(),
        0
    );
    assert!(quotabar_core::engine_bridge::serves("openrouter"));
    assert!(!quotabar_core::engine_bridge::serves("zai"));
    println!("metadata cases completed");
}
