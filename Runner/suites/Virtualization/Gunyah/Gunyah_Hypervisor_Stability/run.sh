#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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
. "$TOOLS/lib_gunyah.sh"

TESTNAME="Gunyah_Hypervisor_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted by a signal"' HUP INT TERM

count_fds() {
    cf_n=0
    for cf_f in "/proc/$$/fd"/*; do
        [ -e "$cf_f" ] && cf_n=$((cf_n + 1))
    done
    echo "$cf_n"
}

ITERATIONS=20
while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations)
            if [ "$#" -lt 2 ]; then
                test_result_finish FAIL "--iterations needs a value"
            fi
            ITERATIONS="$2"
            shift 2
            ;;
        -h|--help)
            echo "Usage: $0 [--iterations N]   (default 20)"
            echo "  Repeat the Gunyah guest watchdog-path check N times and verify the verdict,"
            echo "  the process fd count and the Gunyah kernel log stay stable."
            exit 0
            ;;
        *)
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done
case "$ITERATIONS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "invalid ITERATIONS '$ITERATIONS': need a positive integer" ;;
esac

log_info "-------------------Starting $TESTNAME Testcase----------------------------"
ensure_reasonable_clock || log_warn "Clock seeding failed"
wait_for_time_sync || log_info "System clock is not synchronized; no durations are measured"
log_info "Config: ITERATIONS=$ITERATIONS"

gunyah_guest_prereq
gunyah_wdt_check
first_rc=$?
log_info "Baseline gunyah_wdt_check rc=$first_rc: $GUNYAH_WDT_REASON"
if [ "$first_rc" -eq 2 ]; then
    test_result_finish SKIP "gunyah-wdt path not judged on this board: $GUNYAH_WDT_REASON"
fi
if [ "$first_rc" -ne 0 ]; then
    # A loop that repeats a failing baseline would only prove the fault is stable.
    test_result_finish FAIL "baseline gunyah-wdt check failed before the loop: $GUNYAH_WDT_REASON"
fi
gunyah_dmesg_check before
if [ "$?" -eq 1 ]; then
    test_result_finish FAIL "Gunyah/RM errors before the loop: $GUNYAH_DMESG_REASON"
fi

fds_before="$(count_fds)"
i=1
while [ "$i" -le "$ITERATIONS" ]; do
    gunyah_wdt_check >/dev/null 2>&1
    rc=$?
    log_info "iteration $i/$ITERATIONS: rc=$rc (baseline $first_rc)"
    if [ "$rc" -ne 0 ]; then
        test_result_finish FAIL "iteration $i: gunyah_wdt_check rc=$rc after a passing baseline: $GUNYAH_WDT_REASON"
    fi
    i=$((i + 1))
done
fds_after="$(count_fds)"
log_info "fd count before=$fds_before after=$fds_after"
if [ "$fds_after" -gt "$fds_before" ]; then
    test_result_record FAIL "fd leak over $ITERATIONS iterations: $fds_before -> $fds_after"
else
    test_result_record PASS "$ITERATIONS iterations passed the gunyah-wdt check like the baseline, fds $fds_before -> $fds_after"
fi
gunyah_dmesg_check after
case "$?" in
    0) test_result_record PASS "no Gunyah/RM errors after $ITERATIONS iterations" ;;
    1) test_result_record FAIL "Gunyah/RM errors after the loop: $GUNYAH_DMESG_REASON" ;;
    *) log_warn "kernel-log scan not counted: $GUNYAH_DMESG_REASON" ;;
esac
test_result_finish
