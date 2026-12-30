const { spawn } = require("node:child_process");
const path = require("node:path");

const root = path.resolve(__dirname, "..");

function runStep(label, command, args) {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, {
      cwd: root,
      stdio: "inherit",
    });
    child.once("error", reject);
    child.once("close", (code) => {
      if (code === 0) resolve();
      else reject(new Error(`${label} failed (exit ${code}).`));
    });
  });
}

function runFrontendBuild() {
  const tscBin = path.join(root, "node_modules", "typescript", "bin", "tsc");
  const viteBin = path.join(root, "node_modules", "vite", "bin", "vite.js");
  // Type-checking and Vite bundling read the same source files without mutating each other.
  return Promise.all([
    runStep("tsc", process.execPath, [tscBin, "--noEmit"]),
    runStep("vite build", process.execPath, [viteBin, "build"]),
  ]);
}

if (require.main === module) {
  runFrontendBuild().catch((error) => {
    console.error(error.message);
    process.exitCode = 1;
  });
}

module.exports = { runFrontendBuild, runStep };
