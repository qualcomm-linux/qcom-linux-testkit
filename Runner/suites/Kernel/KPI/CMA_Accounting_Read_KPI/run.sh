#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# KPI: latency of reading the CMA accounting (/proc/meminfo) measured over
# several samples after a warm-up, reported as median/min/max in microseconds.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
INIT_ENV=""
SEARCH="$SCRIPT_DIR"
while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH")
done
if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    exit 1
fi
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"

TESTNAME="CMA_Accounting_Read_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

MEMINFO="${CMA_MEMINFO:-/proc/meminfo}"
SAMPLES="${SAMPLES:-7}"
READS="${READS:-300}"
MAX_READ_US="${MAX_READ_US:-}"

usage() {
    cat <<EOF2
Usage: $0 [--help]
Environment: SAMPLES (default 7), READS per sample (default 300), MAX_READ_US
(optional goal for the median per-read latency; unset means measure only).
Workload: full in-shell read of /proc/meminfo (which includes the CMA lines; this is the meminfo read cost, not an allocator metric), default build.
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
for v in "$SAMPLES" "$READS"; do
    case "$v" in ''|*[!0-9]*|0) test_result_finish FAIL "SAMPLES/READS '$v' must be positive integers" ;; esac
done
case "$MAX_READ_US" in ''|*[!0-9]*) [ -z "$MAX_READ_US" ] || test_result_finish FAIL "MAX_READ_US '$MAX_READ_US' must be an integer" ;; esac

trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sort; then
    test_result_finish SKIP "Image-provided utilities (awk, grep, sort) are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
if ! grep -q '^CmaTotal:' "$MEMINFO" 2>/dev/null; then
    test_result_finish SKIP "$MEMINFO has no CmaTotal line, so the kernel is built without CONFIG_CMA"
fi
log_info "Workload: $READS full /proc/meminfo reads per sample, $SAMPLES samples, 1 warm-up, source $MEMINFO"

uptime_cs() { awk '{printf "%d\n", $1 * 100}' /proc/uptime; }
one_sample() {
    s_i=0
    s_t0=$(uptime_cs)
    while [ "$s_i" -lt "$READS" ]; do
        while read -r _; do :; done <"$MEMINFO" || return 1
        s_i=$((s_i + 1))
    done
    s_t1=$(uptime_cs)
    # centiseconds -> microseconds per read
    echo $(( (s_t1 - s_t0) * 10000 / READS ))
}

one_sample >/dev/null || test_result_finish FAIL "Warm-up read of $MEMINFO failed"
: >"$OUT_DIR/samples.txt"
n=1
while [ "$n" -le "$SAMPLES" ]; do
    if ! v=$(one_sample); then
        test_result_finish FAIL "Sample $n: reading $MEMINFO failed"
    fi
    echo "$v" >>"$OUT_DIR/samples.txt"
    log_info "sample $n: $v us/read"
    n=$((n + 1))
done
sort -n "$OUT_DIR/samples.txt" >"$OUT_DIR/sorted.txt"
min=$(head -1 "$OUT_DIR/sorted.txt")
max=$(tail -1 "$OUT_DIR/sorted.txt")
med=$(awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}' "$OUT_DIR/sorted.txt")
mkdir -p "$PWD/results"
printf 'metric,unit,median,min,max,samples\nmeminfo_read,us,%s,%s,%s,%s\n' "$med" "$min" "$max" "$SAMPLES" >"$PWD/results/$TESTNAME.csv"
log_info "meminfo_read us: median=$med min=$min max=$max (table: $PWD/results/$TESTNAME.csv)"
if [ -n "$MAX_READ_US" ] && [ "$med" -gt "$MAX_READ_US" ]; then
    test_result_record FAIL "Median read latency $med us exceeds the goal $MAX_READ_US us"
else
    test_result_record PASS "Measured $SAMPLES samples: median $med us, min $min us, max $max us per read"
fi
test_result_finish
