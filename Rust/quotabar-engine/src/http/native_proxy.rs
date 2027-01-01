use crate::qlog;

pub(super) fn app_proxy() -> Option<reqwest::Proxy> {
    let path = crate::paths::home().join(".quotabar").join("config.json");
    let text = std::fs::read_to_string(&path).ok()?;
    let root: serde_json::Value = match serde_json::from_str(&text) {
        Ok(root) => root,
        Err(_) => {
            qlog!(
                Warn,
                "config",
                "proxy config could not be parsed; ignoring it"
            );
            return None;
        }
    };
    let proxy = root.get("proxy")?;
    if proxy.get("enabled").and_then(|v| v.as_bool()) != Some(true) {
        return None;
    }
    let url = proxy.get("url").and_then(|v| v.as_str())?;
    let lower = url.to_ascii_lowercase();
    if !(lower.starts_with("socks5://")
        || lower.starts_with("http://")
        || lower.starts_with("https://"))
    {
        qlog!(Warn, "config", "proxy url scheme unsupported; ignoring it");
        return None;
    }
    match reqwest::Proxy::all(url) {
        Ok(proxy) => {
            let shown = reqwest::Url::parse(url)
                .map(|u| {
                    format!(
                        "{}://{}:{}",
                        u.scheme(),
                        u.host_str().unwrap_or(""),
                        u.port_or_known_default().unwrap_or(0)
                    )
                })
                .unwrap_or_default();
            qlog!(Info, "config", "proxy enabled {shown}");
            Some(proxy.no_proxy(reqwest::NoProxy::from_string("localhost,127.0.0.1,::1")))
        }
        Err(_) => {
            qlog!(Warn, "config", "proxy url invalid; ignoring it");
            None
        }
    }
}
