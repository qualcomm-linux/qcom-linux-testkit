#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#

# ---------- Repo env + helpers ----------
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

# Temporary debug experiment, not a product test: an inventory for the
# burst-reset arms, opening no codec session. PASS means it was printed.
TESTNAME="Debug_Vidc_Burst_Inventory"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

log_info "kernel=$(uname -r) cmdline=[$(cat /proc/cmdline)]"
log_info "printk=[$(tr -s '\t ' ' ' </proc/sys/kernel/printk)]"
for vp in /sys/module/*/parameters/msm_vidc_debug /sys/module/*/parameters/msm_fw_debug /sys/module/*/parameters/msm_vidc_fw_dump; do
    [ -r "$vp" ] && log_info "param $vp=$(cat "$vp")"
done
if ! mountpoint -q /sys/kernel/debug 2>/dev/null; then
    mount -t debugfs debugfs /sys/kernel/debug 2>/dev/null || true
fi
for d in /sys/kernel/debug/msm_vidc /sys/kernel/debug/msm_vidc/core; do
    dbg_list=""
    for dbg_e in "$d"/*; do
        [ -e "$dbg_e" ] && dbg_list="$dbg_list ${dbg_e##*/}"
    done
    log_info "debugfs $d:${dbg_list:- none}"
done
for f in /sys/kernel/debug/msm_vidc/*; do
    [ -f "$f" ] && [ -r "$f" ] && log_info "debugfs $f=$(head -c 200 "$f" 2>/dev/null | tr '\n' ' ')"
done
log_file_with_label "CORE-INFO" /sys/kernel/debug/msm_vidc/core/info 10
dmesg 2>/dev/null | grep -E 'Gunyah|gunyah|started at EL|Hypervisor|qcom_scm|msm_vidc.*(probe|QC_IMAGE)' | head -n 30 >"$PWD/inventory.kernel" || true
log_info "[KSCAN] source=dmesg window=boot filter=/Gunyah|gunyah|started at EL|Hypervisor|qcom_scm|msm_vidc probe|QC_IMAGE/ lines=$(wc -l <"$PWD/inventory.kernel") (first 30, none treated as benign or counted: inventory only)"
log_file_with_label "BOOT-MODE" "$PWD/inventory.kernel" 30
for n in /sys/class/video4linux/video*; do
    [ -e "$n" ] || continue
    log_info "node /dev/${n##*/} name=[$(cat "$n/name" 2>/dev/null)] driver=$(basename "$(readlink -f "$n/device/driver" 2>/dev/null)")"
done
test_result_finish PASS "inventory printed (not a verdict on the code under test)"
