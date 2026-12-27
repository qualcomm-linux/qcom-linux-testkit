#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Select and read back every pretimeout governor of each watchdog, then
# with the noop governor stop pinging an armed watchdog until its bark
# ("watchdogN: pretimeout event") is logged at timeout - pretimeout, ping it
# before the bite and stop it with the magic close. Destructive: a governor
# or keepalive failure resets the board.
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

TESTNAME="Watchdog_Pretimeout_Governor_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
# The client stops the watchdog with the magic close on every exit path it
# sees; the cleanup then restores the pretimeout governor and hands a
# watchdog released by --release-systemd back to systemd.
# shellcheck disable=SC2034 # Run by test_result_finalize.
TEST_RESULT_CLEANUP=watchdog_session_cleanup
trap 'watchdog_session_cleanup' EXIT
trap 'watchdog_session_cleanup; test_result_finish FAIL "Watchdog governor test interrupted, magic close sent and governor restored"' HUP INT TERM PIPE

TIMEOUT=20
PRETIMEOUT=10
TOLERANCE_MS=1000
RELEASE_SYSTEMD=1

# usage
# Print supported options.
usage() {
    cat <<EOF2
Usage: $0 [--timeout S] [--pretimeout S] [--tolerance-ms MS] [--release-systemd 0|1] [--help]

  --timeout          Watchdog timeout for the bark test, 4 to 120, capped to
                     max_timeout (default $TIMEOUT).
  --pretimeout       Pretimeout for the bark test, 2 to 60, capped to
                     timeout/2 (default $PRETIMEOUT).
  --tolerance-ms     Allowed difference between the bark delay after the last
                     keepalive and timeout - pretimeout (default $TOLERANCE_MS).
  --release-systemd  1 hands a watchdog that PID 1 systemd holds for
                     RuntimeWatchdogSec over to the test and restores it
                     afterwards (default $RELEASE_SYSTEMD).

Destructive: run on a board reserved for it, in a fresh boot. Writes every
governor of pretimeout_available_governors to pretimeout_governor and reads it
back, checks that an unknown name is refused with EINVAL, selects noop, arms
the watchdog with Runner/utils/watchdog_ioctl_client.py, stops pinging until
the kernel logs "watchdogN: pretimeout event" (about timeout - pretimeout after
the last keepalive, while the bite is still pretimeout seconds away), pings,
feeds it for another bark period without a second bark, restores timeout,
pretimeout and governor and stops it with the magic close. Needs root and
python3. A watchdog without WDIOF_PRETIMEOUT (Gunyah) or with nowayout=1 is
not opened (SKIP).
EOF2
}

# parse_args <arguments...>
# Reject unsupported arguments with a published FAIL result.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --timeout|--pretimeout|--tolerance-ms|--release-systemd)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                case "$1" in
                    --timeout) TIMEOUT="$2" ;;
                    --pretimeout) PRETIMEOUT="$2" ;;
                    --tolerance-ms) TOLERANCE_MS="$2" ;;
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
is_decimal_in_range "$TIMEOUT" 4 120 || test_result_finish FAIL "--timeout '$TIMEOUT' must be an integer from 4 to 120"
is_decimal_in_range "$PRETIMEOUT" 2 60 || test_result_finish FAIL "--pretimeout '$PRETIMEOUT' must be an integer from 2 to 60"
is_decimal_in_range "$TOLERANCE_MS" 1 10000 || test_result_finish FAIL "--tolerance-ms '$TOLERANCE_MS' must be an integer from 1 to 10000"
case "$RELEASE_SYSTEMD" in
    0|1) ;;
    *) test_result_finish FAIL "--release-systemd '$RELEASE_SYSTEMD' must be 0 or 1" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat mkdir mkfifo awk sed grep dmesg python3; then
    test_result_finish SKIP "Image utilities cat/mkdir/mkfifo/awk/sed/grep/dmesg/python3 are unavailable; python3 ships in qcom-multimedia-image through packagegroup-qcom-test-pkgs (python3-dbus)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
ensure_reasonable_clock || log_warn "The wall clock is not set; all durations here are monotonic"
wait_for_time_sync 20 || log_info "Clock not synchronized within 20 s; durations here are monotonic"

dirs=$(watchdog_sysfs_dirs)
[ -n "$dirs" ] || watchdog_finish_unregistered "$OUT_DIR"
uid=$(id -u 2>/dev/null || printf 'unknown')
[ "$uid" = 0 ] || test_result_finish SKIP "Writing pretimeout_governor and opening /dev/watchdogN need root (uid=$uid)"
boot_id=$(kernel_attribute_value /proc/sys/kernel/random/boot_id 2>/dev/null) || boot_id=unknown
log_info "Selection: watchdogs=$(printf '%s\n' "$dirs" | wc -l) timeout=$TIMEOUT pretimeout=$PRETIMEOUT tolerance=${TOLERANCE_MS}ms release_systemd=$RELEASE_SYSTEMD boot_id=$boot_id kernel=$(uname -r)"
log_info "Kernel config: $(for c in CONFIG_WATCHDOG_PRETIMEOUT_GOV CONFIG_WATCHDOG_PRETIMEOUT_GOV_NOOP CONFIG_WATCHDOG_PRETIMEOUT_GOV_PANIC CONFIG_WATCHDOG_PRETIMEOUT_DEFAULT_GOV_PANIC CONFIG_WATCHDOG_PRETIMEOUT_DEFAULT_GOV_NOOP; do printf '%s=%s ' "$c" "$(kernel_config_state "$c" 2>/dev/null || printf 'unknown')"; done)"
scan_dmesg_errors "$OUT_DIR/kernel-before" "$WATCHDOG_KERNEL_LOG_REGEX" "" "$WATCHDOG_KERNEL_LOG_REGEX" >/dev/null 2>&1 || true

exercised=0
for d in $dirs; do
    name="${d##*/}"
    wdir="$OUT_DIR/$name"
    mkdir -p "$wdir"
    watchdog_bark_session_open "$d" "$wdir" "$RELEASE_SYSTEMD" "$TIMEOUT" "$PRETIMEOUT"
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
    P=$WATCHDOG_BARK_PRETIMEOUT

    # --- Every available governor is selectable and reads back ----------
    # The session pings while the governors are switched, so no bark
    # happens under the panic governor.
    watchdog_session_cmd feed 1000
    avail=$(watchdog_available_governors "$d") || avail=""
    log_info "$name: pretimeout_available_governors: ${avail:-unreadable}"
    gov_bad=0
    n_gov=0
    for g in $avail; do
        n_gov=$((n_gov + 1))
        if ! watchdog_governor_set "$d" "$g" "$wdir/governor.err"; then
            test_result_record FAIL "$name: governor '$g' from pretimeout_available_governors: $WATCHDOG_GOVERNOR_REASON"
            gov_bad=1
        fi
    done
    before=$(kernel_attribute_value "$d/pretimeout_governor")
    watchdog_governor_set "$d" testkit-no-such-governor "$wdir/governor.err"
    case $? in
        1)
            case "$(cat "$wdir/governor.err" 2>/dev/null)" in
                *[Ii]nvalid*) ;;
                *)
                    test_result_record FAIL "$name: an unknown governor was refused with '$(cat "$wdir/governor.err" 2>/dev/null)', expected EINVAL (Invalid argument)"
                    gov_bad=1
                    ;;
            esac
            if [ "$WATCHDOG_GOVERNOR_VALUE" != "$before" ]; then
                test_result_record FAIL "$name: the refused unknown governor changed pretimeout_governor from '$before' to '$WATCHDOG_GOVERNOR_VALUE'"
                gov_bad=1
            fi
            ;;
        *)
            test_result_record FAIL "$name: the unknown governor 'testkit-no-such-governor' was accepted, pretimeout_governor reads '$WATCHDOG_GOVERNOR_VALUE'"
            gov_bad=1
            ;;
    esac
    if ! watchdog_governor_set "$d" noop "$wdir/governor.err"; then
        test_result_record FAIL "$name: noop not selected again before the bark, the bark is not let happen: $WATCHDOG_GOVERNOR_REASON"
        watchdog_bark_session_close "$d" || test_result_record FAIL "$name: $WATCHDOG_BARK_REASON"
        watchdog_session_cleanup || true
        continue
    fi
    if [ "$n_gov" -lt 2 ]; then
        log_warn "$name: only '$avail' in pretimeout_available_governors"
    fi
    [ "$gov_bad" -eq 1 ] ||
        test_result_record PASS "$name: each of the $n_gov governors ($avail) was selected and read back, an unknown name was refused with EINVAL and left '$before', noop selected for the bark"

    # --- Bark under the noop governor -----------------------------------
    irq=$(watchdog_bark_irq) || irq=""
    irq0=""
    [ -z "$irq" ] || irq0=$(watchdog_irq_total "$irq")
    log_info "$name: bark IRQ ${irq:-not found (no wdt_bark action in /proc/interrupts)} count=${irq0:-n/a} affinity=$(cat "/proc/irq/$irq/effective_affinity_list" 2>/dev/null || printf 'n/a')"
    watchdog_session_cmd barkwait "$WATCHDOG_BARK_WAIT_MS" 1000
    found=$(watchdog_session_field found) || found=""
    lat=$(watchdog_session_field latency_ms) || lat=""
    waited=$(watchdog_session_field waited_ms) || waited=""
    watchdog_bark_dmesg 3
    irq1=""
    [ -z "$irq" ] || irq1=$(watchdog_irq_total "$irq")
    if [ "$found" != 1 ]; then
        test_result_record FAIL "$name: no 'watchdog${name#watchdog}: pretimeout event' within ${waited:-?} ms of the last keepalive with the noop governor (timeout=$T pretimeout=$P, bark expected after ${WATCHDOG_BARK_MS} ms; bark IRQ $irq count ${irq0:-n/a} -> ${irq1:-n/a}): $WATCHDOG_SESSION_REPLY"
        bad=1
    else
        dev=$(awk -v l="$lat" -v e="$WATCHDOG_BARK_MS" 'BEGIN { d = l - e; printf "%.0f", d }')
        abs=${dev#-}
        if [ "$abs" -gt "$TOLERANCE_MS" ]; then
            test_result_record FAIL "$name: the bark came ${lat} ms after the last keepalive, ${dev} ms from timeout - pretimeout = ${WATCHDOG_BARK_MS} ms (tolerance ${TOLERANCE_MS} ms)"
            bad=1
        elif [ -n "$irq" ] && [ $((irq1 - irq0)) -lt 1 ]; then
            test_result_record FAIL "$name: the bark was logged but the wdt_bark IRQ $irq count did not rise ($irq0 -> $irq1)"
            bad=1
        else
            test_result_record PASS "$name: with the noop governor the bark was logged ${lat} ms after the last keepalive (expected ${WATCHDOG_BARK_MS} ms, deviation ${dev} ms, tolerance ${TOLERANCE_MS} ms), wdt_bark IRQ ${irq:-n/a} count ${irq0:-n/a} -> ${irq1:-n/a}, pinged ${waited} ms after the keepalive, ${P} s before the bite"
        fi
    fi

    # --- Fed again: no further bark during one more bark period ---------
    watchdog_session_cmd mark
    hold=$((WATCHDOG_BARK_MS / 1000 + 2))
    log_info "$name: fed every 1 s for ${hold} s, no bark expected"
    sleep "$hold"
    watchdog_session_cmd feedstat
    gap=$(watchdog_session_field max_gap_ms) || gap=""
    watchdog_session_cmd barkcount
    n=$(watchdog_session_field barks) || n=""
    watchdog_session_cmd get timeleft
    tl=$(watchdog_session_field timeleft) || tl=""
    if [ "$n" != 0 ] || ! is_unsigned_number "$tl" || [ "$tl" -lt $((T - 3)) ]; then
        test_result_record FAIL "$name: fed every 1 s for ${hold} s after the bark: barks=$n (expected 0), timeleft=$tl (expected >= $((T - 3))), longest feeder gap ${gap} ms"
        bad=1
    else
        test_result_record PASS "$name: fed every 1 s for ${hold} s after the bark, no further bark, timeleft=$tl of $T, longest feeder gap ${gap} ms"
    fi

    released=${WATCHDOG_SYSTEMD_RELEASED:-0}
    if ! watchdog_bark_session_close "$d"; then
        test_result_record FAIL "$name: $WATCHDOG_BARK_REASON"
        bad=1
    fi
    if ! watchdog_governor_restore; then
        bad=1
    else
        log_info "$name: pretimeout_governor reads '$(kernel_attribute_value "$d/pretimeout_governor")' again"
    fi
    if [ "$released" -eq 1 ]; then
        watchdog_systemd_restore || bad=1
    fi
    [ "$bad" -eq 1 ] || test_result_record PASS "$name: timeout, pretimeout and governor restored, stopped with the magic close (state inactive)"
done

boot_id2=$(kernel_attribute_value /proc/sys/kernel/random/boot_id 2>/dev/null) || boot_id2=unknown
if [ "$boot_id2" != "$boot_id" ]; then
    test_result_record FAIL "boot_id changed from $boot_id to $boot_id2 during the test, the board was reset"
fi
kernel_log_record_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$WATCHDOG_KERNEL_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log" "the pretimeout governor test" \
    'watchdog did not stop|nowayout prevents watchdog being stopped|Failed to stop watchdog' || true
if [ "$exercised" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No watchdog could be armed for a bark: ${TEST_RESULT_FIRST_SKIP:-see the log}"
fi
test_result_finish
