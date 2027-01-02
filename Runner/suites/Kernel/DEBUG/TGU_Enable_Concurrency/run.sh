#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate concurrent Trigger Generation Unit (TGU) enables: several
# processes write 1 to enable_tgu at once after the reset (neutral) dataset
# is loaded, the driver lock must let exactly one succeed, the unit must be
# enabled afterwards and one disable must release it and its runtime PM
# reference.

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

TESTNAME="TGU_Enable_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
ENABLED_DEV=""
RESTORE_DEV=""
RESTORE_FILE=""
WRITERS=4

usage() {
    cat <<USAGE
Usage: $0 [--writers N] [--help]

Starts N processes that write 1 to enable_tgu at once on every TGU described
by the device tree, after loading the reset dataset. Exactly one must
succeed. Needs root. SKIPs when any TGU is already enabled by another user.
The dataset of each TGU is saved first and restored afterwards, and the TGU
is left disabled.

  --writers N   concurrent enable writers (default: $WRITERS, 2-16)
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
        --writers)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--writers needs a value"
            WRITERS=$2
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
case "$WRITERS" in
    [2-9]|1[0-6]) ;;
    *) test_result_finish FAIL "--writers must be 2..16, got '$WRITERS'" ;;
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

    # Concurrent enablers: the driver lock must let exactly one succeed.
    ENABLED_DEV="$dev"
    wdir="$OUT_DIR/$name-writers"
    mkdir -p "$wdir" || test_result_finish FAIL "Cannot create $wdir"
    log_info "TGU $name: $WRITERS processes write 1 to enable_tgu at once"
    w=0
    pids=""
    while [ "$w" -lt "$WRITERS" ]; do
        (
            if (printf '1\n' >"$dev/enable_tgu") 2>"$wdir/writer-$w.err"; then
                : >"$wdir/writer-$w.ok"
            fi
        ) &
        pids="$pids $!"
        w=$((w + 1))
    done
    for pid in $pids; do
        wait "$pid" || true
    done
    won=0
    w=0
    while [ "$w" -lt "$WRITERS" ]; do
        if [ -e "$wdir/writer-$w.ok" ]; then
            won=$((won + 1))
            log_info "TGU $name writer $w: enable accepted"
        else
            log_info "TGU $name writer $w: rejected ($(tr '\n' ' ' <"$wdir/writer-$w.err" 2>/dev/null))"
        fi
        w=$((w + 1))
    done
    state=$(cat "$dev/enable_tgu" 2>/dev/null || printf 'unreadable')
    cbad=""
    [ "$won" -eq 1 ] || cbad="$cbad $won-of-$WRITERS-enables-succeeded"
    [ "$state" = 1 ] || cbad="$cbad enable_tgu=$state"
    if [ "$state" = 1 ]; then
        tgu_enable_set "$dev" 0 || cbad="$cbad disable-failed"
    fi
    sysfs_attr_write_logged "$dev/enable_tgu" 0 "$OUT_DIR/$name-write-error.txt" && cbad="$cbad second-disable-accepted"
    if [ "$rs0" = suspended ] && ! rs=$(sysfs_attr_wait_value "$dev/power/runtime_status" suspended 5000); then
        cbad="$cbad runtime-$rs-after-disable"
    fi
    ENABLED_DEV=""
    if [ -z "$cbad" ]; then
        test_result_record PASS "Exactly one of $WRITERS concurrent enable_tgu writers succeeded on TGU $name, and one disable released it"
    else
        test_result_record FAIL "Concurrent enable on TGU $name misbehaved:$cbad"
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
        test_result_record FAIL "The kernel logged a TGU error or fault during the concurrent enables: $TGU_REASON"
    else
        test_result_record PASS "The kernel logged no TGU error or fault during the concurrent enables"
    fi
else
    log_warn "The kernel log is unavailable, TGU kernel errors were not checked"
fi

test_result_finish
