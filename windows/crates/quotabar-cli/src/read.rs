use anyhow::{Context, Result};
use chrono::Utc;
use quotabar_core::limits_export::{limits_from_snapshots, probe_limits_error, LimitsError};
use quotabar_core::provider_accounts::{self, ProviderAccountContext};
use quotabar_core::usage_snapshot::{read_cache, CachedPluginSnapshot, PluginSelection};
use quotabar_core::plugin_engine;
use std::collections::BTreeMap;

pub fn run(provider: Option<&str>, force: bool, diagnose: bool) -> Result<i32> {
    let paths = super::resolve_install_paths()?;
    run_with_paths(&paths, provider, force, diagnose)
}

pub(super) fn run_with_paths(
    paths: &quotabar_core::paths::CliPaths,
    provider: Option<&str>,
    force: bool,
    diagnose: bool,
) -> Result<i32> {
    let mut snapshots = match read_cache(&paths.app_data) {
        Ok(snapshots) => snapshots,
        // A forced refresh replaces every value, so a damaged cache must not block it.
        Err(error) if force => {
            eprintln!("quotabar-cli: Ignoring the unreadable usage cache: {error}");
            Default::default()
        }
        Err(error) => return Err(error).context("Could not read the app usage cache. Try again with --force"),
    };
    let selection = PluginSelection::read(&paths.app_data).context("Could not read app settings")?;
    let mut plugins = plugin_engine::discover_plugin_dirs(&paths.app_data, paths.resource_dir.as_deref());
    if plugins.is_empty() {
        super::embedded_plugins::materialize_into_app_data(&paths.app_data)?;
        plugins = plugin_engine::discover_plugin_dirs(&paths.app_data, paths.resource_dir.as_deref());
    }
    if plugins.is_empty() && plugin_engine::engine_metadata::selected_ids().next().is_none() {
        anyhow::bail!("No providers found. {}", quotabar_core::paths::plugins_empty_diagnostic(
            &paths.resource_resolution
        ));
    }

    let mut known = plugins.keys().cloned().collect::<Vec<_>>();
    known.extend(plugin_engine::engine_metadata::selected_ids().map(str::to_owned));
    known.sort();
    known.dedup();
    let provider = provider.map(str::to_ascii_lowercase);
    let ids = selection.matching_ids(&known, provider.as_deref());
    if let (Some(provider), true) = (provider, ids.is_empty()) {
        eprintln!("quotabar-cli: Unknown provider: {provider}");
        return Ok(2);
    }

    let interrupt = super::register_batch_interrupt_flag()?;
    let mut errors = Vec::new();
    let mut accounts = None;
    let mut loaded_plugins = BTreeMap::new();
    let mut refresh_timed_out = false;
    for id in &ids {
        super::exit_if_batch_interrupted(&interrupt);
        if !force && snapshots.get(id).is_some_and(|s| !s.is_stale(Utc::now())) {
            continue;
        }
        if refresh_timed_out {
            errors.push(LimitsError {
                provider_id: id.clone(),
                message: "Refresh skipped because the previous probe timed out.".into(),
            });
            continue;
        }
        let base_id = selection.base_id(id);
        if !loaded_plugins.contains_key(base_id) {
            let plugin = load_provider(
                &paths.app_data, base_id, plugins.get(base_id).map(|dir| dir.as_path()),
            );
            match plugin {
                Ok(plugin) => {
                    loaded_plugins.insert(base_id, plugin);
                }
                Err(error) => {
                    log::error!("[cli:{id}] could not load provider: {error:#}");
                    errors.push(LimitsError {
                        provider_id: id.clone(),
                        message: "Could not load the provider plugin.".into(),
                    });
                    continue;
                }
            }
        }
        let plugin = &loaded_plugins[base_id];
        let store = accounts.get_or_insert_with(|| provider_accounts::load_store(&paths.app_data));
        let Ok(store) = store else {
            errors.push(LimitsError {
                provider_id: id.clone(),
                message: "Could not read configured provider accounts.".into(),
            });
            continue;
        };
        let saved_account = store.accounts.get(id).filter(|entry| entry.base_provider_id == base_id);
        let credential = saved_account.filter(|entry| !entry.credential.is_empty())
            .map(|entry| entry.credential.clone());
        let codex_home = saved_account.and_then(|account| account.codex_home.clone());
        if id != base_id && credential.is_none() && codex_home.is_none() {
            errors.push(LimitsError {
                provider_id: id.clone(),
                message: "This account has no independently configured credentials.".into(),
            });
            continue;
        }
        let label = selection.provider_instances.get(id).map(|instance| instance.label.as_str())
            .or_else(|| saved_account.map(|account| account.label.as_str()));
        let account = ProviderAccountContext {
            instance_id: id.clone(),
            base_provider_id: base_id.to_string(),
            label: label.unwrap_or_default().to_string(),
            credential,
            codex_home,
            store_path: Some(provider_accounts::store_path(&paths.app_data)),
        };
        let attempt = super::batch_probe::run_account_probe_with_timeout(
            plugin, &paths.app_data, env!("CARGO_PKG_VERSION"), Some(&interrupt), Some(account),
        );
        refresh_timed_out = attempt.timed_out;
        let output = attempt.output;
        if let Some(message) = probe_limits_error(&output) {
            errors.push(LimitsError { provider_id: id.clone(), message: message.to_string() });
        } else if output.provider_id == *id {
            if !matches!(attempt.account_probe.with_current(|| {
                snapshots.insert(id.clone(), CachedPluginSnapshot::from_output(output, Utc::now()));
            }), Ok(Some(()))) {
                log::warn!("[cli:{id}] account changed or could not be checked before quota acceptance");
                errors.push(LimitsError { provider_id: id.clone(),
                    message: "Account setup changed or couldn't be checked. Select the account and refresh again.".into() });
            }
        } else {
            errors.push(LimitsError {
                provider_id: id.clone(),
                message: "The probe returned a different provider identity.".into(),
            });
        }
    }

    let now = Utc::now();
    let selected = ids.iter().filter_map(|id| snapshots.get(id));
    let mut failed = !errors.is_empty();
    for error in &errors {
        eprintln!("quotabar-cli: {}: {}", error.provider_id, error.message);
    }
    if diagnose {
        let mut findings = Vec::new();
        for error in &errors {
            findings.push(serde_json::json!({
                "providerId": error.provider_id,
                "severity": "error",
                "message": error.message,
            }));
        }
        for snapshot in selected.clone() {
            for message in snapshot.warning.as_deref().into_iter().chain(
                snapshot.is_stale(now).then_some("Live quota data is stale."),
            ) {
                findings.push(serde_json::json!({
                    "providerId": snapshot.provider_id,
                    "severity": "warning",
                    "message": message,
                }));
            }
        }
        failed = !findings.is_empty();
        let diagnostics: BTreeMap<_, _> = selected.map(|snapshot| (
            &snapshot.provider_id,
            serde_json::json!({
                "snapshot": snapshot,
                "expiresAt": snapshot.expires_at().map(|date| date.to_rfc3339()),
                "stale": snapshot.is_stale(now),
                "quotaAgeSeconds": snapshot.fetched_at()
                    .map(|date| now.signed_duration_since(date).num_seconds().max(0)),
            }),
        )).collect();
        println!("{}", serde_json::to_string_pretty(&serde_json::json!({
            "schema": "quotabar.windows.diagnostics.v1",
            "generatedAt": now.to_rfc3339(),
            "providers": diagnostics,
            "findings": findings,
            "errors": errors,
        }))?);
    } else {
        let limits = limits_from_snapshots(selected, errors, now);
        println!("{}", serde_json::to_string_pretty(&limits)?);
    }
    Ok(if failed { 4 } else { 0 })
}

fn load_provider(
    app_data: &std::path::Path, id: &str, disk: Option<&std::path::Path>,
) -> Result<plugin_engine::manifest::LoadedPlugin> {
    if let Some(dir) = disk {
        let result = plugin_engine::manifest::load_single_plugin(dir)
            .map_err(|error| anyhow::anyhow!("{error}"))
            .and_then(|plugin| {
                anyhow::ensure!(plugin.manifest.id == id, "Provider identity did not match");
                Ok(plugin)
            })
            .with_context(|| format!("Could not load provider {id} at {}", dir.display()));
        match result {
            Ok(plugin) => return Ok(plugin),
            Err(error) if !quotabar_core::engine_bridge::serves(id) => return Err(error),
            Err(error) => log::error!("[cli:{id}] disk metadata unavailable: {error:#}"),
        }
    }
    plugin_engine::engine_metadata::load(app_data, id)
}
