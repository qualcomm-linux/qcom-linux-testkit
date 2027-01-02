#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TEST_NAME="Ptest_Package_KPI"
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
WARMUP="1"
SAMPLES="2"
MAX_MEDIAN_S="0"

usage() {
    cat <<USAGE
Usage: $0 [options]
  --package NAME       package under test (default $PACKAGE)
  --ptest-root DIR     directory holding <package>/ptest (default $PTEST_ROOT)
  --out-dir DIR        evidence directory (default $OUT_DIR)
  --timeout N          ptest-runner -t timeout in seconds (default $TIMEOUT)
  --expected-fail N    comma separated FAIL names accepted as known (default $EXPECTED_FAIL)
  --warmup N           discarded warm-up runs (default $WARMUP)
  --samples N          measured runs (default $SAMPLES)
  --max-median-s N     optional goal: median run time in seconds, 0 = none (default $MAX_MEDIAN_S)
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
        --warmup) [ $# -ge 2 ] || test_result_finish FAIL "--warmup needs a value"; WARMUP="$2"; shift 2 ;;
        --samples) [ $# -ge 2 ] || test_result_finish FAIL "--samples needs a value"; SAMPLES="$2"; shift 2 ;;
        --max-median-s) [ $# -ge 2 ] || test_result_finish FAIL "--max-median-s needs a value"; MAX_MEDIAN_S="$2"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "help requested" ;;
        *) usage; test_result_finish FAIL "unknown option: $1" ;;
    esac
done

if ! ptest_valid_name "$PACKAGE"; then
    test_result_finish FAIL "invalid --package value '$PACKAGE': use letters, digits and . _ + -"
fi
ptest_require_positive TIMEOUT "$TIMEOUT"
ptest_require_positive SAMPLES "$SAMPLES"
if ! is_unsigned_number "$WARMUP" || ! is_unsigned_number "$MAX_MEDIAN_S"; then
    test_result_finish FAIL "invalid --warmup '$WARMUP' or --max-median-s '$MAX_MEDIAN_S': non-negative integers are required"
fi

ptest_log_dir_init "$OUT_DIR" || test_result_finish FAIL "cannot create evidence directory $OUT_DIR"
log_info "Starting $TEST_NAME: package=$PACKAGE ptest-root=$PTEST_ROOT out=$OUT_DIR"
ptest_env_report
if ! ptest_prereq "$PACKAGE" "$PTEST_ROOT"; then
    test_result_finish SKIP "$PT_SKIP_REASON"
fi

FAILS="$OUT_DIR/${PACKAGE}_fail_names.txt"
TABLE="$OUT_DIR/${PACKAGE}_kpi.tsv"
printf 'run\tkind\telapsed_ms\ttests\ttests_per_s\n' >"$TABLE"
SAMPLES_FILE="$OUT_DIR/${PACKAGE}_samples.txt"
: >"$SAMPLES_FILE"
n=1
TOTAL_RUNS=$((WARMUP + SAMPLES))
log_info "KPI workload: ptest-runner $PACKAGE, warmup=$WARMUP samples=$SAMPLES, build: $(uname -r)"
while [ "$n" -le "$TOTAL_RUNS" ]; do
    if [ "$n" -le "$WARMUP" ]; then KIND=warmup; else KIND=sample; fi
    LOG="$OUT_DIR/${PACKAGE}_run${n}.log"
    ptest_run "$PACKAGE" "$PTEST_ROOT" "$TIMEOUT" "$LOG"
    ptest_parse "$PACKAGE" "$LOG" "$FAILS"
    ptest_classify_fails "$FAILS" "$EXPECTED_FAIL"
    ptest_verdict "$PACKAGE" "$PT_RC"
    TESTS=$((PT_PASS + PT_FAIL + PT_SKIP))
    if [ "$PT_VERDICT" = FAIL ] || [ "$TESTS" -eq 0 ]; then
        ptest_show_tail "$LOG" 60
        test_result_finish FAIL "run $n ($KIND) is not a valid measurement: $PT_REASON, tests=$TESTS"
    fi
    if [ "$PT_ELAPSED_MS" -le 0 ]; then
        log_info "run $n: elapsed time below the 10 ms clock resolution, counted as 1 ms"
        PT_ELAPSED_MS=1
    fi
    RATE=$((TESTS * 1000000 / PT_ELAPSED_MS))
    RATE_TXT="$((RATE / 1000)).$(printf '%03d' $((RATE % 1000)))"
    printf '%s\t%s\t%s\t%s\t%s\n' "$n" "$KIND" "$PT_ELAPSED_MS" "$TESTS" "$RATE_TXT" >>"$TABLE"
    log_info "run $n $KIND: elapsed_ms=$PT_ELAPSED_MS tests=$TESTS tests_per_s=$RATE_TXT"
    if [ "$KIND" = sample ]; then
        printf '%s\n' "$PT_ELAPSED_MS" >>"$SAMPLES_FILE"
    fi
    n=$((n + 1))
done
MED=$(ptest_median "$SAMPLES_FILE")
MIN=$(sort -n "$SAMPLES_FILE" | head -n 1)
MAX=$(sort -n "$SAMPLES_FILE" | tail -n 1)
log_info "KPI table ($TABLE):"
cat "$TABLE"
log_info "KPI $PACKAGE ptest run time over $SAMPLES sample(s): median=${MED} ms min=${MIN} ms max=${MAX} ms (goal: ${MAX_MEDIAN_S} s median, 0 = none)"
if [ "$MAX_MEDIAN_S" -gt 0 ] && [ "$MED" -gt $((MAX_MEDIAN_S * 1000)) ]; then
    test_result_finish FAIL "median ptest run time ${MED} ms exceeds the goal of ${MAX_MEDIAN_S} s"
fi
test_result_finish PASS "measured $SAMPLES sample(s) of $PACKAGE: median=${MED} ms min=${MIN} ms max=${MAX} ms"
