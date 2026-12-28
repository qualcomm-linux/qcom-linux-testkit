#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC SSR stress: on a boot without earlier DSP crashes, check a FastRPC
# transaction, then repeatedly restart the DSP and check that a new transaction
# succeeds within a bounded recovery time and that the DSP did not crash,
# recording each cycle.

INVOCATION_CWD="$PWD"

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

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_diag.sh"

SUITE_NAME="FastRPC_SSR_Stress"
TESTNAME="$SUITE_NAME" # testcase reported, set with --result-name

test_path=$(find_test_case_by_name "$SUITE_NAME")
cd "$test_path" || exit 1

# --- Tunables (override via env or CLI) ----------------------------------------
DOMAIN_NAME="${DOMAIN_NAME:-adsp}" # DSP to restart: adsp or cdsp
CYCLES="${CYCLES:-10}" # restart cycles
BOOT_TO="${BOOT_TO:-30}" # boot readiness deadline before the baseline (s)
STOP_TO="${STOP_TO:-10}" # remoteproc stop timeout (s)
START_TO="${START_TO:-20}" # remoteproc start timeout (s)
RECOVERY_TO="${RECOVERY_TO:-30}" # deadline for a transaction after a restart (s)
TIMEOUT="${TIMEOUT:-60}" # timeout of each fastrpc_test transaction, capped by the time left after a restart (s)
SETTLE="${SETTLE:-5}" # delay between cycles (s)
POLL_I="${POLL_I:-1}" # state and recovery poll interval (s)
BIN_DIR="${BIN_DIR:-/usr/bin}" # directory containing fastrpc_test

usage() {
    cat >&2 <<EOF
Usage: $0 [options]
  --domain-name NAME  DSP to restart, adsp or cdsp (default: $DOMAIN_NAME)
  --cycles N          Restart cycles (default: $CYCLES, at most 1000)
  --boot-to SEC       Boot readiness deadline before the baseline (default: $BOOT_TO)
  --stop-to SEC       Remoteproc stop timeout (default: $STOP_TO)
  --start-to SEC      Remoteproc start timeout (default: $START_TO)
  --recovery-to SEC   Deadline for a FastRPC transaction after a restart (default: $RECOVERY_TO)
  --timeout SEC       Timeout of each fastrpc_test transaction, capped after a
                      restart by the time left before --recovery-to (default: $TIMEOUT)
  --settle SEC        Delay between cycles (default: $SETTLE)
  --bin-dir DIR       Directory containing fastrpc_test (default: $BIN_DIR)
  --result-name NAME  Testcase to report, also naming its result file and
                      diagnostics, e.g. for a variant (default: $SUITE_NAME)
Options other than --result-name can also be set through the variable named
after them in capitals, e.g. CYCLES=20. Command-line options win.
EOF
}

# The result file is named after --result-name, so the options are parsed
# before it is set up, and an invalid option is only reported then.
ARG_ERROR=""

# require_value OPTION COUNT: unless OPTION was given a value, set ARG_ERROR
# and return 1
require_value() {
    if [ "$2" -lt 2 ]; then
        ARG_ERROR="Missing value for $1"
        return 1
    fi
}

# check_count NAME VALUE MIN MAX: fail unless VALUE is a decimal in MIN..MAX
check_count() {
    case "$2" in
        ''|*[!0-9]*|0[0-9]*)
            test_result_finish FAIL "$1 requires a decimal count without leading zeros"
            ;;
    esac
    if [ "${#2}" -gt 5 ] || [ "$2" -lt "$3" ] || [ "$2" -gt "$4" ]; then
        test_result_finish FAIL "$1 must be between $3 and $4"
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --domain-name)
            require_value "$1" $# || break
            DOMAIN_NAME="$2"
            shift 2
            ;;
        --cycles)
            require_value "$1" $# || break
            CYCLES="$2"
            shift 2
            ;;
        --boot-to)
            require_value "$1" $# || break
            BOOT_TO="$2"
            shift 2
            ;;
        --stop-to)
            require_value "$1" $# || break
            STOP_TO="$2"
            shift 2
            ;;
        --start-to)
            require_value "$1" $# || break
            START_TO="$2"
            shift 2
            ;;
        --recovery-to)
            require_value "$1" $# || break
            RECOVERY_TO="$2"
            shift 2
            ;;
        --timeout)
            require_value "$1" $# || break
            TIMEOUT="$2"
            shift 2
            ;;
        --settle)
            require_value "$1" $# || break
            SETTLE="$2"
            shift 2
            ;;
        --bin-dir)
            require_value "$1" $# || break
            BIN_DIR="$2"
            shift 2
            ;;
        --result-name)
            require_value "$1" $# || break
            TESTNAME="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            ARG_ERROR="Unknown argument: $1"
            break
            ;;
    esac
done

if ! test_result_valid_name "$TESTNAME"; then
    log_error "Invalid --result-name $TESTNAME, use letters, digits and '_', '.', ':' or '-'"
    exit 1
fi
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

log_info "-----------------------------------------------------------------------------------------"
log_info "------------------- Starting $TESTNAME Testcase ----------------------------"

if [ -n "$ARG_ERROR" ]; then
    log_fail "$ARG_ERROR"
    usage
    test_result_finish FAIL "Invalid or incomplete argument, see usage"
fi

check_count --cycles "$CYCLES" 1 1000
check_count --boot-to "$BOOT_TO" 0 86400
check_count --stop-to "$STOP_TO" 1 86400
check_count --start-to "$START_TO" 1 86400
check_count --recovery-to "$RECOVERY_TO" 1 86400
check_count --timeout "$TIMEOUT" 1 86400
check_count --settle "$SETTLE" 0 86400

case "$DOMAIN_NAME" in
    adsp|cdsp)
        ;;
    *)
        test_result_finish FAIL "Unsupported --domain-name $DOMAIN_NAME, use adsp or cdsp"
        ;;
esac

log_info "Tunables: DOMAIN_NAME=$DOMAIN_NAME CYCLES=$CYCLES BOOT_TO=$BOOT_TO STOP_TO=$STOP_TO START_TO=$START_TO RECOVERY_TO=$RECOVERY_TO TIMEOUT=$TIMEOUT SETTLE=$SETTLE BIN_DIR=$BIN_DIR"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sleep basename mkdir mktemp date cat find tr; then
    test_result_finish SKIP "FastRPC SSR stress requires image-provided shell tools"
fi
if [ ! -x "$BIN_DIR/fastrpc_test" ]; then
    test_result_finish SKIP "fastrpc_test is unavailable, expected $BIN_DIR/fastrpc_test"
fi

# FastRPC domain ID of the selected DSP, e.g. 3 for cdsp
FRPC_DOMAIN=$(name_to_domain "$DOMAIN_NAME")
if [ -z "$FRPC_DOMAIN" ]; then
    test_result_finish FAIL "Cannot map --domain-name $DOMAIN_NAME to a FastRPC domain ID, check that the image's tr and awk work"
fi

OUT_DIR=$(test_create_run_directory "$INVOCATION_CWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create diagnostics under CWD=$INVOCATION_CWD"
log_info "Diagnostics: $OUT_DIR"

# The remoteproc of exactly this domain, e.g. CDSP and not CDSP1, as
# "state|path|firmware|name", preferring a running one
entry=$(fastrpc_remoteproc_domain_state "$FRPC_DOMAIN") || entry=""
if [ -z "$entry" ]; then
    fastrpc_dt_has_domain_remoteproc "$FRPC_DOMAIN"
    case $? in
        0)
            ;;
        1)
            test_result_finish SKIP "No $DOMAIN_NAME remoteproc found, and none is enabled in DT"
            ;;
        *)
            test_result_finish FAIL "No $DOMAIN_NAME remoteproc found, and the runtime DT could not be scanned to tell whether one is enabled"
            ;;
    esac
    # Enabled in DT but not registered: keep the kernel messages of its probe
    scan_dmesg_errors "$OUT_DIR/probe" "remoteproc|qcom.*pas|qcom_q6v5" "not a crash|non-fatal" || true
    log_file_with_label_escaped DSP-PROBE "$OUT_DIR/probe/dmesg_errors.log" 50
    test_result_finish FAIL "$DOMAIN_NAME is enabled in DT but no remoteproc is registered, see $OUT_DIR/probe"
fi
rstate=${entry%%|*}
rpath=$(printf '%s\n' "$entry" | awk -F'|' '{print $2}')
inst_id=$(basename "$rpath")
log_info "$DOMAIN_NAME: $inst_id state=$rstate"

SSR_OWNED_PATH=""

# cleanup_ssr
# Restart the DSP if this test stopped it and left it stopped.
cleanup_ssr() {
    if [ -n "$SSR_OWNED_PATH" ]; then
        if remoteproc_restore_running "$SSR_OWNED_PATH" "$START_TO" "$POLL_I"; then
            SSR_OWNED_PATH=""
        else
            log_fail "DSP state restoration failed: $SSR_OWNED_PATH"
            return 1
        fi
    fi
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup_ssr
trap cleanup_ssr 0
trap 'test_result_finish FAIL "FastRPC SSR stress interrupted"' HUP INT TERM

# fastrpc_transaction TIMEOUT LOG
# Run one fastrpc_test transaction on the selected DSP, in a signed PD.
# Returns: as fastrpc_run_transaction().
fastrpc_transaction() {
    fastrpc_run_transaction "$BIN_DIR" "$1" "$2" -d "$FRPC_DOMAIN" -t linux -U 0
}

# wait_fastrpc_recovery DIR
# Retry transactions until one succeeds within RECOVERY_TO, each bounded by
# TIMEOUT and by the time left, keeping each attempt's output in DIR and its
# outcome in DIR/attempts.log. Sets RECOVERY_SECONDS, RECOVERY_ATTEMPTS and,
# after an attempt, RECOVERY_LAST_LOG and RECOVERY_RESULT, the outcome of the
# last attempt: pass, fail, timeout, or late for a success past RECOVERY_TO.
# Returns: 0 once a transaction succeeded in time, 1 otherwise.
wait_fastrpc_recovery() {
    wfr_start=$(get_monotonic_seconds)
    RECOVERY_ATTEMPTS=0
    RECOVERY_LAST_LOG=""
    RECOVERY_RESULT=""
    : >"$1/attempts.log"
    while :; do
        RECOVERY_SECONDS=$(($(get_monotonic_seconds) - wfr_start))
        wfr_left=$((RECOVERY_TO - RECOVERY_SECONDS))
        if [ "$wfr_left" -le 0 ]; then
            return 1
        fi
        if fastrpc_domain_endpoint_available "$FRPC_DOMAIN"; then
            wfr_timeout=$TIMEOUT
            if [ "$wfr_left" -lt "$wfr_timeout" ]; then
                wfr_timeout=$wfr_left
            fi
            RECOVERY_ATTEMPTS=$((RECOVERY_ATTEMPTS + 1))
            RECOVERY_LAST_LOG="$1/transaction$RECOVERY_ATTEMPTS.log"
            if fastrpc_transaction "$wfr_timeout" "$RECOVERY_LAST_LOG"; then
                RECOVERY_RESULT=pass
            elif [ "$FASTRPC_TRANSACTION_RC" -eq 124 ]; then
                RECOVERY_RESULT=timeout
            else
                RECOVERY_RESULT=fail
            fi
            wfr_end=$(($(get_monotonic_seconds) - wfr_start))
            if [ "$RECOVERY_RESULT" = pass ] && [ "$wfr_end" -gt "$RECOVERY_TO" ]; then
                RECOVERY_RESULT=late
            fi
            printf 'attempt=%s start=%ss end=%ss timeout=%ss exit=%s result=%s log=%s\n' \
                "$RECOVERY_ATTEMPTS" "$RECOVERY_SECONDS" "$wfr_end" "$wfr_timeout" \
                "$FASTRPC_TRANSACTION_RC" "$RECOVERY_RESULT" "$RECOVERY_LAST_LOG" >>"$1/attempts.log"
            RECOVERY_SECONDS=$wfr_end
            case "$RECOVERY_RESULT" in
                pass)
                    return 0
                    ;;
                late)
                    return 1
                    ;;
            esac
        fi
        sleep "$POLL_I"
    done
}

# --- Fresh-boot baseline ---------------------------------------------------------
if ! wait_remoteproc_boot_ready "$rpath" "$BOOT_TO" "$POLL_I" "$OUT_DIR/boot" "$rstate"; then
    test_result_finish FAIL "$inst_id: not ready, or crashed earlier in this boot, which this test needs to start from, see $OUT_DIR/boot"
fi
fastrpc_setup_runtime_layout
if ! fastrpc_transaction "$TIMEOUT" "$OUT_DIR/baseline.log"; then
    log_file_with_label_escaped FASTRPC "$OUT_DIR/baseline.log" 200
    baseline_status="exit status $FASTRPC_TRANSACTION_RC"
    if [ "$FASTRPC_TRANSACTION_RC" -eq 0 ]; then
        baseline_status="no success reported"
    fi
    test_result_finish FAIL "Baseline FastRPC transaction on $DOMAIN_NAME failed before any restart, $baseline_status, see $OUT_DIR/baseline.log"
fi
test_result_record PASS "Baseline FastRPC transaction on $DOMAIN_NAME"

# --- Restart cycles -----------------------------------------------------------------
failed=0
cycle=1
while [ "$cycle" -le "$CYCLES" ]; do
    cdir="$OUT_DIR/cycle$cycle"
    mkdir -p "$cdir"
    log_info "$inst_id: restart cycle $cycle/$CYCLES"
    scan_dmesg_errors "$cdir/before" "remoteproc|qcom.*pas|qcom_q6v5|fastrpc" "not a crash|non-fatal" || true

    t0=$(get_monotonic_seconds)
    SSR_OWNED_PATH="$rpath"
    if ! stop_remoteproc "$rpath" "$STOP_TO" "$POLL_I"; then
        test_result_record FAIL "cycle $cycle/$CYCLES: $inst_id stop failed"
        failed=1
        break
    fi
    t1=$(get_monotonic_seconds)
    if ! start_remoteproc "$rpath" "$START_TO" "$POLL_I"; then
        test_result_record FAIL "cycle $cycle/$CYCLES: $inst_id start failed"
        failed=1
        break
    fi
    SSR_OWNED_PATH=""
    t2=$(get_monotonic_seconds)

    wait_fastrpc_recovery "$cdir"
    recovery_rc=$?

    # A DSP crash during the restart or the transactions fails the cycle, even
    # when the DSP recovered from it and a later transaction succeeded
    if ! wait_remoteproc_boot_ready "$rpath" "$START_TO" "$POLL_I" "$cdir/restart-health" running; then
        test_result_record FAIL "cycle $cycle/$CYCLES: $inst_id crashed or is not running after the restart, see $cdir/restart-health"
        failed=1
    fi

    if [ "$recovery_rc" -ne 0 ]; then
        log_file_with_label FASTRPC-ATTEMPTS "$cdir/attempts.log"
        if [ -n "$RECOVERY_LAST_LOG" ]; then
            log_file_with_label_escaped FASTRPC "$RECOVERY_LAST_LOG" 200
        fi
        if [ "$RECOVERY_ATTEMPTS" -eq 0 ]; then
            test_result_record FAIL "cycle $cycle/$CYCLES: no FastRPC endpoint for $DOMAIN_NAME appeared within ${RECOVERY_TO}s of the restart, see $cdir"
        elif [ "$RECOVERY_RESULT" = late ]; then
            test_result_record FAIL "cycle $cycle/$CYCLES: a FastRPC transaction only succeeded after ${RECOVERY_SECONDS}s, past the ${RECOVERY_TO}s recovery deadline ($RECOVERY_ATTEMPTS attempts), see $cdir/attempts.log"
        else
            test_result_record FAIL "cycle $cycle/$CYCLES: no FastRPC transaction succeeded within ${RECOVERY_TO}s of the restart ($RECOVERY_ATTEMPTS attempts, the last one: $RECOVERY_RESULT, exit status $FASTRPC_TRANSACTION_RC), see $cdir/attempts.log"
        fi
        (
            cd "$OUT_DIR" || exit 1
            dump_rproc_logs "$rpath" "cycle$cycle-not-recovered"
        )
        failed=1
    fi
    if [ "$failed" -ne 0 ]; then
        break
    fi

    scan_dmesg_errors "$cdir/after" "remoteproc|qcom.*pas|qcom_q6v5|fastrpc" "not a crash|non-fatal" || true
    kernel_fault_scan "$cdir/before/dmesg_snapshot.log" "$cdir/after/dmesg_snapshot.log" \
        "$cdir/kernel_faults.log"
    case $? in
        0)
            log_file_with_label_escaped KERNEL-FAULT "$cdir/kernel_faults.log"
            test_result_record FAIL "cycle $cycle/$CYCLES: kernel faults during the restart, see $cdir/kernel_faults.log"
            failed=1
            break
            ;;
        1)
            ;;
        *)
            test_result_record FAIL "cycle $cycle/$CYCLES: kernel fault scan unavailable, provide readable timestamped kernel logs, see $cdir"
            failed=1
            break
            ;;
    esac

    log_info "[FASTRPC-SSR] cycle=$cycle stop=$((t1 - t0))s start=$((t2 - t1))s recovery=${RECOVERY_SECONDS}s attempts=$RECOVERY_ATTEMPTS"
    test_result_record PASS "cycle $cycle/$CYCLES: stop $((t1 - t0))s, start $((t2 - t1))s, FastRPC transaction after ${RECOVERY_SECONDS}s ($RECOVERY_ATTEMPTS attempts)"

    cycle=$((cycle + 1))
    if [ "$cycle" -le "$CYCLES" ] && [ "$SETTLE" -gt 0 ]; then
        sleep "$SETTLE"
    fi
done

if [ "$failed" -ne 0 ]; then
    test_result_finish FAIL "$TESTNAME failed in cycle $cycle/$CYCLES"
fi
test_result_finish PASS "$CYCLES restart cycles of $DOMAIN_NAME with FastRPC recovery"
