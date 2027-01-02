#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the reboot-mode providers: every enabled device-tree node that
# declares reboot modes (mode-<name> properties, such as nvmem-reboot-mode on
# the PMIC SDAM or qcom-pon) has a bound driver, and that driver registered
# each declared mode with the reboot-mode core, so "reboot <mode>" requests
# reach the boot firmware. Nothing is rebooted.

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
. "$TOOLS/lib_reboot_cycle.sh"

TESTNAME="Reboot_Mode_Provider_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

usage() {
    cat <<EOF
Usage: $0 [--help]

Checks the reboot-mode providers described by the running device tree.
EOF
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

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr grep find sort; then
    test_result_finish SKIP "Image-provided utilities for reboot-mode validation are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

for dev in /sys/class/reboot-mode/*; do
    [ -r "$dev/reboot_modes" ] || continue
    # reboot_modes reports ENODATA when the provider registered no mode.
    printf '%s: %s\n' "${dev##*/}" "$(cat "$dev/reboot_modes" 2>/dev/null || printf '(no modes)')"
done >"$OUT_DIR/reboot-mode-class.txt"
log_info "Registered reboot-mode providers: $(tr '\n' ';' <"$OUT_DIR/reboot-mode-class.txt")"

if ! nodes=$(reboot_mode_dt_nodes); then
    test_result_finish SKIP "The running device tree declares no reboot modes (no enabled node with mode-<name> properties), so reboot mode requests such as 'reboot bootloader' are not passed to the boot firmware on this target"
fi
printf '%s\n' "$nodes" >"$OUT_DIR/reboot-mode-dt-nodes.txt"

class_present=0
[ -d /sys/class/reboot-mode ] && class_present=1
dmesg >"$OUT_DIR/kernel.log" 2>/dev/null || : >"$OUT_DIR/kernel.log"

for node in $nodes; do
    name=${node##*/}
    compat=$(dt_property_text "$node" compatible 2>/dev/null || true)
    # The PSCI reboot-mode node has no compatible of its own.
    label=$name
    [ -z "$compat" ] || label="$name (compatible '$compat')"
    modes=$(reboot_mode_dt_names "$node" | tr '\n' ' ')
    modes=${modes% }
    log_info "[DT] $node: ${compat:-no compatible}, modes: $modes"
    # find_device_for_dt_node lists bound devices first.
    if ! dev=$(find_device_for_dt_node "$node" | head -n 1) || [ -z "$dev" ]; then
        test_result_record FAIL "$label declares reboot modes ($modes) but no device was created for it, check that its driver is enabled"
        continue
    fi
    if ! drv=$(platform_device_driver_name "$dev"); then
        test_result_record FAIL "${dev##*/} for $label declares reboot modes ($modes) but no driver is bound, its reboot mode requests are dropped: $(reboot_mode_unbound_reason "$dev" "$OUT_DIR/kernel.log")"
        continue
    fi
    test_result_record PASS "${dev##*/} is bound to $drv"
    if [ "$class_present" -eq 0 ]; then
        log_info "This kernel has no /sys/class/reboot-mode, the registered modes of $drv were not listed"
        continue
    fi
    if ! registered=$(reboot_mode_class_modes "$drv"); then
        test_result_record FAIL "$drv is bound but registered no reboot-mode device in /sys/class/reboot-mode, 'reboot <mode>' requests are not handled"
        continue
    fi
    missing=""
    for mode in $modes; do
        printf '%s\n' "$registered" | grep -qx -- "$mode" || missing="$missing $mode"
    done
    if [ -n "$missing" ]; then
        test_result_record FAIL "$drv did not register the declared mode(s)${missing}; registered: $(printf '%s\n' "$registered" | tr '\n' ' ')"
    else
        test_result_record PASS "$drv registered every declared mode: $modes"
    fi
done

test_result_finish
