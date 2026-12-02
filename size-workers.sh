#!/usr/bin/env bash
# Picks how many parallel test workers to run from the CPU cores AND the
# memory available to this job:
#
#   workers = floor(min((cores - reserved-cpu) / cpu-per-worker,
#                       (memory - reserved-memory) / memory-per-worker))
#
# clamped to [min-workers, max-workers]. See README.md for details.
#
# Inputs come from INPUT_* environment variables (action.yml maps the action
# inputs onto them). Must stay bash 3.2 compatible for macOS: no associative
# arrays, no ${var,,}, no mapfile.
set -euo pipefail

readonly NUM_RE='^([0-9]+([.][0-9]*)?|[.][0-9]+)$'
readonly MEM_RE='^([0-9]+([.][0-9]*)?|[.][0-9]+)[[:space:]]*([A-Za-z]*)$'
readonly INT_RE='^[0-9]+$'
readonly SMALL_INT_RE='^[0-9]{1,9}$'
readonly BYTES_PER_MIB=1048576

# awk helper: print integers without exponent notation, trim decimals.
readonly AWK_FMT='function fmt(x,  s) {
  if (x == int(x)) return sprintf("%.0f", x)
  s = sprintf("%.4f", x); sub(/0+$/, "", s); sub(/[.]$/, "", s); return s
}'

# Escape a message for a GitHub workflow command so user input cannot inject
# extra commands (https://github.com/actions/toolkit/blob/main/packages/core/src/command.ts).
escape_data() {
  local s=$1
  s=${s//%/%25}
  s=${s//$'\r'/%0D}
  s=${s//$'\n'/%0A}
  printf '%s' "$s"
}

fail() {
  echo "::error title=size-workers::$(escape_data "$*")" >&2
  exit 1
}

warn() {
  echo "::warning title=size-workers::$(escape_data "$*")" >&2
}

trim() {
  local s=$1
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# parse_number NAME VALUE -> normalized non-negative decimal
parse_number() {
  local name=$1 value
  value=$(trim "$2")
  [[ $value =~ $NUM_RE ]] || fail "$name must be a non-negative number, got '$2'"
  awk -v v="$value" "$AWK_FMT"' BEGIN { print fmt(v + 0) }'
}

# parse_int NAME VALUE -> non-negative whole number
parse_int() {
  local name=$1 value
  value=$(trim "$2")
  [[ $value =~ $SMALL_INT_RE ]] || fail "$name must be a non-negative whole number, got '$2'"
  echo $((10#$value))
}

# parse_memory NAME VALUE -> MiB. Units are binary: M/MB/Mi/MiB = MiB,
# G/GB/Gi/GiB = GiB, bare number = MiB. Case-insensitive.
parse_memory() {
  local name=$1 value number unit factor
  value=$(trim "$2")
  [[ $value =~ $MEM_RE ]] || fail "$name must be a non-negative amount like 512Mi, 8Gi or 8192, got '$2'"
  number=${BASH_REMATCH[1]}
  unit=$(printf '%s' "${BASH_REMATCH[3]}" | tr '[:upper:]' '[:lower:]')
  case $unit in
    '' | m | mb | mi | mib) factor=1 ;;
    g | gb | gi | gib) factor=1024 ;;
    *) fail "$name has unknown unit '${BASH_REMATCH[3]}' (use Mi, MiB, M, MB, Gi, GiB, G or GB)" ;;
  esac
  awk -v n="$number" -v f="$factor" "$AWK_FMT"' BEGIN { print fmt(n * f) }'
}

is_greater() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'; }

# Group thousands: 31900 -> 31,900; 1536.5 -> 1,536.5
fmt_thousands() {
  local n=$1 int frac="" out=""
  int=${n%%.*}
  if [ "$int" != "$n" ]; then frac=".${n#*.}"; fi
  while [ ${#int} -gt 3 ]; do
    out=",${int: -3}${out}"
    int=${int:0:${#int}-3}
  done
  printf '%s%s%s' "$int" "$out" "$frac"
}

# --- Detection ---------------------------------------------------------------

platform() { echo "${SIZE_WORKERS_PLATFORM:-$(uname -s)}"; }
cgroup_root() { echo "${SIZE_WORKERS_CGROUP_ROOT:-/sys/fs/cgroup}"; }

# nproc respects CPU affinity/cpusets; cgroup v2 cpu.max lowers it further.
linux_cores() {
  local n quota="" period="" cpu_max cgroup_cores
  if [ -n "${SIZE_WORKERS_NPROC:-}" ]; then
    n=$SIZE_WORKERS_NPROC
  elif command -v nproc >/dev/null 2>&1; then
    n=$(nproc)
  else
    n=$(getconf _NPROCESSORS_ONLN)
  fi

  cpu_max="$(cgroup_root)/cpu.max"
  if [ -r "$cpu_max" ]; then
    { read -r quota period _ || true; } <"$cpu_max"
    if [[ $quota =~ $INT_RE && $period =~ $INT_RE ]] && [ "$period" -gt 0 ]; then
      cgroup_cores=$(((quota + period - 1) / period))
      if [ "$cgroup_cores" -lt 1 ]; then cgroup_cores=1; fi
      if [ "$cgroup_cores" -lt "$n" ]; then n=$cgroup_cores; fi
    fi
  fi
  echo "$n"
}

read_first_line() {
  local line=""
  if [ -r "$1" ]; then { read -r line || true; } <"$1"; fi
  echo "$line"
}

# MemTotal, lowered to the cgroup memory limit when one is set.
linux_memory_mib() {
  local meminfo total_kib v2_limit v1_limit
  meminfo="${SIZE_WORKERS_PROC_MEMINFO:-/proc/meminfo}"
  total_kib=$(awk '/^MemTotal:/ { print $2; exit }' "$meminfo" 2>/dev/null || true)
  [[ $total_kib =~ $INT_RE ]] || return 1

  # v2: "max" means unlimited. v1: unlimited is a huge page-aligned number,
  # so only a value below host memory counts as a limit.
  v2_limit=$(read_first_line "$(cgroup_root)/memory.max")
  v1_limit=$(read_first_line "$(cgroup_root)/memory/memory.limit_in_bytes")

  awk -v kib="$total_kib" -v v2="$v2_limit" -v v1="$v1_limit" -v per_mib="$BYTES_PER_MIB" '
    BEGIN {
      mib = kib / 1024
      if (v2 ~ /^[0-9]+$/ && v2 / per_mib < mib) mib = v2 / per_mib
      if (v1 ~ /^[0-9]+$/ && v1 / per_mib < mib) mib = v1 / per_mib
      printf "%.0f\n", int(mib)
    }'
}

bytes_to_mib() {
  local bytes
  bytes=$(trim "$1")
  [[ $bytes =~ $INT_RE ]] || return 1
  awk -v b="$bytes" -v per_mib="$BYTES_PER_MIB" 'BEGIN { printf "%.0f\n", int(b / per_mib) }'
}

detect_cores() {
  if [ -n "${SIZE_WORKERS_CORES:-}" ]; then
    echo "$SIZE_WORKERS_CORES"
    return
  fi
  case "$(platform)" in
    Linux) linux_cores ;;
    Darwin) sysctl -n hw.logicalcpu ;;
    MINGW* | MSYS* | CYGWIN* | Windows_NT) echo "${NUMBER_OF_PROCESSORS:-}" ;;
    *) getconf _NPROCESSORS_ONLN ;;
  esac
}

detect_memory_mib() {
  if [ -n "${SIZE_WORKERS_MEMORY_MIB:-}" ]; then
    echo "$SIZE_WORKERS_MEMORY_MIB"
    return
  fi
  case "$(platform)" in
    Linux) linux_memory_mib ;;
    Darwin) bytes_to_mib "$(sysctl -n hw.memsize)" ;;
    MINGW* | MSYS* | CYGWIN* | Windows_NT)
      bytes_to_mib "$(powershell.exe -NoProfile -NonInteractive -Command \
        '(Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory' | tr -d '\r')"
      ;;
    *) return 1 ;;
  esac
}

# --- Inputs ------------------------------------------------------------------

cpu_per_worker=$(parse_number cpu-per-worker "${INPUT_CPU_PER_WORKER:-1}")
memory_per_worker=$(parse_memory memory-per-worker "${INPUT_MEMORY_PER_WORKER:-0}")
reserved_cpu=$(parse_number reserved-cpu "${INPUT_RESERVED_CPU:-0}")
reserved_memory=$(parse_memory reserved-memory "${INPUT_RESERVED_MEMORY:-0}")
min_workers=$(parse_int min-workers "${INPUT_MIN_WORKERS:-1}")
max_workers=$(parse_int max-workers "${INPUT_MAX_WORKERS:-0}")

is_greater "$cpu_per_worker" 0 || fail "cpu-per-worker must be greater than 0, got '$cpu_per_worker'"
[ "$min_workers" -ge 1 ] || fail "min-workers must be at least 1, got '$min_workers'"
if [ "$max_workers" -gt 0 ] && [ "$max_workers" -lt "$min_workers" ]; then
  fail "max-workers ($max_workers) must be 0 (no cap) or >= min-workers ($min_workers)"
fi

# --- Detect ------------------------------------------------------------------

cores=$(trim "$(detect_cores 2>/dev/null || true)")
[[ $cores =~ $INT_RE ]] && [ "$cores" -ge 1 ] ||
  fail "could not detect CPU cores on $(platform) (got '$cores'); set SIZE_WORKERS_CORES to override"

memory_mib=$(trim "$(detect_memory_mib 2>/dev/null || true)")
if ! [[ $memory_mib =~ $INT_RE ]] || [ "$memory_mib" -lt 1 ]; then
  if is_greater "$memory_per_worker" 0; then
    fail "could not detect memory on $(platform) (got '$memory_mib'); set SIZE_WORKERS_MEMORY_MIB to override"
  fi
  warn "could not detect memory on $(platform); reporting 0 (memory-per-worker is 0, so it is not used)"
  memory_mib=0
fi

# --- Compute -----------------------------------------------------------------

# The epsilon keeps float noise from dropping a worker, e.g. 8 / 0.1 = 79.999...
read -r cpu_workers memory_workers <<EOF
$(awk -v cores="$cores" -v rcpu="$reserved_cpu" -v cpw="$cpu_per_worker" \
  -v mem="$memory_mib" -v rmem="$reserved_memory" -v mpw="$memory_per_worker" '
  function workers(avail, per,  n) { n = int(avail / per + 1e-9); return n < 0 ? 0 : n }
  BEGIN {
    c = workers(cores - rcpu, cpw)
    m = mpw > 0 ? workers(mem - rmem, mpw) : -1
    printf "%.0f %.0f\n", c, m
  }')
EOF

if [ "$memory_workers" -lt 0 ] || [ "$cpu_workers" -le "$memory_workers" ]; then
  count=$cpu_workers
  limited_by=cpu
else
  count=$memory_workers
  limited_by=memory
fi
if [ "$max_workers" -gt 0 ] && [ "$count" -gt "$max_workers" ]; then
  count=$max_workers
  limited_by=max-workers
fi
if [ "$count" -lt "$min_workers" ]; then
  count=$min_workers
  limited_by=min-workers
fi

core_word=cores
if [ "$cores" -eq 1 ]; then core_word=core; fi
cpu_reason="$cores $core_word, $reserved_cpu reserved, $cpu_per_worker per worker: $cpu_workers"
if [ "$memory_workers" -lt 0 ]; then
  memory_reason="$(fmt_thousands "$memory_mib") MiB, no memory bound"
else
  memory_reason="$(fmt_thousands "$memory_mib") MiB, $(fmt_thousands "$reserved_memory") reserved, $(fmt_thousands "$memory_per_worker") per worker: $memory_workers"
fi
reason="$cpu_reason; $memory_reason; count $count (limited by $limited_by)"

# --- Report ------------------------------------------------------------------

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "::notice title=size-workers::$(escape_data "$reason")"
  {
    echo "count=$count"
    echo "cores=$cores"
    echo "memory-mib=$memory_mib"
    echo "limited-by=$limited_by"
    echo "reason=$reason"
  } >>"$GITHUB_OUTPUT"
else
  # Local run: keep stdout machine-readable, notice goes to stderr.
  echo "::notice title=size-workers::$(escape_data "$reason")" >&2
  echo "count=$count"
  echo "cores=$cores"
  echo "memory-mib=$memory_mib"
  echo "limited-by=$limited_by"
  echo "reason=$reason"
fi

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  if [ "$memory_workers" -lt 0 ]; then
    memory_reserved_cell="-"
    memory_per_cell="no bound"
    memory_workers_cell="-"
  else
    memory_reserved_cell="$(fmt_thousands "$reserved_memory") MiB"
    memory_per_cell="$(fmt_thousands "$memory_per_worker") MiB"
    memory_workers_cell=$memory_workers
  fi
  cat >>"$GITHUB_STEP_SUMMARY" <<EOF
### size-workers: $count workers (limited by $limited_by)

| | CPU | Memory |
|---|---:|---:|
| Detected | $cores $core_word | $(fmt_thousands "$memory_mib") MiB |
| Reserved | $reserved_cpu | $memory_reserved_cell |
| Per worker | $cpu_per_worker | $memory_per_cell |
| Workers that fit | $cpu_workers | $memory_workers_cell |

EOF
fi
