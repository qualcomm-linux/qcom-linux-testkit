#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TEST_NAME="Ptest_Package_Inventory_Validation"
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

usage() {
    cat <<USAGE
Usage: $0 [options]
  --package NAME       package under test (default $PACKAGE)
  --ptest-root DIR     directory holding <package>/ptest (default $PTEST_ROOT)
  --out-dir DIR        evidence directory (default $OUT_DIR)
  -h, --help          this text
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --package) [ $# -ge 2 ] || test_result_finish FAIL "--package needs a value"; PACKAGE="$2"; shift 2 ;;
        --ptest-root) [ $# -ge 2 ] || test_result_finish FAIL "--ptest-root needs a value"; PTEST_ROOT="$2"; shift 2 ;;
        --out-dir) [ $# -ge 2 ] || test_result_finish FAIL "--out-dir needs a value"; OUT_DIR="$2"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "help requested" ;;
        *) usage; test_result_finish FAIL "unknown option: $1" ;;
    esac
done

if ! ptest_valid_name "$PACKAGE"; then
    test_result_finish FAIL "invalid --package value '$PACKAGE': use letters, digits and . _ + -"
fi

ptest_log_dir_init "$OUT_DIR" || test_result_finish FAIL "cannot create evidence directory $OUT_DIR"
log_info "Starting $TEST_NAME: package=$PACKAGE ptest-root=$PTEST_ROOT out=$OUT_DIR"
ptest_env_report
if ! ptest_prereq "$PACKAGE" "$PTEST_ROOT"; then
    test_result_finish SKIP "$PT_SKIP_REASON"
fi

LIST="$OUT_DIR/ptest_list.txt"
RUNPTEST="$PTEST_ROOT/$PACKAGE/ptest/run-ptest"
if [ -f "$RUNPTEST" ] && [ -x "$RUNPTEST" ]; then
    test_result_record PASS "$RUNPTEST is an executable file"
else
    test_result_record FAIL "$RUNPTEST is missing or not executable: ptest-runner cannot start $PACKAGE"
fi
log_info "Command: ptest-runner -d $PTEST_ROOT -l"
ptest-runner -d "$PTEST_ROOT" -l >"$LIST" 2>&1
LRC=$?
log_info "ptest-runner -l rc=$LRC, $(wc -l <"$LIST") line(s):"
head -n 60 "$LIST"
if [ "$LRC" -ne 0 ]; then
    test_result_record FAIL "ptest-runner -l exited $LRC"
elif grep -qw "$PACKAGE" "$LIST"; then
    test_result_record PASS "ptest-runner -l lists $PACKAGE"
else
    test_result_record FAIL "ptest-runner -l output has no $PACKAGE entry"
fi
# Cross-check: every listed ptest whose line carries a path must hold an
# executable run-ptest, so the list and the filesystem agree.
BAD=0
SEEN=0
while IFS= read -r line; do
    for tok in $line; do
        case "$tok" in
            /*)
                SEEN=$((SEEN + 1))
                if [ ! -x "${tok%/}/run-ptest" ]; then
                    log_info "listed path without executable run-ptest: $tok"
                    BAD=$((BAD + 1))
                fi
                ;;
        esac
    done
done <"$LIST"
log_info "Listed paths checked: $SEEN, without run-ptest: $BAD"
if [ "$BAD" -gt 0 ]; then
    test_result_record FAIL "$BAD listed ptest path(s) have no executable run-ptest"
elif [ "$SEEN" -gt 0 ]; then
    test_result_record PASS "all $SEEN listed ptest paths hold an executable run-ptest"
else
    log_info "the list carries no path column; path cross-check not applicable"
fi
test_result_finish
