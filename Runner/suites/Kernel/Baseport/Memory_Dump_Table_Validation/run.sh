#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the Qualcomm Memory Dump V2 table: the msm_mem_dump device is bound,
# the dump table was registered with the firmware without a setup failure,
# full crash dumps are enabled, and the CPUSS register dump list accepts a
# configuration entry, rejects malformed ones, locks the per-core register
# count while entries exist and resets to its default. The target is not
# reset and the register list is restored.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_crashdump.sh"

TESTNAME="Memory_Dump_Table_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

REQUIRED=0
REGISTER_RESET_PENDING=0
DEV="$CRASHDUMP_MEMDUMP_DEVICE"

usage() {
    cat <<EOF
Usage: $0 [--required 0|1] [--help]

  --required  1 reports FAIL instead of SKIP when Memory Dump V2 is not
              enabled in the kernel (default $REQUIRED). Only the debug
              distribution enables it.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --required)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--required needs a value"
            REQUIRED=$2
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
case "$REQUIRED" in
    0|1) ;;
    *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr grep head cat dmesg; then
    test_result_finish SKIP "Image-provided utilities for memory dump validation are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

# cleanup
# Return the CPUSS register list to its default when this test changed it.
cleanup() {
    [ "$REGISTER_RESET_PENDING" -eq 1 ] || return 0
    if sysfs_attr_write "$DEV/register_reset" 1 "$OUT_DIR/register-reset-cleanup.err"; then
        REGISTER_RESET_PENDING=0
        log_info "Reset the CPUSS register dump list to its default"
        return 0
    fi
    log_fail "Could not reset the CPUSS register dump list: $(cat "$OUT_DIR/register-reset-cleanup.err" 2>/dev/null)"
    return 1
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Memory dump table validation interrupted"' HUP INT TERM

crashdump_memdump_ready "$OUT_DIR"
case $? in
    0) ;;
    1)
        [ "$REQUIRED" -eq 1 ] && test_result_finish FAIL "$CRASHDUMP_REASON"
        test_result_finish SKIP "$CRASHDUMP_REASON"
        ;;
    *) test_result_finish FAIL "$CRASHDUMP_REASON" ;;
esac
test_result_record PASS "msm_mem_dump is bound to the Memory Dump V2 driver"

if crashdump_memdump_log "$OUT_DIR/memdump-kernel.log" "$OUT_DIR/memdump-errors.log"; then
    test_result_record PASS "The dump table was registered with the firmware ($(grep -m1 'MSM Memory Dump' "$OUT_DIR/memdump-kernel.log" | sed 's/^\[[^]]*\] *//'))"
else
    log_warn "The kernel log no longer shows the dump table set-up message, its registration was not confirmed from the log"
fi
if [ -s "$OUT_DIR/memdump-errors.log" ]; then
    test_result_record FAIL "Memory Dump V2 setup reported a failure: $(head -n 1 "$OUT_DIR/memdump-errors.log")"
fi

if mode_file=$(crashdump_param_file download_mode); then
    mode=$(crashdump_attr_read "$mode_file" || printf 'unreadable\n')
    if crashdump_mode_collects "$mode"; then
        test_result_record PASS "Crash dumps are collected (download_mode=$mode)"
    else
        # The boot command line or another tool owns download_mode; the
        # table registration above does not depend on it.
        test_result_record SKIP "download_mode=$mode: the registered dump regions would not be collected after a crash, boot with qcom_scm.download_mode=1 to collect them"
    fi
else
    test_result_record FAIL "qcom_scm exposes no download_mode parameter, crash dump collection cannot be confirmed"
fi

# CPUSS register dump list, present when the SoC table has a cpuss-reg item.
if [ ! -e "$DEV/register_config" ]; then
    log_info "This SoC's dump table has no CPUSS register dump, its configuration list was not checked"
    test_result_finish
fi
version=$(crashdump_attr_read "$DEV/format_version" || printf 'unreadable\n')
core_num=$(crashdump_attr_read "$DEV/core_reg_num" || printf 'unreadable\n')
cat "$DEV/register_config" >"$OUT_DIR/register-config-initial.txt" 2>/dev/null
entries=$(grep -c '^0x' "$OUT_DIR/register-config-initial.txt" 2>/dev/null || true)
entries=${entries:-0}
log_info "CPUSS register dump: format_version=$version, core_reg_num=$core_num, configured entries=$entries"
CONFIG_UNVERIFIED=""
if [ "$version" = 0 ] && [ "$core_num" = 0 ] && [ "$entries" -eq 0 ]; then
    # The driver zeroes the table at probe and writes its header only on
    # register_reset or a core_reg_num change, so a fresh boot reads 0 here.
    log_info "The CPUSS register dump table is still the zeroed probe-time table, nothing has configured it since boot"
    if [ "$(id -u)" -ne 0 ]; then
        CONFIG_UNVERIFIED="Initializing the CPUSS register dump table needs root, only its state was checked"
    elif sysfs_attr_write "$DEV/register_reset" 1 "$OUT_DIR/register-reset-init.err"; then
        version=$(crashdump_attr_read "$DEV/format_version" || printf 'unreadable\n')
        core_num=$(crashdump_attr_read "$DEV/core_reg_num" || printf 'unreadable\n')
        if [ "$version" = 2 ] && [ "$core_num" = 1 ]; then
            test_result_record PASS "register_reset initializes the CPUSS register dump table (format version 2, core_reg_num 1)"
        else
            test_result_record FAIL "register_reset left the CPUSS register dump table at format_version '$version', core_reg_num '$core_num', expected 2 and 1"
            CONFIG_UNVERIFIED="The CPUSS register dump table did not initialize, its configuration checks were not run"
        fi
    else
        test_result_record FAIL "register_reset rejected 1 on the zeroed CPUSS register dump table: $(cat "$OUT_DIR/register-reset-init.err")"
        CONFIG_UNVERIFIED="The CPUSS register dump table did not initialize, its configuration checks were not run"
    fi
else
    case "$version" in
        1|2) test_result_record PASS "CPUSS register dump format version $version" ;;
        *) test_result_record FAIL "CPUSS register dump format_version reports '$version' with core_reg_num '$core_num', expected 1 or 2 once the table is configured" ;;
    esac
    if [ "$(id -u)" -ne 0 ]; then
        CONFIG_UNVERIFIED="Configuring the CPUSS register dump list needs root, only its state was checked"
    elif [ "$entries" -ne 0 ] || [ "$core_num" != 1 ]; then
        CONFIG_UNVERIFIED="The CPUSS register dump list is already configured (core_reg_num=$core_num, $entries entries), it was left unchanged; reset it with 'echo 1 > $DEV/register_reset' to run the configuration checks"
    fi
fi
if [ -n "$CONFIG_UNVERIFIED" ]; then
    # A failure recorded above outranks the skipped configuration checks.
    if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
        log_skip "$CONFIG_UNVERIFIED"
        test_result_finish
    fi
    test_result_finish SKIP "$CONFIG_UNVERIFIED"
fi

# Malformed entries are rejected before the list changes. A delay entry has
# no register address, so the accepted entry reads no hardware at crash time.
for bad in "5 4 r" "4 0 r" "0 1 d 2" "0 1 x" "0 0x1000000 d"; do
    label=$(printf '%s' "$bad" | tr ' ' '_')
    if sysfs_attr_write "$DEV/register_config" "$bad" "$OUT_DIR/register-config-$label.err"; then
        REGISTER_RESET_PENDING=1
        test_result_record FAIL "register_config accepted the malformed entry '$bad'"
    else
        test_result_record PASS "register_config rejects '$bad' ($(cat "$OUT_DIR/register-config-$label.err"))"
    fi
done

REGISTER_RESET_PENDING=1
if sysfs_attr_write "$DEV/register_config" "0 1 d" "$OUT_DIR/register-config-add.err"; then
    cat "$DEV/register_config" >"$OUT_DIR/register-config-added.txt" 2>/dev/null
    if awk '/^system registers:/ { s = 1 } s && /^0x0, 0x1, d$/ { found = 1 } END { exit !found }' "$OUT_DIR/register-config-added.txt"; then
        test_result_record PASS "register_config accepts a system delay entry and lists it"
    else
        test_result_record FAIL "register_config accepted '0 1 d' but does not list it under system registers, see register-config-added.txt"
    fi
    if sysfs_attr_write "$DEV/core_reg_num" "$core_num" "$OUT_DIR/core-reg-num-locked.err"; then
        test_result_record FAIL "core_reg_num accepted a write while register entries exist"
    else
        test_result_record PASS "core_reg_num is locked while register entries exist ($(cat "$OUT_DIR/core-reg-num-locked.err"))"
    fi
else
    test_result_record FAIL "register_config rejected the valid entry '0 1 d': $(cat "$OUT_DIR/register-config-add.err")"
fi

if sysfs_attr_write "$DEV/register_reset" 0 "$OUT_DIR/register-reset-0.err"; then
    test_result_record FAIL "register_reset accepted 0, only 1 resets the list"
fi
if sysfs_attr_write "$DEV/register_reset" 1 "$OUT_DIR/register-reset.err"; then
    REGISTER_RESET_PENDING=0
    cat "$DEV/register_config" >"$OUT_DIR/register-config-reset.txt" 2>/dev/null
    if grep -q '^0x' "$OUT_DIR/register-config-reset.txt"; then
        test_result_record FAIL "register_reset left entries in the list, see register-config-reset.txt"
    elif ! sysfs_attr_write "$DEV/core_reg_num" "$core_num" "$OUT_DIR/core-reg-num-unlocked.err"; then
        test_result_record FAIL "core_reg_num is still locked after register_reset: $(cat "$OUT_DIR/core-reg-num-unlocked.err")"
    else
        test_result_record PASS "register_reset empties the list and unlocks core_reg_num"
    fi
else
    test_result_record FAIL "register_reset rejected 1: $(cat "$OUT_DIR/register-reset.err")"
fi

test_result_finish
