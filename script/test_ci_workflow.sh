#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
workflow_path="${1:-$repo_root/.github/workflows/ci.yml}"
windows_workflow_path="${2:-$repo_root/.github/workflows/windows-ci.yml}"
if [[ $# -gt 2 || ! -f "$workflow_path" || ! -f "$windows_workflow_path" ]]; then
    printf 'QuotaBar CI workflow not found (or too many arguments): %s\n' "$workflow_path" >&2
    exit 1
fi

# Parse YAML rather than grepping comments or retired OpenUsage paths. Ruby and
# its bundled YAML parser are present on the supported macOS CI runner.
ruby - "$workflow_path" "$windows_workflow_path" <<'RUBY'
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
{ "route" => workflow.dig("jobs", "route", "steps"), "check" => steps }.each do |name, job_steps|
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
ladder = steps.index { |step| step["run"] == "bash script/verify_rust_port.sh --after-public-suite" }
require_contract(suite && ladder && suite < ladder,
                 "Rust port ladder must reuse the public suite build without running it again")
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
require_contract(job.dig("env", "QUOTABAR_VERIFY_PARALLEL") == "1",
                 "macOS CI must run independent Rust port stages in parallel")

windows_workflow = YAML.load_file(ARGV.fetch(1))
windows_events = windows_workflow["on"] || windows_workflow[true]
require_contract(windows_events.dig("push", "tags")&.include?("v*"), "Windows CI must run on release tag pushes")
require_contract(windows_events.key?("workflow_dispatch"), "Windows CI must support manual dispatch")
quick_input = windows_events.dig("workflow_dispatch", "inputs", "update_version")
require_contract(quick_input && quick_input["type"] == "string" && quick_input["required"] == false,
                 "Windows quick updates must require an explicit version to publish")
windows_distribution = "github.ref_type == 'tag' || (github.event_name == 'workflow_dispatch' && !inputs.update_version)"
windows_route = windows_workflow.dig("jobs", "route")
windows_job = windows_workflow.dig("jobs", "installer")
publisher = windows_workflow.dig("jobs", "publish-update")
require_contract(windows_route.dig("outputs", "windows") == "${{ steps.changes.outputs.windows }}",
                 "Windows route job must classify Windows changes")
require_contract(windows_route.dig("outputs", "update_version") == "${{ steps.update.outputs.version }}",
                 "installer version must come from the quick update preflight")
require_contract(windows_job["needs"] == "route" &&
                 windows_job["if"] == "${{ !cancelled() && (!inputs.update_version || needs.route.outputs.update_version != '') && (needs.route.result != 'success' || needs.route.outputs.windows != 'false') }}",
                 "installer must honor quick update preflight and ordinary change routing")
require_contract(windows_job["timeout-minutes"] == "${{ (#{windows_distribution}) && 45 || 35 }}",
                 "Windows CI must bound branch and distribution jobs")
%w[CARGO_PROFILE_RELEASE_LTO CARGO_PROFILE_RELEASE_CODEGEN_UNITS].zip(%w[thin 1], %w[off 16]).each do |variable, release, ci|
  value = windows_job.dig("env", variable)
  require_contract(value == "${{ (#{windows_distribution}) && '#{release}' || '#{ci}' }}",
                   "release tags and QA must use the distribution Rust profile and quick updates must use the faster CI profile")
end
require_contract(publisher && publisher["needs"] == %w[route installer] &&
                 publisher["if"] == "github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main' && github.repository == 'tverma101/QuotaBar' && needs.route.outputs.update_version != ''",
                 "publisher must require a successful installer job and a validated dispatch on QuotaBar main")
require_contract(windows_workflow.dig("permissions", "contents") == "read" &&
                 publisher.dig("permissions", "contents") == "write" &&
                 windows_route["permissions"].nil? && windows_job["permissions"].nil?,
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
puts "QuotaBar CI routing and test-suite contracts passed"
RUBY
