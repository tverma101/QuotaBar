//! QuotaBar CLI — same plugin engine as the desktop app.
//! Fork: https://github.com/tverma101/QuotaBar · Upstream OpenUsage: https://github.com/robinebers/openusage

mod batch_probe;
mod cli_width;
mod config;
mod custom_provider;
mod customize;
mod cursor_token_usage;
mod daemon;
mod embedded_plugins;
mod history;
mod panic_hook;
mod read;
mod reset_display;
mod triage;
mod tui;

use anyhow::{bail, Context, Result};
use chrono::Utc;
use clap::{Parser, Subcommand, ValueEnum};
use quotabar_core::paths::{self as cu_paths, ResourceDirResolution};
use quotabar_core::plugin_engine::runtime::{MetricLine, PluginOutput, ProgressFormat};
use quotabar_core::plugin_engine::{self, manifest::LoadedPlugin};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use tabled::settings::object::Columns;
use tabled::settings::{Modify, Style, Width};
use tabled::{Table, Tabled};

use crate::cli_width::CliTableLayout;
use crate::config::CliConfig;
use crate::reset_display::format_resets_at_for_display;
use crate::tui::view_model::NormalizedMetricsMapper;

#[derive(Parser)]
#[command(name = "quotabar-cli")]
#[command(version = env!("CARGO_PKG_VERSION"))]
#[command(about = "QuotaBar — AI subscription usage from the terminal")]
#[command(
    after_long_help = "NOTE: --daemon runs background polling only and cannot be combined with a subcommand. For advanced daemon options use: quotabar-cli daemon --help"
)]
struct Cli {
    #[command(subcommand)]
    command: Option<Commands>,

    /// Config file path (default: ~/.config/quotabar/config.toml)
    #[arg(long, global = true, value_name = "PATH")]
    config: Option<PathBuf>,

    /// Theme: dark | light | btop-rainbow | auto
    #[arg(long, global = true)]
    theme: Option<String>,

    /// Override probe refresh interval (seconds)
    #[arg(long, global = true)]
    refresh_sec: Option<u64>,

    /// Disable mouse capture in the TUI
    #[arg(long, global = true)]
    no_mouse: bool,

    /// Background polling + desktop notifications only (no TUI). Cannot be used with a subcommand.
    #[arg(long, global = true)]
    daemon: bool,

    /// Output JSON instead of tables (for scripts)
    #[arg(long, global = true)]
    json: bool,

    /// No ANSI colors
    #[arg(long, global = true)]
    plain: bool,

    /// Show plugin host WARN/ERROR logs on stderr (default: hidden for dashboard)
    #[arg(long, global = true)]
    verbose: bool,

    /// Skip real plugin probes; use demo data (TUI input / layout test). Also: `dashboard --no-probe`.
    #[arg(long, global = true)]
    no_probe: bool,

    /// Skip the interactive provider checkbox screen; load all discovered providers (or those from CLI args) immediately.
    #[arg(long, global = true)]
    no_picker: bool,
}

#[derive(Subcommand)]
enum DesktopSettingsCommand {
    /// List settings available from the CLI.
    List,
    /// Show a setting such as token-speed-model-limit.
    Get { id: String },
    /// Set token-speed-model-limit to 3, 4, 5, 10 or 20.
    Set { id: String, value: String },
}

#[derive(Subcommand)]
enum Commands {
    /// Register custom providers and record measured responses for Token Speed.
    Provider {
        #[command(subcommand)]
        command: custom_provider::ProviderCommand,
    },
    /// Inspect or set additional local history folders.
    Scan { #[command(subcommand)] command: ScanCommand },
    /// Customize providers and metrics in the desktop app, using IDs from list and show.
    #[command(after_help = "list\nshow <provider-id>\nenable <provider-id>\ndisable <provider-id>\nmenu-bar <provider-id> <show|hide>\nmetric <metric-id> <show|hide|always|on-demand|pin|unpin>")]
    Customize { args: Vec<String> },
    /// Inspect or change settings in the desktop app.
    Settings { #[command(subcommand)] command: DesktopSettingsCommand },
    /// Save the facts a coding agent needs to diagnose QuotaBar on this computer. Sends nothing.
    Triage {
        /// Print the file instead of saving it
        #[arg(long)]
        print: bool,
    },
    /// List providers and probe current usage (table)
    List {
        /// Plugin ids (e.g. cursor). If empty, lists all.
        plugin_ids: Vec<String>,
    },
    /// One-shot JSON probe (use --human for legacy table output)
    Probe {
        /// Plugin ids (e.g. cursor, claude). If empty, probes all.
        plugin_ids: Vec<String>,
        /// Print human-readable tables instead of JSON
        #[arg(long)]
        human: bool,
    },
    /// Machine-readable limits JSON (`quotabar.limits.v1`) from a live probe
    Limits {
        /// Plugin ids (e.g. cursor, claude). If empty, probes all.
        plugin_ids: Vec<String>,
    },
    /// Read enabled provider limits from fresh tray snapshots, or refresh stale data
    Read {
        /// Exact provider instance ID or provider family
        provider: Option<String>,
        /// Refresh even if the cached snapshot is fresh
        #[arg(long)]
        force: bool,
        /// Include normalized snapshots, freshness, warnings and errors
        #[arg(long)]
        diagnose: bool,
    },
    /// Full-screen btop-style dashboard (default if no subcommand)
    #[command(visible_alias = "tui")]
    Dashboard {
        /// Plugin ids (e.g. cursor). If empty, probes all.
        plugin_ids: Vec<String>,
    },
    /// Export usage snapshots as JSON or CSV (live probe, or read prior JSONL history)
    Export {
        #[arg(long, value_enum, default_value_t = ExportFormat::Json)]
        format: ExportFormat,
        #[arg(long)]
        from_file: Option<std::path::PathBuf>,
        plugin_ids: Vec<String>,
    },
    /// Cursor per-model token usage (CSV export). Same data source as [cstats](https://github.com/robinebers/cstats); other providers are not supported.
    #[command(name = "usage-stats", visible_alias = "cstats")]
    UsageStats {
        /// Only `cursor` is implemented (token CSV export).
        #[arg(long, default_value = "cursor")]
        provider: String,
        #[arg(short = 's', long)]
        since: Option<String>,
        #[arg(short = 'u', long)]
        until: Option<String>,
        #[arg(short = 'g', long, default_value = "model")]
        group: String,
        #[arg(short = 'o', long, default_value = "summary")]
        output: String,
    },
    /// Poll in background and notify when usage is high (advanced; see also global --daemon)
    Daemon {
        #[arg(long)]
        detach: bool,
        #[arg(long, hide = true)]
        child: bool,
        #[arg(long, default_value_t = 30)]
        interval_sec: u64,
        #[arg(long, default_value_t = 85.0)]
        threshold_percent: f64,
        #[arg(long, default_value_t = 3600)]
        cooldown_sec: u64,
        #[arg(long)]
        log_file: Option<PathBuf>,
        plugin_ids: Vec<String>,
    },
}

#[derive(Subcommand)]
enum ScanCommand {
    /// List or replace the additional Muse Code sessions folders. `set` alone clears the list.
    MuseFolders { #[command(subcommand)] command: Option<MuseFoldersCommand> },
}

#[derive(Subcommand)]
enum MuseFoldersCommand { Set { paths: Vec<String> } }

#[derive(Clone, Copy, Debug, Default, ValueEnum)]
enum ExportFormat {
    #[default]
    Json,
    Csv,
}

/// Match dashboard behavior: hide `log` / plugin-host WARN+ERROR on stderr unless `--verbose`.
fn apply_cli_log_policy(verbose: bool) {
    if !verbose {
        log::set_max_level(log::LevelFilter::Off);
    }
}

/// Alphabetical by provider `id` (stable, matches probe order when listing all).
fn sort_list_rows_by_id(rows: &mut Vec<ListUsageRow>) {
    rows.sort_by(|a, b| a.id.cmp(&b.id));
}

/// Resolve provider ids to loaded plugins in the order the user named them.
/// Returns the first id that names no loaded plugin.
/// The Antigravity CLI shares one combined provider with the Antigravity app.
fn canonical_plugin_id(id: &str) -> &str {
    if id == "antigravity-cli" { "antigravity" } else { id }
}

/// Drops the combined Antigravity provider when Settings turned its history off.
fn retain_scannable(selected: &mut Vec<&LoadedPlugin>, app_data: &std::path::Path) {
    selected.retain(|plugin| combined_scan_allowed(app_data, &plugin.manifest.id, false));
}

fn select_plugins<'a>(
    plugins: &'a [LoadedPlugin],
    plugin_ids: &[String],
) -> std::result::Result<Vec<&'a LoadedPlugin>, String> {
    if plugin_ids.is_empty() {
        return Ok(plugins.iter().collect());
    }
    let mut out = Vec::with_capacity(plugin_ids.len());
    for id in plugin_ids {
        let canonical_id = canonical_plugin_id(id);
        match plugins.iter().find(|plugin| plugin.manifest.id == canonical_id) {
            // Both Antigravity ids name one combined provider: probe it once.
            Some(plugin)
                if canonical_id == "antigravity"
                    && out.iter().any(|p: &&LoadedPlugin| p.manifest.id == canonical_id) => {}
            Some(plugin) => out.push(plugin),
            None => return Err(id.clone()),
        }
    }
    Ok(out)
}

fn exit_unknown_plugin(id: &str) -> ! {
    eprintln!("quotabar-cli: Unknown plugin id: {id}");
    std::process::exit(2);
}

    /// SIGINT/SIGTERM flag for batch commands (`list` / `probe` / live `export`) — checked between probes.
    fn register_batch_interrupt_flag() -> Result<Arc<AtomicBool>> {
        use signal_hook::consts::signal::SIGINT;
        use signal_hook::flag as signal_flag;

        let flag = Arc::new(AtomicBool::new(false));
        signal_flag::register(SIGINT, Arc::clone(&flag)).context("register SIGINT for batch command")?;
        #[cfg(unix)]
        {
            use signal_hook::consts::signal::SIGTERM;
            signal_flag::register(SIGTERM, Arc::clone(&flag)).context("register SIGTERM for batch command")?;
        }
        Ok(flag)
    }

    fn exit_if_batch_interrupted(flag: &Arc<AtomicBool>) {
        if flag.load(Ordering::SeqCst) {
            eprintln!("\nquotabar-cli: interrupted");
            std::process::exit(130);
        }
    }

    fn main() -> Result<()> {
        panic_hook::install();
        let cli = Cli::parse();
        // Ignore SIGTSTP / SIGTTIN / SIGTTOU for every command (long probes, IDE terminals, bash
        // `[1]+ Stopped`, etc.) — same idea as the interactive dashboard.
        tui::ignore_sigtstp();
        env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("warn")).init();
        if let Some(app_data) = cu_paths::app_data_dir() {
            quotabar_core::engine_bridge::configure_once(&app_data);
        }
        let plain = cli.plain;

        if cli.daemon && cli.command.is_some() {
            bail!(
                "--daemon cannot be used with a subcommand. \
                Run `quotabar-cli --daemon` alone, or use `quotabar-cli daemon` for advanced options."
            );
        }

        if let Some(Commands::Scan { command: ScanCommand::MuseFolders { command } }) = &cli.command {
            let home = dirs::home_dir().context("Could not find your home directory")?;
            let paths = match command {
                Some(MuseFoldersCommand::Set { paths }) => quotabar_core::muse_history::set_directories(&home, paths)?,
                None => quotabar_core::muse_history::directories(&home)?,
            };
            println!("{}", serde_json::to_string(&paths)?);
            return Ok(());
        }
        if let Some(Commands::Settings { command }) = &cli.command {
            let args = match command {
                DesktopSettingsCommand::List => vec!["settings-list".to_owned()],
                DesktopSettingsCommand::Get { id } => vec!["settings-get".to_owned(), id.clone()],
                DesktopSettingsCommand::Set { id, value } => {
                    vec!["settings-set".to_owned(), id.clone(), value.clone()]
                }
            };
            return customize::run(&args);
        }
        if let Some(Commands::Triage { print }) = &cli.command {
            return triage::run(*print);
        }
        if let Some(Commands::Customize { args }) = &cli.command {
            return customize::run(args);
        }
        if let Some(Commands::Provider { command }) = cli.command.as_ref() {
            return custom_provider::run(command);
        }
        if let Some(Commands::Read { provider, force, diagnose }) = &cli.command {
            apply_cli_log_policy(cli.verbose);
            let code = match read::run(provider.as_deref(), *force, *diagnose) {
                Ok(code) => code,
                Err(err) => {
                    eprintln!("quotabar-cli: {err:#}");
                    4
                }
            };
            if code != 0 {
                std::process::exit(code);
            }
            return Ok(());
        }

        if let Some(Commands::UsageStats {
            ref provider,
            ref since,
            ref until,
            ref group,
            ref output,
        }) = &cli.command
        {
            apply_cli_log_policy(cli.verbose);
            cursor_token_usage::run_usage_stats(cursor_token_usage::UsageStatsArgs {
                provider: provider.clone(),
                since: since.clone(),
                until: until.clone(),
                group: group.clone(),
                output: output.clone(),
                json: cli.json,
            })?;
            return Ok(());
        }

        let cu_paths::CliPaths {
            app_data,
            resource_dir,
            resource_resolution,
        } = resolve_install_paths()?;

        let version = env!("CARGO_PKG_VERSION").to_string();
        let (_plugin_dir, mut plugins) =
            plugin_engine::initialize_plugins(&app_data, resource_dir.as_deref());
        // Without a resource directory, embedded plugins are the only bundled
        // source, so refresh them after a CLI update even when older copies
        // already exist in app_data. Keep the empty-install fallback too.
        if resource_dir.is_none() || plugins.is_empty() {
            if let Err(e) = embedded_plugins::materialize_into_app_data(&app_data) {
                log::warn!("embedded plugins: could not unpack to {}: {e}", app_data.display());
            } else {
                let (_p2, p2) =
                    plugin_engine::initialize_plugins(&app_data, resource_dir.as_deref());
                plugins = p2;
            }
        }
        let plugins = Arc::new(plugins);

        let config_path = CliConfig::resolve_path(cli.config.clone());
        let mut cfg = CliConfig::load_from_path(&config_path);
        cfg = cfg.merge_cli_overrides(cli.theme.as_deref(), cli.refresh_sec, cli.no_mouse);

        if cli.daemon {
            if plugins.is_empty() {
                bail!(
                    "No plugins discovered; nothing to watch.\n{}",
                    cu_paths::plugins_empty_diagnostic(&resource_resolution)
                );
            }
            return run_global_daemon(app_data, version, Arc::clone(&plugins), cli.verbose);
        }

        match cli.command {
            None => {
                run_dashboard_cmd(
                    &cli,
                    &cfg,
                    &config_path,
                    &[],
                    &app_data,
                    &version,
                    &plugins,
                    &resource_resolution,
                )?;
            }
            Some(Commands::Read { .. } | Commands::UsageStats { .. } | Commands::Triage { .. } | Commands::Customize { .. } | Commands::Settings { .. } | Commands::Scan { .. } | Commands::Provider { .. }) => {
                unreachable!("handled before plugin load")
            }
            Some(Commands::Dashboard { ref plugin_ids }) => {
                run_dashboard_cmd(
                    &cli,
                    &cfg,
                    &config_path,
                    plugin_ids,
                    &app_data,
                    &version,
                    &plugins,
                    &resource_resolution,
                )?;
            }
            Some(Commands::List { ref plugin_ids }) => {
                run_list_cmd(
                    &cli,
                    &cfg,
                    plugin_ids,
                    &app_data,
                    &version,
                    &plugins,
                    plain,
                    &resource_resolution,
                )?;
            }
            Some(Commands::Probe {
                ref plugin_ids,
                human,
            }) => {
                run_probe_cmd(
                    plugin_ids,
                    human,
                    &app_data,
                    &version,
                    &plugins,
                    plain,
                    cli.verbose,
                    &resource_resolution,
                )?;
            }
            Some(Commands::Limits { ref plugin_ids }) => {
                run_limits_cmd(
                    plugin_ids,
                    &app_data,
                    &version,
                    &plugins,
                    plain,
                    cli.verbose,
                    &resource_resolution,
                )?;
            }
            Some(Commands::Export {
                format: export_fmt,
                ref from_file,
                ref plugin_ids,
            }) => {
                run_export_cmd(
                    export_fmt,
                    from_file.clone(),
                    plugin_ids.clone(),
                    &app_data,
                    &version,
                    &plugins,
                    cli.verbose,
                    &resource_resolution,
                )?;
            }
        Some(Commands::Daemon {
            detach,
            child,
            interval_sec,
            threshold_percent,
            cooldown_sec,
            ref log_file,
            ref plugin_ids,
        }) => {
            apply_cli_log_policy(cli.verbose);
            if detach && !child {
                if plugins.is_empty() {
                    bail!(
                        "No plugins discovered; nothing to watch.\n{}",
                        cu_paths::plugins_empty_diagnostic(&resource_resolution)
                    );
                }
                if let Err(id) = select_plugins(plugins.as_slice(), plugin_ids) {
                    exit_unknown_plugin(&id);
                }
                daemon::spawn_detached(daemon::SpawnArgs {
                    app_data: app_data.clone(),
                    interval_sec,
                    threshold_percent,
                    cooldown_sec,
                    log_file: log_file.clone(),
                    plugin_ids: plugin_ids.clone(),
                })?;
                return Ok(());
            }
            daemon::run(daemon::RunArgs {
                app_data,
                version,
                plugins: Arc::clone(&plugins),
                interval_sec,
                threshold_percent,
                cooldown_sec,
                log_file: log_file.clone(),
                plugin_ids: plugin_ids.clone(),
                foreground: !child,
            })?;
        }
    }

    Ok(())
}

fn run_global_daemon(
    app_data: PathBuf,
    version: String,
    plugins: Arc<Vec<LoadedPlugin>>,
    verbose: bool,
) -> Result<()> {
    apply_cli_log_policy(verbose);
    daemon::run(daemon::RunArgs {
        app_data,
        version,
        plugins,
        interval_sec: 30,
        threshold_percent: 85.0,
        cooldown_sec: 3600,
        log_file: None,
        plugin_ids: vec![],
        foreground: true,
    })
}

fn combined_scan_allowed(app_data: &std::path::Path, provider: &str, explicit: bool) -> bool {
    quotabar_core::usage_snapshot::combined_antigravity_scan_allowed(app_data, provider, explicit)
}

fn run_dashboard_cmd(
    cli: &Cli,
    cfg: &CliConfig,
    config_path: &PathBuf,
    plugin_ids: &[String],
    app_data: &PathBuf,
    version: &str,
    plugins: &Arc<Vec<LoadedPlugin>>,
    resource_resolution: &ResourceDirResolution,
) -> Result<()> {
    apply_cli_log_policy(cli.verbose);

    let show_picker = !cli.json && !cli.no_picker && !cli.no_probe && plugin_ids.is_empty();
    let selected_indices: Vec<usize> = if plugin_ids.is_empty() {
        (0..plugins.len()).filter(|&idx| show_picker || combined_scan_allowed(app_data, &plugins[idx].manifest.id, false)).collect()
    } else {
        let mut out = Vec::new();
        for id in plugin_ids {
            let canonical_id = canonical_plugin_id(id);
            match plugins.iter().position(|x| x.manifest.id == canonical_id) {
                Some(idx) if canonical_id == "antigravity" && out.contains(&idx) => {}
                Some(idx) => out.push(idx),
                None => exit_unknown_plugin(id),
            }
        }
        out
    };

    if selected_indices.is_empty() {
        eprintln!(
            "No plugins to show.\n{}",
            cu_paths::plugins_empty_diagnostic(resource_resolution)
        );
        return Ok(());
    }

    if cli.json {
        let selected: Vec<&LoadedPlugin> = selected_indices
            .iter()
            .map(|&idx| &plugins[idx])
            .collect();
        let outputs =
            batch_probe::run_probes_parallel(&selected, app_data, version, None, |_, _, _, _| {});
        println!("{}", serde_json::to_string_pretty(&outputs)?);
    } else {
        let tui_debug = cli.verbose || std::env::var_os("QUOTABAR_TUI_DEBUG").is_some();
        tui::run(
            cfg.clone(),
            config_path.clone(),
            app_data.clone(),
            version.to_string(),
            Arc::clone(plugins),
            selected_indices,
            show_picker,
            !plugin_ids.is_empty(),
            cli.no_probe,
            tui_debug,
        )?;
    }
    Ok(())
}

fn run_list_cmd(
    cli: &Cli,
    _cfg: &CliConfig,
    plugin_ids: &[String],
    app_data: &PathBuf,
    version: &str,
    plugins: &Arc<Vec<LoadedPlugin>>,
    plain: bool,
    resource_resolution: &ResourceDirResolution,
) -> Result<()> {
    apply_cli_log_policy(cli.verbose);

    let mut selected = match select_plugins(plugins.as_slice(), plugin_ids) {
        Ok(selected) => selected,
        Err(id) => exit_unknown_plugin(&id),
    };

    if plugin_ids.is_empty() {
        // `--json` only names the plugins; anything that reads history honours the setting.
        if !cli.json {
            retain_scannable(&mut selected, app_data);
        }
        selected.sort_by(|a, b| a.manifest.id.cmp(&b.manifest.id));
    }

    if selected.is_empty() {
        eprintln!(
            "No plugins to list.\n{}",
            cu_paths::plugins_empty_diagnostic(resource_resolution)
        );
        return Ok(());
    }

    if cli.json {
        let names: Vec<_> = selected
            .iter()
            .map(|p| serde_json::json!({"id": p.manifest.id, "name": p.manifest.name}))
            .collect();
        println!("{}", serde_json::to_string_pretty(&names)?);
        return Ok(());
    }

    let interrupt = register_batch_interrupt_flag()?;
    let n = selected.len();
    let tmax = batch_probe::probe_timeout_secs();
    eprintln!(
        "quotabar-cli: probing {n} provider(s)…  (up to {tmax}s each — QUOTABAR_PROBE_TIMEOUT_SEC; Ctrl+C exits; not the TUI — `q` does nothing.)"
    );

    let outputs = batch_probe::run_probes_parallel(
        &selected,
        app_data,
        version,
        Some(&interrupt),
        |done, total, plugin, _| {
            eprintln!("quotabar-cli:   [{done}/{total}] {} done", plugin.manifest.id);
        },
    );

    let mut rows: Vec<ListUsageRow> = Vec::with_capacity(selected.len());
    for (p, out) in selected.iter().zip(&outputs) {
        let m = NormalizedMetricsMapper::from_output(out);
        // Surface probe failures on stderr and do not present them as 0% usage.
        let probe_error = quotabar_core::limits_export::probe_error_message(out);
        if let Some(message) = probe_error {
            eprintln!("quotabar-cli: {}: {message}", p.manifest.id);
        }

        let mut input_s = m
            .input_tokens
            .map(|n| n.to_string())
            .unwrap_or_else(|| "—".into());
        let mut output_s = m
            .output_tokens
            .map(|n| n.to_string())
            .unwrap_or_else(|| "—".into());
        let mut cost_s = m
            .cost
            .map(|c| format!("{:.2}", c))
            .unwrap_or_else(|| "—".into());

        if p.manifest.id == "cursor" || p.manifest.id == "cursor-nightly" {
            if let Some(mtd) =
                cursor_token_usage::fetch_cursor_month_to_date_totals_for_plugin(&p.manifest.id)
            {
                input_s = cursor_token_usage::format_token_count(mtd.input_tokens);
                output_s = cursor_token_usage::format_token_count(mtd.output_tokens);
                cost_s = format!("{:.2}", mtd.cost_usd);
            }
        }

        rows.push(ListUsageRow {
            id: p.manifest.id.clone(),
            name: p.manifest.name.clone(),
            primary: if probe_error.is_some() {
                "error".into()
            } else {
                format!("{:.0}%", m.primary_percent)
            },
            quota: m
                .list_quota_summary
                .clone()
                .unwrap_or_else(|| "—".into()),
            input: input_s,
            output: output_s,
            cost: cost_s,
        });
    }

    sort_list_rows_by_id(&mut rows);

    if !plain {
        print_banner(plain);
    }
    print_list_table_responsive(&rows);
    Ok(())
}

fn print_list_table_responsive(rows: &[ListUsageRow]) {
    let w = cli_width::terminal_width();
    match cli_width::list_layout_for_width(w) {
        CliTableLayout::Stacked => print_list_stacked(rows, w as usize),
        CliTableLayout::Full => {
            let mut table = Table::new(rows);
            table.with(Style::rounded());
            println!("{table}");
        }
        // Kept for exhaustive match; list_layout_for_width only returns Stacked | Full.
        CliTableLayout::Compact => print_list_stacked(rows, w as usize),
    }
}

fn print_list_stacked(rows: &[ListUsageRow], term_width: usize) {
    let text_w = term_width.saturating_sub(4).max(20);
    let rule_len = (term_width.saturating_sub(2)).clamp(12, 72);
    let rule: String = std::iter::repeat('-').take(rule_len).collect();
    for (i, r) in rows.iter().enumerate() {
        if i > 0 {
            println!("{rule}");
        }
        println!("{}  ·  {}  ·  primary {}", r.id, r.name, r.primary);
        if r.quota != "—" {
            let block = format!("Quota: {}", r.quota);
            for line in cli_width::wrap_plain(&block, text_w).lines() {
                println!("  {line}");
            }
        } else {
            println!("  Quota: —");
        }
        println!(
            "  input: {}  output: {}  cost: {}",
            r.input, r.output, r.cost
        );
        println!();
    }
}

fn run_probe_cmd(
    plugin_ids: &[String],
    human: bool,
    app_data: &PathBuf,
    version: &str,
    plugins: &Arc<Vec<LoadedPlugin>>,
    plain: bool,
    verbose: bool,
    resource_resolution: &ResourceDirResolution,
) -> Result<()> {
    apply_cli_log_policy(verbose);

    let mut selected = match select_plugins(plugins.as_slice(), plugin_ids) {
        Ok(selected) => selected,
        Err(id) => exit_unknown_plugin(&id),
    };
    if plugin_ids.is_empty() {
        retain_scannable(&mut selected, app_data);
    }

    if selected.is_empty() {
        eprintln!(
            "No plugins to probe.\n{}",
            cu_paths::plugins_empty_diagnostic(resource_resolution)
        );
        return Ok(());
    }

    let interrupt = register_batch_interrupt_flag()?;
    let n = selected.len();
    let tmax = batch_probe::probe_timeout_secs();
    eprintln!(
        "quotabar-cli: probing {n} provider(s)…  (up to {tmax}s each — QUOTABAR_PROBE_TIMEOUT_SEC; Ctrl+C exits; not the TUI — `q` does nothing.)"
    );

    let outputs = batch_probe::run_probes_parallel(
        &selected,
        app_data,
        version,
        Some(&interrupt),
        |done, total, plugin, _| {
            eprintln!("quotabar-cli:   [{done}/{total}] {} done", plugin.manifest.id);
        },
    );

    if human {
        print_banner(plain);
        for out in &outputs {
            print_plugin_output(out, plain)?;
        }
    } else {
        println!("{}", serde_json::to_string_pretty(&outputs)?);
    }
    Ok(())
}

fn run_limits_cmd(
    plugin_ids: &[String],
    app_data: &PathBuf,
    version: &str,
    plugins: &Arc<Vec<LoadedPlugin>>,
    plain: bool,
    verbose: bool,
    resource_resolution: &ResourceDirResolution,
) -> Result<()> {
    let _ = plain;
    apply_cli_log_policy(verbose);

    let mut selected = match select_plugins(plugins.as_slice(), plugin_ids) {
        Ok(selected) => selected,
        Err(id) => exit_unknown_plugin(&id),
    };
    if plugin_ids.is_empty() {
        retain_scannable(&mut selected, app_data);
    }

    if selected.is_empty() {
        eprintln!(
            "No plugins to probe.\n{}",
            cu_paths::plugins_empty_diagnostic(resource_resolution)
        );
        return Ok(());
    }

    let interrupt = register_batch_interrupt_flag()?;
    let n = selected.len();
    let tmax = batch_probe::probe_timeout_secs();
    eprintln!(
        "quotabar-cli: probing {n} provider(s) for limits…  (up to {tmax}s each — QUOTABAR_PROBE_TIMEOUT_SEC)"
    );

    let outputs = batch_probe::run_probes_parallel(
        &selected,
        app_data,
        version,
        Some(&interrupt),
        |done, total, plugin, _| {
            eprintln!("quotabar-cli:   [{done}/{total}] {} done", plugin.manifest.id);
        },
    );

    let doc = quotabar_core::limits_export::limits_from_plugin_outputs(&outputs);
    println!("{}", serde_json::to_string_pretty(&doc)?);
    Ok(())
}

fn run_export_cmd(
    export_fmt: ExportFormat,
    from_file: Option<std::path::PathBuf>,
    plugin_ids: Vec<String>,
    app_data: &PathBuf,
    version: &str,
    plugins: &Arc<Vec<LoadedPlugin>>,
    verbose: bool,
    resource_resolution: &ResourceDirResolution,
) -> Result<()> {
    apply_cli_log_policy(verbose);

    let mut records = if let Some(ref path) = from_file {
        history::read_jsonl(path)?
    } else {
        let mut selected = match select_plugins(plugins.as_slice(), &plugin_ids) {
            Ok(selected) => selected,
            Err(id) => exit_unknown_plugin(&id),
        };
        if plugin_ids.is_empty() {
            retain_scannable(&mut selected, app_data);
        }
        if selected.is_empty() {
            eprintln!(
                "No plugins to export.\n{}",
                cu_paths::plugins_empty_diagnostic(resource_resolution)
            );
            return Ok(());
        }
        let interrupt = register_batch_interrupt_flag()?;
        let n = selected.len();
        let tmax = batch_probe::probe_timeout_secs();
        eprintln!(
            "quotabar-cli: exporting live probe for {n} provider(s)…  (up to {tmax}s each — QUOTABAR_PROBE_TIMEOUT_SEC; Ctrl+C exits.)"
        );
        let outputs = batch_probe::run_probes_parallel(
            &selected,
            app_data,
            version,
            Some(&interrupt),
            |done, total, plugin, _| {
                eprintln!("quotabar-cli:   [{done}/{total}] {} done", plugin.manifest.id);
            },
        );
        let now = Utc::now();
        outputs
            .iter()
            .map(|out| history::record_from_output(out, now))
            .collect()
    };

    if !plugin_ids.is_empty() && from_file.is_some() {
        let ids: std::collections::HashSet<_> = plugin_ids.iter().cloned().collect();
        let combined = ids.contains("antigravity") || ids.contains("antigravity-cli");
        records.retain(|r| ids.contains(&r.provider_id)
            || (combined && matches!(r.provider_id.as_str(), "antigravity" | "antigravity-cli")));
    }

    match export_fmt {
        ExportFormat::Json => println!("{}", serde_json::to_string_pretty(&records)?),
        ExportFormat::Csv => history::print_csv(&records)?,
    }
    Ok(())
}

#[derive(Tabled)]
struct ListUsageRow {
    id: String,
    name: String,
    primary: String,
    #[tabled(rename = "Quota (per model)")]
    quota: String,
    input: String,
    output: String,
    cost: String,
}

#[derive(Tabled, Clone)]
struct LineRowProbe {
    label: String,
    value: String,
}

fn print_banner(plain: bool) {
    if plain {
        println!("QuotaBar CLI {}", env!("CARGO_PKG_VERSION"));
        println!("Fork: https://github.com/tverma101/QuotaBar");
        println!("Upstream OpenUsage (Robin Ebers): https://github.com/robinebers/openusage");
    } else {
        println!(
            "\x1b[1;36mQuotaBar CLI\x1b[0m \x1b[2m{}\x1b[0m",
            env!("CARGO_PKG_VERSION")
        );
        println!("\x1b[2mFork: github.com/tverma101/QuotaBar\x1b[0m");
        println!(
            "\x1b[2mUpstream: OpenUsage by Robin Ebers — github.com/robinebers/openusage\x1b[0m"
        );
        println!();
    }
}

fn print_plugin_output(out: &PluginOutput, plain: bool) -> Result<()> {
    let title = format!("{}  ({})", out.display_name, out.provider_id);
    if plain {
        println!("=== {title} ===");
        if let Some(ref plan) = out.plan {
            println!("Plan: {plan}");
        }
    } else {
        println!("\x1b[1;32m{title}\x1b[0m");
        if let Some(ref plan) = out.plan {
            println!("\x1b[2mPlan:\x1b[0m {plan}");
        }
    }

    let mut rows: Vec<LineRowProbe> = Vec::new();
    for line in &out.lines {
        match line {
            MetricLine::Text {
                label,
                value,
                subtitle,
                ..
            } => {
                let mut v = value.clone();
                if let Some(s) = subtitle {
                    v.push_str(&format!(" ({s})"));
                }
                rows.push(LineRowProbe {
                    label: label.clone(),
                    value: v,
                });
            }
            MetricLine::Progress {
                label,
                used,
                limit,
                format,
                resets_at,
                ..
            } => {
                let pct = if *limit > 0.0 {
                    (used / limit) * 100.0
                } else {
                    0.0
                };
                let mut v = match format {
                    ProgressFormat::Percent => format!("{:.1}% ({:.0} / {:.0})", pct, used, limit),
                    ProgressFormat::Dollars => format!("${:.2} / ${:.2}", used, limit),
                    ProgressFormat::Count { suffix } => {
                        format!("{:.0} / {:.0} {}", used, limit, suffix)
                    }
                };
                if let Some(r) = resets_at {
                    let rel = format_resets_at_for_display(r);
                    if !rel.is_empty() {
                        v.push_str(&format!(" · {rel}"));
                    }
                }
                rows.push(LineRowProbe {
                    label: label.clone(),
                    value: v,
                });
            }
            MetricLine::Badge {
                label,
                text,
                subtitle,
                ..
            } => {
                let mut v = text.clone();
                if let Some(s) = subtitle {
                    v.push_str(&format!(" ({s})"));
                }
                rows.push(LineRowProbe {
                    label: label.clone(),
                    value: v,
                });
            }
            MetricLine::BarChart { .. } => {}
        }
    }

    if !rows.is_empty() {
        print_probe_human_table(&rows);
    }
    println!();
    Ok(())
}

fn print_probe_human_table(rows: &[LineRowProbe]) {
    let w = cli_width::terminal_width();
    let layout = cli_width::layout_for_width(w);
    let wrap = cli_width::probe_value_column_wrap_chars(w);
    match layout {
        CliTableLayout::Stacked => {
            let tw = (w as usize).saturating_sub(2).max(12);
            for row in rows {
                println!("{}:", row.label);
                for line in cli_width::wrap_plain(&row.value, tw).lines() {
                    println!("  {line}");
                }
            }
        }
        CliTableLayout::Compact => {
            let mut table = Table::new(rows);
            table
                .with(Style::modern())
                .with(
                    Modify::new(Columns::single(1)).with(Width::truncate(wrap).suffix("…")),
                );
            println!("{table}");
        }
        CliTableLayout::Full => {
            let mut table = Table::new(rows);
            table
                .with(Style::rounded())
                .with(
                    Modify::new(Columns::single(1))
                        .with(Width::truncate(wrap.max(40).min(120)).suffix("…")),
                );
            println!("{table}");
        }
    }
}

fn resolve_install_paths() -> Result<cu_paths::CliPaths> {
    cu_paths::resolve_cli_paths().map_err(|e| match e {
        cu_paths::PathsError::NoAppDataDir => anyhow::anyhow!(
            "Could not resolve application data directory (e.g. HOME / XDG_DATA_HOME, or Windows AppData). \
             Setting QUOTABAR_RESOURCES does not fix this."
        ),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn both_antigravity_ids_select_the_combined_provider_once() {
        let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../plugins");
        let plugins: Vec<LoadedPlugin> = vec![
            quotabar_core::plugin_engine::engine_providers::get("antigravity").expect("engine antigravity"),
            quotabar_core::plugin_engine::manifest::load_single_plugin(&root.join("mock")).expect("load mock"),
        ];
        let ids = ["antigravity-cli", "mock", "antigravity"].map(String::from);
        let selected = select_plugins(&plugins, &ids).expect("known ids");
        let names: Vec<_> = selected.iter().map(|p| p.manifest.id.as_str()).collect();
        assert_eq!(names, ["antigravity", "mock"]);
        assert_eq!(select_plugins(&plugins, &["nope".to_string()]).unwrap_err(), "nope");
    }
}
