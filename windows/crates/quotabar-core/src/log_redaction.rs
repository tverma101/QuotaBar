//! Filesystem path redaction shared by provider logging and support reports.
use regex_lite::Regex;
use std::sync::OnceLock;

/// Replace absolute filesystem paths (Unix, Windows drive, UNC, WSL) with [PATH]. The word boundary
/// keeps `https://` intact, and the profile folder may contain spaces (`C:\Users\Jane Doe\...`).
pub fn redact_absolute_paths(text: &str) -> String {
    static PATH_RE: OnceLock<Regex> = OnceLock::new();
    let path_re = PATH_RE.get_or_init(|| Regex::new(
        r#"(/(?:Users|home)/[^/"'<>|:*?\r\n]+/[^\s"')]*|/(?:Users|home|opt|private|var|tmp|Applications|mnt)/[^\s"')]+|\b[A-Za-z]:[\\/]+(?:(?i:users)[\\/]+[^\\/"'<>|:*?\r\n]+[\\/]+)?[^\s"')]*|\\\\[^\s"')]+)"#,
    ).expect("valid absolute path regex"));
    path_re
        .replace_all(
            &quotabar_engine::redact::redact_quoted_absolute_paths(text),
            "[PATH]",
        )
        .into_owned()
}

#[cfg(test)]
mod tests {
    use super::redact_absolute_paths;

    #[test]
    fn masks_profile_names_with_spaces_and_preserves_surrounding_diagnostics() {
        for path in [
            r"C:\Users\Fixture User\.quotabar\config.json",
            r"C:\\Users\\Fixture User\\.quotabar\\config.json",
            "c:/users/Fixture User/.quotabar/config.json",
            "/home/Fixture User/.config/example",
            "/Users/Fixture User/.config/example",
        ] {
            assert_eq!(
                redact_absolute_paths(&format!("open {path} failed")),
                "open [PATH] failed"
            );
        }
    }

    #[test]
    fn preserves_ordinary_https_urls_and_masks_drive_and_unc_paths() {
        let url = "GET https://example.test/v1/usage failed";
        assert_eq!(redact_absolute_paths(url), url);
        assert_eq!(
            redact_absolute_paths(r"open D:/work/test.log and \\server\share\file failed"),
            "open [PATH] and [PATH] failed"
        );
    }

    #[test]
    fn masks_quoted_profile_roots_without_leaking_the_last_name() {
        for path in [
            r"C:\Users\Fixture User",
            r"C:\\Users\\Fixture User",
            "c:/users/Fixture User",
            "/home/Fixture User",
            "/Users/Fixture User",
            "/Users/Fixture O'Neil/My Documents/state.db",
        ] {
            assert_eq!(
                redact_absolute_paths(&format!("open \"{path}\" failed")),
                "open \"[PATH]\" failed"
            );
        }
        assert_eq!(
            redact_absolute_paths("open '/Users/Fixture User' failed"),
            "open '[PATH]' failed"
        );
    }
}
