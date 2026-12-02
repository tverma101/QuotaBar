# Verify the Rust Port

Run `bash script/verify_rust_port.sh` from the public checkout. The script checks formatting
and tests both Rust feature sets, links the private Google configuration in its own SwiftPM
build directory, then links and tests the public app and CLI. It runs every check and exits
with a failure if any check fails.

CI runs the public suite once, then uses `verify_rust_port.sh --after-public-suite` to reuse
those public artifacts for the transport checks. Both Rust configurations reuse their own Cargo
build directories between engine tests and archive builds.

Both release entry points must reject the private Google flag. The script checks the private
archive for Google quota URLs as a positive control, then checks that the public archive
omits them. It also checks the linked public app and CLI for Freebuff service routes.

The standalone owner checkout has a separate local adapter and profile coverage. Its
Swift tests are verified with the owner configuration in that checkout. These commands build
and test using fixtures. They leave the installed application and its configuration alone.
