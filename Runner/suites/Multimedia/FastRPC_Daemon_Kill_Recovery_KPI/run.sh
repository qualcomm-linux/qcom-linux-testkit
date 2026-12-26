#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC daemon kill KPI: measure the respawn time and the time to a working
# FastRPC transaction after a daemon SIGKILL, with warm-up cycles, several
# samples and min/median/max in a results table.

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

SUITE_NAME="FastRPC_Daemon_Kill_Recovery_KPI"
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
WARMUP="${WARMUP:-2}" # Warm-up kill cycles, not measured
SAMPLES="${SAMPLES:-10}" # Measured kill cycles
RESPAWN_GOAL_MS="${RESPAWN_GOAL_MS:-0}" # Optional goal for the median respawn time, 0 = report only
RECOVERY_GOAL_MS="${RECOVERY_GOAL_MS:-0}" # Optional goal for the median recovery time, 0 = report only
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
  --warmup V           Warm-up kill cycles, not measured (default: $WARMUP)
  --samples V          Measured kill cycles (default: $SAMPLES)
  --respawn-goal-ms V  Optional goal for the median respawn time, 0 = report only (default: $RESPAWN_GOAL_MS)
  --recovery-goal-ms V Optional goal for the median recovery time, 0 = report only (default: $RECOVERY_GOAL_MS)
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
        --warmup)
            require_value "$1" $# || break
            WARMUP="$2"
            shift 2
            ;;
        --samples)
            require_value "$1" $# || break
            SAMPLES="$2"
            shift 2
            ;;
        --respawn-goal-ms)
            require_value "$1" $# || break
            RESPAWN_GOAL_MS="$2"
            shift 2
            ;;
        --recovery-goal-ms)
            require_value "$1" $# || break
            RECOVERY_GOAL_MS="$2"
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
check_count --warmup "$WARMUP" 0 100
check_count --samples "$SAMPLES" 3 1000
check_count --respawn-goal-ms "$RESPAWN_GOAL_MS" 0 3600000
check_count --recovery-goal-ms "$RECOVERY_GOAL_MS" 0 3600000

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
log_info "Tunables: UNIT=$UNIT DOMAIN_NAME=$DOMAIN_NAME KILL_TO=$KILL_TO RESPAWN_TO=$RESPAWN_TO RECOVERY_TO=$RECOVERY_TO TIMEOUT=$TIMEOUT BOOT_TO=$BOOT_TO SETTLE=$SETTLE RESPAWN_POLICY=$RESPAWN_POLICY BIN_DIR=$BIN_DIR WARMUP=$WARMUP SAMPLES=$SAMPLES RESPAWN_GOAL_MS=$RESPAWN_GOAL_MS RECOVERY_GOAL_MS=$RECOVERY_GOAL_MS"

fdk_check_prerequisites

OUT_DIR=$(test_create_run_directory "$INVOCATION_CWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create diagnostics under CWD=$INVOCATION_CWD"
log_info "Diagnostics: $OUT_DIR"

# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=fdk_cleanup
trap fdk_cleanup 0
trap 'test_result_finish FAIL "FastRPC_Daemon_Kill_Recovery_KPI interrupted"' HUP INT TERM

fdk_baseline
TSV="$OUT_DIR/cycles.tsv"
printf 'cycle\told_pid\tnew_pid\tgone_ms\trespawn_ms\trecovery_ms\n' >"$TSV"
total=$((WARMUP + SAMPLES))
failed=0
cycle=1
while [ "$cycle" -le "$total" ]; do
    cdir="$OUT_DIR/cycle$cycle"
    kind=sample
    if [ "$cycle" -le "$WARMUP" ]; then
        kind=warmup
    fi
    log_info "cycle $cycle/$total ($kind)"
    if ! fdk_kill_cycle "$cdir" || ! fdk_health_check "$cdir"; then
        log_file_with_label FASTRPC-ATTEMPTS "$cdir/attempts.log"
        test_result_record FAIL "cycle $cycle/$total ($kind): $FDK_FAIL"
        failed=1
        break
    fi
    log_info "[KPI-SAMPLE] cycle=$cycle kind=$kind gone=${FDK_GONE_MS}ms respawn=${FDK_RESPAWN_MS}ms recovery=${FDK_RECOVERY_MS}ms"
    if [ "$kind" = sample ]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$cycle" "$FDK_OLD_PID" "$FDK_NEW_PID" "$FDK_GONE_MS" "$FDK_RESPAWN_MS" "$FDK_RECOVERY_MS" >>"$TSV"
    fi
    cycle=$((cycle + 1))
    if [ "$cycle" -le "$total" ] && [ "$SETTLE" -gt 0 ]; then
        sleep "$SETTLE"
    fi
done

log_file_with_label KPI-SAMPLES "$TSV"
if [ "$failed" -ne 0 ]; then
    test_result_finish FAIL "$TESTNAME: a kill cycle failed, the measurement is invalid"
fi

fdk_stats_load "$TSV" 4
log_info "[KPI] daemon_gone_ms: n=$FDK_N min=$FDK_MIN median=$FDK_MEDIAN max=$FDK_MAX avg=$FDK_AVG"
fdk_stats_load "$TSV" 5
respawn_n=$FDK_N
respawn_median=$FDK_MEDIAN
log_info "[KPI] respawn_ms: n=$FDK_N min=$FDK_MIN median=$FDK_MEDIAN max=$FDK_MAX avg=$FDK_AVG"
fdk_stats_load "$TSV" 6
recovery_median=$FDK_MEDIAN
log_info "[KPI] recovery_ms: n=$FDK_N min=$FDK_MIN median=$FDK_MEDIAN max=$FDK_MAX avg=$FDK_AVG"
{
    printf 'metric\tunit\tmin\tmedian\tmax\tavg\n'
    printf 'respawn\tms\t%s\n' "$(fdk_stats "$TSV" 5 | awk '{print $2 "\t" $3 "\t" $4 "\t" $5}')"
    printf 'recovery\tms\t%s\n' "$(fdk_stats "$TSV" 6 | awk '{print $2 "\t" $3 "\t" $4 "\t" $5}')"
} >"$OUT_DIR/kpi_summary.tsv"
log_file_with_label KPI-TABLE "$OUT_DIR/kpi_summary.tsv"
log_info "[KPI] workload: SIGKILL of $UNIT, warm-up $WARMUP, samples $SAMPLES, Restart=$FDK_RESTART_POLICY RestartUSec=$(fdk_unit_prop RestartUSec)"

if [ "$respawn_n" -lt "$SAMPLES" ]; then
    test_result_finish FAIL "Only $respawn_n of $SAMPLES samples were recorded"
fi
if [ "$RESPAWN_GOAL_MS" -gt 0 ] && [ "$respawn_median" -gt "$RESPAWN_GOAL_MS" ]; then
    test_result_finish FAIL "Median respawn ${respawn_median}ms exceeds the goal ${RESPAWN_GOAL_MS}ms"
fi
if [ "$RECOVERY_GOAL_MS" -gt 0 ] && [ "$recovery_median" -gt "$RECOVERY_GOAL_MS" ]; then
    test_result_finish FAIL "Median recovery ${recovery_median}ms exceeds the goal ${RECOVERY_GOAL_MS}ms"
fi
test_result_finish PASS "KPI measured over $SAMPLES samples: respawn median ${respawn_median}ms, recovery median ${recovery_median}ms"
