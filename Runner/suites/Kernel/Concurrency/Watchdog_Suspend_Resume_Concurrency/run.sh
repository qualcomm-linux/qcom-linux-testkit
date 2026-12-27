#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Keep an armed watchdog fed from userspace across rtcwake suspend cycles
# longer than its timeout: no bark or bite while suspended, and after each
# resume the watchdog is active, its timeleft sane and the feeder keeps it
# alive. Destructive: a watchdog left running in suspend resets the board.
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
. "$TOOLS/lib_system.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_suspend.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_watchdog.sh"

TESTNAME="Watchdog_Suspend_Resume_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
# shellcheck disable=SC2034 # Run by test_result_finalize.
TEST_RESULT_CLEANUP=watchdog_session_cleanup
trap 'watchdog_session_cleanup' EXIT
trap 'watchdog_session_cleanup; test_result_finish FAIL "Watchdog suspend test interrupted, magic close sent and governor restored"' HUP INT TERM PIPE

CYCLES=3
TIMEOUT=30
PRETIMEOUT=10
SUSPEND_SECONDS=""
MODE=mem
FEED_MS=1000
RELEASE_SYSTEMD=1

# usage
# Print supported options.
usage() {
    cat <<EOF2
Usage: $0 [--cycles N] [--timeout S] [--pretimeout S] [--suspend-seconds S] [--mode mem|freeze] [--feed-ms MS] [--release-systemd 0|1] [--help]

  --cycles           Suspend/resume cycles, 1 to 10 (default $CYCLES).
  --timeout          Watchdog timeout, 4 to 60, capped to max_timeout (default $TIMEOUT).
  --pretimeout       Pretimeout, 2 to 30, capped to timeout/2 (default $PRETIMEOUT).
  --suspend-seconds  rtcwake sleep length, longer than the timeout
                     (default timeout + 10).
  --mode             rtcwake mode (default $MODE; mem follows /sys/power/mem_sleep).
  --feed-ms          Keepalive period of the userspace feeder, 200 to 2000 (default $FEED_MS).
  --release-systemd  1 hands a watchdog that PID 1 systemd holds for
                     RuntimeWatchdogSec over to the test and restores it
                     afterwards (default $RELEASE_SYSTEMD).

Destructive: run on a board reserved for it, in a fresh boot. Selects the noop
pretimeout governor, arms the watchdog with a feeder thread in
Runner/utils/watchdog_ioctl_client.py and suspends with rtcwake -m MODE -s S
--cycles times. Each cycle must suspend (CLOCK_BOOTTIME advances past
CLOCK_MONOTONIC_RAW, the suspend_stats success counter rises when the kernel
has it) in the variant MODE selects (mem: the one /sys/power/mem_sleep
selects; freeze: s2idle; checked against the kernel's "PM: suspend entry"
line when it logs one) for longer than the timeout without a reset, and
after resume the state must be active, the
feeder pinging again within two periods, timeleft within timeout - 3 ..
timeout and no pretimeout event logged across the cycle. SKIP where the
kernel offers no suspend state or no RTC wake alarm. Needs root and python3.
EOF2
}

# parse_args <arguments...>
# Reject unsupported arguments with a published FAIL result.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --cycles|--timeout|--pretimeout|--suspend-seconds|--mode|--feed-ms|--release-systemd)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                case "$1" in
                    --cycles) CYCLES="$2" ;;
                    --timeout) TIMEOUT="$2" ;;
                    --pretimeout) PRETIMEOUT="$2" ;;
                    --suspend-seconds) SUSPEND_SECONDS="$2" ;;
                    --mode) MODE="$2" ;;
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
is_decimal_in_range "$CYCLES" 1 10 || test_result_finish FAIL "--cycles '$CYCLES' must be an integer from 1 to 10"
is_decimal_in_range "$TIMEOUT" 4 60 || test_result_finish FAIL "--timeout '$TIMEOUT' must be an integer from 4 to 60"
is_decimal_in_range "$PRETIMEOUT" 2 30 || test_result_finish FAIL "--pretimeout '$PRETIMEOUT' must be an integer from 2 to 30"
is_decimal_in_range "$FEED_MS" 200 2000 || test_result_finish FAIL "--feed-ms '$FEED_MS' must be an integer from 200 to 2000"
[ -n "$SUSPEND_SECONDS" ] || SUSPEND_SECONDS=$((TIMEOUT + 10))
is_decimal_in_range "$SUSPEND_SECONDS" 5 300 || test_result_finish FAIL "--suspend-seconds '$SUSPEND_SECONDS' must be an integer from 5 to 300"
case "$MODE" in
    mem|freeze) ;;
    *) test_result_finish FAIL "--mode '$MODE' must be mem or freeze" ;;
esac
case "$RELEASE_SYSTEMD" in
    0|1) ;;
    *) test_result_finish FAIL "--release-systemd '$RELEASE_SYSTEMD' must be 0 or 1" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat mkdir mkfifo awk sed grep dmesg rtcwake python3; then
    test_result_finish SKIP "Image utilities cat/mkdir/mkfifo/awk/sed/grep/dmesg/rtcwake/python3 are unavailable; qcom-multimedia-image ships python3 (python3-dbus) and rtcwake (util-linux) through packagegroup-qcom-test-pkgs"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
ensure_reasonable_clock || log_warn "The wall clock is not set; all durations here are monotonic"
wait_for_time_sync 20 || log_info "Clock not synchronized within 20 s; durations here are monotonic"

dirs=$(watchdog_sysfs_dirs)
[ -n "$dirs" ] || watchdog_finish_unregistered "$OUT_DIR"
uid=$(id -u 2>/dev/null || printf 'unknown')
[ "$uid" = 0 ] || test_result_finish SKIP "rtcwake suspend and /dev/watchdogN need root (uid=$uid)"
states=$(suspend_ram_states_offered)
states_rc=$?
mem_sleep=$(read_first_line /sys/power/mem_sleep 2>/dev/null) || mem_sleep=""
cfg_suspend=$(kernel_config_state CONFIG_SUSPEND 2>/dev/null || printf 'unknown')
log_info "Suspend: /sys/power/state='$states' (suspend_ram_states_offered rc=$states_rc) mem_sleep='$mem_sleep' mode=$MODE CONFIG_SUSPEND=$cfg_suspend"
[ "$states_rc" -ne 1 ] ||
    test_result_finish SKIP "/sys/power/state is missing or unreadable (CONFIG_SUSPEND=$cfg_suspend), so the watchdog cannot be suspended"
case " $states " in
    *" $MODE "*) ;;
    *) test_result_finish SKIP "The kernel offers no '$MODE' sleep state (/sys/power/state='$states', CONFIG_SUSPEND=$cfg_suspend), so the watchdog cannot be suspended" ;;
esac
# The suspend-to-RAM variant each cycle must enter: freeze is always s2idle,
# mem is the one /sys/power/mem_sleep selects (default when the kernel has
# no mem_sleep file).
if [ "$MODE" = freeze ]; then
    variant=s2idle
else
    variant=$(suspend_selected_mem_sleep) || variant=default
fi
suspend_mode_is_valid "$variant" ||
    test_result_finish FAIL "/sys/power/mem_sleep ('$mem_sleep') selects '$variant', which is not a suspend-to-RAM variant (s2idle, shallow or deep)"
log_info "Suspend variant expected for -m $MODE: $variant"
rtc_capture_inventory "$OUT_DIR/rtc-inventory.tsv"
# The wake alarm needs an RTC with a wakealarm attribute: the hctosys or
# sole usable RTC when it has one, else the first RTC that has one.
rtc_name=""
if rtc_select_device auto && [ -e "/sys/class/rtc/${SELECTED_RTC##*/}/wakealarm" ]; then
    rtc_name=${SELECTED_RTC##*/}
else
    for r in /sys/class/rtc/rtc*; do
        [ -e "$r/wakealarm" ] || continue
        rtc_name=${r##*/}
        SELECTED_RTC=/dev/$rtc_name
        SELECTED_RTC_SOURCE="first RTC with a wakealarm"
        break
    done
fi
if [ -z "$rtc_name" ]; then
    test_result_finish SKIP "No RTC offers a wake alarm (no /sys/class/rtc/rtcN/wakealarm, see the [RTC-DEVICE] lines), rtcwake cannot wake the board"
fi
boot_id=$(kernel_attribute_value /proc/sys/kernel/random/boot_id 2>/dev/null) || boot_id=unknown
log_info "Selection: watchdogs=$(printf '%s\n' "$dirs" | wc -l) cycles=$CYCLES timeout=$TIMEOUT pretimeout=$PRETIMEOUT suspend=${SUSPEND_SECONDS}s rtc=$SELECTED_RTC ($SELECTED_RTC_SOURCE) feed=${FEED_MS}ms release_systemd=$RELEASE_SYSTEMD boot_id=$boot_id kernel=$(uname -r)"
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
    T=$WATCHDOG_BARK_TIMEOUT
    if [ "$SUSPEND_SECONDS" -le "$T" ]; then
        test_result_record FAIL "$name: --suspend-seconds $SUSPEND_SECONDS is not longer than the timeout $T, a suspend would not show that the watchdog stops"
        watchdog_bark_session_close "$d" || true
        watchdog_session_cleanup || true
        continue
    fi
    exercised=$((exercised + 1))
    bad=0
    watchdog_session_cmd feed "$FEED_MS"
    longest=0
    cycle=1
    while [ "$cycle" -le "$CYCLES" ]; do
        [ "$WATCHDOG_BARK_CAPABLE" -eq 0 ] || watchdog_session_cmd mark || true
        watchdog_session_cmd clocks
        raw0=$(watchdog_session_field raw_ms)
        boot0=$(watchdog_session_field boottime_ms)
        ok0=$(suspend_read_counter success) || ok0=unavailable
        dmesg >"$wdir/dmesg-$cycle-before.log" 2>/dev/null || true
        boundary=$(suspend_log_boundary "$wdir/dmesg-$cycle-before.log") || boundary=""
        log_info "$name: cycle $cycle: rtcwake -d $rtc_name -m $MODE -s $SUSPEND_SECONDS"
        rtcwake -d "$rtc_name" -m "$MODE" -s "$SUSPEND_SECONDS" >"$wdir/rtcwake-$cycle.log" 2>&1
        rc=$?
        sleep 2
        watchdog_session_cmd clocks
        raw1=$(watchdog_session_field raw_ms)
        boot1=$(watchdog_session_field boottime_ms)
        ok1=$(suspend_read_counter success) || ok1=unavailable
        slept=$(((boot1 - boot0) - (raw1 - raw0)))
        entered=""
        if [ -n "$boundary" ]; then
            dmesg >"$wdir/dmesg-$cycle-after.log" 2>/dev/null || true
            suspend_log_slice "$wdir/dmesg-$cycle-after.log" "$boundary" "$wdir/kernel-$cycle.log" || true
            entered=$(suspend_entry_mode "$wdir/kernel-$cycle.log") || entered=""
            # Faults of other drivers in this cycle (an SMMU fault or a USB
            # resume error can explain an early wake) are printed, not judged:
            # the closing kernel log check covers the watchdog paths only.
            # LAVA protocol lines (lava-signal: kmsg) are left out, so LAVA
            # does not parse them twice.
            other=$(grep -i -E 'fault|error|fail|timed? ?out|BUG:|WARNING:|Call trace' "$wdir/kernel-$cycle.log" 2>/dev/null |
                grep -v -i -E "$WATCHDOG_KERNEL_LOG_REGEX" | grep -v -F '<LAVA_' | tail -n 8 | tr '\n' '|')
            [ -z "$other" ] || log_info "$name: cycle $cycle: kernel errors outside the watchdog paths (information, not counted by this test): $other"
        fi
        log_info "$name: cycle $cycle: rtcwake rc=$rc $(tr '\n' ' ' <"$wdir/rtcwake-$cycle.log"); suspended ${slept} ms (CLOCK_BOOTTIME - CLOCK_MONOTONIC_RAW), suspend_stats/success $ok0 -> $ok1"
        suspend_wakeup_evidence_log "$name: cycle $cycle"
        if [ "$rc" -ne 0 ] || [ "$slept" -lt 1000 ]; then
            test_result_record FAIL "$name: cycle $cycle: the board did not stay suspended for the ${SUSPEND_SECONDS}s alarm (pm_wakeup_irq and the PM kernel lines are logged above): rtcwake rc=$rc ($(tail -n 2 "$wdir/rtcwake-$cycle.log" | tr '\n' ' ')), suspended ${slept} ms, suspend_stats/success $ok0 -> $ok1, last failure $(read_first_line /sys/power/suspend_stats/last_failed_dev 2>/dev/null || printf 'n/a')"
            bad=1
            break
        fi
        if [ "$ok0" = unavailable ] || [ "$ok1" = unavailable ]; then
            log_info "$name: cycle $cycle: the suspend_stats success counter is unavailable ($ok0 -> $ok1: no /sys/power/suspend_stats/success or debugfs suspend_stats line), its rise is not checked"
        elif [ "$ok1" -le "$ok0" ]; then
            test_result_record FAIL "$name: cycle $cycle: suspend_stats/success did not rise ($ok0 -> $ok1) although the board was suspended ${slept} ms"
            bad=1
            break
        fi
        if [ -z "$entered" ]; then
            log_info "$name: cycle $cycle: the kernel logged no 'PM: suspend entry (<variant>)' line after the cycle (kernel older than v4.15, no printk timestamps or the record was dropped), so the variant ($variant expected) is not checked"
        elif conflict=$(suspend_state_mode_conflict "$MODE" "$entered"); then
            test_result_record FAIL "$name: cycle $cycle: $conflict: the kernel logged 'PM: suspend entry ($entered)' for rtcwake -m $MODE"
            bad=1
            break
        elif [ "$variant" != default ] && [ "$entered" != "$variant" ]; then
            test_result_record FAIL "$name: cycle $cycle: /sys/power/mem_sleep selects $variant ('$mem_sleep'), but the kernel logged 'PM: suspend entry ($entered)'"
            bad=1
            break
        else
            log_info "$name: cycle $cycle: kernel logged 'PM: suspend entry ($entered)', expected $variant"
        fi
        [ "$slept" -le "$longest" ] || longest=$slept
        state=$(kernel_attribute_value "$d/state")
        watchdog_session_cmd feedstat
        since=$(watchdog_session_field since_last_ms) || since=""
        watchdog_session_cmd get timeleft
        tl=$(watchdog_session_field timeleft) || tl=""
        barks=0
        if [ "$WATCHDOG_BARK_CAPABLE" -eq 1 ]; then
            watchdog_session_cmd barkcount
            barks=$(watchdog_session_field barks) || barks=""
        fi
        if [ "$state" != active ] || ! is_unsigned_number "$since" || [ "$since" -gt $((FEED_MS * 2 + 500)) ] ||
           ! is_unsigned_number "$tl" || [ "$tl" -lt $((T - 3)) ] || [ "$tl" -gt "$T" ] || [ "$barks" != 0 ]; then
            test_result_record FAIL "$name: cycle $cycle after resume (suspended ${slept} ms): state=$state (expected active), last keepalive ${since} ms ago (period $FEED_MS ms), timeleft=$tl (expected $((T - 3))..$T), pretimeout events=$barks (expected 0)"
            watchdog_bark_dmesg 3
            bad=1
            break
        fi
        log_info "$name: cycle $cycle resumed: state=$state, last keepalive ${since} ms ago, timeleft=$tl, barks=$barks"
        cycle=$((cycle + 1))
    done
    if [ "$bad" -eq 0 ]; then
        if [ "$longest" -le $((T * 1000)) ]; then
            test_result_record FAIL "$name: the longest suspend lasted $longest ms, not longer than the timeout $T s; rtcwake -s $SUSPEND_SECONDS woke early, so the suspend does not show that the watchdog stops"
            bad=1
        else
            test_result_record PASS "$name: $CYCLES rtcwake -m $MODE cycles (longest suspend $longest ms, timeout $T s) without a bite or a bark; after each resume state active, the feeder pinging and timeleft within $((T - 3))..$T"
        fi
    fi
    released=${WATCHDOG_SYSTEMD_RELEASED:-0}
    if ! watchdog_bark_session_close "$d"; then
        test_result_record FAIL "$name: $WATCHDOG_BARK_REASON"
    fi
    watchdog_governor_restore || true
    [ "$released" -ne 1 ] || watchdog_systemd_restore || true
done

boot_id2=$(kernel_attribute_value /proc/sys/kernel/random/boot_id 2>/dev/null) || boot_id2=unknown
if [ "$boot_id2" != "$boot_id" ]; then
    test_result_record FAIL "boot_id changed from $boot_id to $boot_id2 during the test, the board was reset"
fi
kernel_log_record_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$WATCHDOG_KERNEL_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log" "the watchdog suspend test (watchdog paths only; other drivers' errors are printed per cycle)" \
    'watchdog did not stop|Failed to stop watchdog' || true
if [ "$exercised" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No watchdog could be armed for the suspend test: ${TEST_RESULT_FIRST_SKIP:-see the log}"
fi
test_result_finish
