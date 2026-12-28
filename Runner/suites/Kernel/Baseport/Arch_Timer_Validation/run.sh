#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Arch_Timer_Validation: functional validation of the ARM architected timer
# (clocksource, per-CPU clockevent, PPI interrupts, DT node, counter rate).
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

TESTNAME="Arch_Timer_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
SLEEP_SECONDS=1
SLEEP_TOLERANCE_CS=50
EXPECTED_MHZ=""
SYS_CLK=/sys/devices/system/clocksource/clocksource0
SYS_CLKEV=/sys/devices/system/clockevents

usage() {
    echo "Usage: $0 [--sleep-seconds N] [--tolerance-cs N] [--expected-mhz N]"
    echo "  --sleep-seconds N  pinned sleep per CPU used for tick/accuracy checks (default 1)"
    echo "  --tolerance-cs N   allowed sleep overshoot in 1/100 s (default 50)"
    echo "  --expected-mhz N   optional expected counter rate in MHz (decimal ok); logged rate must match within 1%"
}

# parse_args <args...>: validate options. Returns nonzero on bad input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --sleep-seconds|--tolerance-cs)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" || return 1
                [ "$2" -gt 0 ] || return 1
                if [ "$1" = "--sleep-seconds" ]; then
                    SLEEP_SECONDS="$2"
                else
                    SLEEP_TOLERANCE_CS="$2"
                fi
                shift 2
                ;;
            --expected-mhz)
                [ "$#" -ge 2 ] || return 1
                case "$2" in
                    ""|*[!0-9.]*|*.*.*) return 1 ;;
                esac
                EXPECTED_MHZ="$2"
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
}

on_signal() {
    test_result_finish FAIL "$TESTNAME interrupted by signal"
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap on_signal HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $*"
fi

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"
log_info "Selection: sleep=${SLEEP_SECONDS}s tolerance=${SLEEP_TOLERANCE_CS}cs clocksource=$SYS_CLK clockevents=$SYS_CLKEV"
log_info "Kernel: $(uname -rm 2>/dev/null)"

case "$(uname -m 2>/dev/null)" in
    aarch64|arm64|armv8*|arm*) : ;;
    *) test_result_finish SKIP "not an ARM target ($(uname -m)); architected timer absent" ;;
esac

# 1. Clocksource. arm_arch_timer.c registers arch_sys_counter (rating 400);
# the memory-mapped frame adds arch_mmio_counter (rating 300) next to it.
if [ -r "$SYS_CLK/current_clocksource" ]; then
    cur="$(cat "$SYS_CLK/current_clocksource")"
    avail="$(cat "$SYS_CLK/available_clocksource" 2>/dev/null)"
    log_info "clocksource current='$cur' available='$avail'"
    case " $avail " in
        *" arch_sys_counter "*)
            test_result_record PASS "arch counter clocksource is registered" ;;
        *) test_result_record FAIL "no arch_sys_counter in available_clocksource '$avail'" ;;
    esac
    if [ "$cur" = arch_sys_counter ]; then
        test_result_record PASS "current clocksource is $cur"
    else
        test_result_record FAIL "current clocksource is '$cur', expected arch_sys_counter"
    fi
else
    test_result_record SKIP "clocksource sysfs ($SYS_CLK) not readable"
fi

# 2. Per-CPU clockevent device: every online CPU ticks on its own
# arch_sys_timer; arch_mem_timer is a global device, not a per-CPU one.
cpus="$(get_online_cpus | tr '\n' ' ')"
[ -n "$cpus" ] || cpus="0"
log_info "online CPUs: $cpus"
if [ -d "$SYS_CLKEV" ]; then
    ncpu=0
    ev_bad=""
    for c in $cpus; do
        ncpu=$((ncpu + 1))
        dev="$(read_first_line "$SYS_CLKEV/clockevent$c/current_device")"
        log_info "clockevent$c current_device=${dev:-<none>}"
        [ "$dev" = arch_sys_timer ] || ev_bad="$ev_bad cpu$c=${dev:-<none>}"
    done
    log_info "broadcast current_device=$(read_first_line "$SYS_CLKEV/broadcast/current_device" || true)"
    if [ -z "$ev_bad" ]; then
        test_result_record PASS "arch_sys_timer is the clockevent of all $ncpu online CPUs"
    else
        test_result_record FAIL "online CPUs without the arch_sys_timer clockevent:$ev_bad"
    fi
else
    test_result_record SKIP "clockevents sysfs ($SYS_CLKEV) missing"
fi

# 3. DT node and rate
dt_node="$(dt_list_compatible_nodes arm,armv8-timer 2>/dev/null | head -n 1)"
[ -n "$dt_node" ] || dt_node="$(dt_list_compatible_nodes arm,armv7-timer 2>/dev/null | head -n 1)"
if [ -n "$dt_node" ]; then
    dt_compat="$(dt_property_text "$dt_node" compatible)"
    test_result_record PASS "DT timer node $dt_node compatible '$dt_compat'"
elif [ -d /proc/device-tree ] || [ -d /sys/firmware/devicetree/base ]; then
    test_result_record FAIL "device tree boot without an enabled arm,armv8-timer or arm,armv7-timer node"
else
    test_result_record SKIP "no device tree (ACPI boot); DT timer node not checked"
fi

# The boot line reports arch_timer_rate, which is the DT clock-frequency when
# the node has one and CNTFRQ_EL0 otherwise. It says what the kernel
# registered, not how fast the counter runs: Arch_Timer_Rate_Accuracy checks
# that against an independent clock.
banner="$(arch_timer_banner || true)"
banner_hz="${banner%% *}"
banner_ppi="${banner#* }"
dt_hz="$(arch_timer_dt_rate_hz || true)"
log_info "counter rate sources: kernel log '${banner:-none}' (Hz, timer PPI), DT clock-frequency '${dt_hz:-none}' Hz, expected '${EXPECTED_MHZ:-unset}' MHz"
ref_hz="${banner_hz:-$dt_hz}"
if [ -z "$ref_hz" ]; then
    test_result_record SKIP "no counter rate source: arch_timer boot line found in neither journalctl -k -b nor dmesg (ring buffer wrapped, no journal) and no DT clock-frequency property"
else
    if [ "$ref_hz" -ge 1000000 ] && [ "$ref_hz" -le 1000000000 ]; then
        test_result_record PASS "counter rate $ref_hz Hz within 1 MHz..1 GHz${banner_ppi:+ (timer PPI $banner_ppi)}"
    else
        test_result_record FAIL "counter rate $ref_hz Hz outside 1 MHz..1 GHz"
    fi
    if [ -n "$banner_hz" ] && [ -n "$dt_hz" ]; then
        # The line prints the DT value truncated to 10 kHz.
        if [ "$banner_hz" -le "$dt_hz" ] && [ $((dt_hz - banner_hz)) -lt 10000 ]; then
            test_result_record PASS "kernel rate $banner_hz Hz is the DT clock-frequency $dt_hz Hz"
        else
            test_result_record FAIL "kernel rate $banner_hz Hz is not the DT clock-frequency $dt_hz Hz that arm_arch_timer.c must use"
        fi
    fi
    if [ -n "$EXPECTED_MHZ" ]; then
        if awk -v a="$ref_hz" -v b="$EXPECTED_MHZ" 'BEGIN{b *= 1000000; d=a-b; if(d<0)d=-d; exit !(b > 0 && d <= b*0.01)}'; then
            test_result_record PASS "counter rate $ref_hz Hz matches expected ${EXPECTED_MHZ} MHz"
        else
            test_result_record FAIL "counter rate $ref_hz Hz does not match expected ${EXPECTED_MHZ} MHz"
        fi
    fi
fi

# 4. Interrupt per CPU
irq_line="$(get_interrupt_line_by_name arch_timer)"
log_info "arch timer interrupt: ${irq_line:-none}"
if [ -z "$irq_line" ]; then
    test_result_record FAIL "no arch_timer line in /proc/interrupts; PPI not registered"
else
    test_result_record PASS "arch_timer interrupt present in /proc/interrupts"
    # 5. Pinned sleep: the CPU's own clockevent has to fire to wake the task.
    # Elapsed time comes from /proc/uptime, which runs on the same counter.
    if command -v taskset >/dev/null 2>&1; then
        want=$((SLEEP_SECONDS * 1000))
        hi=$((want + SLEEP_TOLERANCE_CS * 10))
        for c in $cpus; do
            b="$(get_interrupt_cpu_count arch_timer "$c" || true)"
            t0="$(get_monotonic_ms)"
            if ! taskset -c "$c" sleep "$SLEEP_SECONDS"; then
                test_result_record SKIP "cpu$c: taskset sleep failed (cpu may have gone offline)"
                continue
            fi
            t1="$(get_monotonic_ms)"
            a="$(get_interrupt_cpu_count arch_timer "$c" || true)"
            el=$((t1 - t0))
            log_info "cpu$c: irq before=${b:-?} after=${a:-?} elapsed=${el}ms want=$((want - 20))..${hi}ms"
            if ! is_unsigned_number "$b" || ! is_unsigned_number "$a"; then
                test_result_record FAIL "cpu$c: no arch_timer counter column in /proc/interrupts"
            elif [ "$a" -le "$b" ]; then
                test_result_record FAIL "cpu$c: arch timer irq count did not advance during ${SLEEP_SECONDS}s pinned sleep ($b -> $a)"
            elif [ "$el" -lt $((want - 20)) ] || [ "$el" -gt "$hi" ]; then
                test_result_record FAIL "cpu$c: ${SLEEP_SECONDS}s sleep measured ${el}ms, allowed $((want - 20))..${hi}ms"
            else
                test_result_record PASS "cpu$c: timer irq advanced $b -> $a, sleep ${el}ms within bounds"
            fi
        done
    else
        test_result_record SKIP "taskset not available; per-CPU timer interrupt and sleep accuracy not checked"
    fi
fi

# 6. Monotonic clock (nanosecond resolution, CLOCK_MONOTONIC_RAW, backed by the arch counter)
if command -v python3 >/dev/null 2>&1; then
    mono_out="$(python3 "$TOOLS/arch_timer_client.py" monotonic --samples 200000 2>"$OUT_DIR/monotonic.err")"
    log_info "monotonic raw: ${mono_out:-no output}"
    log_file_tail_with_label MONOTONIC-ERR "$OUT_DIR/monotonic.err" 5
    mono_steps="$(system_resource_field "$mono_out" steps)"
    if [ "$(system_resource_field "$mono_out" backward)" = 1 ]; then
        test_result_record FAIL "CLOCK_MONOTONIC_RAW went backwards: $(system_resource_field "$mono_out" detail)"
    elif ! is_unsigned_number "$mono_steps" || [ "$mono_steps" -lt 100 ]; then
        test_result_record FAIL "CLOCK_MONOTONIC_RAW did not advance across 200000 reads (${mono_out:-no output}) $(read_last_line "$OUT_DIR/monotonic.err")"
    else
        test_result_record PASS "CLOCK_MONOTONIC_RAW monotonic over 200000 ns-resolution samples ($mono_out)"
    fi
else
    test_result_record SKIP "python3 not available; ns-resolution monotonic check not run"
fi

# 7. kernel log
if scan_dmesg_errors "$OUT_DIR" "arch_timer|arch_sys_counter|clocksource|clockevent|timekeeping" >/dev/null 2>&1; then
    log_info "kernel errors:"
    head -n 20 "$DMESG_ERRORS"
    test_result_record FAIL "kernel log reports timer/clocksource errors (see $DMESG_ERRORS)"
elif [ "${DMESG_ACCESS_STATUS:-unknown}" = "available" ]; then
    test_result_record PASS "no timer/clocksource errors in kernel log"
else
    test_result_record SKIP "kernel log not accessible (${DMESG_ACCESS_STATUS:-unknown})"
fi

test_result_finish
