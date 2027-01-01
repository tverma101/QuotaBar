//! Shared support modules for the provider fixture integration tests.

pub mod compare;
pub mod manifest;
pub mod runner;

pub use compare::{
    check_legacy_oracle, compare_case, describe_differences, error_text, redaction_terms,
};
pub use manifest::{
    FixtureCase, FixtureManifest, HERMES_REQUIRED_CATEGORIES, bless_enabled, discover_cases,
    load_case, validate_manifest,
};
pub use runner::{app_data, fixture_home, repo_fixtures_root, run_case};
