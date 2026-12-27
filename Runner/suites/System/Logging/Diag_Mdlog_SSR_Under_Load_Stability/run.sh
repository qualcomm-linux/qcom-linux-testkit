#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Stability: repeated remoteproc crash recovery while diag_mdlog logs
# test_diag traffic under CPU, memory and storage load. Destructive: it
# crashes remote processors and sequences each crash and recovery itself.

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

TESTNAME="Diag_Mdlog_SSR_Under_Load_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

ITERATIONS=3
PROCESSORS=""
RECOVERY_TIMEOUT=60
GROWTH_TIMEOUT=30
CRASH_TYPE=1
TRAFFIC_ITERATIONS=4
STOP_TIMEOUT=10
KEEP_LOGS=0
FAULT_REGEX='remoteproc|rproc|q6v5|qcom_sysmon|sysmon|qcom_common|rpmsg|glink|smp2p|qrtr|diag'

usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --iterations N          Crash/recover cycles per processor, 1-100, default: 3" \
        "  --processors LIST       Comma-separated remoteproc names, default: every running processor with recovery enabled" \
        "  --recovery-timeout S    Seconds to reach running again, 1-600, default: 60" \
        "  --growth-timeout S      Seconds for new diag_mdlog output after a recovery, 1-600, default: 30" \
        "  --crash-type N          remoteproc debugfs crash type 0 MMU, 1 watchdog, 2 fatal error, default: 1" \
        "  --traffic-iterations N  test_diag -i value per traffic run, 1-100, default: 4" \
        "  --stop-timeout S        Seconds diag_mdlog gets to exit on SIGINT, 1-120, default: 10" \
        "  --keep-logs 0|1         Keep the diag output, default: 0" \
        "  -h, --help" \
        "Destructive: crashes remote processors. Run on a fresh boot of a board that can recover."
}

PARSE_ERROR=""
while [ "$#" -gt 0 ] && [ -z "$PARSE_ERROR" ]; do
    case "$1" in
        --iterations|--processors|--recovery-timeout|--growth-timeout|--crash-type|--traffic-iterations|--stop-timeout|--keep-logs)
            if [ "$#" -lt 2 ]; then
                PARSE_ERROR="$1 needs a value"
                break
            fi
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --processors) PROCESSORS=$2 ;;
                --recovery-timeout) RECOVERY_TIMEOUT=$2 ;;
                --growth-timeout) GROWTH_TIMEOUT=$2 ;;
                --crash-type) CRASH_TYPE=$2 ;;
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
is_decimal_in_range "$ITERATIONS" 1 100 || test_result_finish FAIL "$TESTNAME FAIL: --iterations must be an integer from 1 to 100, got '$ITERATIONS'"
is_decimal_in_range "$RECOVERY_TIMEOUT" 1 600 || test_result_finish FAIL "$TESTNAME FAIL: --recovery-timeout must be an integer from 1 to 600, got '$RECOVERY_TIMEOUT'"
is_decimal_in_range "$GROWTH_TIMEOUT" 1 600 || test_result_finish FAIL "$TESTNAME FAIL: --growth-timeout must be an integer from 1 to 600, got '$GROWTH_TIMEOUT'"
is_decimal_in_range "$TRAFFIC_ITERATIONS" 1 100 || test_result_finish FAIL "$TESTNAME FAIL: --traffic-iterations must be an integer from 1 to 100 (the traffic stop waits for one run), got '$TRAFFIC_ITERATIONS'"
is_decimal_in_range "$STOP_TIMEOUT" 1 120 || test_result_finish FAIL "$TESTNAME FAIL: --stop-timeout must be an integer from 1 to 120, got '$STOP_TIMEOUT'"
case "$CRASH_TYPE" in
    0|1|2) ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: --crash-type must be 0, 1 or 2, got '$CRASH_TYPE'" ;;
esac
case "$KEEP_LOGS" in
    0|1) ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: --keep-logs must be 0 or 1, got '$KEEP_LOGS'" ;;
esac
case "$PROCESSORS" in
    *[!A-Za-z0-9_,-]*) test_result_finish FAIL "$TESTNAME FAIL: --processors accepts comma-separated remoteproc names only, got '$PROCESSORS'" ;;
esac

RESULT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory below $SCRIPT_DIR/results"
chmod 0755 "$RESULT_DIR" 2>/dev/null || true
MASK_FILE="$RESULT_DIR/all_masks.cfg"
TRAFFIC_LOG="$RESULT_DIR/test_diag.log"
ROUTER_LOG="$RESULT_DIR/diag_router.log"
OUT_ROOT="$RESULT_DIR/diag"
MDLOG_LOG="$RESULT_DIR/diag_mdlog.log"
LOAD_DIR="$RESULT_DIR/load"
TABLE="$RESULT_DIR/recovery_table.tsv"
MDLOG_PID=""
ROUTER_PID=""
ROUTER_OWNED=0
TRAFFIC_STARTED=0
LOAD_STARTED=0
PENDING_PATH=""

# cleanup
# Stops the load, the traffic, diag_mdlog and an owned diag-router, and
# returns a processor this run crashed that is still not running to running.
cleanup() {
    cleanup_rc=0
    if [ "$LOAD_STARTED" = 1 ]; then
        mixed_load_stop
        LOAD_STARTED=0
    fi
    if [ "$TRAFFIC_STARTED" = 1 ]; then
        diag_traffic_loop_stop "$TRAFFIC_LOG" || true
        TRAFFIC_STARTED=0
    fi
    if [ -n "$MDLOG_PID" ]; then
        diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT" || true
        MDLOG_PID=""
    fi
    if [ "$ROUTER_OWNED" = 1 ]; then
        diag_stop_router_pid "$ROUTER_PID" "$STOP_TIMEOUT" || true
        ROUTER_OWNED=0
    fi
    if [ -n "$PENDING_PATH" ]; then
        log_info "[DSL-CLEANUP] $PENDING_PATH state=$(get_remoteproc_state "$PENDING_PATH")"
        if remoteproc_restore_running "$PENDING_PATH" "$RECOVERY_TIMEOUT" 1; then
            PENDING_PATH=""
        else
            log_fail "Could not return $PENDING_PATH to running, state=$(get_remoteproc_state "$PENDING_PATH")"
            cleanup_rc=1
        fi
    fi
    rm -rf "$LOAD_DIR"
    [ "$KEEP_LOGS" = 1 ] || rm -rf "$OUT_ROOT"
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted by a signal"' HUP INT TERM

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "[DSL-POLICY] iterations=$ITERATIONS processors=${PROCESSORS:-auto} recovery_timeout=${RECOVERY_TIMEOUT}s growth_timeout=${GROWTH_TIMEOUT}s crash_type=$CRASH_TYPE traffic_iterations=$TRAFFIC_ITERATIONS evidence=$RESULT_DIR"
diag_mdlog_preflight test_diag
case $? in
    0) ;;
    2) test_result_finish SKIP "$TESTNAME SKIP: $DIAG_PREFLIGHT_REASON" ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: $DIAG_PREFLIGHT_REASON" ;;
esac
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort find wc dmesg dd; then
    test_result_finish SKIP "$TESTNAME SKIP: the run needs image-provided awk, grep, sed, sort, find, wc, dmesg and dd"
fi
ensure_reasonable_clock || log_warn "The system clock could not be seeded, durations use the monotonic clock"
wait_for_time_sync 30 || log_warn "The clock is not synchronized, durations use the monotonic clock"

CAND="$RESULT_DIR/candidates.tsv"
remoteproc_crash_candidates >"$CAND" ||
    test_result_finish SKIP "$TESTNAME SKIP: no remoteproc instance is registered under ${REMOTEPROC_SYSFS_ROOT:-/sys/class/remoteproc}"
while IFS='	' read -r c_path _ c_name c_state c_rec c_dump c_crash; do
    log_info "[DSL-REMOTEPROC] path=$c_path name=$c_name state=$c_state recovery=$c_rec coredump=$c_dump crash_control=$c_crash"
done <"$CAND"
TARGETS="$RESULT_DIR/targets.tsv"
: >"$TARGETS"
if [ -n "$PROCESSORS" ]; then
    printf '%s\n' "$PROCESSORS" | tr ',' '\n' >"$RESULT_DIR/wanted.txt"
    while IFS= read -r want; do
        [ -n "$want" ] || continue
        if ! remoteproc_crash_candidate_rows "$CAND" "$want" >>"$TARGETS"; then
            test_result_record SKIP "processor '$want' is not restartable, it needs state running, recovery enabled and a writable debugfs crash control, found: $(awk -F '\t' -v w="$want" '$3 == w { printf "state=%s recovery=%s crash_control=%s ", $4, $5, $7 }' "$CAND")"
        fi
    done <"$RESULT_DIR/wanted.txt"
else
    remoteproc_crash_candidate_rows "$CAND" >>"$TARGETS" || true
fi
if [ ! -s "$TARGETS" ]; then
    test_result_finish SKIP "$TESTNAME SKIP: no running remoteproc has recovery enabled and a writable debugfs crash control (debugfs mounted, CONFIG_REMOTEPROC debugfs), see the DSL-REMOTEPROC lines"
fi
log_info "[DSL-SELECTION] targets: $(awk -F '\t' '{ printf "%s%s", sep, $3; sep = "," }' "$TARGETS")"

diag_router_acquire "$ROUTER_LOG"
case $? in
    0)
        ROUTER_PID=$DIAG_ROUTER_PID
        ROUTER_OWNED=$DIAG_ROUTER_OWNED
        log_info "[DSL-ROUTER] diag-router pid=$ROUTER_PID owned=$ROUTER_OWNED"
        ;;
    2) test_result_finish FAIL "$TESTNAME FAIL: diag-router is neither running nor installed; libdiag RDEPENDS on diag-router, so the image misses it" ;;
    *)
        log_file_with_label diag-router "$ROUTER_LOG" 40
        test_result_finish FAIL "$TESTNAME FAIL: the diag-router this run started exited within 5 s, see its output above"
        ;;
esac
diag_write_mask_file "$MASK_FILE" all ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot write the mask file $MASK_FILE"

# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_SIZE=100
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_COUNT=20
diag_start_mdlog_session normal "$OUT_ROOT" "$MDLOG_LOG" -f "$MASK_FILE" ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot prepare $OUT_ROOT"
MDLOG_PID=$DIAG_LAST_PID
# test_diag -s 7 sends below the rate diag_mdlog writes, so diag-router
# holds no queue across a crash and output growth after a recovery needs
# traffic sent after it.
diag_traffic_loop_start "$TRAFFIC_LOG" "$TRAFFIC_ITERATIONS" ||
    test_result_finish FAIL "$TESTNAME FAIL: the test_diag traffic loop exited at once, see $TRAFFIC_LOG"
TRAFFIC_STARTED=1
diag_wait_output_growth "$OUT_ROOT" 0 "$GROWTH_TIMEOUT" "$MDLOG_PID"
case $? in
    0) test_result_record PASS "diag_mdlog pid=$MDLOG_PID logging test_diag traffic before any crash, $DIAG_OUTPUT_BYTES bytes after ${DIAG_GROWTH_WAIT_S}s" ;;
    2)
        MDLOG_PID=""
        log_file_tail_with_label diag_mdlog "$MDLOG_LOG" 80
        test_result_finish FAIL "$TESTNAME FAIL: diag_mdlog exited before any remote processor was crashed, see its output above"
        ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: diag_mdlog logged nothing in ${GROWTH_TIMEOUT}s with the all-masks file and test_diag traffic, before any crash and load" ;;
esac
mkdir -p "$LOAD_DIR" || test_result_finish FAIL "$TESTNAME FAIL: cannot create $LOAD_DIR"
n_targets=$(wc -l <"$TARGETS" | tr -d ' ')
load_s=$((ITERATIONS * n_targets * (RECOVERY_TIMEOUT + GROWTH_TIMEOUT + 30) + 60))
mixed_load_start "$load_s" "$LOAD_DIR" ||
    test_result_finish FAIL "$TESTNAME FAIL: the CPU and memory load could not be started (stress-ng=$(command -v stress-ng || echo none))"
LOAD_STARTED=1
log_info "[DSL-LOAD] $MIXED_LOAD_TOOL for up to ${load_s}s: $MIXED_LOAD_DESC"

printf 'iter\tprocessor\trecovery_s\tkernel_ms\tbytes_at_recovery\tbytes_after\tgrowth_wait_s\tstatus\n' >"$TABLE"
FAILED=0
iter=1
while [ "$iter" -le "$ITERATIONS" ] && [ "$FAILED" -eq 0 ]; do
    # The targets come in on fd 3 so a command in the loop cannot eat them.
    while IFS='	' read -r t_path _ t_name _ _ _ _ <&3; do
        [ -n "$t_name" ] || continue
        label="iter $iter/$ITERATIONS $t_name"
        edir="$RESULT_DIR/iter${iter}_$t_name"
        mkdir -p "$edir"
        if ! mixed_load_running; then
            test_result_record FAIL "$label: the load ($MIXED_LOAD_TOOL) ended before this crash, so the cycle is not under load"
            FAILED=1
            break
        fi
        before=$(diag_output_bytes "$OUT_ROOT")
        PENDING_PATH="$t_path"
        remoteproc_crash_recover "$t_path" "$RECOVERY_TIMEOUT" "$edir/kernel.log" "$CRASH_TYPE"
        rc=$?
        if [ "$rc" -ne 0 ]; then
            log_file_with_label "kernel-$t_name" "$edir/kernel.log" 60
            case "$rc" in
                1) why="not recovered within ${RECOVERY_TIMEOUT}s under load: the kernel log lacks 'handling crash' then 'remote processor $t_name is now up', or sysfs is not running" ;;
                2) why="the debugfs crash control disappeared" ;;
                *) why="the crash write of type $CRASH_TYPE failed or the kernel log is unreadable" ;;
            esac
            test_result_record FAIL "$label: $why, state=$(get_remoteproc_state "$t_path")"
            printf '%s\t%s\t-\t-\t%s\t-\t-\tFAIL\n' "$iter" "$t_name" "$before" >>"$TABLE"
            FAILED=1
            break
        fi
        PENDING_PATH=""
        rec_s=$REMOTEPROC_RECOVERY_SECONDS
        rec_ms=$REMOTEPROC_RECOVERY_KERNEL_MS
        # Growth is measured from the recovery on: what was written during
        # the crash does not prove that logging resumed.
        crash_bytes=$before
        before=$(diag_output_bytes "$OUT_ROOT")
        log_info "[DSL-BYTES] $label: $crash_bytes bytes before the crash, $before at the recovery"
        diag_wait_output_growth "$OUT_ROOT" "$before" "$GROWTH_TIMEOUT" "$MDLOG_PID"
        grow_rc=$?
        after=$DIAG_OUTPUT_BYTES
        row="$iter	$t_name	$rec_s	$rec_ms	$before	$after	$DIAG_GROWTH_WAIT_S"
        # The router first, so a diag_mdlog exit or stall it caused is not
        # blamed on diag_mdlog.
        if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$edir/router" ""; then
            test_result_record FAIL "$label: $DIAG_ROUTER_GONE during the $t_name recovery, see its output above"
            printf '%s\tFAIL\n' "$row" >>"$TABLE"
            ROUTER_PID=""
            ROUTER_OWNED=0
            FAILED=1
            break
        fi
        if [ "$grow_rc" -eq 2 ]; then
            log_file_tail_with_label diag_mdlog "$MDLOG_LOG" 80
            test_result_record FAIL "$label: diag_mdlog pid=$MDLOG_PID exited after $t_name recovered in ${rec_s}s under load"
            printf '%s\tFAIL\n' "$row" >>"$TABLE"
            MDLOG_PID=""
            FAILED=1
            break
        fi
        if [ "$grow_rc" -ne 0 ]; then
            log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
            test_result_record FAIL "$label: diag_mdlog output did not grow within ${GROWTH_TIMEOUT}s of the recovery ($before bytes at the recovery, $after after), logging stalled"
            printf '%s\tFAIL\n' "$row" >>"$TABLE"
            FAILED=1
            break
        fi
        # Every processor running at the start must be running again.
        remoteproc_crash_candidates >"$edir/states.tsv" || true
        not_running=$(awk -F '\t' 'NR == FNR { if ($4 == "running" || $4 == "attached") was[$1] = 1; next }
            ($1 in was) && $4 != "running" && $4 != "attached" { printf "%s=%s ", $3, $4 }' "$CAND" "$edir/states.tsv")
        if [ -n "$not_running" ]; then
            test_result_record FAIL "$label: after the $t_name recovery these processors, running at the start, are not running: $not_running"
            printf '%s\tFAIL\n' "$row" >>"$TABLE"
            FAILED=1
            break
        fi
        kernel_log_since "$REMOTEPROC_LOG_MARK" "$edir/kernel.log" 2>/dev/null
        kernel_fault_report "$edir/kernel.log" "$FAULT_REGEX" "$edir" "the $t_name recovery under load"
        case $? in
            0)
                test_result_record FAIL "$label: kernel fault attributed to $FAULT_REGEX during the recovery under load, block printed above"
                printf '%s\tFAIL\n' "$row" >>"$TABLE"
                FAILED=1
                break
                ;;
            2)
                test_result_record FAIL "$label: the kernel log of the recovery window is unreadable, so a clean recovery cannot be claimed"
                printf '%s\tFAIL\n' "$row" >>"$TABLE"
                FAILED=1
                break
                ;;
        esac
        test_result_record PASS "$label: recovered in ${rec_s}s (kernel ${rec_ms} ms) under load, every processor running, diag_mdlog and diag-router alive, output $before -> $after bytes, no attributed kernel fault"
        printf '%s\tPASS\n' "$row" >>"$TABLE"
    done 3<"$TARGETS"
    iter=$((iter + 1))
done
mixed_load_stop
LOAD_STARTED=0
[ -f "$LOAD_DIR/stress-ng.log" ] && log_file_with_label stress-ng "$LOAD_DIR/stress-ng.log" 20
log_file_with_label DSL-TABLE "$TABLE" 400
diag_traffic_loop_stop "$TRAFFIC_LOG" || log_warn "The test_diag traffic loop had to be killed"
TRAFFIC_STARTED=0
log_info "[DSL-TRAFFIC] runs=$DIAG_TRAFFIC_RUNS failed=$DIAG_TRAFFIC_FAILED"
if [ "$FAILED" -eq 0 ] && [ -n "$MDLOG_PID" ]; then
    diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT"
    stop_rc=$?
    MDLOG_PID=""
    if [ "$stop_rc" -eq 0 ]; then
        test_result_record PASS "diag_mdlog stopped on SIGINT after $ITERATIONS iterations under load"
    else
        log_file_tail_with_label diag_mdlog "$MDLOG_LOG" 80
        test_result_record FAIL "diag_mdlog did not stop on SIGINT after the iterations (rc=$stop_rc)"
    fi
fi
test_result_finish
