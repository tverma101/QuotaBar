# Verify the Rust Port

Run `bash script/verify_rust_port.sh` from the public checkout. The script checks formatting
and tests both Rust feature sets, links the private Google configuration in its own SwiftPM
build directory, then links and tests the public app and CLI. It runs every check and exits
with a failure if any check fails.

CI splits this across two Macs that run at the same time. One runs the public suite, then
`verify_rust_port.sh --public-artifacts` to scan what the suite built. The other runs every
remaining check with `verify_rust_port.sh --without-public-suite`. Both Rust configurations reuse their own Cargo
build directories between engine tests and archive builds. With `QUOTABAR_VERIFY_PARALLEL=1`
(used by macOS CI), the public engine tests stream their output alongside the private ladder, and
each concurrent Cargo build is capped at two jobs for the 3-core / 7 GB hosted runner. Every stage
still finishes and contributes to the final pass/fail count.

Both release entry points must reject the private Google flag. The script checks the private
archive for Google quota URLs as a positive control, then checks that the public archive
omits them. It also checks the linked public app and CLI for Freebuff service routes.

The standalone owner checkout has a separate local adapter and profile coverage. Its
Swift tests are verified with the owner configuration in that checkout. These commands build
and test using fixtures. They leave the installed application and its configuration alone.
