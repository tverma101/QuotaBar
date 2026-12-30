use anyhow::{bail, Context, Result};
use clap::Subcommand;
use quotabar_core::generation_speed::custom_usage;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::io::{self, Read};

#[derive(Subcommand)]
pub enum ProviderCommand {
    /// Register a provider and subscription used in Token Speed.
    Add {
        provider_id: String,
        subscription_id: String,
        #[arg(long)]
        name: Option<String>,
    },
    /// List registered providers and subscriptions.
    List,
    /// Record completed responses from a JSON Lines stream on stdin.
    Receive {
        provider_id: String,
        subscription_id: String,
    },
}

pub fn run(command: &ProviderCommand) -> Result<()> {
    let result = match command {
        ProviderCommand::Add {
            provider_id,
            subscription_id,
            name,
        } => invoke(
            json!({"action": "add", "providerId": provider_id, "subscriptionId": subscription_id, "name": name}),
        )?,
        ProviderCommand::List => invoke(json!({"action": "list"}))?,
        ProviderCommand::Receive {
            provider_id,
            subscription_id,
        } => {
            let counts = receive(io::stdin().lock(), |records| {
                let result = invoke(json!({
                    "action": "receive", "providerId": provider_id, "subscriptionId": subscription_id, "records": records
                }))?;
                Ok(serde_json::from_value(result)?)
            })?;
            serde_json::to_value(counts)?
        }
    };
    println!("{result}");
    Ok(())
}

fn invoke(params: Value) -> Result<Value> {
    custom_usage(params).map_err(anyhow::Error::msg)
}

#[derive(Default, Serialize, Deserialize, Debug, PartialEq)]
struct Counts {
    recorded: u64,
    duplicates: u64,
}

fn receive(
    mut input: impl Read,
    mut write_batch: impl FnMut(&[Value]) -> Result<Counts>,
) -> Result<Counts> {
    const BATCH_SIZE: usize = 64;
    const MAX_LINE_BYTES: usize = 8192;
    let mut buffer = [0; 16_384];
    let mut line = Vec::new();
    let mut line_number = 1;
    let mut batch = Vec::with_capacity(BATCH_SIZE);
    let mut totals = Counts::default();
    let mut flush = |batch: &mut Vec<Value>| -> Result<()> {
        if !batch.is_empty() {
            let counts = write_batch(batch)?;
            totals.recorded += counts.recorded;
            totals.duplicates += counts.duplicates;
            batch.clear();
        }
        Ok(())
    };
    loop {
        let count = match input.read(&mut buffer) {
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            result => result.context("Could not read usage receipts from stdin.")?,
        };
        if count == 0 {
            break;
        }
        for &byte in &buffer[..count] {
            if byte == b'\n' {
                append_receipt(&line, line_number, &mut batch)?;
                line.clear();
                line_number += 1;
                if batch.len() == BATCH_SIZE {
                    flush(&mut batch)?;
                }
            } else {
                if line.len() == MAX_LINE_BYTES {
                    bail!("Receipt on line {line_number} exceeds {MAX_LINE_BYTES} bytes.");
                }
                line.push(byte);
            }
        }
        // Commit complete lines while the sender keeps the pipe open.
        flush(&mut batch)?;
    }
    append_receipt(&line, line_number, &mut batch)?;
    flush(&mut batch)?;
    Ok(totals)
}

fn append_receipt(line: &[u8], line_number: usize, batch: &mut Vec<Value>) -> Result<()> {
    if line.iter().all(u8::is_ascii_whitespace) {
        return Ok(());
    }
    let value: Value = serde_json::from_slice(line)
        .with_context(|| format!("Invalid JSON receipt on line {line_number}."))?;
    if !value.is_object() {
        bail!("Receipt on line {line_number} must be a JSON object.");
    }
    batch.push(value);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn streams_bounded_batches_and_accepts_an_unterminated_final_line() {
        let input = "{\"outputTokens\":42}\r\n".repeat(65) + "\r\n{\"outputTokens\":7}";
        let mut sizes = Vec::new();
        let result = receive(input.as_bytes(), |records| {
            sizes.push(records.len());
            Ok(Counts {
                recorded: records.len() as u64,
                duplicates: 0,
            })
        })
        .unwrap();
        assert_eq!(sizes, [64, 1, 1]);
        assert_eq!(
            result,
            Counts {
                recorded: 66,
                duplicates: 0
            }
        );
    }

    #[test]
    fn reports_the_line_without_echoing_receipt_contents() {
        let bad = format!("\n{}", "x".repeat(8193));
        let error = receive(bad.as_bytes(), |_| panic!("invalid line was committed")).unwrap_err();
        assert_eq!(error.to_string(), "Receipt on line 2 exceeds 8192 bytes.");
    }
}
