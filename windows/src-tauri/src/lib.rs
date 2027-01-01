#[cfg(target_os = "macos")]
mod app_nap;
#[cfg(target_os = "macos")]
mod panel;
#[cfg(target_os = "linux")]
mod panel_linux;
#[cfg(target_os = "linux")]
use panel_linux as panel;
#[cfg(target_os = "windows")]
mod panel_windows;
use quotabar_core::{plugin_engine, provider_accounts};
#[cfg(target_os = "windows")]
use panel_windows as panel;
#[cfg(target_os = "windows")]
mod notification_windows;
mod popover_geometry;
mod codex_registration;
mod codex_auto_reset;
mod customization;
mod generation_speed;
mod local_http_api;
mod log_path;
mod os_diagnostics;
mod portable_profile;
mod provider_customization;
mod support_bundle;
mod usage_alert_sound;
#[cfg(any(target_os = "linux", target_os = "windows"))]
mod popover_platform;
mod settings_persistence;
mod tray;
#[cfg(target_os = "linux")]
mod tray_linux;
#[cfg(target_os = "macos")]
mod webkit_config;

use std::collections::{HashMap, HashSet, VecDeque};
use std::fs;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};

use serde::{Deserialize, Serialize};
use tauri::Emitter;

#[cfg(target_os = "macos")]
use tauri_plugin_liquid_glass::{GlassMaterialVariant, LiquidGlassConfig, LiquidGlassExt};
use tauri_plugin_log::{Target, TargetKind};
use uuid::Uuid;

#[cfg(desktop)]
use tauri_plugin_global_shortcut::{GlobalShortcutExt, ShortcutState};

const GLOBAL_SHORTCUT_STORE_KEY: &str = "globalShortcut";
#[cfg(any(target_os = "windows", target_os = "linux"))]
const START_HIDDEN_STORE_KEY: &str = "startHidden";
#[cfg(any(target_os = "windows", target_os = "linux"))]
const LAUNCH_HIDDEN_ONCE_STORE_KEY: &str = "launchHiddenOnce";

#[cfg(any(target_os = "windows", test))]
fn allow_windows_post_probe_local_usage(plugin_id: &str, history_unavailable: bool) -> bool {
    // The base OpenCode card owns shared local history. Configured keys do not.
    // Do not retry a failed profile resolution with unrelated process-default roots.
    // These logs belong to the computer, so extra accounts must not count them again.
    !plugin_id.contains(':') && !(plugin_id == "opencode-go" && history_unavailable)
}

/// Only an explicit `true` hides the window. A missing or non-boolean value keeps
/// the historical Windows/Linux behavior of showing the main window on launch.
#[cfg(any(target_os = "windows", target_os = "linux", test))]
fn start_hidden_from_setting(value: Option<&serde_json::Value>) -> bool {
    matches!(value, Some(serde_json::Value::Bool(true)))
}

#[cfg(any(target_os = "windows", target_os = "linux", test))]
fn should_show_main_window_on_launch(start_hidden: bool) -> bool {
    !start_hidden
}

#[cfg(any(target_os = "windows", target_os = "linux"))]
fn load_start_hidden(app: &tauri::AppHandle) -> bool {
    use tauri_plugin_store::StoreExt;

    match app.store("settings.json") {
        Ok(store) => start_hidden_from_setting(store.get(START_HIDDEN_STORE_KEY).as_ref()),
        Err(error) => {
            log::warn!(
                "startHidden: settings store unavailable ({error}); showing the main window"
            );
            false
        }
    }
}

/// An automatic update stores the version it installs. Only the first launch of that version stays
/// hidden, so a failed install never hides the window from someone opening the app.
#[cfg(any(target_os = "windows", target_os = "linux", test))]
fn launched_by_automatic_update(stored: Option<&serde_json::Value>, current: &str) -> bool {
    stored.and_then(serde_json::Value::as_str) == Some(current)
}

#[cfg(any(target_os = "windows", target_os = "linux"))]
fn take_launched_by_automatic_update(app: &tauri::AppHandle) -> bool {
    use tauri_plugin_store::StoreExt;

    let Ok(store) = app.store("settings.json") else { return false };
    let stored = store.get(LAUNCH_HIDDEN_ONCE_STORE_KEY);
    if stored.is_none() {
        return false;
    }
    if let Err(error) = settings_persistence::write(
        app,
        vec![settings_persistence::SettingChange::Delete {
            key: LAUNCH_HIDDEN_ONCE_STORE_KEY.to_string(),
        }],
    ) {
        log::warn!("launchHiddenOnce could not be cleared: {error}");
    }
    launched_by_automatic_update(stored.as_ref(), &app.package_info().version.to_string())
}
const MAX_CONCURRENT_PROBES: usize = 4;

struct PendingProbe {
    generation: u64,
    batch_ids: Vec<String>,
    plugin: plugin_engine::manifest::LoadedPlugin,
    account: provider_accounts::ProviderAccountContext,
    refresh_history: bool,
    opencode_go_batch: Option<Arc<plugin_engine::host_api::OpenCodeGoProbeBatch>>,
}

#[derive(Default)]
struct ProbeCoord {
    generation: u64,
    running: HashMap<String, u64>,
    queued: HashMap<String, PendingProbe>,
    ready: VecDeque<String>,
    batch_remaining: HashMap<String, usize>,
    active_workers: usize,
}

impl ProbeCoord {
    fn enqueue(
        &mut self,
        batch_id: String,
        plugin: plugin_engine::manifest::LoadedPlugin,
        account: provider_accounts::ProviderAccountContext,
        refresh_history: bool,
        opencode_go_batch: Option<Arc<plugin_engine::host_api::OpenCodeGoProbeBatch>>,
    ) {
        let id = account.instance_id.clone();
        self.generation += 1;
        if let Some(work) = self.queued.get_mut(&id) {
            work.generation = self.generation;
            work.batch_ids.push(batch_id);
            work.plugin = plugin;
            work.account = account;
            work.refresh_history |= refresh_history;
            work.opencode_go_batch = opencode_go_batch;
            return;
        }
        if !self.running.contains_key(&id) {
            self.ready.push_back(id.clone());
        }
        self.queued.insert(
            id,
            PendingProbe {
                generation: self.generation,
                batch_ids: vec![batch_id],
                plugin,
                account,
                refresh_history,
                opencode_go_batch,
            },
        );
    }

    fn reserve_workers(&mut self) -> usize {
        let count = self
            .ready
            .len()
            .min(MAX_CONCURRENT_PROBES - self.active_workers);
        self.active_workers += count;
        count
    }

    fn next_work(&mut self) -> Option<PendingProbe> {
        let Some(id) = self.ready.pop_front() else {
            self.active_workers -= 1;
            return None;
        };
        let work = self.queued.remove(&id).expect("ready probe is queued");
        self.running.insert(id, work.generation);
        Some(work)
    }

    /// Discards results from probes started with an account's previous credentials.
    /// Real generations start at 1, so generation 0 never publishes.
    fn revoke(&mut self, id: &str) {
        if let Some(generation) = self.running.get_mut(id) {
            *generation = 0;
        }
        if let Some(work) = self.queued.get_mut(id) {
            work.generation = 0;
        }
    }

    fn is_current(&self, id: &str, generation: u64) -> bool {
        generation != 0 && self.running.get(id) == Some(&generation) && !self.queued.contains_key(id)
    }

    fn finish_work(&mut self, id: String, mut waiting_batches: Vec<String>) -> Vec<String> {
        self.running.remove(&id);
        if let Some(next) = self.queued.get_mut(&id) {
            waiting_batches.append(&mut next.batch_ids);
            next.batch_ids = waiting_batches;
            self.ready.push_back(id);
            Vec::new()
        } else {
            waiting_batches
        }
    }
}

fn probe_coord() -> &'static Mutex<ProbeCoord> {
    static COORD: OnceLock<Mutex<ProbeCoord>> = OnceLock::new();
    COORD.get_or_init(|| Mutex::new(ProbeCoord::default()))
}

/// Drops everything shown for an account whose credentials changed. The coordinator
/// lock is held throughout so a finishing probe cannot republish the old snapshot.
fn forget_account_usage(instance_id: &str) {
    let mut coord = probe_coord()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    coord.revoke(instance_id);
    quotabar_core::engine_bridge::cancel(instance_id);
    local_http_api::forget_provider(instance_id);
}

fn note_probe_finished(app_handle: &tauri::AppHandle, instance_id: String, batch_ids: Vec<String>) {
    let completed: Vec<_> = {
        let mut coord = probe_coord()
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        coord
            .finish_work(instance_id, batch_ids)
            .into_iter()
            .filter(|batch_id| {
                let Some(remaining) = coord.batch_remaining.get_mut(batch_id) else {
                    return false;
                };
                *remaining -= 1;
                if *remaining == 0 {
                    coord.batch_remaining.remove(batch_id);
                    return true;
                }
                false
            })
            .collect()
    };
    for batch_id in completed {
        log::info!("[refresh] batch {} complete", batch_id);
        let _ = app_handle.emit("probe:batch-complete", ProbeBatchComplete { batch_id });
    }
}

/// Create `~/.quotabar/config.json` on first launch if missing (proxy + optional Synthetic key).
fn ensure_quotabar_user_config_file() {
    let Some(home) = dirs::home_dir() else {
        log::debug!("Skipping default user config: no home directory");
        return;
    };
    let dir = home.join(".quotabar");
    let path = dir.join("config.json");
    if path.exists() {
        return;
    }
    if let Err(e) = fs::create_dir_all(&dir) {
        log::warn!("Cannot create {}: {}", dir.display(), e);
        return;
    }
    const TEMPLATE: &str = r#"{
  "proxy": {
    "enabled": false,
    "url": ""
  },
  "synthetic": {
    "apiKey": ""
  }
}
"#;
    match fs::write(&path, TEMPLATE) {
        Ok(()) => log::info!("Created default user config at {}", path.display()),
        Err(e) => log::warn!("Cannot write {}: {}", path.display(), e),
    }
}

#[cfg(desktop)]
fn managed_shortcut_slot() -> &'static Mutex<Option<String>> {
    static SLOT: OnceLock<Mutex<Option<String>>> = OnceLock::new();
    SLOT.get_or_init(|| Mutex::new(None))
}

/// Shared shortcut handler that toggles the panel when the shortcut is pressed.
#[cfg(desktop)]
fn handle_global_shortcut(
    app: &tauri::AppHandle,
    event: tauri_plugin_global_shortcut::ShortcutEvent,
) {
    if event.state == ShortcutState::Pressed {
        log::debug!("Global shortcut triggered");
        panel::toggle_panel(app);
    }
}

pub struct AppState {
    pub plugins: Vec<plugin_engine::manifest::LoadedPlugin>,
    pub app_data_dir: PathBuf,
    pub app_version: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PluginMeta {
    pub id: String,
    pub name: String,
    pub icon_url: String,
    pub icon_file_path: String,
    pub brand_color: Option<String>,
    pub lines: Vec<ManifestLineDto>,
    pub links: Vec<PluginLinkDto>,
    /// Ordered list of primary metric candidates (sorted by primaryOrder).
    /// Frontend picks the first one that exists in runtime data.
    pub primary_candidates: Vec<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ManifestLineDto {
    #[serde(rename = "type")]
    pub line_type: String,
    pub label: String,
    pub scope: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PluginLinkDto {
    pub label: String,
    pub url: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProbeBatchStarted {
    pub batch_id: String,
    pub plugin_ids: Vec<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProbeTarget {
    pub instance_id: String,
    pub base_provider_id: String,
    pub label: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProviderAccountInfo {
    pub instance_id: String,
    pub base_provider_id: String,
    pub label: String,
    pub has_access_token: bool,
    pub has_refresh_token: bool,
    pub has_session_key: bool,
    pub expires_at: Option<i64>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SaveProviderAccountRequest {
    pub instance_id: String,
    pub base_provider_id: String,
    pub label: String,
    pub mode: provider_accounts::AccountSaveMode,
    pub access_token: Option<String>,
    pub refresh_token: Option<String>,
    pub session_key: Option<String>,
    pub expires_at: Option<i64>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProbeResult {
    pub batch_id: String,
    pub output: plugin_engine::runtime::PluginOutput,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProbeBatchComplete {
    pub batch_id: String,
}

#[tauri::command]
fn init_panel(app_handle: tauri::AppHandle) {
    // Windows and Linux initialize before first show in setup.
    #[cfg(target_os = "macos")]
    panel::init(&app_handle).expect("Failed to initialize panel");
    #[cfg(not(target_os = "macos"))]
    let _ = app_handle;
}

#[tauri::command]
fn show_panel(app_handle: tauri::AppHandle) {
    panel::show_panel(&app_handle);
}

#[tauri::command]
fn hide_panel(app_handle: tauri::AppHandle) {
    #[cfg(target_os = "macos")]
    {
        use tauri_nspanel::ManagerExt;
        if let Ok(panel) = app_handle.get_webview_panel("main") {
            panel.hide();
        }
    }
    #[cfg(target_os = "linux")]
    {
        use tauri::Manager;
        if let Some(window) = app_handle.get_webview_window("main") {
            window
                .hide()
                .unwrap_or_else(|e| log::warn!("Failed to hide window: {}", e));
        }
    }
    #[cfg(target_os = "windows")]
    panel_windows::hide_panel(&app_handle);
}

#[tauri::command]
fn quit_app(app_handle: tauri::AppHandle) {
    app_handle.exit(0);
}

/// Resize the popover window to the content height the frontend measured, then re-anchor
/// it to the tray so its bottom edge stays flush above the taskbar (macOS-style sizing).
#[tauri::command]
fn resize_panel(app_handle: tauri::AppHandle, height: f64) -> Option<f64> {
    use tauri::Manager;

    let Some(window) = app_handle.get_webview_window("main") else {
        return None;
    };

    if !height.is_finite() {
        return None;
    }
    #[cfg(target_os = "windows")]
    {
        popover_platform::place_windows_panel(&app_handle, &window, Some(height))
    }
    #[cfg(not(target_os = "windows"))]
    {
        let scale = window.scale_factor().unwrap_or(1.0);
        let max = window
            .current_monitor()
            .ok()
            .flatten()
            .map(|m| (f64::from(m.work_area().size.height) / scale * 0.76).floor())
            .unwrap_or(720.0);
        // Same fixed width and minimum height as the Windows popover, so every
        // development shell lays out the panel exactly like the shipped app.
        let min_height = popover_geometry::MINIMUM_HEIGHT;
        let size = tauri::LogicalSize::new(
            popover_geometry::PANEL_WIDTH,
            height.round().clamp(min_height, max.max(min_height)),
        );
        if window.inner_size().ok() != Some(size.to_physical::<u32>(scale)) {
            if let Err(error) = window.set_size(size) {
                log::warn!("Cannot size the QuotaBar window: {error}");
            }
        }
        Some(max.max(min_height))
    }
}

/// Hide From Screen Share (Windows): exclude QuotaBar's windows from capture.
#[tauri::command]
#[allow(unused_variables)]
fn set_hide_from_screen_share(app_handle: tauri::AppHandle, enabled: bool) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    return panel_windows::set_capture_excluded(&app_handle, enabled);
    #[cfg(not(target_os = "windows"))]
    Ok(())
}

#[cfg(target_os = "windows")]
const HIDE_FROM_SCREEN_SHARE_STORE_KEY: &str = "hideFromScreenShare";

/// Apply the persisted Hide From Screen Share setting before the panel is first shown.
#[cfg(target_os = "windows")]
fn apply_stored_screen_share_protection(app: &tauri::AppHandle) {
    use tauri_plugin_store::StoreExt;

    let enabled = match app.store("settings.json") {
        Ok(store) => matches!(
            store.get(HIDE_FROM_SCREEN_SHARE_STORE_KEY),
            Some(serde_json::Value::Bool(true))
        ),
        Err(error) => {
            log::warn!("hideFromScreenShare: settings store unavailable ({error})");
            false
        }
    };
    if enabled {
        if let Err(error) = panel_windows::set_capture_excluded(app, true) {
            log::error!("hideFromScreenShare: {error}");
        }
    }
}

#[tauri::command]
#[allow(unused_variables)] // `enabled` / `window` only used on macOS and Windows
fn set_liquid_glass_enabled(app_handle: tauri::AppHandle, enabled: bool) -> Result<(), String> {
    use tauri::Manager;

    let Some(window) = app_handle.get_webview_window("main") else {
        return Ok(());
    };

    // macOS: native Liquid Glass material via tauri-plugin-liquid-glass
    #[cfg(target_os = "macos")]
    {
        let config = if enabled {
            LiquidGlassConfig {
                corner_radius: 22.0,
                variant: GlassMaterialVariant::Sidebar,
                ..Default::default()
            }
        } else {
            LiquidGlassConfig {
                enabled: false,
                ..Default::default()
            }
        };
        app_handle
            .liquid_glass()
            .set_effect(&window, config)
            .map_err(|error| error.to_string())?;
    }

    // Windows: Acrylic blur (Windows 10/11) with a subtle dark tint, falling back
    // gracefully on older builds where the compositor doesn't support it.
    #[cfg(target_os = "windows")]
    {
        if enabled {
            if let Err(e) = window_vibrancy::apply_acrylic(&window, Some((18, 18, 20, 160))) {
                log::warn!("Acrylic not supported on this Windows build: {}", e);
                // Fall back to Mica (Windows 11 only) if Acrylic fails
                if let Err(e2) = window_vibrancy::apply_mica(&window, Some(true)) {
                    log::warn!("Mica also unavailable: {}", e2);
                }
            }
        } else {
            // clear_acrylic returns error if acrylic wasn't applied; ignore it
            let _ = window_vibrancy::clear_acrylic(&window);
            let _ = window_vibrancy::clear_mica(&window);
        }
    }

    // Linux: transparency is compositor-dependent (KWin/Mutter compositing must be
    // active). No native API needed – the transparent Tauri window + CSS
    // backdrop-filter handles it when a compositor is running.

    Ok(())
}

#[tauri::command]
fn open_devtools(#[allow(unused)] app_handle: tauri::AppHandle) {
    #[cfg(debug_assertions)]
    {
        use tauri::Manager;
        if let Some(window) = app_handle.get_webview_window("main") {
            window.open_devtools();
        }
    }
}

#[tauri::command]
async fn list_provider_accounts(
    state: tauri::State<'_, Mutex<AppState>>,
    base_provider_id: Option<String>,
) -> Result<Vec<ProviderAccountInfo>, String> {
    let app_data_dir = {
        let locked = state.lock().map_err(|e| e.to_string())?;
        locked.app_data_dir.clone()
    };
    // Account credentials are decrypted from disk; keep that off the main thread.
    tauri::async_runtime::spawn_blocking(move || {
        list_provider_accounts_blocking(&app_data_dir, base_provider_id)
    })
    .await
    .map_err(|e| e.to_string())?
}

fn list_provider_accounts_blocking(
    app_data_dir: &std::path::Path,
    base_provider_id: Option<String>,
) -> Result<Vec<ProviderAccountInfo>, String> {
    let store = provider_accounts::load_store(app_data_dir).map_err(|e| e.to_string())?;
    let base_filter = base_provider_id
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_string);
    let mut accounts: Vec<ProviderAccountInfo> = store
        .accounts
        .into_values()
        .filter(|account| {
            base_filter
                .as_ref()
                .map(|base| account.base_provider_id == *base)
                .unwrap_or(true)
        })
        .map(|account| ProviderAccountInfo {
            instance_id: account.instance_id,
            base_provider_id: account.base_provider_id,
            label: account.label,
            has_access_token: account
                .credential
                .access_token
                .as_deref()
                .map(|value| !value.trim().is_empty())
                .unwrap_or(false),
            has_refresh_token: account
                .credential
                .refresh_token
                .as_deref()
                .map(|value| !value.trim().is_empty())
                .unwrap_or(false),
            has_session_key: account
                .credential
                .session_key
                .as_deref()
                .map(|value| !value.trim().is_empty())
                .unwrap_or(false),
            expires_at: account.credential.expires_at,
        })
        .collect();
    accounts.sort_by(|a, b| a.instance_id.cmp(&b.instance_id));
    Ok(accounts)
}

#[tauri::command]
async fn save_provider_account(
    state: tauri::State<'_, Mutex<AppState>>,
    account: SaveProviderAccountRequest,
) -> Result<ProviderAccountInfo, String> {
    let app_data_dir = {
        let locked = state.lock().map_err(|e| e.to_string())?;
        locked.app_data_dir.clone()
    };
    // Encrypting credentials and writing the account store is file work.
    tauri::async_runtime::spawn_blocking(move || {
        save_provider_account_blocking(&app_data_dir, account)
    })
    .await
    .map_err(|e| e.to_string())?
}

fn save_provider_account_blocking(
    app_data_dir: &std::path::Path,
    account: SaveProviderAccountRequest,
) -> Result<ProviderAccountInfo, String> {
    let replaces_credential = [
        &account.access_token,
        &account.refresh_token,
        &account.session_key,
    ]
    .into_iter()
    .flatten()
    .any(|value| !value.trim().is_empty());
    let provider_account = provider_accounts::save_account(
        app_data_dir,
        provider_accounts::ProviderAccount {
            instance_id: account.instance_id,
            base_provider_id: account.base_provider_id,
            label: account.label,
            credential: provider_accounts::ProviderCredential {
                access_token: account.access_token,
                refresh_token: account.refresh_token,
                session_key: account.session_key,
                expires_at: account.expires_at,
            },
            codex_home: None,
        },
        account.mode,
    )
    .map_err(|e| e.to_string())?;
    if replaces_credential {
        forget_account_usage(&provider_account.instance_id);
    }
    Ok(ProviderAccountInfo {
        instance_id: provider_account.instance_id,
        base_provider_id: provider_account.base_provider_id,
        label: provider_account.label,
        has_access_token: provider_account
            .credential
            .access_token
            .as_deref()
            .map(|value| !value.trim().is_empty())
            .unwrap_or(false),
        has_refresh_token: provider_account
            .credential
            .refresh_token
            .as_deref()
            .map(|value| !value.trim().is_empty())
            .unwrap_or(false),
        has_session_key: provider_account
            .credential
            .session_key
            .as_deref()
            .map(|value| !value.trim().is_empty())
            .unwrap_or(false),
        expires_at: provider_account.credential.expires_at,
    })
}

#[tauri::command]
async fn delete_provider_account(
    state: tauri::State<'_, Mutex<AppState>>,
    instance_id: String,
) -> Result<(), String> {
    let app_data_dir = {
        let locked = state.lock().map_err(|e| e.to_string())?;
        locked.app_data_dir.clone()
    };
    tauri::async_runtime::spawn_blocking(move || {
        let instance_id = instance_id.trim();
        provider_accounts::delete_account(&app_data_dir, instance_id).map_err(|e| e.to_string())?;
        forget_account_usage(instance_id);
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn start_probe_batch(
    app_handle: tauri::AppHandle,
    state: tauri::State<'_, Mutex<AppState>>,
    batch_id: Option<String>,
    plugin_ids: Option<Vec<String>>,
    probe_targets: Option<Vec<ProbeTarget>>,
    refresh_history: Option<bool>,
) -> Result<ProbeBatchStarted, String> {
    let batch_id = batch_id
        .and_then(|id| {
            let trimmed = id.trim().to_string();
            if trimmed.is_empty() {
                None
            } else {
                Some(trimmed)
            }
        })
        .unwrap_or_else(|| Uuid::new_v4().to_string());

    let (plugins, app_data_dir, app_version) = {
        let locked = state.lock().map_err(|e| e.to_string())?;
        (
            locked.plugins.clone(),
            locked.app_data_dir.clone(),
            locked.app_version.clone(),
        )
    };

    let accounts_path = provider_accounts::store_path(&app_data_dir);
    let accounts = provider_accounts::load_store_path(&accounts_path)
        .map_err(|error| format!("Failed to open provider accounts: {error}"))?
        .accounts;
    let selected_targets: Vec<ProbeTarget> = match probe_targets {
        Some(targets) => {
            let mut seen = HashSet::new();
            targets
                .into_iter()
                .filter_map(|target| {
                    let instance_id = target.instance_id.trim().to_string();
                    let base_provider_id = target.base_provider_id.trim().to_string();
                    if instance_id.is_empty()
                        || base_provider_id.is_empty()
                        || !seen.insert(instance_id.clone())
                    {
                        return None;
                    }
                    Some(ProbeTarget {
                        instance_id,
                        base_provider_id,
                        label: target.label.map(|label| label.trim().to_string()),
                    })
                })
                .collect()
        }
        None => match plugin_ids {
            Some(ids) => ids
                .into_iter()
                .map(|id| {
                    let instance_id = id.trim().to_string();
                    let account = accounts.get(&instance_id);
                    let base_provider_id = account
                        .map(|entry| entry.base_provider_id.clone())
                        .filter(|base| !base.is_empty())
                        .unwrap_or_else(|| {
                            instance_id
                                .split_once(':')
                                .map(|(base, _)| base.to_string())
                                .unwrap_or_else(|| instance_id.clone())
                        });
                    let label = account
                        .map(|entry| entry.label.clone())
                        .filter(|value| !value.trim().is_empty());
                    ProbeTarget {
                        instance_id,
                        base_provider_id,
                        label,
                    }
                })
                .collect(),
            None => plugins
                .iter()
                .map(|plugin| ProbeTarget {
                    instance_id: plugin.manifest.id.clone(),
                    base_provider_id: plugin.manifest.id.clone(),
                    label: None,
                })
                .collect(),
        },
    };

    let selected_plugins = {
        let by_id: HashMap<String, plugin_engine::manifest::LoadedPlugin> = plugins
                .into_iter()
                .map(|plugin| (plugin.manifest.id.clone(), plugin))
                .collect();
        let mut seen_instances = HashSet::new();
        selected_targets
            .into_iter()
            .filter_map(|target| {
                by_id.get(&target.base_provider_id).cloned().map(|plugin| {
                    let stored_account = accounts.get(&target.instance_id);
                    let codex_home = stored_account.and_then(|account| account.codex_home.clone());
                    let credential = stored_account
                        .map(|account| account.credential.clone())
                        .filter(|credential| !credential.is_empty());
                    let label = target
                        .label
                        .filter(|label| !label.trim().is_empty())
                        .unwrap_or_else(|| target.instance_id.clone());
                    let account_context = provider_accounts::ProviderAccountContext {
                        instance_id: target.instance_id,
                        base_provider_id: target.base_provider_id,
                        label,
                        credential,
                        codex_home,
                        store_path: Some(accounts_path.clone()),
                    };
                    (plugin, account_context)
                })
            })
            // A duplicate instance would coalesce into one probe while the batch
            // counter counted two, so the batch could never complete.
            .filter(|(_, account)| seen_instances.insert(account.instance_id.clone()))
            .collect::<Vec<_>>()
    };

    let response_plugin_ids: Vec<String> = selected_plugins
        .iter()
        .map(|(_, account)| account.instance_id.clone())
        .collect();

    log::info!(
        "[refresh] batch {} starting: {:?}",
        batch_id,
        response_plugin_ids
    );

    if selected_plugins.is_empty() {
        let _ = app_handle.emit(
            "probe:batch-complete",
            ProbeBatchComplete {
                batch_id: batch_id.clone(),
            },
        );
        return Ok(ProbeBatchStarted {
            batch_id,
            plugin_ids: response_plugin_ids,
        });
    }

    let shared_opencode_go_batch = selected_plugins
        .iter()
        .filter(|(_, account)| account.base_provider_id == "opencode-go")
        .nth(1)
        .is_some()
        .then(|| Arc::new(plugin_engine::host_api::OpenCodeGoProbeBatch::default()));

    let spawn_count = {
        let mut coord = probe_coord()
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        coord
            .batch_remaining
            .insert(batch_id.clone(), selected_plugins.len());
        for (plugin, account) in selected_plugins {
            let opencode_go_batch = if account.base_provider_id == "opencode-go" {
                shared_opencode_go_batch.clone()
            } else {
                None
            };
            coord.enqueue(
                batch_id.clone(),
                plugin,
                account,
                refresh_history.unwrap_or(false),
                opencode_go_batch,
            );
        }
        coord.reserve_workers()
    };

    for _ in 0..spawn_count {
        let handle = app_handle.clone();
        let data_dir = app_data_dir.clone();
        let version = app_version.clone();
        tauri::async_runtime::spawn_blocking(move || {
            loop {
                let work = probe_coord()
                    .lock()
                    .unwrap_or_else(|poisoned| poisoned.into_inner())
                    .next_work();
                let Some(work) = work else {
                    break;
                };
                let instance_id = work.account.instance_id.clone();
                let batch_id = work.batch_ids.last().expect("probe work has a batch").clone();
                let generation = work.generation;
                let batch_ids = work.batch_ids.clone();
                let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    run_and_emit_probe(
                        &handle,
                        &data_dir,
                        &version,
                        &batch_id,
                        generation,
                        work.plugin,
                        work.account,
                        work.refresh_history,
                        work.opencode_go_batch,
                    );
                }));
                if result.is_err() {
                    log::error!("publishing probe {} panicked", instance_id);
                }
                note_probe_finished(&handle, instance_id, batch_ids);
            }
        });
    }

    Ok(ProbeBatchStarted {
        batch_id,
        plugin_ids: response_plugin_ids,
    })
}

fn run_and_emit_probe(
    handle: &tauri::AppHandle,
    data_dir: &PathBuf,
    version: &str,
    batch_id: &str,
    generation: u64,
    plugin: plugin_engine::manifest::LoadedPlugin,
    account_context: provider_accounts::ProviderAccountContext,
    refresh_history: bool,
    opencode_go_batch: Option<Arc<plugin_engine::host_api::OpenCodeGoProbeBatch>>,
) {
    let plugin_id = account_context.instance_id.clone();
    let probe_display_name = if account_context.label.trim().is_empty() {
        plugin.manifest.name.clone()
    } else {
        format!(
            "{} ({})",
            plugin.manifest.name,
            account_context.label.trim()
        )
    };
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        plugin_engine::runtime::CollectedProbe::collect(
            &plugin,
            data_dir,
            version,
            Some(account_context),
            refresh_history,
            opencode_go_batch,
        )
    }));
    let collected = result.unwrap_or_else(|_| {
        log::error!("probe {} panicked", plugin_id);
        plugin_engine::runtime::CollectedProbe::without_history(
            plugin_engine::runtime::probe_fault_output(
                &plugin,
                &plugin_id,
                &probe_display_name,
                "The probe crashed. Try again or update the app.".to_string(),
            ),
        )
    });
    let display_name = collected.display_name().to_string();
    let account_probe = collected.account_probe();
    let scan_local_usage = {
        let coord = probe_coord()
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if !coord.is_current(&plugin_id, generation) {
            log::debug!("discarding superseded probe {}", plugin_id);
            return;
        }
        let accepted = collected.accept(|output, payloads| {
            let has_error = output.lines.iter().any(|line| {
                matches!(line, plugin_engine::runtime::MetricLine::Badge { label, .. } if label == "Error")
            });
            let persist = !has_error && persist_usage_history_enabled(handle);
            if has_error {
                log::warn!("probe {} completed with error", plugin_id);
                local_http_api::record_probe_failure(&plugin_id);
            } else {
                log::info!(
                    "probe {} completed ok ({} lines)",
                    plugin_id,
                    output.lines.len()
                );
                // A rate-limit notice must not replace the last measured quota.
                if quotabar_core::limits_export::probe_limits_error(&output).is_none()
                    || !local_http_api::has_measured_quota(&plugin_id)
                {
                    local_http_api::cache_successful_output(&output);
                } else {
                    local_http_api::record_probe_failure(&plugin_id);
                }
                if persist {
                    if let Err(e) = quotabar_core::usage_history::append_probe_snapshot(data_dir, &output) {
                        log::debug!("usage history append: {}", e);
                    }
                    let mut daily_updated = false;
                    for payload in payloads {
                        match quotabar_core::usage_daily::ingest_json(data_dir, &plugin_id, &payload) {
                            Ok(changed) => daily_updated |= changed,
                            Err(e) => log::warn!("[plugin:{}] usageDaily.ingest failed: {}", plugin_id, e),
                        }
                    }
                    if daily_updated {
                        let _ = handle.emit("usage-daily:updated", ());
                    }
                }
            }
            #[cfg(target_os = "windows")]
            let scan_local_usage = persist && allow_windows_post_probe_local_usage(
                &plugin_id,
                output.lines.iter().any(|line| {
                    matches!(line, plugin_engine::runtime::MetricLine::Badge { label, .. } if label == "History")
                }),
            );
            #[cfg(not(target_os = "windows"))]
            let scan_local_usage = persist;
            let _ = handle.emit(
                "probe:result",
                ProbeResult {
                    batch_id: batch_id.to_string(),
                    output,
                },
            );
            scan_local_usage
        });
        match accepted {
            Ok(scan_local_usage) => scan_local_usage,
            Err(output) => {
                local_http_api::record_probe_failure(&plugin_id);
                let _ = handle.emit(
                    "probe:result",
                    ProbeResult { batch_id: batch_id.to_string(), output },
                );
                false
            }
        }
    };
    if scan_local_usage {
        quotabar_core::cli_usage_scanners::post_probe_local_usage_daily(
            data_dir,
            &plugin_id,
            &display_name,
            |payload| {
                let coord = probe_coord()
                    .lock()
                    .unwrap_or_else(|poisoned| poisoned.into_inner());
                if coord.is_current(&plugin_id, generation) {
                    match account_probe.with_current(|| {
                        quotabar_core::usage_daily::ingest_json(data_dir, &plugin_id, payload)
                    }) {
                        Ok(Some(Ok(true))) => {
                            let _ = handle.emit("usage-daily:updated", ());
                        }
                        Ok(Some(Err(error))) => return Err(error),
                        Err(_) => log::warn!("[probe:{plugin_id}] account could not be checked before local history acceptance"),
                        _ => {}
                    }
                }
                Ok(())
            },
        );
    }
}

pub(crate) fn resolve_log_file_path(app_handle: &tauri::AppHandle) -> Result<String, String> {
    #[cfg(target_os = "macos")]
    {
        let home = dirs::home_dir().ok_or("no home dir")?;
        let bundle_id = app_handle.config().identifier.clone();
        let log_dir = home.join("Library").join("Logs").join(&bundle_id);
        let log_file = log_dir.join(format!("{}.log", app_handle.package_info().name));
        Ok(log_file.to_string_lossy().to_string())
    }
    #[cfg(not(target_os = "macos"))]
    {
        use tauri::Manager;
        let log_dir = app_handle.path().app_log_dir().map_err(|e| e.to_string())?;
        let log_file = log_dir.join(format!("{}.log", app_handle.package_info().name));
        Ok(log_file.to_string_lossy().to_string())
    }
}

#[tauri::command]
async fn codex_claim_reset_credit(
    state: tauri::State<'_, Mutex<AppState>>,
    app_handle: tauri::AppHandle,
    expires_at_iso: String,
    redeem_request_id: String,
    plugin_id: Option<String>,
) -> Result<String, String> {
    let instance_id = plugin_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("codex")
        .to_string();
    let (plugins, app_data_dir, version) = {
        let locked = state.lock().map_err(|e| e.to_string())?;
        (
            locked.plugins.clone(),
            locked.app_data_dir.clone(),
            app_handle.package_info().version.to_string(),
        )
    };
    // The claim runs a plugin action (network + keychain-backed account
    // load); keep it off the main thread like the other probe commands.
    tauri::async_runtime::spawn_blocking(move || {
        run_codex_claim_reset_credit_blocking(
            plugins,
            app_data_dir,
            version,
            instance_id,
            expires_at_iso,
            redeem_request_id,
        )
    })
    .await
    .map_err(|e| e.to_string())?
}

fn run_codex_claim_reset_credit_blocking(
    plugins: Vec<plugin_engine::manifest::LoadedPlugin>,
    app_data_dir: PathBuf,
    version: String,
    instance_id: String,
    expires_at_iso: String,
    redeem_request_id: String,
) -> Result<String, String> {
    let account = provider_accounts::get_account(&app_data_dir, &instance_id)
        .ok()
        .flatten();
    let base_provider_id = account
        .as_ref()
        .map(|entry| entry.base_provider_id.clone())
        .filter(|base| !base.is_empty())
        .unwrap_or_else(|| {
            instance_id
                .split_once(':')
                .map(|(base, _)| base.to_string())
                .unwrap_or_else(|| {
                    if instance_id.starts_with("codex") {
                        "codex".to_string()
                    } else {
                        instance_id.clone()
                    }
                })
        });

    if base_provider_id != "codex" {
        return Err("reset credit claim is only supported for Codex".to_string());
    }

    let plugin = plugins
        .into_iter()
        .find(|p| p.manifest.id == base_provider_id || p.manifest.id == "codex")
        .ok_or_else(|| "codex plugin not loaded".to_string())?;

    let credential = account
        .as_ref()
        .map(|entry| entry.credential.clone())
        .filter(|credential| !credential.is_empty());
    let label = account
        .as_ref()
        .map(|entry| entry.label.clone())
        .filter(|value| !value.trim().is_empty())
        .unwrap_or_else(|| instance_id.clone());
    let account_context = provider_accounts::ProviderAccountContext {
        instance_id: instance_id.clone(),
        base_provider_id,
        label,
        credential,
        codex_home: account.and_then(|entry| entry.codex_home),
        store_path: Some(provider_accounts::store_path(&app_data_dir)),
    };

    let args = serde_json::json!({
        "expiresAtIso": expires_at_iso,
        "redeemRequestId": redeem_request_id,
    });
    plugin_engine::runtime::run_plugin_action(
        &plugin,
        &app_data_dir,
        &version,
        "claimResetCredit",
        &args.to_string(),
        Some(account_context),
    )
}

#[tauri::command]
fn get_log_path(app_handle: tauri::AppHandle) -> Result<String, String> {
    log_path::for_app(&app_handle).map(|path| path.to_string_lossy().to_string())
}

#[tauri::command]
fn get_log_level(app_handle: tauri::AppHandle) -> String {
    tray::log_level_to_str(tray::current_log_level(&app_handle)).to_string()
}

#[tauri::command]
fn set_log_level(app_handle: tauri::AppHandle, level: String) -> Result<(), String> {
    let filter = tray::log_level_from_str(level.trim())
        .ok_or_else(|| format!("invalid log level: {level}"))?;
    tray::apply_log_level(&app_handle, filter)
        .map_err(|error| format!("Could not save log level: {error}"))
}

/// Explorer does not use the C runtime argument parser: `/select,` must stay
/// outside quotes, while the path itself must be quoted when it has spaces or
/// commas. `Command::arg` quotes the whole argument, which makes Explorer open
/// Documents instead, so the Windows branch passes this string with `raw_arg`.
#[cfg(any(target_os = "windows", test))]
fn explorer_select_arg(path: &std::path::Path) -> String {
    format!("/select,\"{}\"", path.display())
}

#[tauri::command]
fn reveal_log_in_folder(app_handle: tauri::AppHandle) -> Result<(), String> {
    let path = log_path::for_app(&app_handle).map_err(|e| e.to_string())?;
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        std::process::Command::new("explorer")
            .raw_arg(explorer_select_arg(&path))
            .spawn()
            .map_err(|e| e.to_string())?;
    }
    #[cfg(target_os = "linux")]
    {
        let parent = path.parent().ok_or_else(|| "log file has no parent directory".to_string())?;
        std::process::Command::new("xdg-open")
            .arg(parent)
            .spawn()
            .map_err(|e| e.to_string())?;
    }
    #[cfg(target_os = "macos")]
    {
        std::process::Command::new("open")
            .arg("-R")
            .arg(&path)
            .spawn()
            .map_err(|e| e.to_string())?;
    }
    Ok(())
}

/// Returns `std::env::consts::OS` for the **built** target (e.g. `linux`, `windows`, `macos`).
#[tauri::command]
fn get_platform() -> String {
    std::env::consts::OS.to_string()
}

#[tauri::command]
fn get_os_diagnostics() -> os_diagnostics::OsDiagnostics {
    os_diagnostics::collect()
}

/// Linux: updates disabled tray menu rows that mirror the dynamic usage tooltip. Other OS: no-op.
#[tauri::command]
fn update_tray_usage_summary(summary: String) {
    tray::update_tray_usage_summary(&summary);
}

#[tauri::command]
async fn get_support_bundle_json(app_handle: tauri::AppHandle) -> Result<serde_json::Value, String> {
    // Reading and redacting the log tail is file work; keep it off the main thread.
    tauri::async_runtime::spawn_blocking(move || support_bundle::build_support_bundle(&app_handle))
        .await
        .map_err(|e| e.to_string())?
}

fn persist_usage_history_enabled(app: &tauri::AppHandle) -> bool {
    use tauri_plugin_store::StoreExt;
    match app.store("settings.json") {
        Ok(store) => store
            .get("persistUsageHistory")
            .and_then(|v| v.as_bool())
            .unwrap_or(false),
        Err(_) => false,
    }
}

#[tauri::command]
async fn list_usage_history(
    state: tauri::State<'_, Mutex<AppState>>,
    limit: Option<u32>,
) -> Result<Vec<quotabar_core::usage_history::UsageHistoryRow>, String> {
    let dir = {
        let locked = state.lock().map_err(|e| e.to_string())?;
        locked.app_data_dir.clone()
    };
    tauri::async_runtime::spawn_blocking(move || {
        quotabar_core::usage_history::list_recent(&dir, limit.unwrap_or(80))
            .map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn list_retained_usage_history(
    state: tauri::State<'_, Mutex<AppState>>,
) -> Result<Vec<quotabar_core::usage_history::UsageHistoryRow>, String> {
    let dir = state.lock().map_err(|e| e.to_string())?.app_data_dir.clone();
    tauri::async_runtime::spawn_blocking(move || quotabar_core::usage_history::list_all(&dir))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())
}

#[tauri::command]
async fn get_usage_insights(
    state: tauri::State<'_, Mutex<AppState>>,
    limit: Option<u32>,
) -> Result<quotabar_core::usage_history::HistoryInsightsSummary, String> {
    let dir = {
        let locked = state.lock().map_err(|e| e.to_string())?;
        locked.app_data_dir.clone()
    };
    tauri::async_runtime::spawn_blocking(move || {
        quotabar_core::usage_history::insights_summary(&dir, limit.unwrap_or(5))
            .map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn clear_usage_history(
    app: tauri::AppHandle,
    state: tauri::State<'_, Mutex<AppState>>,
) -> Result<(), String> {
    let dir = {
        let locked = state.lock().map_err(|e| e.to_string())?;
        locked.app_data_dir.clone()
    };
    tauri::async_runtime::spawn_blocking(move || {
        quotabar_core::usage_history::clear_all(&dir).map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())??;
    let _ = app.emit("usage-daily:updated", "cleared");
    Ok(())
}

#[tauri::command]
async fn list_usage_daily(
    state: tauri::State<'_, Mutex<AppState>>,
    days: u32,
) -> Result<Vec<quotabar_core::usage_daily::UsageDailyRow>, String> {
    let dir = {
        let locked = state.lock().map_err(|e| e.to_string())?;
        locked.app_data_dir.clone()
    };
    tauri::async_runtime::spawn_blocking(move || {
        quotabar_core::usage_daily::list_recent_days(&dir, days)
    })
    .await
    .map_err(|e| e.to_string())?
    .map_err(|e| e.to_string())
}

#[tauri::command]
async fn list_retained_usage_daily(
    state: tauri::State<'_, Mutex<AppState>>,
) -> Result<Vec<quotabar_core::usage_daily::UsageDailyRow>, String> {
    let dir = state.lock().map_err(|e| e.to_string())?.app_data_dir.clone();
    tauri::async_runtime::spawn_blocking(move || quotabar_core::usage_daily::list_all(&dir))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())
}

#[tauri::command]
async fn list_retained_usage_daily_export(
    state: tauri::State<'_, Mutex<AppState>>,
) -> Result<quotabar_core::usage_daily::UsageDailyExport, String> {
    let dir = state.lock().map_err(|e| e.to_string())?.app_data_dir.clone();
    tauri::async_runtime::spawn_blocking(move || quotabar_core::usage_daily::list_all_export(&dir))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())
}

fn resolve_cursor_usage_stats_target(
    app_data_dir: &std::path::Path,
    plugin_id: Option<&str>,
    instance_id: Option<&str>,
) -> Result<(String, Option<quotabar_core::cursor_usage_export::CursorExportAccount>), String> {
    let normalized_plugin_id = plugin_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let normalized_instance_id = instance_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    let mut resolved_plugin_id = normalized_plugin_id.unwrap_or_else(|| {
        normalized_instance_id
            .as_deref()
            .and_then(|id| {
                let candidate = id.split_once(':').map(|(base, _)| base).unwrap_or(id);
                quotabar_core::cursor_paths::CursorInstall::from_plugin_id(candidate)
                    .map(|_| candidate.to_string())
            })
            .unwrap_or_else(|| "cursor".to_string())
    });

    let export_account = if let Some(ref inst_id) = normalized_instance_id {
        let store_path = provider_accounts::store_path(app_data_dir);
        if let Some(account) = provider_accounts::get_account(app_data_dir, inst_id)
            .map_err(|e| e.to_string())?
        {
            if !account.base_provider_id.trim().is_empty() {
                resolved_plugin_id = account.base_provider_id.trim().to_string();
            }
            quotabar_core::cursor_usage_export::CursorExportAccount::from_stored_account(
                &account,
                Some(store_path),
            )
        } else if inst_id != &resolved_plugin_id {
            Some(quotabar_core::cursor_usage_export::CursorExportAccount {
                instance_id: inst_id.clone(),
                credential: provider_accounts::ProviderCredential::default(),
                store_path: Some(store_path),
            })
        } else {
            None
        }
    } else {
        None
    };

    Ok((resolved_plugin_id, export_account))
}

/// Provider IDs with a login or local usage on this PC, for the Customize hint.
#[tauri::command]
async fn detect_local_setups() -> Result<Vec<String>, String> {
    tauri::async_runtime::spawn_blocking(quotabar_core::local_setup::detected_providers)
        .await
        .map_err(|e| e.to_string())
}

#[tauri::command]
async fn query_cursor_usage_stats(
    state: tauri::State<'_, Mutex<AppState>>,
    plugin_id: Option<String>,
    instance_id: Option<String>,
    since: Option<String>,
    until: Option<String>,
    group: Option<String>,
) -> Result<serde_json::Value, String> {
    let app_data_dir = state
        .lock()
        .map_err(|e| e.to_string())?
        .app_data_dir
        .clone();
    // This reads Cursor history and can fall back to a blocking HTTP export;
    // it must never run on the main thread.
    tauri::async_runtime::spawn_blocking(move || {
        query_cursor_usage_stats_blocking(
            &app_data_dir,
            plugin_id.as_deref(),
            instance_id.as_deref(),
            since.as_deref(),
            until.as_deref(),
            group.as_deref(),
        )
    })
    .await
    .map_err(|e| e.to_string())?
}

fn query_cursor_usage_stats_blocking(
    app_data_dir: &std::path::Path,
    plugin_id: Option<&str>,
    instance_id: Option<&str>,
    since: Option<&str>,
    until: Option<&str>,
    group: Option<&str>,
) -> Result<serde_json::Value, String> {
    let (resolved_plugin_id, export_account) =
        resolve_cursor_usage_stats_target(app_data_dir, plugin_id, instance_id)?;

    let payload = quotabar_core::cursor_usage_export::query_usage_stats_for_account(
        &resolved_plugin_id,
        export_account.as_ref(),
        since,
        until,
        group.unwrap_or("model"),
    )
    .map_err(|e| e.to_string())?;
    serde_json::to_value(payload).map_err(|e| e.to_string())
}

#[tauri::command]
fn set_tray_restart_label(text: String) {
    tray::set_tray_restart_menu_text(&text);
}

/// Update the global shortcut registration.
/// Pass `null` to disable the shortcut, or a shortcut string like "CommandOrControl+Shift+U".
#[cfg(desktop)]
#[tauri::command]
fn update_global_shortcut(
    app_handle: tauri::AppHandle,
    shortcut: Option<String>,
) -> Result<(), String> {
    let global_shortcut = app_handle.global_shortcut();
    let normalized_shortcut = shortcut.and_then(|value| {
        let trimmed = value.trim().to_string();
        if trimmed.is_empty() {
            None
        } else {
            Some(trimmed)
        }
    });
    let mut managed_shortcut = managed_shortcut_slot()
        .lock()
        .map_err(|e| format!("failed to lock managed shortcut state: {}", e))?;

    if *managed_shortcut == normalized_shortcut {
        log::debug!("Global shortcut unchanged");
        return Ok(());
    }

    let previous = managed_shortcut.as_deref();
    let next = normalized_shortcut.as_deref();
    if let (Some(previous), Some(next)) = (previous, next) {
        // Different spellings/order can resolve to the same native accelerator.
        if let (Ok(previous), Ok(next)) = (
            previous.parse::<tauri_plugin_global_shortcut::Shortcut>(),
            next.parse::<tauri_plugin_global_shortcut::Shortcut>(),
        ) {
            if previous == next {
                return Ok(());
            }
        }
    }

    // Register the replacement before removing the working shortcut. If registration is
    // rejected (for example, another app owns this accelerator), the old one is untouched.
    if let Some(shortcut) = next {
        global_shortcut
            .on_shortcut(shortcut, |app, _shortcut, event| {
                handle_global_shortcut(app, event);
            })
            .map_err(|error| format!("Failed to register shortcut '{}': {}", shortcut, error))?;
    }

    if let Some(existing) = previous {
        if let Err(error) = global_shortcut.unregister(existing) {
            if let Some(shortcut) = next {
                if let Err(rollback_error) = global_shortcut.unregister(shortcut) {
                    log::error!("Failed to roll back replacement shortcut: {}", rollback_error);
                }
            }
            return Err(format!("Failed to unregister previous shortcut: {}", error));
        }
    }
    *managed_shortcut = normalized_shortcut;

    Ok(())
}

#[tauri::command]
fn list_plugins(state: tauri::State<'_, Mutex<AppState>>) -> Vec<PluginMeta> {
    let plugins = {
        let locked = state.lock().expect("plugin state poisoned");
        locked.plugins.clone()
    };
    log::debug!("list_plugins: {} plugins", plugins.len());

    plugins
        .into_iter()
        .map(|plugin| {
            // Extract primary candidates: progress lines with primary_order, sorted by order
            let mut candidates: Vec<_> = plugin
                .manifest
                .lines
                .iter()
                .filter(|line| line.line_type == "progress" && line.primary_order.is_some())
                .collect();
            candidates.sort_by_key(|line| line.primary_order.unwrap());
            let primary_candidates: Vec<String> =
                candidates.iter().map(|line| line.label.clone()).collect();

            PluginMeta {
                id: plugin.manifest.id,
                name: plugin.manifest.name,
                icon_url: plugin.icon_data_url,
                icon_file_path: plugin.icon_file_path.to_string_lossy().to_string(),
                brand_color: plugin.manifest.brand_color,
                lines: plugin
                    .manifest
                    .lines
                    .iter()
                    .map(|line| ManifestLineDto {
                        line_type: line.line_type.clone(),
                        label: line.label.clone(),
                        scope: line.scope.clone(),
                    })
                    .collect(),
                links: plugin
                    .manifest
                    .links
                    .iter()
                    .map(|link| PluginLinkDto {
                        label: link.label.clone(),
                        url: link.url.clone(),
                    })
                    .collect(),
                primary_candidates,
            }
        })
        .collect()
}

// Windows updater invokes cleanup_before_exit() and exits the process directly.
// Tauri clears the app resource table there, before any RunEvent::Exit callback.
#[cfg(target_os = "windows")]
struct FlushCacheOnExit;

#[cfg(target_os = "windows")]
impl tauri::Resource for FlushCacheOnExit {}

#[cfg(target_os = "windows")]
impl Drop for FlushCacheOnExit {
    fn drop(&mut self) {
        local_http_api::flush_cache();
    }
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let builder = tauri::Builder::default().manage(provider_customization::Pending::default());
    // Must be the first plugin: a second launch hands off to the running instance
    // (per-user named mutex + IPC) and exits before anything else starts.
    #[cfg(target_os = "windows")]
    let builder = builder.plugin(tauri_plugin_single_instance::init(|app, argv, _cwd| {
        if provider_customization::accept(app, &argv) {
            return;
        }
        log::info!("second instance launched; activating the running QuotaBar");
        panel::show_panel(app);
    }));
    let builder = builder
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_notification::init())
        .plugin(tauri_plugin_store::Builder::default().build())
        .plugin(tauri_plugin_clipboard_manager::init())
        .plugin(tauri_plugin_positioner::init())
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_fs::init());

    #[cfg(target_os = "macos")]
    let builder = builder
        .plugin(tauri_nspanel::init())
        .plugin(tauri_plugin_liquid_glass::init());

    // Signed updates come from QuotaBar's own GitHub feed (see docs/development/releasing.md).
    // Register before `.setup(...)` because Tauri creates the main webview beforehand; otherwise
    // an early frontend `check()` call races plugin registration and fails.
    #[cfg(target_os = "windows")]
    let builder = builder.plugin(tauri_plugin_updater::Builder::new().build());

    builder
        .plugin(
            tauri_plugin_log::Builder::new()
                .targets([
                    Target::new(TargetKind::Stdout),
                    Target::new(TargetKind::LogDir { file_name: None }),
                ])
                .max_file_size(10_000_000) // 10 MB
                .level(log::LevelFilter::Trace) // Allow all levels; runtime filter via tray menu
                .level_for("hyper", log::LevelFilter::Warn)
                .level_for("reqwest", log::LevelFilter::Warn)
                .level_for("tao", log::LevelFilter::Info)
                .level_for("tauri_plugin_updater", log::LevelFilter::Info)
                .build(),
        )
        .plugin(tauri_plugin_process::init())
        .plugin(tauri_plugin_global_shortcut::Builder::new().build())
        .plugin(tauri_plugin_autostart::Builder::new().build())
        .invoke_handler(tauri::generate_handler![
            init_panel,
            show_panel,
            hide_panel,
            quit_app,
            resize_panel,
            set_liquid_glass_enabled,
            open_devtools,
            start_probe_batch,
            codex_claim_reset_credit,
            codex_auto_reset::codex_auto_reset_enabled,
            codex_auto_reset::set_codex_auto_reset_enabled,
            codex_registration::sign_in_to_codex,
            codex_registration::is_codex_sign_in_active,
            codex_registration::cancel_codex_sign_in,
            codex_registration::register_codex_home,
            list_provider_accounts,
            save_provider_account,
            delete_provider_account,
            list_plugins,
            provider_customization::take_provider_customization,
            provider_customization::reply_provider_customization,
            portable_profile::read_portable_profile,
            get_log_path,
            get_log_level,
            set_log_level,
            reveal_log_in_folder,
            get_support_bundle_json,
            settings_persistence::save_settings_changes,
            customization::customization_catalog,
            customization::customization_reconcile,
            customization::customization_merge_preserved_ids,
            customization::customization_reorder_subset,
            customization::customization_migrate_identities,
            customization::customization_envelope_encode,
            customization::customization_envelope_decode,
            customization::customization_portable_parse,
            customization::customization_portable_preview,
            customization::customization_portable_export,
            list_usage_history,
            list_retained_usage_history,
            get_usage_insights,
            list_usage_daily,
            list_retained_usage_daily,
            list_retained_usage_daily_export,
            generation_speed::scan_generation_speed,
            query_cursor_usage_stats,
            clear_usage_history,
            get_platform,
            usage_alert_sound::play_usage_alert_sound,
            get_os_diagnostics,
            update_tray_usage_summary,
            set_tray_restart_label,
            tray::acknowledge_tray_restart,
            detect_local_setups,
            update_global_shortcut,
            set_hide_from_screen_share,
            #[cfg(target_os = "windows")]
            notification_windows::post_usage_notification
        ])
        .setup(|app| {
            use tauri_plugin_store::StoreExt;
            // This store is shared with native tray/settings commands. Only flush
            // explicitly inside the settings transaction, never by debounce.
            if let Ok(dir) = app.path().app_data_dir() {
                settings_persistence::restore_if_damaged(&dir);
            }
            if let Err(error) = app
                .store_builder(settings_persistence::PATH)
                .disable_auto_save()
                .build()
            {
                log::warn!("Could not initialize settings store: {error}");
            }

            #[cfg(target_os = "macos")]
            app.set_activation_policy(tauri::ActivationPolicy::Accessory);

            #[cfg(target_os = "macos")]
            {
                app_nap::disable_app_nap();
                webkit_config::configure_webview(app.handle());
            }

            use tauri::Manager;

            let version = app.package_info().version.to_string();
            log::info!(
                "QuotaBar v{} starting | Tauri {} | id {} | {}",
                version,
                tauri::VERSION,
                app.config().identifier,
                os_diagnostics::log_summary_one_line()
            );

            ensure_quotabar_user_config_file();

            let app_data_dir = app.path().app_data_dir().expect("no app data dir");
            quotabar_core::engine_bridge::configure_once(&app_data_dir);
            #[cfg(target_os = "windows")]
            quotabar_core::model_pricing::enable_live_pricing(&app_data_dir);
            // `tauri dev` often has no packaged `resource_dir()` (returns Err) — do not panic;
            // `initialize_plugins` falls back to repo `plugins/` via `find_dev_plugins_dir()` and/or
            // copies from bundled resources when a root exists (release / portable).
            let resource_dir = app.path().resource_dir().ok();
            if resource_dir.is_none() {
                log::warn!(
                    "resource_dir unavailable (common in tauri dev); using dev plugins dir / app data only"
                );
            }

            let (_, mut plugins) =
                plugin_engine::initialize_plugins(&app_data_dir, resource_dir.as_deref());
            plugin_engine::engine_metadata::supplement(&app_data_dir, &mut plugins);
            let known_plugin_ids: Vec<String> =
                plugins.iter().map(|p| p.manifest.id.clone()).collect();
            local_http_api::init(&app_data_dir, known_plugin_ids);
            #[cfg(target_os = "windows")]
            app.resources_table().add(FlushCacheOnExit);
            local_http_api::start_server();

            app.manage(Mutex::new(AppState {
                plugins,
                app_data_dir,
                app_version: app.package_info().version.to_string(),
            }));
            codex_auto_reset::start(app.handle().clone());

            let from_cli = provider_customization::accept(app.handle(), &std::env::args().collect::<Vec<_>>());
            tray::create(app.handle())?;

            // Main window defaults to `visible: false` in `tauri.conf.json`. Windows and Linux
            // show it here unless `startHidden` is set, so a first launch is visible without
            // hunting the tray (especially when a shell job is easy to confuse with a crash).
            #[cfg(any(target_os = "windows", target_os = "linux"))]
            {
                panel::init(app.handle())?;
                #[cfg(target_os = "windows")]
                apply_stored_screen_share_protection(app.handle());
                let after_automatic_update = take_launched_by_automatic_update(app.handle());
                if after_automatic_update {
                    log::info!("an automatic update restarted QuotaBar; leaving the main window in the tray");
                } else if !from_cli
                    && should_show_main_window_on_launch(load_start_hidden(app.handle()))
                {
                    panel::show_panel(app.handle());
                } else {
                    log::info!("startHidden is set; leaving the main window in the tray");
                }
            }

            // Register global shortcut from stored settings
            #[cfg(desktop)]
            {
                use tauri_plugin_store::StoreExt;

                if let Ok(store) = app.handle().store("settings.json") {
                    if let Some(shortcut_value) = store.get(GLOBAL_SHORTCUT_STORE_KEY) {
                        if let Some(shortcut) = shortcut_value.as_str() {
                            let shortcut = shortcut.trim();
                            if !shortcut.is_empty() {
                                let handle = app.handle().clone();
                                log::info!("Registering initial global shortcut: {}", shortcut);
                                if let Err(e) = handle.global_shortcut().on_shortcut(
                                    shortcut,
                                    |app, _shortcut, event| {
                                        handle_global_shortcut(app, event);
                                    },
                                ) {
                                    log::warn!("Failed to register initial global shortcut: {}", e);
                                } else if let Ok(mut managed_shortcut) =
                                    managed_shortcut_slot().lock()
                                {
                                    *managed_shortcut = Some(shortcut.to_string());
                                } else {
                                    log::warn!("Failed to store managed shortcut in memory");
                                }
                            }
                        }
                    }
                }
            }

            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("error while building tauri application")
        .run(|_app, event| match event {
            tauri::RunEvent::ExitRequested { code, api, .. } => {
                // Only prevent exit for window close (code=None). Allow Restart and Quit from tray.
                if code.is_none() {
                    api.prevent_exit();
                } else {
                    local_http_api::flush_cache();
                }
            }
            tauri::RunEvent::Exit => {
                local_http_api::flush_cache();
            }
            _ => {}
        });
}

#[cfg(test)]
mod tests {
    use super::{
        resolve_cursor_usage_stats_target, should_show_main_window_on_launch, start_hidden_from_setting,
    };
    use quotabar_core::provider_accounts::{self, ProviderAccount, ProviderCredential};

    #[test]
    fn windows_opencode_post_probe_does_not_retry_failed_or_shared_history() {
        use super::allow_windows_post_probe_local_usage as allow;
        assert!(allow("opencode-go", false));
        assert!(!allow("opencode-go", true));
        assert!(!allow("opencode-go:work", false));
        assert!(!allow("opencode-go:work", true));
        assert!(allow("amp", true));
        // Extra accounts must not each claim the computer's shared logs.
        assert!(!allow("kimi:work", false));
    }

    #[test]
    fn coalesced_follow_up_keeps_each_batch_and_uses_the_latest_account() {
        let plugin_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../plugins");
        let plugin = super::plugin_engine::manifest::load_plugins_from_dir(&plugin_dir)
            .into_iter()
            .find(|plugin| plugin.manifest.id == "codex")
            .expect("bundled Codex manifest");
        let mut coord = super::ProbeCoord::default();
        let enqueue = |coord: &mut super::ProbeCoord, id: &str, label: &str| {
            coord.enqueue(
                label.to_owned(),
                plugin.clone(),
                provider_accounts::ProviderAccountContext {
                    instance_id: id.to_owned(),
                    base_provider_id: "codex".to_owned(),
                    label: label.to_owned(),
                    credential: None,
                    codex_home: None,
                    store_path: None,
                },
                false,
                None,
            );
        };
        enqueue(&mut coord, "codex:work", "first");
        enqueue(&mut coord, "codex:work", "second");
        assert_eq!(coord.reserve_workers(), 1);
        let work = coord.next_work().unwrap();
        assert_eq!(work.batch_ids, ["first", "second"]);
        assert!(coord.is_current("codex:work", work.generation));
        let superseded_generation = work.generation;

        enqueue(&mut coord, "codex:work", "follow-up");
        enqueue(&mut coord, "codex:work", "latest");
        assert!(!coord.is_current("codex:work", work.generation));
        assert_eq!(coord.reserve_workers(), 0);
        assert!(coord.finish_work("codex:work".to_owned(), work.batch_ids).is_empty());
        let work = coord.next_work().unwrap();
        assert_eq!(&work.batch_ids[2..], ["follow-up", "latest"]);
        assert_eq!(&work.batch_ids[..2], ["first", "second"]);
        assert_eq!(work.account.label, "latest");
        assert!(coord.is_current("codex:work", work.generation));
        assert!(!coord.is_current("codex:work", superseded_generation));
        coord.revoke("codex:work");
        assert!(!coord.is_current("codex:work", work.generation));
        assert!(!coord.is_current("codex:work", 0));

        for index in 0..8 {
            enqueue(&mut coord, &format!("codex:{index}"), "other batch");
        }
        assert_eq!(coord.reserve_workers(), super::MAX_CONCURRENT_PROBES - 1);
        assert_eq!(coord.reserve_workers(), 0);
        assert_eq!(coord.active_workers, super::MAX_CONCURRENT_PROBES);
        assert_eq!(
            coord.finish_work("codex:work".to_owned(), work.batch_ids),
            ["first", "second", "follow-up", "latest"]
        );
    }

    #[test]
    fn explorer_select_arg_keeps_select_switch_outside_quotes() {
        assert_eq!(
            super::explorer_select_arg(std::path::Path::new(
                r"C:\Users\Test User\AppData\Local\QuotaBar\QuotaBar.log"
            )),
            r#"/select,"C:\Users\Test User\AppData\Local\QuotaBar\QuotaBar.log""#
        );
        assert_eq!(
            super::explorer_select_arg(std::path::Path::new(r"C:\Users\A,B\QuotaBar.log")),
            r#"/select,"C:\Users\A,B\QuotaBar.log""#
        );
    }

    #[test]
    fn missing_non_default_cursor_account_stays_isolated() {
        let dir = std::env::temp_dir().join(format!(
            "quotabar-cursor-stats-missing-{}",
            uuid::Uuid::new_v4()
        ));
        std::fs::create_dir_all(&dir).unwrap();

        let (plugin_id, account) =
            resolve_cursor_usage_stats_target(&dir, Some("cursor"), Some("cursor:work")).unwrap();
        assert_eq!(plugin_id, "cursor");
        let account = account.expect("missing non-default account must force an isolated override");
        assert_eq!(account.instance_id, "cursor:work");
        assert_eq!(account.credential.access_token, None);
        assert_eq!(account.credential.refresh_token, None);
        let err = quotabar_core::cursor_usage_export::query_usage_stats_for_account(
            &plugin_id,
            Some(&account),
            Some("20260101"),
            Some("20260102"),
            "model",
        )
        .unwrap_err();
        assert!(err.to_string().contains("Re-authenticate"));

        let (nightly_plugin_id, nightly_account) =
            resolve_cursor_usage_stats_target(&dir, None, Some("cursor-nightly:work")).unwrap();
        assert_eq!(nightly_plugin_id, "cursor-nightly");
        let nightly_account = nightly_account
            .expect("missing non-default nightly account must force an isolated override");
        assert_eq!(nightly_account.instance_id, "cursor-nightly:work");
        assert_eq!(nightly_account.credential.access_token, None);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn default_cursor_account_without_store_row_uses_default_auth() {
        let dir = std::env::temp_dir().join(format!(
            "quotabar-cursor-stats-default-{}",
            uuid::Uuid::new_v4()
        ));
        std::fs::create_dir_all(&dir).unwrap();

        let (plugin_id, account) =
            resolve_cursor_usage_stats_target(&dir, Some("cursor"), Some("cursor")).unwrap();
        assert_eq!(plugin_id, "cursor");
        assert!(account.is_none());

        let (nightly_plugin_id, nightly_account) =
            resolve_cursor_usage_stats_target(&dir, None, Some("cursor-nightly")).unwrap();
        assert_eq!(nightly_plugin_id, "cursor-nightly");
        assert!(nightly_account.is_none());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn stored_non_default_cursor_account_uses_saved_credentials() {
        let dir = std::env::temp_dir().join(format!(
            "quotabar-cursor-stats-stored-{}",
            uuid::Uuid::new_v4()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        provider_accounts::set_test_master_key(Some([7_u8; 32]));

        provider_accounts::upsert_account(
            &dir,
            ProviderAccount {
                instance_id: "cursor:work".to_string(),
                base_provider_id: "cursor".to_string(),
                label: "Work".to_string(),
                codex_home: None,
                credential: ProviderCredential {
                    access_token: Some("work-token".to_string()),
                    ..Default::default()
                },
            },
        )
        .unwrap();

        let (plugin_id, account) =
            resolve_cursor_usage_stats_target(&dir, Some("cursor"), Some("cursor:work")).unwrap();
        assert_eq!(plugin_id, "cursor");
        let account = account.expect("stored non-default account should resolve");
        assert_eq!(account.instance_id, "cursor:work");
        assert_eq!(account.credential.access_token.as_deref(), Some("work-token"));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn only_the_installed_automatic_update_launches_hidden() {
        let stored = serde_json::Value::String("1.2.0".to_string());
        assert!(super::launched_by_automatic_update(Some(&stored), "1.2.0"));
        assert!(!super::launched_by_automatic_update(Some(&stored), "1.1.0"));
        assert!(!super::launched_by_automatic_update(None, "1.2.0"));
    }

    #[test]
    fn missing_start_hidden_setting_shows_the_window() {
        assert!(!start_hidden_from_setting(None));
        assert!(should_show_main_window_on_launch(false));
    }

    #[test]
    fn start_hidden_true_keeps_the_window_closed() {
        let value = serde_json::Value::Bool(true);
        assert!(start_hidden_from_setting(Some(&value)));
        assert!(!should_show_main_window_on_launch(true));
    }

    #[test]
    fn non_boolean_start_hidden_setting_shows_the_window() {
        let value = serde_json::Value::String("yes".to_string());
        assert!(!start_hidden_from_setting(Some(&value)));
        assert!(should_show_main_window_on_launch(false));
    }
}
