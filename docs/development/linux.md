# Linux support

The desktop app, Rust provider runtime and terminal CLI run on Linux. The macOS SwiftUI app and its
Swift CLI are macOS-only.

| Component | Linux |
|---|---|
| `windows/crates/quotabar-core` (shared provider engine) | supported |
| `windows/crates/quotabar-cli` (terminal CLI) | supported |
| `Rust/quotabar-engine` (shared backend) | supported |
| `Rust/quotabar-core` (macOS C ABI) | compiles and tests, but only the macOS app links it |
| `windows/src-tauri` (desktop app: tray, window, Debian package) | supported; tested by Linux Desktop CI |
| macOS app and `Sources/QuotaBarCLI` | not supported |

## Install the desktop app

There is no ready-made Linux download yet. On Ubuntu 24.04, install [Bun](https://bun.sh) and
rustup stable, then build and install the package from this repository:

```sh
sudo apt-get update
sudo apt-get install -y build-essential cmake pkg-config patchelf libssl-dev libdbus-1-dev \
  libasound2-dev libxdo-dev libwebkit2gtk-4.1-dev libayatana-appindicator3-dev librsvg2-dev
cd windows
bun install --frozen-lockfile
bunx tauri build --bundles deb
sudo apt-get install -y ./target/release/bundle/deb/*.deb
```

Open **QuotaBar** from the app menu and look for the gauge in the system tray. GNOME needs an
AppIndicator extension to show tray icons; Ubuntu's desktop includes one. To update, pull the newer
code, then build and install the package again.

## Build and test the CLI and runtime

Ubuntu 24.04 with rustup stable (1.89 or newer; the distro's `cargo` package is too old):

```sh
sudo apt-get update
sudo apt-get install -y build-essential cmake pkg-config libdbus-1-dev
cargo test --locked --release -p quotabar-core -p quotabar-cli --manifest-path windows/Cargo.toml
cargo test --locked --release --workspace --manifest-path Rust/Cargo.toml
cargo build --locked --release -p quotabar-cli --manifest-path windows/Cargo.toml
./windows/target/release/quotabar-cli --help
```

Why those packages: `cmake` builds `aws-lc-sys` for rustls, `libdbus-1-dev` and
`pkg-config` build keyring's Secret Service backend, and `build-essential` compiles
bundled SQLite and QuickJS. Do not run the tests as root: a few permission tests
expect `chmod 000` to deny reads.

## CI

[`linux-ci.yml`](../../.github/workflows/linux-ci.yml) runs the same native CLI and
provider-runtime tests as Windows CI plus the full Rust workspace suite on
`ubuntu-24.04`. `script/ci_needs_linux.sh` routes it, so only changes to
`windows/crates`, `windows/plugins`, either Rust workspace, the bundled pricing
catalogs, or the workflow itself start the job.

## Runtime notes

- Credential storage uses the Secret Service when a keyring is running, with an
  app-local key file as the fallback.
- Desktop notifications (`notify-rust`) need a notification daemon; a headless
  session just logs the failure.
- Scans are CPU-governed on Linux like on macOS and Windows, using the thread CPU clock.
- Some Claude Desktop and Antigravity paths still assume a macOS layout. File-based
  provider sources (Codex, OpenCode, Claude Code logs, and others) work normally.
