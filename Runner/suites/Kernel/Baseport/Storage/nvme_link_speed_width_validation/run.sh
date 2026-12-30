#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"

TESTNAME="nvme_link_speed_width_validation"
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# usage
# Print the supported options to stderr.
usage() {
    echo "Usage: $0 [-h|--help]" >&2
    echo " Checks that the PCIe link of every NVMe controller trained to the best speed" >&2
    echo " and width its upstream port and the drive both support. No option changes the checks." >&2
}

# parse_args <arguments...>
# Parse the command line before anything is read from the device.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            *)
                log_warn "Unknown option: $1"
                usage
                test_result_finish FAIL "$TESTNAME prerequisite or argument check failed, see preceding diagnostic"
                ;;
        esac
        shift
    done
}

parse_args "$@"

if ! CHECK_DEPS_RECOVER=0 CHECK_DEPS_NO_EXIT=1 \
    check_dependencies cat readlink awk tr mktemp date; then
    test_result_finish SKIP "Image lacks utilities required to read the PCIe link of NVMe controllers"
fi

# Applicability: a registered NVMe controller must exist. Runtime driver
# registration decides this, and nvme_detection_validation reports a controller
# that failed to probe.
log_info "Looking for NVMe controllers in /sys/class/nvme"
controllers=$(storage_nvme_list_controllers)
if [ -z "$controllers" ]; then
    test_result_finish SKIP "No NVMe controller found in /sys/class/nvme"
fi

# The disks that hold the root file system tell a boot NVMe from a secondary one.
log_info "Looking for the storage that holds /"
storage_target_describe / || true
root_disks="$STORAGE_PHYS_DISKS"

checked_count=0
other_count=0
for ctrl in $controllers; do
    ctrl_transport=$(sysfs_attr_read "/sys/class/nvme/$ctrl/transport") || ctrl_transport="unknown"

    # Only a PCIe controller has a PCIe link to check.
    if ! pci_dev=$(storage_nvme_pci_device "$ctrl"); then
        log_info "$ctrl: the transport is $ctrl_transport, not pcie, so there is no PCIe link to check"
        other_count=$((other_count + 1))
        continue
    fi
    checked_count=$((checked_count + 1))
    ctrl_role=$(storage_nvme_role "$ctrl" "$root_disks")
    log_info "$ctrl: role=$ctrl_role, PCI function ${pci_dev##*/}"

    pci_link_check "$pci_dev"
    link_rc=$?
    if [ "$link_rc" -eq 2 ]; then
        log_fail "$ctrl: $PCI_LINK_REASON"
        test_result_record FAIL "$ctrl ($ctrl_role) link attributes cannot be read, see the preceding diagnostic"
        continue
    fi

    if [ -n "$PCI_LINK_PORT" ]; then
        log_info "$ctrl: NVMe maximum $PCI_LINK_MAX_SPEED GT/s x$PCI_LINK_MAX_WIDTH, upstream port $PCI_LINK_PORT maximum $PCI_LINK_PORT_MAX_SPEED GT/s x$PCI_LINK_PORT_MAX_WIDTH"
    else
        log_info "$ctrl: NVMe maximum $PCI_LINK_MAX_SPEED GT/s x$PCI_LINK_MAX_WIDTH, the upstream port reports no maximum"
    fi
    log_info "$ctrl: link is $PCI_LINK_SPEED GT/s x$PCI_LINK_WIDTH, expected $PCI_LINK_EXPECTED_SPEED GT/s x$PCI_LINK_EXPECTED_WIDTH"

    if [ "$link_rc" -eq 0 ]; then
        test_result_record PASS "$ctrl ($ctrl_role) trained to $PCI_LINK_SPEED GT/s x$PCI_LINK_WIDTH"
    else
        log_fail "$ctrl: $PCI_LINK_REASON"
        test_result_record FAIL "$ctrl ($ctrl_role) link is below the expected speed or width, see the preceding diagnostic"
    fi
done

if [ "$checked_count" -eq 0 ]; then
    test_result_finish SKIP "No PCIe NVMe controller found ($other_count controller(s) on another transport)"
fi
log_info "Checked $checked_count PCIe NVMe controller(s)"

test_result_finish
