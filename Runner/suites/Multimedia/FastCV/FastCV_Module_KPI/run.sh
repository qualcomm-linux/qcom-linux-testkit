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
. "$TOOLS/lib_fastcv.sh"
TESTNAME="FastCV_Module_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
RESULT_DIR="$SCRIPT_DIR/results/$TESTNAME/run-$(date '+%Y%m%d-%H%M%S')-$$"
EXPECTED_LIST="$RESULT_DIR/fastcv_expected_modules.list"
EXPECTED_COUNT=0
DSP_TARGET=0
WORKER_PIDS=""

FASTCV_TEST_BINARY="${FASTCV_TEST_BINARY:-}"
FASTCV_TEST_DATA_DIR="${FASTCV_TEST_DATA_DIR:-}"
FASTCV_TEST_TARGET="${FASTCV_TEST_TARGET:-6}"
FASTCV_TEST_EXPECTED_MODULES="${FASTCV_TEST_EXPECTED_MODULES:-table}"
FASTCV_TEST_LOOPS="${FASTCV_TEST_LOOPS:-1}"
FASTCV_TEST_TIMEOUT="${FASTCV_TEST_TIMEOUT:-600}"
FASTCV_TEST_SAMPLES="${FASTCV_TEST_SAMPLES:-3}"
FASTCV_TEST_WARMUP="${FASTCV_TEST_WARMUP:-1}"
FASTCV_TEST_MAX_MEDIAN_S="${FASTCV_TEST_MAX_MEDIAN_S:-}"

# usage
# Print options. Output: help text on stdout. Returns: 0.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh --binary PATH --data-dir DIR [options]" \
        "  --binary PATH        Sideloaded fastcv_test executable" \
        "  --data-dir DIR       Matching data directory with FastCVTestTable.csv" \
        "  --target N           One of 0,2,4,6,8, default: 6 (0 and 8 need CDSP)" \
        "  --expected-modules LIST|table  Modules that must PASS, default: table" \
        "  --loops N            Value passed with -l, default: 1" \
        "  --samples N          Timed runs per module, default: 3" \
        "  --warmup N           Untimed runs per module, default: 1" \
        "  --timeout SECONDS    Bound each run, default: 600" \
        "  --max-median-s S     Optional per-module median goal, default: none" \
        "  -h, --help"
}

# parse_args ARG...
# Parse CLI values into the FASTCV_TEST_* globals. Returns 0, or 2 on a bad
# option; prints help and exits 0 for -h.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --binary) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_BINARY="$2"; shift 2 ;;
            --data-dir) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_DATA_DIR="$2"; shift 2 ;;
            --target) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_TARGET="$2"; shift 2 ;;
            --expected-modules) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_EXPECTED_MODULES="$2"; shift 2 ;;
            --loops) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_LOOPS="$2"; shift 2 ;;
            --samples) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_SAMPLES="$2"; shift 2 ;;
            --warmup) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_WARMUP="$2"; shift 2 ;;
            --timeout) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_TIMEOUT="$2"; shift 2 ;;
            --max-median-s) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_MAX_MEDIAN_S="$2"; shift 2 ;;
            -h|--help) usage; exit 0 ;;
            *) log_error "Unknown argument: $1"; return 2 ;;
        esac
    done
}

# check_posint NAME VALUE
# Finish with FAIL unless VALUE is a positive decimal integer.
check_posint() {
    case "$2" in
        ''|*[!0-9]*|0*)
            test_result_record "FAIL" "FastCV $1 must be a positive integer, observed=${2:-empty}"
            test_result_finish
            ;;
    esac
}

# common_setup
# Validate the fixture, target and expected-module selection. Finishes the
# test with SKIP or FAIL when the selection is unusable or a prerequisite is
# absent. Side effects: creates RESULT_DIR and the expected-module list.
common_setup() {
    fastcv_validate_fixture "$FASTCV_TEST_BINARY" "$FASTCV_TEST_DATA_DIR"
    cs_rc=$?
    if [ "$cs_rc" -eq 2 ]; then
        test_result_record "SKIP" "$FASTCV_FIXTURE_REASON"
        test_result_finish
    elif [ "$cs_rc" -ne 0 ]; then
        test_result_record "FAIL" "$FASTCV_FIXTURE_REASON"
        test_result_finish
    fi
    case "$FASTCV_TEST_TARGET" in
        0|2|4|6|8) ;;
        *)
            test_result_record "FAIL" "FastCV target must be one of 0,2,4,6,8, observed=${FASTCV_TEST_TARGET:-empty}"
            test_result_finish
            ;;
    esac
    check_posint loops "$FASTCV_TEST_LOOPS"
    check_posint timeout "$FASTCV_TEST_TIMEOUT"
    if ! mkdir -p "$RESULT_DIR"; then
        test_result_record "FAIL" "cannot create retained evidence directory $RESULT_DIR"
        test_result_finish
    fi
    case "$FASTCV_TEST_TARGET" in
        0|8)
            DSP_TARGET=1
            if ! fastcv_dsp_prereq; then
                test_result_record "SKIP" "FastCV DSP prerequisite is absent: $FASTCV_DSP_REASON"
                test_result_finish
            fi
            ;;
    esac
    DSP_KLOG_BASE="$RESULT_DIR/kernel_baseline.log"
    if [ "$DSP_TARGET" -eq 1 ]; then
        fastcv_dmesg_baseline "$DSP_KLOG_BASE" || log_warn "kernel log baseline unavailable, FastRPC scan will be skipped"
    fi
    if ! fastcv_expected_modules "$FASTCV_TEST_EXPECTED_MODULES" "$FASTCV_TEST_DATA_DIR/FastCVTestTable.csv" "$EXPECTED_LIST"; then
        test_result_record "FAIL" "Could not derive the expected FastCV module list, expected_modules=$FASTCV_TEST_EXPECTED_MODULES, pass --expected-modules LIST"
        test_result_finish
    fi
    EXPECTED_COUNT=$(wc -l <"$EXPECTED_LIST" | tr -d '[:space:]')
    log_info "[FASTCV-EXPECTED] source=$FASTCV_TEST_EXPECTED_MODULES modules=$EXPECTED_COUNT artifact=$EXPECTED_LIST"
    log_file_with_label "FASTCV-EXPECTED" "$EXPECTED_LIST" 100
}

# dsp_kernel_scan
# On DSP targets judge only FastRPC kernel lines added since the baseline taken
# before the first fastcv_test invocation (DSP_KLOG_BASE).
dsp_kernel_scan() {
    [ "$DSP_TARGET" -eq 1 ] || return 0
    if [ -f "$DSP_KLOG_BASE" ]; then
        fastcv_dsp_kernel_delta "$DSP_KLOG_BASE" "$RESULT_DIR/kernel"
        dks_rc=$?
    else
        dks_rc=2
    fi
    if [ "$dks_rc" -eq 2 ]; then
        test_result_record "SKIP" "Kernel log access is unavailable for FastRPC health, artifact=$RESULT_DIR/kernel/dmesg_access.log"
    elif [ "$dks_rc" -eq 1 ]; then
        log_info "[FASTCV-KLOG] new FastRPC error lines since baseline:"
        log_file_with_label "FASTCV-KLOG" "$RESULT_DIR/kernel/dmesg_errors.log" 40
        test_result_record "FAIL" "New FastRPC kernel errors appeared during the run, artifact=$RESULT_DIR/kernel/dmesg_errors.log"
    else
        test_result_record "PASS" "No new FastRPC kernel errors during the run"
    fi
}

# interrupted
# HUP/INT/TERM handler: stop workers and publish FAIL with a reason.
interrupted() {
    for ir_pid in $WORKER_PIDS; do
        kill "$ir_pid" 2>/dev/null || true
    done
    test_result_finish "FAIL" "$TESTNAME interrupted by signal"
}

# count_fastcv_procs
# Print the number of running processes whose name matches the fastcv_test
# binary, excluding this shell and grep.
count_fastcv_procs() {
    cfp_name=$(basename "$FASTCV_TEST_BINARY")
    { ps -ef 2>/dev/null || ps 2>/dev/null; } | grep -F "$cfp_name" | grep -cvF grep || true
}

# mem_available_kb
# Print MemAvailable in kB or nothing when unreadable.
mem_available_kb() {
    awk '/^MemAvailable:/ { print $2; exit }' "${FASTCV_MEMINFO:-/proc/meminfo}" 2>/dev/null
}

if ! parse_args "$@"; then
    usage >&2
    test_result_init "$TESTNAME" "$RES_FILE" || exit 1
    test_result_finish "FAIL" "$TESTNAME: invalid command line"
fi
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap interrupted HUP INT TERM

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "[FASTCV-POLICY] binary=${FASTCV_TEST_BINARY:-none} data_dir=${FASTCV_TEST_DATA_DIR:-none} target=$FASTCV_TEST_TARGET expected=$FASTCV_TEST_EXPECTED_MODULES loops=$FASTCV_TEST_LOOPS timeout=${FASTCV_TEST_TIMEOUT}s"
common_setup

check_posint samples "$FASTCV_TEST_SAMPLES"
case "$FASTCV_TEST_WARMUP" in
    ''|*[!0-9]*)
        test_result_record "FAIL" "FastCV --warmup must be a non-negative integer, observed=${FASTCV_TEST_WARMUP:-empty}"
        test_result_finish
        ;;
esac
case "$FASTCV_TEST_MAX_MEDIAN_S" in
    ''|[0-9]*) ;;
    *)
        test_result_record "FAIL" "FastCV --max-median-s must be a number, observed=$FASTCV_TEST_MAX_MEDIAN_S"
        test_result_finish
        ;;
esac
if [ "$EXPECTED_COUNT" -eq 0 ]; then
    test_result_record "FAIL" "no module to measure, expected-modules=$FASTCV_TEST_EXPECTED_MODULES resolved to an empty list"
    test_result_finish
fi

KPI_TABLE="$RESULT_DIR/fastcv_module_kpi.csv"
printf 'module,target,samples,min_s,median_s,max_s\n' >"$KPI_TABLE"
log_info "[FASTCV-KPI] workload=fastcv_test -m MODULE -t $FASTCV_TEST_TARGET -l $FASTCV_TEST_LOOPS warmup=$FASTCV_TEST_WARMUP samples=$FASTCV_TEST_SAMPLES unit=seconds resolution=0.01 goal_median_s=${FASTCV_TEST_MAX_MEDIAN_S:-none}"

# run_once MODULE LOG
# Run one module invocation. Returns 0 only for rc 0 with a PASS marker and no
# FAIL marker; prints the reason on stdout otherwise and returns 1.
run_once() {
    ro_mod="$1"
    ro_log="$2"
    run_with_timeout_log "$FASTCV_TEST_TIMEOUT" "$ro_log" \
        "$FASTCV_TEST_BINARY" "$FASTCV_TEST_DATA_DIR" \
        -t "$FASTCV_TEST_TARGET" -l "$FASTCV_TEST_LOOPS" -m "$ro_mod"
    ro_rc=$?
    fastcv_collect_test_markers "$ro_log" "$ro_mod" "" 0 || true
    if [ "$ro_rc" -ne 0 ]; then
        printf 'rc=%s' "$ro_rc"
        return 1
    fi
    if [ "$FASTCV_MARKER_FAILURE_COUNT" -gt 0 ]; then
        printf 'FAIL markers=%s' "$FASTCV_MARKER_FAILURE_COUNT"
        return 1
    fi
    if [ "$FASTCV_MARKER_MODULE_COUNT" -eq 0 ]; then
        printf 'no "FASTCV_TEST, %s=>PASS" marker' "$ro_mod"
        return 1
    fi
    return 0
}

kpi_invalid=0
kpi_goal_miss=0
kpi_measured=0
while IFS= read -r mod; do
    [ -n "$mod" ] || continue
    mlabel=$(printf '%s' "$mod" | tr '[:upper:]' '[:lower:]')
    samples_file="$RESULT_DIR/kpi-$mlabel.samples"
    : >"$samples_file"
    n=0
    why=""
    while [ "$n" -lt "$FASTCV_TEST_WARMUP" ] && [ -z "$why" ]; do
        n=$((n + 1))
        why=$(run_once "$mod" "$RESULT_DIR/kpi-$mlabel-warmup$n.log") || why="warm-up $n: $why"
    done
    n=0
    while [ "$n" -lt "$FASTCV_TEST_SAMPLES" ] && [ -z "$why" ]; do
        n=$((n + 1))
        slog="$RESULT_DIR/kpi-$mlabel-sample$n.log"
        t0=$(fastcv_uptime_cs)
        why=$(run_once "$mod" "$slog") || why="sample $n: $why"
        t1=$(fastcv_uptime_cs)
        if [ -z "$why" ]; then
            if [ -z "$t0" ] || [ -z "$t1" ]; then
                why="sample $n: /proc/uptime unreadable"
            else
                awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.2f\n", (b - a) / 100 }' >>"$samples_file"
            fi
        fi
    done
    if [ -n "$why" ]; then
        kpi_invalid=$((kpi_invalid + 1))
        test_result_record "FAIL" "KPI measurement invalid for module=$mod target=$FASTCV_TEST_TARGET: $why artifact_dir=$RESULT_DIR"
        continue
    fi
    stats=$(numeric_min_median_max "$samples_file")
    IFS=' ' read -r s_n s_min s_med s_max <<EOF_STATS
$stats
EOF_STATS
    log_info "[FASTCV-KPI] module=$mod target=$FASTCV_TEST_TARGET samples=$s_n min_s=$s_min median_s=$s_med max_s=$s_max raw=$(tr '\n' ' ' <"$samples_file")"
    printf '%s,%s,%s,%s,%s,%s\n' "$mod" "$FASTCV_TEST_TARGET" "$s_n" "$s_min" "$s_med" "$s_max" >>"$KPI_TABLE"
    kpi_measured=$((kpi_measured + 1))
    if [ -n "$FASTCV_TEST_MAX_MEDIAN_S" ] &&
       awk -v m="$s_med" -v g="$FASTCV_TEST_MAX_MEDIAN_S" 'BEGIN { exit !(m > g) }'; then
        kpi_goal_miss=$((kpi_goal_miss + 1))
        test_result_record "FAIL" "module=$mod median ${s_med}s exceeds goal ${FASTCV_TEST_MAX_MEDIAN_S}s (min=$s_min max=$s_max)"
    fi
done <"$EXPECTED_LIST"

log_info "[FASTCV-KPI] result table: $KPI_TABLE"
log_file_with_label "FASTCV-KPI-TABLE" "$KPI_TABLE" 200
dsp_kernel_scan
if [ "$kpi_invalid" -eq 0 ] && [ "$kpi_goal_miss" -eq 0 ] && [ "$kpi_measured" -gt 0 ]; then
    test_result_record "PASS" "per-module wall time measured for $kpi_measured modules, target=$FASTCV_TEST_TARGET samples=$FASTCV_TEST_SAMPLES table=$KPI_TABLE"
fi
test_result_finish
