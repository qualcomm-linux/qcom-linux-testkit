#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Lock_Torture_Param_Validation: locktorture module parameter ABI, error and boundary paths.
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
. "$TOOLS/lib_locktorture.sh"

TESTNAME="Lock_Torture_Param_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
RUN_SECONDS=6

usage() {
    echo "Usage: $0 [--run-seconds V]"
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --run-seconds)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                RUN_SECONDS="$2"
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
}

# Remove everything the test started: background load, then the module.
suite_cleanup() {
    :
    lt_unload || { log_warn "locktorture is still loaded after cleanup"; return 1; }
    return 0
}

on_signal() {
    test_result_finish FAIL "$TESTNAME interrupted by signal"
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034
TEST_RESULT_CLEANUP=suite_cleanup
trap on_signal HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $*"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
# shellcheck disable=SC2034
LT_OUT="$OUT_DIR"
log_info "Evidence: $OUT_DIR"
lt_prepare
ncpu=$(get_online_cpus | wc -l | tr -d " ")
if ! is_unsigned_number "$ncpu" || [ "$ncpu" -le 0 ]; then
    test_result_finish FAIL "no online CPU listed in /sys/devices/system/cpu/online"
fi
scan_dmesg_errors "$OUT_DIR/pre" "$LT_MODULE_REGEX" >/dev/null 2>&1 || true
if [ "${DMESG_ACCESS_STATUS:-unknown}" != available ]; then
    test_result_finish SKIP "kernel log evidence unavailable status=${DMESG_ACCESS_STATUS:-unknown}"
fi
case "$WRITERS" in
    auto) ;;
    *[!0-9]*|0*) test_result_finish FAIL "invalid --writers value: $WRITERS (auto or a positive number)" ;;
esac
if [ "$WRITERS" = auto ]; then
    WRITERS=$(lt_default_writers "$ncpu")
fi
log_info "Selection: run_seconds=$RUN_SECONDS online_cpus=$ncpu kernel=$(uname -r)"

# 1: the kernel rejects an unknown type and names the supported ones.
lt_run no_such_lock_type 1 2 - 5 badtype
rc=$?
if [ "$rc" -eq 2 ]; then
    test_result_record SKIP "invalid type: kernel log window unavailable"
elif [ "$rc" -eq 0 ] || [ "$LT_RC" -eq 0 ]; then
    test_result_record FAIL "invalid torture_type was accepted by modprobe (rc=$LT_RC)"
elif ! grep -q 'invalid torture type' "$LT_WINDOW"; then
    test_result_record FAIL "invalid torture_type rejected (rc=$LT_RC) without the 'invalid torture type' kernel message"
else
    test_result_record PASS "invalid torture_type rejected rc=$LT_RC with the kernel message"
    types=$(grep 'lock-torture types' "$LT_WINDOW" | tail -n 1)
    log_info "kernel reported: $types"
    missing=""
    for t in spin_lock spin_lock_irq rw_lock mutex_lock; do
        case " $types " in
            *" $t "*) ;;
            *) missing="$missing $t" ;;
        esac
    done
    if [ -n "$missing" ]; then
        test_result_record FAIL "supported-type list lacks:$missing (list: '$types')"
    else
        test_result_record PASS "supported-type list names spin_lock spin_lock_irq rw_lock mutex_lock"
    fi
fi
if lt_loaded; then
    test_result_record FAIL "locktorture stays loaded after the rejected load"
    lt_unload || true
fi

# 2: no locking thread at all must be refused.
lt_run spin_lock 1 0 - 5 nothreads
rc=$?
if [ "$rc" -eq 2 ]; then
    test_result_record SKIP "zero writers: kernel log window unavailable"
elif [ "$LT_RC" -eq 0 ]; then
    test_result_record FAIL "nwriters_stress=0 on spin_lock (no readers) was accepted"
elif ! grep -q 'must run at least one locking thread' "$LT_WINDOW"; then
    test_result_record FAIL "nwriters_stress=0 rejected (rc=$LT_RC) without 'must run at least one locking thread'"
else
    test_result_record PASS "zero locking threads refused rc=$LT_RC"
fi
lt_unload || test_result_record FAIL "locktorture stays loaded after the zero-thread load"

# 3 and 4: boundary values still run a clean test.
lt_run mutex_lock "$RUN_SECONDS" 1 - 0 onewriter
rc=$?
if [ "$rc" -ne 0 ]; then
    test_result_record FAIL "nwriters_stress=1 stat_interval=0 did not run (rc=$rc modprobe=$LT_RC)"
else
    lt_judge onewriter 0 1000000 "mutex_lock one writer, periodic stats off"
fi
lt_run spin_lock_irq "$RUN_SECONDS" 1 - 1 statfast
rc=$?
if [ "$rc" -ne 0 ]; then
    test_result_record FAIL "stat_interval=1 did not run (rc=$rc modprobe=$LT_RC)"
else
    lt_judge statfast "$RUN_SECONDS" 1 "spin_lock_irq stat_interval=1"
fi

# 5: after the failed loads the module still works (no stale state).
lt_run spin_lock "$RUN_SECONDS" 2 - 3 recovery
rc=$?
if [ "$rc" -ne 0 ]; then
    test_result_record FAIL "load after rejected loads failed (rc=$rc modprobe=$LT_RC)"
else
    lt_judge recovery "$RUN_SECONDS" 3 "spin_lock after rejected loads"
fi
test_result_finish
