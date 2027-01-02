#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Functional: leak kind classification (definite, indirect, still reachable) and which kinds count as errors.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TEST_NAME="Valgrind_Memcheck_Leak_Kind_Validation"
RES_FILE="$SCRIPT_DIR/${TEST_NAME}.res"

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
    echo "$TEST_NAME FAIL" >"$RES_FILE"
    echo "[FAIL] Could not find init_env, starting at $SCRIPT_DIR" >&2
    exit 0
fi
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_valgrind.sh"

test_result_init "$TEST_NAME" "$RES_FILE" || exit 1

VG_TIMEOUT="${VG_TIMEOUT:-300}"

usage() {
    cat <<'USAGE'
Usage: run.sh [options]
  --timeout N        seconds allowed for one valgrind run (default 300, env VG_TIMEOUT)
  -h, --help         show this help
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --timeout)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "option --timeout needs a value"
            fi
            VG_TIMEOUT="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

if ! is_unsigned_number "$VG_TIMEOUT"; then
    test_result_finish FAIL "--timeout must be an unsigned number, got: $VG_TIMEOUT"
fi

VG_BG_PIDS=""
cleanup() {
    for cl_pid in $VG_BG_PIDS; do
        kill "$cl_pid" 2>/dev/null || true
    done
    VG_BG_PIDS=""
    return 0
}
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finalize FAIL "interrupted"; exit 1' HUP INT TERM

# Seed the wall clock so the timestamps match the console; every duration
# below is monotonic.
ensure_reasonable_clock || log_warn "System clock is still before 2020 after seeding: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
wait_for_time_sync || true
log_info "Starting $TEST_NAME (timeout=${VG_TIMEOUT}s)"
if ! vg_prereq; then
    test_result_finish SKIP "$VG_SKIP_REASON"
fi
vg_identity
vg_init_dir "$TEST_NAME" || test_result_finish FAIL "cannot create the evidence directory below $PWD/results"
log_info "evidence: $VG_DIR"

vg_run control control
CTRL_ERR=$(vg_error_count "$VG_NORM")
log_info "control baseline: rc=$VG_RC ERROR SUMMARY count=$CTRL_ERR"
if ! grep -q 'WORKLOAD-DONE mode=control' "$VG_OUT" || [ "$CTRL_ERR" -lt 0 ]; then
    vg_dump control
    test_result_finish FAIL "control: workload or ERROR SUMMARY line missing (rc=$VG_RC, errors=$CTRL_ERR)"
fi

# 1. a definite leak is an error under errors-for-leak-kinds=definite
vg_case_detect leak_definite leak || true
LEAK_ERR=$(vg_error_count "$VG_NORM")
log_info "leak_definite: errors=$LEAK_ERR control=$CTRL_ERR exit=$VG_RC (expect exit ${VG_EXITCODE:-99})"
if [ "$LEAK_ERR" -gt "$CTRL_ERR" ] && [ "$VG_RC" -eq "${VG_EXITCODE:-99}" ]; then
    test_result_record PASS "leak_definite: the definite leak is counted as an error ($LEAK_ERR > $CTRL_ERR) and gives exit ${VG_EXITCODE:-99}"
else
    vg_dump leak_definite
    test_result_record FAIL "leak_definite: errors=$LEAK_ERR control=$CTRL_ERR exit=$VG_RC, expected more errors than the control and exit ${VG_EXITCODE:-99}"
fi

# 2. the same leak is still listed but not an error with errors-for-leak-kinds=none
vg_run leak leak_kinds_none --errors-for-leak-kinds=none
NONE_ERR=$(vg_error_count "$VG_NORM")
if vg_block_match "$VG_NORM" '(^|[^0-9])4093 bytes in 1 blocks are definitely lost' &&
   [ "$NONE_ERR" -eq "$CTRL_ERR" ]; then
    test_result_record PASS "leak_kinds_none: the leak is listed but not counted (errors=$NONE_ERR = control $CTRL_ERR)"
else
    vg_dump leak_kinds_none
    test_result_record FAIL "leak_kinds_none: errors=$NONE_ERR control=$CTRL_ERR, expected the leak listed and no extra error"
fi

# 3. still reachable memory is shown with show-leak-kinds=all, never definite, never an error
vg_run leak_reachable reachable --show-leak-kinds=all
vg_expect leak_reachable
REACH_ERR=$(vg_error_count "$VG_NORM")
if vg_block_match "$VG_NORM" "$VG_PATS" &&
   ! vg_block_match "$VG_NORM" '(^|[^0-9])4079 bytes in 1 blocks are (definitely|possibly|indirectly) lost' &&
   [ "$REACH_ERR" -eq "$CTRL_ERR" ]; then
    test_result_record PASS "leak_reachable: 4079 bytes still reachable, not lost, errors=$REACH_ERR = control $CTRL_ERR"
else
    vg_dump reachable
    test_result_record FAIL "leak_reachable: expected '4079 bytes in 1 blocks are still reachable' only, errors=$REACH_ERR control=$CTRL_ERR"
fi

# 4. an indirectly lost block is attributed to the definitely lost block that held its pointer
vg_run leak_indirect indirect --show-leak-kinds=all
vg_expect leak_indirect
if vg_block_match "$VG_NORM" "$VG_PATS" &&
   vg_block_match "$VG_NORM" '(^|[^0-9])4057 bytes in 1 blocks are indirectly lost'; then
    test_result_record PASS "leak_indirect: 4073-byte block definitely lost with the 4057-byte block it points to indirectly lost"
else
    vg_dump indirect
    test_result_record FAIL "leak_indirect: expected a definitely lost 4073-byte record and an indirectly lost 4057-byte record"
fi

test_result_finish
