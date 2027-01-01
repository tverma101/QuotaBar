use super::*;
use crate::pricing::ModelPricing;
use crate::providers::claude::{
    ClaudeIncrementalScanner, ClaudeLineParser, ClaudeLogConfig, ClaudeScanResult,
};
use std::sync::Arc;

#[test]
fn sandbox_metadata_errors_keep_native_and_gateway_scans_incomplete() {
    let home = tempfile::tempdir().unwrap();
    let desktop = home.path().join("desktop");
    let session = desktop.join("local-agent-mode-sessions/account/org/local_session");
    std::fs::create_dir_all(&session).unwrap();
    let sandbox = session.join(".claude");
    // A symlink loop gives a deterministic metadata failure, even under an elevated test user.
    // Like PermissionDenied, it must not turn into a missing projects directory via exists().
    std::os::unix::fs::symlink(".claude", &sandbox).unwrap();
    assert!(std::fs::metadata(sandbox.join("projects")).is_err());
    let mut config = ClaudeLogConfig::new(home.path().into());
    config.desktop_data_directories = vec![desktop];
    config.env = Arc::new(|_| None);
    config.incremental = Some(Arc::new(ClaudeIncrementalScanner::new(
        ClaudeLineParser::default(),
        "cowork-metadata-error",
        None,
    )));
    let scanner = ClaudeLogScanner::new(config);
    let pricing = ModelPricing::default();
    let cancel = CancelToken::new();
    let now = 1_796_854_800.0;
    assert_eq!(
        scanner.scan_result(2, now, &pricing, &cancel),
        ClaudeScanResult::Incomplete
    );
    assert!(scanner.gateway_entries(2, now, None, &cancel).is_none());

    std::fs::remove_file(sandbox).unwrap();
    assert_eq!(
        scanner.scan_result(2, now, &pricing, &cancel),
        ClaudeScanResult::Complete(None)
    );
    assert_eq!(
        scanner.gateway_entries(2, now, None, &cancel),
        Some(Vec::new())
    );
}
