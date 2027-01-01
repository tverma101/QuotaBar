//! Extra Antigravity accounts the user registered with `quotabar provider account add antigravity`.
//!
//! An account is a name plus a folder. The user signs in to the official `agy` with that folder as
//! its home, and QuotaBar runs the same read-only `agy usage --json` there. This file never holds a
//! login, and nothing here opens, copies, or checks for one. The list lives in `~/.quotabar` so app
//! updates and reinstalls keep it.

use serde::Deserialize;
use std::io::Read;
use std::path::{Path, PathBuf};

pub const REGISTRY_SUBPATH: &str = ".quotabar/antigravity-accounts.json";
/// Shown for the account in the user's normal home folder, so no extra account can take it.
pub const MAIN_ACCOUNT_NAME: &str = "Main";
pub const MAX_EXTRA_ACCOUNTS: usize = 8;
const MAX_REGISTRY_BYTES: u64 = 65_536;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ExtraAccount {
    pub name: String,
    pub home: PathBuf,
}

#[derive(Deserialize)]
struct Registry {
    version: u32,
    accounts: Vec<Entry>,
}

#[derive(Deserialize)]
struct Entry {
    name: String,
    home: String,
}

/// The registered accounts in the order they were added. A missing file is the normal case.
pub fn load(home: &Path) -> Result<Vec<ExtraAccount>, String> {
    let file = match std::fs::File::open(home.join(REGISTRY_SUBPATH)) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error.to_string()),
    };
    let mut bytes = Vec::new();
    file.take(MAX_REGISTRY_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(|error| error.to_string())?;
    if bytes.len() as u64 > MAX_REGISTRY_BYTES {
        return Err("the file is larger than 64 KB".into());
    }
    parse(&bytes, home)
}

fn parse(bytes: &[u8], user_home: &Path) -> Result<Vec<ExtraAccount>, String> {
    let registry: Registry = serde_json::from_slice(bytes).map_err(|error| error.to_string())?;
    if registry.version != 1 {
        return Err(format!("version {} is not supported", registry.version));
    }
    if registry.accounts.len() > MAX_EXTRA_ACCOUNTS {
        return Err(format!("more than {MAX_EXTRA_ACCOUNTS} accounts"));
    }
    let mut accounts: Vec<ExtraAccount> = Vec::new();
    for entry in registry.accounts {
        let name = entry.name.trim().to_string();
        let home = PathBuf::from(entry.home);
        if name.is_empty() || !home.is_absolute() {
            return Err("an account needs a name and a full folder path".into());
        }
        // Two names for one folder would show the same account twice.
        if home == user_home || accounts.iter().any(|known| known.home == home) {
            return Err("two accounts use the same folder".into());
        }
        accounts.push(ExtraAccount { name, home });
    }
    Ok(accounts)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parsed(json: &str) -> Result<Vec<ExtraAccount>, String> {
        parse(json.as_bytes(), Path::new("/Users/example"))
    }

    #[test]
    fn a_missing_file_means_no_extra_accounts() {
        let home = tempfile::tempdir().unwrap();
        assert_eq!(load(home.path()), Ok(Vec::new()));
    }

    #[cfg(unix)]
    #[test]
    fn keeps_the_registered_order() {
        let accounts = parsed(
            r#"{"version":1,"accounts":[{"name":"Work","home":"/w"},{"name":"Lab","home":"/l"}]}"#,
        )
        .unwrap();
        let names: Vec<_> = accounts
            .iter()
            .map(|account| account.name.as_str())
            .collect();
        assert_eq!(names, ["Work", "Lab"]);
    }

    #[test]
    fn rejects_lists_that_could_mislabel_an_account() {
        for json in [
            "not json",
            r#"{"version":2,"accounts":[]}"#,
            r#"{"version":1,"accounts":[{"name":" ","home":"/w"}]}"#,
            r#"{"version":1,"accounts":[{"name":"Work","home":"relative"}]}"#,
            r#"{"version":1,"accounts":[{"name":"Work","home":"/Users/example"}]}"#,
            r#"{"version":1,"accounts":[{"name":"A","home":"/w"},{"name":"B","home":"/w"}]}"#,
        ] {
            assert!(parsed(json).is_err(), "{json}");
        }
    }
}
