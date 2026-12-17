#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate Trigger Generation Unit (TGU) enable and disable: enable_tgu turns
# the unit on and off with the reset (neutral) dataset, rejects a second
# enable, a second disable and values other than 0/1, holds a runtime PM
# reference only while enabled, lets exactly one of several concurrent
# enablers win, and survives repeated cycles without kernel errors.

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

TESTNAME="TGU_Enable_Disable_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CYCLES=20
WRITERS=4
ENABLED_DEV=""
RESTORE_DEV=""
RESTORE_FILE=""

usage() {
    cat <<USAGE
Usage: $0 [--cycles N] [--writers N] [--help]

Enables and disables every TGU described by the device tree after loading
the reset dataset, so the unit is programmed with neutral conditions. Needs
root. SKIPs when any TGU is already enabled by another user. The dataset of
each TGU is saved first and restored afterwards, and the TGU is left
disabled.

  --cycles N    enable/disable cycles per TGU (default: $CYCLES, 1-999)
  --writers N   concurrent enable writers (default: $WRITERS, 2-16)
USAGE
}

cleanup() {
    if [ -n "$ENABLED_DEV" ] && [ "$(cat "$ENABLED_DEV/enable_tgu" 2>/dev/null)" = 1 ]; then
        (printf '0\n' >"$ENABLED_DEV/enable_tgu") 2>/dev/null ||
            log_warn "Could not disable TGU ${ENABLED_DEV##*/}"
    fi
    if [ -n "$RESTORE_DEV" ] && [ -n "$RESTORE_FILE" ]; then
        tgu_dataset_restore "$RESTORE_DEV" "$RESTORE_FILE" >"$RESTORE_FILE.failed" ||
            log_warn "Could not restore the TGU dataset of ${RESTORE_DEV##*/}, see $RESTORE_FILE.failed"
    fi
}

# tgu_set <device> <0|1>: writes enable_tgu and checks the read-back.
tgu_set() {
    (printf '%s\n' "$2" >"$1/enable_tgu") 2>/dev/null || return 1
    [ "$(cat "$1/enable_tgu" 2>/dev/null)" = "$2" ]
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --cycles)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--cycles needs a value"
            CYCLES=$2
            shift 2
            ;;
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
case "$CYCLES" in
    [1-9]|[1-9][0-9]|[1-9][0-9][0-9]) ;;
    *) test_result_finish FAIL "--cycles must be 1..999, got '$CYCLES'" ;;
esac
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

tgu_cfg=$(kernel_config_state CONFIG_QCOM_TGU 2>/dev/null || printf 'unknown\n')
log_info "CONFIG_QCOM_TGU=$tgu_cfg"
dt_list_compatible_nodes qcom,tgu >"$OUT_DIR/tgu-nodes.txt" 2>/dev/null || true
if [ ! -s "$OUT_DIR/tgu-nodes.txt" ]; then
    test_result_finish SKIP "The runtime device tree describes no enabled qcom,tgu Trigger Generation Unit; on qcom-next the TGU nodes are only in the SoC *-staging.dtso overlays until the upstream TGU device tree patch is merged, so boot a -staging DTB configuration to run this test"
fi
if [ "$(id -u 2>/dev/null)" != 0 ]; then
    test_result_finish SKIP "Enabling a TGU needs root"
fi

: >"$OUT_DIR/tgu-devices.txt"
while IFS= read -r node; do
    if dev=$(tgu_bound_device "$node"); then
        printf '%s\n' "$dev" >>"$OUT_DIR/tgu-devices.txt"
    elif [ -n "$dev" ]; then
        test_result_record FAIL "TGU ${dev##*/} is not bound to $TGU_DRIVER (CONFIG_QCOM_TGU=$tgu_cfg), TGU_Interface_Validation reports the details"
    else
        test_result_record FAIL "No device was created for TGU node ${node##*/} (CONFIG_QCOM_TGU=$tgu_cfg)"
    fi
done <"$OUT_DIR/tgu-nodes.txt"
while IFS= read -r dev; do
    if [ "$(cat "$dev/enable_tgu" 2>/dev/null)" != 0 ]; then
        test_result_finish SKIP "TGU ${dev##*/} is already enabled or unreadable, so the TGUs are in use and were left untouched"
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
    if ! (printf '1\n' >"$dev/reset_tgu") 2>/dev/null; then
        test_result_record FAIL "TGU $name rejected reset_tgu, the neutral dataset cannot be loaded"
        continue
    fi
    rs0=$(cat "$dev/power/runtime_status" 2>/dev/null || true)
    log_info "TGU $name runtime PM status before enabling: ${rs0:-unexposed}"

    # Single enable and disable with the rejected transitions in between.
    ENABLED_DEV="$dev"
    bad=""
    if ! tgu_set "$dev" 1; then
        bad="$bad enable-failed"
    else
        if [ -n "$rs0" ]; then
            rs=$(cat "$dev/power/runtime_status" 2>/dev/null || true)
            [ "$rs" = active ] || bad="$bad runtime_status-$rs-while-enabled"
        fi
        sysfs_attr_write "$dev/enable_tgu" 1 "$OUT_DIR/$name-write-error.txt" && bad="$bad second-enable-accepted"
        sysfs_attr_write "$dev/enable_tgu" 2 "$OUT_DIR/$name-write-error.txt" && bad="$bad value-2-accepted"
        [ "$(cat "$dev/enable_tgu" 2>/dev/null)" = 1 ] || bad="$bad not-enabled-after-rejected-writes"
        tgu_set "$dev" 0 || bad="$bad disable-failed"
    fi
    sysfs_attr_write "$dev/enable_tgu" 0 "$OUT_DIR/$name-write-error.txt" && bad="$bad second-disable-accepted"
    # While disabled only the range check can reject 2; accepting it enables.
    sysfs_attr_write "$dev/enable_tgu" 2 "$OUT_DIR/$name-write-error.txt" && bad="$bad value-2-accepted-while-disabled"
    if [ "$(cat "$dev/enable_tgu" 2>/dev/null)" != 0 ]; then
        bad="$bad not-disabled"
        tgu_set "$dev" 0 || true
    fi
    if [ -z "$bad" ]; then
        test_result_record PASS "TGU $name enables and disables, and rejects a second enable, a second disable and the value 2 in either state"
    else
        test_result_record FAIL "TGU $name enable/disable misbehaved:$bad"
    fi
    if [ "$rs0" = suspended ]; then
        if rs=$(device_wait_runtime_status "$dev" suspended 5); then
            test_result_record PASS "TGU $name returned to runtime suspend after disable"
        else
            test_result_record FAIL "TGU $name stayed runtime '$rs' after disable, so enable_tgu leaked a runtime PM reference"
        fi
    fi

    # Concurrent enablers: the driver lock must let exactly one succeed.
    wdir="$OUT_DIR/$name-writers"
    mkdir -p "$wdir" || test_result_finish FAIL "Cannot create $wdir"
    w=0
    pids=""
    while [ "$w" -lt "$WRITERS" ]; do
        (
            if (printf '1\n' >"$dev/enable_tgu") 2>/dev/null; then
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
    for f in "$wdir"/writer-*.ok; do
        [ -e "$f" ] && won=$((won + 1))
    done
    state=$(cat "$dev/enable_tgu" 2>/dev/null || printf 'unreadable')
    cbad=""
    [ "$won" -eq 1 ] || cbad="$cbad $won-of-$WRITERS-enables-succeeded"
    [ "$state" = 1 ] || cbad="$cbad enable_tgu=$state"
    if [ "$state" = 1 ]; then
        tgu_set "$dev" 0 || cbad="$cbad disable-failed"
    fi
    sysfs_attr_write "$dev/enable_tgu" 0 "$OUT_DIR/$name-write-error.txt" && cbad="$cbad second-disable-accepted"
    if [ "$rs0" = suspended ] && ! rs=$(device_wait_runtime_status "$dev" suspended 5); then
        cbad="$cbad runtime-$rs-after-disable"
    fi
    if [ -z "$cbad" ]; then
        test_result_record PASS "Exactly one of $WRITERS concurrent enable_tgu writers succeeded on TGU $name, and one disable released it"
    else
        test_result_record FAIL "Concurrent enable on TGU $name misbehaved:$cbad"
    fi

    # Repeated cycles.
    n=0
    failed=0
    while [ "$n" -lt "$CYCLES" ]; do
        n=$((n + 1))
        if ! tgu_set "$dev" 1 || ! tgu_set "$dev" 0; then
            failed=$((failed + 1))
            printf 'cycle %s failed, enable_tgu=%s\n' "$n" "$(cat "$dev/enable_tgu" 2>/dev/null)" >>"$OUT_DIR/$name-cycles.log"
            if [ "$(cat "$dev/enable_tgu" 2>/dev/null)" = 1 ]; then
                tgu_set "$dev" 0 || true
            fi
        fi
    done
    if [ "$failed" -eq 0 ]; then
        test_result_record PASS "TGU $name completed $CYCLES enable/disable cycles"
    else
        test_result_record FAIL "TGU $name failed $failed of $CYCLES enable/disable cycles, see $name-cycles.log"
    fi
    ENABLED_DEV=""

    if tgu_dataset_restore "$dev" "$saved" >"$saved.failed"; then
        log_info "TGU $name dataset restored"
    else
        test_result_record FAIL "TGU $name dataset could not be restored: $(head -n 3 "$saved.failed" | tr '\n' ' ')"
    fi
    RESTORE_DEV=""
    RESTORE_FILE=""
done <"$OUT_DIR/tgu-devices.txt"

if [ -n "$mark" ] && kernel_log_since "$mark" "$OUT_DIR/kernel-during-test.log"; then
    grep -iE '(qcom-tgu|[^a-z_]tgu[^a-z_])' "$OUT_DIR/kernel-during-test.log" | grep -iE 'fail|error|warn' >"$OUT_DIR/tgu-errors.log" || true
    kernel_log_filter_faults "$OUT_DIR/kernel-during-test.log" 'tgu' >"$OUT_DIR/kernel-faults.log" 2>/dev/null || true
    if [ -s "$OUT_DIR/tgu-errors.log" ] || [ -s "$OUT_DIR/kernel-faults.log" ]; then
        test_result_record FAIL "The kernel logged a TGU error or fault while enabling and disabling: $(cat "$OUT_DIR/tgu-errors.log" "$OUT_DIR/kernel-faults.log" | head -n 1)"
    else
        test_result_record PASS "The kernel logged no TGU error or fault while enabling and disabling"
    fi
else
    log_warn "The kernel log is unavailable, TGU kernel errors were not checked"
fi

test_result_finish
