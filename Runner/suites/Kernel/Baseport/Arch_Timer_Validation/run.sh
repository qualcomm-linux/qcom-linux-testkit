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
# shellcheck disable=SC1091
. "$TOOLS/lib_arch_timer.sh"

TESTNAME="Arch_Timer_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
OUT_DIR="$SCRIPT_DIR/results"
SLEEP_SECONDS="${SLEEP_SECONDS:-1}"
SLEEP_TOLERANCE_CS="${SLEEP_TOLERANCE_CS:-50}"
EXPECTED_MHZ="${EXPECTED_MHZ:-}"
SYS_CLK="${ARCH_TIMER_SYS_CLK:-/sys/devices/system/clocksource/clocksource0}"
SYS_CLKEV="${ARCH_TIMER_SYS_CLKEV:-/sys/devices/system/clockevents}"
SYS_CPU="${ARCH_TIMER_SYS_CPU:-/sys/devices/system/cpu}"
PROC_INTR="${ARCH_TIMER_PROC_INTR:-/proc/interrupts}"
DT_TIMER="${ARCH_TIMER_DT:-/proc/device-tree/timer}"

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

mkdir -p "$OUT_DIR" || test_result_finish FAIL "cannot create $OUT_DIR"
log_info "Selection: sleep=${SLEEP_SECONDS}s tolerance=${SLEEP_TOLERANCE_CS}cs clocksource=$SYS_CLK clockevents=$SYS_CLKEV"
log_info "Kernel: $(uname -rm 2>/dev/null)"

case "$(uname -m 2>/dev/null)" in
    aarch64|arm64|armv8*|arm*) : ;;
    *) test_result_finish SKIP "not an ARM target ($(uname -m)); architected timer absent" ;;
esac

# 1. Clocksource
if [ -r "$SYS_CLK/current_clocksource" ]; then
    cur="$(cat "$SYS_CLK/current_clocksource")"
    avail="$(cat "$SYS_CLK/available_clocksource" 2>/dev/null)"
    log_info "clocksource current='$cur' available='$avail'"
    case " $avail " in
        *" arch_sys_counter "*|*" arch_mem_counter "*)
            test_result_record PASS "arch counter clocksource is registered" ;;
        *) test_result_record FAIL "no arch_sys_counter in available_clocksource '$avail'" ;;
    esac
    case "$cur" in
        arch_sys_counter|arch_mem_counter)
            test_result_record PASS "current clocksource is $cur" ;;
        *) test_result_record FAIL "current clocksource is '$cur', expected arch_sys_counter" ;;
    esac
else
    test_result_record SKIP "clocksource sysfs ($SYS_CLK) not readable"
fi

# 2. Per-CPU clockevent device
online="$(cat "$SYS_CPU/online" 2>/dev/null)"
[ -n "$online" ] || online="0"
cpus="$(at_online_cpus "$online")"
log_info "online CPUs: $online -> $cpus"
ev_seen=0
ev_bad=0
for d in "$SYS_CLKEV"/clockevent*; do
    [ -r "$d/current_device" ] || continue
    dev="$(cat "$d/current_device")"
    log_info "$(basename "$d") current_device=$dev"
    case "$dev" in
        arch_sys_timer|arch_mem_timer) ev_seen=$((ev_seen + 1)) ;;
    esac
done
if [ -d "$SYS_CLKEV" ]; then
    ncpu=0
    for _c in $cpus; do ncpu=$((ncpu + 1)); done
    for d in "$SYS_CLKEV"/clockevent*; do
        [ -r "$d/current_device" ] || continue
        case "$(cat "$d/current_device")" in
            arch_sys_timer|arch_mem_timer) : ;;
            *) ev_bad=$((ev_bad + 1)) ;;
        esac
    done
    if [ "$ev_seen" -ge "$ncpu" ] && [ "$ncpu" -gt 0 ]; then
        test_result_record PASS "arch timer clockevent on $ev_seen devices for $ncpu online CPUs"
    else
        test_result_record FAIL "arch timer clockevents=$ev_seen but $ncpu CPUs online (non-arch devices: $ev_bad)"
    fi
else
    test_result_record SKIP "clockevents sysfs ($SYS_CLKEV) missing"
fi

# 3. DT node and rate
dt_compat=""
if [ -d "$DT_TIMER" ]; then
    dt_compat="$(tr '\0' ' ' <"$DT_TIMER/compatible" 2>/dev/null)"
    log_info "DT timer compatible: $dt_compat"
    case "$dt_compat" in
        *arm,armv8-timer*|*arm,armv7-timer*)
            test_result_record PASS "DT timer node compatible '$dt_compat'" ;;
        *) test_result_record FAIL "DT timer node has unexpected compatible '$dt_compat'" ;;
    esac
else
    test_result_record SKIP "DT timer node $DT_TIMER absent (ACPI or non-DT boot)"
fi

if scan_dmesg_errors "$OUT_DIR" "arch_timer|arch_sys_counter" >/dev/null 2>&1; then :; fi
mhz="$(dmesg 2>/dev/null | sed -n 's/.*arch_timer: cp15 timer([a-z]*) running at \([0-9.]*\)MHz.*/\1/p' | head -n 1)"
if [ -z "$mhz" ]; then
    mhz="$(dmesg 2>/dev/null | sed -n 's/.*arch_timer:.*running at \([0-9.]*\)MHz.*/\1/p' | head -n 1)"
fi
# DT clock-frequency (big-endian u32, Hz) is an independent source for the rate
dt_mhz=""
if [ -r "$DT_TIMER/clock-frequency" ]; then
    dt_hz="$(od -An -tu1 -N4 "$DT_TIMER/clock-frequency" 2>/dev/null | awk 'NF==4{printf "%.0f", (($1*256+$2)*256+$3)*256+$4}')"
    if [ -n "$dt_hz" ] && [ "$dt_hz" -gt 0 ] 2>/dev/null; then
        dt_mhz="$(awk -v h="$dt_hz" 'BEGIN{printf "%.4f", h/1000000}')"
    fi
fi
log_info "counter rate sources: dmesg='${mhz:-none}' MHz, DT clock-frequency='${dt_mhz:-none}' MHz, expected='${EXPECTED_MHZ:-unset}' MHz"
ref_mhz="${mhz:-$dt_mhz}"
if [ -z "$ref_mhz" ]; then
    test_result_record SKIP "no counter rate source: arch_timer line not in kernel log (ring buffer wrapped or dmesg unavailable, status ${DMESG_ACCESS_STATUS:-unknown}) and no DT clock-frequency property in $DT_TIMER"
else
    if awk -v m="$ref_mhz" 'BEGIN{exit !(m >= 1 && m <= 1000)}'; then
        test_result_record PASS "counter rate ${ref_mhz} MHz within 1..1000 MHz"
    else
        test_result_record FAIL "counter rate ${ref_mhz} MHz outside 1..1000 MHz"
    fi
    if [ -n "$mhz" ] && [ -n "$dt_mhz" ]; then
        if awk -v a="$mhz" -v b="$dt_mhz" 'BEGIN{d=a-b; if(d<0)d=-d; exit !(d <= b*0.01)}'; then
            test_result_record PASS "dmesg rate ${mhz} MHz matches DT clock-frequency ${dt_mhz} MHz"
        else
            test_result_record FAIL "dmesg rate ${mhz} MHz differs from DT clock-frequency ${dt_mhz} MHz by more than 1%"
        fi
    fi
    if [ -n "$EXPECTED_MHZ" ]; then
        if awk -v a="$ref_mhz" -v b="$EXPECTED_MHZ" 'BEGIN{d=a-b; if(d<0)d=-d; exit !(b > 0 && d <= b*0.01)}'; then
            test_result_record PASS "counter rate ${ref_mhz} MHz matches expected ${EXPECTED_MHZ} MHz"
        else
            test_result_record FAIL "counter rate ${ref_mhz} MHz does not match expected ${EXPECTED_MHZ} MHz"
        fi
    fi
fi

# 4. Interrupt per CPU
timer_counts >"$OUT_DIR/intr_before.txt"
log_info "arch timer interrupt counts (cpu count):"
cat "$OUT_DIR/intr_before.txt"
if [ ! -s "$OUT_DIR/intr_before.txt" ]; then
    test_result_record FAIL "no arch timer line in $PROC_INTR; PPI not registered"
else
    test_result_record PASS "arch timer interrupt present in $PROC_INTR for $(wc -l <"$OUT_DIR/intr_before.txt") CPU column(s)"
    # 5. pinned sleep: clockevent fires on each CPU and elapsed time is accurate
    if command -v taskset >/dev/null 2>&1; then
        for c in $cpus; do
            timer_counts >"$OUT_DIR/b_$c.txt"
            t0="$(uptime_cs)"
            if ! taskset -c "$c" sleep "$SLEEP_SECONDS"; then
                test_result_record SKIP "cpu$c: taskset sleep failed (cpu may have gone offline)"
                continue
            fi
            t1="$(uptime_cs)"
            timer_counts >"$OUT_DIR/a_$c.txt"
            b="$(count_for "$OUT_DIR/b_$c.txt" "cpu$c")"
            a="$(count_for "$OUT_DIR/a_$c.txt" "cpu$c")"
            el=$((t1 - t0))
            want=$((SLEEP_SECONDS * 100))
            log_info "cpu$c: irq before=${b:-?} after=${a:-?} elapsed=${el}cs want=${want}cs..$((want + SLEEP_TOLERANCE_CS))cs"
            if [ -z "$b" ] || [ -z "$a" ]; then
                test_result_record FAIL "cpu$c: no arch timer counter column in $PROC_INTR"
            elif [ "$a" -le "$b" ]; then
                test_result_record FAIL "cpu$c: arch timer irq count did not advance during ${SLEEP_SECONDS}s pinned sleep ($b -> $a)"
            elif [ "$el" -lt $((want - 2)) ] || [ "$el" -gt $((want + SLEEP_TOLERANCE_CS)) ]; then
                test_result_record FAIL "cpu$c: ${SLEEP_SECONDS}s sleep measured ${el}cs, allowed $((want - 2))..$((want + SLEEP_TOLERANCE_CS))cs"
            else
                test_result_record PASS "cpu$c: timer irq advanced $b -> $a, sleep ${el}cs within bounds"
            fi
        done
    else
        test_result_record SKIP "taskset not available; per-CPU timer interrupt and sleep accuracy not checked"
    fi
fi

# 6. monotonic clock (nanosecond resolution, CLOCK_MONOTONIC_RAW, backed by the arch counter)
if command -v python3 >/dev/null 2>&1; then
    mono_out="$(python3 - <<'PYEOF'
import time
n = 200000
prev = time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW)
first = prev
bad = None
steps = 0
for i in range(1, n):
    cur = time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW)
    if cur < prev:
        bad = "sample %d: %d < %d" % (i, cur, prev)
        break
    if cur > prev:
        steps += 1
    prev = cur
print("%s|%d|%d|%d" % (bad or "", steps, prev - first, i + 1))
PYEOF
)"
    mono_bad="${mono_out%%|*}"
    mono_rest="${mono_out#*|}"
    log_info "monotonic raw: distinct_steps|span_ns|samples=$mono_rest"
    mono_steps="${mono_rest%%|*}"
    if [ -n "$mono_bad" ]; then
        test_result_record FAIL "CLOCK_MONOTONIC_RAW went backwards: $mono_bad"
    elif [ -z "$mono_out" ] || [ "${mono_steps:-0}" -lt 100 ] 2>/dev/null; then
        test_result_record FAIL "CLOCK_MONOTONIC_RAW did not advance across 200000 reads (${mono_out:-no output})"
    else
        test_result_record PASS "CLOCK_MONOTONIC_RAW monotonic over 200000 ns-resolution samples ($mono_rest)"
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
