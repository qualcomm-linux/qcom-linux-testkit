#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the Qualcomm Secure Channel Manager (qcom_scm) driver: the enabled
# qcom,scm firmware node is bound to qcom_scm, the boot negotiated an SCM
# calling convention, the waitqueue interrupt is registered when the device
# tree describes one, and the driver logged no probe or initialization error.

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

TESTNAME="QCOM_SCM_Driver_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

usage() {
    cat <<USAGE
Usage: $0 [--help]

Validates that the qcom_scm driver probed the qcom,scm firmware node, that
the boot negotiated an SCM calling convention and that the driver reported
no probe or initialization error.
USAGE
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

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed cat readlink head; then
    test_result_finish SKIP "Image-provided utilities for SCM driver validation are unavailable (awk grep sed cat readlink head)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

scm_cfg=$(kernel_config_state CONFIG_QCOM_SCM 2>/dev/null || printf 'unknown\n')
log_info "CONFIG_QCOM_SCM=$scm_cfg"

dt_list_compatible_nodes qcom,scm >"$OUT_DIR/scm-nodes.txt" 2>/dev/null || true
node=$(head -n 1 "$OUT_DIR/scm-nodes.txt")
if [ -z "$node" ]; then
    test_result_finish SKIP "The runtime device tree has no enabled qcom,scm firmware node, so this target has no Qualcomm SCM interface to validate"
fi
compat=$(dt_property_text "$node" compatible 2>/dev/null || true)
log_info "SCM node ${node#"$(dt_runtime_root 2>/dev/null)"}: compatible $compat"

dev=""
for candidate in $(find_device_for_dt_node "$node" 2>/dev/null); do
    if [ "$(platform_device_driver_name "$candidate" 2>/dev/null)" = qcom_scm ]; then
        dev=$candidate
        break
    fi
done
if [ -z "$dev" ]; then
    test_result_finish FAIL "The enabled qcom,scm node ($compat) is not bound to the qcom_scm driver (CONFIG_QCOM_SCM=$scm_cfg), SCM calls into TrustZone are unavailable; check the kernel log for a qcom_scm probe failure or deferral"
fi
test_result_record PASS "qcom,scm node is bound to qcom_scm as ${dev##*/}"

boot_log="$OUT_DIR/boot-kernel.log"
kernel_boot_log_capture "$boot_log"
boot_rc=$?
if [ "$boot_rc" -eq 0 ]; then
    convention=$(sed -n 's/.*qcom_scm: convention: //p' "$boot_log" | head -n 1)
    if [ -n "$convention" ]; then
        test_result_record PASS "The boot negotiated the SCM calling convention: $convention"
    else
        test_result_record FAIL "The boot log has no 'qcom_scm: convention:' line, so qcom_scm never queried TrustZone for a calling convention; SCM calls cannot have been made"
    fi
else
    log_warn "The kernel log no longer reaches early boot, the SCM calling convention and probe messages were not checked"
fi

# Probe and initialization errors, from qcom_scm_probe() and the QSEECOM and
# QTEE child setup it performs.
if [ -s "$boot_log" ]; then
    scm_err=0
    qcom_scm_log_errors "$boot_log" "$OUT_DIR/scm-errors.log" || scm_err=1
    if [ -s "$OUT_DIR/scm-errors.log.efivars-busy" ]; then
        log_warn "A uefisecapp client lost the efivars registration to another provider (-EBUSY), which keeps serving EFI variables: $(head -n 1 "$OUT_DIR/scm-errors.log.efivars-busy" | sed 's/^\[[^]]*\] *//')"
    fi
    if [ "$scm_err" -eq 0 ]; then
        test_result_record FAIL "qcom_scm logged an error in this boot: $(head -n 1 "$OUT_DIR/scm-errors.log" | sed 's/^\[[^]]*\] *//'), see scm-errors.log"
    else
        test_result_record PASS "qcom_scm logged no probe, download mode, QSEECOM or QTEE error in this boot"
    fi
fi

# The waitqueue interrupt lets TrustZone park a busy call and wake it. The
# driver takes it from firmware or the DT interrupt and requests it as
# "qcom-scm".
if grep -q 'qcom-scm' /proc/interrupts 2>/dev/null; then
    test_result_record PASS "The SCM waitqueue interrupt is registered: $(grep 'qcom-scm' /proc/interrupts | awk '{ print $1 }' | head -n 1 | tr -d ':')"
elif [ -e "$node/interrupts" ] || [ -e "$node/interrupts-extended" ]; then
    test_result_record FAIL "The qcom,scm node describes an interrupt but /proc/interrupts has no qcom-scm entry, so TrustZone cannot wake calls parked on the SCM waitqueue"
else
    log_info "Neither the firmware nor the device tree provides an SCM waitqueue interrupt, busy calls are retried instead"
fi

if [ -d /sys/module/qcom_scm/parameters ]; then
    for param in /sys/module/qcom_scm/parameters/*; do
        [ -r "$param" ] || continue
        printf '%s=%s\n' "${param##*/}" "$(cat "$param" 2>/dev/null)"
    done >"$OUT_DIR/parameters.txt"
    log_info "qcom_scm parameters: $(tr '\n' ' ' <"$OUT_DIR/parameters.txt")"
fi

test_result_finish
