//! Path overrides saved through Windows Settings after the app was launched.
//! Explicit process values take precedence, as for command-line invocations.

use std::ffi::c_void;
use windows_sys::Win32::Foundation::{ERROR_MORE_DATA, ERROR_SUCCESS};
use windows_sys::Win32::System::Registry::{
    RegGetValueW, HKEY, HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, RRF_RT_REG_SZ,
};

/// Only directory and database settings used by the provider readers are eligible.
pub fn persisted_path(name: &str) -> Option<String> {
    if !matches!(
        name,
        "OPENCODE_DB"
            | "OPENCODE_DATA_DIR"
            | "XDG_DATA_HOME"
            | "QUOTABAR_OPENCODE_HISTORY_DIRS"
            | "AMP_DATA_DIR"
            | "CLAUDE_CONFIG_DIR"
            | "CODEX_HOME"
            | "GH_CONFIG_DIR"
            | "HERMES_HOME"
            | "KIMI_CODE_HOME"
    ) {
        return None;
    }
    read_registry_string(HKEY_CURRENT_USER, "Environment", name).or_else(|| {
        read_registry_string(
            HKEY_LOCAL_MACHINE,
            r"SYSTEM\CurrentControlSet\Control\Session Manager\Environment",
            name,
        )
    })
}

fn wide(value: &str) -> Vec<u16> {
    value.encode_utf16().chain(Some(0)).collect()
}

fn read_registry_string(root: HKEY, subkey: &str, name: &str) -> Option<String> {
    let subkey_w = wide(subkey);
    let name_w = wide(name);
    // `RRF_RT_REG_SZ` without `RRF_NOEXPAND` reads both `REG_SZ` and auto-expanded `REG_EXPAND_SZ`.
    let mut byte_len: u32 = 0;
    // SAFETY: Both strings have a terminating NUL. The size query writes only byte_len.
    let status = unsafe {
        RegGetValueW(
            root,
            subkey_w.as_ptr(),
            name_w.as_ptr(),
            RRF_RT_REG_SZ,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            &mut byte_len,
        )
    };
    if status != ERROR_SUCCESS || byte_len == 0 {
        return None;
    }

    for _ in 0..2 {
        // A Windows environment value is at most 32,767 UTF-16 units.
        if byte_len > 65536 {
            return None;
        }
        let word_len = (byte_len as usize).div_ceil(2) + 1;
        let mut buf = vec![0u16; word_len];
        let mut actual_bytes = (buf.len() * 2) as u32;
        // SAFETY: actual_bytes is the capacity in bytes of the live, aligned u16 buffer.
        let status = unsafe {
            RegGetValueW(
                root,
                subkey_w.as_ptr(),
                name_w.as_ptr(),
                RRF_RT_REG_SZ,
                std::ptr::null_mut(),
                buf.as_mut_ptr() as *mut c_void,
                &mut actual_bytes,
            )
        };
        if status == ERROR_MORE_DATA {
            byte_len = actual_bytes;
            continue;
        }
        if status != ERROR_SUCCESS {
            return None;
        }
        let nul_pos = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
        let text = String::from_utf16(&buf[..nul_pos]).ok()?;
        let trimmed = text.trim();
        return (!trimmed.is_empty()).then(|| trimmed.to_string());
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn registry_reader_handles_windows_strings_and_missing_values() {
        let windows = r"SOFTWARE\Microsoft\Windows NT\CurrentVersion";
        let root = read_registry_string(HKEY_LOCAL_MACHINE, windows, "SystemRoot").unwrap();
        assert!(std::path::Path::new(&root).is_absolute());
        assert!(read_registry_string(HKEY_LOCAL_MACHINE, windows, "QuotaBarMissingPath").is_none());
    }

    #[test]
    fn ignores_non_path_settings() {
        assert_eq!(persisted_path("TEMP"), None);
        assert_eq!(persisted_path("AMP_API_KEY"), None);
    }
}
