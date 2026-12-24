#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Arch_Timer_Hotplug_Clockevent: take each non-boot CPU offline and online
# and check that its arch timer clockevent is released while it is offline,
# registered again with the same setup when it returns, and that its timer
# interrupt fires again on it.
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

TESTNAME="Arch_Timer_Hotplug_Clockevent"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=3
TIMEOUT=600
SEL_CPUS=""
CLKEV=/sys/devices/system/clockevents

usage() {
    cat <<EOF2
Usage: $0 [--cpus LIST] [--iterations N] [--timeout S]

  --cpus LIST     Hot-pluggable CPUs to cycle, Linux CPU list (default: every
                  online hot-pluggable CPU except CPU0, the boot CPU)
  --iterations N  Offline/online cycles per CPU, 1 to 100 (default $ITERATIONS)
  --timeout S     Bound for the whole run, 60 to 86400 s (default $TIMEOUT)

Every CPU this run takes offline is brought back online on exit.
EOF2
}

# parse_args <args...>: read the options. Returns 1 on bad input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --cpus|--iterations|--timeout)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --cpus) SEL_CPUS="$2" ;;
                    --iterations) ITERATIONS="$2" ;;
                    *) TIMEOUT="$2" ;;
                esac
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
    is_decimal_in_range "$ITERATIONS" 1 100 && is_decimal_in_range "$TIMEOUT" 60 86400
}

# cleanup: bring every CPU this run offlined back online.
cleanup() {
    if ! cpu_hotplug_cleanup_registered; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}

# tick_fields <timer_list_tick_device line>: the part that must survive hotplug.
tick_fields() {
    printf '%s %s %s\n' "$(system_resource_field "$1" device)" \
        "$(system_resource_field "$1" set_next_event)" "$(system_resource_field "$1" event_handler)"
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
cpu_hotplug_reset_registry
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $* (--iterations 1..100, --timeout 60..86400)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
WRITE_DIR="$OUT_DIR/writes"
mkdir -p "$WRITE_DIR" || test_result_finish FAIL "cannot create $WRITE_DIR"
log_info "Evidence: $OUT_DIR"

case "$(uname -m 2>/dev/null)" in
    aarch64|arm64|armv8*|arm*) : ;;
    *) test_result_finish SKIP "not an ARM target ($(uname -m)); architected timer absent" ;;
esac
command -v taskset >/dev/null 2>&1 ||
    test_result_finish SKIP "taskset is not available; the returning CPU's timer cannot be exercised with pinned sleeps (util-linux)"
[ "$(id -u)" -eq 0 ] || test_result_finish FAIL "CPU hotplug needs root to write /sys/devices/system/cpu/cpuN/online"
[ -d "$CLKEV" ] || test_result_finish FAIL "$CLKEV is missing, the clockevent devices cannot be inspected"
[ -n "$(get_interrupt_line_by_name arch_timer)" ] ||
    test_result_finish FAIL "no arch_timer line in /proc/interrupts; PPI not registered"

BASE_ONLINE=$(read_first_line /sys/devices/system/cpu/online)
kernel_cpu_list_valid "$BASE_ONLINE" ||
    test_result_finish FAIL "/sys/devices/system/cpu/online is unreadable or malformed ('$BASE_ONLINE')"
online_count=$(expand_cpu_list "$BASE_ONLINE" | kernel_count_lines)
[ "$online_count" -ge 2 ] ||
    test_result_finish SKIP "only $online_count CPU is online ($BASE_ONLINE), the last online CPU cannot be taken offline"
CAPABLE=$(cpu_hotplug_capable_cpus | tr '\n' ' ')
if [ -z "$CAPABLE" ]; then
    hp_cfg=$(kernel_config_state CONFIG_HOTPLUG_CPU 2>/dev/null || printf 'unknown\n')
    if [ "$hp_cfg" = y ]; then
        test_result_finish FAIL "CONFIG_HOTPLUG_CPU=y but no online CPU of $BASE_ONLINE has a writable cpuN/online"
    fi
    test_result_finish SKIP "no online CPU has a writable cpuN/online (CONFIG_HOTPLUG_CPU=$hp_cfg), build the kernel with CONFIG_HOTPLUG_CPU=y"
fi
if [ -n "$SEL_CPUS" ]; then
    kernel_cpu_list_valid "$SEL_CPUS" || test_result_finish FAIL "--cpus '$SEL_CPUS' is not a Linux CPU list"
    SELECTED=$(expand_cpu_list "$SEL_CPUS" | tr '\n' ' ')
    for c in $SELECTED; do
        case " $CAPABLE " in
            *" $c "*) ;;
            *) test_result_finish FAIL "--cpus selects CPU$c, which is not an online hot-pluggable CPU (hot-pluggable: $CAPABLE)" ;;
        esac
    done
else
    # CPU0 is the boot CPU; on some SoCs it does not come back online
    # (kernel#1744 on glymur), so it is only cycled when selected.
    SELECTED=""
    for c in $CAPABLE; do
        [ "$c" = 0 ] || SELECTED="$SELECTED $c"
    done
    SELECTED="${SELECTED# }"
    [ -n "$SELECTED" ] ||
        test_result_finish SKIP "only CPU0 is hot-pluggable ($CAPABLE) and the boot CPU is excluded by default; select it with --cpus 0"
fi
log_info "Selection: online=$BASE_ONLINE hot-pluggable=$CAPABLE cycled=$SELECTED iterations=$ITERATIONS timeout=${TIMEOUT}s kernel=$(uname -r)"

# Baseline: every selected CPU ticks on arch_sys_timer.
BASE="$OUT_DIR/baseline.txt"
: >"$BASE"
for c in $SELECTED; do
    dev=$(read_first_line "$CLKEV/clockevent$c/current_device")
    tick=$(timer_list_tick_device "$c" || true)
    printf 'cpu%s clockevent=%s %s\n' "$c" "${dev:-<none>}" "${tick:-timer_list=unavailable}" >>"$BASE"
    [ "$dev" = arch_sys_timer ] ||
        test_result_finish FAIL "cpu$c clockevent is '${dev:-<none>}' before hotplug, expected arch_sys_timer"
    tick_fields "$tick" >"$OUT_DIR/tick-cpu$c.txt"
done
log_file_with_label BASELINE "$BASE"
[ -r /proc/timer_list ] || log_warn "/proc/timer_list is not readable, the tick device setup is not compared across hotplug"

deadline=$(($(get_monotonic_seconds) + TIMEOUT))
# shellcheck disable=SC2034 # Bound consumed by the shared hotplug helpers.
CPU_HOTPLUG_DEADLINE=$deadline
CYCLES="$OUT_DIR/cycles.tsv"
printf 'iteration\tcpu\tresult\tdetail\n' >"$CYCLES"
mark=$(kernel_log_mark 2>/dev/null || printf '0\n')
stop=0
iter=0
while [ "$iter" -lt "$ITERATIONS" ] && [ "$stop" -eq 0 ]; do
    iter=$((iter + 1))
    for c in $SELECTED; do
        if [ "$(get_monotonic_seconds)" -ge "$deadline" ]; then
            test_result_record FAIL "run deadline of ${TIMEOUT}s reached in iteration $iter before CPU$c"
            stop=1
            break
        fi
        if awk -F '\t' -v c="$c" '$2 == c && $3 == "FAIL" { found = 1 } END { exit !found }' "$CYCLES"; then
            continue
        fi
        why=""
        detail=""
        irq0=$(get_interrupt_cpu_count arch_timer "$c" || true)
        cpu_hotplug_record_offlined_cpu "$c"
        cpu_hotplug_try_offline_with_retry "$c" 3 1 "$WRITE_DIR" >"$WRITE_DIR/cpu$c-offline-$iter.log" 2>&1
        off_rc=$?
        if [ "$off_rc" -eq 2 ]; then
            printf '%s\t%s\tSKIP\toffline kept returning EBUSY\n' "$iter" "$c" >>"$CYCLES"
            log_warn "iteration $iter: CPU$c offline kept returning EBUSY, cycle not counted"
            continue
        elif [ "$off_rc" -ne 0 ]; then
            why="offline request failed: $(grep -E 'FAIL|WARN' "$WRITE_DIR/cpu$c-offline-$iter.log" | tail -n 1 | sed 's/^.*\] *//')"
        elif [ "$(cpu_hotplug_read_state "$c")" != 0 ]; then
            why="cpu$c/online reads '$(cpu_hotplug_read_state "$c")' after offline"
        else
            # tick_shutdown() detaches the clockevent of the dead CPU.
            off_dev=$(read_first_line "$CLKEV/clockevent$c/current_device")
            [ -z "$off_dev" ] || why="clockevent$c still reports '$off_dev' while CPU$c is offline, the dying CPU did not release its arch timer"
        fi
        if out=$(cpu_hotplug_write_state "$c" 1 "online-$iter" "$WRITE_DIR" 2>&1); then
            :
        else
            [ -n "$why" ] || why="online request failed: ${out:-no error text}"
        fi
        if [ -z "$why" ] && [ "$(cpu_hotplug_read_state "$c")" != 1 ]; then
            why="cpu$c/online reads '$(cpu_hotplug_read_state "$c")' after online"
        fi
        if [ -z "$why" ]; then
            # arch_timer_starting_cpu() sets up and registers the clockevent
            # and enables the per-CPU PPI again.
            on_dev=$(read_first_line "$CLKEV/clockevent$c/current_device")
            [ "$on_dev" = arch_sys_timer ] ||
                why="clockevent$c is '${on_dev:-<none>}' after online, arch_sys_timer was not registered again"
        fi
        if [ -z "$why" ]; then
            # The CPU keeps ticking until arch_timer_dying_cpu(), so the
            # count before the offline is only a sanity floor. The advance
            # must come after this read, taken once the CPU is back online.
            irq_on=$(get_interrupt_cpu_count arch_timer "$c" || true)
            if ! is_unsigned_number "$irq_on"; then
                why="arch_timer count of CPU$c is unreadable after online ('${irq_on:-}')"
            elif is_unsigned_number "$irq0" && [ "$irq_on" -lt "$irq0" ]; then
                why="arch_timer count of CPU$c went back from $irq0 to $irq_on across hotplug"
            elif irq1=$(interrupt_cpu_count_advance arch_timer "$c" "$irq_on" 5); then
                detail="irq $irq0 -> online $irq_on -> $irq1"
            else
                why="arch_timer interrupt of CPU$c did not fire within 5 s of pinned sleeps after online (count after online $irq_on -> ${irq1:-?}), the PPI was not enabled again"
            fi
        fi
        if [ -z "$why" ] && ! ran=$(cpu_run_pinned_probe "$c"); then
            why="a task pinned to CPU$c ran on CPU${ran:-none} after online"
        fi
        if [ -z "$why" ] && [ -r /proc/timer_list ]; then
            # The tick device switches back to the high resolution handler on
            # its first ticks, so allow it a few pinned sleeps.
            want=$(cat "$OUT_DIR/tick-cpu$c.txt")
            n=0
            now=""
            while [ "$n" -lt 20 ]; do
                now=$(tick_fields "$(timer_list_tick_device "$c" || true)")
                [ "$now" != "$want" ] || break
                taskset -c "$c" sleep 0.1 >/dev/null 2>&1 || sleep 0.1
                n=$((n + 1))
            done
            [ "$now" = "$want" ] ||
                why="the tick device of CPU$c is '$now' after online, before hotplug it was '$want' (device set_next_event event_handler)"
        fi
        if [ -n "$why" ]; then
            printf '%s\t%s\tFAIL\t%s\n' "$iter" "$c" "$why" >>"$CYCLES"
            log_fail "iteration $iter CPU$c: $why"
            log_file_with_label OFFLINE "$WRITE_DIR/cpu$c-offline-$iter.log" 20
            cpu_hotplug_restore_best_effort "$c"
        else
            printf '%s\t%s\tPASS\t%s\n' "$iter" "$c" "$detail" >>"$CYCLES"
            log_info "iteration $iter CPU$c: clockevent released offline, arch_sys_timer back online, $detail"
        fi
    done
done

for c in $SELECTED; do
    f=$(awk -F '\t' -v c="$c" '$2 == c && $3 == "FAIL" { print "iteration " $1 ": " $4; exit }' "$CYCLES")
    ok=$(awk -F '\t' -v c="$c" '$2 == c && $3 == "PASS" { n++ } END { print n + 0 }' "$CYCLES")
    if [ -n "$f" ]; then
        test_result_record FAIL "CPU$c: $f"
    elif [ "$ok" -gt 0 ]; then
        test_result_record PASS "CPU$c: $ok offline/online cycles released the clockevent while offline, registered arch_sys_timer again with the same set_next_event and handler, and its arch_timer PPI fired again"
    else
        test_result_record SKIP "CPU$c: no offline/online cycle could be run (offline kept returning EBUSY)"
    fi
done

if kernel_log_since "$mark" "$OUT_DIR/kernel.log" 2>/dev/null; then
    if cpu_hotplug_scan_kernel_faults "$OUT_DIR/kernel.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-other.log"; then
        log_file_with_label_escaped HOTPLUG-FAULT "$OUT_DIR/kernel-faults.log" 20
        test_result_record FAIL "the kernel logged a hotplug fault: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
    # arch_timer_starting_cpu() warns about a PPI trigger type the firmware
    # got wrong, and notes per-CPU errata workarounds.
    grep 'arch_timer: ' "$OUT_DIR/kernel.log" >"$OUT_DIR/arch-timer.log" 2>/dev/null || true
    log_file_with_label_escaped ARCH-TIMER "$OUT_DIR/arch-timer.log" 20
    if grep -q 'arch_timer: WARNING' "$OUT_DIR/arch-timer.log"; then
        test_result_record FAIL "arch_timer warned while CPUs came online: $(grep 'arch_timer: WARNING' "$OUT_DIR/arch-timer.log" | head -n 1)"
    fi
else
    log_warn "the kernel log is unavailable, hotplug kernel errors are not checked"
fi

if ! cpu_hotplug_cleanup_registered; then
    test_result_record FAIL "not every CPU could be brought back online"
fi
final_online=$(read_first_line /sys/devices/system/cpu/online)
[ "$final_online" = "$BASE_ONLINE" ] ||
    test_result_record FAIL "online CPUs are '$final_online' after the run, expected '$BASE_ONLINE'"
test_result_finish
