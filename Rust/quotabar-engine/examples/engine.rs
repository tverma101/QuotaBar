//! Drive the engine from a terminal, for differential checks against the app:
//!
//! ```sh
//! cargo run --release --example engine -- refresh devin          # one provider, pretty JSON
//! cargo run --release --example engine -- probe devin            # hasLocalCredentials
//! cargo run --release --example engine -- providers
//! cargo run --release --example engine -- tps                    # Token Speed scan, cold then warm
//! QUOTABAR_LOG=debug cargo run --example engine -- refresh devin  # engine log lines on stderr
//! QUOTABAR_APP_DATA=/tmp/x cargo run --example engine -- refresh claude panelAccounting  # isolated engine caches
//! ```

use quotabar_engine::host::{set_host, LogLevel, StderrHost};
use quotabar_engine::paths::{self, Paths};
use quotabar_engine::Engine;
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::Instant;

fn main() {
    let level = match std::env::var("QUOTABAR_LOG").unwrap_or_default().as_str() {
        "debug" => LogLevel::Debug,
        "info" => LogLevel::Info,
        "error" => LogLevel::Error,
        _ => LogLevel::Warn,
    };
    set_host(Arc::new(StderrHost { level }));
    // Keep differential runs from touching the installed app's engine caches.
    if let Some(app_data) = std::env::var_os("QUOTABAR_APP_DATA") {
        paths::configure(Paths {
            home: paths::home(),
            app_data: app_data.into(),
        });
    }
    let args: Vec<String> = std::env::args().skip(1).collect();
    let request = match args.first().map(String::as_str) {
        Some("providers") => json!({ "method": "providers" }),
        Some("probe") if args.len() == 2 => {
            json!({ "method": "hasLocalCredentials", "params": { "providerId": args[1] } })
        }
        Some("tps") => {
            // `tps 30` retains thirty days, like a Speed period set to 30 Days.
            let days = args.get(1).and_then(|days| days.parse().ok()).unwrap_or(7);
            // Rolling windows are close enough for a terminal check; the app uses local midnights.
            let now = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("clock is after 1970")
                .as_millis() as i64;
            let day: i64 = 86_400_000;
            json!({ "method": "generationSpeedScan", "params": {
                "zcodePath": paths::home().join(".zcode/cli/db/db.sqlite"),
                "window": { "nowMs": now, "todayMs": now - day, "yesterdayMs": now - 2 * day, "weekMs": now - 7 * day, "historyMs": now - days * day }
            }})
        }
        Some("refresh") if args.len() >= 2 => json!({
            "method": "refresh",
            "params": { "providerId": args[1], "scope": args.get(2).map(String::as_str).unwrap_or("full") }
        }),
        _ => {
            eprintln!(
                "usage: engine providers | tps [days] | probe <provider> | refresh <provider> [scope]"
            );
            std::process::exit(2);
        }
    };
    if args.first().map(String::as_str) == Some("tps") {
        // The first scan is cold; the second shows what a reopened screen pays.
        let started = Instant::now();
        Engine::global().call(&request.to_string());
        eprintln!("(cold {} ms)", started.elapsed().as_millis());
    }
    let started = Instant::now();
    let reply: Value = serde_json::from_str(&Engine::global().call(&request.to_string()))
        .expect("engine reply is JSON");
    eprintln!("({} ms)", started.elapsed().as_millis());
    println!(
        "{}",
        serde_json::to_string_pretty(&reply).expect("reply serializes")
    );
    if reply.get("error").is_some() {
        std::process::exit(1);
    }
}
