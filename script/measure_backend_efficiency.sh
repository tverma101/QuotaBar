#!/usr/bin/env bash
# Repeatable backend measurement. Numbers are machine-specific; compare runs of the same machine.
#
#   script/measure_backend_efficiency.sh
#
# QUOTABAR_BENCH_ROWS and QUOTABAR_BENCH_ITERATIONS tune the synthetic OpenCode scan; the Swift
# pass reads the signed-in profile's own local history in fold-only scope (no network requests).
#
# Claude fresh-process baseline (Rust `ClaudeLogScanner::scan_result`, one process per phase):
#   QUOTABAR_BENCH_CLAUDE_ONLY=1 script/measure_backend_efficiency.sh   # just this section
#   QUOTABAR_SKIP_CLAUDE_BENCH=1 ...                                    # omit this section
# Knobs: QUOTABAR_CLAUDE_BENCH_{DIR,ROWS,FILES,APPEND_ROWS,UNKNOWN_MODEL,KNOWN_MODEL,
# UNKNOWN_EVERY,COLD_REPEATS,WARM_REPEATS}. Fixture + scan store stay well under 500 MiB
# (enforced below). DIR is an optional parent for a fresh run directory.

set -euo pipefail
cd "$(dirname "$0")/.."

CLAUDE_BENCH_CLEANUP_DIR=""

claude_bench_value() {
  # claude_bench_value <file> <key> -> value of key=<value> in the BENCH_CLAUDE line.
  awk -v key="$2" '
    {
      for (i = 1; i <= NF; i++) {
        if ($i ~ "^" key "=") { split($i, pair, "="); print pair[2]; exit }
      }
    }' "$1"
}

claude_bench_median() {
  printf '%s\n' "$@" | sort -n | awk '
    { values[NR] = $1 }
    END {
      if (NR % 2) print values[(NR + 1) / 2]
      else printf "%.2f", (values[NR / 2] + values[NR / 2 + 1]) / 2
    }'
}

claude_bench_min() {
  printf '%s\n' "$@" | sort -n | head -n 1
}

run_claude_scanner_bench() {
  local rows="${QUOTABAR_CLAUDE_BENCH_ROWS:-200000}"
  local files="${QUOTABAR_CLAUDE_BENCH_FILES:-20}"
  local append_rows="${QUOTABAR_CLAUDE_BENCH_APPEND_ROWS:-1000}"
  local unknown_every="${QUOTABAR_CLAUDE_BENCH_UNKNOWN_EVERY:-10}"
  local cold_repeats="${QUOTABAR_CLAUDE_BENCH_COLD_REPEATS:-3}"
  local warm_repeats="${QUOTABAR_CLAUDE_BENCH_WARM_REPEATS:-5}"
  local known_model="${QUOTABAR_CLAUDE_BENCH_KNOWN_MODEL:-claude-sonnet-4}"
  local unknown_model="${QUOTABAR_CLAUDE_BENCH_UNKNOWN_MODEL:-quotabar-bench-unknown-model}"

  local knob
  for knob in "$rows" "$files" "$append_rows" "$unknown_every" "$cold_repeats" "$warm_repeats"; do
    if [[ ! "$knob" =~ ^[0-9]+$ ]]; then
      echo "QUOTABAR_CLAUDE_BENCH_* sizes/repeats must be non-negative integers." >&2
      exit 2
    fi
  done
  if ((cold_repeats < 1 || warm_repeats < 1)); then
    echo "QUOTABAR_CLAUDE_BENCH_COLD_REPEATS and _WARM_REPEATS must be at least 1." >&2
    exit 2
  fi

  local bench_dir="${QUOTABAR_CLAUDE_BENCH_DIR:-}"
  if [[ -n "$bench_dir" ]]; then
    bench_dir="$(mktemp -d "$bench_dir/quotabar-claude-bench.XXXXXXXX")"
  else
    bench_dir="$(mktemp -d -t quotabar-claude-bench)"
    CLAUDE_BENCH_CLEANUP_DIR="$(cd "$bench_dir" && pwd -P)"
    trap 'if [[ -x /usr/bin/trash && -d "$CLAUDE_BENCH_CLEANUP_DIR" && ! -L "$CLAUDE_BENCH_CLEANUP_DIR" ]]; then /usr/bin/trash -s -v "$CLAUDE_BENCH_CLEANUP_DIR" && [[ ! -e "$CLAUDE_BENCH_CLEANUP_DIR" ]]; fi' EXIT
  fi

  export QUOTABAR_CLAUDE_BENCH_DIR="$bench_dir"
  export QUOTABAR_CLAUDE_BENCH_ROWS="$rows"
  export QUOTABAR_CLAUDE_BENCH_FILES="$files"
  export QUOTABAR_CLAUDE_BENCH_APPEND_ROWS="$append_rows"
  export QUOTABAR_CLAUDE_BENCH_UNKNOWN_EVERY="$unknown_every"
  export QUOTABAR_CLAUDE_BENCH_KNOWN_MODEL="$known_model"
  export QUOTABAR_CLAUDE_BENCH_UNKNOWN_MODEL="$unknown_model"

  echo "==> Claude scanner fresh-process baseline (synthetic, offline, serial)"
  echo "Host: $(uname -srm) brand=$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo '?') logical_cpu=$(sysctl -n hw.logicalcpu 2>/dev/null || echo '?') mem_bytes=$(sysctl -n hw.memsize 2>/dev/null || echo '?')"
  echo "Load before: $(uptime)"
  echo "Note: concurrent host load inflates wall_ms. Prefer the median wall time together with user+sys CPU, allocated bytes and max RSS, and repeat on an idle host before drawing conclusions."

  echo "==> Building the efficiency_measure test binary (release)"
  local build_json="$bench_dir/build.json"
  if ! cargo test --release --locked --offline --manifest-path Rust/quotabar-engine/Cargo.toml \
      --test efficiency_measure --no-run --message-format=json \
      >"$build_json" 2>"$bench_dir/build.stderr"; then
    cat "$bench_dir/build.stderr" >&2
    echo "Building the efficiency_measure binary failed." >&2
    exit 1
  fi
  local bin
  bin="$(grep -o '"executable":"[^"]*efficiency_measure[^"]*"' "$build_json" | head -n 1 | sed -E 's/^"executable":"//; s/"$//')"
  if [[ -z "$bin" || ! -x "$bin" ]]; then
    bin="$(find Rust/target/release/deps -maxdepth 1 -type f -name 'efficiency_measure-*' ! -name '*.d' -exec ls -t {} + 2>/dev/null | head -n 1)"
  fi
  if [[ -z "$bin" || ! -x "$bin" ]]; then
    echo "Could not locate the built efficiency_measure binary." >&2
    exit 1
  fi
  echo "Binary: $bin"

  # run_phase <phase> <label>: one fresh process; BENCH_CLAUDE line plus whole-process
  # user/sys CPU and max RSS from macOS /usr/bin/time -l where available.
  run_phase() {
    local phase="$1" label="$2"
    local out="$bench_dir/${label}.out" time_out="$bench_dir/${label}.time"
    echo "--- Claude phase=$phase ($label, fresh process)"
    if [[ "$(uname -s)" == "Darwin" && -x /usr/bin/time ]]; then
      if ! QUOTABAR_CLAUDE_BENCH_PHASE="$phase" /usr/bin/time -l "$bin" \
          measure_claude_scanner_fresh_process --exact --ignored --nocapture --test-threads=1 \
          >"$out" 2>"$time_out"; then
        cat "$out" "$time_out" >&2
        echo "Claude phase=$phase failed." >&2
        exit 1
      fi
      grep 'BENCH_CLAUDE' "$out" || true
      local user_s sys_s rss footprint
      user_s="$(awk '{for (i = 1; i <= NF; i++) if ($i == "user") {print $(i - 1); exit}}' "$time_out")"
      sys_s="$(awk '{for (i = 1; i <= NF; i++) if ($i == "sys") {print $(i - 1); exit}}' "$time_out")"
      rss="$(awk '/maximum resident set size/{print $1; exit}' "$time_out")"
      footprint="$(awk '/peak memory footprint/{print $1; exit}' "$time_out")"
      echo "PROCESS_CLAUDE phase=$phase label=$label user_s=${user_s:-?} sys_s=${sys_s:-?} max_rss_bytes=${rss:-?} peak_footprint_bytes=${footprint:-?} scope=whole-test-process-including-harness-startup"
    else
      if ! QUOTABAR_CLAUDE_BENCH_PHASE="$phase" "$bin" \
          measure_claude_scanner_fresh_process --exact --ignored --nocapture --test-threads=1 \
          >"$out" 2>"$bench_dir/${label}.err"; then
        cat "$out" "$bench_dir/${label}.err" >&2
        echo "Claude phase=$phase failed." >&2
        exit 1
      fi
      grep 'BENCH_CLAUDE' "$out" || true
      echo "PROCESS_CLAUDE phase=$phase label=$label unavailable (needs macOS /usr/bin/time -l)"
    fi
    local total_bytes
    total_bytes="$(( $(du -sk "$bench_dir" | awk '{print $1}') * 1024 ))"
    if [[ "$phase" == "setup" ]]; then
      echo "BENCH_CLAUDE_SIZE total_bytes=$total_bytes limit_bytes=$((500 * 1024 * 1024)) dir=$bench_dir"
    fi
    if ((total_bytes >= 500 * 1024 * 1024)); then
      echo "Claude benchmark reached 500 MiB. Lower the row count or number of cold repeats." >&2
      exit 1
    fi
  }

  run_phase setup setup

  local cold_walls=() cold_allocs=() warm_walls=() warm_allocs=() repeat
  for ((repeat = 1; repeat <= cold_repeats; repeat++)); do
    export QUOTABAR_CLAUDE_BENCH_STORE_SLOT="$repeat"
    run_phase cold "cold-$repeat"
    cold_walls+=("$(claude_bench_value "$bench_dir/cold-$repeat.out" wall_ms)")
    cold_allocs+=("$(claude_bench_value "$bench_dir/cold-$repeat.out" allocated_bytes)")
  done
  for ((repeat = 1; repeat <= warm_repeats; repeat++)); do
    run_phase warm "warm-$repeat"
    warm_walls+=("$(claude_bench_value "$bench_dir/warm-$repeat.out" wall_ms)")
    warm_allocs+=("$(claude_bench_value "$bench_dir/warm-$repeat.out" allocated_bytes)")
  done
  run_phase append append
  run_phase verify verify

  echo "Load after: $(uptime)"
  echo "CLAUDE_BENCH_SUMMARY phase=cold repeats=$cold_repeats wall_ms_median=$(claude_bench_median "${cold_walls[@]}") wall_ms_min=$(claude_bench_min "${cold_walls[@]}") allocated_bytes_median=$(claude_bench_median "${cold_allocs[@]}") rows=$rows files=$files unknown_model=$unknown_model"
  echo "CLAUDE_BENCH_SUMMARY phase=warm repeats=$warm_repeats wall_ms_median=$(claude_bench_median "${warm_walls[@]}") wall_ms_min=$(claude_bench_min "${warm_walls[@]}") allocated_bytes_median=$(claude_bench_median "${warm_allocs[@]}") rows=$rows files=$files unknown_model=$unknown_model"
  echo "CLAUDE_BENCH_SUMMARY phase=append repeats=1 wall_ms=$(claude_bench_value "$bench_dir/append.out" wall_ms) allocated_bytes=$(claude_bench_value "$bench_dir/append.out" allocated_bytes) append_rows=$append_rows"
  echo "CLAUDE_BENCH_SUMMARY phase=verify repeats=1 wall_ms=$(claude_bench_value "$bench_dir/verify.out" wall_ms) allocated_bytes=$(claude_bench_value "$bench_dir/verify.out" allocated_bytes) total_tokens=$(claude_bench_value "$bench_dir/verify.out" total_tokens)"
  echo "Restart correctness: every phase asserts its expected measured totals in-process (cold == warm == expected; verify == expected + append). Compare total_tokens across BENCH_CLAUDE lines above."
  echo "Acceptance for a scanner-speed change: same fixture and host state, median cold and warm wall_ms and allocated_bytes each at most 1/4.5 of the numbers above, append wall_ms likewise, with identical total/known/unknown tokens and unknown-model incompleteness; treat single-run wall deltas under concurrent load as noise, not evidence."
}

if [[ "${QUOTABAR_BENCH_CLAUDE_ONLY:-0}" == "1" ]]; then
  run_claude_scanner_bench
  exit 0
fi

echo "==> Building the Rust static library for the Swift pass (shipping profile)"
RELEASE=1 bash script/build_rust_core.sh >/dev/null

echo "==> Engine: full batch, fold-only batch, 100k-row SQLite scan"
cargo test --release --locked --manifest-path Rust/quotabar-engine/Cargo.toml \
    --test efficiency_measure -- --ignored --nocapture --test-threads=1

echo "==> Core: large C ABI reply and the removed extra copy"
cargo test --release --locked --manifest-path Rust/quotabar-core/Cargo.toml \
    --lib efficiency_measure_tests -- --ignored --nocapture --test-threads=1

if [[ "${QUOTABAR_SKIP_CLAUDE_BENCH:-0}" != "1" ]]; then
  run_claude_scanner_bench
fi

echo "==> Swift: full fold batch through the bridge, decode, and main-actor responsiveness"
QUOTABAR_SWIFT_BACKEND_BENCH=1 swift test --filter BackendEfficiencyTests
