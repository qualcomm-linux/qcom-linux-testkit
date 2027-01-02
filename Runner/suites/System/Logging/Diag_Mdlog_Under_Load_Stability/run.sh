#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Stability: diag_mdlog logging test_diag traffic under CPU, memory and
# storage load for a bounded duration; the output must grow in every
# window, a window without growth is a logging gap. libdiag writes in
# 140 KB blocks. The traffic is test_diag -s 2 (log packets only), with a
# pause of 2 s per iteration after each run, so it averages about 85 log
# packets per second, below the about 128 diag_mdlog writes, and the
# diag-router queue stays bounded. A block (about 270 records) takes one
# or two runs. test_diag runs at nice -10, so the load does not starve the
# traffic; diag-router and diag_mdlog keep their own priority.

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
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_diag.sh"

TESTNAME="Diag_Mdlog_Under_Load_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

DURATION=120
WINDOW_SECONDS=10
BASELINE_WINDOWS=3
TRAFFIC_ITERATIONS=1
STOP_TIMEOUT=10
KEEP_LOGS=0

usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --duration S            Seconds of logging under load, 10-3600, default: 120" \
        "  --window-seconds S      Growth window length, 10-60, default: 10" \
        "  --baseline-windows N    Windows logged before the load starts, 1-20, default: 3" \
        "  --traffic-iterations N  test_diag -i value per traffic run, 1-2, default: 1" \
        "  --stop-timeout S        Seconds diag_mdlog gets to exit on SIGINT, 1-120, default: 10" \
        "  --keep-logs 0|1         Keep the diag output, default: 0" \
        "  -h, --help"
}

PARSE_ERROR=""
while [ "$#" -gt 0 ] && [ -z "$PARSE_ERROR" ]; do
    case "$1" in
        --duration|--window-seconds|--baseline-windows|--traffic-iterations|--stop-timeout|--keep-logs)
            if [ "$#" -lt 2 ]; then
                PARSE_ERROR="$1 needs a value"
                break
            fi
            case "$1" in
                --duration) DURATION=$2 ;;
                --window-seconds) WINDOW_SECONDS=$2 ;;
                --baseline-windows) BASELINE_WINDOWS=$2 ;;
                --traffic-iterations) TRAFFIC_ITERATIONS=$2 ;;
                --stop-timeout) STOP_TIMEOUT=$2 ;;
                --keep-logs) KEEP_LOGS=$2 ;;
            esac
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            PARSE_ERROR="Unknown argument: $1"
            ;;
    esac
done

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
if [ -n "$PARSE_ERROR" ]; then
    usage >&2
    test_result_finish FAIL "$TESTNAME FAIL: $PARSE_ERROR, see --help"
fi
is_decimal_in_range "$DURATION" 10 3600 || test_result_finish FAIL "$TESTNAME FAIL: --duration must be an integer from 10 to 3600, got '$DURATION'"
# libdiag writes in 140 KB blocks, about one every 3 s at the paced
# traffic and up to about 6.5 s apart, so a shorter window can see no
# growth while logging works.
is_decimal_in_range "$WINDOW_SECONDS" 10 60 || test_result_finish FAIL "$TESTNAME FAIL: --window-seconds must be an integer from 10 to 60 (libdiag writes 140 KB blocks up to about 6.5 s apart at the paced traffic), got '$WINDOW_SECONDS'"
is_decimal_in_range "$BASELINE_WINDOWS" 1 20 || test_result_finish FAIL "$TESTNAME FAIL: --baseline-windows must be an integer from 1 to 20, got '$BASELINE_WINDOWS'"
# A run of N iterations and its pause take about 3N s, and a block can
# need two runs, which must stay inside the 10 s shortest window.
is_decimal_in_range "$TRAFFIC_ITERATIONS" 1 2 || test_result_finish FAIL "$TESTNAME FAIL: --traffic-iterations must be 1 or 2 (a run and its pause take about 3 s per iteration, and a 140 KB block can need two runs), got '$TRAFFIC_ITERATIONS'"
# One run sends for about N s; the pause keeps the average send rate at
# about two thirds of the diag_mdlog write rate.
TRAFFIC_PAUSE=$((TRAFFIC_ITERATIONS * 2))
is_decimal_in_range "$STOP_TIMEOUT" 1 120 || test_result_finish FAIL "$TESTNAME FAIL: --stop-timeout must be an integer from 1 to 120, got '$STOP_TIMEOUT'"
case "$KEEP_LOGS" in
    0|1) ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: --keep-logs must be 0 or 1, got '$KEEP_LOGS'" ;;
esac
[ "$WINDOW_SECONDS" -lt "$DURATION" ] ||
    test_result_finish FAIL "$TESTNAME FAIL: --window-seconds ($WINDOW_SECONDS) must be below --duration ($DURATION)"

RESULT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory below $SCRIPT_DIR/results"
chmod 0755 "$RESULT_DIR" 2>/dev/null || true
MASK_FILE="$RESULT_DIR/all_masks.cfg"
TRAFFIC_LOG="$RESULT_DIR/test_diag.log"
ROUTER_LOG="$RESULT_DIR/diag_router.log"
OUT_ROOT="$RESULT_DIR/diag"
MDLOG_LOG="$RESULT_DIR/diag_mdlog.log"
LOAD_DIR="$RESULT_DIR/load"
MDLOG_PID=""
ROUTER_PID=""
ROUTER_OWNED=0
TRAFFIC_STARTED=0
LOAD_STARTED=0

cleanup() {
    if [ "$LOAD_STARTED" = 1 ]; then
        mixed_load_stop
        LOAD_STARTED=0
    fi
    if [ -n "$MDLOG_PID" ]; then
        diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT" || true
        MDLOG_PID=""
    fi
    if [ "$TRAFFIC_STARTED" = 1 ]; then
        diag_traffic_loop_stop "$TRAFFIC_LOG" || true
        TRAFFIC_STARTED=0
    fi
    if [ "$ROUTER_OWNED" = 1 ]; then
        diag_stop_router_pid "$ROUTER_PID" "$STOP_TIMEOUT" || true
        ROUTER_OWNED=0
    fi
    rm -rf "$LOAD_DIR"
    [ "$KEEP_LOGS" = 1 ] || rm -rf "$OUT_ROOT"
    return 0
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted by a signal"' HUP INT TERM

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
LOAD_WINDOWS=$((DURATION / WINDOW_SECONDS))
log_info "[DUL-POLICY] duration=${DURATION}s window=${WINDOW_SECONDS}s load_windows=$LOAD_WINDOWS baseline_windows=$BASELINE_WINDOWS traffic_iterations=$TRAFFIC_ITERATIONS traffic_pause=${TRAFFIC_PAUSE}s traffic_nice=-10 evidence=$RESULT_DIR"
diag_mdlog_preflight test_diag
case $? in
    0) ;;
    2) test_result_finish SKIP "$TESTNAME SKIP: $DIAG_PREFLIGHT_REASON" ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: $DIAG_PREFLIGHT_REASON" ;;
esac
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep find wc dmesg dd; then
    test_result_finish SKIP "$TESTNAME SKIP: the run needs image-provided awk, grep, find, wc, dmesg and dd"
fi
ensure_reasonable_clock || log_warn "The system clock could not be seeded, durations use the monotonic clock"
wait_for_time_sync 30 || log_warn "The clock is not synchronized, durations use the monotonic clock"
log_info "[DUL-TOOL] diag_mdlog=$DIAG_MDLOG_PATH test_diag=$(command -v test_diag) stress-ng=$(command -v stress-ng || echo none) cpus=$(online_cpu_count) kernel=$(uname -r)"
diag_router_acquire "$ROUTER_LOG"
case $? in
    0)
        ROUTER_PID=$DIAG_ROUTER_PID
        ROUTER_OWNED=$DIAG_ROUTER_OWNED
        log_info "[DUL-ROUTER] diag-router pid=$ROUTER_PID owned=$ROUTER_OWNED"
        ;;
    2) test_result_finish FAIL "$TESTNAME FAIL: diag-router is neither running nor installed; libdiag RDEPENDS on diag-router, so the image misses it" ;;
    *)
        log_file_with_label diag-router "$ROUTER_LOG" 40
        test_result_finish FAIL "$TESTNAME FAIL: the diag-router this run started exited within 5 s, see its output above"
        ;;
esac
diag_write_mask_file "$MASK_FILE" all ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot write the mask file $MASK_FILE"
CRASH_BASE=$(diag_crash_evidence "$RESULT_DIR/crash_before.txt") ||
    test_result_finish FAIL "$TESTNAME FAIL: neither the kernel log nor the journal is readable, a crash of a DIAG process could not be detected"
KMARK=$(kernel_log_mark) || test_result_finish FAIL "$TESTNAME FAIL: the kernel log is unreadable"

# Large files and count, so no rotation deletes bytes during the windows.
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_SIZE=200
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_COUNT=20
diag_start_mdlog_session normal "$OUT_ROOT" "$MDLOG_LOG" -f "$MASK_FILE" ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot prepare $OUT_ROOT"
MDLOG_PID=$DIAG_LAST_PID
diag_traffic_loop_start "$TRAFFIC_LOG" "$TRAFFIC_ITERATIONS" 2 "$TRAFFIC_PAUSE" -10 ||
    test_result_finish FAIL "$TESTNAME FAIL: the test_diag traffic loop exited at once, see $TRAFFIC_LOG"
TRAFFIC_STARTED=1
diag_wait_output_growth "$OUT_ROOT" 0 30 "$MDLOG_PID"
g_rc=$?
# The router first, so a diag_mdlog exit or stall it caused is not blamed
# on diag_mdlog.
if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
    ROUTER_PID=""
    ROUTER_OWNED=0
    test_result_finish FAIL "$TESTNAME FAIL: $DIAG_ROUTER_GONE before the first diag_mdlog output, see its output above"
fi
case $g_rc in
    0) log_info "[DUL-START] first output after ${DIAG_GROWTH_WAIT_MS} ms" ;;
    2)
        MDLOG_PID=""
        log_file_tail_with_label diag_mdlog "$MDLOG_LOG" 80
        test_result_finish FAIL "$TESTNAME FAIL: diag_mdlog exited before its first output, see its output above"
        ;;
    *)
        log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
        # The SIGINT flush shows whether anything reached the session.
        diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT" || true
        MDLOG_PID=""
        log_file_tail_with_label diag_mdlog "$MDLOG_LOG" 80
        test_result_finish FAIL "$TESTNAME FAIL: diag_mdlog wrote no 140 KB block in 30 s with the all-masks file and test_diag traffic, before any load ($(diag_output_bytes "$OUT_ROOT") bytes after its SIGINT flush)"
        ;;
esac

# Functional baseline: growth in every window without load.
diag_output_growth_windows "$OUT_ROOT" "$MDLOG_PID" "$BASELINE_WINDOWS" "$WINDOW_SECONDS" "$RESULT_DIR/baseline.tsv"
b_rc=$?
log_file_with_label DUL-BASELINE "$RESULT_DIR/baseline.tsv" 40
if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
    ROUTER_PID=""
    ROUTER_OWNED=0
    test_result_finish FAIL "$TESTNAME FAIL: $DIAG_ROUTER_GONE during the baseline windows, before any load, see its output above"
fi
if [ "$b_rc" -eq 2 ]; then
    MDLOG_PID=""
    log_file_tail_with_label diag_mdlog "$MDLOG_LOG" 80
    test_result_finish FAIL "$TESTNAME FAIL: diag_mdlog exited during the baseline windows, before any load"
fi
if [ "$DIAG_STALL_WINDOWS" -gt 0 ]; then
    test_result_finish FAIL "$TESTNAME FAIL: $DIAG_STALL_WINDOWS of $BASELINE_WINDOWS baseline windows without load had no growth (longest gap ${DIAG_LONGEST_GAP_MS} ms), so logging already stalls at nominal load"
fi
test_result_record PASS "baseline: output grew in all $BASELINE_WINDOWS windows without load, longest gap ${DIAG_LONGEST_GAP_MS} ms"
BASE_GAP=$DIAG_LONGEST_GAP_MS

mkdir -p "$LOAD_DIR" || test_result_finish FAIL "$TESTNAME FAIL: cannot create $LOAD_DIR"
mixed_load_start $((DURATION + 30)) "$LOAD_DIR"
case $? in
    0) LOAD_STARTED=1 ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: the CPU and memory load could not be started (stress-ng=$(command -v stress-ng || echo none))" ;;
esac
log_info "[DUL-LOAD] $MIXED_LOAD_TOOL: $MIXED_LOAD_DESC"
diag_output_growth_windows "$OUT_ROOT" "$MDLOG_PID" "$LOAD_WINDOWS" "$WINDOW_SECONDS" "$RESULT_DIR/load.tsv"
l_rc=$?
load_alive=1
mixed_load_running || load_alive=0
mixed_load_stop
LOAD_STARTED=0
[ -f "$LOAD_DIR/stress-ng.log" ] && log_file_with_label stress-ng "$LOAD_DIR/stress-ng.log" 20
log_file_with_label DUL-WINDOWS "$RESULT_DIR/load.tsv" 800
awk -F '\t' 'NR > 1 && $4 == 0 { printf "window %s (%s-%s ms): no growth, gap %s ms\n", $1, $2, $3, $6 }' \
    "$RESULT_DIR/load.tsv" >"$RESULT_DIR/gaps.txt"
log_file_with_label DUL-GAP "$RESULT_DIR/gaps.txt" 200
if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
    test_result_record FAIL "$DIAG_ROUTER_GONE under load, after $DIAG_WINDOWS_DONE of $LOAD_WINDOWS windows, see its output above"
    ROUTER_PID=""
    ROUTER_OWNED=0
elif [ "$l_rc" -eq 2 ]; then
    MDLOG_PID=""
    log_file_tail_with_label diag_mdlog "$MDLOG_LOG" 80
    test_result_record FAIL "diag_mdlog exited under load after $DIAG_WINDOWS_DONE of $LOAD_WINDOWS windows, see its output above"
elif [ "$load_alive" -eq 0 ]; then
    test_result_record FAIL "the load ($MIXED_LOAD_TOOL) ended before the last window, so the windows were not all under load"
elif [ "$DIAG_STALL_WINDOWS" -gt 0 ]; then
    test_result_record FAIL "$DIAG_STALL_WINDOWS of $LOAD_WINDOWS ${WINDOW_SECONDS}s windows under load had no growth, longest gap ${DIAG_LONGEST_GAP_MS} ms (baseline ${BASE_GAP} ms), see DUL-GAP above"
else
    rate=$(tsv_column_summary "$RESULT_DIR/load.tsv" 5 | awk '{ print $2 "/" $3 "/" $4 }')
    test_result_record PASS "output grew in all $LOAD_WINDOWS ${WINDOW_SECONDS}s windows under load, bytes/s min/median/max=$rate, longest gap ${DIAG_LONGEST_GAP_MS} ms (baseline ${BASE_GAP} ms)"
fi

diag_traffic_loop_stop "$TRAFFIC_LOG" || log_warn "The test_diag traffic loop had to be killed"
TRAFFIC_STARTED=0
log_info "[DUL-TRAFFIC] runs=$DIAG_TRAFFIC_RUNS failed=$DIAG_TRAFFIC_FAILED"
if [ "$DIAG_TRAFFIC_FAILED" -gt 0 ]; then
    grep '^diag_traffic run=' "$TRAFFIC_LOG" | grep -v ' rc=0$' | head -n 10 | while IFS= read -r l; do log_info "[DUL-TRAFFIC] $l"; done
    test_result_record FAIL "$DIAG_TRAFFIC_FAILED of $DIAG_TRAFFIC_RUNS test_diag runs failed or hit their bound (5 s per iteration plus 30 s) under load"
fi
if [ -n "$MDLOG_PID" ]; then
    diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT"
    stop_rc=$?
    MDLOG_PID=""
    if [ "$stop_rc" -eq 0 ]; then
        log_info "[DUL-STOP] diag_mdlog stopped on SIGINT after the load"
    else
        test_result_record FAIL "diag_mdlog did not stop on SIGINT after the load (rc=$stop_rc)"
    fi
fi
if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
    test_result_record FAIL "$DIAG_ROUTER_GONE at or after the diag_mdlog stop, see its output above"
    ROUTER_PID=""
    ROUTER_OWNED=0
fi
if ! CRASH_NEW=$(diag_crash_evidence "$RESULT_DIR/crash_after.txt" "" "$RESULT_DIR/crash_before.txt"); then
    test_result_record FAIL "the kernel log and the journal became unreadable during the run, a crash of a DIAG process cannot be ruled out"
elif [ "$CRASH_NEW" -gt 0 ]; then
    log_file_with_label DUL-CRASH "$RESULT_DIR/crash_after.txt" 40
    test_result_record FAIL "$CRASH_NEW new crash reports of DIAG processes in the kernel log or journal, see DUL-CRASH above"
else
    log_info "[DUL-CRASH] no DIAG process crash reported ($CRASH_BASE before the run, none new)"
fi
kernel_log_since "$KMARK" "$RESULT_DIR/kernel.log" 2>/dev/null
kernel_fault_report "$RESULT_DIR/kernel.log" 'diag|qrtr|rpmsg|glink' "$RESULT_DIR" "diag_mdlog logging under load"
case $? in
    0) test_result_record FAIL "kernel fault attributed to diag, qrtr, rpmsg or glink under load, block printed above" ;;
    2) test_result_record FAIL "the kernel log of the run is unreadable, so a clean run cannot be claimed" ;;
esac
test_result_finish
