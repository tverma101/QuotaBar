//! File exchange between the Windows CLI and the tray app's single-instance handoff.

use serde::{Deserialize, Serialize};
use std::fs;
use std::io::{self, Read};
use std::path::{Path, PathBuf};

pub const FLAG: &str = "--provider-customization-request";
pub const EVENT: &str = "provider-customization:pending";
pub const SCHEMA: &str = "quotabar.customize.v1";

#[derive(Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Request {
    pub action: String,
    pub id: Option<String>,
    pub value: Option<String>,
}

impl Request {
    pub fn parse(args: &[String]) -> io::Result<Self> {
        let action = args.first().map(String::as_str).unwrap_or("list");
        let id = args.get(1);
        let value = args.get(2);
        let valid = match (action, args.len(), value.map(String::as_str)) {
            ("list", 0..=1, _) | ("show" | "enable" | "disable", 2, _) => true,
            ("menu-bar", 3, Some("show" | "hide")) => true,
            ("metric", 3, Some("show" | "hide" | "always" | "on-demand" | "pin" | "unpin")) => true,
            _ => false,
        };
        if !valid
            || id.is_some_and(|id| {
                id.is_empty() || id.len() > 512 || id.chars().any(char::is_control)
            })
        {
            return Err(io::Error::other(
                "Use 'quotabar-cli customize --help' for available commands.",
            ));
        }
        Ok(Self {
            action: action.into(),
            id: id.cloned(),
            value: value.cloned(),
        })
    }
}

pub fn request_id(args: &[String]) -> Option<&str> {
    let id = args
        .iter()
        .position(|arg| arg == FLAG)
        .and_then(|i| args.get(i + 1))?;
    valid_id(id).then_some(id)
}

fn valid_id(id: &str) -> bool {
    id.len() <= 48
        && id.split_once('-').is_some_and(|(pid, nonce)| {
            [pid, nonce]
                .iter()
                .all(|value| !value.is_empty() && value.bytes().all(|c| c.is_ascii_digit()))
        })
}

pub fn directory(app_data: &Path, id: &str) -> io::Result<PathBuf> {
    if !valid_id(id) {
        return Err(io::Error::other(
            "Invalid provider customization request ID.",
        ));
    }
    Ok(app_data.join("provider-customization").join(id))
}

pub fn read_request(app_data: &Path, id: &str) -> io::Result<Request> {
    let mut data = Vec::new();
    fs::File::open(directory(app_data, id)?.join("request.json"))?
        .take(4097)
        .read_to_end(&mut data)?;
    if data.len() > 4096 {
        return Err(io::Error::other(
            "Invalid provider customization request size.",
        ));
    }
    let request: Request = serde_json::from_slice(&data).map_err(io::Error::other)?;
    let parts = [
        Some(request.action.clone()),
        request.id.clone(),
        request.value.clone(),
    ];
    let checked = Request::parse(&parts.into_iter().flatten().collect::<Vec<_>>())?;
    if request != checked {
        return Err(io::Error::other("Invalid provider customization request."));
    }
    Ok(request)
}

pub fn reply(app_data: &Path, id: &str, value: &serde_json::Value) -> io::Result<()> {
    let dir = directory(app_data, id)?;
    let temporary = dir.join("response.tmp");
    let data = serde_json::to_vec(value).map_err(io::Error::other)?;
    fs::write(&temporary, data)?;
    fs::rename(&temporary, dir.join("response.json"))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn validates_ids_and_round_trips_requests_in_app_data() {
        let root = tempfile::tempdir().unwrap();
        assert!(directory(root.path(), "../outside").is_err());
        let dir = directory(root.path(), "123-987").unwrap();
        fs::create_dir_all(&dir).unwrap();
        let request =
            Request::parse(&["metric".into(), "codex:Weekly".into(), "pin".into()]).unwrap();
        fs::write(
            dir.join("request.json"),
            serde_json::to_vec(&request).unwrap(),
        )
        .unwrap();
        assert_eq!(read_request(root.path(), "123-987").unwrap(), request);
        assert!(Request::parse(&["menu-bar".into(), "codex".into(), "guess".into()]).is_err());
        reply(
            root.path(),
            "123-987",
            &serde_json::json!({"schema": SCHEMA}),
        )
        .unwrap();
        assert!(dir.join("response.json").is_file());
    }
}
