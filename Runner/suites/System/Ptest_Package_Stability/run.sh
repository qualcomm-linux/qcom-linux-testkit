#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TEST_NAME="Ptest_Package_Stability"
RES_FILE="$SCRIPT_DIR/${TEST_NAME}.res"

write_early_fail() {
    echo "$TEST_NAME FAIL" > "$RES_FILE"
    echo "[FAIL] $1" >&2
    exit 0
}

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
    write_early_fail "Could not find init_env, starting at $SCRIPT_DIR"
fi
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_ptest.sh"

test_result_init "$TEST_NAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TEST_NAME interrupted by a signal"' HUP INT TERM

PACKAGE="strace"
PTEST_ROOT="${PTEST_ROOT:-/usr/lib}"
OUT_DIR="$SCRIPT_DIR/results"
TIMEOUT="900"
EXPECTED_FAIL=""
ITERATIONS="2"

usage() {
    cat <<USAGE
Usage: $0 [options]
  --package NAME       package under test (default $PACKAGE)
  --ptest-root DIR     directory holding <package>/ptest (default $PTEST_ROOT)
  --out-dir DIR        evidence directory (default $OUT_DIR)
  --timeout N          ptest-runner -t timeout in seconds (default $TIMEOUT)
  --expected-fail N    comma separated FAIL names accepted as known (default $EXPECTED_FAIL)
  --iterations N       repeated ptest-runner runs (default $ITERATIONS)
  -h, --help          this text
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --package) [ $# -ge 2 ] || test_result_finish FAIL "--package needs a value"; PACKAGE="$2"; shift 2 ;;
        --ptest-root) [ $# -ge 2 ] || test_result_finish FAIL "--ptest-root needs a value"; PTEST_ROOT="$2"; shift 2 ;;
        --out-dir) [ $# -ge 2 ] || test_result_finish FAIL "--out-dir needs a value"; OUT_DIR="$2"; shift 2 ;;
        --timeout) [ $# -ge 2 ] || test_result_finish FAIL "--timeout needs a value"; TIMEOUT="$2"; shift 2 ;;
        --expected-fail) [ $# -ge 2 ] || test_result_finish FAIL "--expected-fail needs a value"; EXPECTED_FAIL="$2"; shift 2 ;;
        --iterations) [ $# -ge 2 ] || test_result_finish FAIL "--iterations needs a value"; ITERATIONS="$2"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "help requested" ;;
        *) usage; test_result_finish FAIL "unknown option: $1" ;;
    esac
done

if ! ptest_valid_name "$PACKAGE"; then
    test_result_finish FAIL "invalid --package value '$PACKAGE': use letters, digits and . _ + -"
fi
ptest_require_positive TIMEOUT "$TIMEOUT"
ptest_require_positive ITERATIONS "$ITERATIONS"

ptest_log_dir_init "$OUT_DIR" || test_result_finish FAIL "cannot create evidence directory $OUT_DIR"
log_info "Starting $TEST_NAME: package=$PACKAGE ptest-root=$PTEST_ROOT out=$OUT_DIR"
ptest_env_report
if ! ptest_prereq "$PACKAGE" "$PTEST_ROOT"; then
    test_result_finish SKIP "$PT_SKIP_REASON"
fi

FAILS="$OUT_DIR/${PACKAGE}_fail_names.txt"
BASE_TOTAL=""
BASE_PASS=""
i=1
log_info "iter | rc | pass | fail | known | skip | total | elapsed_ms | leftover_procs | MemAvailable_kB"
while [ "$i" -le "$ITERATIONS" ]; do
    LOG="$OUT_DIR/${PACKAGE}_iter${i}.log"
    ptest_run "$PACKAGE" "$PTEST_ROOT" "$TIMEOUT" "$LOG"
    ptest_parse "$PACKAGE" "$LOG" "$FAILS"
    ptest_classify_fails "$FAILS" "$EXPECTED_FAIL"
    ptest_verdict "$PACKAGE" "$PT_RC"
    TOTAL=$((PT_PASS + PT_FAIL + PT_SKIP))
    LEFT=$(ptest_count_procs)
    MEM=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null)
    log_info "iter $i | $PT_RC | $PT_PASS | $PT_FAIL | $PT_KNOWN | $PT_SKIP | $TOTAL | $PT_ELAPSED_MS | $LEFT | ${MEM:-n/a}"
    if [ "$PT_VERDICT" = FAIL ]; then
        ptest_show_tail "$LOG" 60
        test_result_finish FAIL "iteration $i of $ITERATIONS: $PT_REASON"
    fi
    if [ "$LEFT" -ne 0 ]; then
        test_result_finish FAIL "iteration $i: $LEFT ptest-runner/run-ptest process(es) still alive after the run returned"
    fi
    if [ -z "$BASE_TOTAL" ]; then
        BASE_TOTAL=$TOTAL
        BASE_PASS=$PT_PASS
    elif [ "$TOTAL" -ne "$BASE_TOTAL" ] || [ "$PT_PASS" -lt "$BASE_PASS" ]; then
        test_result_finish FAIL "iteration $i: total=$TOTAL pass=$PT_PASS differs from iteration 1 (total=$BASE_TOTAL pass=$BASE_PASS): the ptest result is not stable"
    fi
    i=$((i + 1))
done
if [ "$BASE_PASS" -eq 0 ]; then
    test_result_finish FAIL "$PACKAGE: every iteration reached END but produced no PASS line"
fi
test_result_finish PASS "$ITERATIONS iterations of $PACKAGE: total=$BASE_TOTAL tests each, pass>=$BASE_PASS, no unexpected FAIL, no leftover process"
