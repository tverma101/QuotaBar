#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
workflow_path="${1:-$repo_root/.github/workflows/ci.yml}"
windows_workflow_path="${2:-$repo_root/.github/workflows/windows-ci.yml}"
linux_desktop_workflow_path="${3:-$repo_root/.github/workflows/linux-desktop-ci.yml}"
linux_workflow_path="${4:-$repo_root/.github/workflows/linux-ci.yml}"
if [[ $# -gt 4 || ! -f "$workflow_path" || ! -f "$windows_workflow_path" || ! -f "$linux_workflow_path" || ! -f "$linux_desktop_workflow_path" ]]; then
    printf 'QuotaBar CI workflow not found (or too many arguments): %s\n' "$workflow_path" >&2
    exit 1
fi

# Parse YAML rather than grepping comments or retired OpenUsage paths. Ruby and
# its bundled YAML parser are present on the supported macOS CI runner.
ruby - "$workflow_path" "$windows_workflow_path" "$linux_desktop_workflow_path" "$linux_workflow_path" <<'RUBY'
require "yaml"

path = ARGV.fetch(0)
begin
  workflow = YAML.load_file(path)
rescue StandardError => error
  abort "QuotaBar CI workflow is invalid YAML: #{error.message}"
end

def require_contract(condition, detail)
  abort "QuotaBar CI workflow contract failed: #{detail}" unless condition
end

require_contract(workflow.is_a?(Hash), "expected a YAML mapping")
# Ruby's YAML 1.1 parser may interpret the unquoted `on` as Boolean true.
events = workflow["on"] || workflow[true]
require_contract(events.is_a?(Hash), "push and pull_request event definitions")
%w[push pull_request].each do |event|
  branches = events.dig(event, "branches")
  require_contract(branches.is_a?(Array) && branches.include?("main"), "#{event} must test main")
  %w[paths paths-ignore].each do |filter|
    require_contract(!events.fetch(event).key?(filter), "#{event} must not use #{filter}")
  end
end
require_contract(events.dig("push", "branches").include?("codex/token-accounting-cpu-benchmark"),
                 "push must preserve the benchmark branch")
require_contract(events.key?("workflow_dispatch"), "manual workflow_dispatch trigger")
performance_input = events.dig("workflow_dispatch", "inputs", "performance")
require_contract(performance_input && performance_input["type"] == "boolean" && performance_input["default"] == false,
                 "performance benchmarks must be opt-in on manual dispatch")
require_contract(workflow.dig("permissions", "contents") == "read", "read-only contents permission")

require_contract(workflow.dig("jobs", "route", "outputs", "macos") == "${{ steps.changes.outputs.macos }}",
                 "route job must classify macOS changes")

job = workflow.dig("jobs", "check")
require_contract(job.is_a?(Hash), "check job")
require_contract(job["needs"] == "route", "check job must need the route job")
require_contract(job["name"] == "Build and Test", "required check name must remain Build and Test")
require_contract(job["runs-on"] == "macos-26", "supported macos-26 SDK runner")
require_contract(job["if"] == "${{ !cancelled() && (needs.route.result != 'success' || needs.route.outputs.macos != 'false') }}",
                 "check job must fall back to macOS unless routing explicitly selects false")
steps = job["steps"]
require_contract(steps.is_a?(Array) && !steps.empty?, "check job steps")
rust_job = workflow.dig("jobs", "rust")
require_contract(rust_job.is_a?(Hash) && rust_job["needs"] == "route" && rust_job["if"] == job["if"] &&
                 rust_job["runs-on"] == "macos-26" && rust_job["timeout-minutes"] == 30,
                 "Rust port job must run beside the check job on the same routing")
rust_steps = rust_job["steps"]
scripts_job = workflow.dig("jobs", "scripts")
require_contract(scripts_job.is_a?(Hash) && !scripts_job.key?("if") && !scripts_job.key?("needs") &&
                 scripts_job["runs-on"] == "ubuntu-24.04" &&
                 scripts_job["steps"].any? { |step| step["run"] == "bash script/test_suites.sh --scripts" },
                 "script and workflow checks must run on Linux for every change")
{ "scripts" => scripts_job["steps"], "route" => workflow.dig("jobs", "route", "steps"), "check" => steps, "rust" => rust_steps }.each do |name, job_steps|
  require_contract(job_steps.is_a?(Array) && !job_steps.empty?, "#{name} job steps")
  checkout = job_steps.find { |step| step.is_a?(Hash) && step["uses"].to_s.start_with?("actions/checkout@") }
  require_contract(checkout && checkout.dig("with", "persist-credentials") == false,
                   "#{name} checkout must disable credential persistence")
end

commands = steps.flat_map { |step| step.is_a?(Hash) ? step["run"].to_s.lines : [] }
                .map(&:strip)
                .reject { |line| line.empty? || line.start_with?("#") }
require_contract(commands.include?("bash script/test_suites.sh --build"),
                 "Swift package build and full test-suite driver")
suite = steps.index { |step| step["run"] == "bash script/test_suites.sh --build" }
artifacts = steps.index { |step| step["run"] == "bash script/verify_rust_port.sh --public-artifacts" }
require_contract(suite && artifacts && suite < artifacts,
                 "check job must scan the public artifacts the suite built")
require_contract(rust_steps.any? { |step| step["run"] == "bash script/verify_rust_port.sh --without-public-suite" },
                 "Rust port job must run every other check without running the public suite again")
benchmark_condition = "inputs.performance || github.ref == 'refs/heads/codex/token-accounting-cpu-benchmark'"
%w[CARGO_PROFILE_RELEASE_LTO CARGO_PROFILE_RELEASE_CODEGEN_UNITS].zip(%w[true 1], %w[off 16]).each do |variable, release, ci|
  require_contract(job.dig("env", variable) == "${{ (#{benchmark_condition}) && '#{release}' || '#{ci}' }}",
                   "performance benchmarks must use the production Rust profile")
end
%w[QUOTABAR_PRODUCTION_ACCOUNTING_BENCH=1 script/measure_token_accounting.sh].each do |driver|
  benchmark = steps.find { |step| step["run"].to_s.start_with?(driver) }
  require_contract(benchmark && benchmark["if"] == benchmark_condition,
                   "#{driver} must run only when benchmarking is enabled")
end
require_contract(rust_job.dig("env", "QUOTABAR_VERIFY_PARALLEL") == "1",
                 "macOS CI must run independent Rust port stages in parallel")

linux_desktop = YAML.load_file(ARGV.fetch(2))
linux_desktop_events = linux_desktop["on"] || linux_desktop[true]
%w[push pull_request].each do |event|
  require_contract(linux_desktop_events.dig(event, "branches")&.include?("main"), "Linux desktop #{event} must check main")
  %w[paths paths-ignore].each do |filter|
    require_contract(!linux_desktop_events.fetch(event).key?(filter),
                     "Linux desktop #{event} must classify the complete diff")
  end
end
linux_desktop_job = linux_desktop.dig("jobs", "desktop")
require_contract(linux_desktop.dig("permissions", "contents") == "read" && linux_desktop_job["permissions"].nil?,
                 "Linux desktop CI must stay read-only")
require_contract(linux_desktop_job["needs"] == "route" &&
                 linux_desktop_job["if"] == "${{ !cancelled() && (needs.route.result != 'success' || needs.route.outputs.desktop != 'false') }}",
                 "Linux desktop job must run unless routing explicitly selects false")
linux_desktop["jobs"].each do |name, linux_job|
  checkout = linux_job["steps"].find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
  require_contract(checkout && checkout.dig("with", "persist-credentials") == false,
                   "Linux desktop #{name} checkout must disable credential persistence")
end
linux_desktop_runs = linux_desktop_job["steps"].map { |step| step["run"].to_s.strip }
require_contract(linux_desktop_runs.include?("cargo test --locked --release -p quotabar") &&
                 linux_desktop_runs.any? { |run| run.end_with?("windows/scripts/linux-tray-smoke.py") },
                 "Linux desktop job must run the native app tests and the tray smoke test")

windows_workflow = YAML.load_file(ARGV.fetch(1))
windows_events = windows_workflow["on"] || windows_workflow[true]
require_contract(windows_events.dig("push", "tags")&.include?("v*"), "Windows CI must run on release tag pushes")
require_contract(windows_events.key?("workflow_dispatch"), "Windows CI must support manual dispatch")
quick_input = windows_events.dig("workflow_dispatch", "inputs", "update_version")
require_contract(quick_input && quick_input["type"] == "string" && quick_input["required"] == false,
                 "Windows quick updates must require an explicit version to publish")
windows_distribution = "github.ref_type == 'tag' || (github.event_name == 'workflow_dispatch' && !inputs.update_version)"
windows_condition = "${{ !cancelled() && (!inputs.update_version || needs.route.outputs.update_version != '') && (needs.route.result != 'success' || needs.route.outputs.windows != 'false') }}"
windows_route = windows_workflow.dig("jobs", "route")
windows_frontend_job = windows_workflow.dig("jobs", "frontend")
windows_native_job = windows_workflow.dig("jobs", "native")
windows_job = windows_workflow.dig("jobs", "installer")
upload_job = windows_workflow.dig("jobs", "upload")
publisher = windows_workflow.dig("jobs", "publish-update")
require_contract(windows_route.dig("outputs", "windows") == "${{ steps.changes.outputs.windows }}",
                 "Windows route job must classify Windows changes")
require_contract(windows_route.dig("outputs", "update_version") == "${{ steps.update.outputs.version }}",
                 "installer version must come from the quick update preflight")
require_contract(windows_frontend_job.is_a?(Hash) &&
                 windows_frontend_job["name"] == "Test Windows Frontend and Provider Runtime" &&
                 windows_frontend_job["needs"] == "route" &&
                 windows_frontend_job["if"] == windows_condition &&
                 windows_frontend_job["runs-on"] == "windows-2022" &&
                 windows_frontend_job["timeout-minutes"] == 15,
                 "Windows frontend tests must run in a bounded parallel job")
frontend_checkout = windows_frontend_job["steps"].find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
require_contract(frontend_checkout && frontend_checkout.dig("with", "persist-credentials") == false,
                 "Windows frontend checkout must disable credential persistence")
frontend_runs = windows_frontend_job["steps"].map { |step| step["run"].to_s.strip }
require_contract(frontend_runs.include?("bun run test"),
                 "Windows frontend job must run the frontend and provider tests")
require_contract(windows_job["needs"] == "route" && windows_job["if"] == windows_condition,
                 "installer must honor quick update preflight and ordinary change routing")
require_contract(windows_job["timeout-minutes"] == "${{ (#{windows_distribution}) && 45 || 35 }}",
                 "Windows CI must bound branch and distribution jobs")
%w[CARGO_PROFILE_RELEASE_LTO CARGO_PROFILE_RELEASE_CODEGEN_UNITS].zip(%w[thin 1], %w[off 16]).each do |variable, release, ci|
  expected = "${{ (#{windows_distribution}) && '#{release}' || '#{ci}' }}"
  require_contract([windows_job, windows_native_job].all? { |native| native&.dig("env", variable) == expected },
                   "release tags and QA must use the distribution Rust profile and quick updates must use the faster CI profile")
end
windows_steps = windows_job["steps"]
windows_runs = windows_steps.map { |step| step["run"].to_s.strip }
windows_native_runs = windows_native_job["steps"].map { |step| step["run"].to_s.strip }
require_contract(windows_native_job["needs"] == "route" && windows_native_job["if"] == windows_condition &&
                 windows_native_job["runs-on"] == "windows-2022" &&
                 windows_native_job["timeout-minutes"] == windows_job["timeout-minutes"] &&
                 windows_native_runs.include?("cargo test --locked --release -p quotabar-core -p quotabar-cli"),
                 "Windows CLI and provider runtime tests must run beside the installer build")
shared_fixture_command = "cargo test --locked --release -p quotabar-core --test provider_fixtures --test engine_bridge_fixture"
require_contract(windows_native_runs.include?(shared_fixture_command),
                 "Windows native job must run the shared provider fixture gate")
native_checkout = windows_native_job["steps"].find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
require_contract(native_checkout && native_checkout.dig("with", "persist-credentials") == false,
                 "Windows native checkout must disable credential persistence")
require_contract(!windows_runs.include?("bun run test"),
                 "Windows installer job must leave frontend tests to the parallel frontend job")
build_index = windows_steps.index { |step| step["name"] == "Build x64 Installer" }
require_contract(build_index,
                 "Windows installer job must build the x64 installer")
staging_upload = windows_steps.find { |step| step["uses"].to_s.start_with?("actions/upload-artifact@") }
require_contract(staging_upload && staging_upload.dig("with", "name") == "quotabar-windows-x64-staging" &&
                 staging_upload.dig("with", "if-no-files-found") == "error",
                 "installer must upload only a bounded staging artifact for the gated QA upload")
require_contract(upload_job.is_a?(Hash) &&
                 upload_job["name"] == "Upload Windows QA Installer" &&
                 upload_job["needs"] == %w[route installer frontend native] &&
                 upload_job["if"].to_s.include?("needs.native.result == 'success'") &&
                 upload_job["if"].to_s.include?("needs.frontend.result == 'success'") &&
                 upload_job["if"].to_s.include?("needs.installer.result == 'success'") &&
                 upload_job["if"].to_s.include?("needs.route.outputs.windows != 'false'") &&
                 upload_job["runs-on"] == "ubuntu-24.04" &&
                 upload_job["timeout-minutes"] == 10,
                 "Windows QA installer upload must wait for successful frontend tests and installer build")
upload_download = upload_job["steps"].find { |step| step["uses"].to_s.start_with?("actions/download-artifact@") }
upload_publish = upload_job["steps"].find { |step| step["uses"].to_s.start_with?("actions/upload-artifact@") }
require_contract(upload_download && upload_download.dig("with", "name") == "quotabar-windows-x64-staging" &&
                 upload_publish && upload_publish.dig("with", "name") == "quotabar-windows-x64-qa" &&
                 upload_publish.dig("with", "if-no-files-found") == "error",
                 "Windows QA upload job must publish the staging installer only after both test jobs pass")
require_contract(publisher && publisher["needs"] == %w[route installer frontend native upload] &&
                 publisher["if"] == "github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main' && github.repository == 'tverma101/QuotaBar' && needs.route.outputs.update_version != ''",
                 "publisher must require successful frontend tests, a successful installer build, and a completed QA installer upload on QuotaBar main")
require_contract(windows_workflow.dig("permissions", "contents") == "read" &&
                 publisher.dig("permissions", "contents") == "write" &&
                 windows_route["permissions"].nil? && windows_frontend_job["permissions"].nil? &&
                 windows_native_job["permissions"].nil? &&
                 windows_job["permissions"].nil? && upload_job["permissions"].nil?,
                 "only the publisher may write the Windows update feed")
require_contract(publisher["timeout-minutes"] == 10 && publisher.dig("concurrency", "group") == "update-feed" &&
                 publisher.dig("concurrency", "cancel-in-progress") == false,
                 "publisher must be bounded and share the GitHub release feed's lock")
download = publisher["steps"].find { |step| step["uses"].to_s.start_with?("actions/download-artifact@") }
require_contract(download && download["with"] == {
                   "name" => "quotabar-windows-x64-qa", "path" => "windows-update-artifact"
                 }, "publisher must download only the installer built in the current run")
%w[push pull_request].each do |event|
  require_contract(windows_events.dig(event, "branches")&.include?("main"), "Windows #{event} must check main")
  %w[paths paths-ignore].each do |filter|
    require_contract(!windows_events.fetch(event).key?(filter), "Windows #{event} must classify the complete diff")
  end
end

linux_workflow = YAML.load_file(ARGV.fetch(3))
linux_events = linux_workflow["on"] || linux_workflow[true]
require_contract(linux_events.key?("workflow_dispatch"), "Linux CI must support manual dispatch")
linux_route = linux_workflow.dig("jobs", "route")
linux_job = linux_workflow.dig("jobs", "check")
require_contract(linux_route.dig("outputs", "linux") == "${{ steps.changes.outputs.linux }}",
                 "Linux route job must classify Linux changes")
require_contract(linux_route["steps"].any? { |step| step.is_a?(Hash) && step["run"].to_s.include?('bash script/ci_needs_linux.sh "$base"') },
                 "Linux route job must run the Linux change classifier")
route_checkout = linux_route["steps"].find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
require_contract(route_checkout && route_checkout.dig("with", "fetch-depth") == 2 &&
                 route_checkout.dig("with", "persist-credentials") == false,
                 "Linux route checkout must fetch the PR base and disable credential persistence")
linux_condition = "${{ !cancelled() && (needs.route.result != 'success' || needs.route.outputs.linux != 'false') }}"
require_contract(linux_job.is_a?(Hash) && linux_job["needs"] == "route" && linux_job["if"] == linux_condition &&
                 linux_job["runs-on"] == "ubuntu-24.04" && linux_job["timeout-minutes"] == 30,
                 "Linux CLI job must run on ubuntu-24.04 with change routing and a time bound")
linux_steps = linux_job["steps"]
linux_checkout = linux_steps.find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
require_contract(linux_checkout && linux_checkout.dig("with", "persist-credentials") == false,
                 "Linux checkout must disable credential persistence")
linux_runs = linux_steps.map { |step| step["run"].to_s }
require_contract(linux_runs.any? { |run| run.include?("libdbus-1-dev") && run.include?("cmake") },
                 "Linux CLI job must install the native build dependencies")
cli_test = linux_steps.find { |step| step["run"].to_s.strip == "cargo test --locked --release -p quotabar-core -p quotabar-cli" }
require_contract(cli_test && cli_test["working-directory"] == "windows",
                 "Linux CLI job must run the same native CLI and provider runtime tests as Windows CI in windows")
require_contract(linux_runs.any? { |run| run.strip == "cargo test --locked --release --workspace --manifest-path Rust/Cargo.toml" },
                 "Linux CLI job must run the full Rust workspace suite")
require_contract(linux_runs.any? { |run| run.strip == "cargo test --locked --release -p quotabar-core --test provider_fixtures --test engine_bridge_fixture" },
                 "Linux CLI job must run the shared provider fixture gate")
%w[push pull_request].each do |event|
  require_contract(linux_events.dig(event, "branches")&.include?("main"), "Linux #{event} must check main")
  %w[paths paths-ignore].each do |filter|
    require_contract(!linux_events.fetch(event).key?(filter), "Linux #{event} must classify the complete diff")
  end
end
puts "QuotaBar CI routing and test-suite contracts passed"
RUBY
