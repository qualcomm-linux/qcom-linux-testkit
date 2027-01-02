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

TESTNAME="nvme_detection_validation"
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# usage
# Print the supported options to stderr.
usage() {
    echo "Usage: $0 [-h|--help]" >&2
    echo " Checks every NVMe controller: it is live, its namespaces are registered," >&2
    echo " and the kernel log has no NVMe errors. No option changes the checks." >&2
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
    check_dependencies cat readlink grep tr mktemp date; then
    test_result_finish SKIP "Image lacks utilities required to inspect NVMe controllers"
fi

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"

# The kernel log is captured before anything can end the run. A controller that
# failed to probe leaves nothing in /sys/class/nvme, and must not be hidden as
# "no NVMe".
scan_dmesg_errors "$OUT_DIR/dmesg" 'nvme[a-z0-9_-]*' 'deferred probe|EPROBE_DEFER' || true

# Applicability: a registered NVMe controller must exist. Runtime driver
# registration decides this, not the filesystem type that holds the root partition.
log_info "Looking for NVMe controllers in /sys/class/nvme"
controllers=$(storage_nvme_list_controllers)
if [ -z "$controllers" ]; then
    if [ "$DMESG_ACCESS_STATUS" != "available" ]; then
        test_result_finish SKIP "No NVMe controller found in /sys/class/nvme, and the kernel log is unavailable (status $DMESG_ACCESS_STATUS), so a controller that failed to probe cannot be ruled out, see $DMESG_ACCESS_LOG"
    fi
    if [ -s "$OUT_DIR/dmesg/dmesg_errors.log" ]; then
        while IFS= read -r nvme_line; do
            log_fail "[dmesg] $nvme_line"
        done <"$OUT_DIR/dmesg/dmesg_errors.log"
        test_result_finish FAIL "No NVMe controller registered and NVMe kernel errors were captured, see $OUT_DIR/dmesg/dmesg_errors.log"
    fi
    test_result_finish SKIP "No NVMe controller found in /sys/class/nvme"
fi

# The disks that hold the root file system tell a boot NVMe from a secondary one.
log_info "Looking for the storage that holds /"
storage_target_describe / || true
root_disks="$STORAGE_PHYS_DISKS"
root_block="$STORAGE_BLOCK"
root_fs="$STORAGE_FS_TYPE"

nvme_cmdline=""
read -r nvme_cmdline 2>/dev/null </proc/cmdline || nvme_cmdline=""
root_arg=""
for nvme_word in $nvme_cmdline; do
    case "$nvme_word" in
        root=*)
            root_arg="$nvme_word"
            ;;
    esac
done

controller_count=0
for ctrl in $controllers; do
    controller_count=$((controller_count + 1))
    ctrl_dir="/sys/class/nvme/$ctrl"
    ctrl_ok=1

    ctrl_state=$(sysfs_attr_read "$ctrl_dir/state") || ctrl_state=""
    ctrl_transport=$(sysfs_attr_read "$ctrl_dir/transport") || ctrl_transport="unknown"
    ctrl_model=$(tr -s ' ' 2>/dev/null <"$ctrl_dir/model") || ctrl_model=""
    ctrl_model=${ctrl_model% }
    [ -n "$ctrl_model" ] || ctrl_model="unknown"
    ctrl_role=$(storage_nvme_role "$ctrl" "$root_disks")
    log_info "$ctrl: role=$ctrl_role, transport=$ctrl_transport, state=${ctrl_state:-unreadable}, model=$ctrl_model"

    # The kernel reports live once the controller is set up and serving I/O.
    if [ "$ctrl_state" != "live" ]; then
        log_fail "$ctrl: the controller state is '${ctrl_state:-unreadable}', expected live"
        ctrl_ok=0
    fi

    # A namespace is what the block layer exposes, so a controller without one
    # is detected but unusable.
    namespaces=$(storage_nvme_namespaces "$ctrl")
    if [ -z "$namespaces" ]; then
        log_fail "$ctrl: no namespace block device is registered"
        ctrl_ok=0
    fi

    for ns in $namespaces; do
        ns_partitions=$(storage_nvme_partitions "$ns" | tr '\n' ' ')
        ns_partitions=${ns_partitions% }
        log_info "$ns: partitions: ${ns_partitions:-none}"
        # The probe messages are evidence too, but the boot log can have
        # rotated on a long-running device, so sysfs stays authoritative.
        if [ "$DMESG_ACCESS_STATUS" = "available" ]; then
            if grep -qF "$ns" "$OUT_DIR/dmesg/dmesg_snapshot.log"; then
                log_info "$ns: found in the kernel log"
            else
                log_warn "$ns: not in the kernel log, the boot messages may have rotated, sysfs is authoritative"
            fi
        fi
    done

    if [ "$ctrl_role" = "boot" ]; then
        log_info "$ctrl: the root file system is on ${root_block:-unknown} ($root_fs), kernel command line ${root_arg:-without root=}"
    fi

    namespace_list=$(printf '%s' "$namespaces" | tr '\n' ' ')
    if [ "$ctrl_ok" -eq 1 ]; then
        test_result_record PASS "$ctrl ($ctrl_role) is live with namespace $namespace_list registered"
    else
        test_result_record FAIL "$ctrl ($ctrl_role) failed the detection checks, see the preceding diagnostics"
    fi
done
log_info "Checked $controller_count NVMe controller(s)"

# Errors since boot count: detection is a boot-time property, so there is no
# load phase to take a delta against.
if [ "$DMESG_ACCESS_STATUS" != "available" ]; then
    test_result_record FAIL "Kernel log unavailable (status $DMESG_ACCESS_STATUS), NVMe errors could not be checked, see $DMESG_ACCESS_LOG"
elif [ -s "$OUT_DIR/dmesg/dmesg_errors.log" ]; then
    while IFS= read -r nvme_line; do
        log_fail "[dmesg] $nvme_line"
    done <"$OUT_DIR/dmesg/dmesg_errors.log"
    test_result_record FAIL "NVMe kernel errors are present, see $OUT_DIR/dmesg/dmesg_errors.log"
fi

test_result_finish
