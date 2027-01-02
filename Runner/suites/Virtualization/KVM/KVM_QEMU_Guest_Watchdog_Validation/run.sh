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

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kvm.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kvm_guest_watchdog.sh"

TESTNAME="KVM_QEMU_Guest_Watchdog_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

ACTIONS="${ACTIONS:-pause reset shutdown poweroff}"
WDT_TIMEOUT="${WDT_TIMEOUT:-5}"
MARGIN="${MARGIN:-30}"
BOOT_TIMEOUT="${BOOT_TIMEOUT:-180}"
GUEST_KERNEL="${GUEST_KERNEL:-}"
GUEST_INITRD="${GUEST_INITRD:-}"
GUEST_MEM="${GUEST_MEM:-256}"
QEMU_BIN="${QEMU_BIN:-}"

usage() {
    cat <<USAGE
Usage: $0 [--actions "pause reset shutdown poweroff"]
          [--wdt-timeout S] [--margin S] [--boot-timeout S] [--kernel IMAGE]
          [--initrd FILE] [--memory MB] [--qemu BIN]
Boots a KVM guest with an emulated i6300esb watchdog that the guest arms and
stops feeding, and checks that QEMU takes each -watchdog-action.
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --actions) ACTIONS="${2:-}"; shift 2 ;;
        --wdt-timeout) WDT_TIMEOUT="${2:-}"; shift 2 ;;
        --margin) MARGIN="${2:-}"; shift 2 ;;
        --boot-timeout) BOOT_TIMEOUT="${2:-}"; shift 2 ;;
        --kernel) GUEST_KERNEL="${2:-}"; shift 2 ;;
        --initrd) GUEST_INITRD="${2:-}"; shift 2 ;;
        --memory) GUEST_MEM="${2:-}"; shift 2 ;;
        --qemu) QEMU_BIN="${2:-}"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "usage requested" ;;
        *)
            usage
            test_result_finish FAIL "Unknown option: $1"
            ;;
    esac
done

for kv_num in "$WDT_TIMEOUT" "$MARGIN" "$BOOT_TIMEOUT" "$GUEST_MEM"; do
    case "$kv_num" in
        ''|*[!0-9]*|0*) test_result_finish FAIL "Numeric option has invalid value: '$kv_num'" ;;
    esac
done
for kv_act in $ACTIONS; do
    case "$kv_act" in
        pause|reset|shutdown|poweroff) ;;
        *) test_result_finish FAIL "Unsupported watchdog action: $kv_act" ;;
    esac
done
[ -n "$ACTIONS" ] || test_result_finish FAIL "No watchdog action selected"

WORK_ROOT=""
cleanup() {
    [ -z "$WORK_ROOT" ] || kvm_wdg_stop_all "$WORK_ROOT"
    return 0
}
interrupted() {
    cleanup
    TEST_RESULT_CLEANUP=""
    test_result_finish FAIL "interrupted"
}
trap interrupted HUP INT TERM
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup

# Seed the clock before the first step so console timestamps are not at 1970
# or the build date; every duration and deadline stays monotonic.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence directory under $PWD/results"
WORK_ROOT="$RESULT_DIR"
kvm_wdg_prepare
prc=$?
if [ "$prc" -eq 2 ]; then
    test_result_finish SKIP "$KWD_MSG"
elif [ "$prc" -ne 0 ]; then
    test_result_finish FAIL "$KWD_MSG"
fi
MARK=$(kernel_log_mark 2>/dev/null || true)
log_info "=== $TESTNAME: actions='$ACTIONS' wdt_timeout=${WDT_TIMEOUT}s margin=${MARGIN}s boot_timeout=${BOOT_TIMEOUT}s mem=${GUEST_MEM}M ==="
ran=0
for ACT in $ACTIONS; do
    kvm_wdg_guest_run "$ACT" "$WORK_ROOT/$ACT"
    grc=$?
    reason=$(cat "$WORK_ROOT/$ACT/reason" 2>/dev/null)
    case "$grc" in
        0) ran=$((ran + 1)); test_result_record PASS "[$ACT] $reason" ;;
        2)
            # Every guest boots the same kernel and initrd, so a driver-absent
            # answer after another action ran is not a missing driver.
            if [ "$ran" -eq 0 ] && [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
                test_result_finish SKIP "$reason"
            fi
            test_result_record FAIL "[$ACT] skipped after $ran action(s) ran: $reason"
            ;;
        *) ran=$((ran + 1)); test_result_record FAIL "[$ACT] $reason" ;;
    esac
done
[ "$ran" -gt 0 ] || test_result_record FAIL "No action completed a guest run"
kvm_wdg_host_fault_gate "$MARK" "$RESULT_DIR"
if [ $? -eq 1 ]; then
    test_result_record FAIL "Host kernel logged a KVM fault during the guest runs: $KWH_FIRST"
fi
test_result_finish
