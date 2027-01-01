//! Limits for every Antigravity account: the user's normal `agy` sign-in, plus each registered one.

use super::accounts::{self, ExtraAccount};
use super::cli_usage::{self, AccountReading, Activity, CliUsage};
use super::scanner::AntigravityScanner;
use crate::context::RefreshContext;
use crate::host;
use crate::model::{MetricLine, ProviderAccountQuota};
use crate::qlog;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const ACCOUNTS_UNREADABLE_WARNING: &str =
    "The Antigravity account list could not be read, so only the main account is shown.";
const MISSING_CLI_WARNING: &str =
    "Install the Antigravity CLI (agy) to see limits for your accounts.";
const NO_READING_YET: &str = "Limits could not be read. QuotaBar will try again.";
/// Accounts are read one at a time, because every running `agy` needs about 110 MB. No launch starts
/// after this long, which keeps an unreachable Google inside the host's 120-second refresh limit.
const LAUNCH_BUDGET: Duration = Duration::from_secs(75);

pub enum AgyCli {
    Installed,
    #[cfg(test)]
    Off,
    #[cfg(test)]
    At(PathBuf),
}

impl AgyCli {
    pub fn locate(&self) -> Option<PathBuf> {
        match self {
            AgyCli::Installed => cli_usage::locate(),
            #[cfg(test)]
            AgyCli::Off => None,
            #[cfg(test)]
            AgyCli::At(path) => Some(path.clone()),
        }
    }
}

pub struct AccountLimits {
    /// The main account's meters, used by the menu bar and every single-account surface.
    pub lines: Vec<MetricLine>,
    pub keeps_prior: bool,
    pub warning: Option<String>,
    /// Empty unless the user registered extra accounts.
    pub accounts: Vec<ProviderAccountQuota>,
}

/// Without `agy` the card quietly shows local history, unless the user set up accounts to read.
pub fn missing_cli_warning(user_home: &Path) -> Option<String> {
    let registered = accounts::load(user_home).map_or(true, |accounts| !accounts.is_empty());
    registered.then(|| MISSING_CLI_WARNING.to_string())
}

pub fn read_all(executable: &Path, user_home: &Path, ctx: &RefreshContext) -> AccountLimits {
    let (extras, list_warning) = match accounts::load(user_home) {
        Ok(extras) => (extras, None),
        Err(error) => {
            qlog!(
                Error,
                host::plugin_tag(super::ID),
                "Antigravity account list could not be read: {error}"
            );
            (Vec::new(), Some(ACCOUNTS_UNREADABLE_WARNING.to_string()))
        }
    };
    let mut readings = read_homes(executable, user_home, &extras, ctx).into_iter();
    let Some(main) = readings.next() else {
        unreachable!("the main account is always read");
    };
    let (lines, keeps_prior, main_warning) = match &main.usage {
        CliUsage::Limits(lines) => (lines.clone(), false, None),
        CliUsage::Unavailable {
            warning,
            keeps_prior,
        } => (Vec::new(), *keeps_prior, Some(warning.to_string())),
    };
    if extras.is_empty() {
        return AccountLimits {
            lines,
            keeps_prior,
            warning: list_warning.or(main_warning),
            accounts: Vec::new(),
        };
    }
    let mut cards = vec![account_card(1, accounts::MAIN_ACCOUNT_NAME, main)];
    for (account, reading) in extras.iter().zip(readings) {
        cards.push(account_card(cards.len() as u32 + 1, &account.name, reading));
    }
    AccountLimits {
        lines,
        keeps_prior,
        // Each account row carries its own notice, the main account's included.
        warning: None,
        accounts: cards,
    }
}

/// The main account's reading first, then one per extra account in the same order.
fn read_homes(
    executable: &Path,
    user_home: &Path,
    extras: &[ExtraAccount],
    ctx: &RefreshContext,
) -> Vec<AccountReading> {
    let launch_until = Instant::now() + LAUNCH_BUDGET;
    let main_activity = Some(AntigravityScanner::activity_fingerprint(user_home));
    let main = Activity {
        own: main_activity,
        elsewhere: None,
    };
    let mut readings = vec![cli_usage::read(executable, None, ctx, main, launch_until)];
    for account in extras {
        let activity = Activity {
            own: Some(AntigravityScanner::activity_fingerprint(&account.home)),
            elsewhere: main_activity,
        };
        let home = Some(account.home.as_path());
        readings.push(cli_usage::read(
            executable,
            home,
            ctx,
            activity,
            launch_until,
        ));
    }
    readings
}

fn account_card(id: u32, name: &str, reading: AccountReading) -> ProviderAccountQuota {
    let (meters, notice) = match reading.usage {
        CliUsage::Limits(lines) => (lines, None),
        CliUsage::Unavailable {
            warning,
            keeps_prior,
        } => {
            let notice = match (&reading.last_meters, keeps_prior) {
                (None, true) => NO_READING_YET,
                _ if id > 1 && warning == cli_usage::SIGN_IN_WARNING => {
                    cli_usage::ACCOUNT_SIGN_IN_WARNING
                }
                _ => warning,
            };
            (
                reading.last_meters.unwrap_or_default(),
                Some(notice.to_string()),
            )
        }
    };
    ProviderAccountQuota {
        id,
        name: name.to_string(),
        plan: None,
        meters,
        notice,
    }
}
