#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# A watchdog that userspace holds open (systemd RuntimeWatchdogSec or a
# watchdog daemon) must be kept fed: timeleft never reaches 0 and rises.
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

TESTNAME="Watchdog_Userspace_Keepalive"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
trap 'test_result_finish FAIL "Watchdog userspace keepalive check interrupted"' HUP INT TERM

TIMELEFT_MAX_SECONDS=70

# usage
# Print supported options.
usage() {
    cat <<USAGE
Usage: $0 [--timeleft-max-seconds S] [--help]

  --timeleft-max-seconds
                Longest timeleft sampling window, 1 to 600. The window is
                timeout + 2 s, at least two ping intervals of a holder that
                pings every timeout / 2 (default $TIMELEFT_MAX_SECONDS).

Read-only: the watchdog device is never opened. Each watchdog that another
process holds open (state active) is sampled once per second.
USAGE
}

# parse_args <arguments...>
# Reject unsupported arguments with a published FAIL result.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --timeleft-max-seconds)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                TIMELEFT_MAX_SECONDS="$2"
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
is_decimal_in_range "$TIMELEFT_MAX_SECONDS" 1 600 ||
    test_result_finish FAIL "--timeleft-max-seconds '$TIMELEFT_MAX_SECONDS' must be an integer from 1 to 600"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat mkdir mktemp date awk sleep; then
    test_result_finish SKIP "Image utilities cat/mkdir/mktemp/date/awk/sleep are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

dirs=$(watchdog_sysfs_dirs)
[ -n "$dirs" ] || watchdog_finish_unregistered "$OUT_DIR"
log_info "Selection: watchdogs=$(printf '%s\n' "$dirs" | wc -l) timeleft_max_seconds=$TIMELEFT_MAX_SECONDS uid=$(id -u 2>/dev/null || printf 'unknown')"
scan_dmesg_errors "$OUT_DIR/kernel-before" "$WATCHDOG_KERNEL_LOG_REGEX" "" "$WATCHDOG_KERNEL_LOG_REGEX" >/dev/null 2>&1 || true
log_info "Kernel log baseline: DMESG_ACCESS_STATUS=${DMESG_ACCESS_STATUS:-unknown} provider=${DMESG_ACCESS_PROVIDER:-none} rc=${DMESG_ACCESS_RC:-unknown}"

sampled=0
for d in $dirs; do
    name="${d##*/}"
    if ! watchdog_sysfs_attrs_valid "$d"; then
        test_result_record FAIL "$name: sysfs attributes invalid: $WATCHDOG_ATTR_REASON"
        continue
    fi
    state=$(kernel_attribute_value "$d/state")
    timeout=$(kernel_attribute_value "$d/timeout")
    tl=$(kernel_attribute_value "$d/timeleft" 2>/dev/null) || tl=""
    log_info "$name: identity='$(kernel_attribute_value "$d/identity")' state=$state timeout=$timeout timeleft=$tl"
    if [ "$state" != active ]; then
        # A watchdog that firmware left running is fed by the kernel and
        # reads inactive. Only a driver that reports timeleft (sbsa_gwdt,
        # gunyah-wdt) shows it; qcom-wdt has no get_timeleft, so the
        # core-computed timeleft has reached 0 and it cannot be detected.
        if is_unsigned_number "$tl" && [ "$tl" -gt 0 ]; then
            log_info "$name: state=inactive with timeleft=$tl, left running by firmware and fed by the kernel, not by userspace"
        fi
        test_result_record SKIP "$name: state=$state, no process holds it open, so there is no userspace keepalive to check"
        continue
    fi
    if [ ! -e "$d/timeleft" ]; then
        test_result_record SKIP "$name: no timeleft attribute, the keepalive of the holder cannot be sampled"
        continue
    fi
    win=$((timeout + 2))
    if [ "$win" -gt "$TIMELEFT_MAX_SECONDS" ]; then
        test_result_record SKIP "$name: active with timeout=$timeout, the ${win}s sampling window exceeds --timeleft-max-seconds $TIMELEFT_MAX_SECONDS"
        continue
    fi
    node=$(watchdog_provider_node "$d" 2>/dev/null) || node="/dev/$name"
    holders=$(watchdog_dev_holders "$name" "$node" 2>/dev/null) || holders="not visible"
    log_info "$name: active, held by $holders, sampling timeleft for ${win}s"
    sampled=$((sampled + 1))
    summary=$(watchdog_timeleft_sample "$d" "$win" "$OUT_DIR/$name-timeleft.txt") || summary=""
    log_info "$name timeleft second:value: $(awk '{ printf "%s%s:%s", sep, $1, $2; sep = " " }' "$OUT_DIR/$name-timeleft.txt" 2>/dev/null)"
    if watchdog_timeleft_kept_alive "$summary"; then
        test_result_record PASS "$name: the userspace holder ($holders) kept it alive over ${win}s with timeout=$timeout: $summary"
    else
        test_result_record FAIL "$name: the userspace holder ($holders) did not keep it alive over ${win}s with timeout=$timeout: ${summary:-timeleft unreadable} (every sample must be readable and above 0, and timeleft must rise after a ping), see $OUT_DIR/$name-timeleft.txt"
    fi
done

kernel_log_record_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$WATCHDOG_KERNEL_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log" "the userspace keepalive check" || true
if [ "$sampled" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No watchdog is held open by userspace, so no userspace keepalive was checked: ${TEST_RESULT_FIRST_SKIP:-see the log}"
fi
test_result_finish
