#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Arm each watchdog through /dev/watchdogN, keep it alive with pings well
# inside its timeout, then stop it with the magic close.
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

TESTNAME="Watchdog_Keepalive_MagicClose"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
# An armed watchdog resets the board unless it is fed or stopped: every exit
# path sends the magic close first. SIGKILL cannot be trapped. PIPE is
# trapped too: a TERM to the whole process group also stops the console
# tee, and the next log line would otherwise kill the shell before the TERM
# trap runs. watchdog_dev_cleanup also hands a watchdog released by
# --release-systemd back to systemd, and records FAIL when it cannot.
# shellcheck disable=SC2034 # Run by test_result_finalize.
TEST_RESULT_CLEANUP=watchdog_dev_cleanup
trap 'watchdog_dev_cleanup' EXIT
trap 'watchdog_dev_magic_close; test_result_finish FAIL "Watchdog keepalive test interrupted, magic close sent"' HUP INT TERM PIPE

PINGS=3
INTERVAL=2
RELEASE_SYSTEMD=0

# usage
# Print supported options.
usage() {
    cat <<EOF
Usage: $0 [--pings N] [--interval S] [--release-systemd 0|1] [--help]

  --pings            Keepalive writes while the watchdog is armed, 1 to 20 (default $PINGS).
  --interval         Seconds between keepalives, 1 to 10 (default $INTERVAL).
  --release-systemd  1 hands a watchdog that PID 1 systemd holds for
                     RuntimeWatchdogSec over to the test: RuntimeWatchdogUSec
                     is set to 0, then restored and checked after the test
                     (default $RELEASE_SYSTEMD, such a watchdog records SKIP).

Opens /dev/watchdogN, which arms the watchdog, pings it every --interval
seconds and stops it with the magic close (V). Needs root. A watchdog with
nowayout=1, or whose timeout - pretimeout is shorter than three keepalive
intervals or than the --pings x --interval hold, is never opened; holds past
the timeout belong to Watchdog_Keepalive_Endurance. The magic close leaves
the watchdog stopped until the next open, or until systemd reopens it after
--release-systemd 1.
EOF
}

# parse_args <arguments...>
# Reject unsupported arguments with a published FAIL result.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --pings)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for --pings"
                PINGS="$2"
                shift 2
                continue
                ;;
            --interval)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for --interval"
                INTERVAL="$2"
                shift 2
                continue
                ;;
            --release-systemd)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for --release-systemd"
                RELEASE_SYSTEMD="$2"
                shift 2
                continue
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
is_decimal_in_range "$PINGS" 1 20 ||
    test_result_finish FAIL "--pings '$PINGS' must be an integer from 1 to 20"
is_decimal_in_range "$INTERVAL" 1 10 ||
    test_result_finish FAIL "--interval '$INTERVAL' must be an integer from 1 to 10"
case "$RELEASE_SYSTEMD" in
    0|1) ;;
    *) test_result_finish FAIL "--release-systemd '$RELEASE_SYSTEMD' must be 0 or 1" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat mkdir mktemp date awk sleep; then
    test_result_finish SKIP "Image utilities cat/mkdir/mktemp/date/awk/sleep are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

dirs=$(watchdog_sysfs_dirs)
[ -n "$dirs" ] || watchdog_finish_unregistered "$OUT_DIR"
uid=$(id -u 2>/dev/null || printf 'unknown')
if [ "$uid" != 0 ]; then
    test_result_finish SKIP "Opening /dev/watchdogN needs root (uid=$uid)"
fi
hold=$((PINGS * INTERVAL))
log_info "Selection: watchdogs=$(printf '%s\n' "$dirs" | wc -l) pings=$PINGS interval=${INTERVAL}s hold=${hold}s release_systemd=$RELEASE_SYSTEMD"
scan_dmesg_errors "$OUT_DIR/kernel-before" "$WATCHDOG_KERNEL_LOG_REGEX" "" "$WATCHDOG_KERNEL_LOG_REGEX" >/dev/null 2>&1 || true
log_info "Kernel log baseline: DMESG_ACCESS_STATUS=${DMESG_ACCESS_STATUS:-unknown} provider=${DMESG_ACCESS_PROVIDER:-none} rc=${DMESG_ACCESS_RC:-unknown}"

exercised=0
for d in $dirs; do
    name="${d##*/}"
    watchdog_keepalive_preflight "$d" "$INTERVAL"
    case $? in
        0) ;;
        2)
            test_result_record SKIP "$name: $WATCHDOG_PREFLIGHT_REASON, so ${WATCHDOG_NODE:-/dev/$name} is not opened"
            continue
            ;;
        *)
            test_result_record FAIL "$name: not opened, $WATCHDOG_PREFLIGHT_REASON"
            continue
            ;;
    esac
    node=$WATCHDOG_NODE
    timeout=$WATCHDOG_TIMEOUT
    # The hold stays inside the first expiry stage, so this functional test
    # never depends on the hardware ping alone to avoid a reset.
    if [ "$hold" -ge "$WATCHDOG_STAGE" ]; then
        test_result_record SKIP "$name: the ${hold}s hold (--pings $PINGS x --interval $INTERVAL) is not below timeout=$timeout - pretimeout=$WATCHDOG_PRETIMEOUT = ${WATCHDOG_STAGE}s, so $node is not opened; Watchdog_Keepalive_Endurance covers holds past the timeout"
        continue
    fi
    state0=$(kernel_attribute_value "$d/state")
    timeleft0=$(kernel_attribute_value "$d/timeleft" 2>/dev/null) || timeleft0=""
    log_info "$name before: node=$node identity='$(kernel_attribute_value "$d/identity")' timeout=$timeout pretimeout=$WATCHDOG_PRETIMEOUT stage=${WATCHDOG_STAGE}s state=$state0 timeleft=$timeleft0"
    # A watchdog that firmware left running is kept fed by the kernel
    # (WDOG_HW_RUNNING) and reads state=inactive. Only a driver that reports
    # timeleft (sbsa_gwdt, gunyah-wdt) shows it through timeleft above 0.
    # qcom-wdt has no get_timeleft: the core-computed timeleft reaches 0 one
    # timeout after registration, so it cannot be detected from sysfs.
    hw_running=0
    if [ "$state0" = inactive ] && is_unsigned_number "$timeleft0" && [ "$timeleft0" -gt 0 ]; then
        hw_running=1
        log_info "$name: state=inactive with timeleft=$timeleft0, left running by firmware and fed by the kernel"
    fi
    watchdog_dev_acquire "$d" "$node" "$OUT_DIR/$name" "$RELEASE_SYSTEMD"
    case $? in
        0) ;;
        2)
            hint=""
            [ "$RELEASE_SYSTEMD" = 1 ] ||
                hint="; --release-systemd 1 (YAML RELEASE_SYSTEMD) hands a PID 1 systemd hold over to the test"
            test_result_record SKIP "$name: $WATCHDOG_ACQUIRE_REASON, keepalive and magic close not exercised$hint"
            continue
            ;;
        *)
            test_result_record FAIL "$name: $WATCHDOG_ACQUIRE_REASON"
            continue
            ;;
    esac
    released=${WATCHDOG_SYSTEMD_RELEASED:-0}
    exercised=$((exercised + 1))
    bad=0
    state=$(kernel_attribute_value "$d/state")
    timeleft=$(kernel_attribute_value "$d/timeleft" 2>/dev/null) || timeleft=""
    log_info "$name opened: state=$state timeleft=$timeleft"
    if [ "$state" != active ]; then
        test_result_record FAIL "$name: state='$state' while $node is open, expected active"
        bad=1
    elif ! watchdog_dev_keepalive "$d" "$PINGS" "$INTERVAL"; then
        test_result_record FAIL "$name: $WATCHDOG_KEEPALIVE_REASON"
        bad=1
    fi
    if ! watchdog_dev_magic_close; then
        test_result_record FAIL "$name: writing the magic character V to $node failed"
        bad=1
    fi
    state=$(kernel_attribute_value "$d/state")
    timeleft=$(kernel_attribute_value "$d/timeleft" 2>/dev/null) || timeleft=""
    log_info "$name after magic close: state=$state timeleft=$timeleft"
    if [ "$state" != inactive ]; then
        test_result_record FAIL "$name: state='$state' after the magic close, expected inactive"
        bad=1
    fi
    if [ "$hw_running" -eq 1 ]; then
        log_warn "$name was running before the test (left armed by firmware, fed by the kernel); the magic close stopped it (state=$state timeleft=$timeleft)"
    fi
    # The magic close disarmed the watchdog: hand it back to systemd at once
    # (watchdog_systemd_restore records FAIL when that fails).
    handback=""
    if [ "$released" -eq 1 ]; then
        if watchdog_systemd_restore; then
            handback=", then systemd took it back ($WATCHDOG_SYSTEMD_REASON)"
        else
            bad=1
        fi
    elif [ "$state" = inactive ]; then
        log_warn "$name: the magic close leaves the watchdog stopped until $node is opened again or the board reboots"
    fi
    if [ "$bad" -eq 0 ]; then
        test_result_record PASS "$name: opening $node armed it (state active), $PINGS keepalives every ${INTERVAL}s raised timeleft within timeout=$timeout, and the magic close stopped it (state inactive)$handback"
    fi
done

# watchdog_release logs "watchdog did not stop!" at pr_crit when the magic
# close did not stop the watchdog, a line the error patterns do not match.
kernel_log_record_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$WATCHDOG_KERNEL_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log" "the keepalive and magic close test" \
    'watchdog did not stop|nowayout prevents watchdog being stopped|Failed to stop watchdog' || true
if [ "$exercised" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No watchdog could be armed, so keepalive and magic close were not exercised: ${TEST_RESULT_FIRST_SKIP:-see the log}"
fi
test_result_finish
