#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TEST_NAME="Ptest_Package_Validation"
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

PACKAGE="openssl"
PTEST_ROOT="${PTEST_ROOT:-/usr/lib}"
OUT_DIR="$SCRIPT_DIR/results"
TIMEOUT="1800"
EXPECTED_FAIL=""

usage() {
    cat <<USAGE
Usage: $0 [options]
  --package NAME       package under test (default $PACKAGE)
  --ptest-root DIR     directory holding <package>/ptest (default $PTEST_ROOT)
  --out-dir DIR        evidence directory (default $OUT_DIR)
  --timeout N          ptest-runner -t timeout in seconds (default $TIMEOUT)
  --expected-fail N    comma separated FAIL names accepted as known (default $EXPECTED_FAIL)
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
        -h|--help) usage; test_result_finish SKIP "help requested" ;;
        *) usage; test_result_finish FAIL "unknown option: $1" ;;
    esac
done

if ! ptest_valid_name "$PACKAGE"; then
    test_result_finish FAIL "invalid --package value '$PACKAGE': use letters, digits and . _ + -"
fi
ptest_require_positive TIMEOUT "$TIMEOUT"

ptest_log_dir_init "$OUT_DIR" || test_result_finish FAIL "cannot create evidence directory $OUT_DIR"
log_info "Starting $TEST_NAME: package=$PACKAGE ptest-root=$PTEST_ROOT out=$OUT_DIR"
ptest_env_report
if ! ptest_prereq "$PACKAGE" "$PTEST_ROOT"; then
    test_result_finish SKIP "$PT_SKIP_REASON"
fi

LOG="$OUT_DIR/${PACKAGE}_ptest.log"
FAILS="$OUT_DIR/${PACKAGE}_fail_names.txt"
log_info "Expected-known FAIL names: ${EXPECTED_FAIL:-<none>}"
if command -v ptest-runner >/dev/null 2>&1 && ptest-runner -d "$PTEST_ROOT" -l >"$OUT_DIR/ptest_list.txt" 2>&1; then
    if grep -qw "$PACKAGE" "$OUT_DIR/ptest_list.txt"; then
        test_result_record PASS "ptest-runner -l lists $PACKAGE"
    else
        cat "$OUT_DIR/ptest_list.txt"
        test_result_finish FAIL "ptest-runner -l does not list $PACKAGE although $PTEST_ROOT/$PACKAGE/ptest exists"
    fi
else
    test_result_finish FAIL "ptest-runner -d $PTEST_ROOT -l failed: $(head -n 3 "$OUT_DIR/ptest_list.txt" 2>/dev/null | tr '\n' ' ')"
fi

ptest_run "$PACKAGE" "$PTEST_ROOT" "$TIMEOUT" "$LOG"
ptest_parse "$PACKAGE" "$LOG" "$FAILS"
ptest_classify_fails "$FAILS" "$EXPECTED_FAIL"
ptest_verdict "$PACKAGE" "$PT_RC"
log_info "Summary: begin=$PT_BEGIN end=$PT_END pass=$PT_PASS fail=$PT_FAIL known=$PT_KNOWN unexpected=$PT_UNEXPECTED skip=$PT_SKIP rc=$PT_RC elapsed_ms=$PT_ELAPSED_MS log=$LOG"
if [ "$PT_VERDICT" = FAIL ]; then
    ptest_show_tail "$LOG" 60
    test_result_finish FAIL "$PT_REASON"
fi
if [ "$PT_PASS" -eq 0 ]; then
    ptest_show_tail "$LOG" 30
    test_result_finish FAIL "$PACKAGE: END reached but no PASS: line was produced, the ptest ran nothing"
fi
test_result_finish PASS "$PT_REASON"
