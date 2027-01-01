#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Temporary debug experiment, not a product test. It repeats the RTC-woken
# s2idle cycle of DCVS_Suspend_Resume_Restore_Validation and
# BWMON_Suspend_Resume_Validation with the console kept alive through the
# suspend (printk console_suspend=N, console loglevel 8, pm_debug_messages,
# optionally pm_print_times), so the kernel lines of a cycle that resets the
# board reach the console. ARM selects the variable under test:
#   observe  - the cycle as the suites run it (control)
#   no-usb2  - the same, with the host-only USB 2.0 controller at 0xa400000
#              (dwc3-qcom a400000.usb and its xhci-hcd child) unbound first
# PASS means the diagnosis was confirmed, not that the code under test passed.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_system.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_suspend.sh"

TESTNAME="Debug_S2idle_Xhci_Reset"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

ARM=observe
CYCLES=4
SLEEP_S=10
PRINT_TIMES=1
USB2_ADDR=a400000
while [ "$#" -gt 0 ]; do
    case "$1" in
        --arm|--cycles|--sleep|--print-times)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL: $1 needs a value"
            case "$1" in
                --arm) ARM=$2 ;;
                --cycles) CYCLES=$2 ;;
                --sleep) SLEEP_S=$2 ;;
                *) PRINT_TIMES=$2 ;;
            esac
            shift 2
            ;;
        *) test_result_finish FAIL "$TESTNAME FAIL: unknown option $1" ;;
    esac
done
case "$ARM" in observe|no-usb2) ;; *) test_result_finish FAIL "$TESTNAME FAIL: --arm takes observe or no-usb2, got '$ARM'" ;; esac
is_decimal_in_range "$CYCLES" 1 8 || test_result_finish FAIL "$TESTNAME FAIL: --cycles must be 1 to 8"
is_decimal_in_range "$SLEEP_S" 5 60 || test_result_finish FAIL "$TESTNAME FAIL: --sleep must be 5 to 60"

ORIG_MEM_SLEEP=""
ORIG_PRINTK=""
ORIG_CONSUSP=""
# shellcheck disable=SC2317
restore_state() {
    bounded_timeout_cancel 2>/dev/null || :
    suspend_mem_sleep_restore "$ORIG_MEM_SLEEP" || :
    [ -z "$ORIG_PRINTK" ] || printf '%s\n' "$ORIG_PRINTK" >/proc/sys/kernel/printk 2>/dev/null || :
    [ -z "$ORIG_CONSUSP" ] || printf '%s\n' "$ORIG_CONSUSP" >/sys/module/printk/parameters/console_suspend 2>/dev/null || :
    printf '0\n' >/sys/power/pm_print_times 2>/dev/null || :
    printf '0\n' >/sys/power/pm_debug_messages 2>/dev/null || :
    return 0
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=restore_state

log_info "-------------------- Starting $TESTNAME (temporary debug experiment) --------------------"
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "$TESTNAME SKIP: needs root"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "$TESTNAME FAIL: no evidence directory"
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020"
wait_for_time_sync || true
log_info "[DBG-ENV] arm=$ARM cycles=$CYCLES sleep=${SLEEP_S}s print_times=$PRINT_TIMES kernel=$(uname -r) model=$(tr -d '\000' 2>/dev/null </proc/device-tree/model) soc_serial=$(cat /sys/devices/soc0/serial_number 2>/dev/null || echo unknown) cmdline=[$(cat /proc/cmdline)]"
preflight=$(suspend_ram_preflight mem) || test_result_finish SKIP "$TESTNAME SKIP: $preflight"
ORIG_MEM_SLEEP=$(suspend_mem_sleep_save)
suspend_mem_sleep_offers s2idle || test_result_finish SKIP "$TESTNAME SKIP: mem_sleep [$(cat /sys/power/mem_sleep)] has no s2idle"
rtc_name=$(suspend_rtc_alarm_select auto) || test_result_finish SKIP "$TESTNAME SKIP: no RTC with an alarm"

# Inventory of the USB controllers, the Ethernet MACs and the PCIe wake source.
for d in /sys/bus/platform/devices/*.usb /sys/bus/platform/devices/xhci-hcd.*; do
    [ -e "$d" ] || continue
    log_info "[DBG-USB] ${d##*/} driver=$(basename "$(readlink "$d/driver" 2>/dev/null)" 2>/dev/null) of=$(tr -d '\000' <"$d/of_node/name" 2>/dev/null)@$(basename "$(readlink -f "$d/of_node" 2>/dev/null)") parent=$(basename "$(dirname "$(readlink -f "$d")")") rpm=$(cat "$d/power/runtime_status" 2>/dev/null) wakeup=$(cat "$d/power/wakeup" 2>/dev/null)"
done
for n in /sys/class/net/*; do
    [ -e "$n/device" ] || continue
    log_info "[DBG-NET] ${n##*/} dev=$(basename "$(readlink -f "$n/device")") operstate=$(cat "$n/operstate" 2>/dev/null) carrier=$(cat "$n/carrier" 2>/dev/null)"
done

if [ "$ARM" = no-usb2 ]; then
    dev="$USB2_ADDR.usb"
    drv=$(basename "$(readlink "/sys/bus/platform/devices/$dev/driver" 2>/dev/null)" 2>/dev/null)
    if [ -z "$drv" ] || [ "$drv" = . ]; then
        test_result_finish SKIP "$TESTNAME SKIP: $dev is not bound (no host-only USB 2.0 controller on this board)"
    fi
    log_info "[DBG-CMD] echo $dev > /sys/bus/platform/drivers/$drv/unbind"
    uerr="$OUT_DIR/unbind.err"
    sysfs_attr_write "/sys/bus/platform/drivers/$drv/unbind" "$dev" "$uerr" ||
        test_result_finish FAIL "$TESTNAME FAIL: unbinding $dev from $drv failed: $(cat "$uerr" 2>/dev/null)"
    sleep 2
    left=$(for x in /sys/bus/platform/devices/xhci-hcd.*; do [ -e "$x/driver" ] && printf '%s ' "${x##*/}"; done)
    log_info "[DBG-USB] after unbind: $dev driver=$(basename "$(readlink "/sys/bus/platform/devices/$dev/driver" 2>/dev/null)" 2>/dev/null) bound xhci=[$left]"
fi

# Keep the console through suspend and show everything the kernel logs.
ORIG_PRINTK=$(tr -s '\t ' ' ' </proc/sys/kernel/printk 2>/dev/null)
ORIG_CONSUSP=$(cat /sys/module/printk/parameters/console_suspend 2>/dev/null)
log_info "[DBG-CMD] echo 8 > /proc/sys/kernel/printk; echo N > /sys/module/printk/parameters/console_suspend; echo 1 > /sys/power/pm_debug_messages; echo $PRINT_TIMES > /sys/power/pm_print_times"
printf '8\n' >/proc/sys/kernel/printk 2>/dev/null || log_warn "cannot raise the console loglevel"
printf 'N\n' >/sys/module/printk/parameters/console_suspend 2>/dev/null || log_warn "cannot clear printk console_suspend"
printf '1\n' >/sys/power/pm_debug_messages 2>/dev/null || log_warn "no /sys/power/pm_debug_messages"
printf '%s\n' "$PRINT_TIMES" >/sys/power/pm_print_times 2>/dev/null || log_warn "no /sys/power/pm_print_times"
for k in softlockup_panic hardlockup_panic; do
    [ -w "/proc/sys/kernel/$k" ] && printf '1\n' >"/proc/sys/kernel/$k" && log_info "[DBG-CMD] echo 1 > /proc/sys/kernel/$k"
done
log_info "[DBG-ENV] printk=[$(cat /proc/sys/kernel/printk)] console_suspend=$(cat /sys/module/printk/parameters/console_suspend 2>/dev/null) pm_debug_messages=$(cat /sys/power/pm_debug_messages 2>/dev/null) pm_print_times=$(cat /sys/power/pm_print_times 2>/dev/null)"
suspend_mem_sleep_select s2idle "$OUT_DIR/mem_sleep.err" || test_result_finish FAIL "$TESTNAME FAIL: cannot select s2idle: $(cat "$OUT_DIR/mem_sleep.err" 2>/dev/null)"

fails=""
i=1
while [ "$i" -le "$CYCLES" ]; do
    for x in /sys/bus/platform/devices/xhci-hcd.*; do
        [ -e "$x/driver" ] || continue
        log_info "[DBG-PRE] s2idle-$i ${x##*/} of=$(basename "$(readlink -f "$x/of_node" 2>/dev/null)" 2>/dev/null) parent=$(basename "$(dirname "$(readlink -f "$x")")") rpm=$(cat "$x/power/runtime_status" 2>/dev/null) wakeup=$(cat "$x/power/wakeup" 2>/dev/null)"
    done
    log_info "[DBG-CMD] s2idle-$i: rtcwake -d $rtc_name -m mem -s $SLEEP_S (arm=$ARM)"
    rc=0
    suspend_rtc_wake_cycle_checked "$rtc_name" "$SLEEP_S" "$OUT_DIR/s2idle-$i" || rc=$?
    log_info "[DBG-RESULT] s2idle-$i arm=$ARM rc=$rc took=${SUSPEND_CYCLE_SECONDS}s $SUSPEND_CYCLE_NOTE"
    while IFS= read -r l; do log_info "[DBG-SUSPEND-LOG] s2idle-$i $l"; done <"$OUT_DIR/s2idle-$i-suspend.log"
    [ "$rc" -eq 0 ] || fails="${fails:+$fails }s2idle-$i"
    sleep 2
    i=$((i + 1))
done

# The board came back from every cycle (a reset ends the job before this).
if [ "$ARM" = observe ]; then
    log_info "[DIAG] code under test (as built): FAILS - the s2idle-2 cycle of DCVS/BWMON_Suspend_Resume fails on qcs9100-ride-sx (xhci-hcd a400000 suspend -110, or a reset on one unit)"
    if [ -n "$fails" ]; then
        test_result_finish PASS "[PASS] diagnosis confirmed: the s2idle cycle fails with the console kept alive (arm=observe, failed: $fails); the lines above name the failing callback"
    fi
    test_result_finish FAIL "[FAIL] diagnosis refuted: every s2idle cycle completed with the console kept alive (arm=observe); the instrumentation changed the outcome"
fi
log_info "[DIAG] control arm (no-usb2): failed cycles=[${fails:-none}]"
if [ -z "$fails" ]; then
    test_result_finish PASS "[PASS] diagnosis confirmed: with $USB2_ADDR.usb unbound every s2idle cycle completed ($CYCLES of $CYCLES), the host-only USB 2.0 controller decides the failure"
fi
test_result_finish FAIL "[FAIL] diagnosis refuted: with $USB2_ADDR.usb unbound the cycles still failed ($fails)"
