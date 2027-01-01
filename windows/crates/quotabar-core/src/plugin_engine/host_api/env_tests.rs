//! Environment fixtures use child processes so parallel tests never see temporary values.

use super::inject_host_api;
use rquickjs::{Context, Function, Object, Runtime};
use std::process::Command;

fn with_process_env(test_name: &str, name: &str, value: &str, test: impl FnOnce()) {
    const CHILD: &str = "QUOTABAR_ISOLATED_ENV_TEST";
    let completed = format!("isolated environment fixture completed: {test_name}");
    if std::env::var(CHILD).as_deref() == Ok(test_name) {
        test();
        println!("{completed}");
        return;
    }

    let output = Command::new(std::env::current_exe().expect("test executable"))
        .args(["--exact", test_name, "--nocapture", "--test-threads=1"])
        .env(CHILD, test_name)
        .env(name, value)
        .output()
        .expect("run isolated environment fixture");
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(
        output.status.success() && stdout.lines().any(|line| line.ends_with(&completed)),
        "isolated fixture failed or did not execute: {test_name}\n{stdout}\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

fn assert_host_and_js_env(plugin: &str, name: &str, expected: &str) {
    let rt = Runtime::new().expect("runtime");
    let ctx = Context::full(&rt).expect("context");
    ctx.with(|ctx| {
        let app_data = std::env::temp_dir();
        inject_host_api(&ctx, plugin, plugin, None, &app_data, "0.0.0").expect("inject host api");
        let probe_ctx: Object = ctx.globals().get("__openusage_ctx").expect("probe ctx");
        let host: Object = probe_ctx.get("host").expect("host");
        let env: Object = host.get("env").expect("env");
        let get: Function = env.get("get").expect("get");
        let value: Option<String> = get.call((name.to_string(),)).expect("host get");
        assert_eq!(value.as_deref(), Some(expected));
        let js_value: Option<String> = ctx
            .eval(format!(r#"__openusage_ctx.host.env.get("{name}")"#))
            .expect("js get");
        assert_eq!(js_value.as_deref(), Some(expected));
    });
}

#[test]
fn env_api_prefers_process_env() {
    let name = "ZAI_API_KEY";
    let value = "sk-process-env-test-1234567890";
    with_process_env(
        "plugin_engine::host_api::env_tests::env_api_prefers_process_env",
        name,
        value,
        || assert_host_and_js_env("test", name, value),
    );
}

#[test]
fn env_api_exposes_fireworks_api_key() {
    let name = "FIREWORKS_API_KEY";
    let value = "fw-process-env-test-1234567890";
    with_process_env(
        "plugin_engine::host_api::env_tests::env_api_exposes_fireworks_api_key",
        name,
        value,
        || assert_host_and_js_env("fireworks", name, value),
    );
}
