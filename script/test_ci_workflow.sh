#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
workflow_path="${1:-$repo_root/.github/workflows/ci.yml}"
if [[ $# -gt 1 || ! -f "$workflow_path" ]]; then
    printf 'QuotaBar CI workflow not found (or too many arguments): %s\n' "$workflow_path" >&2
    exit 1
fi

# Parse YAML rather than grepping comments or retired OpenUsage paths. Ruby and
# its bundled YAML parser are present on the supported macOS CI runner.
ruby - "$workflow_path" <<'RUBY'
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
puts "QuotaBar CI routing and test-suite contracts passed"
RUBY
