#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC daemon kill stability: repeat the daemon SIGKILL cycle and check on every
# iteration respawn, endpoint reattach, a transaction, the daemon fd and task
# counts against the first respawned daemon, the unit restart counter and the
# kernel log, so that a leak or a degrading respawn shows up.

INVOCATION_CWD="$PWD"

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
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc_daemon.sh"

SUITE_NAME="FastRPC_Daemon_Kill_Recovery_Stability"
TESTNAME="$SUITE_NAME"

test_path=$(find_test_case_by_name "$SUITE_NAME")
cd "$test_path" || exit 1

DOMAIN_NAME="${DOMAIN_NAME:-adsp}" # adsp, cdsp, cdsp1 or gdsp0
KILL_TO="${KILL_TO:-5}" # Old daemon must be gone within (s)
RESPAWN_TO="${RESPAWN_TO:-15}" # New daemon active/running and endpoint reopened within (s)
RECOVERY_TO="${RECOVERY_TO:-30}" # Transaction must succeed within, from the kill (s)
TIMEOUT="${TIMEOUT:-60}" # Timeout of each fastrpc_test run (s)
BOOT_TO="${BOOT_TO:-30}" # DSP readiness deadline before the baseline (s)
SETTLE="${SETTLE:-2}" # Delay between cycles (s)
RESPAWN_POLICY="${RESPAWN_POLICY:-auto}" # auto or manual
BIN_DIR="${BIN_DIR:-/usr/bin}" # Directory containing fastrpc_test
ITERATIONS="${ITERATIONS:-20}" # Kill cycles
DURATION="${DURATION:-480}" # Stop after this many seconds when above 0, at most --iterations cycles
FD_SLACK="${FD_SLACK:-2}" # Allowed fd growth of a respawned daemon over the first one
TASK_SLACK="${TASK_SLACK:-2}" # Allowed task growth of a respawned unit over the first one
SLAB_SLACK_KB="${SLAB_SLACK_KB:-32768}" # Allowed Slab growth over the first cycle (kB)
POLL_I="${POLL_I:-1}"

usage() {
    cat >&2 <<USAGE
Usage: $0 [options]
  --domain-name V      adsp, cdsp, cdsp1 or gdsp0 (default: $DOMAIN_NAME)
  --kill-to V          Old daemon must be gone within (s) (default: $KILL_TO)
  --respawn-to V       New daemon active/running and endpoint reopened within (s) (default: $RESPAWN_TO)
  --recovery-to V      Transaction must succeed within, from the kill (s) (default: $RECOVERY_TO)
  --timeout V          Timeout of each fastrpc_test run (s) (default: $TIMEOUT)
  --boot-to V          DSP readiness deadline before the baseline (s) (default: $BOOT_TO)
  --settle V           Delay between cycles (s) (default: $SETTLE)
  --respawn-policy V   auto or manual (default: $RESPAWN_POLICY)
  --bin-dir V          Directory containing fastrpc_test (default: $BIN_DIR)
  --iterations V       Kill cycles (default: $ITERATIONS)
  --duration V         Stop after this many seconds when above 0, at most --iterations cycles (default: $DURATION)
  --fd-slack V         Allowed fd growth of a respawned daemon over the first one (default: $FD_SLACK)
  --task-slack V       Allowed task growth of a respawned unit over the first one (default: $TASK_SLACK)
  --slab-slack V       Allowed Slab growth over the first cycle (kB) (default: $SLAB_SLACK_KB)
  --result-name NAME     Testcase to report (default: $SUITE_NAME)
Options other than --result-name can also be set through the variable named
after them in capitals. Command-line options win.
USAGE
}

ARG_ERROR=""

require_value() {
    if [ "$2" -lt 2 ]; then
        ARG_ERROR="Missing value for $1"
        return 1
    fi
}

check_count() {
    case "$2" in
        ''|*[!0-9]*|0[0-9]*)
            test_result_finish FAIL "$1 requires a decimal count without leading zeros"
            ;;
    esac
    if [ "${#2}" -gt 7 ] || [ "$2" -lt "$3" ] || [ "$2" -gt "$4" ]; then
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
        --kill-to)
            require_value "$1" $# || break
            KILL_TO="$2"
            shift 2
            ;;
        --respawn-to)
            require_value "$1" $# || break
            RESPAWN_TO="$2"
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
        --boot-to)
            require_value "$1" $# || break
            BOOT_TO="$2"
            shift 2
            ;;
        --settle)
            require_value "$1" $# || break
            SETTLE="$2"
            shift 2
            ;;
        --respawn-policy)
            require_value "$1" $# || break
            RESPAWN_POLICY="$2"
            shift 2
            ;;
        --bin-dir)
            require_value "$1" $# || break
            BIN_DIR="$2"
            shift 2
            ;;
        --iterations)
            require_value "$1" $# || break
            ITERATIONS="$2"
            shift 2
            ;;
        --duration)
            require_value "$1" $# || break
            DURATION="$2"
            shift 2
            ;;
        --fd-slack)
            require_value "$1" $# || break
            FD_SLACK="$2"
            shift 2
            ;;
        --task-slack)
            require_value "$1" $# || break
            TASK_SLACK="$2"
            shift 2
            ;;
        --slab-slack)
            require_value "$1" $# || break
            SLAB_SLACK_KB="$2"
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

log_info "------------------- Starting $TESTNAME Testcase ----------------------------"

if [ -n "$ARG_ERROR" ]; then
    log_fail "$ARG_ERROR"
    usage
    test_result_finish FAIL "Invalid or incomplete argument, see usage"
fi

check_count --kill-to "$KILL_TO" 1 3600
check_count --respawn-to "$RESPAWN_TO" 1 3600
check_count --recovery-to "$RECOVERY_TO" 1 86400
check_count --timeout "$TIMEOUT" 1 86400
check_count --boot-to "$BOOT_TO" 0 86400
check_count --settle "$SETTLE" 0 86400
check_count --iterations "$ITERATIONS" 1 1000
check_count --duration "$DURATION" 0 86400
check_count --fd-slack "$FD_SLACK" 0 1000
check_count --task-slack "$TASK_SLACK" 0 1000
check_count --slab-slack "$SLAB_SLACK_KB" 0 4000000

case "$DOMAIN_NAME" in
    adsp|cdsp|cdsp1|gdsp0)
        ;;
    *)
        test_result_finish FAIL "Unsupported --domain-name $DOMAIN_NAME, use adsp, cdsp, cdsp1 or gdsp0"
        ;;
esac
case "$RESPAWN_POLICY" in
    auto|manual)
        ;;
    *)
        test_result_finish FAIL "Unsupported --respawn-policy $RESPAWN_POLICY, use auto or manual"
        ;;
esac

UNIT="${DOMAIN_NAME}rpcd.service"
log_info "Tunables: UNIT=$UNIT DOMAIN_NAME=$DOMAIN_NAME KILL_TO=$KILL_TO RESPAWN_TO=$RESPAWN_TO RECOVERY_TO=$RECOVERY_TO TIMEOUT=$TIMEOUT BOOT_TO=$BOOT_TO SETTLE=$SETTLE RESPAWN_POLICY=$RESPAWN_POLICY BIN_DIR=$BIN_DIR ITERATIONS=$ITERATIONS DURATION=$DURATION FD_SLACK=$FD_SLACK TASK_SLACK=$TASK_SLACK SLAB_SLACK_KB=$SLAB_SLACK_KB"

fdk_check_prerequisites

OUT_DIR=$(test_create_run_directory "$INVOCATION_CWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create diagnostics under CWD=$INVOCATION_CWD"
log_info "Diagnostics: $OUT_DIR"

# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=fdk_cleanup
trap fdk_cleanup 0
trap 'test_result_finish FAIL "FastRPC_Daemon_Kill_Recovery_Stability interrupted"' HUP INT TERM

fdk_baseline
TSV="$OUT_DIR/cycles.tsv"
printf 'cycle\told_pid\tnew_pid\trespawn_ms\trecovery_ms\tfds\ttasks\tnrestarts\tmemavail_kb\tslab_kb\n' >"$TSV"
start_s=$(get_monotonic_seconds)
failed=0
duration_hit=0
ref_fds=""
ref_tasks=""
ref_slab=""
cycle=1
while [ "$cycle" -le "$ITERATIONS" ]; do
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - start_s)) -ge "$DURATION" ]; then
        log_info "DURATION=${DURATION}s reached after $((cycle - 1)) cycles"
        duration_hit=1
        break
    fi
    cdir="$OUT_DIR/cycle$cycle"
    log_info "cycle $cycle/$ITERATIONS"
    if ! fdk_kill_cycle "$cdir" || ! fdk_health_check "$cdir"; then
        log_file_with_label FASTRPC-ATTEMPTS "$cdir/attempts.log"
        test_result_record FAIL "cycle $cycle/$ITERATIONS: $FDK_FAIL"
        failed=1
        break
    fi
    fds=$(fdk_fd_count "$FDK_NEW_PID")
    tasks=$(fdk_unit_prop TasksCurrent)
    nrestarts=$(fdk_unit_prop NRestarts)
    memavail=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null)
    slab=$(awk '/^Slab:/ {print $2}' /proc/meminfo 2>/dev/null)
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$cycle" "$FDK_OLD_PID" "$FDK_NEW_PID" "$FDK_RESPAWN_MS" "$FDK_RECOVERY_MS" "$fds" "$tasks" "$nrestarts" "$memavail" "$slab" >>"$TSV"
    log_info "[STABILITY] cycle=$cycle new_pid=$FDK_NEW_PID respawn=${FDK_RESPAWN_MS}ms recovery=${FDK_RECOVERY_MS}ms fds=$fds tasks=$tasks NRestarts=$nrestarts MemAvailable=${memavail}kB Slab=${slab}kB"
    if [ -z "$ref_fds" ]; then
        ref_fds=$fds
        ref_tasks=$tasks
    fi
    case "$slab" in
        ''|*[!0-9]*)
            ;;
        *)
            if [ -z "$ref_slab" ]; then
                ref_slab=$slab
            fi
            if [ "$slab" -gt $((ref_slab + SLAB_SLACK_KB)) ]; then
                test_result_record FAIL "cycle $cycle/$ITERATIONS: Slab is ${slab}kB, ${ref_slab}kB after the first cycle (slack ${SLAB_SLACK_KB}kB), kernel memory grows with each daemon kill"
                failed=1
                break
            fi
            ;;
    esac
    case "$fds" in ''|*[!0-9]*) fds=0 ;; esac
    if [ "$fds" -gt $((ref_fds + FD_SLACK)) ]; then
        fdk_dump_fds "$FDK_NEW_PID"
        test_result_record FAIL "cycle $cycle/$ITERATIONS: respawned daemon pid $FDK_NEW_PID has $fds fds, first respawned daemon had $ref_fds (slack $FD_SLACK)"
        failed=1
        break
    fi
    case "$tasks" in
        ''|*[!0-9]*)
            ;;
        *)
            if [ "$tasks" -gt $((ref_tasks + TASK_SLACK)) ]; then
                test_result_record FAIL "cycle $cycle/$ITERATIONS: $UNIT has $tasks tasks, first respawn had $ref_tasks (slack $TASK_SLACK), a killed daemon left tasks behind"
                failed=1
                break
            fi
            ;;
    esac
    if [ "$RESPAWN_POLICY" = auto ]; then
        case "$FDK_NRESTARTS_BEFORE:$nrestarts" in
            *[!0-9:]*|:*|*:)
                ;;
            *)
                if [ $((nrestarts - FDK_NRESTARTS_BEFORE)) -ne 1 ]; then
                    test_result_record FAIL "cycle $cycle/$ITERATIONS: NRestarts went from $FDK_NRESTARTS_BEFORE to $nrestarts for one kill, expected +1, so systemd restarted the daemon more or less often than it was killed"
                    failed=1
                    break
                fi
                ;;
        esac
    fi
    test_result_record PASS "cycle $cycle/$ITERATIONS: pid $FDK_NEW_PID, respawn ${FDK_RESPAWN_MS}ms, transaction after ${FDK_RECOVERY_MS}ms, $fds fds"
    cycle=$((cycle + 1))
    if [ "$SETTLE" -gt 0 ]; then
        sleep "$SETTLE"
    fi
done

done_cycles=$((cycle - 1))
log_file_with_label STABILITY "$TSV"
fdk_stats_load "$TSV" 4
log_info "[SUMMARY] respawn ms: n=$FDK_N min=$FDK_MIN median=$FDK_MEDIAN max=$FDK_MAX avg=$FDK_AVG"
if [ "$failed" -ne 0 ]; then
    test_result_finish FAIL "$TESTNAME failed in cycle $cycle/$ITERATIONS"
fi
if [ "$done_cycles" -lt 1 ]; then
    test_result_finish FAIL "No kill cycle completed, DURATION=$DURATION"
fi
min_cycles=5
if [ "$ITERATIONS" -lt "$min_cycles" ]; then
    min_cycles="$ITERATIONS"
fi
if [ "$duration_hit" -eq 1 ] && [ "$done_cycles" -lt "$min_cycles" ]; then
    test_result_finish FAIL "DURATION=${DURATION}s ended the run after $done_cycles of $min_cycles required kill cycles (ITERATIONS=$ITERATIONS), too few to compare fd, task and slab counts, raise --duration"
fi
test_result_finish PASS "$done_cycles daemon kills of $UNIT with stable fd, task and restart counts"
