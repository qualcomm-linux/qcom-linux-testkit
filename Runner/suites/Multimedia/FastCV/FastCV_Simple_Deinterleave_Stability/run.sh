#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastcv.sh"
TESTNAME="FastCV_Simple_Deinterleave_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

BINARY=""
ITERATIONS=50
TIMEOUT=60
MAX_MEM_DROP_KB=""
RESULT_DIR="$SCRIPT_DIR/results/$TESTNAME/run-$(date '+%Y%m%d-%H%M%S')-$$"
KERNEL_REGEX="fastrpc|adsprpc|cdsprpc"

# usage
# Print the CLI options. Output: help text on stdout. Returns: 0.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --binary PATH            fastcv_simple_test64 to run, default: PATH lookup" \
        "  --iterations N           sequential runs, default: 50" \
        "  --timeout SECONDS        bound of each run, default: 60" \
        "  --max-mem-drop-kb KB     fail when MemAvailable drops by more, default: report only" \
        "  -h, --help"
}

# parse_args ARG...
# Parse the CLI into the suite globals. Returns: 0, or 2 for invalid input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --binary|--iterations|--timeout|--max-mem-drop-kb)
                [ "$#" -ge 2 ] || { log_error "Missing value for $1"; return 2; }
                case "$1" in
                    --binary) BINARY="$2" ;;
                    --iterations) ITERATIONS="$2" ;;
                    --timeout) TIMEOUT="$2" ;;
                    --max-mem-drop-kb) MAX_MEM_DROP_KB="$2" ;;
                esac
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                log_error "Unknown argument: $1"
                return 2
                ;;
        esac
    done
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
if ! parse_args "$@"; then
    usage >&2
    test_result_finish FAIL "$TESTNAME FAIL: invalid command line, see the usage above"
fi
for value in "$ITERATIONS" "$TIMEOUT"; do
    if ! is_unsigned_number "$value" || [ "$value" -eq 0 ]; then
        test_result_finish FAIL "$TESTNAME FAIL: --iterations and --timeout must be positive integers, iterations=$ITERATIONS timeout=$TIMEOUT"
    fi
done
if [ -n "$MAX_MEM_DROP_KB" ] && ! is_unsigned_number "$MAX_MEM_DROP_KB"; then
    test_result_finish FAIL "$TESTNAME FAIL: --max-mem-drop-kb must be an unsigned integer, got $MAX_MEM_DROP_KB"
fi
if ! mkdir -p "$RESULT_DIR"; then
    test_result_finish FAIL "$TESTNAME FAIL: cannot create evidence directory $RESULT_DIR"
fi

# Seed the clock before the first log line, so every result line carries a
# sane timestamp; durations stay monotonic because NTP can still step it.
ensure_reasonable_clock || log_warn "System clock is still unreasonable, durations stay monotonic"
wait_for_time_sync || log_info "Time sync not confirmed, durations stay monotonic"

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "[FASTCV-STABILITY] policy iterations=$ITERATIONS timeout=${TIMEOUT}s max_mem_drop_kb=${MAX_MEM_DROP_KB:-report-only} evidence=$RESULT_DIR"

fastcv_prepare_runtime_packages fastcv-runtime fastcv-utils
case $? in
    0|2)
        ;;
    *)
        test_result_finish FAIL "FastCV runtime package preparation failed, os=$(pkg_detect_os_id) sets=fastcv-runtime fastcv-utils"
        ;;
esac

fastcv_simple_select_binary "$BINARY" ""
case $? in
    0)
        ;;
    1)
        test_result_finish SKIP "$FASTCV_SIMPLE_REASON"
        ;;
    *)
        test_result_finish FAIL "$FASTCV_SIMPLE_REASON"
        ;;
esac

trap 'bounded_timeout_cancel >/dev/null 2>&1; test_result_finalize FAIL "$TESTNAME FAIL: interrupted"; exit 1' INT TERM

log_info "[FASTCV-KLOG] baseline kernel-log scan: source=dmesg modules=$KERNEL_REGEX, lines already present are not judged"
scan_dmesg_errors "$RESULT_DIR/kernel-before" "$KERNEL_REGEX" "" || true
procs_before=$(fastcv_simple_process_count)
mem_before=$(meminfo_kb MemAvailable || true)
log_info "[FASTCV-STABILITY] baseline processes=$procs_before mem_available_kb=${mem_before:-unreadable}"

failures=0
first_failure=""
iteration=1
: >"$RESULT_DIR/wall_ms.txt"
while [ "$iteration" -le "$ITERATIONS" ]; do
    run_log="$RESULT_DIR/iteration-$iteration.log"
    if fastcv_simple_run_timed "$TIMEOUT" "$run_log" "$FASTCV_SIMPLE_BIN"; then
        verdict=pass
        printf '%s\n' "$FASTCV_SIMPLE_WALL_MS" >>"$RESULT_DIR/wall_ms.txt"
    else
        verdict=fail
        failures=$((failures + 1))
        if [ -z "$first_failure" ]; then
            first_failure="iteration $iteration: $FASTCV_SIMPLE_REASON"
            log_file_with_label "FASTCV-OUTPUT-$iteration" "$run_log" 40
        fi
    fi
    log_info "[FASTCV-STABILITY] iteration=$iteration/$ITERATIONS verdict=$verdict rc=$FASTCV_SIMPLE_RC wall_ms=$FASTCV_SIMPLE_WALL_MS success_markers=$FASTCV_SIMPLE_SUCCESS_COUNT failure_markers=$FASTCV_SIMPLE_FAILURE_COUNT"
    iteration=$((iteration + 1))
done

if stats=$(values_summary_stats 90 <"$RESULT_DIR/wall_ms.txt"); then
    read -r stat_n stat_min stat_median stat_max stat_p90 <<STATS
$stats
STATS
    log_info "[FASTCV-STABILITY] wall_ms passing_runs=$stat_n min=$stat_min median=$stat_median max=$stat_max p90=$stat_p90"
fi

if [ "$failures" -gt 0 ]; then
    test_result_record FAIL "$failures of $ITERATIONS fastcv_simple_test64 runs failed, first at $first_failure"
else
    test_result_record PASS "All $ITERATIONS fastcv_simple_test64 runs reported matching deinterleave results"
fi

procs_after=$(fastcv_simple_process_count)
if [ "$procs_after" -gt "$procs_before" ]; then
    test_result_record FAIL "fastcv_simple_test64 processes left running after the loop, before=$procs_before after=$procs_after"
else
    test_result_record PASS "No fastcv_simple_test64 process was left running, before=$procs_before after=$procs_after"
fi

mem_after=$(meminfo_kb MemAvailable || true)
if [ -n "$mem_before" ] && [ -n "$mem_after" ]; then
    mem_drop=$((mem_before - mem_after))
    log_info "[FASTCV-STABILITY] mem_available_kb before=$mem_before after=$mem_after drop=$mem_drop bound=${MAX_MEM_DROP_KB:-none}"
    if [ -n "$MAX_MEM_DROP_KB" ] && [ "$mem_drop" -gt "$MAX_MEM_DROP_KB" ]; then
        test_result_record FAIL "MemAvailable dropped by ${mem_drop} kB over $ITERATIONS runs, above the ${MAX_MEM_DROP_KB} kB bound"
    fi
elif [ -n "$MAX_MEM_DROP_KB" ]; then
    test_result_record FAIL "MemAvailable is unreadable in /proc/meminfo, the --max-mem-drop-kb bound cannot be checked"
fi

KERNEL_LOG_JOURNAL_FALLBACK=1
export KERNEL_LOG_JOURNAL_FALLBACK
kernel_log_record_new_errors "$RESULT_DIR/kernel-before" "$RESULT_DIR/kernel-after" \
    "$KERNEL_REGEX" "$RESULT_DIR/kernel-new-errors.log" "$ITERATIONS fastcv_simple_test64 runs" || true

test_result_finish
