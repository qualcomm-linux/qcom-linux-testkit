#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the watchdog class sysfs ABI without opening or arming the device.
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

TESTNAME="Watchdog_Sysfs_ABI_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
trap 'test_result_finish FAIL "Watchdog sysfs ABI validation interrupted"' HUP INT TERM

# usage
# Print supported options.
usage() {
    printf '%s\n' "Usage: $0 [--help]"
    printf '%s\n' "The watchdog device is never opened or armed. The only write is nowayout=2,"
    printf '%s\n' "an invalid value the kernel must reject (needs root)."
}

# parse_args <arguments...>
# Reject unsupported arguments with a published FAIL result.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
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

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat mkdir mktemp date; then
    test_result_finish SKIP "Image utilities cat/mkdir/mktemp/date are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

dirs=$(watchdog_sysfs_dirs)
[ -n "$dirs" ] || watchdog_finish_unregistered "$OUT_DIR"
scan_dmesg_errors "$OUT_DIR/kernel-before" "$WATCHDOG_KERNEL_LOG_REGEX" "" "$WATCHDOG_KERNEL_LOG_REGEX" >/dev/null 2>&1 || true
log_info "Kernel log baseline: DMESG_ACCESS_STATUS=${DMESG_ACCESS_STATUS:-unknown} provider=${DMESG_ACCESS_PROVIDER:-none} rc=${DMESG_ACCESS_RC:-unknown}"
uid=$(id -u 2>/dev/null || printf 'unknown')
log_info "Selection: watchdogs=$(printf '%s\n' "$dirs" | wc -l) uid=$uid"
for provider in $dirs; do
    name="${provider##*/}"
    bad=0
    # Attribute contract: print every value, then record every violation.
    attrs_ok=1
    watchdog_sysfs_attrs_valid "$provider" || attrs_ok=0
    values="$(watchdog_invariant_attrs "$provider") $WATCHDOG_MUTABLE_VALUES"
    if [ -e "$provider/pretimeout" ]; then
        values="$values pretimeout=$(kernel_attribute_value "$provider/pretimeout")"
    fi
    log_info "$name $values"
    printf '%s %s\n' "$name" "$values" >>"$OUT_DIR/attributes.txt"
    if [ "$attrs_ok" -eq 0 ]; then
        test_result_record FAIL "$name: sysfs attributes invalid: $WATCHDOG_ATTR_REASON ($values)"
        bad=1
    fi
    # The character device userspace opens to arm the watchdog must exist.
    if node=$(watchdog_provider_node "$provider"); then
        log_info "$name character device: $node"
    else
        test_result_record FAIL "$name: no character device /dev/$name for the registered watchdog, or its identity is unreadable"
        bad=1
    fi
    # nowayout_store rejects values above 1 with EINVAL before changing
    # anything. Never write 1: nowayout cannot be cleared again until reboot.
    nowayout=$(kernel_attribute_value "$provider/nowayout") || nowayout=""
    write_check="nowayout=2 rejected with EINVAL"
    if [ "$uid" != 0 ]; then
        test_result_record SKIP "$name: the nowayout write rejection check needs root (uid=$uid), nowayout is 0644"
        write_check="nowayout write not checked (not root)"
    elif [ -z "$nowayout" ]; then
        write_check="nowayout write not checked (nowayout unreadable)"
    elif sysfs_attr_write "$provider/nowayout" 2 "$OUT_DIR/$name-nowayout-write.err"; then
        log_info "$name write nowayout=2: ACCEPTED"
        test_result_record FAIL "$name: write of the invalid value 2 to nowayout was accepted, expected EINVAL"
        bad=1
    else
        werr=$(cat "$OUT_DIR/$name-nowayout-write.err")
        log_info "$name write nowayout=2: rejected ($werr)"
        if [ "$werr" != "Invalid argument" ]; then
            test_result_record FAIL "$name: write of 2 to nowayout was rejected with '$werr', expected 'Invalid argument' (EINVAL from nowayout_store)"
            bad=1
        fi
    fi
    after=$(kernel_attribute_value "$provider/nowayout") || after=""
    if [ "$after" != "$nowayout" ]; then
        test_result_record FAIL "$name: nowayout changed after the rejected write: '$nowayout' -> '$after'"
        bad=1
    fi
    if [ "$bad" -eq 0 ]; then
        test_result_record PASS "$name: sysfs ABI consistent ($values), $write_check, $node present, device not opened"
    fi
done
kernel_log_record_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$WATCHDOG_KERNEL_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log" "watchdog sysfs ABI validation" || true
test_result_finish
