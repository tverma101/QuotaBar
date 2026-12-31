//! Antigravity protobuf decoding, re-exported from the shared engine.
//!
//! The engine owns the one decoder (`quotabar_engine::providers::antigravity::proto`) so macOS
//! and Windows cannot drift on token lanes, ceilings, or identity fields. This module keeps the
//! existing `crate::antigravity_proto::*` paths used by the Windows scanner and its tests.

pub use quotabar_engine::providers::antigravity::proto::*;
