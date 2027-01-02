#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Functional: memcheck reports each heap defect class with the expected kind and block size; a defect-free control run is clean.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TEST_NAME="Valgrind_Memcheck_Detection_Validation"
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

# Control: every test block size is allocated, used within bounds and freed.
vg_run control control
if ! grep -q 'WORKLOAD-DONE mode=control' "$VG_OUT"; then
    vg_dump control
    test_result_record FAIL "control: workload did not complete (rc=$VG_RC, output: $(vg_out_excerpt))"
elif vg_control_hits=$(vg_control_clean); then
    vg_summary_line
    test_result_record PASS "control: no memcheck report mentions a test block size (rc=$VG_RC)"
else
    printf '%s\n' "$vg_control_hits"
    vg_dump control
    test_result_record FAIL "control: memcheck reported an error on a test block of a defect-free run; first: $(printf '%s\n' "$vg_control_hits" | head -n 1)"
fi

for vd_mode in leak invalid_read invalid_write double_free mismatched struct_overflow array_overflow array_underflow; do
    vg_case_detect "$vd_mode" "$vd_mode" || true
done

test_result_finish
