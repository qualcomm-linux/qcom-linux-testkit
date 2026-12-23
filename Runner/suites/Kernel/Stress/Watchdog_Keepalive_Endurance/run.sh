#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Hold each watchdog open past its timeout, fed only by userspace pings,
# then stop it with the magic close. A broken hardware ping resets the board.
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

TESTNAME="Watchdog_Keepalive_Endurance"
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
trap 'watchdog_dev_magic_close; test_result_finish FAIL "Watchdog keepalive endurance interrupted, magic close sent"' HUP INT TERM PIPE

INTERVAL=2
BEYOND_SECONDS=2
MAX_HOLD_SECONDS=120
RELEASE_SYSTEMD=0

# usage
# Print supported options.
usage() {
    cat <<USAGE
Usage: $0 [--interval S] [--beyond-seconds S] [--max-hold-seconds S]
          [--release-systemd 0|1] [--help]

  --interval          Seconds between keepalives, 1 to 10 (default $INTERVAL).
  --beyond-seconds    How long the hold lasts past the watchdog timeout,
                      1 to 300 (default $BEYOND_SECONDS).
  --max-hold-seconds  Longest hold, timeout + --beyond-seconds, 1 to 900. A
                      watchdog needing more records SKIP (default $MAX_HOLD_SECONDS).
  --release-systemd   1 hands a watchdog that PID 1 systemd holds for
                      RuntimeWatchdogSec over to the test: RuntimeWatchdogUSec
                      is set to 0, then restored and checked after the hold
                      (default $RELEASE_SYSTEMD, such a watchdog records SKIP).

DESTRUCTIVE: opens /dev/watchdogN, which arms the watchdog, and feeds it only
with userspace keepalives for longer than its timeout. If a keepalive does
not reach the hardware the board resets. Then stops it with the magic close
(V), which leaves it stopped until the next open or until systemd reopens it
after --release-systemd 1. Needs root. A watchdog with nowayout=1, or whose
timeout - pretimeout is shorter than three keepalive intervals, is never
opened.
USAGE
}

# parse_args <arguments...>
# Reject unsupported arguments with a published FAIL result.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --interval|--beyond-seconds|--max-hold-seconds|--release-systemd)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                case "$1" in
                    --interval) INTERVAL="$2" ;;
                    --beyond-seconds) BEYOND_SECONDS="$2" ;;
                    --release-systemd) RELEASE_SYSTEMD="$2" ;;
                    *) MAX_HOLD_SECONDS="$2" ;;
                esac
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
is_decimal_in_range "$INTERVAL" 1 10 ||
    test_result_finish FAIL "--interval '$INTERVAL' must be an integer from 1 to 10"
is_decimal_in_range "$BEYOND_SECONDS" 1 300 ||
    test_result_finish FAIL "--beyond-seconds '$BEYOND_SECONDS' must be an integer from 1 to 300"
is_decimal_in_range "$MAX_HOLD_SECONDS" 1 900 ||
    test_result_finish FAIL "--max-hold-seconds '$MAX_HOLD_SECONDS' must be an integer from 1 to 900"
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
log_info "Selection: watchdogs=$(printf '%s\n' "$dirs" | wc -l) interval=${INTERVAL}s beyond=${BEYOND_SECONDS}s max_hold=${MAX_HOLD_SECONDS}s release_systemd=$RELEASE_SYSTEMD"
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
    hold=$((timeout + BEYOND_SECONDS))
    if [ "$hold" -gt "$MAX_HOLD_SECONDS" ]; then
        test_result_record SKIP "$name: timeout=$timeout needs a ${hold}s hold, above --max-hold-seconds $MAX_HOLD_SECONDS, so $node is not opened"
        continue
    fi
    pings=$(((hold + INTERVAL - 1) / INTERVAL))
    log_info "$name before: node=$node identity='$(kernel_attribute_value "$d/identity")' timeout=$timeout pretimeout=$WATCHDOG_PRETIMEOUT stage=${WATCHDOG_STAGE}s state=$(kernel_attribute_value "$d/state") hold=${hold}s pings=$pings"
    watchdog_dev_acquire "$d" "$node" "$OUT_DIR/$name" "$RELEASE_SYSTEMD"
    case $? in
        0) ;;
        2)
            hint=""
            [ "$RELEASE_SYSTEMD" = 1 ] ||
                hint="; --release-systemd 1 (YAML RELEASE_SYSTEMD) hands a PID 1 systemd hold over to the test"
            test_result_record SKIP "$name: $WATCHDOG_ACQUIRE_REASON, endurance not exercised$hint"
            continue
            ;;
        *)
            test_result_record FAIL "$name: $WATCHDOG_ACQUIRE_REASON"
            continue
            ;;
    esac
    released=${WATCHDOG_SYSTEMD_RELEASED:-0}
    exercised=$((exercised + 1))
    t0=$(get_monotonic_ms)
    bad=0
    state=$(kernel_attribute_value "$d/state")
    log_info "$name opened: state=$state, feeding it for ${hold}s"
    if [ "$state" != active ]; then
        test_result_record FAIL "$name: state='$state' while $node is open, expected active"
        bad=1
    elif ! watchdog_dev_keepalive "$d" "$pings" "$INTERVAL"; then
        test_result_record FAIL "$name: $WATCHDOG_KEEPALIVE_REASON"
        bad=1
    fi
    held_ms=$(($(get_monotonic_ms) - t0))
    if ! watchdog_dev_magic_close; then
        test_result_record FAIL "$name: writing the magic character V to $node failed"
        bad=1
    fi
    state=$(kernel_attribute_value "$d/state")
    log_info "$name after magic close: state=$state held_ms=$held_ms keepalives=$WATCHDOG_KEEPALIVE_DONE min_timeleft=${WATCHDOG_KEEPALIVE_MIN:-n/a}"
    if [ "$state" != inactive ]; then
        test_result_record FAIL "$name: state='$state' after the magic close, expected inactive"
        bad=1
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
    if [ "$bad" -eq 0 ] && [ "$held_ms" -le $((timeout * 1000)) ]; then
        test_result_record FAIL "$name: the hold lasted ${held_ms} ms, not past timeout=${timeout}s, so the hardware keepalive is not proven"
        bad=1
    fi
    if [ "$bad" -eq 0 ]; then
        test_result_record PASS "$name: armed through $node and fed only by $WATCHDOG_KEEPALIVE_DONE userspace keepalives every ${INTERVAL}s for ${held_ms} ms, past timeout=${timeout}s, without a reset (lowest timeleft ${WATCHDOG_KEEPALIVE_MIN:-not reported}), then stopped by the magic close$handback"
    fi
done

# watchdog_release logs "watchdog did not stop!" at pr_crit when the magic
# close did not stop the watchdog, a line the error patterns do not match.
kernel_log_record_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$WATCHDOG_KERNEL_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log" "the keepalive endurance test" \
    'watchdog did not stop|nowayout prevents watchdog being stopped|Failed to stop watchdog' || true
if [ "$exercised" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No watchdog could be armed, so the keepalive endurance was not exercised: ${TEST_RESULT_FIRST_SKIP:-see the log}"
fi
test_result_finish
