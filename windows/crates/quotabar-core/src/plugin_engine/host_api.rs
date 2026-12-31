use crate::log_redaction::redact_absolute_paths;
use aes_gcm::{
    AesGcm, Nonce,
    aead::{Aead, KeyInit, OsRng, generic_array::typenum::U16, rand_core::RngCore},
    aes::Aes256,
};
use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64_STANDARD};
use crate::provider_accounts::{self, ProviderAccountContext, ProviderCredential};
use rquickjs::{function::Rest, Ctx, Exception, Function, Object};
use rusqlite::Connection;
use serde_json::{Map, Value as JsonValue};
use sha1::Sha1;
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::cell::RefCell;
#[cfg(test)]
use std::collections::VecDeque;

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::rc::Rc;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

const MIN_BLOCKING_TIMEOUT: Duration = Duration::from_millis(1);

#[derive(Default)]
pub(crate) struct DeferredUsageBuffer {
    payloads: Vec<String>,
    bytes: usize,
}

impl DeferredUsageBuffer {
    pub(crate) fn push(&mut self, payload: String) -> Result<(), &'static str> {
        // Charge the Vec slot too, so many empty payloads cannot bypass the cap.
        let charge = payload
            .len()
            .saturating_add(std::mem::size_of::<String>());
        if self.bytes.saturating_add(charge) > MAX_DEFERRED_USAGE_BYTES {
            return Err("usageDaily payload limit exceeded");
        }
        self.bytes += charge;
        self.payloads.push(payload);
        Ok(())
    }

    pub(crate) fn take(&mut self) -> Vec<String> {
        self.bytes = 0;
        std::mem::take(&mut self.payloads)
    }
}

pub(crate) type DeferredUsage = Rc<RefCell<DeferredUsageBuffer>>;
type CachedGoResponse = Arc<Mutex<Option<Result<String, String>>>>;

#[derive(Default)]
pub struct OpenCodeGoProbeBatch {
    responses: Mutex<HashMap<[u8; 32], CachedGoResponse>>,
}

pub(crate) struct ProbeNetwork {
    pub deadline: ProbeDeadline,
    pub opencode_go_batch: Option<Arc<OpenCodeGoProbeBatch>>,
    pub deferred_usage: Option<DeferredUsage>,
}

impl OpenCodeGoProbeBatch {
    fn response_slot(&self, req: &HttpReqParams) -> Option<CachedGoResponse> {
        if req.url != "https://opencode.ai/zen/go/v1/usage"
            || req.method.as_deref().unwrap_or("GET") != "GET"
            || req.body_text.is_some()
            || req.dangerously_ignore_tls.unwrap_or(false)
            || req.http1_only.unwrap_or(false)
        {
            return None;
        }
        let key = req.headers.as_ref()?.get("Authorization")?.strip_prefix("Bearer ")?;
        if key.is_empty() {
            return None;
        }
        Some(self.responses
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entry(Sha256::digest(key.as_bytes()).into())
            .or_default()
            .clone())
    }
}

#[derive(Clone, Copy, Debug)]
pub(crate) struct ProbeDeadline {
    expires_at: Option<Instant>,
}

impl ProbeDeadline {
    pub(crate) fn none() -> Self {
        Self { expires_at: None }
    }

    pub(crate) fn at(expires_at: Instant) -> Self {
        Self {
            expires_at: Some(expires_at),
        }
    }

    pub(crate) fn has_elapsed(self) -> bool {
        self.expires_at
            .map(|expires_at| Instant::now() >= expires_at)
            .unwrap_or(false)
    }

    /// Latest moment optional lookups may run without costing the probe its result.
    fn optional_work_limit(self) -> Option<Instant> {
        self.expires_at
            .map(|expires_at| expires_at.checked_sub(Duration::from_secs(4)).unwrap_or(expires_at))
    }

    fn clamp_duration(self, requested: Duration) -> Option<Duration> {
        let Some(expires_at) = self.expires_at else {
            return Some(requested);
        };
        let remaining = expires_at
            .checked_duration_since(Instant::now())
            .filter(|remaining| *remaining >= MIN_BLOCKING_TIMEOUT)?;
        Some(requested.min(remaining))
    }
}

fn log_probe_deadline_skip(plugin_id: &str, operation: &str) {
    log::warn!(
        "[plugin:{}] {} skipped: probe timed out",
        plugin_id,
        operation
    );
}

const WHITELISTED_ENV_VARS: [&str; 30] = [
    "CODEX_HOME",
    "HERMES_HOME",
    "OPENCODE_DATA_DIR",
    "XDG_DATA_HOME",
    "CLAUDE_CONFIG_DIR",
    "CLAUDE_CODE_OAUTH_TOKEN",
    "CROFAI_API_KEY",
    "USER_TYPE",
    "USE_STAGING_OAUTH",
    "USE_LOCAL_OAUTH",
    "CLAUDE_CODE_CUSTOM_OAUTH_URL",
    "CLAUDE_CODE_OAUTH_CLIENT_ID",
    "CLAUDE_LOCAL_OAUTH_API_BASE",
    "ZAI_API_KEY",
    "GLM_API_KEY",
    "MINIMAX_API_KEY",
    "MINIMAX_API_TOKEN",
    "MINIMAX_CN_API_KEY",
    "SYNTHETIC_API_KEY",
    "PI_CODING_AGENT_DIR",
    "COMMAND_CODE_API_KEY",
    "DEEPSEEK_API_KEY",
    "DEEPSEEK_INITIAL_BALANCE",
    "OLLAMA_API_KEY",
    "OLLAMA_HOST",
    "OLLAMA_SESSION_COOKIE",
    "OLLAMA_COOKIE",
    "GEMINI_COOKIE",
    "NEURALWATT_API_KEY",
    "FIREWORKS_API_KEY",
];

const FIRECTL_TIMEOUT_SECS: u64 = 15;
const FIRECTL_POLL_INTERVAL_MS: u64 = 50;
const MAX_CAPTURED_BYTES: u64 = 16 * 1024 * 1024;
const MAX_DEFERRED_USAGE_BYTES: usize = 16 * 1024 * 1024;

fn last_non_empty_trimmed_line(text: &str) -> Option<String> {
    text.lines()
        .map(|line| line.trim())
        .rev()
        .find(|line| !line.is_empty())
        .map(|line| line.to_string())
}

fn sanitize_env_value(text: &str) -> Option<String> {
    static ANSI_RE: OnceLock<regex_lite::Regex> = OnceLock::new();
    let ansi_re = ANSI_RE
        .get_or_init(|| regex_lite::Regex::new(r"\x1B\[[0-?]*[ -/]*[@-~]").expect("valid ansi regex"));
    let mut cleaned = ansi_re.replace_all(text, "").into_owned();
    cleaned.retain(|ch| ch == '\n' || ch == '\r' || ch == '\t' || !ch.is_control());
    last_non_empty_trimmed_line(&cleaned)
}

#[cfg(any(not(target_os = "windows"), test))]
fn extract_marked_value(text: &str, start_marker: &str, end_marker: &str) -> Option<String> {
    let start = text.find(start_marker)?;
    let after_start = &text[start + start_marker.len()..];
    let end = after_start.find(end_marker)?;
    sanitize_env_value(&after_start[..end])
}

#[cfg(any(not(target_os = "windows"), test))]
fn parse_interactive_shell_env_output(
    text: &str,
    start_marker: &str,
    end_marker: &str,
) -> Option<String> {
    if let Some(marked) = extract_marked_value(text, start_marker, end_marker) {
        return Some(marked);
    }

    let has_complete_markers = text.contains(start_marker) && text.contains(end_marker);
    if has_complete_markers {
        return None;
    }

    sanitize_env_value(text)
}

fn read_env_from_process(name: &str) -> Option<String> {
    let value = std::env::var(name).ok()?;
    sanitize_env_value(&value)
}

/// Hide the console window a console child process would otherwise open from the GUI app.
fn command_without_console_window(command: &mut Command) -> &mut Command {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x0800_0000);
    }
    command
}

fn read_command_stdout(program: &str, args: &[&str]) -> Option<String> {
    let mut command = Command::new(program);
    command.args(args);
    let output = command_without_console_window(&mut command).output().ok()?;
    if !output.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&output.stdout).into_owned())
}

fn read_env_value_via_command(program: &str, args: &[&str]) -> Option<String> {
    let stdout = read_command_stdout(program, args)?;
    sanitize_env_value(&stdout)
}

#[cfg(not(target_os = "windows"))]
fn terminal_env_cache() -> &'static Mutex<HashMap<String, Option<String>>> {
    static CACHE: OnceLock<Mutex<HashMap<String, Option<String>>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

#[cfg(not(target_os = "windows"))]
fn shell_from_env() -> Option<String> {
    let shell = std::env::var("SHELL").ok()?;
    let trimmed = shell.trim();
    if trimmed.is_empty() {
        return None;
    }
    let file = std::path::Path::new(trimmed).file_name()?.to_string_lossy();
    let allowed = file == "zsh" || file == "bash" || file == "fish";
    if allowed {
        Some(trimmed.to_string())
    } else {
        None
    }
}

#[cfg(not(target_os = "windows"))]
fn read_env_from_interactive_shell(program: &str, name: &str) -> Option<String> {
    const START_MARKER: &str = "__OPENUSAGE_ENV_START__";
    const END_MARKER: &str = "__OPENUSAGE_ENV_END__";

    let script = format!(
        "printf '{}\\n'; printenv {}; printf '{}\\n'",
        START_MARKER, name, END_MARKER
    );
    let output = read_command_stdout(program, &["-ilc", script.as_str()])?;
    parse_interactive_shell_env_output(&output, START_MARKER, END_MARKER)
}

#[cfg(not(target_os = "windows"))]
fn read_env_from_interactive_shells(name: &str) -> Option<String> {
    let mut programs: Vec<String> = Vec::new();

    if let Some(shell) = shell_from_env() {
        programs.push(shell);
    }

    for program in [
        "/bin/zsh",
        "/bin/bash",
        "/opt/homebrew/bin/fish",
        "/usr/local/bin/fish",
        "/opt/local/bin/fish",
    ] {
        if !programs.iter().any(|p| p == program) {
            programs.push(program.to_string());
        }
    }

    for program in programs {
        if let Some(value) = read_env_from_interactive_shell(program.as_str(), name) {
            return Some(value);
        }
    }

    None
}

pub(crate) fn resolve_env_value(name: &str) -> Option<String> {
    // A list may span multiple lines. Shell sanitization keeps only the last line.
    #[cfg(windows)]
    if name == "QUOTABAR_OPENCODE_HISTORY_DIRS" {
        return std::env::var(name).ok().filter(|v| !v.trim().is_empty())
            .or_else(|| quotabar_engine::windows_environment::persisted_path(name));
    }
    // Prefer the current process env (fast + supports launchctl/terminal-launch).
    if let Some(value) = read_env_from_process(name) {
        return Some(value);
    }

    // Use only persisted path settings. Shell lookup is neither needed nor reliable on Windows.
    #[cfg(target_os = "windows")]
    {
        return quotabar_engine::windows_environment::persisted_path(name)
            .and_then(|value| sanitize_env_value(&value));
    }

    #[cfg(not(target_os = "windows"))]
    {
        // Native scans use process values for these overrides. Don't launch a
        // login shell on a timer or select a different history in the card.
        if matches!(name, "OPENCODE_DB" | "AMP_DATA_DIR") {
            return None;
        }
        if let Ok(cache) = terminal_env_cache().lock() {
            if let Some(cached) = cache.get(name) {
                return cached.clone();
            }
        }

        // Tests must not depend on the developer's login shell, and starting one per name is slow.
        let resolved = if cfg!(test) { None } else { read_env_from_interactive_shells(name) };
        if let Ok(mut cache) = terminal_env_cache().lock() {
            cache.insert(name.to_string(), resolved.clone());
        }
        resolved
    }
}

fn current_macos_keychain_account_from_user_env(user_env: Option<String>) -> String {
    user_env
        .and_then(|value| {
            let trimmed = value.trim();
            if trimmed.is_empty() {
                None
            } else {
                Some(trimmed.to_string())
            }
        })
        .or_else(|| read_env_value_via_command("id", &["-un"]))
        .unwrap_or_else(|| "quotabar-user".to_string())
}

fn current_macos_keychain_account() -> String {
    current_macos_keychain_account_from_user_env(read_env_from_process("USER"))
}

pub(crate) fn current_platform_keychain_account() -> String {
    if cfg!(target_os = "macos") {
        current_macos_keychain_account()
    } else {
        current_macos_keychain_account_from_user_env(
            read_env_from_process("USER").or_else(|| read_env_from_process("USERNAME")),
        )
    }
}

fn keychain_find_generic_password_args(service: &str) -> Vec<OsString> {
    vec![
        OsString::from("find-generic-password"),
        OsString::from("-s"),
        OsString::from(service),
        OsString::from("-w"),
    ]
}

fn keychain_find_generic_password_args_for_account(service: &str, account: &str) -> Vec<OsString> {
    vec![
        OsString::from("find-generic-password"),
        OsString::from("-a"),
        OsString::from(account),
        OsString::from("-s"),
        OsString::from(service),
        OsString::from("-w"),
    ]
}

fn keychain_add_generic_password_args(service: &str, value: &str) -> Vec<OsString> {
    vec![
        OsString::from("add-generic-password"),
        OsString::from("-U"),
        OsString::from("-s"),
        OsString::from(service),
        OsString::from("-w"),
        OsString::from(value),
    ]
}

fn keychain_add_generic_password_args_for_account(
    service: &str,
    account: &str,
    value: &str,
) -> Vec<OsString> {
    vec![
        OsString::from("add-generic-password"),
        OsString::from("-U"),
        OsString::from("-a"),
        OsString::from(account),
        OsString::from("-s"),
        OsString::from(service),
        OsString::from("-w"),
        OsString::from(value),
    ]
}

/// Redact sensitive value to first4...last4 format (UTF-8 safe)
fn redact_value(value: &str) -> String {
    let mut count = 0usize;
    let mut first4_end = 0usize;
    let mut last_starts = [0usize; 4];
    for (idx, ch) in value.char_indices() {
        count += 1;
        if count == 4 {
            first4_end = idx + ch.len_utf8();
        }
        last_starts = [last_starts[1], last_starts[2], last_starts[3], idx];
    }
    if count <= 12 {
        "[REDACTED]".to_string()
    } else {
        format!("{}...{}", &value[..first4_end], &value[last_starts[0]..])
    }
}

/// Redact sensitive query parameters in URL
fn redact_url(url: &str) -> String {
    static ACCOUNT_PATH_PATTERN: OnceLock<regex_lite::Regex> = OnceLock::new();
    let account_path_pattern = ACCOUNT_PATH_PATTERN.get_or_init(|| {
        regex_lite::Regex::new(r"(?P<prefix>/accounts/)(?P<value>[^/?#]+)")
            .expect("valid account path regex")
    });
    let sensitive_params = [
        "key",
        "api_key",
        "apikey",
        "token",
        "access_token",
        "secret",
        "password",
        "auth",
        "authorization",
        "bearer",
        "credential",
        "user",
        "user_id",
        "userid",
        "account_id",
        "accountid",
        "profilearn",
        "profile_arn",
        "email",
        "login",
        "cookie",
        "sid",
        "sapisid",
    ];

    let url = account_path_pattern
        .replace_all(url, |caps: &regex_lite::Captures| {
            format!("{}{}", &caps["prefix"], redact_value(&caps["value"]))
        })
        .to_string();

    if let Some(query_start) = url.find('?') {
        let (base, query) = url.split_at(query_start + 1);
        let redacted_params: Vec<String> = query
            .split('&')
            .map(|param| {
                if let Some(eq_pos) = param.find('=') {
                    let (name, value) = param.split_at(eq_pos);
                    let value = &value[1..]; // skip '='
                    let name_lower = name.to_lowercase();
                    if sensitive_params.iter().any(|s| name_lower.contains(s)) && !value.is_empty()
                    {
                        format!("{}={}", name, redact_value(value))
                    } else {
                        param.to_string()
                    }
                } else {
                    param.to_string()
                }
            })
            .collect();
        format!("{}{}", base, redacted_params.join("&"))
    } else {
        url
    }
}

fn redact_google_cookie_pairs(text: &str) -> String {
    static COOKIE_PAIR_RE: OnceLock<regex_lite::Regex> = OnceLock::new();
    let cookie_pair_re = COOKIE_PAIR_RE.get_or_init(|| {
        regex_lite::Regex::new(
            r"(?i)(__Secure-1PSIDTS|__Secure-1PAPISID|__Secure-3PSID|__Secure-1PSID|SAPISID|APISID|HSID|SSID|SIDCC|NID|SID)=([^\s;]+)",
        )
        .expect("valid google cookie pair regex")
    });
    cookie_pair_re
        .replace_all(text, |caps: &regex_lite::Captures| {
            format!("{}={}", &caps[1], redact_value(&caps[2]))
        })
        .into_owned()
}

struct RedactionPatterns {
    jwt: regex_lite::Regex,
    api_key: regex_lite::Regex,
    devin_session: regex_lite::Regex,
    json_keys: regex_lite::Regex,
    email: regex_lite::Regex,
}

fn body_redaction_patterns() -> &'static RedactionPatterns {
    static PATTERNS: OnceLock<RedactionPatterns> = OnceLock::new();
    PATTERNS.get_or_init(|| RedactionPatterns {
        // JWTs and JWEs (eyJ... with 3 to 5 dot-separated segments, e.g. next-auth session cookies).
        jwt: regex_lite::Regex::new(r"eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*(?:\.[A-Za-z0-9_-]+){1,3}")
            .expect("valid jwt redaction regex"),
        api_key: regex_lite::Regex::new(r#"(?:sk-|pk-|api_|key_|secret_)[A-Za-z0-9_-]{12,}"#)
            .expect("valid api key redaction regex"),
        devin_session: regex_lite::Regex::new(r#"devin-session-token\$[^\s"',}\]]+"#)
            .expect("valid devin session redaction regex"),
        // Consume escaped quotes as part of the value, including a malformed value ending at EOF.
        json_keys: regex_lite::Regex::new(
            r#""((?i:name|password|token|access_token|refresh_token|secret|api_key|apiKey|authorization|bearer|credential|cookie|set-cookie|session_token|sessionToken|auth_token|authToken|id_token|idToken|accessToken|refreshToken|user_id|userId|account_id|accountId|team_id|teamId|org_id|orgId|account_display_name|accountDisplayName|payment_id|paymentId|profile_arn|profileArn|email|login|username|rpc_token|simpleToken|analytics_tracking_id|uuid))"\s*:\s*"((?:\\[\s\S]|[^"\\])*)("|\\?\z)"#,
        )
        .expect("valid json key redaction regex"),
        email: regex_lite::Regex::new(r"[A-Za-z0-9._%+-]+@(?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,}")
            .expect("valid email redaction regex"),
    })
}

struct LogRedactionPatterns {
    email: regex_lite::Regex,
    jwt: regex_lite::Regex,
    api_key: regex_lite::Regex,
    devin_session: regex_lite::Regex,
    account: regex_lite::Regex,
}

fn log_redaction_patterns() -> &'static LogRedactionPatterns {
    static PATTERNS: OnceLock<LogRedactionPatterns> = OnceLock::new();
    PATTERNS.get_or_init(|| LogRedactionPatterns {
        email: regex_lite::Regex::new(r"[A-Za-z0-9._%+-]+@(?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,}")
            .expect("valid email redaction regex"),
        jwt: regex_lite::Regex::new(r"eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+")
            .expect("valid jwt redaction regex"),
        api_key: regex_lite::Regex::new(r#"(?:sk-|pk-|api_|key_|secret_)[A-Za-z0-9_-]{12,}"#)
            .expect("valid api key redaction regex"),
        devin_session: regex_lite::Regex::new(r#"devin-session-token\$[^\s"',}\]]+"#)
            .expect("valid devin session redaction regex"),
        account: regex_lite::Regex::new(r#"(account=)([^,\s]+)"#)
            .expect("valid account redaction regex"),
    })
}

fn redact_matches(
    text: &mut String,
    re: &regex_lite::Regex,
    mut replace: impl FnMut(&regex_lite::Captures) -> String,
) {
    if let std::borrow::Cow::Owned(redacted) =
        re.replace_all(text.as_str(), |caps: &regex_lite::Captures| replace(caps))
    {
        *text = redacted;
    }
}

/// Redact sensitive patterns in response body for logging
fn redact_body(body: &str) -> String {
    let patterns = body_redaction_patterns();
    // Match sensitive JSON fields on the original text. Generic cookie or
    // token substitutions can alter escape sequences and expose a suffix if
    // they run first. Only non-credential identity fields retain masked hints.
    let mut result = body.to_string();
    redact_matches(&mut result, &patterns.json_keys, |caps| {
        let identity_field = matches!(
            caps[1].to_ascii_lowercase().as_str(),
            "name" | "user_id" | "userid" | "account_id" | "accountid"
                | "team_id" | "teamid" | "org_id" | "orgid"
                | "account_display_name" | "accountdisplayname"
                | "payment_id" | "paymentid" | "profile_arn" | "profilearn"
                | "email" | "login" | "username" | "analytics_tracking_id" | "uuid"
        );
        let value = if !identity_field || &caps[3] != "\"" || caps[2].contains('\\') {
            "[REDACTED]".to_string()
        } else {
            redact_value(&caps[2])
        };
        format!("\"{}\": \"{}\"", &caps[1], value)
    });
    result = redact_google_cookie_pairs(&result);
    redact_matches(&mut result, &patterns.jwt, |caps| redact_value(&caps[0]));
    redact_matches(&mut result, &patterns.api_key, |caps| redact_value(&caps[0]));
    redact_matches(&mut result, &patterns.devin_session, |caps| {
        redact_value(&caps[0])
    });
    redact_matches(&mut result, &patterns.email, |caps| redact_value(&caps[0]));
    redact_absolute_paths(&result)
}

/// Redact a bounded complete response, or omit the preview when it is oversized.
fn redact_body_preview(body: &str) -> String {
    const MAX_REDACTED_PREFIX: usize = 8192;
    const MAX_REDACTION_INPUT: usize = 12_288;
    // Cutting raw input can sever a recognized secret from its closing quote.
    // No fixed lookahead margin can establish safety for arbitrarily long values.
    if body.len() > MAX_REDACTION_INPUT {
        return format!("[body preview omitted: {} bytes]", body.len());
    }
    let mut redacted = redact_body(body);
    let mut cut = MAX_REDACTED_PREFIX.min(redacted.len());
    while !redacted.is_char_boundary(cut) {
        cut -= 1;
    }
    redacted.truncate(cut);
    redacted
}

/// Lightweight redaction for plugin log messages (JWT + API key patterns only).
fn redact_log_message(msg: &str) -> String {
    let patterns = log_redaction_patterns();
    let mut result = redact_google_cookie_pairs(msg);
    redact_matches(&mut result, &patterns.email, |caps| redact_value(&caps[0]));
    redact_matches(&mut result, &patterns.jwt, |caps| redact_value(&caps[0]));
    redact_matches(&mut result, &patterns.api_key, |caps| redact_value(&caps[0]));
    redact_matches(&mut result, &patterns.devin_session, |caps| {
        redact_value(&caps[0])
    });
    redact_matches(&mut result, &patterns.account, |caps| {
        format!("{}{}", &caps[1], redact_value(&caps[2]))
    });
    redact_absolute_paths(&result)
}

fn decrypt_aes_256_gcm_envelope(envelope: &str, key_b64: &str) -> Result<String, String> {
    let trimmed_envelope = envelope.trim();
    let trimmed_key = key_b64.trim();
    let parts: Vec<&str> = trimmed_envelope.split(':').collect();
    if parts.len() != 3 {
        return Err("invalid AES-GCM envelope".to_string());
    }

    let key = BASE64_STANDARD
        .decode(trimmed_key)
        .map_err(|e| format!("invalid base64 key: {}", e))?;
    if key.len() != 32 {
        return Err(format!(
            "invalid AES-256 key length: expected 32 bytes, got {}",
            key.len()
        ));
    }

    let iv = BASE64_STANDARD
        .decode(parts[0])
        .map_err(|e| format!("invalid base64 iv: {}", e))?;
    if iv.len() != 16 {
        return Err(format!(
            "invalid AES-GCM iv length: expected 16 bytes, got {}",
            iv.len()
        ));
    }

    let tag = BASE64_STANDARD
        .decode(parts[1])
        .map_err(|e| format!("invalid base64 auth tag: {}", e))?;
    if tag.len() != 16 {
        return Err(format!(
            "invalid AES-GCM auth tag length: expected 16 bytes, got {}",
            tag.len()
        ));
    }

    let ciphertext = BASE64_STANDARD
        .decode(parts[2])
        .map_err(|e| format!("invalid base64 ciphertext: {}", e))?;

    type Aes256Gcm16 = AesGcm<Aes256, U16>;
    let cipher =
        Aes256Gcm16::new_from_slice(&key).map_err(|e| format!("decrypt init failed: {}", e))?;
    let nonce = Nonce::<U16>::from_slice(&iv);

    let mut ciphertext_and_tag = ciphertext;
    ciphertext_and_tag.extend_from_slice(&tag);
    let plaintext = cipher
        .decrypt(nonce, ciphertext_and_tag.as_ref())
        .map_err(|_| "decrypt finalize failed".to_string())?;

    String::from_utf8(plaintext).map_err(|e| format!("decrypted payload is not UTF-8: {}", e))
}

fn encrypt_aes_256_gcm_envelope(plaintext: &str, key_b64: &str) -> Result<String, String> {
    let trimmed_key = key_b64.trim();
    let key = BASE64_STANDARD
        .decode(trimmed_key)
        .map_err(|e| format!("invalid base64 key: {}", e))?;
    if key.len() != 32 {
        return Err(format!(
            "invalid AES-256 key length: expected 32 bytes, got {}",
            key.len()
        ));
    }

    type Aes256Gcm16 = AesGcm<Aes256, U16>;
    let cipher =
        Aes256Gcm16::new_from_slice(&key).map_err(|e| format!("encrypt init failed: {}", e))?;
    let mut iv = [0_u8; 16];
    OsRng.fill_bytes(&mut iv);
    let nonce = Nonce::<U16>::from_slice(&iv);
    let ciphertext_and_tag = cipher
        .encrypt(nonce, plaintext.as_bytes())
        .map_err(|_| "encrypt finalize failed".to_string())?;
    if ciphertext_and_tag.len() < 16 {
        return Err("encrypted payload missing auth tag".to_string());
    }
    let split_at = ciphertext_and_tag.len() - 16;
    let (ciphertext, tag) = ciphertext_and_tag.split_at(split_at);

    Ok(format!(
        "{}:{}:{}",
        BASE64_STANDARD.encode(iv),
        BASE64_STANDARD.encode(tag),
        BASE64_STANDARD.encode(ciphertext)
    ))
}

pub fn inject_host_api<'js>(
    ctx: &Ctx<'js>,
    base_plugin_id: &str,
    instance_id: &str,
    account: Option<&ProviderAccountContext>,
    app_data_dir: &PathBuf,
    app_version: &str,
) -> rquickjs::Result<()> {
    inject_host_api_with_deadline(
        ctx,
        base_plugin_id,
        instance_id,
        account,
        app_data_dir,
        app_version,
        ProbeNetwork {
            deadline: ProbeDeadline::none(),
            opencode_go_batch: None,
            deferred_usage: None,
        },
    )
}

pub(crate) fn inject_host_api_with_deadline<'js>(
    ctx: &Ctx<'js>,
    base_plugin_id: &str,
    instance_id: &str,
    account: Option<&ProviderAccountContext>,
    app_data_dir: &PathBuf,
    app_version: &str,
    network: ProbeNetwork,
) -> rquickjs::Result<()> {
    let ProbeNetwork { deadline, opencode_go_batch, deferred_usage } = network;
    let globals = ctx.globals();
    let probe_ctx = Object::new(ctx.clone())?;

    probe_ctx.set("nowIso", iso_now())?;

    let app_obj = Object::new(ctx.clone())?;
    app_obj.set("version", app_version)?;
    app_obj.set("platform", std::env::consts::OS)?;
    app_obj.set("googlePrivateAccess", crate::google_terms::PRIVATE_GOOGLE_ACCESS)?;
    app_obj.set("appDataDir", app_data_dir.to_string_lossy().to_string())?;
    let plugin_data_dir = app_data_dir.join("plugins_data").join(instance_id);
    if let Err(err) = std::fs::create_dir_all(&plugin_data_dir) {
        log::warn!(
            "[plugin:{}] failed to create plugin data dir: {}",
            instance_id,
            err
        );
    }
    app_obj.set(
        "pluginDataDir",
        plugin_data_dir.to_string_lossy().to_string(),
    )?;
    probe_ctx.set("app", app_obj)?;

    let account_obj = Object::new(ctx.clone())?;
    account_obj.set("instanceId", instance_id)?;
    account_obj.set("baseProviderId", base_plugin_id)?;
    account_obj.set("label", account.map(|a| a.label.as_str()).unwrap_or(""))?;
    if let Some(home) = account.and_then(|a| a.codex_home.as_ref()) {
        let codex_home = Object::new(ctx.clone())?;
        codex_home.set("path", home.plugin_path())?;
        codex_home.set("accountId", home.account_id.as_str())?;
        account_obj.set("codexHome", codex_home)?;
    }
    probe_ctx.set("account", account_obj)?;

    let host = Object::new(ctx.clone())?;
    let host_account_obj = Object::new(ctx.clone())?;
    host_account_obj.set("instanceId", instance_id)?;
    host_account_obj.set("baseProviderId", base_plugin_id)?;
    host_account_obj.set("label", account.map(|a| a.label.as_str()).unwrap_or(""))?;
    host.set("account", host_account_obj)?;
    inject_log(ctx, &host, instance_id)?;
    inject_probe_state(ctx, &host, instance_id)?;
    inject_fs(ctx, &host)?;
    inject_cursor_paths(ctx, &host, base_plugin_id)?;
    inject_crypto(ctx, &host)?;
    inject_env(ctx, &host, base_plugin_id)?;
    inject_http(ctx, &host, instance_id, deadline, opencode_go_batch)?;
    inject_credentials(ctx, &host, account)?;
    inject_keychain(ctx, &host, instance_id)?;
    inject_sqlite(ctx, &host, instance_id)?;
    inject_chromium_cookies(ctx, &host, instance_id)?;
    inject_ls(ctx, &host, base_plugin_id)?;
    inject_usage_daily(ctx, &host, instance_id, app_data_dir, deferred_usage)?;
    inject_cursor_logs(ctx, &host, base_plugin_id, deadline, cursor_transcript_logs_allowed(base_plugin_id, instance_id), app_data_dir.join("cursor-transcript-days.json"))?;
    inject_claude_logs(ctx, &host, deadline)?;
    inject_codex_logs(ctx, &host, deadline)?;
    inject_antigravity_logs(ctx, &host, deadline, plugin_data_dir.join("antigravity-history-v1.db"))?;
    inject_grok_logs(ctx, &host, deadline, grok_logs_allowed(base_plugin_id, instance_id))?;
    if base_plugin_id == "opencode-go" && instance_id == base_plugin_id {
        let gateway = Object::new(ctx.clone())?;
        #[cfg(windows)]
        gateway.set("historyRoots", Function::new(ctx.clone(), move |explicit: String, xdg: String| {
            if deadline.has_elapsed() {
                return "null".to_string();
            }
            // The plugin's generic env helper can find shell-only values that the native
            // history scanner cannot. Refuse a different primary profile instead of mixing data.
            let process_explicit = resolve_env_value("OPENCODE_DATA_DIR");
            let process_xdg = resolve_env_value("XDG_DATA_HOME");
            if !crate::cli_usage_scanners::windows_opencode_history_inputs_match(
                &explicit, &xdg, process_explicit.as_deref(), process_xdg.as_deref(),
            ) {
                log::warn!("[opencode] primary history profile differs from the plugin environment");
                return "null".to_string();
            }
            match crate::cli_usage_scanners::windows_opencode_history_dirs_from_inputs(
                process_explicit.as_deref(), process_xdg.as_deref(),
            ) {
                Ok(roots) => serde_json::to_string(&roots).unwrap_or_else(|_| "null".to_string()),
                Err(error) => {
                    log::warn!("[opencode] {error}");
                    "null".to_string()
                }
            }
        })?)?;
        #[cfg(windows)]
        gateway.set("historyListDir", Function::new(ctx.clone(), move |ctx_inner: Ctx<'_>, path: String| -> rquickjs::Result<Vec<String>> {
            if deadline.has_elapsed() {
                return Err(probe_timeout_error(&ctx_inner));
            }
            reject_path_traversal(&ctx_inner, &path)?;
            crate::cli_usage_scanners::windows_opencode_history_list_dir(std::path::Path::new(&path))
                .map_err(|_| Exception::throw_message(&ctx_inner, "OpenCode history directory could not be read"))
        })?)?;
        let settings_path = app_data_dir.join("settings.json");
        gateway.set("scan", Function::new(ctx.clone(), move || {
            if deadline.has_elapsed() {
                return "null".to_string();
            }
            let settings = std::fs::read_to_string(&settings_path).ok()
                .and_then(|raw| serde_json::from_str::<JsonValue>(&raw).ok());
            let hermes_enabled = settings.as_ref().is_some_and(|settings| {
                let plugins = &settings["plugins"];
                let has_hermes = |key: &str| plugins[key].as_array()
                    .is_some_and(|ids| ids.iter().any(|id| id == "hermes"));
                has_hermes("order") && !has_hermes("disabled")
            });
            let Some(hermes_timeout) = deadline.clamp_duration(Duration::from_secs(5)) else { return "null".to_string(); };
            let hermes = match crate::hermes_gateway::scan(hermes_enabled, hermes_timeout, || deadline.has_elapsed()) {
                Ok(rows) => rows,
                Err(error) => {
                    log::warn!("Hermes gateway history could not be read: {error}");
                    return "null".to_string();
                }
            };
            match crate::muse_usage::scan(|| deadline.has_elapsed()) {
                Ok(mut rows) => {
                    rows.extend(hermes);
                    serde_json::to_string(&rows).unwrap_or_else(|_| "null".to_string())
                }
                Err(error) => {
                    log::warn!("Muse history could not be read: {error}");
                    "null".to_string()
                }
            }
        })?)?;
        host.set("opencodeGateway", gateway)?;
    }
    if base_plugin_id == "muse" {
        let muse = Object::new(ctx.clone())?;
        muse.set("history", Function::new(ctx.clone(), move || {
            let Some(home) = dirs::home_dir() else { return "[]".to_string(); };
            let now = chrono::Utc::now().timestamp_millis() as f64 / 1000.0;
            let since = crate::log_usage_types::since_local_midnight(33).timestamp() as f64;
            match crate::muse_history::scan(&home, now, since, || deadline.has_elapsed()) {
                Ok(rows) => serde_json::to_string(&rows).unwrap_or_else(|_| "null".to_string()),
                Err(_) => {
                    log::warn!("Muse Code history could not be read");
                    "null".to_string()
                }
            }
        })?)?;
        host.set("muse", muse)?;
    }
    if base_plugin_id == "zai" {
        let zcode = Object::new(ctx.clone())?;
        zcode.set("scan", Function::new(ctx.clone(), move || {
            if deadline.has_elapsed() {
                "{}".to_string()
            } else {
                crate::zcode_usage::scan().to_string()
            }
        })?)?;
        host.set("zcode", zcode)?;
    }
    // Devin sessions are machine-local. Only the base card owns them, so additional
    // credential cards cannot count the same tokens again.
    if base_plugin_id == "devin" && instance_id == base_plugin_id {
        let devin = Object::new(ctx.clone())?;
        let cache_dir = plugin_data_dir.join("devin-session-usage");
        devin.set("history", Function::new(ctx.clone(), move || {
            let cancel = deadline.expires_at.map_or_else(
                quotabar_engine::context::CancelToken::new,
                quotabar_engine::context::CancelToken::with_deadline,
            );
            match crate::devin_history::scan(&cache_dir, &cancel) {
                Ok(rows) => serde_json::to_string(&rows).expect("Devin history contains only token counts"),
                Err(_) => {
                    log::warn!("[plugin:devin] Local session history could not be read");
                    "null".to_string()
                }
            }
        })?)?;
        host.set("devin", devin)?;
    }
    inject_cursor_usage_export(ctx, &host, account, deadline)?;
    inject_fireworks(ctx, &host, base_plugin_id)?;

    probe_ctx.set("host", host)?;
    globals.set("__openusage_ctx", probe_ctx)?;

    Ok(())
}

fn inject_log<'js>(ctx: &Ctx<'js>, host: &Object<'js>, plugin_id: &str) -> rquickjs::Result<()> {
    let log_obj = Object::new(ctx.clone())?;

    let pid = plugin_id.to_string();
    log_obj.set(
        "debug",
        Function::new(ctx.clone(), move |msg: String| {
            if log::log_enabled!(log::Level::Debug) {
                log::debug!("[plugin:{}] {}", pid, redact_log_message(&msg));
            }
        })?,
    )?;

    let pid = plugin_id.to_string();
    log_obj.set(
        "info",
        Function::new(ctx.clone(), move |msg: String| {
            if log::log_enabled!(log::Level::Info) {
                log::info!("[plugin:{}] {}", pid, redact_log_message(&msg));
            }
        })?,
    )?;

    let pid = plugin_id.to_string();
    log_obj.set(
        "warn",
        Function::new(ctx.clone(), move |msg: String| {
            if log::log_enabled!(log::Level::Warn) {
                log::warn!("[plugin:{}] {}", pid, redact_log_message(&msg));
            }
        })?,
    )?;

    let pid = plugin_id.to_string();
    log_obj.set(
        "error",
        Function::new(ctx.clone(), move |msg: String| {
            if log::log_enabled!(log::Level::Error) {
                log::error!("[plugin:{}] {}", pid, redact_log_message(&msg));
            }
        })?,
    )?;

    host.set("log", log_obj)?;
    Ok(())
}

const MAX_PROBE_STATE_BYTES: usize = 512 * 1024;

fn probe_states() -> &'static Mutex<HashMap<String, String>> {
    static STATES: OnceLock<Mutex<HashMap<String, String>>> = OnceLock::new();
    STATES.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Text a plugin keeps between refreshes, such as a rate-limit backoff. Every probe runs
/// in a fresh JavaScript context, so module variables cannot carry it. Memory only.
fn inject_probe_state<'js>(ctx: &Ctx<'js>, host: &Object<'js>, instance_id: &str) -> rquickjs::Result<()> {
    let state = Object::new(ctx.clone())?;
    let id = instance_id.to_string();
    state.set(
        "read",
        Function::new(ctx.clone(), move || -> Option<String> {
            probe_states().lock().unwrap_or_else(|e| e.into_inner()).get(&id).cloned()
        })?,
    )?;
    let id = instance_id.to_string();
    state.set(
        "write",
        Function::new(ctx.clone(), move |text: String| {
            if text.len() > MAX_PROBE_STATE_BYTES {
                log::warn!("[plugin:{}] probe state is too large to keep", id);
                return;
            }
            probe_states().lock().unwrap_or_else(|e| e.into_inner()).insert(id.clone(), text);
        })?,
    )?;
    host.set("probeState", state)
}

fn home_dir() -> Option<std::path::PathBuf> {
    dirs::home_dir()
        .or_else(|| std::env::var_os("HOME").map(std::path::PathBuf::from))
        .or_else(|| {
            #[cfg(windows)]
            {
                std::env::var_os("USERPROFILE").map(std::path::PathBuf::from)
            }
            #[cfg(not(windows))]
            {
                None
            }
        })
}

/// Prefer Windows' actual Roaming AppData known folder, not a copied foreign profile.
/// Keep the existing compatibility paths after the native Windows locations.
fn app_support_path_candidates_for(
    relative: &str,
    windows: bool,
    roaming: Option<&Path>,
) -> Vec<String> {
    let rel = relative.trim_start_matches(['/', '\\']);
    let linux = format!("~/.config/{rel}");
    let mac = format!("~/Library/Application Support/{rel}");
    let legacy_windows = format!("~/AppData/Roaming/{rel}");
    if !windows {
        return vec![linux, mac, legacy_windows];
    }
    // These callers supply relative paths. A drive prefix or a parent component
    // must not escape the newly selected known folder when joined below.
    if rel.is_empty() || rel.contains(':') || path_has_parent_segment(rel) {
        return Vec::new();
    }
    let mut paths = Vec::new();
    if let Some(root) = roaming.filter(|root| root.is_absolute()) {
        paths.push(root.join(rel).to_string_lossy().into_owned());
    }
    paths.extend([legacy_windows, linux, mac]);
    paths
}

fn app_support_path_candidates(relative: &str) -> Vec<String> {
    let roaming = if cfg!(target_os = "windows") {
        dirs::data_dir()
    } else {
        None
    };
    app_support_path_candidates_for(relative, cfg!(target_os = "windows"), roaming.as_deref())
}

fn first_existing_path(paths: &[String]) -> Option<String> {
    for path in paths {
        let expanded = expand_path(path);
        if std::path::Path::new(&expanded).exists() {
            return Some(path.clone());
        }
    }
    None
}

fn first_existing_app_support_path(relative: &str) -> Option<String> {
    first_existing_path(&app_support_path_candidates(relative))
}

#[cfg(target_os = "linux")]
fn dbus_session_bus_address() -> Option<String> {
    if let Ok(addr) = std::env::var("DBUS_SESSION_BUS_ADDRESS") {
        let trimmed = addr.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_string());
        }
    }
    let uid = unsafe { libc::getuid() };
    let bus_path = format!("/run/user/{uid}/bus");
    if std::path::Path::new(&bus_path).exists() {
        return Some(format!("unix:path={bus_path}"));
    }
    None
}

#[cfg(target_os = "linux")]
fn read_linux_secret_tool_password(service: &str, account: Option<&str>) -> Result<String, String> {
    let secret_tool = ["secret-tool", "/usr/bin/secret-tool"]
        .into_iter()
        .find(|path| std::path::Path::new(path).is_file());
    let secret_tool = secret_tool.ok_or_else(|| {
        "secret-tool not installed (install libsecret-tools for Linux keyring access)".to_string()
    })?;

    let mut cmd = std::process::Command::new(secret_tool);
    cmd.arg("lookup").arg("service").arg(service);
    if let Some(user) = account.map(str::trim).filter(|a| !a.is_empty()) {
        cmd.arg("username").arg(user);
    }
    if let Some(addr) = dbus_session_bus_address() {
        cmd.env("DBUS_SESSION_BUS_ADDRESS", addr);
    }

    let output = cmd
        .output()
        .map_err(|e| format!("secret-tool failed: {e}"))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let first_line = stderr.lines().next().unwrap_or("").trim();
        return Err(if first_line.is_empty() {
            "secret-tool lookup returned no entry".to_string()
        } else {
            first_line.to_string()
        });
    }
    let password = String::from_utf8_lossy(&output.stdout).trim().to_string();
    if password.is_empty() {
        return Err("secret-tool lookup returned empty secret".to_string());
    }
    Ok(password)
}

// Codex CLI uses a Rust keyring account derived from the selected home. Pin
// that identity for a probe, including any refresh of the same sign-in.
#[cfg(any(windows, test))]
fn windows_codex_account(plugin_id: &str, configured: Option<&str>, home: Option<&Path>) -> Option<String> {
    if plugin_id != "codex" {
        return None;
    }
    let path = match configured.map(str::trim).filter(|value| !value.is_empty()) {
        Some(value) => crate::log_usage_types::expand_tilde(value),
        None => home?.join(".codex"),
    };
    path.is_absolute().then(|| {
        quotabar_engine::providers::codex::auth::keychain_account_for_codex_home(&path)
    })
}

/// Windows Credential Manager target for [zalando/go-keyring] (`agy`, Antigravity CLI): `service:username`.
/// The Rust `keyring` crate default is `username.service` instead — try go-keyring layout first.
#[cfg(target_os = "windows")]
fn windows_go_keyring_target(service: &str, user: &str) -> String {
    format!("{service}:{user}")
}

/// Credential Manager targets other tools use: go-keyring's `service:user`, then `service/user` from
/// Node's `keytar` (Factory's Droid). Both store raw UTF-8.
#[cfg(any(target_os = "windows", test))]
fn windows_foreign_keyring_targets(service: &str, user: &str) -> Vec<String> {
    if user.is_empty() {
        // gh's legacy active account has an empty username. Only a request
        // without a configured user may use this specific target.
        return if service == "gh:github.com" {
            vec![format!("{service}:")]
        } else {
            Vec::new()
        };
    }
    vec![format!("{service}:{user}"), format!("{service}/{user}")]
}

/// `zalando/go-keyring` writes raw UTF-8 bytes to Windows Credential Manager.
/// Rust `keyring::Entry::get_password` / `set_password` use UTF-16LE instead.
#[cfg(any(target_os = "windows", test))]
fn decode_windows_go_keyring_secret(secret: Vec<u8>) -> Result<String, String> {
    let value = String::from_utf8(secret)
        .map_err(|_| "go-keyring credential is not valid UTF-8".to_string())?;
    if value.trim().is_empty() {
        return Err("go-keyring credential is empty".to_string());
    }
    if value.contains('\0') {
        return Err("go-keyring credential unexpectedly contains NUL bytes".to_string());
    }
    Ok(value)
}

/// Decode a blob written by Rust `keyring` `set_password` (UTF-16LE, no BOM).
#[cfg(any(target_os = "windows", test))]
fn decode_windows_keyring_utf16le_secret(secret: &[u8]) -> Result<String, String> {
    if secret.is_empty() {
        return Err("UTF-16LE credential is empty".to_string());
    }
    if secret.len() % 2 != 0 {
        return Err("UTF-16LE credential has odd length".to_string());
    }
    let units: Vec<u16> = secret
        .chunks_exact(2)
        .map(|chunk| u16::from_le_bytes([chunk[0], chunk[1]]))
        .collect();
    let value = String::from_utf16(&units)
        .map_err(|_| "credential is not valid UTF-16LE".to_string())?;
    if value.trim().is_empty() {
        return Err("UTF-16LE credential is empty".to_string());
    }
    if value.contains('\0') {
        return Err("UTF-16LE credential unexpectedly contains NUL bytes".to_string());
    }
    Ok(value)
}

/// Prefer go-keyring UTF-8, then keyring-crate UTF-16LE (same CM target can be either).
#[cfg(any(target_os = "windows", test))]
fn decode_windows_credential_blob(secret: Vec<u8>) -> Result<String, String> {
    match decode_windows_go_keyring_secret(secret.clone()) {
        Ok(value) => Ok(value),
        Err(utf8_err) => decode_windows_keyring_utf16le_secret(&secret)
            .map_err(|utf16_err| format!("{utf8_err}; then UTF-16LE: {utf16_err}")),
    }
}

/// Why the credential store gave no result. `missing` is true only when it holds no such item.
#[derive(Debug, PartialEq)]
pub(crate) struct KeyringError {
    pub(crate) missing: bool,
    pub(crate) message: String,
}

impl std::fmt::Display for KeyringError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

fn is_missing(error: &keyring::Error) -> bool {
    matches!(error, keyring::Error::NoEntry)
}

#[cfg(target_os = "windows")]
fn read_windows_keyring_password(service: &str, account: Option<&str>) -> Result<String, KeyringError> {
    let user = account.map(str::trim).filter(|a| !a.is_empty()).unwrap_or("");
    // These messages reach the log, so they name the service only: the target also holds the user name.
    let mut errors: Vec<String> = Vec::new();
    let mut missing = true;

    for target in windows_foreign_keyring_targets(service, user) {
        match keyring::Entry::new_with_target(&target, service, user) {
            Ok(entry) => {
                // Prefer raw bytes: agy stores UTF-8; QuotaBar refresh may have stored UTF-16LE.
                match entry.get_secret() {
                    Ok(secret) => match decode_windows_credential_blob(secret) {
                        Ok(password) => return Ok(password),
                        Err(e) => {
                            missing = false;
                            errors.push(format!("target {service} get_secret: {e}"));
                        }
                    },
                    Err(e) => {
                        missing &= is_missing(&e);
                        errors.push(format!("target {service} get_secret: {e}"));
                    }
                }
                // Same target via get_password (UTF-16LE path inside the crate).
                match entry.get_password() {
                    Ok(password) if !password.trim().is_empty() => return Ok(password),
                    Ok(_) => errors.push(format!(
                        "target {service} get_password: empty"
                    )),
                    Err(e) => errors.push(format!("target {service} get_password: {e}")),
                }
            }
            Err(e) => {
                missing = false;
                errors.push(format!("target {service}: {e}"));
            }
        }
    }

    match keyring::Entry::new(service, user).and_then(|entry| entry.get_password()) {
        Ok(password) => return Ok(password),
        Err(e) => {
            missing &= is_missing(&e);
            errors.push(format!("keyring crate default: {e}"));
        }
    }

    Err(KeyringError { missing, message: errors.join("; ") })
}

#[cfg(target_os = "windows")]
fn write_windows_keyring_password(
    service: &str,
    account: Option<&str>,
    value: &str,
) -> Result<(), String> {
    let user = account.map(str::trim).filter(|a| !a.is_empty()).unwrap_or("");
    if !user.is_empty() {
        let go_target = windows_go_keyring_target(service, user);
        if let Ok(entry) = keyring::Entry::new_with_target(&go_target, service, user) {
            // Write raw UTF-8 so `agy` / go-keyring can still read the same target.
            if entry.set_secret(value.as_bytes()).is_ok() {
                return Ok(());
            }
            if entry.set_password(value).is_ok() {
                return Ok(());
            }
        }
    }
    keyring::Entry::new(service, user)
        .map_err(|e| e.to_string())?
        .set_password(value)
        .map_err(|e| e.to_string())
}

/// Reads a generic password from the platform store (Keychain, Secret Service, Credential Manager).
/// Matches [zalando/go-keyring](https://github.com/zalando/go-keyring) (`service` + `username` on Linux).
pub(crate) fn write_platform_keyring_password(
    service: &str,
    account: Option<&str>,
    value: &str,
) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        return write_windows_keyring_password(service, account, value);
    }
    #[cfg(not(target_os = "windows"))]
    {
        let user = account.map(str::trim).filter(|a| !a.is_empty()).unwrap_or("");
        keyring::Entry::new(service, user)
            .map_err(|e| e.to_string())?
            .set_password(value)
            .map_err(|e| e.to_string())
    }
}

pub(crate) fn read_platform_keyring_password(
    service: &str,
    account: Option<&str>,
) -> Result<String, KeyringError> {
    #[cfg(target_os = "windows")]
    {
        return read_windows_keyring_password(service, account);
    }

    #[cfg(not(target_os = "windows"))]
    {
        let user = account.map(str::trim).filter(|a| !a.is_empty()).unwrap_or("");
        let keyring_err = match keyring::Entry::new(service, user).and_then(|entry| entry.get_password()) {
            Ok(password) => return Ok(password),
            Err(e) => e,
        };
        let missing = is_missing(&keyring_err);

        #[cfg(target_os = "linux")]
        {
            return read_linux_secret_tool_password(service, account).map_err(|secret_tool_err| {
                KeyringError { missing, message: format!("{keyring_err}; {secret_tool_err}") }
            });
        }

        #[cfg(not(target_os = "linux"))]
        {
            Err(KeyringError { missing, message: "keyring read failed".to_string() })
        }
    }
}

pub(crate) fn delete_platform_keyring_password(
    service: &str,
    account: Option<&str>,
) -> Result<(), KeyringError> {
    #[cfg(target_os = "windows")]
    {
        let user = account.map(str::trim).filter(|a| !a.is_empty()).unwrap_or("");
        let mut errors: Vec<String> = Vec::new();
        let mut deleted_any = false;
        let mut missing = true;
        // Credential Manager can hold the same secret under several target layouts
        // (go-keyring, keytar, keyring crate). Delete every copy so the next read
        // cannot fall back to a stale duplicate.
        for target in windows_foreign_keyring_targets(service, user) {
            match keyring::Entry::new_with_target(&target, service, user) {
                Ok(entry) => match entry.delete_credential() {
                    Ok(()) => deleted_any = true,
                    Err(e) => {
                        missing &= is_missing(&e);
                        errors.push(format!("target {service} delete: {e}"));
                    }
                },
                Err(e) => {
                    missing = false;
                    errors.push(format!("target {service}: {e}"));
                }
            }
        }
        match keyring::Entry::new(service, user).and_then(|entry| entry.delete_credential()) {
            Ok(()) => deleted_any = true,
            Err(e) => {
                missing &= is_missing(&e);
                errors.push(format!("keyring crate default: {e}"));
            }
        }
        if deleted_any {
            return Ok(());
        }
        return Err(KeyringError { missing, message: errors.join("; ") });
    }
    #[cfg(not(target_os = "windows"))]
    {
        let user = account.map(str::trim).filter(|a| !a.is_empty()).unwrap_or("");
        keyring::Entry::new(service, user)
            .and_then(|entry| entry.delete_credential())
            .map_err(|e| KeyringError { missing: is_missing(&e), message: e.to_string() })
    }
}

fn inject_fs<'js>(ctx: &Ctx<'js>, host: &Object<'js>) -> rquickjs::Result<()> {
    let fs_obj = Object::new(ctx.clone())?;

    if let Some(home) = home_dir() {
        fs_obj.set("homeDir", home.to_string_lossy().to_string())?;
    }

    fs_obj.set(
        "exists",
        Function::new(ctx.clone(), move |path: String| -> bool {
            let expanded = expand_path(&path);
            std::path::Path::new(&expanded).exists()
        })?,
    )?;

    fs_obj.set(
        "readText",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>, path: String| -> rquickjs::Result<String> {
                reject_path_traversal(&ctx_inner, &path)?;
                let expanded = expand_path(&path);
                std::fs::read_to_string(&expanded)
                    .map_err(|e| Exception::throw_message(&ctx_inner, &e.to_string()))
            },
        )?,
    )?;

    fs_obj.set(
        "writeText",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>, path: String, content: String| -> rquickjs::Result<()> {
                reject_path_traversal(&ctx_inner, &path)?;
                let expanded = expand_path(&path);
                if let Some(parent) = std::path::Path::new(&expanded).parent() {
                    if !parent.as_os_str().is_empty() {
                        std::fs::create_dir_all(parent).map_err(|e| {
                            Exception::throw_message(&ctx_inner, &e.to_string())
                        })?;
                    }
                }
                std::fs::write(&expanded, &content)
                    .map_err(|e| Exception::throw_message(&ctx_inner, &e.to_string()))?;
                // Keep plugin credential/cache files private on Unix (#910).
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    let _ = std::fs::set_permissions(
                        &expanded,
                        std::fs::Permissions::from_mode(0o600),
                    );
                }
                Ok(())
            },
        )?,
    )?;

    fs_obj.set(
        "listDir",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>, path: String| -> rquickjs::Result<Vec<String>> {
                reject_path_traversal(&ctx_inner, &path)?;
                let expanded = expand_path(&path);
                let entries = std::fs::read_dir(&expanded)
                    .map_err(|e| Exception::throw_message(&ctx_inner, &e.to_string()))?;

                let mut names = Vec::new();
                for entry in entries {
                    let entry = match entry {
                        Ok(entry) => entry,
                        Err(_) => continue,
                    };
                    let name_os = entry.file_name();
                    let name = name_os.to_string_lossy().to_string();
                    if !name.is_empty() {
                        names.push(name);
                    }
                }
                names.sort();
                Ok(names)
            },
        )?,
    )?;

    fs_obj.set(
        "firstExisting",
        Function::new(ctx.clone(), move |paths: Vec<String>| -> Option<String> {
            first_existing_path(&paths)
        })?,
    )?;

    fs_obj.set(
        "firstExistingAppSupport",
        Function::new(ctx.clone(), move |relative: String| -> Option<String> {
            first_existing_app_support_path(&relative)
        })?,
    )?;

    host.set("fs", fs_obj)?;
    Ok(())
}

fn inject_cursor_paths<'js>(
    ctx: &Ctx<'js>,
    host: &Object<'js>,
    base_plugin_id: &str,
) -> rquickjs::Result<()> {
    let paths_obj = Object::new(ctx.clone())?;
    let plugin_id = base_plugin_id.to_string();
    paths_obj.set(
        "resolveStateDb",
        Function::new(ctx.clone(), move || -> Option<String> {
            crate::cursor_paths::resolve_cursor_state_db_for_plugin_id(&plugin_id)
                .map(|p| p.to_string_lossy().to_string())
        })?,
    )?;
    host.set("cursorPaths", paths_obj)?;
    Ok(())
}

fn inject_crypto<'js>(ctx: &Ctx<'js>, host: &Object<'js>) -> rquickjs::Result<()> {
    let crypto_obj = Object::new(ctx.clone())?;

    crypto_obj.set(
        "decryptAes256Gcm",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>,
                  envelope: String,
                  key_b64: String|
                  -> rquickjs::Result<String> {
                decrypt_aes_256_gcm_envelope(&envelope, &key_b64)
                    .map_err(|e| Exception::throw_message(&ctx_inner, &e))
            },
        )?,
    )?;

    crypto_obj.set(
        "encryptAes256Gcm",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>,
                  plaintext: String,
                  key_b64: String|
                  -> rquickjs::Result<String> {
                encrypt_aes_256_gcm_envelope(&plaintext, &key_b64)
                    .map_err(|e| Exception::throw_message(&ctx_inner, &e))
            },
        )?,
    )?;

    crypto_obj.set(
        "sha256Hex",
        Function::new(ctx.clone(), move |text: String| -> String {
            let digest = Sha256::digest(text.as_bytes());
            // Lowercase hex, matches Node's `crypto.createHash("sha256").update(x).digest("hex")`
            // and the upstream Claude Code keychain helper.
            let mut out = String::with_capacity(digest.len() * 2);
            for byte in digest.iter() {
                use std::fmt::Write as _;
                let _ = write!(&mut out, "{:02x}", byte);
            }
            out
        })?,
    )?;

    crypto_obj.set(
        "sha1Hex",
        Function::new(ctx.clone(), move |text: String| -> String {
            let digest = Sha1::digest(text.as_bytes());
            let mut out = String::with_capacity(digest.len() * 2);
            for byte in digest.iter() {
                use std::fmt::Write as _;
                let _ = write!(&mut out, "{:02x}", byte);
            }
            out
        })?,
    )?;

    host.set("crypto", crypto_obj)?;
    Ok(())
}

fn inject_env<'js>(ctx: &Ctx<'js>, host: &Object<'js>, plugin_id: &str) -> rquickjs::Result<()> {
    let plugin_id = plugin_id.to_string();
    let env_obj = Object::new(ctx.clone())?;
    env_obj.set(
        "get",
        Function::new(ctx.clone(), move |name: String| -> Option<String> {
            if !env_allowed_for_plugin(&plugin_id, &name) {
                return None;
            }

            resolve_env_value(&name)
        })?,
    )?;
    host.set("env", env_obj)?;
    Ok(())
}

fn env_allowed_for_plugin(plugin_id: &str, name: &str) -> bool {
    WHITELISTED_ENV_VARS.contains(&name)
        || matches!(
            (plugin_id, name),
            ("openrouter", "OPENROUTER_API_KEY" | "OPENROUTER_KEY")
                | ("copilot", "GH_CONFIG_DIR" | "LOCALAPPDATA" | "APPDATA")
                | ("devin", "LOCALAPPDATA")
                | ("hermes", "LOCALAPPDATA")
                | ("kimi", "KIMI_CODE_HOME")
                | ("amp", "AMP_API_KEY" | "AMP_DATA_DIR" | "LOCALAPPDATA")
                | ("opencode-go", "OPENCODE_DB")
                | ("jetbrains-ai-assistant", "APPDATA" | "LOCALAPPDATA")
                | (
                    "freebuff",
                    "APPDATA" | "CODEBUFF_API_KEY" | "FREEBUFF_CONFIG_DIR" | "NEXT_PUBLIC_CB_ENVIRONMENT"
                )
        )
}

fn inject_credentials<'js>(
    ctx: &Ctx<'js>,
    host: &Object<'js>,
    account: Option<&ProviderAccountContext>,
) -> rquickjs::Result<()> {
    let credentials_obj = Object::new(ctx.clone())?;
    let credential = Rc::new(RefCell::new(
        account.and_then(|account| account.credential.clone()),
    ));
    let current = credential.clone();
    credentials_obj.set(
        "get",
        Function::new(ctx.clone(), move || -> Option<String> {
            current.borrow().as_ref().and_then(|value| serde_json::to_string(value).ok())
        })?,
    )?;

    let store_path = account.and_then(|account| account.store_path.clone());
    let instance_id = account.map(|account| account.instance_id.clone());
    credentials_obj.set(
        "update",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>, update_json: String| -> rquickjs::Result<Option<String>> {
                let Some(path) = store_path.as_ref() else {
                    return Ok(None);
                };
                let Some(id) = instance_id.as_ref() else {
                    return Ok(None);
                };
                let update: ProviderCredential = serde_json::from_str(&update_json).map_err(|e| {
                    Exception::throw_message(
                        &ctx_inner,
                        &format!("invalid credential update: {}", e),
                    )
                })?;
                let mut current = credential.borrow_mut();
                let Some(expected) = current.as_ref() else {
                    return Ok(None);
                };
                let updated = provider_accounts::update_credential_at_path(path, id, expected, update)
                    .map_err(|e| {
                        Exception::throw_message(
                            &ctx_inner,
                            &format!("credential update failed: {}", e),
                        )
                    })?;
                match updated {
                    Some(credential) => {
                        let json = serde_json::to_string(&credential)
                            .map_err(|e| Exception::throw_message(&ctx_inner, &e.to_string()))?;
                        *current = Some(credential);
                        Ok(Some(json))
                    }
                    None => Ok(None),
                }
            },
        )?,
    )?;

    host.set("credentials", credentials_obj)?;
    Ok(())
}

fn probe_timeout_error<'js>(ctx: &Ctx<'js>) -> rquickjs::Error {
    Exception::throw_message(ctx, "probe timed out")
}

/// Reuse one blocking client per TLS/HTTP-version configuration. Each fresh client
/// starts a runtime and reloads trusted roots, which is costly for plugins that make
/// several requests per probe and prevents connection reuse.
fn shared_http_client(
    ignore_tls: bool,
    http1_only: bool,
) -> Result<reqwest::blocking::Client, String> {
    static CLIENTS: OnceLock<Mutex<HashMap<(bool, bool), reqwest::blocking::Client>>> = OnceLock::new();
    let clients = CLIENTS.get_or_init(|| Mutex::new(HashMap::new()));
    let key = (ignore_tls, http1_only);
    if let Some(client) = clients.lock().unwrap_or_else(|e| e.into_inner()).get(&key) {
        return Ok(client.clone());
    }
    let mut builder = reqwest::blocking::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        // Dual-stack hosts with no working IPv6 (AAAA exists, no route) fail
        // in reqwest before falling back to A. Bind IPv4 so Google/etc still work.
        .local_address(std::net::IpAddr::V4(std::net::Ipv4Addr::UNSPECIFIED));
    if let Some(resolved) = crate::proxy_config::get_resolved_proxy() {
        builder = builder.proxy(resolved.proxy.clone());
    }
    if ignore_tls {
        builder = builder.danger_accept_invalid_certs(true);
    }
    if http1_only {
        builder = builder.http1_only();
    }
    let client = builder.build().map_err(|e| e.to_string())?;
    clients
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(key, client.clone());
    Ok(client)
}

fn inject_http<'js>(
    ctx: &Ctx<'js>,
    host: &Object<'js>,
    plugin_id: &str,
    deadline: ProbeDeadline,
    opencode_go_batch: Option<Arc<OpenCodeGoProbeBatch>>,
) -> rquickjs::Result<()> {
    let http_obj = Object::new(ctx.clone())?;
    let pid = plugin_id.to_string();

    http_obj.set(
        "_requestRaw",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>, req_json: String| -> rquickjs::Result<String> {
                let req: HttpReqParams = serde_json::from_str(&req_json).map_err(|e| {
                    Exception::throw_message(&ctx_inner, &format!("invalid request: {}", e))
                })?;

                if crate::google_terms::blocks(crate::google_terms::is_restricted_google_url(&req.url)) {
                    log::warn!(
                        "[plugin:{}] refused request to {}: {}",
                        pid,
                        redact_url(&req.url),
                        crate::google_terms::BLOCKED_MESSAGE
                    );
                    return Err(Exception::throw_message(
                        &ctx_inner,
                        crate::google_terms::BLOCKED_MESSAGE,
                    ));
                }

                if deadline.has_elapsed() {
                    return Err(probe_timeout_error(&ctx_inner));
                }

                let slot = opencode_go_batch.as_ref().and_then(|batch| batch.response_slot(&req));
                let mut slot = slot.as_ref().map(|slot| slot.lock().unwrap_or_else(|e| e.into_inner()));
                if deadline.has_elapsed() {
                    return Err(probe_timeout_error(&ctx_inner));
                }
                if let Some(response) = slot.as_deref().and_then(Option::as_ref) {
                    return match response {
                        Ok(body) => Ok(body.clone()),
                        Err(message) => Err(Exception::throw_message(&ctx_inner, message)),
                    };
                }
                let mut finish = |result: Result<String, String>| {
                    if let Some(slot) = slot.as_deref_mut() {
                        *slot = Some(result.clone());
                    }
                    result.map_err(|message| Exception::throw_message(&ctx_inner, &message))
                };
                let method_str = req.method.as_deref().unwrap_or("GET");
                let redacted_url = redact_url(&req.url);
                log::info!("[plugin:{}] HTTP {} {}", pid, method_str, redacted_url);

                let mut header_map = reqwest::header::HeaderMap::new();
                if let Some(headers) = &req.headers {
                    for (key, val) in headers {
                        let name = reqwest::header::HeaderName::from_bytes(key.as_bytes())
                            .map_err(|e| {
                                Exception::throw_message(
                                    &ctx_inner,
                                    &format!("invalid header name '{}': {}", key, e),
                                )
                            })?;
                        let value = reqwest::header::HeaderValue::from_str(val).map_err(|e| {
                            Exception::throw_message(
                                &ctx_inner,
                                &format!("invalid header value for '{}': {}", key, e),
                            )
                        })?;
                        header_map.insert(name, value);
                    }
                }

                #[cfg(test)]
                if let Some(resp) = HTTP_MOCK_STATE.with_borrow_mut(|state| {
                    state.as_mut().map(|state| {
                        state.requests.push(CapturedHttpRequest {
                            url: req.url.clone(),
                            method: method_str.to_string(),
                            headers: req.headers.clone().unwrap_or_default(),
                            body_text: req.body_text.clone(),
                        });
                        state.responses.pop_front().unwrap_or(HttpRespParams {
                            status: 200,
                            headers: std::collections::HashMap::new(),
                            body_text: "{}".to_string(),
                        })
                    })
                }) {
                    return finish(serde_json::to_string(&resp).map_err(|e| e.to_string()));
                }

                let timeout_ms = req.timeout_ms.unwrap_or(10_000);
                let Some(timeout) = deadline.clamp_duration(Duration::from_millis(timeout_ms))
                else {
                    return Err(probe_timeout_error(&ctx_inner));
                };
                let client = shared_http_client(
                    req.dangerously_ignore_tls.unwrap_or(false),
                    req.http1_only.unwrap_or(false),
                )
                .map_err(|e| Exception::throw_message(&ctx_inner, &e))?;

                let method = req.method.as_deref().unwrap_or("GET");
                let method = reqwest::Method::from_bytes(method.as_bytes()).map_err(|e| {
                    Exception::throw_message(
                        &ctx_inner,
                        &format!("invalid http method '{}': {}", method, e),
                    )
                })?;
                let mut builder = client.request(method, &req.url).timeout(timeout);
                builder = builder.headers(header_map);
                if let Some(body) = req.body_text {
                    builder = builder.body(body);
                }

                let response = match builder.send() {
                    Ok(response) => response,
                    // Do not echo the request URL (which can carry account or key query params)
                    // into plugin exceptions, error lines, or persisted snapshots.
                    Err(e) => return finish(Err(e.without_url().to_string())),
                };

                let status = response.status().as_u16();
                let mut resp_headers = std::collections::HashMap::new();
                for (key, value) in response.headers().iter() {
                    // Header values may contain non-ASCII bytes; keep the response usable.
                    resp_headers.insert(
                        key.to_string(),
                        String::from_utf8_lossy(value.as_bytes()).into_owned(),
                    );
                }
                let body = match response.text() {
                    Ok(body) => body,
                    Err(e) => return finish(Err(e.without_url().to_string())),
                };

                if log::log_enabled!(log::Level::Info) {
                    // Redact BEFORE truncation to ensure sensitive values are caught while intact.
                    let redacted_body = redact_body_preview(&body);
                    let body_preview = if redacted_body.len() > 500 {
                        // UTF-8 safe truncation: find valid char boundary at or before 500
                        let truncated: String = redacted_body
                            .char_indices()
                            .take_while(|(i, _)| *i < 500)
                            .map(|(_, c)| c)
                            .collect();
                        format!("{}... ({} bytes total)", truncated, body.len())
                    } else {
                        redacted_body
                    };
                    log::info!(
                        "[plugin:{}] HTTP {} {} -> {} | {}",
                        pid,
                        method_str,
                        redacted_url,
                        status,
                        body_preview
                    );
                }

                let resp = HttpRespParams {
                    status,
                    headers: resp_headers,
                    body_text: body,
                };

                finish(serde_json::to_string(&resp).map_err(|e| e.to_string()))
            },
        )?,
    )?;

    ctx.eval::<(), _>(
        r#"
        (function() {
            // Will be patched after __openusage_ctx is set.
            if (typeof __openusage_ctx !== "undefined") {
                void 0;
            }
        })();
        "#
        .as_bytes(),
    )
    .map_err(|e| Exception::throw_message(ctx, &format!("http wrapper init failed: {}", e)))?;

    host.set("http", http_obj)?;
    Ok(())
}

pub fn patch_http_wrapper(ctx: &rquickjs::Ctx<'_>) -> rquickjs::Result<()> {
    ctx.eval::<(), _>(
        r#"
        (function() {
            var rawFn = __openusage_ctx.host.http._requestRaw;
            __openusage_ctx.host.http.request = function(req) {
                var json = JSON.stringify({
                    url: req.url,
                    method: req.method || "GET",
                    headers: req.headers || null,
                    bodyText: req.bodyText || null,
                    timeoutMs: req.timeoutMs || 10000,
                    dangerouslyIgnoreTls: req.dangerouslyIgnoreTls || false,
                    http1Only: req.http1Only || false
                });
                var respJson = rawFn(json);
                return JSON.parse(respJson);
            };
        })();
        "#
        .as_bytes(),
    )
}

/// Inject utility APIs (line builders, formatters, base64, jwt) onto __openusage_ctx
pub fn inject_utils(ctx: &rquickjs::Ctx<'_>) -> rquickjs::Result<()> {
    ctx.eval::<(), _>(
        concat!(
        r#"
        (function() {
            var ctx = __openusage_ctx;

            // Line builders (options object API)
            ctx.line = {
                text: function(opts) {
                    var line = { type: "text", label: opts.label, value: opts.value };
                    if (opts.color) line.color = opts.color;
                    if (opts.subtitle) line.subtitle = opts.subtitle;
                    if (opts.usage) line.usage = opts.usage;
                    if (opts.modelBreakdown) line.modelBreakdown = opts.modelBreakdown;
                    if (opts.statusDot) line.statusDot = opts.statusDot;
                    if (opts.expiryTooltip) line.expiryTooltip = opts.expiryTooltip;
                    if (opts.resetCreditExpiries) line.resetCreditExpiries = opts.resetCreditExpiries;
                    return line;
                },
                progress: function(opts) {
                    var line = { type: "progress", label: opts.label, used: opts.used, limit: opts.limit, format: opts.format };
                    if (opts.resetsAt) line.resetsAt = opts.resetsAt;
                    if (opts.periodDurationMs) line.periodDurationMs = opts.periodDurationMs;
                    if (opts.color) line.color = opts.color;
                    if (opts.sessionStartSignal) line.sessionStartSignal = opts.sessionStartSignal;
                    return line;
                },
                badge: function(opts) {
                    var line = { type: "badge", label: opts.label, text: opts.text };
                    if (opts.color) line.color = opts.color;
                    if (opts.subtitle) line.subtitle = opts.subtitle;
                    return line;
                },
                barChart: function(opts) {
                    var line = { type: "barChart", label: opts.label, points: opts.points || [] };
                    if (opts.note) line.note = opts.note;
                    if (opts.color) line.color = opts.color;
                    return line;
                }
            };

            var module = {};
        "#,
            include_str!("usage_line.cjs"),
        r#"
            ctx.line.usage = module.exports;

            // Formatters
            ctx.fmt = {
                planLabel: function(value) {
                    var text = String(value || "").trim();
                    if (!text) return "";
                    return text.replace(/(^|\s)([a-z])/g, function(match, space, letter) {
                        return space + letter.toUpperCase();
                    });
                },
                resetIn: function(secondsUntil) {
                    if (!Number.isFinite(secondsUntil) || secondsUntil < 0) return null;
                    var totalMinutes = Math.floor(secondsUntil / 60);
                    var totalHours = Math.floor(totalMinutes / 60);
                    var days = Math.floor(totalHours / 24);
                    var hours = totalHours % 24;
                    var minutes = totalMinutes % 60;
                    if (days > 0) return days + "d " + hours + "h";
                    if (totalHours > 0) return totalHours + "h " + minutes + "m";
                    if (totalMinutes > 0) return totalMinutes + "m";
                    return "<1m";
                },
                dollars: function(cents) {
                    var d = cents / 100;
                    return Math.round(d * 100) / 100;
                },
                date: function(unixMs) {
                    var d = new Date(Number(unixMs));
                    var months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
                    return months[d.getMonth()] + " " + String(d.getDate());
                }
            };

            // Shared utilities
            ctx.util = {
                tryParseJson: function(text) {
                    if (text === null || text === undefined) return null;
                    var trimmed = String(text).replace(/^\uFEFF/, "").trim();
                    if (!trimmed) return null;
                    try {
                        return JSON.parse(trimmed);
                    } catch (e) {
                        return null;
                    }
                },
                safeJsonParse: function(text) {
                    if (text === null || text === undefined) return { ok: false };
                    var trimmed = String(text).replace(/^\uFEFF/, "").trim();
                    if (!trimmed) return { ok: false };
                    try {
                        return { ok: true, value: JSON.parse(trimmed) };
                    } catch (e) {
                        return { ok: false };
                    }
                },
                request: function(opts) {
                    return ctx.host.http.request(opts);
                },
                requestJson: function(opts) {
                    var resp = ctx.util.request(opts);
                    var parsed = ctx.util.safeJsonParse(resp.bodyText);
                    return { resp: resp, json: parsed.ok ? parsed.value : null };
                },
                isAuthStatus: function(status) {
                    return status === 401 || status === 403;
                },
                readProviderCredential: function() {
                    try {
                        if (!ctx.host.credentials || typeof ctx.host.credentials.get !== "function") return null;
                        var raw = ctx.host.credentials.get();
                        if (!raw) return null;
                        var credential = ctx.util.tryParseJson(String(raw));
                        if (!credential) return null;
                        var accessToken = String(credential.accessToken || credential.sessionKey || "").trim();
                        var refreshToken = String(credential.refreshToken || "").trim();
                        var sessionKey = credential.sessionKey ? String(credential.sessionKey).trim() : "";
                        if (!accessToken && !refreshToken) return null;
                        return {
                            accessToken: accessToken || null,
                            refreshToken: refreshToken || null,
                            sessionKey: sessionKey || null,
                            expiresAt: typeof credential.expiresAt === "number" ? credential.expiresAt : null
                        };
                    } catch (e) {
                        return null;
                    }
                },
                writeProviderCredential: function(partial) {
                    try {
                        if (!ctx.host.credentials || typeof ctx.host.credentials.update !== "function") return false;
                        var current = ctx.util.readProviderCredential() || {};
                        var update = Object.assign({}, current, partial || {});
                        return Boolean(ctx.host.credentials.update(JSON.stringify({
                            accessToken: update.accessToken || null,
                            refreshToken: update.refreshToken || null,
                            sessionKey: update.sessionKey || null,
                            expiresAt: update.expiresAt || null
                        })));
                    } catch (e) {
                        return false;
                    }
                },
                providerApiKey: function() {
                    var credential = ctx.util.readProviderCredential();
                    return credential && credential.accessToken ? credential.accessToken : null;
                },
                retryOnceOnAuth: function(opts) {
                    var resp = opts.request();
                    if (ctx.util.isAuthStatus(resp.status)) {
                        var token = opts.refresh();
                        if (token) {
                            resp = opts.request(token);
                        }
                    }
                    return resp;
                },
                parseDateMs: function(value) {
                    if (value instanceof Date) {
                        var dateMs = value.getTime();
                        return Number.isFinite(dateMs) ? dateMs : null;
                    }
                    if (typeof value === "number") {
                        return Number.isFinite(value) ? value : null;
                    }
                    if (typeof value === "string") {
                        var parsed = Date.parse(value);
                        if (Number.isFinite(parsed)) return parsed;
                        var n = Number(value);
                        return Number.isFinite(n) ? n : null;
                    }
                    return null;
                },
                toIso: function(value) {
                    if (value === null || value === undefined) return null;

                    if (typeof value === "string") {
                        var s = String(value).trim();
                        if (!s) return null;

                        // Common variants
                        // - "YYYY-MM-DD HH:MM:SS" -> "YYYY-MM-DDTHH:MM:SS"
                        // - "... UTC" -> "...Z"
                        if (s.indexOf(" ") !== -1 && /^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}/.test(s)) {
                            s = s.replace(" ", "T");
                        }
                        if (s.endsWith(" UTC")) {
                            s = s.slice(0, -4) + "Z";
                        }

                        // Numeric strings: treat as seconds/ms.
                        if (/^-?\d+(\.\d+)?$/.test(s)) {
                            var n = Number(s);
                            if (!Number.isFinite(n)) return null;
                            var msNum = Math.abs(n) < 1e10 ? n * 1000 : n;
                            var dn = new Date(msNum);
                            var tn = dn.getTime();
                            if (!Number.isFinite(tn)) return null;
                            return dn.toISOString();
                        }

                        // Normalize timezone offsets without colon: "+0000" -> "+00:00"
                        if (/[+-]\d{4}$/.test(s)) {
                            s = s.replace(/([+-]\d{2})(\d{2})$/, "$1:$2");
                        }

                        // Some APIs return RFC3339 with >3 fractional digits (e.g. .123456Z).
                        // Normalize to milliseconds so Date.parse can understand it.
                        var m = s.match(
                            /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(\.\d+)?(Z|[+-]\d{2}:\d{2})$/
                        );
                        if (m) {
                            var head = m[1];
                            var frac = m[2] || "";
                            var tz = m[3];
                            if (frac) {
                                var digits = frac.slice(1);
                                if (digits.length > 3) digits = digits.slice(0, 3);
                                while (digits.length < 3) digits = digits + "0";
                                frac = "." + digits;
                            }
                            s = head + frac + tz;
                        } else {
                            // ISO-like but missing timezone: assume UTC.
                            var mNoTz = s.match(/^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(\.\d+)?$/);
                            if (mNoTz) {
                                var head2 = mNoTz[1];
                                var frac2 = mNoTz[2] || "";
                                if (frac2) {
                                    var digits2 = frac2.slice(1);
                                    if (digits2.length > 3) digits2 = digits2.slice(0, 3);
                                    while (digits2.length < 3) digits2 = digits2 + "0";
                                    frac2 = "." + digits2;
                                }
                                s = head2 + frac2 + "Z";
                            }
                        }

                        var parsed = Date.parse(s);
                        if (!Number.isFinite(parsed)) return null;
                        return new Date(parsed).toISOString();
                    }

                    if (typeof value === "number") {
                        if (!Number.isFinite(value)) return null;
                        var ms = Math.abs(value) < 1e10 ? value * 1000 : value;
                        var d = new Date(ms);
                        var t = d.getTime();
                        if (!Number.isFinite(t)) return null;
                        return d.toISOString();
                    }

                    if (value instanceof Date) {
                        var t = value.getTime();
                        if (!Number.isFinite(t)) return null;
                        return value.toISOString();
                    }

                    return null;
                },
                needsRefreshByExpiry: function(opts) {
                    if (!opts) return true;
                    if (opts.expiresAtMs === null || opts.expiresAtMs === undefined) return true;
                    var nowMs = Number(opts.nowMs);
                    var expiresAtMs = Number(opts.expiresAtMs);
                    var bufferMs = Number(opts.bufferMs);
                    if (!Number.isFinite(nowMs)) return true;
                    if (!Number.isFinite(expiresAtMs)) return true;
                    if (!Number.isFinite(bufferMs)) bufferMs = 0;
                    return nowMs + bufferMs >= expiresAtMs;
                }
            };

            // Base64
            var b64chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
            ctx.base64 = {
                decode: function(str) {
                    str = str.replace(/-/g, "+").replace(/_/g, "/");
                    while (str.length % 4) str += "=";
                    str = str.replace(/=+$/, "");
                    var result = "";
                    var len = str.length;
                    var i = 0;
                    while (i < len) {
                        var remaining = len - i;
                        var a = b64chars.indexOf(str.charAt(i++));
                        var b = b64chars.indexOf(str.charAt(i++));
                        var c = remaining > 2 ? b64chars.indexOf(str.charAt(i++)) : 0;
                        var d = remaining > 3 ? b64chars.indexOf(str.charAt(i++)) : 0;
                        var n = (a << 18) | (b << 12) | (c << 6) | d;
                        result += String.fromCharCode((n >> 16) & 0xff);
                        if (remaining > 2) result += String.fromCharCode((n >> 8) & 0xff);
                        if (remaining > 3) result += String.fromCharCode(n & 0xff);
                    }
                    return result;
                },
                encode: function(str) {
                    var result = "";
                    var len = str.length;
                    var i = 0;
                    while (i < len) {
                        var chunkStart = i;
                        var a = str.charCodeAt(i++);
                        var b = i < len ? str.charCodeAt(i++) : 0;
                        var c = i < len ? str.charCodeAt(i++) : 0;
                        var bytesInChunk = i - chunkStart;
                        var n = (a << 16) | (b << 8) | c;
                        result += b64chars.charAt((n >> 18) & 63);
                        result += b64chars.charAt((n >> 12) & 63);
                        result += bytesInChunk < 2 ? "=" : b64chars.charAt((n >> 6) & 63);
                        result += bytesInChunk < 3 ? "=" : b64chars.charAt(n & 63);
                    }
                    return result;
                }
            };

            // JWT
            ctx.jwt = {
                decodePayload: function(token) {
                    try {
                        var parts = token.split(".");
                        if (parts.length !== 3) return null;
                        var decoded = ctx.base64.decode(parts[1]);
                        return JSON.parse(decoded);
                    } catch (e) {
                        return null;
                    }
                }
            };
        })();
        "#)
        .as_bytes(),
    )
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct HttpReqParams {
    url: String,
    method: Option<String>,
    headers: Option<std::collections::HashMap<String, String>>,
    body_text: Option<String>,
    timeout_ms: Option<u64>,
    dangerously_ignore_tls: Option<bool>,
    http1_only: Option<bool>,
}

#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
struct HttpRespParams {
    status: u16,
    headers: std::collections::HashMap<String, String>,
    body_text: String,
}

#[cfg(test)]
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct CapturedHttpRequest {
    pub url: String,
    pub method: String,
    pub headers: std::collections::HashMap<String, String>,
    pub body_text: Option<String>,
}

#[cfg(test)]
struct HttpMockState {
    responses: VecDeque<HttpRespParams>,
    requests: Vec<CapturedHttpRequest>,
}

#[cfg(test)]
thread_local! {
    static HTTP_MOCK_STATE: RefCell<Option<HttpMockState>> = const { RefCell::new(None) };
}

#[cfg(test)]
pub(crate) fn install_http_mock(responses: Vec<(u16, &str)>) {
    let state = HttpMockState {
        responses: responses
            .into_iter()
            .map(|(status, body)| HttpRespParams {
                status,
                headers: std::collections::HashMap::new(),
                body_text: body.to_string(),
            })
            .collect(),
        requests: Vec::new(),
    };
    HTTP_MOCK_STATE.set(Some(state));
}

#[cfg(test)]
pub(crate) fn take_http_mock_requests() -> Vec<CapturedHttpRequest> {
    HTTP_MOCK_STATE.take()
        .map(|state| state.requests)
        .unwrap_or_default()
}

// --- Language Server Discovery ---

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct LsDiscoverOpts {
    process_name: String,
    markers: Vec<String>,
    csrf_flag: String,
    port_flag: Option<String>,
    extra_flags: Option<Vec<String>>,
}

#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
struct LsDiscoverResult {
    pid: i32,
    csrf: String,
    ports: Vec<i32>,
    extra: std::collections::HashMap<String, String>,
    extension_port: Option<i32>,
}

fn inject_ls<'js>(ctx: &Ctx<'js>, host: &Object<'js>, plugin_id: &str) -> rquickjs::Result<()> {
    let ls_obj = Object::new(ctx.clone())?;
    let pid = plugin_id.to_string();

    ls_obj.set(
        "_discoverRaw",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>, opts_json: String| -> rquickjs::Result<String> {
                let opts: LsDiscoverOpts = serde_json::from_str(&opts_json).map_err(|e| {
                    Exception::throw_message(&ctx_inner, &format!("invalid discover opts: {}", e))
                })?;
                if crate::google_terms::blocks(crate::google_terms::is_antigravity_plugin(&pid)) {
                    // Antigravity's local language server is an unsupported third-party interface.
                    log::info!("[plugin:{}] LS discover skipped in public build", pid);
                    return Ok("null".to_string());
                }

                log::info!(
                    "[plugin:{}] LS discover: processName={}, markers={:?}",
                    pid,
                    opts.process_name,
                    opts.markers
                );

                let ps_stdout = match ls_list_processes(&opts.process_name) {
                    Ok(out) => out,
                    Err(e) => {
                        log::warn!("[plugin:{}] process list failed: {}", pid, e);
                        return Ok("null".to_string());
                    }
                };
                let process_name_lower = opts.process_name.to_lowercase();
                let markers_lower: Vec<String> =
                    opts.markers.iter().map(|m| m.to_lowercase()).collect();

                // Find the target process. Marker patterns are Codeium-derived.
                // Matching priority:
                //   1. Exact --ide_name / --app_data_dir flag value (prevents
                //      "windsurf" matching "windsurf-next")
                //   2. Path substring (/<marker>/) as fallback when no flags found
                let mut found: Option<(i32, String)> = None;

                for line in ps_stdout.lines() {
                    let trimmed = line.trim();
                    if trimmed.is_empty() {
                        continue;
                    }

                    let mut parts = trimmed.splitn(2, char::is_whitespace);
                    let pid_str = match parts.next() {
                        Some(s) => s.trim(),
                        None => continue,
                    };
                    let command = match parts.next() {
                        Some(s) => s.trim(),
                        None => continue,
                    };

                    let command_lower = command.to_lowercase();

                    if !command_lower.contains(&process_name_lower) {
                        continue;
                    }

                    let ide_name = ls_extract_flag(command, "--ide_name").map(|v| v.to_lowercase());
                    let app_data =
                        ls_extract_flag(command, "--app_data_dir").map(|v| v.to_lowercase());

                    let has_marker = markers_lower.iter().any(|m| {
                        // Prefer exact flag match; skip path fallback when
                        // a distinguishing flag exists.
                        if let Some(ref name) = ide_name {
                            return *name == *m;
                        }
                        if let Some(ref dir) = app_data {
                            return *dir == *m;
                        }
                        // Fallback: path substring
                        command_lower.contains(&format!("/{}/", m))
                            || command_lower.contains(&format!("{0}{1}{0}", char::from(92u8), m))
                    });
                    if !has_marker {
                        continue;
                    }

                    if let Ok(p) = pid_str.parse::<i32>() {
                        found = Some((p, command.to_string()));
                        break;
                    }
                }

                let (process_pid, command) = match found {
                    Some(pair) => pair,
                    None => {
                        log::info!("[plugin:{}] LS process not found", pid);
                        return Ok("null".to_string());
                    }
                };

                // Extract CSRF token
                let csrf = match ls_extract_flag(&command, &opts.csrf_flag) {
                    Some(c) => c,
                    None => {
                        log::warn!("[plugin:{}] CSRF token not found in process args", pid);
                        return Ok("null".to_string());
                    }
                };

                // Extract extension port (optional)
                let extension_port = opts.port_flag.as_ref().and_then(|flag| {
                    ls_extract_flag(&command, flag).and_then(|v| v.parse::<i32>().ok())
                });

                // Extract extra flags (optional)
                let mut extra = std::collections::HashMap::new();
                if let Some(ref flags) = opts.extra_flags {
                    for flag in flags {
                        if let Some(val) = ls_extract_flag(&command, flag) {
                            // Use flag name without leading dashes as key
                            let key = flag.trim_start_matches('-').to_string();
                            extra.insert(key, val);
                        }
                    }
                }

                let ports = match ls_listening_ports(process_pid) {
                    Ok(ports) => ports,
                    Err(e) => {
                        log::warn!("[plugin:{}] port lookup failed: {}", pid, e);
                        Vec::new()
                    }
                };

                if ports.is_empty() && extension_port.is_none() {
                    log::warn!(
                        "[plugin:{}] no listening ports found for pid {}",
                        pid,
                        process_pid
                    );
                    return Ok("null".to_string());
                }

                log::info!(
                    "[plugin:{}] LS found: pid={}, ports={:?}, csrf=[REDACTED]",
                    pid,
                    process_pid,
                    ports
                );

                let result = LsDiscoverResult {
                    pid: process_pid,
                    csrf,
                    ports,
                    extra,
                    extension_port,
                };

                serde_json::to_string(&result).map_err(|e| {
                    Exception::throw_message(&ctx_inner, &format!("serialize failed: {}", e))
                })
            },
        )?,
    )?;

    host.set("ls", ls_obj)?;
    Ok(())
}

pub fn patch_ls_wrapper(ctx: &rquickjs::Ctx<'_>) -> rquickjs::Result<()> {
    ctx.eval::<(), _>(
        r#"
        (function() {
            var rawFn = __openusage_ctx.host.ls._discoverRaw;
            __openusage_ctx.host.ls.discover = function(opts) {
                var optsJson;
                try { optsJson = JSON.stringify(opts); } catch (e) { return null; }
                var json = rawFn(optsJson);
                if (json === "null") return null;
                return JSON.parse(json);
            };
        })();
        "#
        .as_bytes(),
    )
}

/// Extract value of a CLI flag from a command string.
/// Handles both `--flag value` and `--flag=value` forms.
fn ls_extract_flag(command: &str, flag: &str) -> Option<String> {
    let parts: Vec<&str> = command.split_whitespace().collect();
    let flag_eq = format!("{}=", flag);
    for (i, part) in parts.iter().enumerate() {
        if *part == flag {
            if i + 1 < parts.len() {
                return Some(parts[i + 1].to_string());
            }
        } else if part.starts_with(&flag_eq) {
            return Some(part[flag_eq.len()..].to_string());
        }
    }
    None
}

#[cfg(not(windows))]
fn ls_list_processes(_process_name: &str) -> Result<String, String> {
    // Use ps -e on Linux (GNU ps); -ax on macOS/BSD
    let (ps_path, ps_args): (&str, &[&str]) = if std::env::consts::OS == "linux" {
        ("ps", &["-e", "-o", "pid=,args="][..])
    } else {
        ("/bin/ps", &["-ax", "-o", "pid=,command="][..])
    };
    let out = std::process::Command::new(ps_path)
        .args(ps_args)
        .output()
        .map_err(|e| format!("ps failed: {e}"))?;
    if !out.status.success() {
        return Err("ps returned non-zero".to_string());
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

/// Lists `pid command-line` lines for processes whose image name contains
/// `process_name`, matching the `ps` output shape used on macOS.
#[cfg(windows)]
fn ls_list_processes(process_name: &str) -> Result<String, String> {
    let name = ls_wql_safe_name(process_name);
    if name.is_empty() {
        return Err("empty process name".to_string());
    }
    let script = format!(
        r#"Get-CimInstance Win32_Process -Filter "Name LIKE '%{name}%'" | Where-Object {{ $_.CommandLine }} | ForEach-Object {{ [string]$_.ProcessId + ' ' + $_.CommandLine }}"#
    );
    ls_run_powershell(&script)
}

#[cfg(not(windows))]
fn ls_listening_ports(process_pid: i32) -> Result<Vec<i32>, String> {
    let lsof = ["/usr/sbin/lsof", "/usr/bin/lsof"]
        .iter()
        .find(|p| std::path::Path::new(p).exists())
        .copied()
        .ok_or_else(|| "lsof not found".to_string())?;
    let out = std::process::Command::new(lsof)
        .args(["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", &process_pid.to_string()])
        .output()
        .map_err(|e| format!("lsof failed: {e}"))?;
    if !out.status.success() {
        return Err("lsof returned non-zero".to_string());
    }
    Ok(ls_parse_listening_ports(&String::from_utf8_lossy(&out.stdout)))
}

#[cfg(windows)]
fn ls_listening_ports(process_pid: i32) -> Result<Vec<i32>, String> {
    let script = format!(
        "Get-NetTCPConnection -State Listen -OwningProcess {process_pid} -ErrorAction SilentlyContinue | ForEach-Object {{ $_.LocalPort }}"
    );
    Ok(ls_parse_port_lines(&ls_run_powershell(&script)?))
}

/// Drain a pipe on a side thread, keeping at most `cap` bytes in memory
/// (further output is discarded so a chatty child cannot block on a full
/// pipe or exhaust memory).
fn spawn_capped_reader<R: std::io::Read + Send + 'static>(
    mut reader: R,
    cap: u64,
) -> std::thread::JoinHandle<Vec<u8>> {
    std::thread::spawn(move || {
        let mut stored: Vec<u8> = Vec::new();
        let mut buf = [0u8; 8192];
        loop {
            match reader.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    let room = cap.saturating_sub(stored.len() as u64) as usize;
                    stored.extend_from_slice(&buf[..n.min(room)]);
                }
            }
        }
        stored
    })
}

/// Run a child with a wall-clock timeout, killing and reaping it on expiry.
/// Output is capped via side reader threads so a full pipe cannot deadlock
/// the child before the timeout fires.
fn run_command_with_timeout(
    command: &mut Command,
    timeout: Duration,
) -> std::io::Result<std::process::Output> {
    use std::io::ErrorKind;
    use std::process::Stdio;
    command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = command.spawn()?;
    let stdout_reader = child
        .stdout
        .take()
        .map(|pipe| spawn_capped_reader(pipe, MAX_CAPTURED_BYTES));
    let stderr_reader = child
        .stderr
        .take()
        .map(|pipe| spawn_capped_reader(pipe, MAX_CAPTURED_BYTES));
    let started = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) => {
                if started.elapsed() >= timeout {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(std::io::Error::new(
                        ErrorKind::TimedOut,
                        "process timed out",
                    ));
                }
                std::thread::sleep(Duration::from_millis(25));
            }
            Err(e) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(e);
            }
        }
    };
    let stdout = stdout_reader
        .and_then(|handle| handle.join().ok())
        .unwrap_or_default();
    let stderr = stderr_reader
        .and_then(|handle| handle.join().ok())
        .unwrap_or_default();
    Ok(std::process::Output {
        status,
        stdout,
        stderr,
    })
}

#[cfg(windows)]
fn ls_run_powershell(script: &str) -> Result<String, String> {
    // CIM/WMI enumeration can hang for minutes on a wedged WMI service;
    // bound the wait and kill PowerShell instead of leaking the probe
    // thread (and a child) on every refresh cycle.
    let mut command = std::process::Command::new("powershell.exe");
    command.args(["-NoProfile", "-NonInteractive", "-Command", script]);
    command_without_console_window(&mut command);
    let out = run_command_with_timeout(&mut command, Duration::from_secs(20))
        .map_err(|e| format!("powershell failed: {e}"))?;
    if !out.status.success() {
        return Err("powershell returned non-zero".to_string());
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

/// Keeps only characters that cannot break out of a WQL `LIKE` string.
#[cfg(any(windows, test))]
fn ls_wql_safe_name(name: &str) -> String {
    name.chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.'))
        .collect()
}

/// Parses one port number per line (PowerShell `LocalPort` output).
#[cfg(any(windows, test))]
fn ls_parse_port_lines(output: &str) -> Vec<i32> {
    let ports: std::collections::BTreeSet<i32> = output
        .lines()
        .filter_map(|l| l.trim().parse::<i32>().ok())
        .filter(|p| *p > 0 && *p < 65536)
        .collect();
    ports.into_iter().collect()
}

#[cfg(not(windows))]
/// Parse listening port numbers from `lsof -nP -iTCP -sTCP:LISTEN` output.
fn ls_parse_listening_ports(output: &str) -> Vec<i32> {
    let mut ports = std::collections::BTreeSet::new();
    for line in output.lines() {
        if !line.contains("LISTEN") {
            continue;
        }
        // lsof -nP output: ... TCP 127.0.0.1:PORT (LISTEN)  or  ... TCP *:PORT
        // Scan tokens in reverse to find the address:port token.
        for token in line.split_whitespace().rev() {
            if let Some(colon_pos) = token.rfind(':') {
                let port_str = &token[colon_pos + 1..];
                if let Ok(port) = port_str.parse::<i32>() {
                    if port > 0 && port < 65536 {
                        ports.insert(port);
                        break;
                    }
                }
            }
        }
    }
    ports.into_iter().collect()
}

fn inject_usage_daily<'js>(
    ctx: &Ctx<'js>,
    host: &Object<'js>,
    instance_id: &str,
    app_data_dir: &PathBuf,
    deferred_usage: Option<DeferredUsage>,
) -> rquickjs::Result<()> {
    let usage_daily_obj = Object::new(ctx.clone())?;
    let app_data = app_data_dir.clone();
    let iid = instance_id.to_string();

    usage_daily_obj.set(
        "_ingestRaw",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>, payload_json: String| -> rquickjs::Result<()> {
                if let Some(usage) = &deferred_usage {
                    usage.borrow_mut().push(payload_json).map_err(|message| {
                        Exception::throw_message(&ctx_inner, message)
                    })?;
                } else if let Err(e) = crate::usage_daily::ingest_json(&app_data, &iid, &payload_json) {
                    log::warn!("[plugin:{}] usageDaily.ingest failed: {}", iid, e);
                }
                Ok(())
            },
        )?,
    )?;

    host.set("usageDaily", usage_daily_obj)?;
    Ok(())
}

// Agent transcripts are machine-wide, not scoped to a configured Cursor account.
// Base-card behavior is unchanged; retain the existing host surface for other plugins.
fn cursor_transcript_logs_allowed(base_plugin_id: &str, instance_id: &str) -> bool {
    !matches!(base_plugin_id, "cursor" | "cursor-nightly") || instance_id == base_plugin_id
}

fn inject_cursor_logs<'js>(
    ctx: &Ctx<'js>,
    host: &Object<'js>,
    plugin_id: &str,
    deadline: ProbeDeadline,
    allow_local_history: bool,
    transcript_days: PathBuf,
) -> rquickjs::Result<()> {
    let cursor_logs_obj = Object::new(ctx.clone())?;
    let pid = plugin_id.to_string();

    cursor_logs_obj.set(
        "_queryRaw",
        Function::new(
            ctx.clone(),
            move |_ctx_inner: Ctx<'_>, opts_json: String| -> rquickjs::Result<String> {
                if !allow_local_history {
                    return Ok(serde_json::json!({ "status": "no_data", "data": { "daily": [] } }).to_string());
                }
                if deadline.has_elapsed() {
                    log_probe_deadline_skip(&pid, "cursorLogs");
                    return Ok(
                        serde_json::json!({ "status": "no_data", "data": { "daily": [] } })
                            .to_string(),
                    );
                }
                let since = serde_json::from_str::<serde_json::Value>(&opts_json)
                    .ok()
                    .and_then(|v| {
                        v.get("since")
                            .and_then(|s| s.as_str())
                            .map(|s| s.to_string())
                    })
                    .unwrap_or_default();
                let since = if since.is_empty() {
                    (chrono::Local::now().date_naive() - chrono::Duration::days(30))
                        .format("%Y%m%d")
                        .to_string()
                } else {
                    since
                };
                let saved = serde_json::from_str::<serde_json::Value>(&opts_json)
                    .ok()
                    .is_some_and(|v| v.get("saved") == Some(&serde_json::Value::Bool(true)));
                if saved {
                    let daily = crate::cursor_usage_logs::saved_daily_since(&since);
                    let status = if daily.is_empty() { "no_data" } else { "ok" };
                    return Ok(
                        serde_json::json!({ "status": status, "data": { "daily": daily } })
                            .to_string(),
                    );
                }
                let (status, daily) = crate::cursor_usage_logs::query_daily_since(&since, &transcript_days);
                let status_str = match status {
                    crate::cursor_usage_logs::CursorLogsStatus::Ok => "ok",
                    crate::cursor_usage_logs::CursorLogsStatus::NoData => "no_data",
                };
                Ok(serde_json::json!({
                    "status": status_str,
                    "data": { "daily": daily }
                })
                .to_string())
            },
        )?,
    )?;

    host.set("cursorLogs", cursor_logs_obj)?;
    Ok(())
}

fn inject_claude_logs<'js>(ctx: &Ctx<'js>, host: &Object<'js>, deadline: ProbeDeadline) -> rquickjs::Result<()> {
    let obj = Object::new(ctx.clone())?;
    obj.set(
        "_queryRaw",
        Function::new(ctx.clone(), move |_ctx_inner: Ctx<'_>, opts_json: String| -> rquickjs::Result<String> {
            Ok(super::local_scan::run(
                "claudeLogs", opts_json, deadline.optional_work_limit(), crate::claude_usage_scanner::query_daily_host_json,
            ))
        })?,
    )?;
    host.set("claudeLogs", obj)?;
    Ok(())
}

fn inject_codex_logs<'js>(ctx: &Ctx<'js>, host: &Object<'js>, deadline: ProbeDeadline) -> rquickjs::Result<()> {
    let obj = Object::new(ctx.clone())?;
    obj.set(
        "_queryRaw",
        Function::new(ctx.clone(), move |_ctx_inner: Ctx<'_>, opts_json: String| -> rquickjs::Result<String> {
            Ok(super::local_scan::run(
                "codexLogs", opts_json, deadline.optional_work_limit(), crate::codex_usage_scanner::query_daily_host_json,
            ))
        })?,
    )?;
    host.set("codexLogs", obj)?;
    Ok(())
}

fn inject_antigravity_logs<'js>(ctx: &Ctx<'js>, host: &Object<'js>, deadline: ProbeDeadline, checkpoint: PathBuf) -> rquickjs::Result<()> {
    let obj = Object::new(ctx.clone())?;
    obj.set(
        "_queryRaw",
        Function::new(ctx.clone(), move |_ctx_inner: Ctx<'_>, opts_json: String| -> rquickjs::Result<String> {
            let checkpoint = checkpoint.clone();
            Ok(super::local_scan::run("antigravityLogs", opts_json, deadline.optional_work_limit(), move |opts| {
                crate::antigravity_db_usage_scanner::query_daily_host_json(opts, &checkpoint)
            }))
        })?,
    )?;
    host.set("antigravityLogs", obj)?;
    Ok(())
}

// Grok Desktop/CLI history is machine-wide, not keyed by the saved remote account.
// Preserve the existing host surface for other plugins, but never scan for Grok extras.
fn grok_logs_allowed(base_plugin_id: &str, instance_id: &str) -> bool {
    base_plugin_id != "grok" || instance_id == base_plugin_id
}

fn inject_grok_logs<'js>(ctx: &Ctx<'js>, host: &Object<'js>, deadline: ProbeDeadline, allow_local_history: bool) -> rquickjs::Result<()> {
    let obj = Object::new(ctx.clone())?;
    obj.set(
        "_queryRaw",
        Function::new(ctx.clone(), move |_ctx_inner: Ctx<'_>, opts_json: String| -> rquickjs::Result<String> {
            if !allow_local_history {
                return Ok(
                    serde_json::json!({ "status": "no_data", "data": { "daily": [] } }).to_string(),
                );
            }
            Ok(super::local_scan::run(
                "grokLogs", opts_json, deadline.optional_work_limit(), crate::grok_usage_scanner::query_daily_host_json,
            ))
        })?,
    )?;
    host.set("grokLogs", obj)?;
    Ok(())
}

fn inject_cursor_usage_export<'js>(
    ctx: &Ctx<'js>,
    host: &Object<'js>,
    account: Option<&ProviderAccountContext>,
    deadline: ProbeDeadline,
) -> rquickjs::Result<()> {
    let export_obj = Object::new(ctx.clone())?;
    let account_for_mtd = account.cloned();
    export_obj.set(
        "_queryMtdRaw",
        Function::new(ctx.clone(), move |_ctx_inner: Ctx<'_>, opts: String| -> rquickjs::Result<String> {
            if deadline.has_elapsed() {
                return Ok(serde_json::json!({
                    "status": "error",
                    "message": "probe deadline exceeded"
                })
                .to_string());
            }
            let export_account = account_for_mtd
                .as_ref()
                .and_then(crate::cursor_usage_export::CursorExportAccount::from_provider_account);
            Ok(crate::cursor_usage_export::with_lookup_deadline(
                deadline.optional_work_limit(),
                || crate::cursor_usage_export::query_mtd_host_json_for_account(&opts, export_account.as_ref()),
            ))
        })?,
    )?;
    let account_for_stats = account.cloned();
    export_obj.set(
        "_queryStatsRaw",
        Function::new(ctx.clone(), move |_ctx_inner: Ctx<'_>, opts: String| -> rquickjs::Result<String> {
            if deadline.has_elapsed() {
                return Ok(serde_json::json!({
                    "status": "error",
                    "message": "probe deadline exceeded"
                })
                .to_string());
            }
            let export_account = account_for_stats
                .as_ref()
                .and_then(crate::cursor_usage_export::CursorExportAccount::from_provider_account);
            Ok(crate::cursor_usage_export::with_lookup_deadline(
                deadline.optional_work_limit(),
                || crate::cursor_usage_export::query_usage_stats_host_json_for_account(&opts, export_account.as_ref()),
            ))
        })?,
    )?;
    let account_for_daily = account.cloned();
    export_obj.set(
        "_queryDailyRaw",
        Function::new(ctx.clone(), move |_ctx_inner: Ctx<'_>, opts: String| -> rquickjs::Result<String> {
            if deadline.has_elapsed() {
                return Ok(serde_json::json!({
                    "status": "error",
                    "message": "probe deadline exceeded"
                })
                .to_string());
            }
            let export_account = account_for_daily
                .as_ref()
                .and_then(crate::cursor_usage_export::CursorExportAccount::from_provider_account);
            Ok(crate::cursor_usage_export::with_lookup_deadline(
                deadline.optional_work_limit(),
                || crate::cursor_usage_export::query_daily_billing_host_json_for_account(&opts, export_account.as_ref()),
            ))
        })?,
    )?;
    host.set("cursorUsageExport", export_obj)?;
    Ok(())
}

pub fn patch_cursor_usage_export_wrapper(ctx: &rquickjs::Ctx<'_>) -> rquickjs::Result<()> {
    ctx.eval::<(), _>(
        r#"
        (function() {
            function cursorExportOpts(opts) {
                var o = opts && typeof opts === "object" ? Object.assign({}, opts) : {};
                if (!o.pluginId && __openusage_ctx.account && __openusage_ctx.account.baseProviderId) {
                    o.pluginId = __openusage_ctx.account.baseProviderId;
                }
                return JSON.stringify(o);
            }
            var rawFn = __openusage_ctx.host.cursorUsageExport._queryMtdRaw;
            __openusage_ctx.host.cursorUsageExport.queryMtd = function(opts) {
                var result = rawFn(cursorExportOpts(opts));
                try {
                    var parsed = JSON.parse(result);
                    if (parsed && typeof parsed === "object" && typeof parsed.status === "string") {
                        return parsed;
                    }
                } catch (e) {}
                return { status: "error", message: "invalid MTD response" };
            };
            var statsRawFn = __openusage_ctx.host.cursorUsageExport._queryStatsRaw;
            __openusage_ctx.host.cursorUsageExport.queryStats = function(opts) {
                var result = statsRawFn(cursorExportOpts(opts));
                try {
                    var parsed = JSON.parse(result);
                    if (parsed && typeof parsed === "object" && typeof parsed.status === "string") {
                        return parsed;
                    }
                } catch (e) {}
                return { status: "error", message: "invalid usage stats response" };
            };
            var dailyRawFn = __openusage_ctx.host.cursorUsageExport._queryDailyRaw;
            __openusage_ctx.host.cursorUsageExport.queryDaily = function(opts) {
                var result = dailyRawFn(cursorExportOpts(opts));
                try {
                    var parsed = JSON.parse(result);
                    if (parsed && typeof parsed === "object" && typeof parsed.status === "string") {
                        return parsed;
                    }
                } catch (e) {}
                return { status: "error", message: "invalid daily billing response" };
            };
        })();
        "#
        .as_bytes(),
    )
}

pub fn patch_cursor_logs_wrapper(ctx: &rquickjs::Ctx<'_>) -> rquickjs::Result<()> {
    ctx.eval::<(), _>(
        r#"
        (function() {
            var rawFn = __openusage_ctx.host.cursorLogs._queryRaw;
            __openusage_ctx.host.cursorLogs.queryDaily = function(opts) {
                var result = rawFn(JSON.stringify(opts || {}));
                try {
                    var parsed = JSON.parse(result);
                    if (parsed && typeof parsed === "object" && typeof parsed.status === "string") {
                        return parsed;
                    }
                } catch (e) {}
                return { status: "no_data", data: { daily: [] } };
            };
        })();
        "#
        .as_bytes(),
    )
}

pub fn patch_claude_logs_wrapper(ctx: &rquickjs::Ctx<'_>) -> rquickjs::Result<()> {
    ctx.eval::<(), _>(
        r#"
        (function() {
            var rawFn = __openusage_ctx.host.claudeLogs._queryRaw;
            __openusage_ctx.host.claudeLogs.queryDaily = function(opts) {
                var result = rawFn(JSON.stringify(opts || {}));
                try {
                    var parsed = JSON.parse(result);
                    if (parsed && typeof parsed === "object" && typeof parsed.status === "string") {
                        return parsed;
                    }
                } catch (e) {}
                return { status: "no_data", data: { daily: [] } };
            };
        })();
        "#
        .as_bytes(),
    )
}

pub fn patch_codex_logs_wrapper(ctx: &rquickjs::Ctx<'_>) -> rquickjs::Result<()> {
    ctx.eval::<(), _>(
        r#"
        (function() {
            var rawFn = __openusage_ctx.host.codexLogs._queryRaw;
            __openusage_ctx.host.codexLogs.queryDaily = function(opts) {
                var result = rawFn(JSON.stringify(opts || {}));
                try {
                    var parsed = JSON.parse(result);
                    if (parsed && typeof parsed === "object" && typeof parsed.status === "string") {
                        return parsed;
                    }
                } catch (e) {}
                return { status: "no_data", data: { daily: [] } };
            };
        })();
        "#
        .as_bytes(),
    )
}

pub fn patch_antigravity_logs_wrapper(ctx: &rquickjs::Ctx<'_>) -> rquickjs::Result<()> {
    ctx.eval::<(), _>(
        r#"
        (function() {
            var rawFn = __openusage_ctx.host.antigravityLogs._queryRaw;
            __openusage_ctx.host.antigravityLogs.queryDaily = function(opts) {
                var result = rawFn(JSON.stringify(opts || {}));
                try {
                    var parsed = JSON.parse(result);
                    if (parsed && typeof parsed === "object" && typeof parsed.status === "string") {
                        return parsed;
                    }
                } catch (e) {}
                return { status: "no_data", data: { daily: [] } };
            };
        })();
        "#
        .as_bytes(),
    )
}

pub fn patch_grok_logs_wrapper(ctx: &rquickjs::Ctx<'_>) -> rquickjs::Result<()> {
    ctx.eval::<(), _>(
        r#"
        (function() {
            var rawFn = __openusage_ctx.host.grokLogs._queryRaw;
            __openusage_ctx.host.grokLogs.queryDaily = function(opts) {
                var result = rawFn(JSON.stringify(opts || {}));
                try {
                    var parsed = JSON.parse(result);
                    if (parsed && typeof parsed === "object" && typeof parsed.status === "string") {
                        return parsed;
                    }
                } catch (e) {}
                return { status: "no_data", data: { daily: [] } };
            };
        })();
        "#
        .as_bytes(),
    )
}

pub fn patch_usage_daily_wrapper(ctx: &rquickjs::Ctx<'_>) -> rquickjs::Result<()> {
    ctx.eval::<(), _>(
        r#"
        (function() {
            var rawFn = __openusage_ctx.host.usageDaily._ingestRaw;
            __openusage_ctx.host.usageDaily.ingest = function(opts) {
                rawFn(JSON.stringify(opts || {}));
            };
        })();
        "#
        .as_bytes(),
    )
}

#[derive(Default, serde::Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct FireworksBillingExportOpts {
    api_key: String,
    account_id: String,
    start_time: String,
    end_time: String,
}

fn firectl_runner_candidates() -> [&'static str; 3] {
    ["firectl", "/opt/homebrew/bin/firectl", "/usr/local/bin/firectl"]
}

fn resolve_firectl_runner() -> Option<String> {
    // Cache only a found binary: a miss costs little and must not hide a
    // newly installed firectl until the next app restart.
    static FIRECTL_RUNNER: Mutex<Option<String>> = Mutex::new(None);
    if let Ok(guard) = FIRECTL_RUNNER.lock() {
        if let Some(cached) = guard.as_ref() {
            return Some(cached.clone());
        }
    }
    for candidate in firectl_runner_candidates() {
        let mut command = Command::new(candidate);
        command.arg("--help");
        command_without_console_window(&mut command);
        if run_command_with_timeout(&mut command, Duration::from_secs(5))
            .is_ok_and(|output| output.status.success())
        {
            let resolved = candidate.to_string();
            if let Ok(mut guard) = FIRECTL_RUNNER.lock() {
                *guard = Some(resolved.clone());
            }
            return Some(resolved);
        }
    }
    None
}

fn fireworks_auth_ini_contents(api_key: &str) -> String {
    format!("[fireworks]\napi_key = {}\n", api_key)
}

/// A private, atomically created workspace owned only by this export. TempDir
/// removes it on every return path, including failure and unwinding.
fn create_fireworks_export_dir(parent: &Path) -> std::io::Result<tempfile::TempDir> {
    let mut builder = tempfile::Builder::new();
    builder.prefix("quotabar-fireworks-");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        builder.permissions(std::fs::Permissions::from_mode(0o700));
    }
    builder.tempdir_in(parent)
}

fn write_fireworks_auth_ini(auth_root: &Path, api_key: &str) -> std::io::Result<PathBuf> {
    let fireworks_dir = auth_root.join(".fireworks");
    let mut builder = std::fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(&fireworks_dir)?;

    let auth_ini_path = fireworks_dir.join("auth.ini");
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    use std::io::Write;
    options
        .open(&auth_ini_path)?
        .write_all(fireworks_auth_ini_contents(api_key).as_bytes())?;
    Ok(auth_ini_path)
}

fn run_fireworks_billing_export_timeout(
    command: &mut Command,
    plugin_id: &str,
    timeout: std::time::Duration,
) -> Result<std::process::Output, &'static str> {
    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(err) => {
            log::warn!(
                "[plugin:{}] failed to spawn firectl billing export: {}",
                plugin_id,
                err
            );
            return Err("runner_failed");
        }
    };

    let mut stdout_reader = child
        .stdout
        .take()
        .map(|stdout| spawn_capped_reader(stdout, MAX_CAPTURED_BYTES));
    let mut stderr_reader = child
        .stderr
        .take()
        .map(|stderr| spawn_capped_reader(stderr, MAX_CAPTURED_BYTES));

    let start = std::time::Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                let stdout = stdout_reader
                    .take()
                    .and_then(|reader| reader.join().ok())
                    .unwrap_or_default();
                let stderr = stderr_reader
                    .take()
                    .and_then(|reader| reader.join().ok())
                    .unwrap_or_default();
                return Ok(std::process::Output {
                    status,
                    stdout,
                    stderr,
                });
            }
            Ok(None) => {
                if start.elapsed() > timeout {
                    let _ = child.kill();
                    let _ = child.wait();
                    let _ = stdout_reader.take().and_then(|reader| reader.join().ok());
                    let _ = stderr_reader.take().and_then(|reader| reader.join().ok());
                    log::warn!(
                        "[plugin:{}] firectl billing export timed out after {}s",
                        plugin_id,
                        timeout.as_secs()
                    );
                    return Err("timed_out");
                }
                std::thread::sleep(std::time::Duration::from_millis(
                    FIRECTL_POLL_INTERVAL_MS,
                ));
            }
            Err(err) => {
                log::warn!(
                    "[plugin:{}] firectl billing export wait failed: {}",
                    plugin_id,
                    err
                );
                let _ = child.kill();
                let _ = child.wait();
                let _ = stdout_reader.take().and_then(|reader| reader.join().ok());
                let _ = stderr_reader.take().and_then(|reader| reader.join().ok());
                return Err("runner_failed");
            }
        }
    }
}

// Child diagnostics can include credentials or account data. Report only the
// exit code and leave the existing generic provider failure status intact.
fn report_fireworks_export_failure(
    output: &std::process::Output,
    warn: impl FnOnce(&str),
) -> &'static str {
    let message = match output.status.code() {
        Some(code) => format!("firectl billing export failed (exit code {code})"),
        None => "firectl billing export failed (no exit code)".to_string(),
    };
    warn(&message);
    "runner_failed"
}

fn run_fireworks_billing_export(
    opts: &FireworksBillingExportOpts,
    plugin_id: &str,
) -> serde_json::Value {
    if opts.api_key.trim().is_empty()
        || opts.account_id.trim().is_empty()
        || opts.start_time.trim().is_empty()
        || opts.end_time.trim().is_empty()
    {
        return serde_json::json!({ "status": "invalid_opts" });
    }

    let Some(program) = resolve_firectl_runner() else {
        log::warn!("[plugin:{}] firectl not found for billing export", plugin_id);
        return serde_json::json!({ "status": "no_runner" });
    };

    let workspace = match create_fireworks_export_dir(&std::env::temp_dir()) {
        Ok(workspace) => workspace,
        Err(err) => {
            log::warn!(
                "[plugin:{}] failed to create Fireworks export temp dir: {}",
                plugin_id,
                err
            );
            return serde_json::json!({ "status": "runner_failed" });
        }
    };
    let temp_dir = workspace.path();
    if let Err(err) = write_fireworks_auth_ini(temp_dir, opts.api_key.trim()) {
        log::warn!(
            "[plugin:{}] failed to prepare Fireworks auth config: {}",
            plugin_id,
            err
        );
        return serde_json::json!({ "status": "runner_failed" });
    }

    // Each command has its own current directory, auth file and CSV output.
    let file_name = "billing.csv";
    let output_path = temp_dir.join(file_name);
    let mut command = Command::new(&program);
    command
        .current_dir(temp_dir)
        .env("HOME", temp_dir)
        .env("USERPROFILE", temp_dir)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .args([
            "billing",
            "export-metrics",
            "--account-id",
            opts.account_id.trim(),
            "--start-time",
            opts.start_time.trim(),
            "--end-time",
            opts.end_time.trim(),
            "--filename",
            file_name,
        ]);
    command_without_console_window(&mut command);
    let result = run_fireworks_billing_export_timeout(
        &mut command,
        plugin_id,
        std::time::Duration::from_secs(FIRECTL_TIMEOUT_SECS),
    );

    let read_csv = || std::fs::read_to_string(&output_path).ok();

    match result {
        Ok(output) if output.status.success() => {
            let csv = read_csv();
            match csv {
                Some(text) if !text.trim().is_empty() => {
                    serde_json::json!({ "status": "ok", "csv": text })
                }
                _ => {
                    log::warn!(
                        "[plugin:{}] billing export succeeded but no CSV was produced",
                        plugin_id
                    );
                    serde_json::json!({ "status": "empty" })
                }
            }
        }
        Ok(output) => {
            let status = report_fireworks_export_failure(&output, |message| {
                log::warn!("[plugin:{}] {}", plugin_id, message);
            });
            serde_json::json!({ "status": status })
        }
        Err(status) => serde_json::json!({ "status": status }),
    }
}

fn inject_fireworks<'js>(
    ctx: &Ctx<'js>,
    host: &Object<'js>,
    plugin_id: &str,
) -> rquickjs::Result<()> {
    let fireworks_obj = Object::new(ctx.clone())?;
    let pid = plugin_id.to_string();

    fireworks_obj.set(
        "_exportBillingMetricsRaw",
        Function::new(
            ctx.clone(),
            move |_ctx_inner: Ctx<'_>, opts_json: String| -> rquickjs::Result<String> {
                let opts: FireworksBillingExportOpts =
                    serde_json::from_str(&opts_json).unwrap_or_default();
                Ok(run_fireworks_billing_export(&opts, &pid).to_string())
            },
        )?,
    )?;

    host.set("fireworks", fireworks_obj)?;
    Ok(())
}

pub fn patch_fireworks_wrapper(ctx: &rquickjs::Ctx<'_>) -> rquickjs::Result<()> {
    ctx.eval::<(), _>(
        r#"
        (function() {
            var rawFn = __openusage_ctx.host.fireworks._exportBillingMetricsRaw;
            __openusage_ctx.host.fireworks.exportBillingMetrics = function(opts) {
                var result = rawFn(JSON.stringify(opts || {}));
                try {
                    var parsed = JSON.parse(result);
                    if (parsed && typeof parsed === "object" && typeof parsed.status === "string") {
                        return parsed;
                    }
                } catch (e) {}
                return { status: "runner_failed" };
            };
        })();
        "#
        .as_bytes(),
    )
}

fn block_antigravity_keychain<'js>(
    ctx: &Ctx<'js>,
    plugin_id: &str,
    operation: &str,
) -> rquickjs::Result<()> {
    if crate::google_terms::blocks(crate::google_terms::is_antigravity_plugin(plugin_id)) {
        log::warn!(
            "[plugin:{}] refused keychain {}: {}",
            plugin_id,
            operation,
            crate::google_terms::BLOCKED_MESSAGE
        );
        return Err(Exception::throw_message(ctx, crate::google_terms::BLOCKED_MESSAGE));
    }
    Ok(())
}

fn inject_keychain<'js>(
    ctx: &Ctx<'js>,
    host: &Object<'js>,
    plugin_id: &str,
) -> rquickjs::Result<()> {
    let keychain_obj = Object::new(ctx.clone())?;
    let pid_read = plugin_id.to_string();
    #[cfg(windows)]
    let codex_account = if plugin_id == "codex" {
        windows_codex_account(
            plugin_id,
            read_env_from_process("CODEX_HOME").as_deref(),
            dirs::home_dir().as_deref(),
        )
    } else {
        None
    };
    #[cfg(windows)]
    let codex_read_account = codex_account.clone();

    keychain_obj.set(
        "readGenericPassword",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>,
                  service: String,
                  account_args: Rest<Option<String>>|
                  -> rquickjs::Result<String> {
                let account = account_args
                    .0
                    .into_iter()
                    .next()
                    .flatten()
                    .and_then(|value| {
                        let trimmed = value.trim();
                        if trimmed.is_empty() {
                            None
                        } else {
                            Some(trimmed.to_string())
                        }
                    });
                block_antigravity_keychain(&ctx_inner, &pid_read, "read")?;
                let redacted_account = account.as_deref().map(redact_value);
                if let Some(ref redacted) = redacted_account {
                    log::info!(
                        "[plugin:{}] keychain read: service={}, account={}",
                        pid_read,
                        service,
                        redacted
                    );
                } else {
                    log::info!("[plugin:{}] keychain read: service={}", pid_read, service);
                }

                if cfg!(target_os = "macos") {
                    let args = if let Some(ref account) = account {
                        keychain_find_generic_password_args_for_account(&service, account)
                    } else {
                        keychain_find_generic_password_args(&service)
                    };
                    let output = std::process::Command::new("security")
                        .args(args)
                        .output()
                        .map_err(|e| {
                            Exception::throw_message(
                                &ctx_inner,
                                &format!("keychain read failed: {}", e),
                            )
                        })?;

                    if !output.status.success() {
                        let stderr = String::from_utf8_lossy(&output.stderr);
                        let first_line = stderr.lines().next().unwrap_or("").trim();
                        if let Some(ref redacted) = redacted_account {
                            log::warn!(
                                "[plugin:{}] keychain read miss: service={}, account={}, error={}",
                                pid_read,
                                service,
                                redacted,
                                first_line
                            );
                        } else {
                            log::warn!(
                                "[plugin:{}] keychain read miss: service={}, error={}",
                                pid_read,
                                service,
                                first_line
                            );
                        }
                        return Err(Exception::throw_message(
                            &ctx_inner,
                            &format!("keychain item not found: {}", first_line),
                        ));
                    }

                    if let Some(ref redacted) = redacted_account {
                        log::info!(
                            "[plugin:{}] keychain read hit: service={}, account={}",
                            pid_read,
                            service,
                            redacted
                        );
                    } else {
                        log::info!(
                            "[plugin:{}] keychain read hit: service={}",
                            pid_read,
                            service
                        );
                    }
                    return Ok(String::from_utf8_lossy(&output.stdout).trim().to_string());
                }

                #[cfg(windows)]
                if service == "Codex Auth" && account.is_none() {
                    let user = codex_read_account.as_deref().ok_or_else(|| {
                        Exception::throw_message(&ctx_inner, "No selected Codex home")
                    })?;
                    return keyring::Entry::new(&service, user)
                        .and_then(|entry| entry.get_password())
                        .map_err(|_| Exception::throw_message(&ctx_inner, "No sign-in for this Codex home"));
                }

                match read_platform_keyring_password(&service, account.as_deref()) {
                    Ok(value) => {
                        if let Some(ref redacted) = redacted_account {
                            log::info!(
                                "[plugin:{}] keyring read hit: service={}, account={}",
                                pid_read,
                                service,
                                redacted
                            );
                        } else {
                            log::info!(
                                "[plugin:{}] keyring read hit: service={}",
                                pid_read,
                                service
                            );
                        }
                        Ok(value)
                    }
                    Err(err) => {
                        if let Some(ref redacted) = redacted_account {
                            log::warn!(
                                "[plugin:{}] keyring read miss: service={}, account={}, error={}",
                                pid_read,
                                service,
                                redacted,
                                err
                            );
                        } else {
                            log::warn!(
                                "[plugin:{}] keyring read miss: service={}, error={}",
                                pid_read,
                                service,
                                err
                            );
                        }
                        Err(Exception::throw_message(
                            &ctx_inner,
                            &format!("keychain item not found: {}", err),
                        ))
                    }
                }
            },
        )?,
    )?;

    let pid_read_current_user = plugin_id.to_string();
    keychain_obj.set(
        "readGenericPasswordForCurrentUser",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>, service: String| -> rquickjs::Result<String> {
                block_antigravity_keychain(&ctx_inner, &pid_read_current_user, "read")?;
                let account = current_platform_keychain_account();
                let redacted_account = redact_value(&account);
                log::info!(
                    "[plugin:{}] keychain read: service={}, account={}",
                    pid_read_current_user,
                    service,
                    redacted_account
                );

                if cfg!(target_os = "macos") {
                    let args =
                        keychain_find_generic_password_args_for_account(&service, &account);
                    let output = std::process::Command::new("security")
                        .args(&args)
                        .output()
                        .map_err(|e| {
                            Exception::throw_message(
                                &ctx_inner,
                                &format!("keychain read failed: {}", e),
                            )
                        })?;

                    if !output.status.success() {
                        let stderr = String::from_utf8_lossy(&output.stderr);
                        let first_line = stderr.lines().next().unwrap_or("").trim();
                        log::warn!(
                            "[plugin:{}] keychain read miss: service={}, account={}, error={}",
                            pid_read_current_user,
                            service,
                            redacted_account,
                            first_line
                        );
                        return Err(Exception::throw_message(
                            &ctx_inner,
                            &format!("keychain item not found: {}", first_line),
                        ));
                    }

                    log::info!(
                        "[plugin:{}] keychain read hit: service={}, account={}",
                        pid_read_current_user,
                        service,
                        redacted_account
                    );
                    return Ok(String::from_utf8_lossy(&output.stdout).trim().to_string());
                }

                match read_platform_keyring_password(&service, Some(&account)) {
                    Ok(value) => {
                        log::info!(
                            "[plugin:{}] keyring read hit: service={}, account={}",
                            pid_read_current_user,
                            service,
                            redacted_account
                        );
                        Ok(value)
                    }
                    Err(err) => {
                        log::warn!(
                            "[plugin:{}] keyring read miss: service={}, account={}, error={}",
                            pid_read_current_user,
                            service,
                            redacted_account,
                            err
                        );
                        Err(Exception::throw_message(
                            &ctx_inner,
                            &format!("keychain item not found: {}", err),
                        ))
                    }
                }
            },
        )?,
    )?;

    let pid_write_account = plugin_id.to_string();
    keychain_obj.set(
        "writeGenericPasswordForAccount",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>,
                  service: String,
                  account: String,
                  value: String|
                  -> rquickjs::Result<()> {
                block_antigravity_keychain(&ctx_inner, &pid_write_account, "write")?;
                let account = account.trim().to_string();
                if account.is_empty() {
                    return Err(Exception::throw_message(
                        &ctx_inner,
                        "keychain account must not be empty",
                    ));
                }
                let redacted_account = redact_value(&account);
                log::info!(
                    "[plugin:{}] keychain write: service={}, account={}",
                    pid_write_account,
                    service,
                    redacted_account
                );

                if cfg!(target_os = "macos") {
                    let output = std::process::Command::new("security")
                        .args(keychain_add_generic_password_args_for_account(
                            &service, &account, &value,
                        ))
                        .output()
                        .map_err(|e| {
                            Exception::throw_message(
                                &ctx_inner,
                                &format!("keychain write failed: {}", e),
                            )
                        })?;
                    if !output.status.success() {
                        let stderr = String::from_utf8_lossy(&output.stderr);
                        let first_line = stderr.lines().next().unwrap_or("").trim();
                        return Err(Exception::throw_message(
                            &ctx_inner,
                            &format!("keychain write failed: {}", first_line),
                        ));
                    }
                    return Ok(());
                }

                write_platform_keyring_password(&service, Some(&account), &value).map_err(
                    |err| Exception::throw_message(&ctx_inner, &format!("keychain write failed: {}", err)),
                )
            },
        )?,
    )?;

    let pid_write = plugin_id.to_string();
    keychain_obj.set(
        "writeGenericPassword",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>, service: String, value: String| -> rquickjs::Result<()> {
                #[cfg(windows)]
                if service == "Codex Auth" {
                    let user = codex_account.as_deref().ok_or_else(|| {
                        Exception::throw_message(&ctx_inner, "No selected Codex home")
                    })?;
                    return keyring::Entry::new(&service, user)
                        .and_then(|entry| entry.set_password(&value))
                        .map_err(|_| Exception::throw_message(&ctx_inner, "Could not save the Codex sign-in"));
                }
                block_antigravity_keychain(&ctx_inner, &pid_write, "write")?;
                if !cfg!(target_os = "macos") {
                    return write_platform_keyring_password(&service, None, &value).map_err(|err| {
                        Exception::throw_message(
                            &ctx_inner,
                            &format!("keychain write failed: {}", err),
                        )
                    });
                }
                log::info!("[plugin:{}] keychain write: service={}", pid_write, service);

                let mut account_arg: Option<String> = None;
                let find_output = std::process::Command::new("security")
                    .args(["find-generic-password", "-s", &service])
                    .output();

                if let Ok(output) = find_output {
                    if output.status.success() {
                        let stdout = String::from_utf8_lossy(&output.stdout);
                        for line in stdout.lines() {
                            if let Some(start) = line.find("\"acct\"<blob>=\"") {
                                let rest = &line[start + 14..];
                                if let Some(end) = rest.find('"') {
                                    account_arg = Some(rest[..end].to_string());
                                    break;
                                }
                            }
                        }
                    }
                }

                let output = if let Some(ref acct) = account_arg {
                    std::process::Command::new("security")
                        .args(keychain_add_generic_password_args_for_account(
                            &service, acct, &value,
                        ))
                        .output()
                } else {
                    std::process::Command::new("security")
                        .args(keychain_add_generic_password_args(&service, &value))
                        .output()
                }
                .map_err(|e| {
                    Exception::throw_message(&ctx_inner, &format!("keychain write failed: {}", e))
                })?;

                if !output.status.success() {
                    let stderr = String::from_utf8_lossy(&output.stderr);
                    let first_line = stderr.lines().next().unwrap_or("").trim();
                    log::warn!(
                        "[plugin:{}] keychain write failed: service={}, error={}",
                        pid_write,
                        service,
                        first_line
                    );
                    return Err(Exception::throw_message(
                        &ctx_inner,
                        &format!("keychain write failed: {}", first_line),
                    ));
                }

                log::info!(
                    "[plugin:{}] keychain write succeeded: service={}",
                    pid_write,
                    service
                );
                Ok(())
            },
        )?,
    )?;

    let pid_write_current_user = plugin_id.to_string();
    keychain_obj.set(
        "writeGenericPasswordForCurrentUser",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>, service: String, value: String| -> rquickjs::Result<()> {
                block_antigravity_keychain(&ctx_inner, &pid_write_current_user, "write")?;
                let account = current_platform_keychain_account();
                let redacted_account = redact_value(&account);
                log::info!(
                    "[plugin:{}] keychain write: service={}, account={}",
                    pid_write_current_user,
                    service,
                    redacted_account
                );
                if cfg!(target_os = "macos") {
                    let output = std::process::Command::new("security")
                        .args(keychain_add_generic_password_args_for_account(
                            &service, &account, &value,
                        ))
                        .output()
                        .map_err(|e| {
                            Exception::throw_message(
                                &ctx_inner,
                                &format!("keychain write failed: {}", e),
                            )
                        })?;
                    if !output.status.success() {
                        let stderr = String::from_utf8_lossy(&output.stderr);
                        let first_line = stderr.lines().next().unwrap_or("").trim();
                        return Err(Exception::throw_message(
                            &ctx_inner,
                            &format!("keychain write failed: {}", first_line),
                        ));
                    }
                    return Ok(());
                }
                write_platform_keyring_password(&service, Some(&account), &value).map_err(|err| {
                    Exception::throw_message(&ctx_inner, &format!("keychain write failed: {}", err))
                })
            },
        )?,
    )?;

    let pid_delete = plugin_id.to_string();
    keychain_obj.set(
        "deleteGenericPassword",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>,
                  service: String,
                  account_args: Rest<Option<String>>|
                  -> rquickjs::Result<()> {
                block_antigravity_keychain(&ctx_inner, &pid_delete, "delete")?;
                let account = account_args
                    .0
                    .into_iter()
                    .next()
                    .flatten()
                    .and_then(|value| {
                        let trimmed = value.trim();
                        if trimmed.is_empty() {
                            None
                        } else {
                            Some(trimmed.to_string())
                        }
                    });
                log::info!("[plugin:{}] keychain delete: service={}", pid_delete, service);
                if cfg!(target_os = "macos") {
                    let mut args = vec![
                        OsString::from("delete-generic-password"),
                        OsString::from("-s"),
                        OsString::from(&service),
                    ];
                    if let Some(account) = account.as_ref() {
                        args.push(OsString::from("-a"));
                        args.push(OsString::from(account));
                    }
                    let output = std::process::Command::new("security")
                        .args(args)
                        .output()
                        .map_err(|e| {
                            Exception::throw_message(
                                &ctx_inner,
                                &format!("keychain delete failed: {}", e),
                            )
                        })?;
                    if !output.status.success() {
                        let stderr = String::from_utf8_lossy(&output.stderr);
                        let first_line = stderr.lines().next().unwrap_or("").trim();
                        return Err(Exception::throw_message(
                            &ctx_inner,
                            &format!("keychain delete failed: {}", first_line),
                        ));
                    }
                    return Ok(());
                }
                delete_platform_keyring_password(&service, account.as_deref()).map_err(|err| {
                    Exception::throw_message(&ctx_inner, &format!("keychain delete failed: {}", err))
                })
            },
        )?,
    )?;

    host.set("keychain", keychain_obj)?;
    Ok(())
}

fn rusqlite_value_to_json(v: rusqlite::types::Value) -> JsonValue {
    match v {
        rusqlite::types::Value::Null => JsonValue::Null,
        rusqlite::types::Value::Integer(i) => JsonValue::Number(serde_json::Number::from(i)),
        rusqlite::types::Value::Real(f) => serde_json::Number::from_f64(f)
            .map(JsonValue::Number)
            .unwrap_or(JsonValue::Null),
        rusqlite::types::Value::Text(s) => JsonValue::String(s),
        rusqlite::types::Value::Blob(b) => JsonValue::String(String::from_utf8_lossy(&b).into_owned()),
    }
}

fn sqlite_query_impl(expanded: &str, sql: &str) -> Result<String, String> {
    // Read the schema inside the engine's retry boundary, including live WAL databases.
    let conn = quotabar_engine::sqlite::open_read_only_for_scan(
        Path::new(expanded), true, Duration::from_secs(15),
    )
    .map_err(|e| e.to_string())?
    .ok_or_else(|| "SQLite database not found".to_string())?;
    let mut stmt = conn.prepare(sql).map_err(|e| e.to_string())?;
    let col_names: Vec<String> = stmt.column_names().into_iter().map(String::from).collect();
    let rows = stmt
        .query_map([], |row| {
            let mut obj = Map::new();
            for (i, name) in col_names.iter().enumerate() {
                let v: rusqlite::types::Value = row.get(i).map_err(|e| rusqlite::Error::ToSqlConversionFailure(Box::new(e)))?;
                obj.insert(name.clone(), rusqlite_value_to_json(v));
            }
            Ok(JsonValue::Object(obj))
        })
        .map_err(|e| e.to_string())?;
    let arr: Result<Vec<_>, _> = rows.collect();
    let arr = arr.map_err(|e| e.to_string())?;
    serde_json::to_string(&arr).map_err(|e| e.to_string())
}

fn sqlite_exec_impl(expanded: &str, sql: &str) -> Result<(), String> {
    let conn = Connection::open(expanded).map_err(|e| e.to_string())?;
    conn.execute_batch(sql).map_err(|e| e.to_string())?;
    Ok(())
}

fn inject_sqlite<'js>(ctx: &Ctx<'js>, host: &Object<'js>, plugin_id: &str) -> rquickjs::Result<()> {
    let sqlite_obj = Object::new(ctx.clone())?;

    sqlite_obj.set(
        "query",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>, db_path: String, sql: String| -> rquickjs::Result<String> {
                reject_path_traversal(&ctx_inner, &db_path)?;
                if sql.lines().any(|line| line.trim_start().starts_with('.')) {
                    return Err(Exception::throw_message(
                        &ctx_inner,
                        "sqlite3 dot-commands are not allowed",
                    ));
                }
                let expanded = expand_path(&db_path);
                sqlite_query_impl(&expanded, &sql).map_err(|e| Exception::throw_message(&ctx_inner, &e))
            },
        )?,
    )?;

    sqlite_obj.set(
        "exec",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>, db_path: String, sql: String| -> rquickjs::Result<()> {
                reject_path_traversal(&ctx_inner, &db_path)?;
                if sql.lines().any(|line| line.trim_start().starts_with('.')) {
                    return Err(Exception::throw_message(
                        &ctx_inner,
                        "sqlite3 dot-commands are not allowed",
                    ));
                }
                let expanded = expand_path(&db_path);
                sqlite_exec_impl(&expanded, &sql).map_err(|e| Exception::throw_message(&ctx_inner, &e))
            },
        )?,
    )?;

    sqlite_obj.set(
        "stamp",
        Function::new(ctx.clone(), |ctx_inner: Ctx<'_>, db_path: String| -> rquickjs::Result<String> {
            reject_path_traversal(&ctx_inner, &db_path)?;
            Ok(super::history_memo::sqlite_stamp(Path::new(&expand_path(&db_path))))
        })?,
    )?;
    let pid = plugin_id.to_string();
    sqlite_obj.set(
        "memoGet",
        Function::new(ctx.clone(), move |key: String, stamp: String| super::history_memo::get(&pid, &key, &stamp))?,
    )?;
    let pid = plugin_id.to_string();
    sqlite_obj.set(
        "memoSet",
        Function::new(ctx.clone(), move |key: String, stamp: String, value: String| {
            super::history_memo::set(&pid, &key, &stamp, value)
        })?,
    )?;

    host.set("sqlite", sqlite_obj)?;
    Ok(())
}

fn inject_chromium_cookies<'js>(
    ctx: &Ctx<'js>,
    host: &Object<'js>,
    plugin_id: &str,
) -> rquickjs::Result<()> {
    let cookies_obj = Object::new(ctx.clone())?;
    let pid = plugin_id.to_string();

    cookies_obj.set(
        "_readRaw",
        Function::new(
            ctx.clone(),
            move |ctx_inner: Ctx<'_>, opts_json: String| -> rquickjs::Result<String> {
                let opts: crate::chromium_cookies::ChromiumCookiesReadOpts =
                    serde_json::from_str(&opts_json).map_err(|e| {
                        Exception::throw_message(
                            &ctx_inner,
                            &format!("invalid chromiumCookies.read args: {}", e),
                        )
                    })?;
                if crate::google_terms::blocks(
                    opts.hosts.iter().any(|host| crate::google_terms::is_google_cookie_host(host)),
                ) {
                    log::warn!(
                        "[plugin:{}] refused Google cookie read: {}",
                        pid,
                        crate::google_terms::BLOCKED_MESSAGE
                    );
                    return Err(Exception::throw_message(
                        &ctx_inner,
                        crate::google_terms::BLOCKED_MESSAGE,
                    ));
                }
                log::info!(
                    "[plugin:{}] chromiumCookies.read: {} names, {} hosts",
                    pid,
                    opts.names.len(),
                    opts.hosts.len()
                );
                let map = crate::chromium_cookies::read_chromium_cookies(&opts)
                    .map_err(|e| Exception::throw_message(&ctx_inner, &e))?;
                serde_json::to_string(&map).map_err(|e| {
                    Exception::throw_message(&ctx_inner, &format!("serialize cookies failed: {}", e))
                })
            },
        )?,
    )?;

    host.set("chromiumCookies", cookies_obj)?;
    Ok(())
}

pub fn patch_chromium_cookies_wrapper(ctx: &rquickjs::Ctx<'_>) -> rquickjs::Result<()> {
    ctx.eval::<(), _>(
        r#"
        (function() {
            var rawFn = __openusage_ctx.host.chromiumCookies._readRaw;
            __openusage_ctx.host.chromiumCookies.read = function(opts) {
                var json = JSON.stringify({
                    hosts: (opts && opts.hosts) || [],
                    names: (opts && opts.names) || []
                });
                var respJson = rawFn(json);
                return JSON.parse(respJson);
            };
        })();
        "#
        .as_bytes(),
    )
}

fn iso_now() -> String {
    chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
}

fn path_has_parent_segment(path: &str) -> bool {
    path.split(&['/', '\\']).any(|segment| segment == "..")
}

fn reject_path_traversal<'js>(ctx: &Ctx<'js>, path: &str) -> rquickjs::Result<()> {
    if path_has_parent_segment(path) {
        return Err(Exception::throw_message(ctx, "path traversal is not allowed"));
    }
    Ok(())
}

fn expand_path(path: &str) -> String {
    if path == "~" {
        if let Some(home) = home_dir() {
            return home.to_string_lossy().to_string();
        }
    }
    if path.starts_with("~/") || path.starts_with("~\\") {
        if let Some(home) = home_dir() {
            return home.join(&path[2..]).to_string_lossy().to_string();
        }
    }
    path.to_string()
}

#[cfg(test)]
mod tests {
    #[test]
    fn expand_path_handles_windows_separator() {
        let home = super::home_dir().expect("home dir");
        assert_eq!(
            expand_path(r"~\.codex\auth.json"),
            home.join(r".codex\auth.json").to_string_lossy().to_string()
        );
    }

    #[cfg(unix)]
    #[test]
    fn run_command_with_timeout_kills_hung_child() {
        let started = std::time::Instant::now();
        let result = run_command_with_timeout(
            &mut Command::new("sleep").arg("30"),
            std::time::Duration::from_millis(200),
        );
        assert!(result.is_err(), "hung child must time out, got: {:?}", result.map(|o| o.status));
        assert!(started.elapsed() < std::time::Duration::from_secs(10));
    }

    #[cfg(unix)]
    #[test]
    fn run_command_with_timeout_returns_fast_output() {
        let out = run_command_with_timeout(
            &mut Command::new("echo").arg("hello-quotabar"),
            std::time::Duration::from_secs(10),
        )
        .expect("fast child succeeds");
        assert!(out.status.success());
        assert!(String::from_utf8_lossy(&out.stdout).contains("hello-quotabar"));
    }

    #[test]
    fn ls_parse_port_lines_dedupes_and_filters() {
        let output = "53123
0
53124
53123
abc
70000
";
        assert_eq!(ls_parse_port_lines(output), vec![53123, 53124]);
    }

    #[test]
    fn ls_wql_safe_name_strips_quotes_and_wildcards() {
        assert_eq!(ls_wql_safe_name("language_server' OR '1%"), "language_serverOR1");
    }
    use super::*;
    use rquickjs::{Context, Function, Object, Runtime};

    fn encrypt_aes_256_gcm_envelope_for_test(key: &[u8], plaintext: &str) -> String {
        let iv = [7_u8; 16];
        type Aes256Gcm16 = AesGcm<Aes256, U16>;
        let cipher = Aes256Gcm16::new_from_slice(key).expect("encrypt init");
        let nonce = Nonce::<U16>::from_slice(&iv);
        let ciphertext_and_tag = cipher
            .encrypt(nonce, plaintext.as_bytes())
            .expect("encrypt finalize");
        let split_at = ciphertext_and_tag.len() - 16;
        let (ciphertext, tag) = ciphertext_and_tag.split_at(split_at);

        format!(
            "{}:{}:{}",
            BASE64_STANDARD.encode(iv),
            BASE64_STANDARD.encode(tag),
            BASE64_STANDARD.encode(ciphertext)
        )
    }

    #[test]
    fn app_support_path_candidates_cover_linux_macos_windows() {
        let paths = app_support_path_candidates_for("Kiro/User/globalStorage/state.vscdb", false, None);
        assert_eq!(paths.len(), 3);
        assert!(paths[0].starts_with("~/.config/Kiro/"));
        assert!(paths[1].contains("Library/Application Support/Kiro/"));
        assert!(paths[2].contains("AppData/Roaming/Kiro/"));
    }

    #[test]
    fn windows_app_support_prefers_redirected_roaming_for_all_shared_callers() {
        let temp = tempfile::tempdir().expect("tempdir");
        let roaming = temp.path().join("redirected roaming");
        let stale = temp.path().join("stale profile");
        for relative in [
            "Cursor/auth.json",
            "Cursor Nightly/User/globalStorage/state.vscdb",
            "Kiro/User/globalStorage/state.vscdb",
            "Kiro/logs",
            "Kiro/User/globalStorage/kiro.kiroagent/profile.json",
            "Devin/User/globalStorage/state.vscdb",
            "Devin - Next/User/globalStorage/state.vscdb",
            "Windsurf/User/globalStorage/state.vscdb",
        ] {
            let native_path = roaming.join(relative);
            let stale_path = stale.join(relative);
            for path in [&native_path, &stale_path] {
                std::fs::create_dir_all(path.parent().unwrap()).unwrap();
                if relative.ends_with("/logs") {
                    std::fs::create_dir_all(path).unwrap();
                } else {
                    std::fs::write(path, "synthetic fixture").unwrap();
                }
            }
            let paths = app_support_path_candidates_for(relative, true, Some(&roaming));
            assert_eq!(paths[0], native_path.to_string_lossy());
            assert_eq!(paths[1], format!("~/AppData/Roaming/{relative}"));
            assert_eq!(paths[2], format!("~/.config/{relative}"));
            assert_eq!(paths[3], format!("~/Library/Application Support/{relative}"));
            // Exercise the real existing-path selector with entirely synthetic roots.
            let candidates = vec![paths[0].clone(), stale_path.to_string_lossy().into_owned()];
            assert_eq!(first_existing_path(&candidates), Some(paths[0].clone()));
        }
    }

    #[test]
    fn windows_app_support_without_known_folder_prefers_legacy_native_path() {
        let relative = "Windsurf/User/globalStorage/state.vscdb";
        let expected = vec![
            format!("~/AppData/Roaming/{relative}"),
            format!("~/.config/{relative}"),
            format!("~/Library/Application Support/{relative}"),
        ];
        assert_eq!(app_support_path_candidates_for(relative, true, None), expected);
        assert_eq!(app_support_path_candidates_for(relative, true, Some(Path::new("relative"))), expected);
    }

    #[test]
    fn windows_app_support_rejects_paths_that_could_escape_known_folder() {
        for relative in ["", "C:/other/profile", r"D:\other\profile", "Kiro/../Cursor", r"Kiro\..\Cursor"] {
            assert!(app_support_path_candidates_for(relative, true, None).is_empty());
        }
    }

    #[test]
    fn windows_foreign_keyring_targets_cover_go_keyring_and_keytar() {
        assert_eq!(
            windows_foreign_keyring_targets("Factory CLI", "auth-encryption-key"),
            ["Factory CLI:auth-encryption-key", "Factory CLI/auth-encryption-key"]
        );
        assert!(windows_foreign_keyring_targets("Factory CLI", "").is_empty());
        assert_eq!(windows_foreign_keyring_targets("gh:github.com", ""), ["gh:github.com:"]);
        assert_eq!(windows_foreign_keyring_targets("gh:github.com", "alice"),
            ["gh:github.com:alice", "gh:github.com/alice"]);
    }

    #[test]
    fn windows_codex_keyring_is_specific_to_the_selected_home() {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path();
        let expected = quotabar_engine::providers::codex::auth::keychain_account_for_codex_home(&home.join(".codex"));
        assert_eq!(windows_codex_account("codex", None, Some(home)), Some(expected.clone()));
        let work = dir.path().join("Work profile");
        std::fs::create_dir(&work).unwrap();
        let other = windows_codex_account("codex", work.to_str(), Some(home)).unwrap();
        assert_ne!(other, expected);
        assert_eq!(other, quotabar_engine::providers::codex::auth::keychain_account_for_codex_home(&work));
        assert_eq!(windows_codex_account("codex:work", None, Some(home)), None);
        assert_eq!(windows_codex_account("codex", Some("relative"), Some(home)), None);
        assert_eq!(windows_codex_account("codex", None, None), None);
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn windows_keyring_reads_a_keytar_credential() {
        let service = format!("QuotaBar Test {}", std::process::id());
        let entry = keyring::Entry::new_with_target(&format!("{service}/key"), &service, "key").unwrap();
        entry.set_secret(b"c2VjcmV0LWtleQ==").unwrap();
        let read = read_windows_keyring_password(&service, Some("key"));
        entry.delete_credential().unwrap();
        assert_eq!(read.unwrap(), "c2VjcmV0LWtleQ==");
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn windows_keyring_miss_does_not_name_the_user() {
        let service = "QuotaBar Test Missing Credential";
        let error = read_windows_keyring_password(service, Some("Jane Doe")).unwrap_err();
        assert!(error.missing);
        assert!(error.message.contains(service), "{error}");
        assert!(!error.message.contains("Jane"), "{error}");
    }

    #[test]
    fn windows_go_keyring_secret_decodes_raw_utf8() {
        let raw = br#"{"token":{"access_token":"test-token"}}"#.to_vec();
        assert_eq!(
            decode_windows_go_keyring_secret(raw).expect("raw go-keyring secret"),
            r#"{"token":{"access_token":"test-token"}}"#
        );
    }

    #[test]
    fn windows_go_keyring_secret_rejects_utf16_password_bytes() {
        let utf16le = vec![b'{', 0, b'}', 0];
        assert!(decode_windows_go_keyring_secret(utf16le).is_err());
    }

    #[test]
    fn windows_credential_blob_prefers_utf8_then_utf16le() {
        let utf8 = br#"{"token":{"access_token":"from-agy"}}"#.to_vec();
        assert_eq!(
            decode_windows_credential_blob(utf8).expect("utf8"),
            r#"{"token":{"access_token":"from-agy"}}"#
        );

        // `{` `}` as UTF-16LE → "{}"
        let utf16le = vec![b'{', 0, b'}', 0];
        assert_eq!(
            decode_windows_credential_blob(utf16le).expect("utf16"),
            "{}"
        );
    }

    #[test]
    fn windows_utf16le_secret_decodes_json_payload() {
        let json = r#"{"token":{"access_token":"refreshed"}}"#;
        let mut utf16le = Vec::new();
        for unit in json.encode_utf16() {
            utf16le.extend_from_slice(&unit.to_le_bytes());
        }
        assert_eq!(
            decode_windows_keyring_utf16le_secret(&utf16le).expect("utf16 json"),
            json
        );
    }

    #[test]
    fn first_existing_path_returns_first_match() {
        let dir = tempfile::tempdir().expect("tempdir");
        let existing = dir.path().join("found.txt");
        std::fs::write(&existing, "ok").expect("write");
        let missing = dir.path().join("missing.txt");
        let paths = vec![
            missing.to_string_lossy().to_string(),
            existing.to_string_lossy().to_string(),
        ];
        let found = first_existing_path(&paths).expect("found");
        assert_eq!(found, existing.to_string_lossy());
    }

    #[test]
    fn last_non_empty_trimmed_line_uses_final_value_when_stdout_is_noisy() {
        let stdout = "banner line\nanother message\n  sk-test-key-12345  \n";
        let value = last_non_empty_trimmed_line(stdout);
        assert_eq!(value.as_deref(), Some("sk-test-key-12345"));
    }

    #[test]
    fn last_non_empty_trimmed_line_returns_none_for_empty_stdout() {
        let stdout = "  \n\n\t\n";
        let value = last_non_empty_trimmed_line(stdout);
        assert!(value.is_none());
    }

    #[test]
    fn decrypt_aes_256_gcm_envelope_round_trips_plaintext() {
        let key = [11_u8; 32];
        let key_b64 = BASE64_STANDARD.encode(key);
        let plaintext = r#"{"access_token":"token","refresh_token":"refresh"}"#;
        let envelope = encrypt_aes_256_gcm_envelope_for_test(&key, plaintext);

        let decrypted =
            decrypt_aes_256_gcm_envelope(&envelope, &key_b64).expect("decrypt envelope");

        assert_eq!(decrypted, plaintext);
    }

    #[test]
    fn encrypt_aes_256_gcm_envelope_round_trips_plaintext() {
        let key = [21_u8; 32];
        let key_b64 = BASE64_STANDARD.encode(key);
        let plaintext = r#"{"access_token":"token-2","refresh_token":"refresh-2"}"#;

        let envelope = encrypt_aes_256_gcm_envelope(plaintext, &key_b64).expect("encrypt envelope");
        let decrypted =
            decrypt_aes_256_gcm_envelope(&envelope, &key_b64).expect("decrypt envelope");

        assert_eq!(decrypted, plaintext);
    }

    #[test]
    fn decrypt_aes_256_gcm_envelope_rejects_invalid_component_lengths() {
        let key_b64 = BASE64_STANDARD.encode([9_u8; 32]);
        let short_key_b64 = BASE64_STANDARD.encode([7_u8; 31]);
        let iv_b64 = BASE64_STANDARD.encode([1_u8; 15]);
        let tag_b64 = BASE64_STANDARD.encode([2_u8; 16]);
        let ciphertext_b64 = BASE64_STANDARD.encode([3_u8; 8]);

        let key_err =
            decrypt_aes_256_gcm_envelope("AQ==:AQ==:AQ==", &short_key_b64).expect_err("key length");
        assert!(key_err.contains("expected 32 bytes"));

        let iv_err = decrypt_aes_256_gcm_envelope(
            &format!("{}:{}:{}", iv_b64, tag_b64, ciphertext_b64),
            &key_b64,
        )
        .expect_err("iv length");
        assert!(iv_err.contains("iv length"));

        let short_tag_b64 = BASE64_STANDARD.encode([2_u8; 15]);
        let tag_err = decrypt_aes_256_gcm_envelope(
            &format!(
                "{}:{}:{}",
                BASE64_STANDARD.encode([1_u8; 16]),
                short_tag_b64,
                ciphertext_b64
            ),
            &key_b64,
        )
        .expect_err("tag length");
        assert!(tag_err.contains("auth tag length"));
    }

    #[test]
    fn path_has_parent_segment_detects_dot_dot() {
        assert!(path_has_parent_segment("~/../../etc/passwd"));
        assert!(path_has_parent_segment("/tmp/../etc/passwd"));
        assert!(!path_has_parent_segment("~/.config/Cursor/User/globalStorage/state.vscdb"));
    }

    #[test]
    fn sanitize_env_value_strips_ansi_and_control_sequences() {
        let raw = "\u{1b}[?1000l\n  sk-test-key-12345\u{1b}[?2004h\r\n";
        let value = sanitize_env_value(raw);
        assert_eq!(value.as_deref(), Some("sk-test-key-12345"));
    }

    #[test]
    fn extract_marked_value_accepts_banner_glued_to_start_marker() {
        let stdout = "memory 34 GiB __OPENUSAGE_ENV_START__\n/home/dev/.codex\n__OPENUSAGE_ENV_END__\n";
        assert_eq!(
            parse_interactive_shell_env_output(
                stdout,
                "__OPENUSAGE_ENV_START__",
                "__OPENUSAGE_ENV_END__"
            )
            .as_deref(),
            Some("/home/dev/.codex")
        );
    }

    #[test]
    fn extract_marked_value_ignores_noisy_shell_output() {
        let stdout = concat!(
            "startup banner\n",
            "\u{1b}[31mplugin failed\u{1b}[0m\n",
            "__OPENUSAGE_ENV_START__\n",
            "  sk-test-key-12345  \n",
            "__OPENUSAGE_ENV_END__\n",
            "\u{1b}[32muser@host\u{1b}[0m\n"
        );
        let value =
            extract_marked_value(stdout, "__OPENUSAGE_ENV_START__", "__OPENUSAGE_ENV_END__");
        assert_eq!(value.as_deref(), Some("sk-test-key-12345"));
    }

    #[test]
    fn extract_marked_value_strips_inline_terminal_sequences_from_marked_value() {
        let stdout = concat!(
            "__OPENUSAGE_ENV_START__\n",
            "\u{1b}[?1000l\n",
            "  sk-test-key-12345\u{1b}[?2004h\r\n",
            "__OPENUSAGE_ENV_END__\n"
        );
        let value =
            extract_marked_value(stdout, "__OPENUSAGE_ENV_START__", "__OPENUSAGE_ENV_END__");
        assert_eq!(value.as_deref(), Some("sk-test-key-12345"));
    }

    #[test]
    fn extract_marked_value_returns_none_when_marked_value_is_empty() {
        let stdout = "__OPENUSAGE_ENV_START__\n  \n__OPENUSAGE_ENV_END__\n";
        let value =
            extract_marked_value(stdout, "__OPENUSAGE_ENV_START__", "__OPENUSAGE_ENV_END__");
        assert!(value.is_none());
    }

    #[test]
    fn parse_interactive_shell_env_output_does_not_fallback_to_end_marker_for_empty_value() {
        let stdout = "__OPENUSAGE_ENV_START__\n  \n__OPENUSAGE_ENV_END__\n";
        let value = parse_interactive_shell_env_output(
            stdout,
            "__OPENUSAGE_ENV_START__",
            "__OPENUSAGE_ENV_END__",
        );
        assert!(value.is_none());
    }

    #[test]
    fn parse_interactive_shell_env_output_falls_back_without_markers() {
        let stdout = "\u{1b}[?1000l\n  sk-test-key-12345\u{1b}[?2004h\r\n";
        let value = parse_interactive_shell_env_output(
            stdout,
            "__OPENUSAGE_ENV_START__",
            "__OPENUSAGE_ENV_END__",
        );
        assert_eq!(value.as_deref(), Some("sk-test-key-12345"));
    }

    #[test]
    fn crypto_api_exposes_decrypt() {
        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        ctx.with(|ctx| {
            let app_data = std::env::temp_dir();
            inject_host_api(&ctx, "test", "test", None, &app_data, "0.0.0")
                .expect("inject host api");
            let globals = ctx.globals();
            let probe_ctx: Object = globals.get("__openusage_ctx").expect("probe ctx");
            let host: Object = probe_ctx.get("host").expect("host");
            let crypto: Object = host.get("crypto").expect("crypto");
            let _decrypt: Function = crypto.get("decryptAes256Gcm").expect("decryptAes256Gcm");
            let _encrypt: Function = crypto.get("encryptAes256Gcm").expect("encryptAes256Gcm");
        });
    }

    #[test]
    fn keychain_api_exposes_write() {
        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        ctx.with(|ctx| {
            let app_data = std::env::temp_dir();
            inject_host_api(&ctx, "test", "test", None, &app_data, "0.0.0")
                .expect("inject host api");
            let globals = ctx.globals();
            let probe_ctx: Object = globals.get("__openusage_ctx").expect("probe ctx");
            let host: Object = probe_ctx.get("host").expect("host");
            let keychain: Object = host.get("keychain").expect("keychain");
            let _read: Function = keychain
                .get("readGenericPassword")
                .expect("readGenericPassword");
            let _write: Function = keychain
                .get("writeGenericPassword")
                .expect("writeGenericPassword");
            let _write_current: Function = keychain
                .get("writeGenericPasswordForCurrentUser")
                .expect("writeGenericPasswordForCurrentUser");
            let _delete: Function = keychain
                .get("deleteGenericPassword")
                .expect("deleteGenericPassword");
        });
    }

    #[test]
    fn log_api_exposes_debug_level() {
        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        ctx.with(|ctx| {
            let app_data = std::env::temp_dir();
            inject_host_api(&ctx, "test", "test", None, &app_data, "0.0.0")
                .expect("inject host api");
            let result: String = ctx
                .eval(r#"__openusage_ctx.host.log.debug("debug message"); "ok""#)
                .expect("debug log must be callable");
            assert_eq!(result, "ok");
        });
    }

    #[test]
    fn env_allowlist_includes_windows_provider_overrides() {
        assert!(env_allowed_for_plugin("opencode-go", "OPENCODE_DB"));
        assert!(env_allowed_for_plugin("amp", "AMP_DATA_DIR"));
        assert!(env_allowed_for_plugin("amp", "LOCALAPPDATA"));
        assert!(!env_allowed_for_plugin("synthetic", "LOCALAPPDATA"));
        assert!(env_allowed_for_plugin("jetbrains-ai-assistant", "APPDATA"));
        assert!(env_allowed_for_plugin("jetbrains-ai-assistant", "LOCALAPPDATA"));
        assert!(!env_allowed_for_plugin("claude", "OPENCODE_DB"));
    }

    #[test]
    fn keychain_read_generic_password_accepts_optional_account_arg_from_js() {
        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        ctx.with(|ctx| {
            let app_data = std::env::temp_dir();
            inject_host_api(&ctx, "test", "test", None, &app_data, "0.0.0")
                .expect("inject host api");

            let message: String = ctx
                .eval(
                    r#"
                    try {
                        __openusage_ctx.host.keychain.readGenericPassword("__openusage_missing_service__");
                        "ok";
                    } catch (e) {
                        String(e);
                    }
                    "#,
                )
                .expect("js eval");

            assert!(
                !message.contains("2 where expected"),
                "single-arg call should reach the keychain implementation, got: {}",
                message
            );
        });
    }

    #[test]
    fn cursor_paths_resolve_state_db_accepts_zero_args_from_js() {
        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        let app_data = tempfile::tempdir().expect("app data fixture");
        let app_data_path = app_data.path().to_path_buf();
        ctx.with(|ctx| {
            for plugin_id in ["cursor", "test-without-cursor"] {
                inject_host_api(&ctx, plugin_id, plugin_id, None, &app_data_path, "0.0.0")
                    .expect("inject host api");
                let expected = crate::cursor_paths::resolve_cursor_state_db_for_plugin_id(plugin_id)
                    .map(|path| path.to_string_lossy().into_owned());
                let result: Option<String> = ctx
                    .eval("__openusage_ctx.host.cursorPaths.resolveStateDb()")
                    .expect("resolveStateDb must accept a zero-argument call");
                assert_eq!(result, expected, "{plugin_id}");
            }
        });
    }

    #[test]
    fn public_build_refuses_google_access_below_the_plugins() {
        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        let app_data = tempfile::tempdir().expect("app data fixture");
        let app_data_path = app_data.path().to_path_buf();
        ctx.with(|ctx| {
            inject_host_api(&ctx, "antigravity", "antigravity", None, &app_data_path, "0.0.0")
                .expect("inject host api");
            patch_http_wrapper(&ctx).expect("patch http");
            patch_chromium_cookies_wrapper(&ctx).expect("patch chromium cookies");
            install_http_mock(vec![(200, "{}"); 4]);

            let private: bool = ctx
                .eval("__openusage_ctx.app.googlePrivateAccess")
                .expect("googlePrivateAccess");
            assert!(!private, "tests compile as a public build");

            for script in [
                r#"__openusage_ctx.host.http.request({ url: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota", method: "POST" })"#,
                r#"__openusage_ctx.host.http.request({ url: "https://oauth2.googleapis.com/token", method: "POST" })"#,
                r#"__openusage_ctx.host.keychain.readGenericPassword("gemini")"#,
                r#"__openusage_ctx.host.keychain.readGenericPasswordForCurrentUser("gemini")"#,
                r#"__openusage_ctx.host.keychain.writeGenericPassword("gemini", "token")"#,
                r#"__openusage_ctx.host.keychain.writeGenericPasswordForCurrentUser("gemini", "token")"#,
                r#"__openusage_ctx.host.keychain.writeGenericPasswordForAccount("gemini", "antigravity", "token")"#,
                r#"__openusage_ctx.host.keychain.deleteGenericPassword("gemini")"#,
                r#"__openusage_ctx.host.chromiumCookies.read({ hosts: [".google.com"], names: ["SID"] })"#,
            ] {
                let message: String = ctx
                    .eval(format!(
                        "(function() {{ try {{ {script}; return 'allowed' }} catch (e) {{ return String(e && e.message || e) }} }})()"
                    ))
                    .expect("probe script");
                assert!(message.contains(crate::google_terms::BLOCKED_MESSAGE), "{script}: {message}");
            }

            let discovered: Option<String> = ctx
                .eval(r#"__openusage_ctx.host.ls._discoverRaw(JSON.stringify({ processName: "language_server", markers: ["antigravity"], csrfFlag: "--csrf_token" }))"#)
                .ok()
                .filter(|raw: &String| raw != "null");
            assert!(discovered.is_none(), "public builds must not discover Antigravity's language server");

            assert!(take_http_mock_requests().is_empty(), "blocked requests must never reach the network or a mock");
        });
    }

    #[test]
    fn antigravity_account_instance_refuses_keychain_access() {
        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        let app_data = tempfile::tempdir().expect("app data fixture");
        ctx.with(|ctx| {
            inject_host_api(
                &ctx,
                "antigravity",
                "antigravity:work",
                None,
                &app_data.path().to_path_buf(),
                "0.0.0",
            )
            .expect("inject host api");
            let message: String = ctx
                .eval(
                    r#"(function() { try { __openusage_ctx.host.keychain.readGenericPassword("gemini"); return 'allowed' } catch (e) { return String(e && e.message || e) } })()"#,
                )
                .expect("probe script");
            assert!(
                message.contains(crate::google_terms::BLOCKED_MESSAGE),
                "{message}"
            );
        });
    }

    #[test]
    fn crypto_api_exposes_sha256_hex() {
        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        ctx.with(|ctx| {
            let app_data = std::env::temp_dir();
            inject_host_api(&ctx, "test", "test", None, &app_data, "0.0.0")
                .expect("inject host api");
            let result: String = ctx
                .eval(r#"__openusage_ctx.host.crypto.sha256Hex("hello")"#)
                .expect("js sha256");
            assert_eq!(
                result,
                "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
            );
        });
    }

    #[test]
    fn crypto_api_exposes_sha1_hex() {
        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        ctx.with(|ctx| {
            let app_data = std::env::temp_dir();
            inject_host_api(&ctx, "test", "test", None, &app_data, "0.0.0")
                .expect("inject host api");
            let result: String = ctx
                .eval(r#"__openusage_ctx.host.crypto.sha1Hex("hello")"#)
                .expect("js sha1");
            assert_eq!(result, "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d");
        });
    }

    #[test]
    fn chromium_cookies_api_exposes_read() {
        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        ctx.with(|ctx| {
            let app_data = std::env::temp_dir();
            inject_host_api(&ctx, "test", "test", None, &app_data, "0.0.0")
                .expect("inject host api");
            patch_chromium_cookies_wrapper(&ctx).expect("patch chromium cookies");
            let globals = ctx.globals();
            let probe_ctx: Object = globals.get("__openusage_ctx").expect("probe ctx");
            let host: Object = probe_ctx.get("host").expect("host");
            let cookies: Object = host.get("chromiumCookies").expect("chromiumCookies");
            let _raw: Function = cookies.get("_readRaw").expect("_readRaw");
            let _read: Function = cookies.get("read").expect("read");
        });
    }

    #[test]
    fn fireworks_concurrent_export_workspaces_are_isolated_and_cleaned_independently() {
        let parent = tempfile::tempdir().unwrap();
        let barrier = std::sync::Barrier::new(2);
        let (first, second) = std::thread::scope(|scope| {
            let stage = |token: &str, csv: &str| {
                barrier.wait();
                let workspace = create_fireworks_export_dir(parent.path()).unwrap();
                let auth = write_fireworks_auth_ini(workspace.path(), token).unwrap();
                let output = workspace.path().join("billing.csv");
                std::fs::write(&output, csv).unwrap();
                (workspace, auth, output)
            };
            let first = scope.spawn(move || stage("synthetic-fixture-a", "account-a row"));
            let second = scope.spawn(move || stage("synthetic-fixture-b", "account-b row"));
            (first.join().unwrap(), second.join().unwrap())
        });
        let (first_workspace, first_auth, first_csv) = first;
        let (second_workspace, second_auth, second_csv) = second;
        assert_ne!(first_workspace.path(), second_workspace.path());
        assert_eq!(
            std::fs::read_to_string(&first_auth).unwrap(),
            fireworks_auth_ini_contents("synthetic-fixture-a")
        );
        assert_eq!(
            std::fs::read_to_string(&second_auth).unwrap(),
            fireworks_auth_ini_contents("synthetic-fixture-b")
        );
        assert_eq!(std::fs::read_to_string(&first_csv).unwrap(), "account-a row");
        assert_eq!(std::fs::read_to_string(&second_csv).unwrap(), "account-b row");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            for path in [
                first_workspace.path(),
                first_auth.parent().unwrap(),
                second_workspace.path(),
                second_auth.parent().unwrap(),
            ] {
                assert_eq!(std::fs::metadata(path).unwrap().permissions().mode() & 0o077, 0);
            }
            for path in [&first_auth, &second_auth] {
                assert_eq!(std::fs::metadata(path).unwrap().permissions().mode() & 0o077, 0);
            }
        }
        let first_dir = first_workspace.path().to_path_buf();
        let second_dir = second_workspace.path().to_path_buf();
        drop(first_workspace);
        assert!(!first_dir.exists());
        assert_eq!(
            std::fs::read_to_string(&second_auth).unwrap(),
            fireworks_auth_ini_contents("synthetic-fixture-b")
        );
        assert_eq!(std::fs::read_to_string(&second_csv).unwrap(), "account-b row");
        drop(second_workspace);
        assert!(!second_dir.exists());
    }

    #[test]
    fn fireworks_auth_failure_does_not_overwrite_an_existing_file_and_workspace_is_removed() {
        let parent = tempfile::tempdir().unwrap();
        let workspace = create_fireworks_export_dir(parent.path()).unwrap();
        let path = workspace.path().to_path_buf();
        let auth = write_fireworks_auth_ini(workspace.path(), "synthetic-original").unwrap();
        assert!(write_fireworks_auth_ini(workspace.path(), "synthetic-replacement").is_err());
        assert_eq!(
            std::fs::read_to_string(auth).unwrap(),
            fireworks_auth_ini_contents("synthetic-original")
        );
        drop(workspace);
        assert!(!path.exists());
    }

    #[test]
    #[cfg(any(unix, windows))]
    fn fireworks_export_failure_logs_exit_code_without_child_payload() {
        #[cfg(unix)]
        let output = Command::new("sh")
            .args([
                "-c",
                "echo fixture-stdout-secret; echo fixture-stderr-secret >&2; exit 23",
            ])
            .output()
            .unwrap();
        #[cfg(windows)]
        let output = Command::new("cmd.exe")
            .args([
                "/D",
                "/C",
                "echo fixture-stdout-secret && echo fixture-stderr-secret 1>&2 && exit /b 23",
            ])
            .output()
            .unwrap();

        assert_eq!(output.status.code(), Some(23));
        assert!(String::from_utf8_lossy(&output.stdout).contains("fixture-stdout-secret"));
        assert!(String::from_utf8_lossy(&output.stderr).contains("fixture-stderr-secret"));

        let mut diagnostic = String::new();
        let status = report_fireworks_export_failure(&output, |message| {
            diagnostic.push_str(message);
        });
        assert_eq!(status, "runner_failed");
        assert_eq!(diagnostic, "firectl billing export failed (exit code 23)");
        assert!(!diagnostic.contains("fixture-stdout-secret"));
        assert!(!diagnostic.contains("fixture-stderr-secret"));
    }

    #[test]
    fn fireworks_api_exposes_billing_export_helper() {
        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        ctx.with(|ctx| {
            let app_data = std::env::temp_dir();
            inject_host_api(&ctx, "test", "test", None, &app_data, "0.0.0")
                .expect("inject host api");
            patch_fireworks_wrapper(&ctx).expect("patch fireworks wrapper");
            let globals = ctx.globals();
            let probe_ctx: Object = globals.get("__openusage_ctx").expect("probe ctx");
            let host: Object = probe_ctx.get("host").expect("host");
            let fireworks: Object = host.get("fireworks").expect("fireworks");
            let _raw: Function = fireworks
                .get("_exportBillingMetricsRaw")
                .expect("_exportBillingMetricsRaw");
            let _wrapped: Function = fireworks
                .get("exportBillingMetrics")
                .expect("exportBillingMetrics");
        });
    }

    #[test]
    fn antigravity_logs_query_daily_returns_status() {
        let home = tempfile::tempdir().expect("empty home");
        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        ctx.with(|ctx| {
            let app_data = std::env::temp_dir();
            inject_host_api(&ctx, "test", "test", None, &app_data, "0.0.0")
                .expect("inject host api");
            patch_antigravity_logs_wrapper(&ctx).expect("patch antigravity logs wrapper");
            // An empty home: the test covers the bridge, not the history saved on this machine.
            let query = format!(
                "JSON.stringify(__openusage_ctx.host.antigravityLogs.queryDaily({}))",
                serde_json::json!({ "homePath": home.path() })
            );
            let json: String = ctx.eval(query).expect("queryDaily");
            let v: serde_json::Value = serde_json::from_str(&json).expect("json");
            let status = v.get("status").and_then(|s| s.as_str()).unwrap_or("");
            assert!(status == "ok" || status == "no_data", "got {status}");
            assert!(v.get("data").and_then(|d| d.get("daily")).and_then(|d| d.as_array()).is_some());
        });
    }

    #[test]
    fn cursor_transcript_scope_rejects_only_additional_cursor_accounts() {
        assert!(cursor_transcript_logs_allowed("cursor", "cursor"));
        assert!(cursor_transcript_logs_allowed("cursor-nightly", "cursor-nightly"));
        assert!(!cursor_transcript_logs_allowed("cursor", "cursor:work"));
        assert!(!cursor_transcript_logs_allowed("cursor-nightly", "cursor-nightly:work"));
        assert!(cursor_transcript_logs_allowed("test", "test"));
        assert!(cursor_transcript_logs_allowed("amp", "amp:work"));
    }

    #[test]
    fn cursor_transcript_extra_raw_query_returns_no_data() {
        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        ctx.with(|ctx| {
            for provider in ["cursor", "cursor-nightly"] {
                let host = Object::new(ctx.clone()).expect("host");
                let instance_id = format!("{provider}:work");
                inject_cursor_logs(&ctx, &host, provider, ProbeDeadline::none(), cursor_transcript_logs_allowed(provider, &instance_id), PathBuf::new()).expect("inject host");
                let logs: Object = host.get("cursorLogs").expect("logs");
                let query: Function = logs.get("_queryRaw").expect("query");
                let raw: String = query.call(("{}",)).expect("query extra account");
                let actual: serde_json::Value = serde_json::from_str(&raw).expect("JSON");
                assert_eq!(actual, serde_json::json!({"status":"no_data", "data":{"daily":[]}}));
            }
        });
    }

    #[test]
    fn grok_logs_scope_preserves_base_and_unrelated_plugins() {
        assert!(grok_logs_allowed("grok", "grok"));
        assert!(!grok_logs_allowed("grok", "grok:work"));
        assert!(grok_logs_allowed("test", "test"));
        assert!(grok_logs_allowed("amp", "amp:work"));
    }

    #[test]
    fn grok_logs_extra_query_returns_no_data() {
        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        ctx.with(|ctx| {
            let host = Object::new(ctx.clone()).expect("host");
            inject_grok_logs(&ctx, &host, ProbeDeadline::none(), grok_logs_allowed("grok", "grok:work")).expect("inject no-data host");
            let logs: Object = host.get("grokLogs").expect("logs");
            let query: Function = logs.get("_queryRaw").expect("query");
            let raw: String = query.call(("{}",)).expect("query extra account");
            let actual: serde_json::Value = serde_json::from_str(&raw).expect("JSON");
            assert_eq!(actual, serde_json::json!({"status":"no_data", "data":{"daily":[]}}));
        });
    }

    #[test]
    fn grok_logs_query_daily_returns_status() {
        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        ctx.with(|ctx| {
            let app_data = std::env::temp_dir();
            inject_host_api(&ctx, "test", "test", None, &app_data, "0.0.0")
                .expect("inject host api");
            patch_grok_logs_wrapper(&ctx).expect("patch grok logs wrapper");
            let json: String = ctx
                .eval(r#"JSON.stringify(__openusage_ctx.host.grokLogs.queryDaily({}))"#)
                .expect("queryDaily");
            let v: serde_json::Value = serde_json::from_str(&json).expect("json");
            let status = v.get("status").and_then(|s| s.as_str()).unwrap_or("");
            assert!(status == "ok" || status == "no_data", "got {status}");
            assert!(v.get("data").and_then(|d| d.get("daily")).and_then(|d| d.as_array()).is_some());
        });
    }

    #[test]
    fn provider_specific_environment_variables_are_scoped() {
        for (plugin, name) in [
            ("openrouter", "OPENROUTER_API_KEY"),
            ("openrouter", "OPENROUTER_KEY"),
            ("copilot", "GH_CONFIG_DIR"),
            ("devin", "LOCALAPPDATA"),
            ("kimi", "KIMI_CODE_HOME"),
            ("amp", "AMP_API_KEY"),
            ("freebuff", "APPDATA"),
            ("freebuff", "CODEBUFF_API_KEY"),
            ("freebuff", "FREEBUFF_CONFIG_DIR"),
            ("freebuff", "NEXT_PUBLIC_CB_ENVIRONMENT"),
        ] {
            assert!(env_allowed_for_plugin(plugin, name));
            assert!(!env_allowed_for_plugin("unrelated", name));
        }
        assert!(!WHITELISTED_ENV_VARS.contains(&"AMP_API_KEY"));
        for other in ["openrouter", "copilot", "devin", "kimi", "freebuff", "claude", "amp:work"] {
            assert!(!env_allowed_for_plugin(other, "AMP_API_KEY"));
        }
    }

    #[test]
    fn env_api_respects_allowlist_in_host_and_js() {
        let claude_env_vars = [
            "CLAUDE_CONFIG_DIR",
            "CLAUDE_CODE_OAUTH_TOKEN",
            "USER_TYPE",
            "USE_STAGING_OAUTH",
            "USE_LOCAL_OAUTH",
            "CLAUDE_CODE_CUSTOM_OAUTH_URL",
            "CLAUDE_CODE_OAUTH_CLIENT_ID",
            "CLAUDE_LOCAL_OAUTH_API_BASE",
        ];

        for name in claude_env_vars {
            assert!(
                WHITELISTED_ENV_VARS.contains(&name),
                "{name} must be whitelisted for Claude auth compatibility"
            );
        }
        for name in [
            "OLLAMA_API_KEY",
            "OLLAMA_HOST",
            "OLLAMA_SESSION_COOKIE",
            "OLLAMA_COOKIE",
            "GEMINI_COOKIE",
        ] {
            assert!(
                WHITELISTED_ENV_VARS.contains(&name),
                "{name} must be whitelisted for Ollama/Gemini auth compatibility"
            );
        }

        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        ctx.with(|ctx| {
            let app_data = std::env::temp_dir();
            inject_host_api(&ctx, "test", "test", None, &app_data, "0.0.0")
                .expect("inject host api");
            let globals = ctx.globals();
            let probe_ctx: Object = globals.get("__openusage_ctx").expect("probe ctx");
            let host: Object = probe_ctx.get("host").expect("host");
            let env: Object = host.get("env").expect("env");
            let get: Function = env.get("get").expect("get");

            for name in WHITELISTED_ENV_VARS {
                let expected = resolve_env_value(name);
                let value: Option<String> =
                    get.call((name.to_string(),)).expect("get whitelisted var");
                assert_eq!(value, expected, "{name} should match host env resolver");

                let js_expr = format!(r#"__openusage_ctx.host.env.get("{}")"#, name);
                let js_value: Option<String> = ctx.eval(js_expr).expect("js get whitelisted var");
                assert_eq!(
                    js_value, expected,
                    "{name} should match host env resolver from JS"
                );
            }

            let blocked: Option<String> = get
                .call(("__OPENUSAGE_TEST_NOT_WHITELISTED__".to_string(),))
                .expect("get blocked var");
            assert!(
                blocked.is_none(),
                "non-whitelisted vars must not be exposed"
            );

            let js_blocked: Option<String> = ctx
                .eval(r#"__openusage_ctx.host.env.get("__OPENUSAGE_TEST_NOT_WHITELISTED__")"#)
                .expect("js get blocked var");
            assert!(
                js_blocked.is_none(),
                "non-whitelisted vars must not be exposed from JS"
            );
        });
    }

    #[test]
    fn env_api_prefers_process_env() {
        struct RestoreEnvVar {
            name: &'static str,
            old: Option<String>,
        }

        impl Drop for RestoreEnvVar {
            fn drop(&mut self) {
                if let Some(value) = self.old.take() {
                    // SAFETY: tests serialize env changes via this guard; value is restored on drop.
                    unsafe { std::env::set_var(self.name, value) };
                } else {
                    // SAFETY: tests serialize env changes via this guard; var is restored/removed on drop.
                    unsafe { std::env::remove_var(self.name) };
                }
            }
        }

        let name = "ZAI_API_KEY";
        let old = std::env::var(name).ok();
        let _restore = RestoreEnvVar { name, old };
        // SAFETY: this test restores the previous value in `Drop`.
        unsafe { std::env::set_var(name, "sk-process-env-test-1234567890") };

        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        ctx.with(|ctx| {
            let app_data = std::env::temp_dir();
            inject_host_api(&ctx, "test", "test", None, &app_data, "0.0.0")
                .expect("inject host api");
            let globals = ctx.globals();
            let probe_ctx: Object = globals.get("__openusage_ctx").expect("probe ctx");
            let host: Object = probe_ctx.get("host").expect("host");
            let env: Object = host.get("env").expect("env");
            let get: Function = env.get("get").expect("get");

            let value: Option<String> = get.call((name.to_string(),)).expect("get");
            assert_eq!(
                value.as_deref(),
                Some("sk-process-env-test-1234567890"),
                "process env should be preferred over shell lookup"
            );

            let js_value: Option<String> = ctx
                .eval(r#"__openusage_ctx.host.env.get("ZAI_API_KEY")"#)
                .expect("js get");
            assert_eq!(
                js_value.as_deref(),
                Some("sk-process-env-test-1234567890"),
                "process env should be preferred from JS"
            );
        });
    }

    #[test]
    fn env_api_exposes_fireworks_api_key() {
        struct RestoreEnvVar {
            name: &'static str,
            old: Option<String>,
        }

        impl Drop for RestoreEnvVar {
            fn drop(&mut self) {
                if let Some(value) = self.old.take() {
                    unsafe { std::env::set_var(self.name, value) };
                } else {
                    unsafe { std::env::remove_var(self.name) };
                }
            }
        }

        let name = "FIREWORKS_API_KEY";
        let old = std::env::var(name).ok();
        let _restore = RestoreEnvVar { name, old };
        unsafe { std::env::set_var(name, "fw-process-env-test-1234567890") };

        let rt = Runtime::new().expect("runtime");
        let ctx = Context::full(&rt).expect("context");
        ctx.with(|ctx| {
            let app_data = std::env::temp_dir();
            inject_host_api(&ctx, "fireworks", "fireworks", None, &app_data, "0.0.0")
                .expect("inject host api");
            let globals = ctx.globals();
            let probe_ctx: Object = globals.get("__openusage_ctx").expect("probe ctx");
            let host: Object = probe_ctx.get("host").expect("host");
            let env: Object = host.get("env").expect("env");
            let get: Function = env.get("get").expect("get");

            let value: Option<String> = get.call((name.to_string(),)).expect("get");
            assert_eq!(
                value.as_deref(),
                Some("fw-process-env-test-1234567890"),
                "fireworks env should be exposed to plugins"
            );

            let js_value: Option<String> = ctx
                .eval(r#"__openusage_ctx.host.env.get("FIREWORKS_API_KEY")"#)
                .expect("js get");
            assert_eq!(
                js_value.as_deref(),
                Some("fw-process-env-test-1234567890"),
                "fireworks env should be exposed from JS"
            );
        });
    }

    #[test]
    fn deferred_usage_buffer_caps_accumulated_payload_bytes() {
        let usage: DeferredUsage = Rc::new(RefCell::new(DeferredUsageBuffer::default()));
        let chunk = "x".repeat(1024 * 1024);
        let charge = chunk.len() + std::mem::size_of::<String>();
        let fits = MAX_DEFERRED_USAGE_BYTES / charge;
        for _ in 0..fits {
            usage.borrow_mut().push(chunk.clone()).expect("within limit");
        }
        let error = usage.borrow_mut().push(chunk).expect_err("over limit");
        assert!(error.contains("limit"), "{error}");
        assert_eq!(usage.borrow_mut().take().len(), fits);
        assert_eq!(usage.borrow().bytes, 0);
    }

    #[test]
    fn deferred_usage_buffer_charges_per_entry_overhead() {
        let mut buffer = DeferredUsageBuffer::default();
        let max_entries = MAX_DEFERRED_USAGE_BYTES / std::mem::size_of::<String>();
        for _ in 0..max_entries {
            buffer.push(String::new()).expect("within limit");
        }
        let error = buffer.push(String::new()).expect_err("over limit");
        assert!(error.contains("limit"), "{error}");
    }

    #[test]
    fn redact_value_shows_first_and_last_four() {
        assert_eq!(redact_value("sk-1234567890abcdef"), "sk-1...cdef");
        assert_eq!(redact_value("short"), "[REDACTED]");
        assert_eq!(redact_value("sk-😀😀😀😀abcdefgh"), "sk-😀...efgh");
    }

    #[test]
    fn redact_body_preview_redacts_a_secret_crossing_the_cut_boundary() {
        let body = format!(
            "{}sk-1234567890abcdefghijtail",
            "x".repeat(8192 - 6)
        );
        let preview = redact_body_preview(&body);
        assert!(preview.len() <= 8192);
        assert!(!preview.contains("1234567890"), "secret prefix leaked: {preview}");
    }

    #[test]
    fn redact_body_preview_omits_body_above_redaction_limit() {
        let mut body = String::from("{\"token\":\"eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ4In0.sig\",");
        body.push_str(&"x".repeat(20_000));
        body.push_str(",\"tail\":\"sk-1234567890abcdefghij\"}");
        let preview = redact_body_preview(&body);
        assert!(preview.len() <= 8192);
        assert!(!preview.contains("eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ4In0.sig"));
        assert_eq!(
            preview,
            format!("[body preview omitted: {} bytes]", body.len())
        );
    }

    #[test]
    fn redact_body_preview_never_exposes_an_oversized_unprefixed_json_token() {
        let body = format!(r#"{{"token":"{}"}}"#, "SyntheticValue".repeat(2_000));
        let preview = redact_body_preview(&body);
        assert!(
            !preview.contains("SyntheticValue"),
            "oversized sensitive body must not leak"
        );
    }

    #[test]
    fn redact_body_preview_hides_sensitive_json_with_escaped_quote() {
        let body = r#"{"token":"fixture\"SyntheticAfterTheEscapedQuote","status":"ok"}"#;
        let preview = redact_body_preview(body);
        assert!(!preview.contains("SyntheticAfterTheEscapedQuote"));
        assert!(preview.contains(r#""status":"ok""#));
    }

    #[test]
    fn redact_body_preview_masks_structured_value_before_cookie_patterns() {
        let body = r#"{"token":"SID=longsyntheticprefix\"abc SyntheticAfterQuote","status":"ok"}"#;
        let preview = redact_body_preview(body);
        assert!(!preview.contains("SyntheticAfterQuote"));
        assert!(!preview.contains("longsyntheticprefix"));
        assert!(preview.contains(r#""status":"ok""#));
        assert!(preview.contains(r#""token": "[REDACTED]""#));
    }

    #[test]
    fn redact_body_preview_fully_masks_known_credential_values() {
        let body = r#"{"password":"FIRSTSyntheticFixtureLAST","refreshToken":"ABCDsyntheticFixtureWXYZ","user_id":"user-fixtureabcdefghijklmnop","status":"ok"}"#;
        let preview = redact_body_preview(body);
        for fragment in ["FIRST", "LAST", "ABCD", "WXYZ", "SyntheticFixture", "syntheticFixture"] {
            assert!(!preview.contains(fragment));
        }
        assert!(preview.contains(r#""password": "[REDACTED]""#));
        assert!(preview.contains(r#""refreshToken": "[REDACTED]""#));
        assert!(preview.contains("user...mnop"));
        assert!(preview.contains(r#""status":"ok""#));

        let case_variant = redact_body_preview(r#"{"TOKEN":"FIRSTSyntheticFixtureLAST","Cookie":"ABCDsyntheticFixtureWXYZ"}"#);
        assert_eq!(case_variant, r#"{"TOKEN": "[REDACTED]","Cookie": "[REDACTED]"}"#);
    }

    #[test]
    fn redact_body_preview_hides_unterminated_sensitive_json_value() {
        for body in [
            r#"{"token":"UnprefixedSyntheticValueWithoutClosingQuote"#,
            r#"{"token":"UnprefixedSyntheticValueWithoutClosingQuote\"#,
        ] {
            let preview = redact_body_preview(body);
            assert!(!preview.contains("UnprefixedSyntheticValueWithoutClosingQuote"));
            assert!(preview.contains("[REDACTED]"));
        }
    }

    #[test]
    fn redact_body_preview_redacts_complete_body_at_input_limit() {
        let body = format!("{{\"token\":\"{}\",\"status\":\"ok\"}}", "A".repeat(12_262));
        assert_eq!(body.len(), 12_288);
        let preview = redact_body_preview(&body);
        assert!(!preview.contains(&"A".repeat(20)));
        assert!(preview.contains(r#""status":"ok""#));
    }

    #[test]
    fn redact_body_preview_preserves_utf8_boundary() {
        let body = format!("{}😀safe", "x".repeat(8190));
        let preview = redact_body_preview(&body);
        assert_eq!(preview.len(), 8190);
        assert_eq!(preview, "x".repeat(8190));
    }

    #[test]
    fn redact_body_preview_redacts_all_of_a_json_value_after_prefixed_key() {
        let body = r#"{"token":"sk-1234567890abcdefghij/SyntheticValueAfterKey","status":"ok"}"#;
        let preview = redact_body_preview(body);
        assert!(!preview.contains("SyntheticValueAfterKey"));
        assert!(preview.contains(r#""status":"ok""#));
    }

    #[test]
    fn redact_url_redacts_api_key_param() {
        let url = "https://api.example.com/v1?api_key=sk-1234567890abcdef&other=value";
        let redacted = redact_url(url);
        assert!(redacted.contains("api_key=sk-1...cdef"));
        assert!(redacted.contains("other=value"));
    }

    #[test]
    fn redact_url_redacts_user_query_param() {
        let url = "https://cursor.com/api/usage?user=user_abcdefghijklmnopqrstuvwxyz&limit=10";
        let redacted = redact_url(url);
        assert!(
            redacted.contains("user=user...wxyz"),
            "user query param should be redacted, got: {}",
            redacted
        );
        assert!(
            redacted.contains("limit=10"),
            "non-sensitive params should be preserved, got: {}",
            redacted
        );
    }

    #[test]
    fn redact_url_preserves_non_sensitive_params() {
        let url = "https://api.example.com/v1?limit=10&offset=20";
        assert_eq!(redact_url(url), url);
    }

    #[test]
    fn redact_url_redacts_profile_arn_query_param() {
        let url = "https://q.us-east-1.amazonaws.com/getUsageLimits?profileArn=arn:aws:codewhisperer:us-east-1:000000000000:profile/FIXTURE12345&origin=AI_EDITOR";
        let redacted = redact_url(url);
        assert!(
            !redacted.contains("000000000000"),
            "profileArn should be redacted, got: {}",
            redacted
        );
        assert!(
            redacted.contains("origin=AI_EDITOR"),
            "non-sensitive params should remain visible, got: {}",
            redacted
        );
    }

    #[test]
    fn redact_url_redacts_account_id_path_segment() {
        let url =
            "https://api.fireworks.ai/v1/accounts/acct_1234567890abcdef/quotas?pageSize=200";
        let redacted = redact_url(url);
        assert!(
            !redacted.contains("acct_1234567890abcdef"),
            "account path segment should be redacted, got: {}",
            redacted
        );
        assert!(
            redacted.contains("/quotas?pageSize=200"),
            "non-sensitive path/query parts should remain visible, got: {}",
            redacted
        );
    }

    #[test]
    fn redact_body_redacts_jwt() {
        let body = r#"{"token": "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJmaXh0dXJlIn0.fixture_signature_not_valid"}"#;
        let redacted = redact_body(body);
        // JWT gets redacted to first4...last4 format
        assert!(
            !redacted.contains("eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"),
            "full JWT should be redacted, got: {}",
            redacted
        );

        let jwe_body = r#"{"cookie": "eyJhbGciOiJkaXIiLCJlbmMiOiJBMjU2R0NNIn0..bbbbbbbbbbbbbbbbbbbb.cccccccccccccccccccc.dddddddddddddddddddd"}"#;
        let redacted_jwe = redact_body(jwe_body);
        assert!(
            !redacted_jwe.contains("bbbbbbbbbbbbbbbbbbbb"),
            "5-segment JWE should be redacted, got: {}",
            redacted_jwe
        );
    }

    #[test]
    fn redact_body_redacts_api_keys() {
        let body = r#"{"key": "sk-1234567890abcdefghij"}"#;
        let redacted = redact_body(body);
        assert!(redacted.contains("sk-1...ghij"));
    }

    #[test]
    fn redact_body_redacts_email_in_html() {
        let body = r#"<html><body><p>person@example.com</p></body></html>"#;
        let redacted = redact_body(body);
        assert!(
            !redacted.contains("person@example.com"),
            "email should be redacted from HTML body, got: {}",
            redacted
        );
        assert!(redacted.contains("pers....com"));
    }

    #[test]
    fn redact_body_redacts_devin_session_token() {
        let body = r#"metadata apiKey=devin-session-token$abcdefghijklmnopqrstuvwxyz123456"#;
        let redacted = redact_body(body);
        assert!(
            !redacted.contains("devin-session-token$abcdefghijklmnopqrstuvwxyz123456"),
            "Devin session token should be redacted, got: {}",
            redacted
        );
        assert!(
            redacted.contains("devi...3456"),
            "Devin session token should use first4...last4 redaction, got: {}",
            redacted
        );
    }

    #[test]
    fn redact_body_redacts_json_password_field() {
        let body = r#"{"password": "supersecretpassword123"}"#;
        let redacted = redact_body(body);
        assert!(
            !redacted.contains("supersecretpassword123"),
            "password should be redacted, got: {}",
            redacted
        );
    }

    #[test]
    fn redact_body_redacts_jetbrains_junie_username_and_tokens() {
        let body = r#"{"username":"pmarti9","rpc_token":"secret_rpc_token_12345","simpleToken":"junie_token_abcdef123456","balanceLeft":600000.0}"#;
        let redacted = redact_body(body);
        assert!(
            !redacted.contains("pmarti9"),
            "username should be redacted, got: {}",
            redacted
        );
        assert!(
            !redacted.contains("secret_rpc_token_12345"),
            "rpc_token should be redacted, got: {}",
            redacted
        );
        assert!(
            !redacted.contains("junie_token_abcdef123456"),
            "simpleToken should be redacted, got: {}",
            redacted
        );
    }

    #[test]
    fn redact_body_redacts_user_id_and_email() {
        let body = r#"{"user_id": "user-fixtureabcdefghijklmnop", "email": "qa1@example.com"}"#;
        let redacted = redact_body(body);
        assert!(
            !redacted.contains("user-fixtureabcdefghijklmnop"),
            "user_id should be redacted, got: {}",
            redacted
        );
        assert!(
            !redacted.contains("qa1@example.com"),
            "email should be redacted, got: {}",
            redacted
        );
        // Should show first4...last4
        assert!(
            redacted.contains("user...mnop"),
            "user_id should show first4...last4, got: {}",
            redacted
        );
        assert!(
            redacted.contains("qa1@....com"),
            "email should show first4...last4, got: {}",
            redacted
        );
    }

    #[test]
    fn redact_body_redacts_profile_arn_fields() {
        let body = r#"{"profileArn":"arn:aws:codewhisperer:us-east-1:000000000000:profile/FIXTURE12345","profile_arn":"arn:aws:codewhisperer:us-east-1:000000000000:profile/FIXTURE12345"}"#;
        let redacted = redact_body(body);
        assert!(
            !redacted.contains("000000000000"),
            "profile arn should be redacted, got: {}",
            redacted
        );
        assert!(
            redacted.contains("arn:...2345"),
            "profile arn should use first4...last4 redaction, got: {}",
            redacted
        );
    }

    #[test]
    fn redact_body_redacts_camel_case_user_and_account_ids() {
        let body = r#"{"userId": "user_abcdefghijklmnopqrstuvwxyz", "accountId": "acct_1234567890abcdef"}"#;
        let redacted = redact_body(body);
        assert!(
            !redacted.contains("user_abcdefghijklmnopqrstuvwxyz"),
            "userId should be redacted, got: {}",
            redacted
        );
        assert!(
            !redacted.contains("acct_1234567890abcdef"),
            "accountId should be redacted, got: {}",
            redacted
        );
        assert!(
            redacted.contains("user...wxyz"),
            "userId should show first4...last4, got: {}",
            redacted
        );
        assert!(
            redacted.contains("acct...cdef"),
            "accountId should show first4...last4, got: {}",
            redacted
        );
    }

    #[test]
    fn redact_body_redacts_devin_org_and_account_display_name() {
        let body = r#"{"orgId":"org-0123456789abcdef0123456789abcdef","accountDisplayName":"qa1@example.com","devinInfo":{"org_id":"org-abcdef1234567890","account_display_name":"team@example.com"}}"#;
        let redacted = redact_body(body);
        assert!(
            !redacted.contains("org-0123456789abcdef0123456789abcdef"),
            "orgId should be redacted, got: {}",
            redacted
        );
        assert!(
            !redacted.contains("qa1@example.com"),
            "accountDisplayName should be redacted, got: {}",
            redacted
        );
        assert!(
            !redacted.contains("org-abcdef1234567890"),
            "org_id should be redacted, got: {}",
            redacted
        );
        assert!(
            !redacted.contains("team@example.com"),
            "account_display_name should be redacted, got: {}",
            redacted
        );
        assert!(
            redacted.contains("org-...cdef"),
            "orgId should show first4...last4, got: {}",
            redacted
        );
        assert!(
            redacted.contains("qa1@....com"),
            "accountDisplayName should show first4...last4, got: {}",
            redacted
        );
    }

    #[test]
    fn redact_body_redacts_team_id_payment_id_and_paths() {
        let body = r#"{"teamId":"00000000-0000-4000-8000-000000000001","paymentId":"cus_fixture12345678","binaryPath":"/opt/homebrew/bin/bunx","homePath":"/Users/fixture-user/.claude"}"#;
        let redacted = redact_body(body);
        assert!(
            !redacted.contains("00000000-0000-4000-8000-000000000001"),
            "teamId should be redacted, got: {}",
            redacted
        );
        assert!(
            !redacted.contains("cus_fixture12345678"),
            "paymentId should be redacted, got: {}",
            redacted
        );
        assert!(
            !redacted.contains("/opt/homebrew/bin/bunx"),
            "path should be redacted, got: {}",
            redacted
        );
        assert!(
            !redacted.contains("/Users/fixture-user/.claude"),
            "path should be redacted, got: {}",
            redacted
        );
        assert!(
            redacted.contains("[PATH]"),
            "expected path marker, got: {}",
            redacted
        );
    }

    #[test]
    fn redact_log_message_redacts_jwt_and_api_key() {
        let msg = "token=eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJmaXh0dXJlIn0.fixture_signature_not_valid key=sk-1234567890abcdef";
        let redacted = redact_log_message(msg);
        assert!(
            !redacted.contains("eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"),
            "JWT should be redacted"
        );
        assert!(
            !redacted.contains("sk-1234567890abcdef"),
            "API key should be redacted"
        );
    }

    #[test]
    fn redact_log_message_redacts_email() {
        let msg = "settings page contained person@example.com";
        let redacted = redact_log_message(msg);
        assert!(
            !redacted.contains("person@example.com"),
            "email should be redacted"
        );
        assert!(redacted.contains("pers....com"));
    }

    #[test]
    fn redact_log_message_redacts_windows_paths() {
        let msg = r"read failed C:\Users\alice\.codex\auth.json and D:/work/secret/notes.txt unc=\\server\share\file";
        let redacted = redact_log_message(msg);
        assert!(
            !redacted.contains("alice"),
            "windows user dir should be redacted, got: {}",
            redacted
        );
        assert!(
            !redacted.contains(r"C:\Users"),
            "drive path should be redacted, got: {}",
            redacted
        );
        assert!(
            !redacted.contains("D:/work"),
            "forward-slash drive path should be redacted, got: {}",
            redacted
        );
        assert!(redacted.contains("[PATH]"), "expected path marker, got: {}", redacted);
    }

    #[test]
    fn redact_paths_keeps_urls_and_covers_profile_names_with_spaces() {
        let url = "GET https://api.example.com/v1/usage failed";
        assert_eq!(redact_absolute_paths(url), url);
        for path in [
            r"open C:\Users\Jane Doe\.codex\auth.json failed",
            r"open C:\\Users\\Jane Doe\\.codex\\auth.json failed",
            "open c:/users/Jane Doe/.codex/auth.json failed",
        ] {
            assert_eq!(redact_absolute_paths(path), "open [PATH] failed", "{path}");
        }
    }

    #[test]
    fn redact_body_redacts_windows_paths() {
        let body = r#"{"error":"open C:\Users\bob\.claude\config.json failed"}"#;
        let redacted = redact_body(body);
        assert!(
            !redacted.contains("bob"),
            "windows user dir should be redacted, got: {}",
            redacted
        );
        assert!(redacted.contains("[PATH]"), "expected path marker, got: {}", redacted);
    }

    #[test]
    fn redact_log_message_redacts_devin_session_token() {
        let msg = "auth=devin-session-token$abcdefghijklmnopqrstuvwxyz123456";
        let redacted = redact_log_message(msg);
        assert!(
            !redacted.contains("devin-session-token$abcdefghijklmnopqrstuvwxyz123456"),
            "Devin session token should be redacted, got: {}",
            redacted
        );
        assert!(
            redacted.contains("devi...3456"),
            "Devin session token should use first4...last4 redaction, got: {}",
            redacted
        );
    }

    #[test]
    fn redact_log_message_redacts_account_and_paths() {
        let msg = "keychain read: service=Claude Code-credentials, account=fixture-user path=/opt/homebrew/bin/bunx home=/Users/fixture-user/.claude";
        let redacted = redact_log_message(msg);
        assert!(
            !redacted.contains("account=fixture-user"),
            "account should be redacted, got: {}",
            redacted
        );
        assert!(
            !redacted.contains("/opt/homebrew/bin/bunx"),
            "path should be redacted, got: {}",
            redacted
        );
        assert!(
            !redacted.contains("/Users/fixture-user/.claude"),
            "path should be redacted, got: {}",
            redacted
        );
        assert!(
            redacted.contains("account=[REDACTED]"),
            "expected redacted account, got: {}",
            redacted
        );
        assert!(
            redacted.contains("[PATH]"),
            "expected redacted path, got: {}",
            redacted
        );
    }

    #[test]
    fn redact_body_redacts_login_and_analytics_tracking_id() {
        let body =
            r#"{"login":"fixture-user","analytics_tracking_id":"0123456789abcdef0123456789abcdef"}"#;
        let redacted = redact_body(body);
        assert!(
            !redacted.contains("fixture-user"),
            "login should be redacted, got: {}",
            redacted
        );
        assert!(
            !redacted.contains("0123456789abcdef0123456789abcdef"),
            "analytics_tracking_id should be redacted, got: {}",
            redacted
        );
        // login is short (<=12 chars) so becomes [REDACTED]; analytics_tracking_id is long so first4...last4
        assert!(
            redacted.contains("[REDACTED]"),
            "login should be redacted, got: {}",
            redacted
        );
        assert!(
            redacted.contains("0123...cdef"),
            "analytics_tracking_id should show first4...last4, got: {}",
            redacted
        );
    }

    #[test]
    fn redact_body_redacts_name_field() {
        let body =
            r#"{"userStatus":{"name":"Fixture Bob","email":"qa1@example.com","planStatus":{}}}"#;
        let redacted = redact_body(body);
        assert!(
            !redacted.contains("Fixture Bob"),
            "name should be redacted, got: {}",
            redacted
        );
        assert!(
            !redacted.contains("qa1@example.com"),
            "email should be redacted, got: {}",
            redacted
        );
        // "Fixture Bob" is 11 chars (<=12) so becomes [REDACTED]
        assert!(
            redacted.contains("\"name\": \"[REDACTED]\""),
            "name should show [REDACTED], got: {}",
            redacted
        );
    }

    #[test]
    fn redact_body_redacts_google_session_cookies() {
        let body = r#"{"Cookie":"SID=g.a000sidvaluehere; SAPISID=sapsidvaluehere; __Secure-1PSID=psidvaluehereok"}"#;
        let redacted = redact_body(body);
        assert!(
            !redacted.contains("g.a000sidvaluehere"),
            "SID value should be redacted, got: {redacted}"
        );
        assert!(
            !redacted.contains("sapsidvaluehere"),
            "SAPISID value should be redacted, got: {redacted}"
        );
        assert!(
            !redacted.contains("psidvaluehereok"),
            "__Secure-1PSID value should be redacted, got: {redacted}"
        );
    }

    #[test]
    fn redact_log_message_redacts_google_cookie_pairs() {
        let msg = "Cookie: SID=g.a000sidvaluehere; SAPISID=sapsidvaluehere";
        let redacted = redact_log_message(msg);
        assert!(
            !redacted.contains("g.a000sidvaluehere"),
            "SID should be redacted, got: {redacted}"
        );
        assert!(
            !redacted.contains("sapsidvaluehere"),
            "SAPISID should be redacted, got: {redacted}"
        );
    }

    #[test]
    fn redact_body_redacts_claude_profile_uuids() {
        let body = r#"{"account":{"uuid":"acct-1234567890abcdef"},"organization":{"uuid":"org-abcdef1234567890","organization_type":"claude_max"}}"#;
        let redacted = redact_body(body);
        assert!(
            !redacted.contains("acct-1234567890abcdef"),
            "account uuid should be redacted, got: {redacted}"
        );
        assert!(
            !redacted.contains("org-abcdef1234567890"),
            "organization uuid should be redacted, got: {redacted}"
        );
        assert!(
            redacted.contains("claude_max"),
            "organization_type should stay visible, got: {redacted}"
        );
    }

}
