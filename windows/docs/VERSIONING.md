# Windows Release Versions

QuotaBar uses [Semantic Versioning](https://semver.org): `MAJOR.MINOR.PATCH`.

- **Patch** (`0.7.10` → `0.7.11`): fixes and small improvements.
- **Minor** (`0.7.11` → `0.8.0`): larger new features.
- **Major** (`1.0.0`): the first stable promise, then any change that breaks existing setups.
- **Beta** (`0.7.12-beta.1`): a test build that comes before that version.

A published number is never reused. The owner approves every new number.

Public Windows installers use the approved QuotaBar release tag, for example `v0.7.10-beta.6`. Building from that tag sets the Tauri app and NSIS installer version to `0.7.10-beta.6`. The in-app footer reports the Tauri app version.

The versions in `package.json`, the Rust crates, and the base Tauri config serve frontend builds, Cargo, and local development. Leave those versions alone when cutting a public prerelease. Older port notes refer to the original Tauri project's `1.x` version history. [Windows release process](../../docs/development/releasing.md#windows) · [Changelog](../../CHANGELOG.md)
