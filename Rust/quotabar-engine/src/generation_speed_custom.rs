//! A local, credential-free receipt store for custom providers and subscriptions.

use super::{burst, model_name, Reading, Sample, ScanWindow};
use crate::{
    context::{CancelToken, Cancelled},
    paths, sqlite,
};
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    fs,
    path::{Path, PathBuf},
    time::Duration,
};

const DB_NAME: &str = "provider-usage.sqlite3";
const MAX_BATCH: usize = 64;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Provider {
    id: String,
    name: String,
    subscriptions: Vec<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ProviderReading {
    provider: Provider,
    reading: Reading,
    subscription_readings: BTreeMap<String, Reading>,
}

impl ProviderReading {
    pub(super) fn provider_id(&self) -> &str {
        &self.provider.id
    }

    pub(super) fn for_each_reading(&mut self, change: fn(&mut Reading)) {
        change(&mut self.reading);
        self.subscription_readings.values_mut().for_each(change);
    }

    pub(super) fn for_each_reading_mut(&mut self, mut change: impl FnMut(&mut Reading)) {
        change(&mut self.reading);
        for reading in self.subscription_readings.values_mut() {
            change(reading);
        }
    }
}

#[derive(Deserialize)]
#[serde(
    tag = "action",
    rename_all = "camelCase",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub(super) enum Command {
    Add {
        provider_id: String,
        subscription_id: String,
        name: Option<String>,
    },
    List,
    Receive {
        provider_id: String,
        subscription_id: String,
        records: Vec<Receipt>,
    },
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct Receipt {
    response_id: String,
    model: Option<String>,
    first_output_ms: i64,
    finished_ms: i64,
    output_tokens: i64,
}

pub(super) fn location(home: &Path) -> PathBuf {
    home.join(".quotabar").join(DB_NAME)
}

pub(super) fn execute(command: Command) -> Result<Value, String> {
    let path = location(&paths::home());
    let now_ms = (crate::context::now_timestamp() * 1000.0) as i64;
    execute_at(&path, command, now_ms)
}

fn execute_at(path: &Path, command: Command, now_ms: i64) -> Result<Value, String> {
    match command {
        Command::Add {
            provider_id,
            subscription_id,
            name,
        } => {
            validate_ids(&provider_id, &subscription_id)?;
            let name = name
                .map(|label| model_name(&label).ok_or("Invalid provider name."))
                .transpose()?;
            let mut connection = open_for_writing(path)?;
            let transaction = connection
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(database_error)?;
            transaction
                .execute(
                    "INSERT INTO providers(id, name) VALUES (?1, coalesce(?2, ?1))
                 ON CONFLICT(id) DO UPDATE SET name = coalesce(?2, providers.name)",
                    params![provider_id, name],
                )
                .map_err(database_error)?;
            let inserted = transaction.execute(
                "INSERT INTO subscriptions(provider_id, id) VALUES (?1, ?2) ON CONFLICT DO NOTHING",
                params![provider_id, subscription_id],
            ).map_err(database_error)?;
            transaction.commit().map_err(database_error)?;
            Ok(
                json!({ "providerId": provider_id, "subscriptionId": subscription_id, "created": inserted != 0 }),
            )
        }
        Command::List => {
            let connection = sqlite::open_read_only(path).map_err(read_error)?;
            let providers = match connection {
                Some(connection) => list(&connection).map_err(database_error)?,
                None => Vec::new(),
            };
            serde_json::to_value(providers).map_err(|_| "Could not encode providers.".into())
        }
        Command::Receive {
            provider_id,
            subscription_id,
            records,
        } => {
            validate_ids(&provider_id, &subscription_id)?;
            if records.is_empty() || records.len() > MAX_BATCH {
                return Err(format!(
                    "A receipt batch must contain 1 to {MAX_BATCH} records."
                ));
            }
            receive(path, &provider_id, &subscription_id, records, now_ms)
        }
    }
}

fn receive(
    path: &Path,
    provider: &str,
    subscription: &str,
    records: Vec<Receipt>,
    now_ms: i64,
) -> Result<Value, String> {
    let records = records.into_iter().map(|receipt| {
        let duration = receipt.finished_ms.checked_sub(receipt.first_output_ms);
        if receipt.response_id.is_empty() || receipt.response_id.len() > 256
            || !receipt.response_id.bytes().all(|byte| byte.is_ascii_graphic())
            || receipt.first_output_ms <= 0 || receipt.finished_ms > now_ms
            || !duration.is_some_and(|duration| (200..=300_000).contains(&duration))
            || !(1..=10_000_000).contains(&receipt.output_tokens)
        {
            return Err("Invalid receipt. Check response ID, output timestamps, duration, and output tokens.");
        }
        let model = receipt.model.as_deref().map(|model| model_name(model).ok_or("Invalid receipt model.")).transpose()?;
        Ok((receipt, model))
    }).collect::<Result<Vec<_>, &str>>()?;

    // Receipt intake never implicitly registers a provider or initializes a missing database.
    let exists = path
        .try_exists()
        .map_err(|_| "Could not locate the custom usage store.")?;
    if !exists {
        return Err("Register this provider and subscription first.".into());
    }
    let mut connection =
        Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE)
            .map_err(database_error)?;
    configure_writer(&connection)?;
    let transaction = connection
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(database_error)?;
    let known = transaction
        .query_row(
            "SELECT 1 FROM subscriptions WHERE provider_id = ?1 AND id = ?2",
            params![provider, subscription],
            |_| Ok(()),
        )
        .optional()
        .map_err(database_error)?
        .is_some();
    if !known {
        return Err("Register this provider and subscription first.".into());
    }

    let mut recorded = 0;
    {
        let mut insert = transaction
            .prepare(
                "INSERT INTO receipts VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7) ON CONFLICT DO NOTHING",
            )
            .map_err(database_error)?;
        let mut match_receipt = transaction.prepare(
            "SELECT model IS ?4 AND first_output_ms = ?5 AND finished_ms = ?6 AND output_tokens = ?7
             FROM receipts WHERE provider_id = ?1 AND subscription_id = ?2 AND response_id = ?3",
        ).map_err(database_error)?;
        for (receipt, model) in &records {
            let values = params![
                provider,
                subscription,
                receipt.response_id,
                model,
                receipt.first_output_ms,
                receipt.finished_ms,
                receipt.output_tokens
            ];
            let inserted = insert.execute(values).map_err(database_error)?;
            if inserted == 0
                && !match_receipt
                    .query_row(values, |row| row.get::<_, bool>(0))
                    .map_err(database_error)?
            {
                return Err(
                    "A response ID already exists with different usage for this subscription."
                        .into(),
                );
            }
            recorded += inserted;
        }
    }
    transaction.commit().map_err(database_error)?;
    Ok(json!({ "recorded": recorded, "duplicates": records.len() - recorded }))
}

fn validate_ids(provider: &str, subscription: &str) -> Result<(), String> {
    let valid = |value: &str| {
        value.len() <= 64
            && value
                .as_bytes()
                .first()
                .is_some_and(u8::is_ascii_alphanumeric)
            && value.bytes().all(|byte| {
                byte.is_ascii_lowercase() || byte.is_ascii_digit() || matches!(byte, b'-' | b'_')
            })
    };
    if valid(provider) && valid(subscription) {
        Ok(())
    } else {
        Err("Provider and subscription IDs must start with a lowercase letter or digit and use up to 64 lowercase letters, digits, hyphens, or underscores.".into())
    }
}

fn open_for_writing(path: &Path) -> Result<Connection, String> {
    let parent = path
        .parent()
        .ok_or("Could not locate the custom usage directory.")?;
    fs::create_dir_all(parent).map_err(|_| "Could not create the custom usage directory.")?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .open(path)
            .map_err(|_| "Could not create the custom usage store.")?;
    }
    let connection = Connection::open(path).map_err(database_error)?;
    configure_writer(&connection)?;
    connection.execute_batch(
        "BEGIN IMMEDIATE;
         CREATE TABLE IF NOT EXISTS providers(id TEXT PRIMARY KEY, name TEXT NOT NULL) WITHOUT ROWID;
         CREATE TABLE IF NOT EXISTS subscriptions(
            provider_id TEXT NOT NULL REFERENCES providers(id), id TEXT NOT NULL, PRIMARY KEY(provider_id, id)
         ) WITHOUT ROWID;
         CREATE TABLE IF NOT EXISTS receipts(
            provider_id TEXT NOT NULL, subscription_id TEXT NOT NULL, response_id TEXT NOT NULL,
            model TEXT, first_output_ms INTEGER NOT NULL, finished_ms INTEGER NOT NULL, output_tokens INTEGER NOT NULL,
            PRIMARY KEY(provider_id, subscription_id, response_id),
            FOREIGN KEY(provider_id, subscription_id) REFERENCES subscriptions(provider_id, id)
         ) WITHOUT ROWID;
         CREATE INDEX IF NOT EXISTS receipts_finished ON receipts(finished_ms);
         COMMIT;",
    ).map_err(database_error)?;
    Ok(connection)
}

fn configure_writer(connection: &Connection) -> Result<(), String> {
    connection
        .busy_timeout(Duration::from_secs(3))
        .map_err(database_error)?;
    connection
        .pragma_update(None, "foreign_keys", true)
        .map_err(database_error)
}

fn database_error(error: rusqlite::Error) -> String {
    format!("Could not use the custom usage store: {error}")
}

fn read_error(error: sqlite::SqliteError) -> String {
    format!("Could not read the custom usage store: {error}")
}

fn list(connection: &Connection) -> rusqlite::Result<Vec<Provider>> {
    let mut statement = connection.prepare(
        "SELECT p.id, p.name, s.id FROM providers p INNER JOIN subscriptions s ON s.provider_id = p.id
         ORDER BY p.id, s.id",
    )?;
    let mut rows = statement.query([])?;
    let mut providers: Vec<Provider> = Vec::new();
    while let Some(row) = rows.next()? {
        let id: String = row.get(0)?;
        let subscription: String = row.get(2)?;
        if let Some(bundle) = providers.last_mut().filter(|bundle| bundle.id == id) {
            bundle.subscriptions.push(subscription);
        } else {
            providers.push(Provider {
                id,
                name: row.get(1)?,
                subscriptions: vec![subscription],
            });
        }
    }
    Ok(providers)
}

pub(super) fn scan(
    path: &Path,
    window: ScanWindow,
    cancel: &CancelToken,
) -> Result<Result<Vec<ProviderReading>, String>, Cancelled> {
    let result = (|| -> Result<Vec<ProviderReading>, String> {
        cancel.check().map_err(|_| "Cancelled.")?;
        let Some(connection) = sqlite::open_read_only(path).map_err(read_error)? else {
            return Ok(Vec::new());
        };
        let snapshot = connection.unchecked_transaction().map_err(database_error)?;
        let mut providers: BTreeMap<_, _> = list(&snapshot)
            .map_err(database_error)?
            .into_iter()
            .map(|provider| {
                (
                    provider.id.clone(),
                    ProviderReading {
                        provider,
                        reading: Reading::default(),
                        subscription_readings: BTreeMap::new(),
                    },
                )
            })
            .collect();
        let mut statement = snapshot.prepare(
            "SELECT provider_id, subscription_id, model, first_output_ms, finished_ms, output_tokens
             FROM receipts WHERE finished_ms BETWEEN ?1 AND ?2",
        ).map_err(database_error)?;
        let mut rows = statement
            .query(params![window.history_start_ms(), window.now_ms])
            .map_err(database_error)?;
        while let Some(row) = rows.next().map_err(database_error)? {
            if cancel.is_cancelled() {
                break;
            }
            let provider: String = row.get(0).map_err(database_error)?;
            let Some(bundle) = providers.get_mut(&provider) else {
                continue;
            };
            let subscription: String = row.get(1).map_err(database_error)?;
            let raw_model: Option<String> = row.get(2).map_err(database_error)?;
            let first_ms: i64 = row.get(3).map_err(database_error)?;
            let finished_ms: i64 = row.get(4).map_err(database_error)?;
            let sample = Sample {
                finished_ms,
                duration_ms: finished_ms.saturating_sub(first_ms),
                output_tokens: row.get(5).map_err(database_error)?,
                model: raw_model.as_deref().and_then(model_name),
                prompt: None,
            };
            bundle.reading.add(&sample, window);
            bundle
                .subscription_readings
                .entry(subscription)
                .or_default()
                .add(&sample, window);
        }
        for bundle in providers.values_mut() {
            // One limit per provider, so a subscription agrees with the combined reading.
            let limits = burst::limits(&bundle.reading);
            for reading in std::iter::once(&mut bundle.reading)
                .chain(bundle.subscription_readings.values_mut())
            {
                burst::leave_out(reading, &limits, window);
            }
        }
        Ok(providers.into_values().collect())
    })();
    cancel.check()?;
    Ok(result)
}

#[cfg(test)]
#[path = "generation_speed_custom_tests.rs"]
mod tests;
