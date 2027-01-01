//! Filesystem locations. The host passes the user's home and the app's private data directory at
//! configure time so the engine never guesses (sandbox containers, test homes, Windows profiles).

use std::path::{Path, PathBuf};
use std::sync::{OnceLock, RwLock};

/// Operating systems whose folder conventions differ. Passed explicitly to path helpers so tests
/// on one OS can cover another OS's lookup rules without reading the developer's real folders.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Platform {
    MacOs,
    Windows,
    Linux,
}

impl Platform {
    pub fn current() -> Self {
        if cfg!(target_os = "windows") {
            Platform::Windows
        } else if cfg!(target_os = "macos") {
            Platform::MacOs
        } else {
            Platform::Linux
        }
    }
}

#[derive(Clone, Debug)]
pub struct Paths {
    /// The user's home directory (`$HOME`, `%USERPROFILE%`).
    pub home: PathBuf,
    /// Private, writable engine state (macOS: `~/Library/Application Support/QuotaBar`,
    /// Windows: `%APPDATA%\com.tverma101.quotabar`).
    pub app_data: PathBuf,
}

fn slot() -> &'static RwLock<Option<Paths>> {
    static SLOT: OnceLock<RwLock<Option<Paths>>> = OnceLock::new();
    SLOT.get_or_init(|| RwLock::new(None))
}

pub fn configure(paths: Paths) {
    *slot().write().unwrap_or_else(|e| e.into_inner()) = Some(paths);
}

pub fn current() -> Paths {
    if let Some(paths) = slot().read().unwrap_or_else(|e| e.into_inner()).clone() {
        return paths;
    }
    let home = default_home();
    Paths {
        app_data: default_app_data(&home),
        home,
    }
}

pub fn home() -> PathBuf {
    current().home
}

pub fn app_data() -> PathBuf {
    current().app_data
}

/// Engine-owned cache directory for one component (created on demand by writers).
pub fn cache_dir(component: &str) -> PathBuf {
    app_data().join("engine-cache").join(component)
}

/// Expand a leading `~` / `~/` against the configured home (Swift `expandHome`).
pub fn expand_home(path: &str) -> PathBuf {
    if path == "~" {
        return home();
    }
    if let Some(rest) = path.strip_prefix("~/").or_else(|| path.strip_prefix("~\\")) {
        return home().join(rest);
    }
    PathBuf::from(path)
}

fn default_home() -> PathBuf {
    #[cfg(windows)]
    {
        if let Some(profile) = std::env::var_os("USERPROFILE") {
            return PathBuf::from(profile);
        }
    }
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."))
}

fn default_app_data(home: &Path) -> PathBuf {
    #[cfg(target_os = "macos")]
    {
        home.join("Library/Application Support/QuotaBar")
    }
    #[cfg(windows)]
    {
        std::env::var_os("APPDATA")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join("AppData/Roaming"))
            .join("com.tverma101.quotabar")
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        std::env::var_os("XDG_DATA_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".local/share"))
            .join("com.tverma101.quotabar")
    }
}

/// `~/.local/share` on every platform: several agent CLIs (Devin, OpenCode) use the XDG layout even
/// on macOS and Windows.
pub fn xdg_data_home() -> PathBuf {
    std::env::var_os("XDG_DATA_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home().join(".local/share"))
}

fn env_text(env: &dyn Fn(&str) -> Option<String>, name: &str) -> Option<String> {
    env(name)
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

fn expand_for(home: &Path, raw: &str) -> PathBuf {
    let raw = raw.trim();
    if raw == "~" {
        return home.to_path_buf();
    }
    match raw.strip_prefix("~/").or_else(|| raw.strip_prefix("~\\")) {
        Some(rest) => home.join(rest),
        None => PathBuf::from(raw),
    }
}

fn env_path(home: &Path, env: &dyn Fn(&str) -> Option<String>, name: &str) -> Option<PathBuf> {
    env_text(env, name).map(|value| expand_for(home, &value))
}

fn safe_relative(relative: &str) -> Option<&str> {
    let rel = relative
        .trim()
        .trim_start_matches(['/', '\\'])
        .trim_end_matches(['/', '\\']);
    if rel.is_empty()
        || rel.contains(':')
        || rel
            .split(['/', '\\'])
            .any(|part| part.is_empty() || part == "." || part == "..")
    {
        return None;
    }
    Some(rel)
}

#[cfg(windows)]
fn known_folder(id: &windows_sys::core::GUID) -> Option<PathBuf> {
    use windows_sys::Win32::System::Com::CoTaskMemFree;
    use windows_sys::Win32::UI::Shell::SHGetKnownFolderPath;
    let mut raw: *mut u16 = std::ptr::null_mut();
    // SAFETY: The shell owns the returned NUL-terminated string until CoTaskMemFree.
    let status = unsafe { SHGetKnownFolderPath(id, 0, std::ptr::null_mut(), &mut raw) };
    if status < 0 || raw.is_null() {
        return None;
    }
    // SAFETY: `raw` is a NUL-terminated UTF-16 buffer owned by the shell.
    let len = unsafe { (0..).take_while(|&i| *raw.add(i) != 0).count() };
    // SAFETY: The length came from scanning the same live buffer for its terminator.
    let text = String::from_utf16_lossy(unsafe { std::slice::from_raw_parts(raw, len) });
    // SAFETY: The buffer came from SHGetKnownFolderPath and is freed exactly once here.
    unsafe { CoTaskMemFree(raw as *const std::ffi::c_void) };
    let path = PathBuf::from(text);
    path.is_absolute().then_some(path)
}

/// The real Windows Roaming AppData known folder, including redirected profiles.
pub(crate) fn os_known_roaming_app_data() -> Option<PathBuf> {
    #[cfg(windows)]
    {
        known_folder(&windows_sys::Win32::UI::Shell::FOLDERID_RoamingAppData)
    }
    #[cfg(not(windows))]
    {
        None
    }
}

/// The real Windows LocalAppData known folder, including redirected profiles.
pub(crate) fn os_known_local_app_data() -> Option<PathBuf> {
    #[cfg(windows)]
    {
        known_folder(&windows_sys::Win32::UI::Shell::FOLDERID_LocalAppData)
    }
    #[cfg(not(windows))]
    {
        None
    }
}

/// The Roaming AppData known folder supplied by the host (a test host may return `None`).
pub fn known_roaming_app_data() -> Option<PathBuf> {
    crate::host::known_roaming_app_data()
}

/// The LocalAppData known folder supplied by the host (a test host may return `None`).
pub fn known_local_app_data() -> Option<PathBuf> {
    crate::host::known_local_app_data()
}

/// Roaming AppData for a platform. Windows prefers its redirected known folder, then `%APPDATA%`,
/// then `~/AppData/Roaming` (the same order as the Windows plugin host).
pub fn roaming_app_data_for(
    platform: Platform,
    home: &Path,
    env: &dyn Fn(&str) -> Option<String>,
    known_roaming: Option<&Path>,
) -> PathBuf {
    if platform == Platform::Windows {
        if let Some(known) = known_roaming.filter(|path| path.is_absolute()) {
            return known.to_path_buf();
        }
        if let Some(from_env) = env_path(home, env, "APPDATA") {
            return from_env;
        }
    }
    home.join("AppData/Roaming")
}

/// Local AppData for a platform. Windows prefers its redirected known folder, then `%LOCALAPPDATA%`,
/// then `~/AppData/Local`.
pub fn local_app_data_for(
    platform: Platform,
    home: &Path,
    env: &dyn Fn(&str) -> Option<String>,
    known_local: Option<&Path>,
) -> PathBuf {
    if platform == Platform::Windows {
        if let Some(known) = known_local.filter(|path| path.is_absolute()) {
            return known.to_path_buf();
        }
    }
    if let Some(from_env) = env_path(home, env, "LOCALAPPDATA") {
        return from_env;
    }
    home.join("AppData/Local")
}

/// Per-platform application-support root for Electron/VS Code style apps
/// (macOS `~/Library/Application Support`, Windows Roaming AppData, Linux `~/.config`).
pub fn platform_app_support_for(
    platform: Platform,
    home: &Path,
    env: &dyn Fn(&str) -> Option<String>,
    known_roaming: Option<&Path>,
) -> PathBuf {
    match platform {
        Platform::MacOs => home.join("Library/Application Support"),
        Platform::Windows => roaming_app_data_for(platform, home, env, known_roaming),
        Platform::Linux => env_path(home, env, "XDG_CONFIG_HOME")
            .filter(|path| path.is_absolute())
            .unwrap_or_else(|| home.join(".config")),
    }
}

/// Per-platform application-support root for Electron/VS Code style apps
/// (macOS `~/Library/Application Support`, Windows Roaming AppData, Linux `~/.config`).
pub fn platform_app_support() -> PathBuf {
    platform_app_support_for(
        Platform::current(),
        &home(),
        &crate::host::env_var,
        known_roaming_app_data().as_deref(),
    )
}

/// Candidate locations for one relative file under an application-support root, matching the
/// Windows plugin host's `firstExistingAppSupport` order. On Windows the redirected Roaming
/// AppData folder comes first, then the historical profile folders. Non-Windows keeps the legacy
/// order so existing macOS/Linux lookups stay unchanged.
pub fn app_support_candidates_for(
    relative: &str,
    platform: Platform,
    home: &Path,
    env: &dyn Fn(&str) -> Option<String>,
    known_roaming: Option<&Path>,
) -> Vec<PathBuf> {
    let Some(rel) = safe_relative(relative) else {
        return Vec::new();
    };
    let mut candidates = Vec::new();
    let mut push = |path: PathBuf| {
        if !candidates.contains(&path) {
            candidates.push(path);
        }
    };
    if platform == Platform::Windows {
        push(roaming_app_data_for(platform, home, env, known_roaming).join(rel));
        push(home.join("AppData/Roaming").join(rel));
        push(home.join(".config").join(rel));
        push(home.join("Library/Application Support").join(rel));
    } else {
        push(home.join(".config").join(rel));
        push(home.join("Library/Application Support").join(rel));
        push(home.join("AppData/Roaming").join(rel));
    }
    candidates
}

/// First existing candidate path, or `None` when none exists.
pub fn first_existing_path(paths: &[PathBuf]) -> Option<PathBuf> {
    paths.iter().find(|path| path.exists()).cloned()
}

/// First existing app-support candidate for a relative file.
pub fn first_existing_app_support_for(
    relative: &str,
    platform: Platform,
    home: &Path,
    env: &dyn Fn(&str) -> Option<String>,
    known_roaming: Option<&Path>,
) -> Option<PathBuf> {
    first_existing_path(&app_support_candidates_for(
        relative,
        platform,
        home,
        env,
        known_roaming,
    ))
}

/// Where a newly saved app-support file belongs: the first candidate (Roaming AppData on Windows,
/// `~/.config` on macOS/Linux).
pub fn app_support_write_path_for(
    relative: &str,
    platform: Platform,
    home: &Path,
    env: &dyn Fn(&str) -> Option<String>,
    known_roaming: Option<&Path>,
) -> Option<PathBuf> {
    app_support_candidates_for(relative, platform, home, env, known_roaming)
        .into_iter()
        .next()
}

/// Config-file candidates for a `~/.config`-style relative path. Windows checks Roaming AppData
/// first and keeps the historical locations as fallbacks; other platforms keep the single existing
/// `~/.config` path so macOS behavior does not change.
pub fn config_paths_for(
    relatives: &[&str],
    platform: Platform,
    home: &Path,
    env: &dyn Fn(&str) -> Option<String>,
    known_roaming: Option<&Path>,
) -> Vec<PathBuf> {
    let mut paths = Vec::new();
    for relative in relatives {
        let candidates = if platform == Platform::Windows {
            app_support_candidates_for(relative, platform, home, env, known_roaming)
        } else {
            safe_relative(relative)
                .map(|rel| vec![expand_for(home, &format!("~/.config/{rel}"))])
                .unwrap_or_default()
        };
        for path in candidates {
            if !paths.contains(&path) {
                paths.push(path);
            }
        }
    }
    paths
}

/// Write `bytes` to `path` atomically (temp file + rename) so readers never see a torn cache.
pub fn write_atomic(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    // Unique per call, not just per process: two threads persisting the same
    // cache file must not share one temp file (interleaved writes would tear
    // the content, and one rename would steal the other's temp file).
    static COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let nonce = COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let tmp = path.with_extension(format!("tmp-{}-{nonce}", std::process::id()));
    std::fs::write(&tmp, bytes)?;
    std::fs::rename(&tmp, path).inspect_err(|_| {
        let _ = std::fs::remove_file(&tmp);
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn env_from<'a>(pairs: &'a [(&'a str, &'a str)]) -> impl Fn(&str) -> Option<String> + 'a {
        move |name| {
            pairs
                .iter()
                .find(|(key, _)| *key == name)
                .map(|(_, value)| (*value).to_string())
        }
    }

    #[test]
    fn windows_app_support_candidates_prefer_redirected_roaming_then_profile_fallbacks() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("Users/dana");
        let redirected = temp.path().join("Redirected Roaming");
        let env = env_from(&[("APPDATA", "/ignored/AppData")]);
        let candidates = app_support_candidates_for(
            "quotabar/zai.json",
            Platform::Windows,
            &home,
            &env,
            Some(&redirected),
        );
        assert_eq!(
            candidates,
            vec![
                redirected.join("quotabar/zai.json"),
                home.join("AppData/Roaming/quotabar/zai.json"),
                home.join(".config/quotabar/zai.json"),
                home.join("Library/Application Support/quotabar/zai.json"),
            ]
        );
    }

    #[test]
    fn windows_app_support_candidates_use_appdata_when_known_folder_is_absent() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("Users/dana");
        let env = env_from(&[("APPDATA", "/profiles/dana/AppData/Roaming")]);
        let candidates =
            app_support_candidates_for("Claude/config.json", Platform::Windows, &home, &env, None);
        assert_eq!(
            candidates[0],
            PathBuf::from("/profiles/dana/AppData/Roaming/Claude/config.json")
        );
        assert!(candidates.contains(&home.join("AppData/Roaming/Claude/config.json")));
    }

    #[test]
    fn windows_app_support_candidates_dedupe_default_roaming_folder() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("Users/dana");
        let env = env_from(&[]);
        let candidates =
            app_support_candidates_for("Claude/config.json", Platform::Windows, &home, &env, None);
        assert_eq!(
            candidates,
            vec![
                home.join("AppData/Roaming/Claude/config.json"),
                home.join(".config/Claude/config.json"),
                home.join("Library/Application Support/Claude/config.json"),
            ]
        );
    }

    #[test]
    fn non_windows_candidates_keep_the_legacy_order() {
        let home = Path::new("/Users/dana");
        let env = env_from(&[("APPDATA", "/ignored")]);
        for platform in [Platform::MacOs, Platform::Linux] {
            assert_eq!(
                app_support_candidates_for(
                    "openrouter/key.json",
                    platform,
                    home,
                    &env,
                    Some(Path::new("/redirected")),
                ),
                vec![
                    home.join(".config/openrouter/key.json"),
                    home.join("Library/Application Support/openrouter/key.json"),
                    home.join("AppData/Roaming/openrouter/key.json"),
                ]
            );
        }
    }

    #[test]
    fn app_support_candidates_reject_escaping_relative_paths() {
        let env = env_from(&[]);
        for bad in ["", "   ", "C:/Windows/x", "../secret", "a/../../b", "a//b"] {
            assert!(
                app_support_candidates_for(
                    bad,
                    Platform::Windows,
                    Path::new("/tmp/home"),
                    &env,
                    None,
                )
                .is_empty(),
                "{bad:?} must not escape the app-support root"
            );
        }
        assert_eq!(
            app_support_candidates_for(
                "/quotabar/zai.json",
                Platform::Windows,
                Path::new("/tmp/home"),
                &env,
                Some(Path::new("/tmp/roaming")),
            )[0],
            PathBuf::from("/tmp/roaming/quotabar/zai.json")
        );
    }

    #[test]
    fn local_app_data_prefers_known_folder_then_env_then_fallback() {
        let home = Path::new("/Users/dana");
        let env = env_from(&[("LOCALAPPDATA", "/profiles/dana/AppData/Local")]);
        assert_eq!(
            local_app_data_for(
                Platform::Windows,
                home,
                &env,
                Some(Path::new("/known/Local")),
            ),
            PathBuf::from("/known/Local")
        );
        assert_eq!(
            local_app_data_for(Platform::Windows, home, &env, None),
            PathBuf::from("/profiles/dana/AppData/Local")
        );
        assert_eq!(
            local_app_data_for(Platform::MacOs, home, &env_from(&[]), None),
            home.join("AppData/Local")
        );
    }

    #[test]
    fn first_existing_candidate_wins_with_temp_files() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("home");
        let roaming = temp.path().join("roaming");
        let env = env_from(&[]);
        let second = roaming.join("devin/credentials.toml");
        let first = home.join(".config/devin/credentials.toml");
        std::fs::create_dir_all(first.parent().unwrap()).unwrap();
        std::fs::write(&first, "first").unwrap();
        assert_eq!(
            first_existing_app_support_for(
                "devin/credentials.toml",
                Platform::Windows,
                &home,
                &env,
                Some(&roaming),
            ),
            Some(first.clone())
        );
        assert!(second.parent().is_some());
        let empty = tempfile::tempdir().unwrap();
        assert_eq!(
            first_existing_app_support_for(
                "devin/credentials.toml",
                Platform::Windows,
                empty.path(),
                &env,
                Some(&roaming),
            ),
            None
        );
    }

    #[test]
    fn config_paths_keep_filename_priority_and_windows_fallbacks() {
        let home = Path::new("/Users/dana");
        let env = env_from(&[]);
        let relatives = ["quotabar/zai.json", "zai/key.json"];
        let windows = config_paths_for(
            &relatives,
            Platform::Windows,
            home,
            &env,
            Some(Path::new("/redirected")),
        );
        assert_eq!(windows[0], PathBuf::from("/redirected/quotabar/zai.json"));
        assert!(
            windows
                .iter()
                .position(|p| p.ends_with("quotabar/zai.json"))
                .unwrap()
                < windows
                    .iter()
                    .position(|p| p.ends_with("zai/key.json"))
                    .unwrap()
        );
        let mac = config_paths_for(&relatives, Platform::MacOs, home, &env, None);
        assert_eq!(
            mac,
            vec![
                home.join(".config/quotabar/zai.json"),
                home.join(".config/zai/key.json"),
            ]
        );
    }

    #[test]
    fn platform_app_support_for_matches_each_os() {
        let home = Path::new("/Users/dana");
        let env = env_from(&[("XDG_CONFIG_HOME", "/xdg/config")]);
        assert_eq!(
            platform_app_support_for(Platform::MacOs, home, &env, None),
            home.join("Library/Application Support")
        );
        assert_eq!(
            platform_app_support_for(Platform::Linux, home, &env, None),
            PathBuf::from("/xdg/config")
        );
        assert_eq!(
            platform_app_support_for(
                Platform::Windows,
                home,
                &env,
                Some(Path::new("/redirected/roaming")),
            ),
            PathBuf::from("/redirected/roaming")
        );
    }

    #[test]
    fn concurrent_writes_to_one_path_never_publish_torn_content() {
        // Two refresh paths can persist the same cache file at once. Each
        // writer used the same pid-derived temp name, so their writes could
        // interleave in one temp file and rename a mixture into place (or
        // fail the rename when the other writer moved the temp first).
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("cache.json");
        let payloads: Vec<Vec<u8>> = (0..4u8).map(|byte| vec![b'A' + byte; 256 * 1024]).collect();
        let mut handles = Vec::new();
        for payload in &payloads {
            let path = path.clone();
            let payload = payload.clone();
            handles.push(std::thread::spawn(move || {
                for _ in 0..25 {
                    write_atomic(&path, &payload).unwrap();
                }
            }));
        }
        for handle in handles {
            handle.join().unwrap();
        }
        let final_bytes = std::fs::read(&path).unwrap();
        assert!(
            payloads.iter().any(|payload| payload == &final_bytes),
            "final cache content is a torn mixture of concurrent writes ({} bytes)",
            final_bytes.len()
        );
    }
}
