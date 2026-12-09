# Local macOS Builds

A regular QuotaBar checkout can build with owner-supplied Freebuff source. Keep the
source in that checkout or in a dedicated local Git worktree linked to the same
repository. A separate repository is optional.

1. Place your existing `FreebuffLocalSessionTransport.swift` in
   `Sources/QuotaBar/LocalOverrides/`. It must provide
   `FreebuffLocalSessionTransport.client() -> FreebuffUsageClient`.
2. Optionally place Swift tests for that transport in `Tests/QuotaBarTests/LocalOverrides/`.
3. From the checkout root, build the app and its bundled CLI:

   ```sh
   QUOTABAR_LOCAL_FREEBUFF=1 ./script/build_and_run.sh build
   ```

   The build stages `dist/local-freebuff/QuotaBar.app`. To include the owner-supplied
   tests in the normal suites, use `QUOTABAR_LOCAL_FREEBUFF=1 bash script/test_suites.sh`.
   Hosted history still uses the existing `quotabar.freebuffHostedDetail` preference,
   which defaults to off.

Git ignores the contents of both override directories. Ordinary builds exclude
these directories, and release builds reject the opt-in. Keep a local backup of
the ignored files if you recreate the worktree. Changes to tracked source, such as
personal layout changes, can live on an unpushed branch in the same repository.
Start public PR branches from `origin/main`.
