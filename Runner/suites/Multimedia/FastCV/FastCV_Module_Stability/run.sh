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
TESTNAME="FastCV_Module_Stability"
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
FASTCV_TEST_LEVEL="${FASTCV_TEST_LEVEL:-10}"
FASTCV_TEST_TIMEOUT="${FASTCV_TEST_TIMEOUT:-1800}"
FASTCV_TEST_ITERATIONS="${FASTCV_TEST_ITERATIONS:-3}"
FASTCV_TEST_MAX_MEM_DROP_KB="${FASTCV_TEST_MAX_MEM_DROP_KB:-}"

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
        "  --level N            Value passed with -L in all-module mode, default: 10" \
        "  --iterations N       Repeat the full table N times, default: 3" \
        "  --timeout SECONDS    Bound each iteration, default: 1800" \
        "  --max-mem-drop-kb N  Optional MemAvailable drop goal, default: report only" \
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
            --level) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_LEVEL="$2"; shift 2 ;;
            --iterations) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_ITERATIONS="$2"; shift 2 ;;
            --timeout) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_TIMEOUT="$2"; shift 2 ;;
            --max-mem-drop-kb) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_MAX_MEM_DROP_KB="$2"; shift 2 ;;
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
    check_posint level "$FASTCV_TEST_LEVEL"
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
log_info "[FASTCV-POLICY] binary=${FASTCV_TEST_BINARY:-none} data_dir=${FASTCV_TEST_DATA_DIR:-none} target=$FASTCV_TEST_TARGET expected=$FASTCV_TEST_EXPECTED_MODULES loops=$FASTCV_TEST_LOOPS level=$FASTCV_TEST_LEVEL timeout=${FASTCV_TEST_TIMEOUT}s"
common_setup

check_posint iterations "$FASTCV_TEST_ITERATIONS"
case "$FASTCV_TEST_MAX_MEM_DROP_KB" in
    ''|*[!0-9]*)
        if [ -n "$FASTCV_TEST_MAX_MEM_DROP_KB" ]; then
            test_result_record "FAIL" "FastCV --max-mem-drop-kb must be an integer, observed=$FASTCV_TEST_MAX_MEM_DROP_KB"
            test_result_finish
        fi
        ;;
esac

mem_before=$(mem_available_kb)
procs_before=$(count_fastcv_procs)
log_info "[FASTCV-STAB] iterations=$FASTCV_TEST_ITERATIONS mem_available_kb=${mem_before:-unknown} fastcv_procs=${procs_before:-0}"

BASELINE="$RESULT_DIR/baseline.modules"
iter=1
completed=0
failed_iter=0
while [ "$iter" -le "$FASTCV_TEST_ITERATIONS" ]; do
    ilog="$RESULT_DIR/iter-$iter.log"
    ires="$RESULT_DIR/iter-$iter.modules"
    t0=$(fastcv_uptime_cs)
    run_with_timeout_log "$FASTCV_TEST_TIMEOUT" "$ilog" \
        "$FASTCV_TEST_BINARY" "$FASTCV_TEST_DATA_DIR" \
        -t "$FASTCV_TEST_TARGET" -l "$FASTCV_TEST_LOOPS" -L "$FASTCV_TEST_LEVEL"
    irc=$?
    t1=$(fastcv_uptime_cs)
    log_file_with_label "FASTCV-ITER-$iter" "$ilog" 40
    fastcv_module_results "$ilog" "$ires" || true
    fastcv_collect_test_markers "$ilog" ALL "" 0 || true
    nmod=$(wc -l <"$ires" | tr -d '[:space:]')
    bad=""
    if [ "$irc" -ne 0 ]; then
        bad="fastcv_test rc=$irc (124/125 means the ${FASTCV_TEST_TIMEOUT}s bound was hit)"
    elif [ "$nmod" -eq 0 ]; then
        bad="no FASTCV_TEST module markers in the output"
    elif [ "$FASTCV_MARKER_FAILURE_COUNT" -gt 0 ]; then
        bad="FAIL markers=$FASTCV_MARKER_FAILURE_COUNT"
    elif [ "$EXPECTED_COUNT" -gt 0 ] && ! fastcv_check_module_table "$ires" "$EXPECTED_LIST"; then
        bad="module table not all PASS, failed=$FASTCV_TABLE_FAILED missing=$FASTCV_TABLE_MISSING bad=${FASTCV_TABLE_BAD:-none}"
    elif grep -q ' FAIL$' "$ires"; then
        bad="module FAIL: $(awk '$2 == "FAIL" { printf "%s ", $1 }' "$ires")"
    elif [ ! -s "$BASELINE" ]; then
        sort "$ires" >"$BASELINE"
    elif ! sort "$ires" | cmp -s - "$BASELINE"; then
        bad="per-module results differ from iteration 1, diff: $(sort "$ires" | diff "$BASELINE" - | tr '\n' ';')"
    fi
    log_info "[FASTCV-ITER] iteration=$iter rc=$irc modules=$nmod elapsed_cs=$((${t1:-0} - ${t0:-0})) artifact=$ilog"
    if [ -n "$bad" ]; then
        test_result_record "FAIL" "iteration $iter of $FASTCV_TEST_ITERATIONS failed: $bad artifact=$ilog"
        failed_iter=$iter
        break
    fi
    completed=$iter
    iter=$((iter + 1))
done

mem_after=$(mem_available_kb)
procs_after=$(count_fastcv_procs)
drop=""
if [ -n "$mem_before" ] && [ -n "$mem_after" ]; then
    drop=$((mem_before - mem_after))
fi
log_info "[FASTCV-HEALTH] mem_available_before_kb=${mem_before:-unknown} after_kb=${mem_after:-unknown} drop_kb=${drop:-unknown} fastcv_procs_before=${procs_before:-0} after=${procs_after:-0} completed=$completed"
if [ "${procs_after:-0}" -gt "${procs_before:-0}" ]; then
    test_result_record "FAIL" "fastcv_test processes remain after the run, before=${procs_before:-0} after=${procs_after:-0}"
fi
if [ -n "$FASTCV_TEST_MAX_MEM_DROP_KB" ]; then
    if [ -z "$drop" ]; then
        test_result_record "FAIL" "MemAvailable is unreadable, cannot apply --max-mem-drop-kb=$FASTCV_TEST_MAX_MEM_DROP_KB"
    elif [ "$drop" -gt "$FASTCV_TEST_MAX_MEM_DROP_KB" ]; then
        test_result_record "FAIL" "MemAvailable dropped by ${drop} kB over $completed iterations, goal=$FASTCV_TEST_MAX_MEM_DROP_KB kB before=$mem_before after=$mem_after"
    fi
fi
dsp_kernel_scan

if [ "$failed_iter" -eq 0 ] && [ "$completed" -eq "$FASTCV_TEST_ITERATIONS" ]; then
    test_result_record "PASS" "full FastCV module table repeated $completed times with identical per-module PASS results, target=$FASTCV_TEST_TARGET modules=$(wc -l <"$BASELINE" | tr -d '[:space:]')"
fi
test_result_finish
