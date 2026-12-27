#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Set every watchdog timeout from min_timeout to max_timeout and the
# pretimeout across its range through the watchdog ioctls, check that each
# accepted value is reflected by the ioctls and sysfs and that out-of-range
# values are refused, then switch the card off and on with WDIOC_SETOPTIONS
# and stop it with the magic close. The watchdog is pinged throughout.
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

TESTNAME="Watchdog_Timeout_Control_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
# The client stops the watchdog with the magic close on every exit path it
# sees (close, end of input, TERM/INT/HUP); the cleanup also hands a
# watchdog released by --release-systemd back to systemd.
# shellcheck disable=SC2034 # Run by test_result_finalize.
TEST_RESULT_CLEANUP=watchdog_session_cleanup
trap 'watchdog_session_cleanup' EXIT
trap 'watchdog_session_cleanup; test_result_finish FAIL "Watchdog timeout control test interrupted, magic close sent"' HUP INT TERM PIPE

RELEASE_SYSTEMD=0
RT_PRIORITY=50

# usage
# Print supported options.
usage() {
    cat <<EOF2
Usage: $0 [--release-systemd 0|1] [--rt-priority 0..99] [--help]

  --release-systemd  1 hands a watchdog that PID 1 systemd holds for
                     RuntimeWatchdogSec over to the test: RuntimeWatchdogUSec
                     is set to 0, then restored and checked after the test
                     (default $RELEASE_SYSTEMD, such a watchdog records SKIP).
  --rt-priority      SCHED_FIFO priority of the ioctl client, so that its next
                     command follows a 1 s timeout in time; 0 runs it as a
                     normal task (default $RT_PRIORITY).

Opens /dev/watchdogN with Runner/utils/watchdog_ioctl_client.py and, while
pinging it: sets the pretimeout to 0, sets every timeout from min_timeout to
max_timeout (64 values at most, else the boundaries and max/2) and checks the
WDIOC_SETTIMEOUT result, WDIOC_GETTIMEOUT, the sysfs timeout, state and both
timeleft values; checks that 0 and max_timeout + 1 are refused with EINVAL;
sets the pretimeout to 0, 1, timeout/2 and timeout - 1 and checks that the
timeout and timeout + 1 are refused with EINVAL (EOPNOTSUPP for a watchdog
without WDIOF_PRETIMEOUT); restores both; switches the card off and on twice
with WDIOC_SETOPTIONS and checks state and timeleft; and stops it with the
magic close. No timeout or pretimeout is set while the card is off. Needs
root and python3. A watchdog with nowayout=1 is never opened (SKIP).
EOF2
}

# parse_args <arguments...>
# Reject unsupported arguments with a published FAIL result.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --release-systemd)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for --release-systemd"
                RELEASE_SYSTEMD="$2"
                shift 2
                ;;
            --rt-priority)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for --rt-priority"
                RT_PRIORITY="$2"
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
case "$RELEASE_SYSTEMD" in
    0|1) ;;
    *) test_result_finish FAIL "--release-systemd '$RELEASE_SYSTEMD' must be 0 or 1" ;;
esac
is_decimal_in_range "$RT_PRIORITY" 0 99 ||
    test_result_finish FAIL "--rt-priority '$RT_PRIORITY' must be an integer from 0 to 99"
[ "$RT_PRIORITY" != 0 ] || RT_PRIORITY=""

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat mkdir mkfifo awk sed sort python3; then
    test_result_finish SKIP "Image utilities cat/mkdir/mkfifo/awk/sed/sort/python3 are unavailable; python3 ships in qcom-multimedia-image through packagegroup-qcom-test-pkgs (python3-dbus)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
ensure_reasonable_clock || log_warn "The wall clock is not set; all durations here are monotonic"
wait_for_time_sync 20 || log_info "Clock not synchronized within 20 s; durations here are monotonic"

dirs=$(watchdog_sysfs_dirs)
[ -n "$dirs" ] || watchdog_finish_unregistered "$OUT_DIR"
uid=$(id -u 2>/dev/null || printf 'unknown')
if [ "$uid" != 0 ]; then
    test_result_finish SKIP "Opening /dev/watchdogN needs root (uid=$uid)"
fi
log_info "Selection: watchdogs=$(printf '%s\n' "$dirs" | wc -l) release_systemd=$RELEASE_SYSTEMD rt_priority=${RT_PRIORITY:-none} kernel=$(uname -r)"
scan_dmesg_errors "$OUT_DIR/kernel-before" "$WATCHDOG_KERNEL_LOG_REGEX" "" "$WATCHDOG_KERNEL_LOG_REGEX" >/dev/null 2>&1 || true

exercised=0
for d in $dirs; do
    name="${d##*/}"
    if ! node=$(watchdog_provider_node "$d"); then
        test_result_record FAIL "$name: no character device /dev/$name, or its identity is unreadable"
        continue
    fi
    if ! watchdog_sysfs_attrs_valid "$d"; then
        test_result_record FAIL "$name: sysfs attributes invalid before the test: $WATCHDOG_ATTR_REASON"
        continue
    fi
    nowayout=$(kernel_attribute_value "$d/nowayout")
    min=$(kernel_attribute_value "$d/min_timeout")
    max=$(kernel_attribute_value "$d/max_timeout")
    sys_opt=$(kernel_attribute_value "$d/options")
    log_info "$name: node=$node $(watchdog_invariant_attrs "$d") $WATCHDOG_MUTABLE_VALUES"
    if [ "$nowayout" = 1 ]; then
        test_result_record SKIP "$name: nowayout=1 (CONFIG_WATCHDOG_NOWAYOUT=$(kernel_config_state CONFIG_WATCHDOG_NOWAYOUT 2>/dev/null || printf 'unknown')), a magic close cannot stop it once opened, so $node is not opened"
        continue
    fi
    if [ $((sys_opt & 0x0080)) -eq 0 ]; then
        test_result_record SKIP "$name: options=$sys_opt has no WDIOF_SETTIMEOUT (0x0080), the timeout is fixed by the driver"
        continue
    fi
    pt_cap=0
    watchdog_pretimeout_capable "$d"
    case $? in
        0) pt_cap=1 ;;
        1)
            test_result_record FAIL "$WATCHDOG_PRETIMEOUT_REASON"
            continue
            ;;
        *) log_info "$WATCHDOG_PRETIMEOUT_REASON; pretimeout settings are checked to be refused with EOPNOTSUPP" ;;
    esac
    wdir="$OUT_DIR/$name"
    mkdir -p "$wdir"
    watchdog_session_acquire "$d" "$node" "$wdir" "$RELEASE_SYSTEMD" "$RT_PRIORITY"
    case $? in
        0) ;;
        2)
            hint=""
            [ "$RELEASE_SYSTEMD" = 1 ] ||
                hint="; --release-systemd 1 (YAML RELEASE_SYSTEMD) hands a PID 1 systemd hold over to the test"
            test_result_record SKIP "$name: $WATCHDOG_ACQUIRE_REASON, timeout control not exercised$hint"
            continue
            ;;
        *)
            test_result_record FAIL "$name: $WATCHDOG_ACQUIRE_REASON"
            continue
            ;;
    esac
    exercised=$((exercised + 1))
    bad=0

    # GETSUPPORT must describe the same device as sysfs.
    watchdog_session_cmd info
    io_opt=$(watchdog_session_field options) || io_opt=missing
    io_id=$(watchdog_session_field identity) || io_id=missing
    sys_id=$(kernel_attribute_value "$d/identity" | tr ' ' '_')
    if [ "$io_opt" != "$sys_opt" ] || [ "$io_id" != "$sys_id" ]; then
        test_result_record FAIL "$name: WDIOC_GETSUPPORT options=$io_opt identity=$io_id differ from sysfs options=$sys_opt identity=$sys_id"
        bad=1
    fi
    watchdog_session_cmd get bootstatus
    io_bs=$(watchdog_session_field bootstatus) || io_bs=missing
    sys_bs=$(kernel_attribute_value "$d/bootstatus")
    if [ "$io_bs" != "$sys_bs" ]; then
        test_result_record FAIL "$name: WDIOC_GETBOOTSTATUS=$io_bs differs from sysfs bootstatus=$sys_bs"
        bad=1
    fi
    watchdog_session_cmd get timeout
    t0=$(watchdog_session_field timeout) || t0=""
    watchdog_session_cmd get pretimeout
    p0=$(watchdog_session_field pretimeout) || p0=0
    log_info "$name: original timeout=$t0 pretimeout=$p0, range min_timeout=$min max_timeout=$max"
    if ! is_unsigned_number "$t0" || [ "$t0" -eq 0 ]; then
        test_result_record FAIL "$name: WDIOC_GETTIMEOUT gave '$t0'"
        watchdog_session_stop || true
        continue
    fi

    # A pretimeout at or above the new timeout would put the qcom-wdt bark
    # at or before the keepalive (bark = timeout - pretimeout), so the
    # sweep runs with the pretimeout disabled.
    if [ "$pt_cap" -eq 1 ]; then
        watchdog_session_cmd set pretimeout 0
        if ! watchdog_set_reply_check pretimeout 0; then
            test_result_record FAIL "$name: pretimeout 0 not applied before the timeout sweep, sweep not run: $WATCHDOG_CHECK_REASON"
            watchdog_session_stop || true
            continue
        fi
    fi

    # --- Timeouts across the range, then the refused values -------------
    values=$(watchdog_timeout_values "$min" "$max" 10 30 60 | tr '\n' ' ')
    log_info "$name: timeout sweep values: $values"
    swept=0
    sweep_bad=0
    # Each cell sets its timeout, reads it back and returns to the original
    # timeout within one client command, so a 1 s timeout never waits on
    # this shell or the console.
    for t in $values; do
        watchdog_session_cmd set timeout "$t" "$t0"
        if ! watchdog_set_reply_check timeout "$t"; then
            test_result_record FAIL "$name: timeout $t (min $min, max $max): $WATCHDOG_CHECK_REASON"
            sweep_bad=1
        elif [ "$(watchdog_session_field then_rc)" != OK ]; then
            test_result_record FAIL "$name: returning from timeout $t to $t0 failed: $WATCHDOG_SESSION_REPLY"
            sweep_bad=1
        else
            swept=$((swept + 1))
        fi
    done
    watchdog_session_cmd get timeout
    last=$(watchdog_session_field timeout) || last=""
    [ "$sweep_bad" -eq 1 ] ||
        test_result_record PASS "$name: all $swept timeouts from $min to $max were accepted and reflected by WDIOC_SETTIMEOUT, WDIOC_GETTIMEOUT, sysfs timeout and timeleft (<= the new timeout, >= timeout - 1), state active"
    reject_bad=0
    for t in 0 $((max + 1)); do
        if [ "$t" -gt 0 ] && [ "$max" -eq 0 ]; then
            log_info "$name: max_timeout=0 (the core feeds a longer timeout through max_hw_heartbeat_ms), max + 1 is not a limit"
            continue
        fi
        watchdog_session_cmd set timeout "$t"
        if ! watchdog_reject_reply_check timeout "$t" EINVAL "$last"; then
            test_result_record FAIL "$name: timeout $t outside $min..$max: $WATCHDOG_CHECK_REASON"
            reject_bad=1
        fi
    done
    [ "$reject_bad" -eq 1 ] ||
        test_result_record PASS "$name: timeout 0 and max_timeout + 1 ($((max + 1))) were refused with EINVAL and left the timeout at $last"

    # --- Pretimeout across its range at the original timeout ------------
    watchdog_session_cmd set timeout "$t0"
    if ! watchdog_set_reply_check timeout "$t0"; then
        test_result_record FAIL "$name: original timeout $t0 not restored: $WATCHDOG_CHECK_REASON"
        bad=1
    elif [ "$pt_cap" -eq 1 ]; then
        pt_bad=0
        pt_values=$(printf '%s\n' 0 1 $((t0 / 2)) $((t0 - 1)) | awk -v t="$t0" '$1 < t && !seen[$1]++' | tr '\n' ' ')
        # Each cell returns to pretimeout 0 within the same client command:
        # timeout - 1 puts the bark 1 s after the keepalive, and the bark
        # panics the board through the default panic governor.
        for p in $pt_values; do
            watchdog_session_cmd set pretimeout "$p" 0
            if ! watchdog_set_reply_check pretimeout "$p"; then
                test_result_record FAIL "$name: pretimeout $p at timeout $t0: $WATCHDOG_CHECK_REASON"
                pt_bad=1
            elif [ "$(watchdog_session_field then_rc)" != OK ]; then
                test_result_record FAIL "$name: returning from pretimeout $p to 0 failed: $WATCHDOG_SESSION_REPLY"
                pt_bad=1
            fi
        done
        watchdog_session_cmd get pretimeout
        cur=$(watchdog_session_field pretimeout) || cur=""
        for p in "$t0" $((t0 + 1)); do
            watchdog_session_cmd set pretimeout "$p"
            if ! watchdog_reject_reply_check pretimeout "$p" EINVAL "$cur"; then
                test_result_record FAIL "$name: pretimeout $p, not below timeout $t0: $WATCHDOG_CHECK_REASON"
                pt_bad=1
            fi
        done
        [ "$pt_bad" -eq 1 ] ||
            test_result_record PASS "$name: pretimeouts ${pt_values% } were accepted at timeout $t0 and reflected by WDIOC_GETPRETIMEOUT and sysfs pretimeout; $t0 and $((t0 + 1)) were refused with EINVAL and left it at $cur"
    else
        watchdog_session_cmd set pretimeout 1
        if watchdog_reject_reply_check pretimeout 1 EOPNOTSUPP 0; then
            test_result_record PASS "$name: without WDIOF_PRETIMEOUT, WDIOC_SETPRETIMEOUT is refused with EOPNOTSUPP and WDIOC_GETPRETIMEOUT reads 0"
        else
            test_result_record FAIL "$name: without WDIOF_PRETIMEOUT (options=$sys_opt): $WATCHDOG_CHECK_REASON"
            bad=1
        fi
    fi
    if [ "$pt_cap" -eq 1 ]; then
        watchdog_session_cmd set pretimeout "$p0"
        if ! watchdog_set_reply_check pretimeout "$p0"; then
            test_result_record FAIL "$name: original pretimeout $p0 not restored: $WATCHDOG_CHECK_REASON"
            bad=1
        fi
    fi

    # --- WDIOC_SETOPTIONS: off, off again, on, on again ------------------
    # No timeout or pretimeout is set while the card is off.
    opt_bad=0
    for step in disable:inactive disable:inactive enable:active enable:active; do
        op=${step%%:*}
        want=${step#*:}
        if ! watchdog_session_cmd setoptions "$op"; then
            test_result_record FAIL "$name: WDIOC_SETOPTIONS $op refused: $WATCHDOG_SESSION_REPLY"
            opt_bad=1
            continue
        fi
        st=$(watchdog_session_field sysfs_state) || st=missing
        tl=$(watchdog_session_field ioctl_timeleft) || tl=missing
        if [ "$st" != "$want" ]; then
            test_result_record FAIL "$name: state=$st after WDIOC_SETOPTIONS $op, expected $want"
            opt_bad=1
        elif [ "$want" = inactive ] && [ "$tl" != 0 ]; then
            test_result_record FAIL "$name: WDIOC_GETTIMELEFT=$tl after WDIOC_SETOPTIONS disable, expected 0 for a stopped watchdog"
            opt_bad=1
        elif [ "$want" = active ] && { ! is_unsigned_number "$tl" || [ "$tl" -lt $((t0 - 1)) ] || [ "$tl" -gt "$t0" ]; }; then
            test_result_record FAIL "$name: WDIOC_GETTIMELEFT=$tl after WDIOC_SETOPTIONS enable, expected $((t0 - 1))..$t0"
            opt_bad=1
        fi
    done
    for op in ping keepalive; do
        if ! watchdog_session_cmd "$op" || [ "$(watchdog_session_field sysfs_state)" != active ]; then
            test_result_record FAIL "$name: $op after WDIOC_SETOPTIONS enable failed: $WATCHDOG_SESSION_REPLY"
            opt_bad=1
        fi
    done
    [ "$opt_bad" -eq 1 ] ||
        test_result_record PASS "$name: WDIOC_SETOPTIONS disable stopped the watchdog twice (state inactive, timeleft 0), enable restarted it twice (state active, timeleft $((t0 - 1))..$t0), then a write and WDIOC_KEEPALIVE pinged it"
    [ "$opt_bad" -eq 0 ] || bad=1
    [ "$reject_bad" -eq 0 ] && [ "$sweep_bad" -eq 0 ] || bad=1
    [ "${pt_bad:-0}" -eq 0 ] || bad=1

    released=${WATCHDOG_SYSTEMD_RELEASED:-0}
    if ! watchdog_session_stop; then
        test_result_record FAIL "$name: $WATCHDOG_SESSION_REASON"
        bad=1
    fi
    state=$(kernel_attribute_value "$d/state")
    log_info "$name after magic close: state=$state timeout=$(kernel_attribute_value "$d/timeout") pretimeout=$(kernel_attribute_value "$d/pretimeout" 2>/dev/null || printf 'none')"
    if [ "$state" != inactive ]; then
        test_result_record FAIL "$name: state='$state' after the magic close, expected inactive"
        bad=1
    fi
    if [ "$released" -eq 1 ]; then
        watchdog_systemd_restore || bad=1
    fi
    restored="timeout $t0"
    [ "$pt_cap" -eq 0 ] || restored="$restored and pretimeout $p0"
    [ "$bad" -eq 1 ] || test_result_record PASS "$name: magic close stopped it (state inactive) with $restored restored"
done

kernel_log_record_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$WATCHDOG_KERNEL_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log" "the timeout control test" \
    'watchdog did not stop|nowayout prevents watchdog being stopped|Failed to stop watchdog|pretimeout event' || true
if [ "$exercised" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No watchdog could be opened, so timeout control was not exercised: ${TEST_RESULT_FIRST_SKIP:-see the log}"
fi
test_result_finish
