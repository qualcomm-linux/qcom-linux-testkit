#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Stability: repeated diag_mdlog start/stop cycles. Every cycle must log
# output, stop on SIGINT, leave no diag_mdlog behind and no descriptor or
# socket growth in diag-router, with no crash of a DIAG process. libdiag
# writes its output in 140 KB blocks and flushes the rest on SIGINT, so a
# cycle sends a test_diag log burst after the masks are set, waits until
# the output stops growing and is judged after the stop.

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

TESTNAME="Diag_Mdlog_Start_Stop_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

CYCLES=20
SETTLE_SECONDS=2
# Seconds without growth that end a cycle's drain, and its bound.
DRAIN_QUIET_SECONDS=5
STOP_TIMEOUT=10
TRAFFIC_ITERATIONS=2
KEEP_LOGS=0
FAULT_REGEX='diag|qrtr|rpmsg|glink'

usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --cycles N              Start/stop cycles, 2-500, default: 20" \
        "  --settle-seconds S      Seconds between a cycle's diag_mdlog start and its traffic, 1-60, default: 2" \
        "  --stop-timeout S        Seconds diag_mdlog gets to exit on SIGINT, 1-120, default: 10" \
        "  --traffic-iterations N  test_diag -s 2 -i value per cycle (256 log packets each), 2-100, default: 2" \
        "  --keep-logs 0|1         Keep each cycle's diag output, default: 0" \
        "  -h, --help"
}

PARSE_ERROR=""
while [ "$#" -gt 0 ] && [ -z "$PARSE_ERROR" ]; do
    case "$1" in
        --cycles|--settle-seconds|--stop-timeout|--traffic-iterations|--keep-logs)
            if [ "$#" -lt 2 ]; then
                PARSE_ERROR="$1 needs a value"
                break
            fi
            case "$1" in
                --cycles) CYCLES=$2 ;;
                --settle-seconds) SETTLE_SECONDS=$2 ;;
                --stop-timeout) STOP_TIMEOUT=$2 ;;
                --traffic-iterations) TRAFFIC_ITERATIONS=$2 ;;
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
is_decimal_in_range "$CYCLES" 2 500 || test_result_finish FAIL "$TESTNAME FAIL: --cycles must be an integer from 2 to 500, got '$CYCLES'"
is_decimal_in_range "$SETTLE_SECONDS" 1 60 || test_result_finish FAIL "$TESTNAME FAIL: --settle-seconds must be an integer from 1 to 60, got '$SETTLE_SECONDS'"
is_decimal_in_range "$STOP_TIMEOUT" 1 120 || test_result_finish FAIL "$TESTNAME FAIL: --stop-timeout must be an integer from 1 to 120, got '$STOP_TIMEOUT'"
is_decimal_in_range "$TRAFFIC_ITERATIONS" 2 100 || test_result_finish FAIL "$TESTNAME FAIL: --traffic-iterations must be an integer from 2 to 100 (a burst must fill one 140 KB block before the stop), got '$TRAFFIC_ITERATIONS'"
# diag_mdlog writes about half of what test_diag -s 2 sends per second, so
# a burst of N iterations drains for about N seconds after it ends.
DRAIN_TIMEOUT=$((TRAFFIC_ITERATIONS * 2 + 30))
case "$KEEP_LOGS" in
    0|1) ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: --keep-logs must be 0 or 1, got '$KEEP_LOGS'" ;;
esac

RESULT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory below $SCRIPT_DIR/results"
chmod 0755 "$RESULT_DIR" 2>/dev/null || true
MASK_FILE="$RESULT_DIR/all_masks.cfg"
TRAFFIC_LOG="$RESULT_DIR/test_diag.log"
ROUTER_LOG="$RESULT_DIR/diag_router.log"
TABLE="$RESULT_DIR/cycles.tsv"
MDLOG_PID=""
ROUTER_PID=""
ROUTER_OWNED=0

# cleanup
# Stops what this run started: the cycle's diag_mdlog and an owned
# diag-router, and removes the diag output unless --keep-logs 1.
cleanup() {
    # A test_diag burst the trap interrupted.
    [ -n "${DIAG_TRAFFIC_PID:-}" ] && kill -TERM "$DIAG_TRAFFIC_PID" 2>/dev/null
    if [ -n "$MDLOG_PID" ]; then
        diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT" || true
        MDLOG_PID=""
    fi
    if [ "$ROUTER_OWNED" = 1 ]; then
        diag_stop_router_pid "$ROUTER_PID" "$STOP_TIMEOUT" || true
        ROUTER_OWNED=0
    fi
    if [ "$KEEP_LOGS" != 1 ]; then
        # Output directories only; the diag_mdlog console logs stay.
        for c_dir in "$RESULT_DIR"/cycle_*; do
            [ -d "$c_dir" ] && rm -rf "$c_dir"
        done
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted by a signal"' HUP INT TERM

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "[DSS-POLICY] cycles=$CYCLES settle=${SETTLE_SECONDS}s traffic=test_diag -s 2 -i $TRAFFIC_ITERATIONS drain_quiet=${DRAIN_QUIET_SECONDS}s drain_timeout=${DRAIN_TIMEOUT}s stop_timeout=${STOP_TIMEOUT}s keep_logs=$KEEP_LOGS evidence=$RESULT_DIR"

diag_mdlog_preflight test_diag
case $? in
    0) ;;
    2) test_result_finish SKIP "$TESTNAME SKIP: $DIAG_PREFLIGHT_REASON" ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: $DIAG_PREFLIGHT_REASON" ;;
esac
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort find wc dmesg readlink od; then
    test_result_finish SKIP "$TESTNAME SKIP: the run needs image-provided awk, grep, sed, sort, find, wc, dmesg, readlink and od"
fi
ensure_reasonable_clock || log_warn "The system clock could not be seeded, durations use the monotonic clock"
wait_for_time_sync 30 || log_warn "The clock is not synchronized, durations use the monotonic clock"
log_info "[DSS-TOOL] diag_mdlog=$DIAG_MDLOG_PATH test_diag=$(command -v test_diag) kernel=$(uname -r)"

diag_router_acquire "$ROUTER_LOG"
case $? in
    0)
        ROUTER_PID=$DIAG_ROUTER_PID
        ROUTER_OWNED=$DIAG_ROUTER_OWNED
        log_info "[DSS-ROUTER] diag-router pid=$ROUTER_PID owned=$ROUTER_OWNED"
        ;;
    2)
        test_result_finish FAIL "$TESTNAME FAIL: diag-router is neither running nor installed; libdiag RDEPENDS on diag-router, so the image misses it"
        ;;
    *)
        log_file_with_label diag-router "$ROUTER_LOG" 40
        test_result_finish FAIL "$TESTNAME FAIL: the diag-router this run started exited within 5 s, see its output above"
        ;;
esac

diag_write_mask_file "$MASK_FILE" all ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot write the mask file $MASK_FILE"
CRASH_BASE=$(diag_crash_evidence "$RESULT_DIR/crash_before.txt") ||
    test_result_finish FAIL "$TESTNAME FAIL: neither the kernel log nor the journal is readable, a crash of a DIAG process could not be detected"
KMARK=$(kernel_log_mark) ||
    test_result_finish FAIL "$TESTNAME FAIL: the kernel log is unreadable"

# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_SIZE=20
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_COUNT=10
printf 'cycle\trunning_bytes\tbytes\tstop_rc\trouter_fds\trouter_sockets\tstatus\n' >"$TABLE"
FAILED=0
cycle=1
while [ "$cycle" -le "$CYCLES" ] && [ "$FAILED" -eq 0 ]; do
    label="cycle $cycle/$CYCLES"
    out="$RESULT_DIR/cycle_$cycle"
    stdout_log="$RESULT_DIR/cycle_${cycle}_diag_mdlog.log"
    diag_start_mdlog_session normal "$out/diag" "$stdout_log" -f "$MASK_FILE" ||
        { test_result_record FAIL "$label: cannot prepare $out"; FAILED=1; break; }
    MDLOG_PID=$DIAG_LAST_PID
    sleep "$SETTLE_SECONDS"
    # A burst after the masks are set, then the wait until the output stops
    # growing. The packets sent are the log requests test_diag accepted.
    diag_traffic_generate "$TRAFFIC_ITERATIONS" "$TRAFFIC_LOG" $((TRAFFIC_ITERATIONS * 5 + 30)) 2
    t_rc=$DIAG_TRAFFIC_RC
    t_sent=$DIAG_TRAFFIC_LOG_SENT
    q_rc=2
    diag_pid_alive "$MDLOG_PID" && { diag_wait_output_quiet "$out/diag" "$DRAIN_QUIET_SECONDS" "$DRAIN_TIMEOUT" "$MDLOG_PID"; q_rc=$?; }
    b1=$(diag_output_bytes "$out/diag")
    if [ "$q_rc" -eq 2 ] || ! diag_pid_alive "$MDLOG_PID"; then
        MDLOG_PID=""
        log_file_tail_with_label diag_mdlog "$stdout_log" 80
        log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
        if diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
            test_result_record FAIL "$label: diag_mdlog exited before its SIGINT stop, $b1 bytes written, see its output above"
        else
            test_result_record FAIL "$label: $DIAG_ROUTER_GONE and diag_mdlog exited before its SIGINT stop ($b1 bytes written), see the output of both above"
            ROUTER_PID=""
            ROUTER_OWNED=0
        fi
        printf '%s\t%s\t-\t-\t-\t-\tFAIL\n' "$cycle" "$b1" >>"$TABLE"
        FAILED=1
        break
    fi
    if [ "$t_rc" != 0 ]; then
        log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
        test_result_record FAIL "$label: test_diag -s 2 -i $TRAFFIC_ITERATIONS did not finish cleanly (rc=$t_rc, 124 is its $((TRAFFIC_ITERATIONS * 5 + 30))s bound)"
        FAILED=1
    elif [ "$q_rc" -ne 0 ]; then
        test_result_record FAIL "$label: the diag_mdlog output still grew ${DRAIN_TIMEOUT}s after the test_diag burst ended ($b1 bytes)"
        FAILED=1
    fi
    diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT"
    stop_rc=$?
    MDLOG_PID=""
    case "$stop_rc" in
        0) ;;
        2) test_result_record FAIL "$label: diag_mdlog ignored SIGINT for ${STOP_TIMEOUT}s and needed SIGTERM"; FAILED=1 ;;
        3) test_result_record FAIL "$label: diag_mdlog ignored SIGINT and SIGTERM and needed SIGKILL"; FAILED=1 ;;
        *) test_result_record FAIL "$label: diag_mdlog survived SIGKILL"; FAILED=1 ;;
    esac
    # Clients deregister at the stop; a router death then would make the
    # next cycle's diag_mdlog fail, so it is checked here first.
    if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
        test_result_record FAIL "$label: $DIAG_ROUTER_GONE during the cycle, see its output above"
        ROUTER_PID=""
        ROUTER_OWNED=0
        printf '%s\t%s\t-\t%s\t-\t-\tFAIL\n' "$cycle" "$b1" "$stop_rc" >>"$TABLE"
        FAILED=1
        break
    fi
    # The SIGINT handler writes the block libdiag still holds. The test_diag
    # stress-test log packets (0x115F, 524-byte record) prove the traffic
    # was logged, not only the mask responses.
    b2=$(diag_output_bytes "$out/diag")
    pk=$(diag_count_log_packets "$out/diag" 115f 524) || pk=0
    if [ "$t_sent" -le 0 ]; then
        log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
        test_result_record FAIL "$label: test_diag sent no stress-test log packet ($DIAG_TRAFFIC_LOG_REFUSED of $DIAG_TRAFFIC_LOG_REQUESTS log requests refused with 'Unable to get test handle' over $DIAG_TRAFFIC_ATTEMPTS runs), so the cycle has no traffic to judge diag_mdlog by"
        FAILED=1
    elif [ "$pk" -le 0 ]; then
        log_file_tail_with_label diag_mdlog "$stdout_log" 80
        log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
        log_info "[DSS-FILES] $(find "$out/diag" -type f -exec ls -ln {} + 2>/dev/null | awk '{ printf "%s:%s %s %s; ", $3, $4, $5, $NF }')"
        test_result_record FAIL "$label: diag_mdlog logged none of the $t_sent test_diag stress-test log packets (0x115F) sent ${SETTLE_SECONDS}s after its start with the all-masks file, not even at its SIGINT flush ($b1 bytes before the stop, $b2 after)"
        FAILED=1
    elif [ "$b2" -lt "$b1" ]; then
        test_result_record FAIL "$label: diag_mdlog output shrank at the stop, $b1 -> $b2 bytes"
        FAILED=1
    fi
    orphans=""
    for o_pid in $(diag_find_pids_by_name diag_mdlog); do
        diag_pid_alive "$o_pid" && orphans="$orphans $o_pid"
    done
    if [ -n "$orphans" ]; then
        for o_pid in $orphans; do log_info "[DSS-ORPHAN] $(diag_process_description "$o_pid")"; done
        test_result_record FAIL "$label: diag_mdlog processes left after the stop:$orphans"
        FAILED=1
    fi
    if grep -qiE 'segmentation fault|aborted|core dumped|Diag_LSM_Init\(\) failed' "$stdout_log" 2>/dev/null; then
        log_file_tail_with_label diag_mdlog "$stdout_log" 80
        test_result_record FAIL "$label: diag_mdlog reports a fatal error, see its output above"
        FAILED=1
    fi
    r_fds=$(process_resource_sample "$ROUTER_PID" | awk '{ print $1 }')
    r_socks=$(diag_pid_socket_count "$ROUTER_PID" || echo 0)
    if [ "$FAILED" -eq 0 ]; then
        status=PASS
        log_info "[DSS-CYCLE] $label: $b1 bytes on disk after the drain (last growth ${DIAG_QUIET_LAST_MS} ms after the burst), $b2 after the SIGINT stop with $pk of $t_sent sent stress-test log packets, router fds=$r_fds sockets=$r_socks"
    else
        status=FAIL
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$cycle" "$b1" "$b2" "$stop_rc" "$r_fds" "$r_socks" "$status" >>"$TABLE"
    [ "$KEEP_LOGS" = 1 ] || rm -rf "$out"
    cycle=$((cycle + 1))
done
DONE=$((cycle - 1))
if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
    test_result_record FAIL "after the last cycle: $DIAG_ROUTER_GONE, see its output above"
    ROUTER_PID=""
    ROUTER_OWNED=0
    FAILED=1
fi

log_file_with_label DSS-TABLE "$TABLE" 600

if [ "$FAILED" -eq 0 ]; then
    test_result_record PASS "$CYCLES cycles: each logged test_diag log packets, stopped on SIGINT and left no diag_mdlog behind; bytes per cycle min/median/max=$(tsv_column_summary "$TABLE" 3 7=PASS | awk '{ print $2 "/" $3 "/" $4 }')"
fi

# diag-router resources after the first cycle (warm-up) must not trend up:
# a gain of max(3, half the cycles) descriptors or sockets is a leak.
rows=$(awk -F '\t' 'NR > 1 && $7 == "PASS"' "$TABLE" | wc -l | tr -d ' ')
if [ "$rows" -ge 3 ]; then
    w_fds=$(awk -F '\t' 'NR == 2 { print $5 }' "$TABLE")
    w_socks=$(awk -F '\t' 'NR == 2 { print $6 }' "$TABLE")
    l_fds=$(awk -F '\t' 'NR > 1 && $7 == "PASS" { v = $5 } END { print v }' "$TABLE")
    l_socks=$(awk -F '\t' 'NR > 1 && $7 == "PASS" { v = $6 } END { print v }' "$TABLE")
    limit=$(((rows - 1) / 2))
    [ "$limit" -lt 3 ] && limit=3
    log_info "[DSS-ROUTER-TREND] after the warm-up cycle over $((rows - 1)) cycles: fds $w_fds -> $l_fds, sockets $w_socks -> $l_socks, leak limit +$limit"
    if [ $((l_fds - w_fds)) -ge "$limit" ] || [ $((l_socks - w_socks)) -ge "$limit" ]; then
        test_result_record FAIL "diag-router descriptors or sockets grew with the sessions: fds $w_fds -> $l_fds, sockets $w_socks -> $l_socks over $((rows - 1)) cycles (limit +$limit)"
    else
        test_result_record PASS "diag-router descriptors and sockets stable over $((rows - 1)) cycles: fds $w_fds -> $l_fds, sockets $w_socks -> $l_socks"
    fi
fi

if ! CRASH_NEW=$(diag_crash_evidence "$RESULT_DIR/crash_after.txt" "" "$RESULT_DIR/crash_before.txt"); then
    test_result_record FAIL "the kernel log and the journal became unreadable during the run, a crash of a DIAG process cannot be ruled out"
elif [ "$CRASH_NEW" -gt 0 ]; then
    log_file_with_label DSS-CRASH "$RESULT_DIR/crash_after.txt" 40
    test_result_record FAIL "$CRASH_NEW new crash reports of DIAG processes in the kernel log or journal, see DSS-CRASH above"
else
    test_result_record PASS "no DIAG process crash reported in the kernel log or journal ($CRASH_BASE before the run, none new)"
fi
kernel_log_since "$KMARK" "$RESULT_DIR/kernel.log" 2>/dev/null
kernel_fault_report "$RESULT_DIR/kernel.log" "$FAULT_REGEX" "$RESULT_DIR" "the diag_mdlog start/stop cycles"
case $? in
    0) test_result_record FAIL "kernel fault attributed to $FAULT_REGEX during the cycles, block printed above" ;;
    2) test_result_record FAIL "the kernel log of the run is unreadable, so a clean run cannot be claimed" ;;
esac
log_info "[DSS-SUMMARY] cycles_done=$DONE of $CYCLES"
test_result_finish
