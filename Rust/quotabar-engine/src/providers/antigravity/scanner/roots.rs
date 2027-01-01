//! Every local directory where an Antigravity client keeps conversation databases (Swift
//! `AntigravityConversationRoots`). Discovery only lists directories on the user's disk: it opens no
//! database, reads no credential, and never contacts a provider.
//!
//! - `~/.gemini/antigravity*/conversations`: app, IDE, CLI, and compatible clients.
//! - `~/.config/antigravity/conversations`: the XDG location some clients use.
//! - `~/.t3/userdata/providers/antigravity/<instance>/antigravity-acp/conversations`: T3 Code runs
//!   Antigravity through its ACP adapter with a private home per instance, so its usage never appears
//!   under `~/.gemini`.
//! - The same folders inside each extra account's home (see `super::super::accounts`).

use super::super::accounts;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};

pub const T3_PROFILES_ROOT_SUBPATH: &str = ".t3/userdata/providers/antigravity";
pub const XDG_CONVERSATIONS_SUBPATH: &str = ".config/antigravity/conversations";

/// Sorted, deduplicated conversation directories plus per-root listing failures. A failure keeps the
/// other roots readable: one broken client profile must not freeze the whole Antigravity scan.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ConversationRoots {
    pub directories: Vec<PathBuf>,
    pub acp_directories: BTreeSet<PathBuf>,
    pub failures: BTreeMap<PathBuf, String>,
}

impl ConversationRoots {
    /// Every root on this computer: the user's own home plus each registered account's home.
    pub fn discover(home: &Path) -> Self {
        let mut roots = Self::discover_in(home);
        let accounts = match accounts::load(home) {
            Ok(accounts) => accounts,
            Err(error) => {
                roots
                    .failures
                    .insert(home.join(accounts::REGISTRY_SUBPATH), error);
                return roots;
            }
        };
        if accounts.is_empty() {
            return roots;
        }
        let mut directories: BTreeSet<_> = roots.directories.drain(..).collect();
        for account in accounts {
            let extra = Self::discover_in(&account.home);
            directories.extend(extra.directories);
            roots.acp_directories.extend(extra.acp_directories);
            roots.failures.extend(extra.failures);
        }
        roots.directories = directories.into_iter().collect();
        roots
    }

    /// The roots inside one home folder only.
    pub fn discover_in(home: &Path) -> Self {
        let mut directories = BTreeSet::new();
        let mut acp_directories = BTreeSet::new();
        let mut failures = BTreeMap::new();

        // The native client roots. A missing ~/.gemini is the normal first-run case; a root whose
        // `conversations` folder does not exist yet is a client that has not recorded anything.
        let gemini = home.join(".gemini");
        match fs::read_dir(&gemini) {
            Ok(entries) => {
                let mut names: Vec<_> = entries
                    .flatten()
                    .map(|entry| entry.file_name())
                    .filter(|name| name.to_string_lossy().starts_with("antigravity"))
                    .collect();
                names.sort();
                for name in names {
                    let conversations = gemini.join(name).join("conversations");
                    match fs::metadata(&conversations) {
                        Ok(metadata) if metadata.is_dir() => {
                            directories.insert(conversations);
                        }
                        Ok(_) => {}
                        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                        Err(error) => {
                            failures.insert(conversations, error.to_string());
                        }
                    }
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => {
                failures.insert(gemini, error.to_string());
            }
        }

        let xdg = home.join(XDG_CONVERSATIONS_SUBPATH);
        if is_directory(&xdg) {
            directories.insert(xdg);
        }

        // T3 Code's private instance stores. Canonicalizing collapses a symlinked profile onto its
        // target so the same conversation store is not read twice under two instance names.
        let t3_root = home.join(T3_PROFILES_ROOT_SUBPATH);
        if t3_root.exists() {
            match fs::read_dir(&t3_root) {
                Ok(entries) => {
                    let mut names: Vec<_> =
                        entries.flatten().map(|entry| entry.file_name()).collect();
                    names.sort();
                    for name in names {
                        let conversations = t3_root
                            .join(name)
                            .join("antigravity-acp")
                            .join("conversations");
                        if !is_directory(&conversations) {
                            continue;
                        }
                        let conversations =
                            fs::canonicalize(&conversations).unwrap_or(conversations);
                        acp_directories.insert(conversations.clone());
                        directories.insert(conversations);
                    }
                }
                Err(error) => {
                    failures.insert(t3_root, error.to_string());
                }
            }
        }

        ConversationRoots {
            directories: directories.into_iter().collect(),
            acp_directories,
            failures,
        }
    }
}

fn is_directory(path: &Path) -> bool {
    fs::metadata(path).is_ok_and(|metadata| metadata.is_dir())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    fn make_dir(path: &Path) {
        fs::create_dir_all(path).unwrap();
    }

    #[test]
    fn discovers_every_root_kind() {
        let home = TempDir::new().unwrap();
        let native = home.path().join(".gemini/antigravity-ide/conversations");
        let xdg = home.path().join(XDG_CONVERSATIONS_SUBPATH);
        let t3 = home
            .path()
            .join(T3_PROFILES_ROOT_SUBPATH)
            .join("instance-a/antigravity-acp/conversations");
        make_dir(&native);
        make_dir(&xdg);
        make_dir(&t3);

        let roots = ConversationRoots::discover(home.path());
        assert!(roots.failures.is_empty());
        // T3 roots are canonicalized (macOS `/var` resolves to `/private/var`), so compare canonical
        // paths as a set rather than relying on which spelling sorts first.
        let actual: BTreeSet<_> = roots
            .directories
            .iter()
            .map(|path| fs::canonicalize(path).unwrap())
            .collect();
        assert_eq!(
            actual,
            BTreeSet::from([
                fs::canonicalize(&native).unwrap(),
                fs::canonicalize(&xdg).unwrap(),
                fs::canonicalize(&t3).unwrap()
            ])
        );
    }

    #[test]
    fn gemini_sibling_names_are_all_discovered() {
        let home = TempDir::new().unwrap();
        let app = home.path().join(".gemini/antigravity/conversations");
        let cli = home.path().join(".gemini/antigravity-cli/conversations");
        let unrelated = home.path().join(".gemini/other-app/conversations");
        make_dir(&app);
        make_dir(&cli);
        make_dir(&unrelated);

        let roots = ConversationRoots::discover(home.path());
        assert_eq!(roots.directories, vec![app, cli]);
    }

    #[test]
    fn symlinked_t3_instances_collapse_to_one_store() {
        let home = TempDir::new().unwrap();
        let real = home
            .path()
            .join(T3_PROFILES_ROOT_SUBPATH)
            .join("real/antigravity-acp/conversations");
        let alias_root = home
            .path()
            .join(T3_PROFILES_ROOT_SUBPATH)
            .join("alias/antigravity-acp");
        make_dir(&real);
        make_dir(&alias_root);
        #[cfg(unix)]
        std::os::unix::fs::symlink(&real, alias_root.join("conversations")).unwrap();

        let roots = ConversationRoots::discover(home.path());
        assert_eq!(roots.directories.len(), 1);
        assert_eq!(roots.directories[0], fs::canonicalize(&real).unwrap());
    }

    #[test]
    fn no_roots_is_empty_without_failures() {
        let home = TempDir::new().unwrap();
        let roots = ConversationRoots::discover(home.path());
        assert!(roots.directories.is_empty());
        assert!(roots.failures.is_empty());
    }
}
