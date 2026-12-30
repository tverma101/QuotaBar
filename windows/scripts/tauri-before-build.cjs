const path = require("node:path");
const { bundlePlugins } = require("../copy-bundled.cjs");
const { runFrontendBuild, runStep } = require("./build-frontend.cjs");

async function main() {
  // Sync plugins first (~15 ms) so cursor-nightly/plugin.js is settled before quotabar-cli's build.rs reads plugins/.
  bundlePlugins();
  // Frontend typecheck/bundle and the Rust CLI sidecar are completely independent.
  await Promise.all([
    runFrontendBuild(),
    runStep("prepare-cli-sidecar", process.execPath, [
      path.join(__dirname, "prepare-cli-sidecar.cjs"),
    ]),
  ]);
}

main().catch((error) => {
  console.error(error.message);
  process.exitCode = 1;
});
