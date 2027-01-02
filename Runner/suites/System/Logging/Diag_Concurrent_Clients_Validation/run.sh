#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Concurrency: diag_mdlog logging while other DIAG clients run at the same
# time (diag_klog, diag_dci_sample, parallel test_diag generators); every
# client works, stopping one leaves the others running, a second diag_mdlog is refused.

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

TESTNAME="Diag_Concurrent_Clients_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

GENERATORS=4
TRAFFIC_ITERATIONS=10
CLIENT_TIMEOUT=120
GROWTH_TIMEOUT=15
STOP_TIMEOUT=10
KEEP_LOGS=0

usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --generators N          Parallel test_diag generator processes, 1-16, default: 4" \
        "  --traffic-iterations N  test_diag -i value per generator, 1-1000, default: 10" \
        "  --client-timeout S      Seconds for the generators and diag_dci_sample to finish, 10-600, default: 120" \
        "  --growth-timeout S      Seconds for diag_mdlog output growth after each step, 1-300, default: 15" \
        "  --stop-timeout S        Seconds diag_mdlog gets to exit on SIGINT, 1-120, default: 10" \
        "  --keep-logs 0|1         Keep the diag output, default: 0" \
        "  -h, --help"
}

PARSE_ERROR=""
while [ "$#" -gt 0 ] && [ -z "$PARSE_ERROR" ]; do
    case "$1" in
        --generators|--traffic-iterations|--client-timeout|--growth-timeout|--stop-timeout|--keep-logs)
            if [ "$#" -lt 2 ]; then
                PARSE_ERROR="$1 needs a value"
                break
            fi
            case "$1" in
                --generators) GENERATORS=$2 ;;
                --traffic-iterations) TRAFFIC_ITERATIONS=$2 ;;
                --client-timeout) CLIENT_TIMEOUT=$2 ;;
                --growth-timeout) GROWTH_TIMEOUT=$2 ;;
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
is_decimal_in_range "$GENERATORS" 1 16 || test_result_finish FAIL "$TESTNAME FAIL: --generators must be an integer from 1 to 16, got '$GENERATORS'"
is_decimal_in_range "$TRAFFIC_ITERATIONS" 1 1000 || test_result_finish FAIL "$TESTNAME FAIL: --traffic-iterations must be an integer from 1 to 1000, got '$TRAFFIC_ITERATIONS'"
is_decimal_in_range "$CLIENT_TIMEOUT" 10 600 || test_result_finish FAIL "$TESTNAME FAIL: --client-timeout must be an integer from 10 to 600, got '$CLIENT_TIMEOUT'"
is_decimal_in_range "$GROWTH_TIMEOUT" 1 300 || test_result_finish FAIL "$TESTNAME FAIL: --growth-timeout must be an integer from 1 to 300, got '$GROWTH_TIMEOUT'"
is_decimal_in_range "$STOP_TIMEOUT" 1 120 || test_result_finish FAIL "$TESTNAME FAIL: --stop-timeout must be an integer from 1 to 120, got '$STOP_TIMEOUT'"
case "$KEEP_LOGS" in
    0|1) ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: --keep-logs must be 0 or 1, got '$KEEP_LOGS'" ;;
esac

RESULT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory below $SCRIPT_DIR/results"
chmod 0755 "$RESULT_DIR" 2>/dev/null || true
MASK_FILE="$RESULT_DIR/all_masks.cfg"
ROUTER_LOG="$RESULT_DIR/diag_router.log"
A_ROOT="$RESULT_DIR/session_a"
A_LOG="$RESULT_DIR/session_a_diag_mdlog.log"
B_ROOT="$RESULT_DIR/session_b"
B_LOG="$RESULT_DIR/session_b_diag_mdlog.log"
KLOG_LOG="$RESULT_DIR/diag_klog.log"
DCI_LOG="$RESULT_DIR/diag_dci_sample.log"
MDLOG_PID=""
B_PID=""
KLOG_PID=""
DCI_PID=""
GEN_PIDS=""
ROUTER_PID=""
ROUTER_OWNED=0

cleanup() {
    for c_pid in $B_PID $MDLOG_PID; do
        diag_stop_pid "$c_pid" "$STOP_TIMEOUT" || true
    done
    B_PID=""
    MDLOG_PID=""
    # diag_klog, diag_dci_sample and the generators still running after an
    # interrupt; wait_pids_bounded TERMs and then KILLs what does not exit.
    # shellcheck disable=SC2086 # One word per PID.
    for c_pid in $KLOG_PID $DCI_PID $GEN_PIDS; do
        if kill -0 "$c_pid" 2>/dev/null; then
            kill -TERM "$c_pid" 2>/dev/null || true
            wait_pids_bounded 5 /dev/null "$c_pid" || true
        fi
    done
    KLOG_PID=""
    DCI_PID=""
    GEN_PIDS=""
    if [ "$ROUTER_OWNED" = 1 ]; then
        diag_stop_router_pid "$ROUTER_PID" "$STOP_TIMEOUT" || true
        ROUTER_OWNED=0
    fi
    [ "$KEEP_LOGS" = 1 ] || rm -rf "$A_ROOT" "$B_ROOT"
    return 0
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted by a signal"' HUP INT TERM

# require_growth <step>
# Session A must still run and log new output after <step>: one test_diag
# run is sent and its bytes must reach A within --growth-timeout.
require_growth() {
    rg_before=$(diag_output_bytes "$A_ROOT")
    diag_traffic_generate "$TRAFFIC_ITERATIONS" "$RESULT_DIR/test_diag_probe.log" $((TRAFFIC_ITERATIONS * 5 + 30)) ||
        log_warn "$1: probe test_diag rc=$DIAG_TRAFFIC_RC"
    diag_wait_output_growth "$A_ROOT" "$rg_before" "$GROWTH_TIMEOUT" "$MDLOG_PID"
    rg_rc=$?
    # The router first: every client needs it, so a failure after its
    # death is not the client's.
    if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
        ROUTER_PID=""
        ROUTER_OWNED=0
        test_result_finish FAIL "$TESTNAME FAIL: $1: $DIAG_ROUTER_GONE, see its output above"
    fi
    case $rg_rc in
        0)
            test_result_record PASS "$1: diag_mdlog session A alive and logging, $rg_before -> $DIAG_OUTPUT_BYTES bytes"
            return 0
            ;;
        2)
            MDLOG_PID=""
            log_file_tail_with_label "diag_mdlog A" "$A_LOG" 80
            # Every later step is judged against session A.
            test_result_finish FAIL "$TESTNAME FAIL: $1: diag_mdlog session A exited, see its output above"
            ;;
        *)
            if [ "$DIAG_TRAFFIC_LOG_SENT" -le 0 ] && [ "$DIAG_TRAFFIC_REFUSED" -gt 0 ]; then
                log_file_tail_with_label test_diag "$RESULT_DIR/test_diag_probe.log" 20
                test_result_record FAIL "$1: the probe test_diag had $DIAG_TRAFFIC_REFUSED requests refused ('Unable to get test handle') and sent no log packet, so session A had no traffic to log ($rg_before -> $DIAG_OUTPUT_BYTES bytes)"
            else
                test_result_record FAIL "$1: diag_mdlog session A logged nothing of a test_diag run in ${GROWTH_TIMEOUT}s ($rg_before -> $DIAG_OUTPUT_BYTES bytes)"
            fi
            ;;
    esac
    return 1
}

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "[DCC-POLICY] generators=$GENERATORS traffic_iterations=$TRAFFIC_ITERATIONS client_timeout=${CLIENT_TIMEOUT}s growth_timeout=${GROWTH_TIMEOUT}s evidence=$RESULT_DIR"
diag_mdlog_preflight test_diag diag_klog diag_dci_sample
case $? in
    0) ;;
    2) test_result_finish SKIP "$TESTNAME SKIP: $DIAG_PREFLIGHT_REASON" ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: $DIAG_PREFLIGHT_REASON" ;;
esac
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep find wc dmesg; then
    test_result_finish SKIP "$TESTNAME SKIP: the run needs image-provided awk, grep, find, wc and dmesg"
fi
ensure_reasonable_clock || log_warn "The system clock could not be seeded"
wait_for_time_sync 30 || log_warn "The clock is not synchronized"
log_info "[DCC-TOOL] diag_mdlog=$DIAG_MDLOG_PATH test_diag=$(command -v test_diag) diag_klog=$(command -v diag_klog) diag_dci_sample=$(command -v diag_dci_sample) kernel=$(uname -r)"
diag_router_acquire "$ROUTER_LOG"
case $? in
    0)
        ROUTER_PID=$DIAG_ROUTER_PID
        ROUTER_OWNED=$DIAG_ROUTER_OWNED
        log_info "[DCC-ROUTER] diag-router pid=$ROUTER_PID owned=$ROUTER_OWNED"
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
# For the kernel log of a router crash; empty when the log is unreadable.
KMARK=$(kernel_log_mark 2>/dev/null) || KMARK=""

# Session A: the diag_mdlog every other client runs next to.
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_SIZE=20
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_COUNT=10
diag_start_mdlog_session normal "$A_ROOT" "$A_LOG" -f "$MASK_FILE" ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot prepare $A_ROOT"
MDLOG_PID=$DIAG_LAST_PID
sleep 2
require_growth "session A alone" || test_result_finish FAIL "$TESTNAME FAIL: diag_mdlog session A does not log on its own, so the concurrent clients cannot be judged"

# diag_klog: a DIAG client forwarding kernel log lines as F3 messages.
diag_klog >"$KLOG_LOG" 2>&1 &
KLOG_PID=$!
sleep 2
if ! kill -0 "$KLOG_PID" 2>/dev/null; then
    wait "$KLOG_PID" 2>/dev/null
    k_rc=$?
    KLOG_PID=""
    log_file_with_label diag_klog "$KLOG_LOG" 20
    test_result_record FAIL "diag_klog exited at start (rc=$k_rc) while diag_mdlog session A logs"
fi

# diag_dci_sample (DCI client) and the parallel generators, all at once.
conc_before=$(diag_output_bytes "$A_ROOT")
DCI_KMARK=$(kernel_log_mark 2>/dev/null) || DCI_KMARK=""
# stdout line-buffered when stdbuf works (it needs libstdbuf), so the lines
# before a crash reach the log file; stdbuf execs the tool, so the PID stays
# the tool's own.
if command -v stdbuf >/dev/null 2>&1 && stdbuf -oL true >/dev/null 2>&1; then
    stdbuf -oL diag_dci_sample -c 1 >"$DCI_LOG" 2>&1 &
else
    diag_dci_sample -c 1 >"$DCI_LOG" 2>&1 &
fi
DCI_PID=$!
GEN_PIDS=""
g=1
while [ "$g" -le "$GENERATORS" ]; do
    test_diag -s 7 -i "$TRAFFIC_ITERATIONS" >"$RESULT_DIR/test_diag_$g.log" 2>&1 &
    GEN_PIDS="$GEN_PIDS $!"
    g=$((g + 1))
done
# shellcheck disable=SC2086 # One word per PID.
wait_pids_bounded "$CLIENT_TIMEOUT" "$RESULT_DIR/clients.status" "$DCI_PID" $GEN_PIDS ||
    log_warn "Some concurrent clients were stopped at the ${CLIENT_TIMEOUT}s deadline"
conc_after=$(diag_output_bytes "$A_ROOT")
log_info "[DCC-STATUS] pid rc (diag_dci_sample pid=$DCI_PID, test_diag pids:$GEN_PIDS)"
log_file_with_label DCC-STATUS "$RESULT_DIR/clients.status" 20
dci_rc=$(awk -v p="$DCI_PID" '$1 == p { print $2 }' "$RESULT_DIR/clients.status")
# Its start and its end: a crash happens after the registration lines.
# LAVA markers in the tool output are escaped.
DCI_HEAD=15
DCI_TAIL=40
dci_lines=$(awk 'END { print NR }' "$DCI_LOG" 2>/dev/null)
case "$dci_lines" in ''|*[!0-9]*) dci_lines=0 ;; esac
if [ "$dci_lines" -le $((DCI_HEAD + DCI_TAIL)) ]; then
    log_file_with_label_escaped diag_dci_sample "$DCI_LOG"
else
    log_file_with_label_escaped "diag_dci_sample (first $DCI_HEAD of $dci_lines lines)" "$DCI_LOG" "$DCI_HEAD"
    tail -n "$DCI_TAIL" "$DCI_LOG" >"$DCI_LOG.end" 2>/dev/null
    log_file_with_label_escaped "diag_dci_sample (last $DCI_TAIL of $dci_lines lines)" "$DCI_LOG.end"
fi
# A crash: its core dump and the kernel log since the start.
diag_crash_context "$DCI_PID" "$dci_rc" "$DCI_KMARK" "$RESULT_DIR/dci"
dci_sig=$DIAG_CRASH_SIGNAL
if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$DCI_KMARK"; then
    # wait_pids_bounded reaped the clients, so cleanup must not signal them.
    DCI_PID=""
    GEN_PIDS=""
    ROUTER_PID=""
    ROUTER_OWNED=0
    test_result_finish FAIL "$TESTNAME FAIL: $DIAG_ROUTER_GONE while diag_dci_sample (rc=$dci_rc) and $GENERATORS test_diag generators ran next to session A, so their results are not judged; see its output above"
fi
if grep -qE 'Could not register with DCI|Couldn.t register with Diag LSM' "$DCI_LOG"; then
    test_result_record FAIL "diag_dci_sample could not register with DCI while diag_mdlog session A logs, see its output above"
elif [ -n "$dci_sig" ]; then
    test_result_record FAIL "diag_dci_sample ended with rc=$dci_rc (signal $dci_sig, if it was killed) next to diag_mdlog session A, see its output end, the core dump and the kernel log above"
elif [ "$dci_rc" != 0 ]; then
    test_result_record FAIL "diag_dci_sample did not finish cleanly next to diag_mdlog session A (rc=$dci_rc, 124 is the ${CLIENT_TIMEOUT}s deadline)"
elif ! grep -qF "Successfully registered with DCI" "$DCI_LOG"; then
    test_result_record FAIL "diag_dci_sample exited 0 without reporting a DCI registration, see its output above"
else
    test_result_record PASS "diag_dci_sample registered with DCI and finished next to diag_mdlog session A"
fi
bad_gen=$(awk -v d="$DCI_PID" '$1 != d && $2 != 0 { printf "%s(rc=%s) ", $1, $2 }' "$RESULT_DIR/clients.status")
if [ -n "$bad_gen" ]; then
    test_result_record FAIL "test_diag generators failed next to diag_mdlog session A: $bad_gen"
else
    test_result_record PASS "$GENERATORS parallel test_diag generators finished with rc 0 next to diag_mdlog session A"
fi
# wait_pids_bounded reaped them, so cleanup must not signal these PIDs.
DCI_PID=""
GEN_PIDS=""
if ! diag_pid_alive "$MDLOG_PID"; then
    MDLOG_PID=""
    log_file_tail_with_label "diag_mdlog A" "$A_LOG" 80
    test_result_finish FAIL "$TESTNAME FAIL: diag_mdlog session A exited while the concurrent clients ran"
elif [ "$conc_after" -le "$conc_before" ]; then
    test_result_record FAIL "diag_mdlog session A logged nothing while $GENERATORS generators ran ($conc_before -> $conc_after bytes)"
else
    test_result_record PASS "diag_mdlog session A logged the concurrent traffic, $conc_before -> $conc_after bytes"
fi
require_growth "after diag_dci_sample and the generators exited" || true

# Stopping diag_klog must not stop session A.
if [ -n "$KLOG_PID" ]; then
    if kill -0 "$KLOG_PID" 2>/dev/null; then
        test_result_record PASS "diag_klog pid=$KLOG_PID still running after the concurrent phase"
    else
        test_result_record FAIL "diag_klog pid=$KLOG_PID exited during the concurrent phase"
    fi
    kill -TERM "$KLOG_PID" 2>/dev/null || true
    wait_pids_bounded 5 /dev/null "$KLOG_PID" || log_warn "diag_klog needed SIGKILL"
    KLOG_PID=""
    require_growth "after diag_klog stopped" || true
fi

# A second diag_mdlog for the same peripherals: the source refuses it,
# through the diag-router session query ("Session for peripheral mask ...
# is active with PID") or its pid file ("another instance of diag_mdlog
# already exitsts"), and exits; session A keeps logging.
if ! diag_start_mdlog_session normal "$B_ROOT" "$B_LOG" -f "$MASK_FILE"; then
    test_result_record FAIL "session B: cannot prepare $B_ROOT or its log $B_LOG, the second-session check did not run"
elif B_PID=$DIAG_LAST_PID && diag_wait_for_pid_exit "$B_PID" 15; then
    B_PID=""
    log_file_tail_with_label "diag_mdlog B" "$B_LOG" 80
    b_files=$(diag_output_file_rows "$B_ROOT" | awk -F '\t' '$2 ~ /^diag_log/' | wc -l | tr -d ' ')
    if grep -qE "Session for peripheral mask [0-9]+ is active with PID = $MDLOG_PID|another instance of diag_mdlog already exitsts, pid: $MDLOG_PID" "$B_LOG"; then
        if [ "$b_files" -eq 0 ]; then
            test_result_record PASS "session B: the second diag_mdlog was refused, naming session A pid $MDLOG_PID, and wrote no log file"
        else
            test_result_record FAIL "session B: the second diag_mdlog was refused but wrote $b_files log files"
        fi
    else
        test_result_record FAIL "session B: the second diag_mdlog exited without naming session A pid $MDLOG_PID as the owner, see its output above"
    fi
else
    diag_stop_pid "$B_PID" "$STOP_TIMEOUT" || true
    B_PID=""
    log_file_tail_with_label "diag_mdlog B" "$B_LOG" 80
    test_result_record FAIL "session B: a second diag_mdlog for the same peripherals kept running for 15 s next to session A pid $MDLOG_PID; its source refuses it and exits"
fi
require_growth "after the second diag_mdlog was refused" || true

if [ -n "$MDLOG_PID" ]; then
    diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT"
    stop_rc=$?
    MDLOG_PID=""
    if [ "$stop_rc" -eq 0 ]; then
        test_result_record PASS "diag_mdlog session A stopped on SIGINT"
    else
        test_result_record FAIL "diag_mdlog session A did not stop on SIGINT (rc=$stop_rc)"
    fi
fi
if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
    test_result_record FAIL "$DIAG_ROUTER_GONE at or after the stop of session A, see its output above"
    ROUTER_PID=""
    ROUTER_OWNED=0
fi
if ! CRASH_NEW=$(diag_crash_evidence "$RESULT_DIR/crash_after.txt" "" "$RESULT_DIR/crash_before.txt"); then
    test_result_record FAIL "the kernel log and the journal became unreadable during the run, a crash of a DIAG process cannot be ruled out"
elif [ "$CRASH_NEW" -gt 0 ]; then
    log_file_with_label DCC-CRASH "$RESULT_DIR/crash_after.txt" 40
    test_result_record FAIL "$CRASH_NEW new crash reports of DIAG processes in the kernel log or journal, see DCC-CRASH above"
else
    log_info "[DCC-CRASH] no DIAG process crash reported ($CRASH_BASE before the run, none new)"
fi
test_result_finish
