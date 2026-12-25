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
TESTNAME="FastCV_Module_Concurrency"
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
FASTCV_TEST_TIMEOUT="${FASTCV_TEST_TIMEOUT:-600}"
FASTCV_TEST_WORKERS="${FASTCV_TEST_WORKERS:-2}"
FASTCV_TEST_ROUNDS="${FASTCV_TEST_ROUNDS:-2}"
FASTCV_TEST_SAME_MODULE="${FASTCV_TEST_SAME_MODULE:-0}"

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
        "  --workers N          Concurrent fastcv_test clients, 2 through 8, default: 2" \
        "  --rounds N           Overlapped rounds, default: 2" \
        "  --same-module 0|1    All workers run the same module, default: 0" \
        "  --timeout SECONDS    Bound each worker, default: 600" \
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
            --workers) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_WORKERS="$2"; shift 2 ;;
            --rounds) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_ROUNDS="$2"; shift 2 ;;
            --same-module) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_SAME_MODULE="$2"; shift 2 ;;
            --timeout) [ "$#" -ge 2 ] || return 2; FASTCV_TEST_TIMEOUT="$2"; shift 2 ;;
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

check_posint workers "$FASTCV_TEST_WORKERS"
check_posint rounds "$FASTCV_TEST_ROUNDS"
case "$FASTCV_TEST_SAME_MODULE" in
    0|1) ;;
    *)
        test_result_record "FAIL" "FastCV --same-module must be 0 or 1, observed=$FASTCV_TEST_SAME_MODULE"
        test_result_finish
        ;;
esac
if [ "$FASTCV_TEST_WORKERS" -lt 2 ] || [ "$FASTCV_TEST_WORKERS" -gt 8 ]; then
    test_result_record "FAIL" "FastCV --workers must be 2 through 8, observed=$FASTCV_TEST_WORKERS"
    test_result_finish
fi
if [ "$EXPECTED_COUNT" -eq 0 ]; then
    test_result_record "FAIL" "no module to run, expected-modules=$FASTCV_TEST_EXPECTED_MODULES resolved to an empty list"
    test_result_finish
fi

procs_before=$(count_fastcv_procs)
log_info "[FASTCV-CONC] workers=$FASTCV_TEST_WORKERS rounds=$FASTCV_TEST_ROUNDS same_module=$FASTCV_TEST_SAME_MODULE target=$FASTCV_TEST_TARGET fastcv_procs=${procs_before:-0}"

# worker_run ROUND INDEX MODULE
# Background worker: run one module and write "<rc> <start_cs> <end_cs>".
worker_run() {
    wr_round="$1"
    wr_idx="$2"
    wr_mod="$3"
    wr_base="$RESULT_DIR/r$wr_round-w$wr_idx"
    wr_s=$(fastcv_uptime_cs)
    run_with_timeout_log "$FASTCV_TEST_TIMEOUT" "$wr_base.log" \
        "$FASTCV_TEST_BINARY" "$FASTCV_TEST_DATA_DIR" \
        -t "$FASTCV_TEST_TARGET" -l "$FASTCV_TEST_LOOPS" -m "$wr_mod"
    wr_rc=$?
    wr_e=$(fastcv_uptime_cs)
    printf '%s %s %s\n' "$wr_rc" "${wr_s:-0}" "${wr_e:-0}" >"$wr_base.rc"
}

round=1
overlapped=0
bad_workers=0
while [ "$round" -le "$FASTCV_TEST_ROUNDS" ]; do
    WORKER_PIDS=""
    idx=1
    while [ "$idx" -le "$FASTCV_TEST_WORKERS" ]; do
        if [ "$FASTCV_TEST_SAME_MODULE" -eq 1 ]; then
            line=1
        else
            line=$(( (idx - 1) % EXPECTED_COUNT + 1 ))
        fi
        wmod=$(sed -n "${line}p" "$EXPECTED_LIST")
        echo "$wmod" >"$RESULT_DIR/r$round-w$idx.module"
        worker_run "$round" "$idx" "$wmod" &
        WORKER_PIDS="$WORKER_PIDS $!"
        idx=$((idx + 1))
    done
    for wpid in $WORKER_PIDS; do
        wait "$wpid" || true
    done
    WORKER_PIDS=""

    idx=1
    : >"$RESULT_DIR/r$round.intervals"
    while [ "$idx" -le "$FASTCV_TEST_WORKERS" ]; do
        base="$RESULT_DIR/r$round-w$idx"
        wmod=$(cat "$base.module")
        wrc="missing"
        ws=0
        we=0
        if [ -r "$base.rc" ]; then
            read -r wrc ws we <"$base.rc" || true
        fi
        fastcv_collect_test_markers "$base.log" "$wmod" "" 0 || true
        log_file_with_label "FASTCV-R$round-W$idx" "$base.log" 20
        log_info "[FASTCV-WORKER] round=$round worker=$idx module=$wmod rc=$wrc pass_markers=$FASTCV_MARKER_MODULE_COUNT fail_markers=$FASTCV_MARKER_FAILURE_COUNT start_cs=$ws end_cs=$we"
        printf '%s %s\n' "$ws" "$we" >>"$RESULT_DIR/r$round.intervals"
        if [ "$wrc" != "0" ]; then
            bad_workers=$((bad_workers + 1))
            test_result_record "FAIL" "round $round worker $idx module=$wmod rc=$wrc (124/125 means the ${FASTCV_TEST_TIMEOUT}s bound was hit) artifact=$base.log"
        elif [ "$FASTCV_MARKER_FAILURE_COUNT" -gt 0 ] || [ "$FASTCV_MARKER_MODULE_COUNT" -eq 0 ]; then
            bad_workers=$((bad_workers + 1))
            test_result_record "FAIL" "round $round worker $idx module=$wmod lacks a clean PASS, pass_markers=$FASTCV_MARKER_MODULE_COUNT fail_markers=$FASTCV_MARKER_FAILURE_COUNT artifact=$base.log"
        fi
        idx=$((idx + 1))
    done
    # All workers overlapped when the latest start precedes the earliest end.
    if awk '{ if (NR == 1 || $1 > ms) ms = $1; if (NR == 1 || $2 < me) me = $2 } END { exit !(NR > 0 && ms < me) }' "$RESULT_DIR/r$round.intervals"; then
        overlapped=$((overlapped + 1))
    fi
    log_info "[FASTCV-ROUND] round=$round overlapped_rounds=$overlapped bad_workers=$bad_workers"
    round=$((round + 1))
done

procs_after=$(count_fastcv_procs)
if [ "${procs_after:-0}" -gt "${procs_before:-0}" ]; then
    test_result_record "FAIL" "fastcv_test processes remain after the run, before=${procs_before:-0} after=${procs_after:-0}"
fi
dsp_kernel_scan

if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
    test_result_finish
fi
if [ "$overlapped" -eq 0 ]; then
    test_result_finish "SKIP" "FastCV workers never overlapped in time (each finished before the next started); increase --loops, workers=$FASTCV_TEST_WORKERS rounds=$FASTCV_TEST_ROUNDS"
fi
test_result_record "PASS" "$FASTCV_TEST_WORKERS overlapping fastcv_test clients passed in $overlapped of $FASTCV_TEST_ROUNDS rounds, target=$FASTCV_TEST_TARGET same_module=$FASTCV_TEST_SAME_MODULE"
test_result_finish
