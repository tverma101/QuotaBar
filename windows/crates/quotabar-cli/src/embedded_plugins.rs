//! Same plugin set as `src-tauri/resources/bundled_plugins` (from `plugins/` at build time).
//! Used when no resource dir / empty install so `cargo install` and minimal builds still discover providers.

use include_dir::{include_dir, Dir};
use std::fs;
use std::io;
use std::path::Path;

static PLUGINS_ROOT: Dir<'_> = include_dir!("$OUT_DIR/bundled_plugins");

pub fn load_inventory(
    app_data: &Path,
    resource_dir: Option<&Path>,
) -> Vec<quotabar_core::plugin_engine::manifest::LoadedPlugin> {
    use quotabar_core::plugin_engine;
    let (_, mut plugins) = plugin_engine::initialize_plugins(app_data, resource_dir);
    // Refresh embedded files after CLI updates, and preserve the empty-install fallback
    // even when a resource directory exists but its bundle is missing.
    if resource_dir.is_none() || plugins.is_empty() {
        if let Err(error) = materialize_into_app_data(app_data) {
            log::warn!("embedded plugins: could not unpack to {}: {error}", app_data.display());
        } else {
            plugins = plugin_engine::initialize_plugins(app_data, resource_dir).1;
        }
    }
    plugin_engine::engine_metadata::supplement(app_data, &mut plugins);
    plugins
}

fn materialize_dir(dir: &Dir<'_>, plugins_dest: &Path) -> io::Result<()> {
    for entry in dir.entries() {
        match entry {
            include_dir::DirEntry::File(f) => {
                let rel = f.path();
                let s = rel.to_string_lossy();
                if s.starts_with("mock/")
                    || s.as_ref() == "mock"
                    || s.ends_with(".test.js")
                    || s.ends_with("test-helpers.js")
                    || s.ends_with(".md")
                {
                    continue;
                }
                let out = plugins_dest.join(rel);
                // Keep the on-disk copy in sync after a CLI update without
                // rewriting unchanged plugin files on every launch.
                if fs::read(&out)
                    .map(|existing| existing.as_slice() == f.contents())
                    .unwrap_or(false)
                {
                    continue;
                }
                if let Some(parent) = out.parent() {
                    fs::create_dir_all(parent)?;
                }
                fs::write(out, f.contents())?;
            }
            include_dir::DirEntry::Dir(d) => {
                if d.path() == Path::new("mock") {
                    continue;
                }
                materialize_dir(d, plugins_dest)?;
            }
        }
    }
    Ok(())
}

/// Writes embedded plugins into `app_data/plugins` (excluding `mock`).
pub fn materialize_into_app_data(app_data: &Path) -> io::Result<()> {
    let dest = app_data.join("plugins");
    fs::create_dir_all(&dest)?;
    materialize_dir(&PLUGINS_ROOT, &dest)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn materialize_refreshes_changed_embedded_plugin_files() {
        let dir = std::env::temp_dir().join(format!(
            "quotabar-cli-embedded-plugins-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("clock")
                .as_nanos()
        ));
        materialize_into_app_data(&dir).expect("materialize embedded plugins");
        let manifest = dir.join("plugins/claude/plugin.json");
        let original = fs::read(&manifest).expect("staged claude manifest");
        fs::write(&manifest, b"stale").expect("overwrite manifest");
        materialize_into_app_data(&dir).expect("refresh embedded plugins");
        assert_eq!(fs::read(&manifest).expect("refresh manifest"), original);
        assert!(!dir.join("plugins/mock").exists());
        let _ = fs::remove_dir_all(&dir);
    }
}
