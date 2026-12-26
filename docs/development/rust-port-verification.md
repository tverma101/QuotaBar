# Verify the Rust Port

Run `bash script/verify_rust_port.sh` from the public checkout. The script checks formatting
and tests the public Rust engine, verifies legacy private Google flags are rejected,
then links and tests the public app and CLI. It runs every check and exits
with a failure if any check fails.

CI splits this across two Macs that run at the same time. One runs the public suite, then
`verify_rust_port.sh --public-artifacts` to scan what the suite built. The other runs every
remaining check with `verify_rust_port.sh --without-public-suite`. The public Rust configuration reuses
its Cargo build directory between engine tests and archive builds. With `QUOTABAR_VERIFY_PARALLEL=1`
(used by macOS CI), public engine tests stream alongside independent shell and Swift policy checks. Every stage
still finishes and contributes to the final pass/fail count.

Both build entry points reject legacy private Google flags. The script requires the Rust
feature and Swift manifest/compiler checks to fail closed, tests the scanner with a harmless
synthetic positive control, and checks that the public archive omits restricted quota URLs. It also checks the linked public app and CLI for Freebuff service routes.

The standalone owner checkout has a separate local adapter and profile coverage. Its
Swift tests are verified with the owner configuration in that checkout. These commands build
and test using fixtures. They leave the installed application and its configuration alone.
