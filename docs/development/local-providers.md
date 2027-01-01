# Local Provider Overrides On macOS

Use a local provider override when your QuotaBar build needs a different credential source,
account inventory, or refresh behavior. Keep the Swift source outside the checkout so you
can rebuild from an updated public branch without replaying edits to built-in providers.

1. Put your provider Swift files in a folder you own. Add a file called
   `LocalProviderOverrides.swift`.
2. From your QuotaBar checkout, link that folder into the ignored
   `Sources/QuotaBar/LocalProviders` path. Each checkout needs this link once. To skip this step,
   set `QUOTABAR_LOCAL_PROVIDERS_DIR` to the folder in your [build profile](#keep-the-owner-build-flavor);
   the build script then links it for you.
3. Build with `QUOTABAR_LOCAL_PROVIDERS=1 ./script/build_and_run.sh build`.
   Use the same flag for later owner builds. Release builds exclude the local sources.

```swift
enum LocalProviderOverrides {
    @MainActor
    static func override(_ base: any ProviderRuntime) -> (any ProviderRuntime)? {
        // Return your wrapper or replacement for the matching provider ID.
        nil
    }

    static func cacheIdentityKey(for providerID: String) -> String? {
        // Return the launch-time quota identity if your Antigravity override changes accounts.
        nil
    }
}
```

The app, CLI, and accounting worker share this registry. A replacement keeps the existing
provider ID, layout, and enablement. Wrap and delegate to the supplied runtime when only
one part needs to change. Set `usesAccountingWorker` to `false` when history must run through
your override instead of the shared worker.

Put display-safe per-account limits in `ProviderSnapshot.accountQuotas`. Set the runtime's
`accountQuotaWindows` to group percentage meters by quota window on the card. The pooled
windows replace their matching dashboard rows. History-only refreshes leave account limits
intact, and an explicit empty array clears them. If quota depends on a different account inventory, report its observed
identity through `ProviderRefreshContext.cacheIdentityResult`. Use a non-secret stable
identity so account switches discard stale quota without discarding machine-local history.

Antigravity uses local conversations and the official `agy usage --json` command, including for
[extra accounts](../providers/antigravity.md#more-than-one-account) anyone can add without a private build.
Private Google access is unavailable in this repository. Review unrelated local provider source
before linking it into the app.

## Keep the Owner Build Flavor

Put persistent owner settings in `~/.config/quotabar/build.env` (or point
`QUOTABAR_BUILD_PROFILE` at another file). `script/build_and_run.sh` sources it before its
built-in defaults; write `: "${VAR:=value}"` assignments so a one-off environment variable
still wins. The profile is trusted local configuration, not a script: keep it
to variable assignments. After sourcing, the script restores `errexit`/`nounset`/`pipefail`,
removes functions the profile defined, and keeps `MODE` and `ALLOW_PUBLIC_OVER_PRIVATE` from the
caller, so a profile cannot disable the install guard. It can still change `PATH`, the working
directory, or other shell state, so do not put anything there you would not run yourself.

Each staged app records its flavor in `Info.plist` (`QuotaBarGooglePrivateAccess` and
`QuotaBarLocalProviders`). Installing into `/Applications` refuses to replace an owner build
with a public one unless `ALLOW_PUBLIC_OVER_PRIVATE=1` is set. It refuses just as firmly when
the installed app has no marker, because such a build may be an owner build; pass the override
once you have confirmed it is public. `run`, `build` and `verify` launch from `dist/` and never
touch the installed app.

## Keep Work From Other Checkouts

`install` also refuses to replace an app that holds changes your checkout lacks, such as unmerged work
installed from another worktree. It lists the affected files and the branch they came from.

- **What it compares:** each install records its exact app source, uncommitted changes included, as a
  local Git commit. Merged, squashed, or rebased work is recognized, and reinstalling from the same
  branch is always allowed. Documentation and tests are ignored.
- **Getting work back:** the last installed source stays at `refs/quotabar/installed`. Look at it with
  `git show refs/quotabar/installed`. It is never on a branch, and a normal push does not send it.
- **Unchanged installs:** a fresh clone can replace an app built without local changes. A folder that is not
  a Git checkout, such as a downloaded ZIP, can too, but its own install keeps no record.
- **Installing anyway:** set `ALLOW_DROPPING_INSTALLED_CHANGES=1` for that one command. An owner build from
  before this check has no record, so replacing it needs the override once.

Your provider sources folder itself is not part of the record. Back it up separately.

## Keep Keychain Approval Across Owner Builds

Use the same app bundle ID and Apple-issued code signing identity for each owner install.
The build script defaults to an available Apple Development identity. When several are available,
set `CODESIGN_IDENTITY` to the exact signing identity you use for this app.

macOS can bind file-based Keychain access to an individual build when the app is self-signed.
An Apple-issued team identity lets macOS recognize later builds that satisfy the same signing
requirement. When moving an existing app to a different identity, use **Always Allow** on the
provider's Keychain prompt so macOS can record the new approval. See
[Apple's signing requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/).
