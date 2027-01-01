# Preparing a Release

## macOS

### Terminal install and in-app updates

This path needs no paid Apple account. The app is signed with QuotaBar's own certificate and is not
notarized, so offer it only through the install command. A copy downloaded in a browser is blocked by
Gatekeeper.

1. Wait for **CI** to pass on the `main` commit you want to ship.
2. In GitHub Actions, open **macOS Update → Run workflow** on `main` and enter the approved version.
   Leave **publish** off to build and check a candidate without offering it to anyone.
3. Run it again with **publish** on. The run publishes the app and `macos/latest.json` together on the
   `update-feed` branch. Installed copies then offer the update.

The version must be newer than the one the macOS feed offers. The macOS and Windows feeds are separate.

Nothing is offered until `PUBLIC_KEY` is set and the first build is published. Until then, there is no
macOS download; build from source.

New users install with:

```sh
curl -fsSL https://raw.githubusercontent.com/tverma101/QuotaBar/main/script/install.sh | bash
```

The command and the app both check the download against `PUBLIC_KEY` in `script/install.sh`, then check
its bundle ID and version. The terminal installer refuses an older offered version when a public build
is already installed (re-installing the same version is allowed). It keeps the previous app beside
the destination until the replacement is placed and macOS accepts the open request. On replacement
or open failure, or a catchable interruption, it tries to restore the previous copy. An accepted open
request does not establish that the app stays running.

If installation is forcibly interrupted or recovery fails, the previous app remains in the printed
installation folder. Recover it before removing the interrupted install's lock and trying again.
Never remove a lock belonging to a running installer.

The in-app updater attempts to restore the previous copy if its relaunch request fails.

The workflow needs three repository secrets:

| Secret | What it is |
|---|---|
| `MACOS_UPDATE_PRIVATE_KEY` | The P-256 private key (PEM) that matches `PUBLIC_KEY`. |
| `MACOS_SIGNING_CERTIFICATE` | A self-signed code signing certificate and key (base64 `.p12`). |
| `MACOS_SIGNING_CERTIFICATE_PASSWORD` | The `.p12` password. |

Generate the update key and a self-signed code signing certificate once, before the first public
build. The update public key is stored in `script/install.sh` and embedded into public builds; keep
the private key and the signing certificate out of the repository.

```sh
openssl ecparam -name prime256v1 -genkey -noout -out update-key.pem
openssl ec -in update-key.pem -pubout -outform DER | base64 | tr -d '\n' > update-public-key.txt
openssl req -x509 -newkey rsa:2048 -nodes -keyout signing-key.pem -out signing-cert.pem \
  -days 3650 -subj "/CN=QuotaBar Self-Signed" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=critical,codeSigning"
openssl pkcs12 -export -out signing.p12 -inkey signing-key.pem -in signing-cert.pem \
  -passout pass:"$MACOS_SIGNING_CERTIFICATE_PASSWORD"
```

Set `PUBLIC_KEY` in `script/install.sh` to the single-line contents of `update-public-key.txt`.
Put the contents of `update-key.pem` in `MACOS_UPDATE_PRIVATE_KEY`, base64 of `signing.p12` in
`MACOS_SIGNING_CERTIFICATE`, and the `.p12` password in `MACOS_SIGNING_CERTIFICATE_PASSWORD`.

Keep an offline backup of both private keys. Losing the update key means installed copies can never
update again. Changing the certificate makes macOS ask for privacy permissions again.

### Notarized release

Only ship a build from the exact approved release tag. A local development build is not suitable for distribution. The release owner needs an installed **Developer ID Application** identity and a configured `notarytool` Keychain profile; never commit signing or notarization credentials. A provisioning profile is not required for notarization. iCloud Sync remains unavailable without its own matching profile.

Run [the test suites](testing.md) on the candidate. With `CODESIGN_IDENTITY` set to your Developer ID Application identity and `NOTARY_PROFILE` set to your notarytool profile name, run from the repository root:

```sh
RELEASE=1 CODESIGN_IDENTITY="$CODESIGN_IDENTITY" ./script/build_and_run.sh build
codesign --verify --deep --strict --verbose=2 dist/QuotaBar.app
codesign -dv --verbose=4 dist/QuotaBar.app
lipo -archs dist/QuotaBar.app/Contents/MacOS/QuotaBar
lipo -archs dist/QuotaBar.app/Contents/Helpers/quotabar
```

The app signature must show a Developer ID Application authority. Both binaries must report `arm64` and `x86_64`. The release build remaps compiler paths and checks both staged executables for absolute checkout and home paths before signing. From a clean output directory (no existing `dist/QuotaBar.dmg`), package only the staged app and the Applications shortcut:

```sh
stage=$(mktemp -d .build/quotabar-dmg.XXXXXXXX)
ditto dist/QuotaBar.app "$stage/QuotaBar.app"
ln -s /Applications "$stage/Applications"
hdiutil create -volname QuotaBar -srcfolder "$stage" -format UDZO dist/QuotaBar.dmg
codesign --timestamp --sign "$CODESIGN_IDENTITY" dist/QuotaBar.dmg
xcrun notarytool submit dist/QuotaBar.dmg --keychain-profile "$NOTARY_PROFILE" --wait
```

Stop unless notarization reports `Accepted`. Then verify the exact image you intend to ship:

```sh
xcrun stapler staple dist/QuotaBar.dmg
xcrun stapler validate dist/QuotaBar.dmg
spctl --assess --type open --context context:primary-signature --verbose=2 dist/QuotaBar.dmg
```

Before publishing, install from that image on a clean Mac user profile with Gatekeeper enabled. Verify drag-to-Applications, first launch, opening the dashboard from the menu bar, Customize with no provider signed in, Settings, and quit/reopen. Check macOS 15 and macOS 26 on both CPU architectures where available; record untested combinations instead of declaring parity. Also verify replacing the previous release retains customization, if a previous public release exists.

## Windows

### Quick in-app updates

In GitHub Actions, open **Windows CI → Run workflow** and select `main`. Enter the approved beta
version in `update_version` and leave `qa_version` blank. The version must be newer than the current
Windows update and must have no Git tag. The workflow checks both before starting the installer
build, then checks again before publishing. If the version already has a tag, use the GitHub release
workflow instead.

Windows CI runs the usual tests and installer smoke test with the faster build profile. After those
pass, **Publish Windows Quick Update** verifies the installer signature and publishes the installer
and feed together. Installed apps receive it through the usual **Ready to update** flow. Use the run
summary to check that the publishing job succeeded. No tag or GitHub Release is created.

Quick installers are stored in the history of the public `update-feed` branch. Use a GitHub release
for first-time downloads, release notes, or installers over 100 MiB. Use a higher version for the
next update, including when shipping a GitHub release.

### Building a GitHub release

Create the owner-approved version tag from the tested commit on `main`. Pushing the tag runs **Windows CI** automatically; it can also be run manually on the tag. The workflow uses the tag as the installer version and tests the per-user install, hidden desktop launch and loopback API, bundled CLI, cached limits, and uninstall before uploading `quotabar-windows-x64-qa`. Tagged builds also sign the installer for the in-app updater with the `TAURI_SIGNING_PRIVATE_KEY` and `TAURI_SIGNING_PRIVATE_KEY_PASSWORD` repository secrets, and fail if those secrets are missing.

Download the artifact from that run and verify its archive SHA-256 against the digest reported by GitHub Actions. Extract the matching `QuotaBar_<version>_x64-setup.exe` and its `QuotaBar_<version>_x64-setup.exe.sig`. The build uses MSVC for the public installer. The Windows CI job checks that the desktop app and bundled CLI do not import a Visual C++ Redistributable DLL. Neither executable should require installing that redistributable first.

For an upgrade rehearsal, run Windows CI manually on the candidate branch with the approved beta version in `qa_version` and leave `update_version` blank. That artifact is unsigned for the updater and is for testing only.

### Automatic updates

Installed Windows apps check QuotaBar's own update feed at launch, every 15 minutes, on wake from sleep,
on network reconnect, and when the user clicks **Check for Updates** in Settings → General. The feed is
`windows/latest.json` on this repository's `update-feed` branch. When it offers a newer version, the app
downloads the installer from QuotaBar's GitHub repository and checks its signature against the public key built
into the app. If the signature does not match, nothing is installed. The footer and Settings → General show
download progress, then **Ready to update** / **Update Now**, which installs the update and restarts QuotaBar.
A prompt also offers **Update Now**, **Always Update**, or **Later**. With **Always Update** on, a ready update
installs when the QuotaBar window is hidden or closed and any Codex browser sign-in has finished. QuotaBar
then restarts in the tray. Each version is tried
automatically once; if it is offered again, QuotaBar asks instead. The downloaded installer stays
available if a later check offers the same version again or temporarily cannot reach the feed.
If the feed withdraws or supersedes it, the app releases that staged installer. A check result
that arrives during an install does not interrupt the install.

Use the workflows to edit the feed. Publishing a GitHub release runs **Update Feed**, which:

- verifies the exact published installer and its `.sig` against the embedded update key;
- writes the feed; and
- refuses to move the feed to an older version.

Drafts never reach users. To re-offer a release, run **Update Feed** manually with its tag.

The private signing key exists only in the repository secrets and on the owner's machine. The owner keeps
an offline backup of it. Losing the key means installed apps can never auto-update again. Replacing the
key requires one manual reinstall, so never rotate it casually. Installs older than the first updater
release need one manual update to a release that includes the updater.

To reproduce the tagged build locally, check out the same tag on Windows x64 and run these commands from PowerShell in `windows/`.

```powershell
$tag = git describe --exact-match --tags HEAD
if ($LASTEXITCODE -ne 0 -or $tag -notmatch '^v\d+\.\d+\.\d+(?:-beta\.\d+)?$') {
    throw "Check out the exact release tag before building."
}
$config = Join-Path $env:TEMP "quotabar-$tag.json"
@{ version = $tag.Substring(1) } | ConvertTo-Json -Compress | Set-Content -Encoding Ascii $config
bun install --frozen-lockfile
bun run test
bun run tauri:build --bundles nsis --config $config -- --locked
```

Publish an unsigned Windows prerelease when the owner approves it. State that the installer is unsigned and Windows may show a SmartScreen or publisher prompt. For a signed build, sign the app and CLI before packaging, then sign the installer. Use `Get-AuthenticodeSignature` to check that the installer and both installed executables report `Valid` and the expected signer.

To repeat the CI smoke test in a disposable user profile, run `./scripts/smoke-installer.ps1 -Installer <setup.exe>` from `windows/`. For Windows 11 x64 desktop QA, check first launch, Settings, tray reopen, and a refresh while the panel is closed. Verify a clean WebView2 setup and an upgrade from the previous beta that retains layout and provider settings. Record which cases ran in the release notes. [Windows local API](../../windows/docs/local-http-api.md)

## GitHub

Create a draft GitHub release for the approved tag. Attach each tested installer, the Windows installer's `.sig` (the update feed needs it), and a `SHA256SUMS.txt` with the hash of each attached binary. Mark beta releases as prereleases. State the platforms included, link to source build instructions for other platforms, and link to the tagged CI run.

After publishing, download each asset without GitHub credentials and verify the installer hashes against the published checksum file. Link the current installer and release notes in the READMEs, and move the shipped changes from **Unreleased** into their version section in the changelog. [GitHub Releases](https://github.com/tverma101/QuotaBar/releases)

### Website

[QuotaBar on GitHub Pages](https://tverma101.github.io/QuotaBar/) publishes the root of the [`gh-pages` branch](https://github.com/tverma101/QuotaBar/tree/gh-pages). It is a static site with no build step. Keep `.nojekyll` and `pricing_supplement.json` in place.

When a public installer changes, update the Windows link, version, size and release notes in `index.html` on that branch. Check the download against the published checksum. Keep macOS and Linux linked to their build instructions until those platforms ship installers. Quick in-app updates use the separate `update-feed` branch and do not change the public download.

After publishing, confirm the website loads at `/QuotaBar/`, the sample gauge switches providers with the keyboard, and each platform link opens the intended release or guide. Test a narrow screen and both themes. The preview uses sample data and the dashboard screenshots come from the repository’s test fixtures.
