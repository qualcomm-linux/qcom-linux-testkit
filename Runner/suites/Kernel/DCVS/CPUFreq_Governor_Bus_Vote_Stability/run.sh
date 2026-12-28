#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat the governor bus-vote validation (CPUFreq_Governor_Bus_Vote) and
# check function on every iteration plus process count and memory health
# across the run.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_interconnect.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_performance.sh"

TESTNAME="CPUFreq_Governor_Bus_Vote_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=5
SETTLE_MS=300
PARSE_ERR=""
MAX_MEM_DROP_KB=65536
MAX_SUNRECLAIM_KB=""

usage() {
    cat <<EOF2
Usage: $0 [--iterations N] [--settle-ms N] [--max-mem-drop-kb N] [--max-sunreclaim-kb N]

  --iterations N        Runs of the governor vote suite (default $ITERATIONS)
  --settle-ms N         Passed to every run (default $SETTLE_MS)
  --max-mem-drop-kb N   MemAvailable loss between first and last run that
                        FAILs (default $MAX_MEM_DROP_KB), judged between the
                        medians of the early and the last three runs, run 1 is warm-up
  --max-sunreclaim-kb N SUnreclaim growth goal in kB, same medians (default: report only)
EOF2
}

# parse_args <arguments...>
# An invalid option sets PARSE_ERR, reported as FAIL once the result exists.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --iterations|--settle-ms|--max-mem-drop-kb|--max-sunreclaim-kb)
                if [ "$#" -lt 2 ]; then
                    PARSE_ERR="option $1 needs a value"
                    return 0
                fi
                case "$1" in
                    --iterations) ITERATIONS=$2 ;;
                    --settle-ms) SETTLE_MS=$2 ;;
                    --max-sunreclaim-kb) MAX_SUNRECLAIM_KB=$2 ;;
                    *) MAX_MEM_DROP_KB=$2 ;;
                esac
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                PARSE_ERR="unknown argument: $1"
                return 0
                ;;
        esac
    done
}

parse_args "$@"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
CHILD_PID=""
# The child restores the policies from its own trap: forward the signal and wait for it.
trap 'if [ -n "$CHILD_PID" ]; then kill -TERM "$CHILD_PID" 2>/dev/null; wait "$CHILD_PID" 2>/dev/null; fi; test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM
if [ -n "$PARSE_ERR" ]; then
    usage >&2
    test_result_finish FAIL "$TESTNAME FAIL: $PARSE_ERR"
fi
for v in "$ITERATIONS" "$SETTLE_MS" "$MAX_MEM_DROP_KB" ${MAX_SUNRECLAIM_KB:+"$MAX_SUNRECLAIM_KB"}; do
    case "$v" in
        ''|*[!0-9]*) test_result_finish FAIL "$TESTNAME FAIL: numeric options must be integers, got '$v'" ;;
    esac
done
[ "$ITERATIONS" -ge 1 ] || test_result_finish FAIL "$TESTNAME FAIL: --iterations must be at least 1"

CHILD="$SCRIPT_DIR/../CPUFreq_Governor_Bus_Vote/run.sh"
CHILD_RES="$SCRIPT_DIR/../CPUFreq_Governor_Bus_Vote/CPUFreq_Governor_Bus_Vote.res"
[ -f "$CHILD" ] || test_result_finish FAIL "$TESTNAME FAIL: $CHILD is missing, the suites are shipped together"
OUT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory"
log_info "-------------------- Starting $TESTNAME ($ITERATIONS iterations) --------------------"

# mem_kb / task_count: system health counters.
mem_kb() {
    awk '/^MemAvailable:/ { print $2 }' /proc/meminfo
}
task_count() {
    tc_n=0
    for tc_d in /proc/[0-9]*; do
        [ -d "$tc_d" ] && tc_n=$((tc_n + 1))
    done
    echo "$tc_n"
}

m0=$(mem_kb)
t0=$(task_count)
first_bad=""
skipped=0
passed=0
i=1
printf 'iter result mem_available_kb sunreclaim_kb tasks\n' >"$OUT_DIR/iterations.tbl"
while [ "$i" -le "$ITERATIONS" ]; do
    rm -f "$CHILD_RES"
    sh "$CHILD" --settle-ms "$SETTLE_MS" >"$OUT_DIR/iter-$i.log" 2>&1 &
    CHILD_PID=$!
    wait "$CHILD_PID" || :
    CHILD_PID=""
    res=$(awk '{ print $NF }' "$CHILD_RES" 2>/dev/null | head -n 1)
    m=$(mem_kb)
    t=$(task_count)
    su=$(awk '/^SUnreclaim:/ { print $2 }' /proc/meminfo)
    printf '%s %s %s %s %s\n' "$i" "${res:-none}" "${m:-?}" "${su:-?}" "$t" | tee -a "$OUT_DIR/iterations.tbl"
    echo "${m:-0}" >>"$OUT_DIR/mem.txt"
    echo "${su:-0}" >>"$OUT_DIR/sunreclaim.txt"
    case "$res" in
        PASS) passed=$((passed + 1)) ;;
        SKIP)
            skipped=$((skipped + 1))
            if [ "$passed" -gt 0 ] && [ -z "$first_bad" ]; then
                first_bad="iteration $i SKIPped after $passed passing run(s): $(grep -E 'SKIP' "$OUT_DIR/iter-$i.log" | head -n 2 | tr '\n' ' ')"
            fi
            ;;
        *)
            [ -n "$first_bad" ] || first_bad="iteration $i ended ${res:-without a result}: $(grep -E 'FAIL' "$OUT_DIR/iter-$i.log" | head -n 3 | tr '\n' ' ')"
            ;;
    esac
    i=$((i + 1))
done
m1=$(mem_kb)
t1=$(task_count)
log_info "[STAB] MemAvailable $m0 -> $m1 kB, processes $t0 -> $t1"
if [ "$skipped" -eq "$ITERATIONS" ]; then
    test_result_finish SKIP "$TESTNAME SKIP: every run of CPUFreq_Governor_Bus_Vote skipped (no vote provider or no debugfs), see $OUT_DIR/iter-1.log"
fi
if [ -n "$first_bad" ]; then
    test_result_record FAIL "First failing $first_bad, see $OUT_DIR"
else
    test_result_record PASS "$passed of $ITERATIONS governor vote runs passed, $skipped skipped"
fi
# Iteration 1 is the warm-up (caches, first mappings). Compare the median of the
# last three samples with the median of the samples after the warm-up start.
# median_of <file> <first-line> <last-line>
median_of() {
    sed -n "$2,$3p" "$1" | sort -n | awk '{ v[NR] = $1 } END { if (NR) print v[int((NR + 1) / 2)] }'
}
if [ "$ITERATIONS" -ge 4 ]; then
    base_end=$(( (ITERATIONS + 1) / 2 ))
    base_start=2
    [ "$base_end" -ge 2 ] || base_end=2
    last_start=$((ITERATIONS - 2))
    mb=$(median_of "$OUT_DIR/mem.txt" "$base_start" "$base_end")
    ml=$(median_of "$OUT_DIR/mem.txt" "$last_start" "$ITERATIONS")
    sb=$(median_of "$OUT_DIR/sunreclaim.txt" "$base_start" "$base_end")
    sl=$(median_of "$OUT_DIR/sunreclaim.txt" "$last_start" "$ITERATIONS")
    log_info "[STAB] MemAvailable median early $mb kB, late $ml kB; SUnreclaim median early $sb kB, late $sl kB"
    if [ -n "$mb" ] && [ -n "$ml" ] && [ "$((mb - ml))" -gt "$MAX_MEM_DROP_KB" ]; then
        test_result_record FAIL "MemAvailable median fell $((mb - ml)) kB (early $mb, late $ml) over $ITERATIONS runs, above $MAX_MEM_DROP_KB kB"
    else
        test_result_record PASS "MemAvailable median change $((mb - ml)) kB within $MAX_MEM_DROP_KB kB"
    fi
    if [ -n "$MAX_SUNRECLAIM_KB" ] && [ -n "$sb" ] && [ -n "$sl" ] && [ "$((sl - sb))" -gt "$MAX_SUNRECLAIM_KB" ]; then
        test_result_record FAIL "SUnreclaim median grew $((sl - sb)) kB (early $sb, late $sl), above $MAX_SUNRECLAIM_KB kB"
    fi
else
    log_info "[STAB] fewer than 4 iterations: MemAvailable $m0 -> $m1 kB reported, memory trend not judged"
fi
if [ "$((t1 - t0))" -gt 20 ]; then
    test_result_record FAIL "Process count grew from $t0 to $t1 over $ITERATIONS runs"
else
    test_result_record PASS "Process count $t0 -> $t1"
fi
test_result_finish
