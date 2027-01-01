//! Client construction and the embedding host's one-time transport selection.

use super::{HttpClient, HttpError, ReqwestClient};
use crate::qlog;
use reqwest::{Client, ClientBuilder, Proxy};
use std::net::{IpAddr, Ipv4Addr};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

pub(super) enum Config {
    Native { proxy: Option<Proxy> },
    PluginHost { proxy: Option<Proxy> },
}

static CONFIG: OnceLock<Config> = OnceLock::new();

/// Preserve the desktop/CLI plugin host's HTTP behavior for shared-engine requests.
/// Pass its already resolved app proxy, including legacy config fallback. Call before any
/// engine or pricing use. Returns false if configuration or first client use already froze it.
pub fn configure_plugin_host(proxy: Option<Proxy>) -> bool {
    CONFIG.set(Config::PluginHost { proxy }).is_ok()
}

fn selected(config: &OnceLock<Config>) -> &Config {
    config.get_or_init(|| Config::Native {
        proxy: super::native_proxy::app_proxy(),
    })
}

impl Config {
    pub(super) fn builder(&self, builder: ClientBuilder, insecure: bool) -> ClientBuilder {
        let mut builder = builder
            .user_agent(concat!("QuotaBar/", env!("CARGO_PKG_VERSION")))
            .connect_timeout(Duration::from_secs(10))
            .pool_idle_timeout(Duration::from_secs(90));
        if insecure {
            // send() only selects this client for an explicitly allowed loopback request.
            builder = builder.danger_accept_invalid_certs(true).no_proxy();
        }
        let proxy = match self {
            Config::Native { proxy } => proxy,
            Config::PluginHost { proxy } => {
                // Preserve the existing host's redirect and broken-IPv6-route behavior on every
                // OS that builds the desktop/CLI crate, without changing the native macOS app.
                builder = builder
                    .redirect(reqwest::redirect::Policy::none())
                    .local_address(IpAddr::V4(Ipv4Addr::UNSPECIFIED));
                proxy
            }
        };
        if let Some(proxy) = proxy {
            builder = builder.proxy(proxy.clone());
        }
        builder
    }
}

pub(super) fn finish_client(builder: ClientBuilder) -> Result<Client, HttpError> {
    builder.build().map_err(|_| {
        // Raw builder errors can include proxy configuration. Keep secrets out of both sinks.
        qlog!(
            Error,
            "http",
            "HTTP client setup failed; requests are disabled"
        );
        HttpError::Transport("The network client could not be initialized.".into())
    })
}

impl ReqwestClient {
    fn build(config: &Config) -> Self {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("quotabar-http")
            .enable_all()
            .build()
            .unwrap_or_else(|error| {
                qlog!(Error, "http", "HTTP runtime setup failed: {error}");
                panic!("could not start HTTP runtime: {error}")
            });
        let (client, insecure_loopback) = {
            let _guard = runtime.enter();
            (
                finish_client(config.builder(Client::builder(), false)),
                finish_client(config.builder(Client::builder(), true)),
            )
        };
        Self {
            runtime,
            client,
            insecure_loopback,
        }
    }
}

/// The shared production client. First use also freezes the host's configuration.
pub fn shared() -> Arc<dyn HttpClient> {
    static CLIENT: OnceLock<Arc<ReqwestClient>> = OnceLock::new();
    CLIENT
        .get_or_init(|| Arc::new(ReqwestClient::build(selected(&CONFIG))))
        .clone()
}

#[cfg(test)]
mod tests;
