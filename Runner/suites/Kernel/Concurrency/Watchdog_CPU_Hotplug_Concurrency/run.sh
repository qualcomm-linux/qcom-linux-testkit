#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Keep an armed watchdog fed from userspace while every hot-pluggable
# non-boot CPU, including the CPU the bark interrupt is routed to, goes
# offline and online repeatedly: no bark, no reset, timeleft stays within
# the keepalive period, and the bark interrupt is still delivered at the end
# (one bark under the noop governor). Destructive: a lost keepalive or a
# lost bark interrupt resets the board.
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
. "$TOOLS/lib_watchdog.sh"

TESTNAME="Watchdog_CPU_Hotplug_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
IRQ_AFFINITY_SAVED=""

# hotplug_cleanup
# Cleanup and EXIT trap: CPUs back online, the bark IRQ affinity back, then
# the magic close, governor and systemd hand-back (watchdog_session_cleanup).
hotplug_cleanup() {
    hc_rc=0
    cpu_hotplug_cleanup_registered || {
        test_result_record FAIL "SAFETY: CPUs offlined by the test could not all be brought back online"
        hc_rc=1
    }
    if [ -n "$IRQ_AFFINITY_SAVED" ]; then
        (printf '%s\n' "$IRQ_AFFINITY_SAVED" >"/proc/irq/$BARK_IRQ/smp_affinity_list") 2>/dev/null ||
            log_warn "IRQ $BARK_IRQ smp_affinity_list not restored to $IRQ_AFFINITY_SAVED"
        IRQ_AFFINITY_SAVED=""
    fi
    watchdog_session_cleanup || hc_rc=1
    return "$hc_rc"
}
# shellcheck disable=SC2034 # Run by test_result_finalize.
TEST_RESULT_CLEANUP=hotplug_cleanup
trap 'hotplug_cleanup' EXIT
trap 'hotplug_cleanup; test_result_finish FAIL "Watchdog CPU hotplug test interrupted, CPUs restored and magic close sent"' HUP INT TERM PIPE

CYCLES=3
TIMEOUT=20
PRETIMEOUT=10
FEED_MS=1000
RELEASE_SYSTEMD=1

# usage
# Print supported options.
usage() {
    cat <<EOF2
Usage: $0 [--cycles N] [--timeout S] [--pretimeout S] [--feed-ms MS] [--release-systemd 0|1] [--help]

  --cycles           Offline/online passes over the CPUs, 1 to 20 (default $CYCLES).
  --timeout          Watchdog timeout, 4 to 120, capped to max_timeout (default $TIMEOUT).
  --pretimeout       Pretimeout, 2 to 60, capped to timeout/2 (default $PRETIMEOUT).
  --feed-ms          Keepalive period of the userspace feeder, 200 to 2000 (default $FEED_MS).
  --release-systemd  1 hands a watchdog that PID 1 systemd holds for
                     RuntimeWatchdogSec over to the test and restores it
                     afterwards (default $RELEASE_SYSTEMD).

Destructive: run on a board reserved for it, in a fresh boot. Selects the noop
pretimeout governor, arms the watchdog with a feeder thread in
Runner/utils/watchdog_ioctl_client.py and routes the wdt_bark interrupt to the
highest hot-pluggable CPU. Then, --cycles times, takes each hot-pluggable CPU
except the boot CPU0 offline and back online with cpu_hotplug_cycle_once
(online mask, pinned task, CPUFreq policy and MIDR checks), and after each CPU
requires no pretimeout event, a keepalive within the last two feeder periods
and timeleft within timeout - 2 .. timeout. The bark IRQ affinity is logged
before and after its CPU goes offline. At the end the feeder stops and one bark
must be logged about timeout - pretimeout after the last keepalive, with the
wdt_bark count rising. A watchdog without a pretimeout (Gunyah) runs the same
loop without the bark checks. CPUs, IRQ affinity, timeout, pretimeout and
governor are restored. Needs root and python3.
EOF2
}

# parse_args <arguments...>
# Reject unsupported arguments with a published FAIL result.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --cycles|--timeout|--pretimeout|--feed-ms|--release-systemd)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                case "$1" in
                    --cycles) CYCLES="$2" ;;
                    --timeout) TIMEOUT="$2" ;;
                    --pretimeout) PRETIMEOUT="$2" ;;
                    --feed-ms) FEED_MS="$2" ;;
                    --release-systemd) RELEASE_SYSTEMD="$2" ;;
                esac
                shift 2
                ;;
            --help|-h)
                usage
                exit 0
                ;;
            *)
                test_result_finish FAIL "Unsupported option: $1"
                ;;
        esac
    done
}
parse_args "$@"
is_decimal_in_range "$CYCLES" 1 20 || test_result_finish FAIL "--cycles '$CYCLES' must be an integer from 1 to 20"
is_decimal_in_range "$TIMEOUT" 4 120 || test_result_finish FAIL "--timeout '$TIMEOUT' must be an integer from 4 to 120"
is_decimal_in_range "$PRETIMEOUT" 2 60 || test_result_finish FAIL "--pretimeout '$PRETIMEOUT' must be an integer from 2 to 60"
is_decimal_in_range "$FEED_MS" 200 2000 || test_result_finish FAIL "--feed-ms '$FEED_MS' must be an integer from 200 to 2000"
case "$RELEASE_SYSTEMD" in
    0|1) ;;
    *) test_result_finish FAIL "--release-systemd '$RELEASE_SYSTEMD' must be 0 or 1" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat mkdir mkfifo awk sed grep dmesg taskset python3; then
    test_result_finish SKIP "Image utilities cat/mkdir/mkfifo/awk/sed/grep/dmesg/taskset/python3 are unavailable; python3 ships in qcom-multimedia-image through packagegroup-qcom-test-pkgs (python3-dbus), taskset through util-linux"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
ensure_reasonable_clock || log_warn "The wall clock is not set; all durations here are monotonic"
wait_for_time_sync 20 || log_info "Clock not synchronized within 20 s; durations here are monotonic"

dirs=$(watchdog_sysfs_dirs)
[ -n "$dirs" ] || watchdog_finish_unregistered "$OUT_DIR"
uid=$(id -u 2>/dev/null || printf 'unknown')
[ "$uid" = 0 ] || test_result_finish SKIP "CPU hotplug and /dev/watchdogN need root (uid=$uid)"
cpu_hotplug_reset_registry
online0=$(read_first_line /sys/devices/system/cpu/online)
# shellcheck disable=SC2046 # One CPU number per word.
cycle_cpus=$(cpu_hotplug_without_boot_cpu $(cpu_hotplug_capable_cpus | tr '\n' ' ')) || true
boot_id=$(kernel_attribute_value /proc/sys/kernel/random/boot_id 2>/dev/null) || boot_id=unknown
log_info "Selection: watchdogs=$(printf '%s\n' "$dirs" | wc -l) cycles=$CYCLES timeout=$TIMEOUT pretimeout=$PRETIMEOUT feed=${FEED_MS}ms online=$online0 hotplug_cpus=${cycle_cpus:-none} release_systemd=$RELEASE_SYSTEMD boot_id=$boot_id kernel=$(uname -r)"
if [ -z "$cycle_cpus" ]; then
    test_result_finish SKIP "No hot-pluggable CPU other than the boot CPU0: no cpuN/online control is writable (online=$online0, CONFIG_HOTPLUG_CPU=$(kernel_config_state CONFIG_HOTPLUG_CPU 2>/dev/null || printf 'unknown'))"
fi
scan_dmesg_errors "$OUT_DIR/kernel-before" "$WATCHDOG_KERNEL_LOG_REGEX" "" "$WATCHDOG_KERNEL_LOG_REGEX" >/dev/null 2>&1 || true

exercised=0
for d in $dirs; do
    name="${d##*/}"
    wdir="$OUT_DIR/$name"
    mkdir -p "$wdir"
    watchdog_bark_session_open "$d" "$wdir" "$RELEASE_SYSTEMD" "$TIMEOUT" "$PRETIMEOUT" 0
    case $? in
        0) ;;
        2)
            test_result_record SKIP "$WATCHDOG_BARK_REASON"
            watchdog_session_cleanup || true
            continue
            ;;
        *)
            test_result_record FAIL "$WATCHDOG_BARK_REASON"
            watchdog_session_cleanup || true
            continue
            ;;
    esac
    exercised=$((exercised + 1))
    bad=0
    T=$WATCHDOG_BARK_TIMEOUT
    BARK_IRQ=""
    irq0=""
    if [ "$WATCHDOG_BARK_CAPABLE" -eq 1 ] && BARK_IRQ=$(watchdog_bark_irq); then
        irq0=$(watchdog_irq_total "$BARK_IRQ")
        aff=$(read_first_line "/proc/irq/$BARK_IRQ/smp_affinity_list")
        target=""
        for c in $cycle_cpus; do target=$c; done
        if (printf '%s\n' "$target" >"/proc/irq/$BARK_IRQ/smp_affinity_list") 2>"$wdir/affinity.err"; then
            IRQ_AFFINITY_SAVED=$aff
        else
            log_warn "$name: routing wdt_bark IRQ $BARK_IRQ to CPU$target refused ($(cat "$wdir/affinity.err")), it stays on $(read_first_line "/proc/irq/$BARK_IRQ/effective_affinity_list")"
        fi
        log_info "$name: wdt_bark IRQ $BARK_IRQ count=$irq0 smp_affinity_list $aff -> $(read_first_line "/proc/irq/$BARK_IRQ/smp_affinity_list") effective=$(read_first_line "/proc/irq/$BARK_IRQ/effective_affinity_list")"
    elif [ "$WATCHDOG_BARK_CAPABLE" -eq 1 ]; then
        log_warn "$name: no wdt_bark action in /proc/interrupts, the bark IRQ affinity is not followed"
    fi
    watchdog_session_cmd feed "$FEED_MS"
    if [ "$WATCHDOG_BARK_CAPABLE" -eq 1 ]; then
        watchdog_session_cmd mark || {
            test_result_record FAIL "$name: no kernel log window for the bark checks: $WATCHDOG_SESSION_REPLY"
            bad=1
        }
    fi
    cycled=0
    c_bad=0
    cycle=1
    while [ "$cycle" -le "$CYCLES" ] && [ "$c_bad" -eq 0 ]; do
        for c in $cycle_cpus; do
            cpu_hotplug_record_offlined_cpu "$c"
            # Taking the IRQ's only CPU offline breaks its affinity to the
            # online mask, so route it back before each offline of that CPU.
            if [ -n "$IRQ_AFFINITY_SAVED" ] && [ "$c" = "$target" ]; then
                (printf '%s\n' "$target" >"/proc/irq/$BARK_IRQ/smp_affinity_list") 2>/dev/null ||
                    log_warn "$name: wdt_bark IRQ $BARK_IRQ could not be routed to CPU$target again"
            fi
            eff0=""
            [ -z "$BARK_IRQ" ] || eff0=$(read_first_line "/proc/irq/$BARK_IRQ/effective_affinity_list")
            if ! why=$(cpu_hotplug_cycle_once "$c" "$wdir"); then
                test_result_record FAIL "$name: cycle $cycle CPU$c offline/online failed while the watchdog was armed: $why"
                cpu_hotplug_log_dmesg_tail "$c" "cycle$cycle" "$wdir"
                c_bad=1
                break
            fi
            cycled=$((cycled + 1))
            watchdog_session_cmd feedstat
            since=$(watchdog_session_field since_last_ms) || since=""
            watchdog_session_cmd get timeleft
            tl=$(watchdog_session_field timeleft) || tl=""
            barks=0
            if [ "$WATCHDOG_BARK_CAPABLE" -eq 1 ]; then
                watchdog_session_cmd barkcount
                barks=$(watchdog_session_field barks) || barks=""
            fi
            eff1=""
            [ -z "$BARK_IRQ" ] || eff1=$(read_first_line "/proc/irq/$BARK_IRQ/effective_affinity_list")
            log_info "$name: cycle $cycle CPU$c off/on: last keepalive ${since} ms ago, timeleft=$tl, barks=$barks, bark IRQ effective affinity $eff0 -> $eff1"
            if ! is_unsigned_number "$since" || [ "$since" -gt $((FEED_MS * 2 + 500)) ] ||
               ! is_unsigned_number "$tl" || [ "$tl" -lt $((T - 2 - FEED_MS / 1000)) ] || [ "$tl" -gt "$T" ] ||
               [ "$barks" != 0 ]; then
                test_result_record FAIL "$name: cycle $cycle CPU$c: watchdog not kept fed across the hotplug: last keepalive ${since} ms ago (period $FEED_MS ms), timeleft=$tl of $T, pretimeout events=$barks"
                c_bad=1
                break
            fi
        done
        cycle=$((cycle + 1))
    done
    [ "$c_bad" -eq 1 ] && bad=1
    online1=$(read_first_line /sys/devices/system/cpu/online)
    [ "$c_bad" -eq 1 ] ||
        test_result_record PASS "$name: $cycled offline/online transitions of CPUs $cycle_cpus over $CYCLES cycles with the watchdog armed and fed: no bark, keepalives within $((FEED_MS * 2 + 500)) ms, timeleft within $((T - 2 - FEED_MS / 1000))..$T, online mask $online0 -> $online1"

    # The bark interrupt is still delivered after its CPU went away and came back.
    if [ "$WATCHDOG_BARK_CAPABLE" -eq 1 ]; then
        watchdog_session_cmd barkwait "$WATCHDOG_BARK_WAIT_MS" "$FEED_MS"
        found=$(watchdog_session_field found) || found=""
        lat=$(watchdog_session_field latency_ms) || lat=""
        irq1=""
        [ -z "$BARK_IRQ" ] || irq1=$(watchdog_irq_total "$BARK_IRQ")
        watchdog_bark_dmesg 2
        if [ "$found" != 1 ]; then
            test_result_record FAIL "$name: after the hotplug cycles no bark within $WATCHDOG_BARK_WAIT_MS ms of the keepalive (expected after $WATCHDOG_BARK_MS ms), wdt_bark IRQ ${BARK_IRQ:-n/a} count ${irq0:-n/a} -> ${irq1:-n/a}, effective affinity $(read_first_line "/proc/irq/$BARK_IRQ/effective_affinity_list" 2>/dev/null)"
            bad=1
        elif [ -n "$BARK_IRQ" ] && [ $((irq1 - irq0)) -ne 1 ]; then
            test_result_record FAIL "$name: wdt_bark IRQ $BARK_IRQ count $irq0 -> $irq1 over the test, expected exactly the one final bark"
            bad=1
        else
            test_result_record PASS "$name: after the hotplug cycles the bark interrupt was still delivered: one bark ${lat} ms after the keepalive (expected $WATCHDOG_BARK_MS ms), wdt_bark IRQ ${BARK_IRQ:-n/a} count ${irq0:-n/a} -> ${irq1:-n/a}"
        fi
    else
        log_info "$name: no pretimeout, the final bark delivery check does not apply"
    fi

    released=${WATCHDOG_SYSTEMD_RELEASED:-0}
    if ! watchdog_bark_session_close "$d"; then
        test_result_record FAIL "$name: $WATCHDOG_BARK_REASON"
        bad=1
    fi
    if [ -n "$IRQ_AFFINITY_SAVED" ]; then
        (printf '%s\n' "$IRQ_AFFINITY_SAVED" >"/proc/irq/$BARK_IRQ/smp_affinity_list") 2>/dev/null ||
            log_warn "IRQ $BARK_IRQ smp_affinity_list not restored to $IRQ_AFFINITY_SAVED"
        log_info "$name: wdt_bark IRQ $BARK_IRQ smp_affinity_list back to $(read_first_line "/proc/irq/$BARK_IRQ/smp_affinity_list")"
        IRQ_AFFINITY_SAVED=""
    fi
    watchdog_governor_restore || bad=1
    [ "$released" -ne 1 ] || watchdog_systemd_restore || bad=1
    [ "$bad" -eq 1 ] || test_result_record PASS "$name: timeout, pretimeout, governor and bark IRQ affinity restored, stopped with the magic close (state inactive)"
done

if ! cpu_hotplug_cleanup_registered; then
    test_result_record FAIL "CPUs cycled by the test are not all online again: $(read_first_line /sys/devices/system/cpu/online) (was $online0)"
fi
boot_id2=$(kernel_attribute_value /proc/sys/kernel/random/boot_id 2>/dev/null) || boot_id2=unknown
if [ "$boot_id2" != "$boot_id" ]; then
    test_result_record FAIL "boot_id changed from $boot_id to $boot_id2 during the test, the board was reset"
fi
kernel_log_record_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$WATCHDOG_KERNEL_LOG_REGEX|cpuhp|smp" "$OUT_DIR/kernel-new-errors.log" "the watchdog CPU hotplug test" \
    'watchdog did not stop|Failed to stop watchdog' || true
if [ "$exercised" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No watchdog could be armed for the hotplug test: ${TEST_RESULT_FIRST_SKIP:-see the log}"
fi
test_result_finish
