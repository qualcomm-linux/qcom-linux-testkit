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

TESTNAME="KVM_QEMU_Guest_Watchdog_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

CYCLES="${CYCLES:-3}"
WDT_TIMEOUT="${WDT_TIMEOUT:-5}"
MARGIN="${MARGIN:-30}"
BOOT_TIMEOUT="${BOOT_TIMEOUT:-180}"
GUEST_KERNEL="${GUEST_KERNEL:-}"
GUEST_INITRD="${GUEST_INITRD:-}"
GUEST_MEM="${GUEST_MEM:-256}"
QEMU_BIN="${QEMU_BIN:-}"

usage() {
    cat <<USAGE
Usage: $0 [--cycles N]
          [--wdt-timeout S] [--margin S] [--boot-timeout S] [--kernel IMAGE]
          [--initrd FILE] [--memory MB] [--qemu BIN]
One guest with the reset action is left to be reset by its watchdog CYCLES
times in a row; each reboot must happen in time and re-arm the watchdog.
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --cycles) CYCLES="${2:-}"; shift 2 ;;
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

for kv_num in "$WDT_TIMEOUT" "$MARGIN" "$BOOT_TIMEOUT" "$GUEST_MEM" "$CYCLES"; do
    case "$kv_num" in
        ''|*[!0-9]*|0*) test_result_finish FAIL "Numeric option has invalid value: '$kv_num'" ;;
    esac
done
case "$CYCLES" in ''|*[!0-9]*|0*) test_result_finish FAIL "Invalid CYCLES" ;; esac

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
log_info "=== $TESTNAME: cycles=$CYCLES wdt_timeout=${WDT_TIMEOUT}s margin=${MARGIN}s ==="
SD="$WORK_ROOT/guest"
CON="$SD/console.log"
kvm_wdg_start reset "$SD" || test_result_finish FAIL "Cannot start the guest"
spid=$KWG_PID
nproc0=$(kvm_wdg_count_procs)
kvm_wdg_wait_marker WDT_GUEST_BOOT "$CON" "$BOOT_TIMEOUT" 1 "$spid"
swait=$?
if [ "$swait" -ne 0 ]; then
    kvm_wdg_boot_evidence "$CON" boot
    kvm_wdg_tail "$CON" 20 console
    kvm_wdg_tail "$SD/qemu.out" 20 qemu
    if [ "$swait" -eq 3 ]; then
        kvm_wdg_stop "$SD"
        test_result_finish FAIL "guest kernel panicked before reaching userspace: $(kvm_wdg_panic_line "$CON")"
    fi
    if [ "$swait" -eq 2 ]; then
        kvm_wdg_qemu_exit "$spid" "$SD"
        test_result_finish FAIL "QEMU exited before the guest booted (rc=$KWE_RC): $(tail -n 1 "$SD/qemu.out" 2>/dev/null)"
    fi
    test_result_finish FAIL "guest did not reach userspace within ${BOOT_TIMEOUT}s"
fi
kvm_wdg_dev_check "$CON" "$spid" guest
drc=$?
if [ "$drc" -ne 0 ]; then
    kvm_wdg_stop "$SD"
    if [ "$drc" -eq 2 ]; then
        test_result_finish SKIP "$KWD_MSG"
    fi
    test_result_finish FAIL "$KWD_MSG"
fi
fd0=""
rss0=""
RSS_LIMIT_KB=$((GUEST_MEM * 1024 / 4))
c=1
while [ "$c" -le "$CYCLES" ]; do
    t0=$(get_monotonic_seconds)
    kvm_wdg_wait_marker WDT_GUEST_BOOT "$CON" "$((WDT_TIMEOUT + MARGIN + BOOT_TIMEOUT))" "$((c + 1))" "$spid"
    cw=$?
    if [ "$cw" -ne 0 ]; then
        kvm_wdg_tail "$CON" 20 console
        case "$cw" in
            2)
                kvm_wdg_qemu_exit "$spid" "$SD"
                kvm_wdg_tail "$SD/qemu.out" 20 qemu
                test_result_record FAIL "cycle $c: QEMU exited during the watchdog reset (rc=$KWE_RC, boots=$(kvm_wdg_count WDT_GUEST_BOOT "$CON")): $(tail -n 1 "$SD/qemu.out" 2>/dev/null)"
                ;;
            3)
                kvm_wdg_tail "$SD/qemu.out" 10 qemu
                test_result_record FAIL "cycle $c: guest kernel panicked after the watchdog reset: $(kvm_wdg_panic_line "$CON")"
                ;;
            *)
                kvm_wdg_tail "$SD/qemu.out" 10 qemu
                test_result_record FAIL "cycle $c: no guest reboot after the watchdog expired (boots=$(kvm_wdg_count WDT_GUEST_BOOT "$CON"), waited $(( $(get_monotonic_seconds) - t0 ))s)"
                ;;
        esac
        break
    fi
    if ! kvm_wdg_wait_marker WDT_ARMED "$CON" 30 "$((c + 1))" "$spid"; then
        test_result_record FAIL "cycle $c: rebooted guest did not arm /dev/watchdog again (armed=$(kvm_wdg_count WDT_ARMED "$CON"))"
        break
    fi
    if ! kvm_wdg_pid_alive "$spid"; then
        kvm_wdg_qemu_exit "$spid" "$SD"
        kvm_wdg_tail "$SD/qemu.out" 20 qemu
        test_result_record FAIL "cycle $c: QEMU exited unexpectedly (rc=$KWE_RC): $(tail -n 1 "$SD/qemu.out" 2>/dev/null)"
        break
    fi
    cfd=$(kvm_wdg_pid_fds "$spid")
    crss=$(kvm_wdg_pid_rss_kb "$spid")
    cgst=$(kvm_wdg_count_guests "$SD")
    log_info "cycle $c/$CYCLES: qemu pid=$spid fds=$cfd rss=${crss}kB live_guests=$cgst"
    if [ "$cgst" -gt 1 ]; then
        test_result_record FAIL "cycle $c: $cgst QEMU processes serve qmp.sock in $SD, expected 1"
        break
    fi
    if [ -z "$fd0" ]; then
        fd0=$cfd
        rss0=$crss
    elif [ "$cfd" -gt "$((fd0 + 2))" ]; then
        test_result_record FAIL "cycle $c: QEMU file descriptors grew from $fd0 (cycle 1) to $cfd"
        break
    elif [ "$crss" -gt "$((rss0 + RSS_LIMIT_KB))" ]; then
        test_result_record FAIL "cycle $c: QEMU RSS grew from ${rss0}kB (cycle 1) to ${crss}kB, limit +${RSS_LIMIT_KB}kB (a quarter of the guest memory)"
        break
    fi
    log_info "cycle $c/$CYCLES: boots=$(kvm_wdg_count WDT_GUEST_BOOT "$CON") armed=$(kvm_wdg_count WDT_ARMED "$CON") took=$(( $(get_monotonic_seconds) - t0 ))s"
    test_result_record PASS "cycle $c: watchdog reset and guest re-armed"
    c=$((c + 1))
done
nproc1=$(kvm_wdg_count_procs)
log_info "resources: QEMU fds ${fd0:-n/a} (cycle 1), rss ${rss0:-n/a}kB (cycle 1), host processes $nproc0 -> $nproc1"
kvm_wdg_stop "$SD"
left=$(kvm_wdg_count_guests "$SD")
if [ "$left" -ne 0 ]; then
    test_result_record FAIL "$left QEMU process(es) for qmp.sock in $SD remain after the guest was stopped"
fi
kvm_wdg_host_fault_gate "$MARK" "$RESULT_DIR"
if [ $? -eq 1 ]; then
    test_result_record FAIL "Host kernel logged a KVM fault during the guest runs: $KWH_FIRST"
fi
test_result_finish
