#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate repeated Trigger Generation Unit (TGU) enable and disable cycles:
# after the reset (neutral) dataset is loaded, every cycle must enable and
# disable the unit with the read-back matching, the unit must return to
# runtime suspend afterwards, and the kernel must log no TGU error.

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
. "$TOOLS/coresight_common.sh"

TESTNAME="TGU_Enable_Disable_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
ENABLED_DEV=""
RESTORE_DEV=""
RESTORE_FILE=""
CYCLES=20

usage() {
    cat <<USAGE
Usage: $0 [--cycles N] [--help]

Enables and disables every TGU described by the device tree N times after
loading the reset dataset. Needs root. SKIPs when any TGU is already enabled
by another user. The dataset of each TGU is saved first and restored
afterwards, and the TGU is left disabled.

  --cycles N    enable/disable cycles per TGU (default: $CYCLES, 1-999)
USAGE
}

cleanup() {
    if [ -n "$ENABLED_DEV" ] && [ "$(cat "$ENABLED_DEV/enable_tgu" 2>/dev/null)" = 1 ]; then
        tgu_enable_set "$ENABLED_DEV" 0 || log_warn "Could not disable TGU ${ENABLED_DEV##*/}"
    fi
    if [ -n "$RESTORE_DEV" ] && [ -n "$RESTORE_FILE" ]; then
        tgu_dataset_restore "$RESTORE_DEV" "$RESTORE_FILE" >"$RESTORE_FILE.failed" ||
            log_warn "Could not restore the TGU dataset of ${RESTORE_DEV##*/}: $(head -n 3 "$RESTORE_FILE.failed" | tr '\n' ' ')"
    fi
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --cycles)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--cycles needs a value"
            CYCLES=$2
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
case "$CYCLES" in
    [1-9]|[1-9][0-9]|[1-9][0-9][0-9]) ;;
    *) test_result_finish FAIL "--cycles must be 1..999, got '$CYCLES'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep cat readlink head; then
    test_result_finish SKIP "Image-provided utilities for TGU validation are unavailable (awk grep cat readlink head)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
ensure_reasonable_clock || log_warn "System clock could not be seeded, console timestamps may be wrong"
wait_for_time_sync || log_warn "System clock is not synchronized"

tgu_select_devices "$OUT_DIR"
case $? in
    0) ;;
    2) test_result_finish SKIP "$TGU_REASON" ;;
    *) test_result_finish FAIL "Cannot write the TGU device lists under $OUT_DIR" ;;
esac
if [ "$(id -u 2>/dev/null)" != 0 ]; then
    test_result_finish SKIP "Enabling a TGU needs root"
fi
while read -r kind what; do
    case "$kind" in
        unbound) test_result_record FAIL "TGU ${what##*/} is not bound to $TGU_DRIVER (CONFIG_QCOM_TGU=$TGU_CONFIG), TGU_Interface_Validation reports the details" ;;
        *) test_result_record FAIL "No device was created for TGU node ${what##*/} (CONFIG_QCOM_TGU=$TGU_CONFIG)" ;;
    esac
done <"$OUT_DIR/tgu-unbound.txt"
while IFS= read -r dev; do
    if [ "$(cat "$dev/enable_tgu" 2>/dev/null)" != 0 ]; then
        test_result_finish SKIP "TGU ${dev##*/} is already enabled or unreadable (enable_tgu '$(cat "$dev/enable_tgu" 2>/dev/null)'), so the TGUs are in use and were left untouched"
    fi
done <"$OUT_DIR/tgu-devices.txt"

trap 'cleanup' EXIT
trap 'exit 130' INT TERM
mark=$(kernel_log_mark 2>/dev/null || true)
while IFS= read -r dev; do
    name=${dev##*/}
    saved="$OUT_DIR/$name-dataset.saved"
    if ! tgu_dataset_save "$dev" "$saved"; then
        test_result_record FAIL "Cannot read the dataset registers of TGU $name"
        continue
    fi
    RESTORE_DEV="$dev"
    RESTORE_FILE="$saved"
    if ! sysfs_attr_write_logged "$dev/reset_tgu" 1 "$OUT_DIR/$name-write-error.txt"; then
        test_result_record FAIL "TGU $name rejected reset_tgu, the neutral dataset cannot be loaded"
        continue
    fi
    rs0=$(cat "$dev/power/runtime_status" 2>/dev/null || true)
    log_info "TGU $name runtime PM status before enabling: ${rs0:-unexposed}"

    # Repeated cycles.
    ENABLED_DEV="$dev"
    : >"$OUT_DIR/$name-cycles.log"
    start=$(get_monotonic_seconds)
    n=0
    failed=0
    while [ "$n" -lt "$CYCLES" ]; do
        n=$((n + 1))
        if ! tgu_enable_set "$dev" 1 || ! tgu_enable_set "$dev" 0; then
            failed=$((failed + 1))
            printf 'cycle %s failed, enable_tgu=%s\n' "$n" "$(cat "$dev/enable_tgu" 2>/dev/null)" >>"$OUT_DIR/$name-cycles.log"
            if [ "$(cat "$dev/enable_tgu" 2>/dev/null)" = 1 ]; then
                tgu_enable_set "$dev" 0 || true
            fi
        fi
    done
    ENABLED_DEV=""
    log_info "TGU $name: $CYCLES enable/disable cycles in $(($(get_monotonic_seconds) - start)) s, $failed failed"
    if [ "$failed" -eq 0 ]; then
        test_result_record PASS "TGU $name completed $CYCLES enable/disable cycles"
    else
        log_file_with_label "$name-cycles" "$OUT_DIR/$name-cycles.log" 20
        test_result_record FAIL "TGU $name failed $failed of $CYCLES enable/disable cycles, first: $(head -n 1 "$OUT_DIR/$name-cycles.log")"
    fi
    if [ "$rs0" = suspended ]; then
        if rs=$(sysfs_attr_wait_value "$dev/power/runtime_status" suspended 5000); then
            test_result_record PASS "TGU $name returned to runtime suspend after $CYCLES cycles"
        else
            test_result_record FAIL "TGU $name stayed runtime '$rs' after $CYCLES cycles, so the cycles leaked a runtime PM reference"
        fi
    fi

    if tgu_dataset_restore "$dev" "$saved" >"$saved.failed"; then
        log_info "TGU $name dataset restored"
    else
        test_result_record FAIL "TGU $name dataset could not be restored: $(head -n 3 "$saved.failed" | tr '\n' ' ')"
    fi
    RESTORE_DEV=""
    RESTORE_FILE=""
done <"$OUT_DIR/tgu-devices.txt"

if [ -n "$mark" ] && kernel_log_since "$mark" "$OUT_DIR/kernel-during-test.log"; then
    if tgu_kernel_errors "$OUT_DIR/kernel-during-test.log" "$OUT_DIR"; then
        test_result_record FAIL "The kernel logged a TGU error or fault during the enable/disable cycles: $TGU_REASON"
    else
        test_result_record PASS "The kernel logged no TGU error or fault during the enable/disable cycles"
    fi
else
    log_warn "The kernel log is unavailable, TGU kernel errors were not checked"
fi

test_result_finish
