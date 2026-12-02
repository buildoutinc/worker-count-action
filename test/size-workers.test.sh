#!/usr/bin/env bash
# Dependency-free tests for size-workers.sh. Run: bash test/size-workers.test.sh
# The script under test runs with the same bash as this runner, so
# `/bin/bash test/size-workers.test.sh` on macOS exercises bash 3.2.
set -euo pipefail

TEST_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$TEST_DIR/../size-workers.sh"
BASH_BIN=${BASH:-bash}

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/size-workers-test.XXXXXX")
trap 'rm -rf "$WORK_DIR"' EXIT

passed=0
failed=0
current=""

# Results of the last run_sw call.
OUT=""
ERR=""
STATUS=0

# run_sw [VAR=value ...] - run the script in a clean environment so the
# caller's GITHUB_OUTPUT, INPUT_* or SIZE_WORKERS_* variables cannot leak in.
run_sw() {
  local out_file="$WORK_DIR/stdout" err_file="$WORK_DIR/stderr"
  STATUS=0
  env -i PATH="$PATH" HOME="${HOME:-/}" "$@" "$BASH_BIN" "$SCRIPT" >"$out_file" 2>"$err_file" || STATUS=$?
  OUT=$(cat "$out_file")
  ERR=$(cat "$err_file")
}

# Shorthand: run with fixed cores/memory plus extra settings.
run_fixed() {
  local cores=$1 memory=$2
  shift 2
  run_sw SIZE_WORKERS_CORES="$cores" SIZE_WORKERS_MEMORY_MIB="$memory" "$@"
}

output() {
  # output KEY -> value printed by the last run (key=value on stdout)
  printf '%s\n' "$OUT" | awk -v k="$1" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }'
}

pass() { passed=$((passed + 1)); }

fail_test() {
  failed=$((failed + 1))
  echo "FAIL: $current: $*"
  echo "  status: $STATUS"
  echo "  stdout: $(printf '%s' "$OUT" | tr '\n' '|')"
  echo "  stderr: $(printf '%s' "$ERR" | tr '\n' '|')"
}

test_case() { current=$1; }

expect_ok() {
  if [ "$STATUS" -ne 0 ]; then
    fail_test "expected exit 0"
    return 1
  fi
}

expect_output() {
  local key=$1 want=$2 got
  expect_ok || return 0
  got=$(output "$key")
  if [ "$got" = "$want" ]; then pass; else fail_test "$key: want '$want', got '$got'"; fi
}

expect_error() {
  local fragment=$1
  if [ "$STATUS" -ne 1 ]; then
    fail_test "expected exit 1"
  elif [[ $ERR != *"::error"* ]]; then
    fail_test "expected ::error:: on stderr"
  elif [[ $ERR != *"$fragment"* ]]; then
    fail_test "expected stderr to mention '$fragment'"
  else
    pass
  fi
}

expect_contains() {
  local haystack=$1 needle=$2 label=$3
  if [[ $haystack == *"$needle"* ]]; then pass; else fail_test "$label: missing '$needle'"; fi
}

# --- CPU / memory bounds -------------------------------------------------------

test_case "cpu-bound"
run_fixed 8 32000 INPUT_MEMORY_PER_WORKER=2Gi
expect_output count 8
expect_output limited-by cpu
expect_output cores 8
expect_output memory-mib 32000

test_case "memory-bound with reserved cpu and memory"
run_fixed 16 31900 INPUT_CPU_PER_WORKER=2 INPUT_RESERVED_CPU=2 \
  INPUT_MEMORY_PER_WORKER=8Gi INPUT_RESERVED_MEMORY=6Gi
expect_output count 3
expect_output limited-by memory
expect_output reason "16 cores, 2 reserved, 2 per worker: 7; 31,900 MiB, 6,144 reserved, 8,192 per worker: 3; count 3 (limited by memory)"

test_case "tie goes to cpu"
run_fixed 4 4096 INPUT_MEMORY_PER_WORKER=1Gi
expect_output count 4
expect_output limited-by cpu

test_case "reserved cpu"
run_fixed 8 64000 INPUT_RESERVED_CPU=3
expect_output count 5

test_case "reserved memory"
run_fixed 32 16384 INPUT_MEMORY_PER_WORKER=2Gi INPUT_RESERVED_MEMORY=4096
expect_output count 6
expect_output limited-by memory

test_case "memory-per-worker 0 disables the memory bound"
run_fixed 16 1024 INPUT_MEMORY_PER_WORKER=0
expect_output count 16
expect_output limited-by cpu
expect_contains "$(output reason)" "1,024 MiB, no memory bound" reason

test_case "memory-per-worker 0Gi also disables the memory bound"
run_fixed 16 1024 INPUT_MEMORY_PER_WORKER=0Gi INPUT_RESERVED_MEMORY=8Gi
expect_output count 16

test_case "single core wording"
run_fixed 1 4096
expect_output count 1
expect_contains "$(output reason)" "1 core, 0 reserved" reason

# --- Decimals -------------------------------------------------------------------

test_case "cpu-per-worker 0.5 gives two workers per core"
run_fixed 4 64000 INPUT_CPU_PER_WORKER=0.5
expect_output count 8

test_case "cpu-per-worker 0.1"
run_fixed 8 64000 INPUT_CPU_PER_WORKER=0.1
expect_output count 80

test_case "float noise does not drop a worker ((4 - 1.1) / 0.1 = 28.999...)"
run_fixed 4 64000 INPUT_RESERVED_CPU=1.1 INPUT_CPU_PER_WORKER=0.1
expect_output count 29

test_case "cpu-per-worker with leading dot"
run_fixed 2 64000 INPUT_CPU_PER_WORKER=.5
expect_output count 4

test_case "fractional reserved cpu"
run_fixed 4 64000 INPUT_RESERVED_CPU=1.5
expect_output count 2
expect_contains "$(output reason)" "1.5 reserved" reason

test_case "fractional memory per worker"
run_fixed 64 10240 INPUT_MEMORY_PER_WORKER=1.5Gi
expect_output count 6

test_case "inputs with surrounding whitespace"
run_fixed 8 64000 "INPUT_CPU_PER_WORKER= 2 " "INPUT_MEMORY_PER_WORKER= 4 Gi "
expect_output count 4

# --- Units ----------------------------------------------------------------------

# 4095 MiB of memory: binary units give 3 workers of 1 GiB; a decimal (1000)
# multiplier would wrongly give 4.
for unit_case in 1024:3 1024Mi:3 1024MiB:3 1024M:3 1024MB:3 1024mib:3 \
  1Gi:3 1GiB:3 1G:3 1GB:3 1gi:3 1gb:3 0.5Gi:7 2048:1 1000:4; do
  value=${unit_case%%:*}
  want=${unit_case##*:}
  test_case "memory-per-worker unit $value"
  run_fixed 64 4095 INPUT_MEMORY_PER_WORKER="$value"
  expect_output count "$want"
done

test_case "reserved-memory accepts units"
run_fixed 64 4096 INPUT_MEMORY_PER_WORKER=1Gi INPUT_RESERVED_MEMORY=2GB
expect_output count 2

# --- Clamps ---------------------------------------------------------------------

test_case "min clamp when reservations exceed capacity"
run_fixed 2 64000 INPUT_RESERVED_CPU=4
expect_output count 1
expect_output limited-by min-workers
expect_contains "$(output reason)" "per worker: 0" reason

test_case "min-workers raises the count"
run_fixed 2 64000 INPUT_MIN_WORKERS=3
expect_output count 3
expect_output limited-by min-workers

test_case "max clamp"
run_fixed 64 512000 INPUT_MAX_WORKERS=8
expect_output count 8
expect_output limited-by max-workers

test_case "max equal to computed count is not reported as the limit"
run_fixed 8 64000 INPUT_MAX_WORKERS=8
expect_output count 8
expect_output limited-by cpu

test_case "max-workers 0 means no cap"
run_fixed 96 512000 INPUT_MAX_WORKERS=0
expect_output count 96

# --- Linux detection via fixtures -------------------------------------------------

meminfo="$WORK_DIR/meminfo"
cat >"$meminfo" <<'EOF'
MemTotal:       32665516 kB
MemFree:         1234567 kB
MemAvailable:   20000000 kB
EOF
# 32665516 kB / 1024 = 31899.9 -> 31899 MiB

new_cgroup() {
  local dir="$WORK_DIR/cgroup-$1"
  mkdir -p "$dir/memory"
  echo "$dir"
}

run_linux() {
  local root=$1
  shift
  run_sw SIZE_WORKERS_PLATFORM=Linux SIZE_WORKERS_NPROC=8 \
    SIZE_WORKERS_PROC_MEMINFO="$meminfo" SIZE_WORKERS_CGROUP_ROOT="$root" "$@"
}

test_case "linux: no cgroup files uses nproc and MemTotal"
root=$(new_cgroup none)
run_linux "$root"
expect_output cores 8
expect_output memory-mib 31899

test_case "linux: cgroup v2 cpu.max quota lowers cores"
root=$(new_cgroup v2-cpu)
echo "200000 100000" >"$root/cpu.max"
run_linux "$root"
expect_output cores 2

test_case "linux: cgroup v2 cpu.max rounds a partial core up"
root=$(new_cgroup v2-cpu-partial)
echo "150000 100000" >"$root/cpu.max"
run_linux "$root"
expect_output cores 2

test_case "linux: cgroup v2 cpu.max below one core rounds to 1"
root=$(new_cgroup v2-cpu-tiny)
echo "50000 100000" >"$root/cpu.max"
run_linux "$root"
expect_output cores 1

test_case "linux: cgroup v2 cpu.max 'max' keeps nproc"
root=$(new_cgroup v2-cpu-max)
echo "max 100000" >"$root/cpu.max"
run_linux "$root"
expect_output cores 8

test_case "linux: cgroup v2 cpu.max above nproc is capped by nproc"
root=$(new_cgroup v2-cpu-big)
echo "1600000 100000" >"$root/cpu.max"
run_linux "$root"
expect_output cores 8

test_case "linux: cgroup v2 memory.max lowers memory"
root=$(new_cgroup v2-mem)
echo "4294967296" >"$root/memory.max"
run_linux "$root"
expect_output memory-mib 4096

test_case "linux: cgroup v2 memory.max 'max' keeps MemTotal"
root=$(new_cgroup v2-mem-max)
echo "max" >"$root/memory.max"
run_linux "$root"
expect_output memory-mib 31899

test_case "linux: cgroup v2 memory.max above MemTotal keeps MemTotal"
root=$(new_cgroup v2-mem-big)
echo "68719476736" >"$root/memory.max"
run_linux "$root"
expect_output memory-mib 31899

test_case "linux: cgroup v1 limit below host memory is used"
root=$(new_cgroup v1-mem)
echo "2147483648" >"$root/memory/memory.limit_in_bytes"
run_linux "$root"
expect_output memory-mib 2048

test_case "linux: cgroup v1 'unlimited' sentinel keeps MemTotal"
root=$(new_cgroup v1-mem-unlimited)
echo "9223372036854771712" >"$root/memory/memory.limit_in_bytes"
run_linux "$root"
expect_output memory-mib 31899

test_case "linux: cgroup limits drive the worker count"
root=$(new_cgroup v2-both)
echo "400000 100000" >"$root/cpu.max"
echo "8589934592" >"$root/memory.max"
run_linux "$root" INPUT_MEMORY_PER_WORKER=3Gi
expect_output count 2
expect_output limited-by memory

test_case "linux: unreadable meminfo fails when memory is needed"
root=$(new_cgroup no-meminfo)
run_sw SIZE_WORKERS_PLATFORM=Linux SIZE_WORKERS_NPROC=8 \
  SIZE_WORKERS_PROC_MEMINFO="$WORK_DIR/missing" SIZE_WORKERS_CGROUP_ROOT="$root" \
  INPUT_MEMORY_PER_WORKER=1Gi
expect_error "could not detect memory"

test_case "linux: unreadable meminfo only warns when memory is unused"
run_sw SIZE_WORKERS_PLATFORM=Linux SIZE_WORKERS_NPROC=8 \
  SIZE_WORKERS_PROC_MEMINFO="$WORK_DIR/missing" SIZE_WORKERS_CGROUP_ROOT="$root"
expect_output count 8
expect_output memory-mib 0
expect_contains "$ERR" "::warning" stderr

# --- Invalid input ----------------------------------------------------------------

test_case "non-numeric cpu-per-worker"
run_fixed 8 64000 INPUT_CPU_PER_WORKER=abc
expect_error "cpu-per-worker must be a non-negative number"

test_case "negative cpu-per-worker"
run_fixed 8 64000 INPUT_CPU_PER_WORKER=-1
expect_error "cpu-per-worker must be a non-negative number"

test_case "zero cpu-per-worker"
run_fixed 8 64000 INPUT_CPU_PER_WORKER=0
expect_error "cpu-per-worker must be greater than 0"

test_case "negative reserved-cpu"
run_fixed 8 64000 INPUT_RESERVED_CPU=-2
expect_error "reserved-cpu must be a non-negative number"

test_case "unknown memory unit"
run_fixed 8 64000 INPUT_MEMORY_PER_WORKER=2Ti
expect_error "unknown unit 'Ti'"

test_case "kilobyte unit is rejected"
run_fixed 8 64000 INPUT_RESERVED_MEMORY=512K
expect_error "reserved-memory has unknown unit"

test_case "negative memory"
run_fixed 8 64000 INPUT_MEMORY_PER_WORKER=-1Gi
expect_error "memory-per-worker must be a non-negative amount"

test_case "garbage memory"
run_fixed 8 64000 INPUT_MEMORY_PER_WORKER="lots"
expect_error "memory-per-worker must be a non-negative amount"

test_case "non-integer min-workers"
run_fixed 8 64000 INPUT_MIN_WORKERS=1.5
expect_error "min-workers must be a non-negative whole number"

test_case "zero min-workers"
run_fixed 8 64000 INPUT_MIN_WORKERS=0
expect_error "min-workers must be at least 1"

test_case "negative max-workers"
run_fixed 8 64000 INPUT_MAX_WORKERS=-4
expect_error "max-workers must be a non-negative whole number"

test_case "max below min"
run_fixed 8 64000 INPUT_MIN_WORKERS=4 INPUT_MAX_WORKERS=2
expect_error "max-workers (2) must be 0 (no cap) or >= min-workers (4)"

test_case "bad SIZE_WORKERS_CORES override"
run_fixed abc 64000
expect_error "could not detect CPU cores"

test_case "error message escapes workflow-command injection"
run_fixed 8 64000 INPUT_CPU_PER_WORKER=$'1\n::warning::injected'
expect_error "%0A::warning::injected"

# --- Output files -------------------------------------------------------------------

test_case "writes GITHUB_OUTPUT and GITHUB_STEP_SUMMARY when set"
gh_output="$WORK_DIR/github_output"
gh_summary="$WORK_DIR/github_summary"
echo "existing=1" >"$gh_output"
: >"$gh_summary"
run_fixed 16 31900 INPUT_CPU_PER_WORKER=2 INPUT_RESERVED_CPU=2 \
  INPUT_MEMORY_PER_WORKER=8Gi INPUT_RESERVED_MEMORY=6Gi \
  GITHUB_OUTPUT="$gh_output" GITHUB_STEP_SUMMARY="$gh_summary"
if expect_ok; then
  pass
  file=$(cat "$gh_output")
  expect_contains "$file" "existing=1" "GITHUB_OUTPUT keeps existing lines"
  expect_contains "$file" $'\ncount=3\n' GITHUB_OUTPUT
  expect_contains "$file" $'\ncores=16\n' GITHUB_OUTPUT
  expect_contains "$file" $'\nmemory-mib=31900\n' GITHUB_OUTPUT
  expect_contains "$file" $'\nlimited-by=memory\n' GITHUB_OUTPUT
  expect_contains "$file" "reason=16 cores, 2 reserved" GITHUB_OUTPUT
  summary=$(cat "$gh_summary")
  expect_contains "$summary" "### size-workers: 3 workers (limited by memory)" summary
  expect_contains "$summary" "| Detected | 16 cores | 31,900 MiB |" summary
  expect_contains "$summary" "| Workers that fit | 7 | 3 |" summary
  expect_contains "$OUT" "::notice title=size-workers::16 cores" stdout
  if [[ $OUT == *"count="* ]]; then fail_test "stdout should not carry key=value lines"; else pass; fi
fi

test_case "local run prints key=value to stdout and notice to stderr"
run_fixed 4 8192
expect_output count 4
expect_contains "$ERR" "::notice" stderr
if [[ $OUT == *"::notice"* ]]; then fail_test "notice should not be on stdout"; else pass; fi

# --------------------------------------------------------------------------------------

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
