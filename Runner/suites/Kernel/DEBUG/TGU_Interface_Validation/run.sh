#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the Trigger Generation Unit (TGU) sysfs interface: every qcom,tgu
# node is bound to qcom-tgu, the dataset groups match the TGU ABI, dataset
# registers store and read back values and reject invalid input, and
# reset_tgu restores the documented defaults. The TGU stays disabled and its
# dataset is restored, so no trigger is programmed into hardware.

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

TESTNAME="TGU_Interface_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
RESTORE_DEV=""
RESTORE_FILE=""

usage() {
    cat <<USAGE
Usage: $0 [--help]

Checks every TGU described by the device tree: driver binding, dataset group
layout, dataset register store and read-back, invalid input rejection and
reset_tgu defaults. Needs root. A TGU that is already enabled is only
inspected. The dataset of each TGU is saved first and restored afterwards.
USAGE
}

cleanup() {
    if [ -n "$RESTORE_DEV" ] && [ -n "$RESTORE_FILE" ]; then
        tgu_dataset_restore "$RESTORE_DEV" "$RESTORE_FILE" >"$RESTORE_FILE.failed" ||
            log_warn "Could not restore the TGU dataset of ${RESTORE_DEV##*/}, see $RESTORE_FILE.failed"
    fi
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done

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
    test_result_finish SKIP "TGU dataset and reset writes need root"
fi

trap 'cleanup' EXIT
trap 'exit 130' INT TERM
mark=$(kernel_log_mark 2>/dev/null || true)
i=0
while IFS= read -r node; do
    i=$((i + 1))
    if ! dev=$(tgu_bound_device "$node"); then
        if [ -n "$dev" ]; then
            test_result_record FAIL "TGU ${dev##*/} is not bound to $TGU_DRIVER (driver: $(platform_device_driver_name "$dev" 2>/dev/null || echo none), CONFIG_QCOM_TGU=$tgu_cfg)"
        else
            test_result_record FAIL "No device was created for TGU node ${node##*/} (CONFIG_QCOM_TGU=$tgu_cfg)"
        fi
        continue
    fi
    name=${dev##*/}
    test_result_record PASS "TGU $name is bound to $TGU_DRIVER"

    missing=""
    for attr in enable_tgu reset_tgu; do
        [ -e "$dev/$attr" ] || missing="$missing $attr"
    done
    if [ -n "$missing" ]; then
        test_result_record FAIL "TGU $name lacks the control attribute(s)$missing"
        continue
    fi

    if layout=$(tgu_dataset_layout "$dev" 2>&1); then
        test_result_record PASS "TGU $name dataset layout: $(printf '%s\n' "$layout" | head -n 1)"
    else
        printf '%s\n' "$layout" >"$OUT_DIR/$name-layout.txt"
        test_result_record FAIL "TGU $name dataset layout violates the TGU ABI: $(printf '%s\n' "$layout" | grep '^problem:' | head -n 2 | sed 's/^problem: //' | tr '\n' ';' | sed 's/;$//'), see $name-layout.txt"
        continue
    fi

    state=$(cat "$dev/enable_tgu" 2>/dev/null || printf 'unreadable')
    case "$state" in
        0) ;;
        1)
            test_result_record SKIP "TGU $name is already enabled by another user, its dataset and reset were not exercised"
            continue
            ;;
        *)
            test_result_record FAIL "TGU $name enable_tgu reads '$state', expected 0 or 1"
            continue
            ;;
    esac

    saved="$OUT_DIR/$name-dataset.saved"
    if ! tgu_dataset_save "$dev" "$saved"; then
        test_result_record FAIL "Cannot read the dataset registers of TGU $name"
        continue
    fi
    RESTORE_DEV="$dev"
    RESTORE_FILE="$saved"

    # One register of every group kind, in the first and the last step.
    last=$(tgu_dataset_files "$dev" | awk -F/ '{ s = substr($1, 5) + 0; if (s > m) m = s } END { print m + 0 }')
    tgu_dataset_files "$dev" | awk -F/ -v last="$last" '
        { s = substr($1, 5) + 0; k = $1; sub(/^step[0-9]+_/, "", k) }
        (s == 0 || s == last) && !((s, k) in done) { done[s, k] = 1; print }
    ' >"$OUT_DIR/$name-sample.txt"
    rt_bad=""
    nsample=0
    while IFS= read -r rel; do
        nsample=$((nsample + 1))
        for val in 0x5a5a5a5a 0xa5a5a5a5 0x0; do
            if ! (printf '%s\n' "$val" >"$dev/$rel") 2>/dev/null; then
                rt_bad="$rt_bad $rel=$val:rejected"
                break
            fi
            got=$(cat "$dev/$rel" 2>/dev/null || printf 'unreadable')
            if [ "$got" != "$val" ]; then
                rt_bad="$rt_bad $rel=$val:read-$got"
                break
            fi
        done
        before=$(cat "$dev/$rel" 2>/dev/null)
        if sysfs_attr_write "$dev/$rel" "not-a-number" "$OUT_DIR/$name-write-error.txt" ||
           [ "$(cat "$dev/$rel" 2>/dev/null)" != "$before" ]; then
            rt_bad="$rt_bad $rel:accepted-invalid"
        fi
    done <"$OUT_DIR/$name-sample.txt"
    if [ -z "$rt_bad" ]; then
        test_result_record PASS "TGU $name stores and reads back values in $nsample dataset registers and rejects non-numeric input"
    else
        printf '%s\n' "${rt_bad# }" | tr ' ' '\n' >"$OUT_DIR/$name-dataset-errors.txt"
        test_result_record FAIL "TGU $name dataset registers misbehaved ($(awk 'END { print NR }' "$OUT_DIR/$name-dataset-errors.txt") total): $(head -n 3 "$OUT_DIR/$name-dataset-errors.txt" | tr '\n' ' ')see $name-dataset-errors.txt"
    fi

    rs_bad=""
    for val in 0 2; do
        sysfs_attr_write "$dev/reset_tgu" "$val" "$OUT_DIR/$name-write-error.txt" && rs_bad="$rs_bad accepted-$val"
    done
    printf '0x7\n' >"$dev/$(head -n 1 "$OUT_DIR/$name-sample.txt")" 2>/dev/null || true
    if ! (printf '1\n' >"$dev/reset_tgu") 2>/dev/null; then
        rs_bad="$rs_bad rejected-1"
    elif ! tgu_dataset_check_reset "$dev" >"$OUT_DIR/$name-reset.txt"; then
        rs_bad="$rs_bad $(head -n 2 "$OUT_DIR/$name-reset.txt" | tr '\n' ' ')"
    fi
    state=$(cat "$dev/enable_tgu" 2>/dev/null || printf 'unreadable')
    [ "$state" = 0 ] || rs_bad="$rs_bad enable_tgu=$state"
    if [ -z "$rs_bad" ]; then
        test_result_record PASS "TGU $name reset_tgu accepts only 1 and restores every register to its default (decode $TGU_CONDITION_DECODE_NOT, others 0x0)"
    else
        test_result_record FAIL "TGU $name reset_tgu misbehaved:$rs_bad"
    fi

    if tgu_dataset_restore "$dev" "$saved" >"$saved.failed"; then
        log_info "TGU $name dataset restored"
    else
        test_result_record FAIL "TGU $name dataset could not be restored: $(head -n 3 "$saved.failed" | tr '\n' ' ')"
    fi
    RESTORE_DEV=""
    RESTORE_FILE=""
done <"$OUT_DIR/tgu-nodes.txt"

if [ -n "$mark" ] && kernel_log_since "$mark" "$OUT_DIR/kernel-during-test.log"; then
    grep -iE '(qcom-tgu|[^a-z_]tgu[^a-z_])' "$OUT_DIR/kernel-during-test.log" | grep -iE 'fail|error|warn' >"$OUT_DIR/tgu-errors.log" || true
    kernel_log_filter_faults "$OUT_DIR/kernel-during-test.log" 'tgu' >"$OUT_DIR/kernel-faults.log" 2>/dev/null || true
    if [ -s "$OUT_DIR/tgu-errors.log" ] || [ -s "$OUT_DIR/kernel-faults.log" ]; then
        test_result_record FAIL "The kernel logged a TGU error or fault during the test: $(cat "$OUT_DIR/tgu-errors.log" "$OUT_DIR/kernel-faults.log" | head -n 1)"
    else
        test_result_record PASS "The kernel logged no TGU error or fault during the test"
    fi
else
    log_warn "The kernel log is unavailable, TGU kernel errors were not checked"
fi

test_result_finish
