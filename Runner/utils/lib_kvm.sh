#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Common KVM/virtualization validation helpers.
#
# This library must be sourced after functestlib.sh.
#
# Reuse from functestlib.sh:
# log_info/log_pass/log_fail/log_skip/log_warn
# check_dependencies
# check_kernel_config
# scan_dmesg_errors
# get_kernel_log
# detect_platform
# get_remoteproc_by_firmware, when available
#
# Return-code convention:
# 0 = validation passed / evidence found
# 1 = validation failed
# 2 = validation not applicable or dependency missing; caller should SKIP

# Validate /dev/kvm presence, type, and access permissions.
#
# Returns:
# 0 if /dev/kvm is present, character device, readable, and writable
# 1 if /dev/kvm exists but is not usable
# 2 if /dev/kvm is not present
kvm_check_device_node() {
    if [ ! -e /dev/kvm ]; then
        log_skip "/dev/kvm is not present"
        return 2
    fi

    if [ ! -c /dev/kvm ]; then
        log_fail "/dev/kvm exists but is not a character device"
        return 1
    fi

    if [ ! -r /dev/kvm ]; then
        log_fail "/dev/kvm exists but is not readable"
        return 1
    fi

    if [ ! -w /dev/kvm ]; then
        log_fail "/dev/kvm exists but is not writable"
        return 1
    fi

    log_pass "/dev/kvm is present and accessible"
    return 0
}

# kvm_device_state [device]
# Print the state of the KVM device node without logging a verdict: absent
# (no character device), present (a character device that does not open
# read/write for this uid) or usable (it opens read/write). Default device:
# /dev/kvm. Returns 0.
kvm_device_state() {
    kds_dev=${1:-/dev/kvm}
    if [ ! -c "$kds_dev" ]; then
        printf 'absent\n'
        return 0
    fi
    # In a subshell: a failed redirection on a special builtin ends the shell.
    if (: <>"$kds_dev") 2>/dev/null; then
        printf 'usable\n'
    else
        printf 'present\n'
    fi
    return 0
}

# kvm_boot_init_mode <kvm-init-line>
# Map the "... mode initialized successfully" line printed by kvm_arm_init()
# (arch/arm64/kvm/arm.c: "%s%sVHE%s mode initialized successfully", with the
# "Protected "/"Hyp " prefix, the "h"/"n" VHE variant and an optional "+NV2"
# suffix) to protected, hvhe, nvhe or vhe. Returns 1 for any other line.
kvm_boot_init_mode() {
    case "$1" in
        *"]: Protected "*"VHE"*) printf 'protected\n' ;;
        *"]: Hyp hVHE"*) printf 'hvhe\n' ;;
        *"]: Hyp nVHE"*) printf 'nvhe\n' ;;
        *"]: VHE"*) printf 'vhe\n' ;;
        *) return 1 ;;
    esac
    return 0
}

# kvm_log_error_split <kvm-log> <init-pid> <init-errors-out> <other-errors-out>
# Split the error lines of a file of "kvm [PID]: " kernel lines by the pid
# the message was logged from. kvm_info()/kvm_err() print task_pid_nr(current)
# (include/linux/kvm_host.h), so kvm_arm_init() and its init_hyp_mode() errors
# carry the pid of the init line, while errors logged later by a VMM (guest
# runs of other suites in the same boot) carry that VMM's pid. An error line
# carries one of the kvm_err() wordings of the init path: error, fail,
# invalid, cannot, unable, can't, "no vgic" (kvm_vgic_hyp_init() logs "No
# vgic maintenance irq" and KVM then comes up without an in-kernel vGIC;
# vgic_v2_probe() logs "GICH not present in the firmware table" the same
# way; vgic_v5_probe() logs "GICv5 LPI domain unavailable"), "giving up",
# "requires " or "Undefined " (the feature-map sanity check). Benign init
# lines such as "GICv3: no GICV resource entry" or "GICv4 support disabled"
# do not match. Prints the scan parameters, every error line with the rule
# that placed it and a summary to stdout.
# Returns 0, or 1 when the log cannot be read.
kvm_log_error_split() {
    kles_log=$1
    kles_pid=$2
    : >"$3" || return 1
    : >"$4" || return 1
    [ -r "$kles_log" ] || return 1
    kles_re='kvm \[[0-9]+\]: .*([Ee]rror|[Ff]ail|[Ii]nvalid|[Cc]annot|[Uu]nable|[Cc]an.t|[Nn]o vgic|GICH not present|[Uu]navailable|giving up|requires |[Uu]ndefined )'
    kles_read=$(grep -c . "$kles_log")
    log_info "KVM error scan: source=$kles_log lines=$kles_read regex='$kles_re' window=lines logged by pid $kles_pid (kvm_arm_init)"
    grep -E "$kles_re" "$kles_log" | while IFS= read -r kles_line; do
        kles_lpid=$(printf '%s\n' "$kles_line" | sed -n 's/.*kvm \[\([0-9][0-9]*\)\]: .*/\1/p')
        if [ "$kles_lpid" = "$kles_pid" ]; then
            printf '%s\n' "$kles_line" >>"$3"
            log_info "KVM error scan: counted (init pid $kles_pid): $kles_line"
        else
            printf '%s\n' "$kles_line" >>"$4"
            log_info "KVM error scan: not counted (pid $kles_lpid is not the init pid): $kles_line"
        fi
    done
    log_info "KVM error scan: lines read=$kles_read error lines=$(grep -Ec "$kles_re" "$kles_log") counted (init)=$(grep -c . "$3") not init=$(grep -c . "$4")"
    return 0
}

# Validate the KVM userspace API through /dev/kvm ioctl calls.
#
# Checks:
# - open("/dev/kvm") succeeds
# - KVM_GET_API_VERSION returns 12
# - KVM_CREATE_VM succeeds
#
# Notes:
# Uses python3 to avoid requiring a compiled helper binary on target.
#
# Returns:
# 0 if KVM API validation passes
# 1 if /dev/kvm API validation fails
# 2 if python3 is unavailable
kvm_check_api_version() {
    if ! command -v python3 >/dev/null 2>&1; then
        log_skip "python3 is not available; cannot run /dev/kvm ioctl API check"
        return 2
    fi

    run_with_bounded_timeout 10 python3 - <<'PY'
import fcntl
import os
import sys

KVM_GET_API_VERSION = 0xAE00
KVM_CREATE_VM = 0xAE01
EXPECTED_API = 12

try:
    fd = os.open("/dev/kvm", os.O_RDWR | getattr(os, "O_CLOEXEC", 0))
except OSError as exc:
    print("open(/dev/kvm) failed: %s" % exc)
    sys.exit(1)

try:
    api = fcntl.ioctl(fd, KVM_GET_API_VERSION, 0)
except OSError as exc:
    print("KVM_GET_API_VERSION failed: %s" % exc)
    os.close(fd)
    sys.exit(1)

if api != EXPECTED_API:
    print("Unexpected KVM API version: got=%s expected=%s" % (api, EXPECTED_API))
    os.close(fd)
    sys.exit(1)

try:
    vmfd = fcntl.ioctl(fd, KVM_CREATE_VM, 0)
except OSError as exc:
    print("KVM_CREATE_VM failed: %s" % exc)
    os.close(fd)
    sys.exit(1)

try:
    os.close(vmfd)
except OSError:
    pass

os.close(fd)
print("KVM API check passed: KVM_GET_API_VERSION=%s KVM_CREATE_VM=ok" % api)
sys.exit(0)
PY
    rc=$?

    if [ "$rc" -eq 0 ]; then
        log_pass "/dev/kvm ioctl API validation passed"
        return 0
    fi

    log_fail "/dev/kvm ioctl API validation failed"
    return 1
}

# Scan kernel logs for fatal KVM/EL2/HYP/GIC virtualization errors.
#
# Args:
# $1 - output directory where dmesg logs should be collected
# $2 - optional allow-unavailable, only for preflight when /dev/kvm is absent
#
# Behavior:
# Uses scan_dmesg_errors from functestlib.sh when available.
# Reuses captured snapshot and retained fault blocks for this operation.
#
# Returns:
# 0 if no fatal error is detected
# 1 if fatal KVM/EL2-related messages are detected
kvm_check_boot_dmesg_errors() {
    kvm_log_dir="$1"
    if [ "${KVM_CAPTURED_DIR:-}" != "$kvm_log_dir" ]; then
        scan_dmesg_errors "$kvm_log_dir" 'kvm|hyp|el2|vgic|gicv' \
            'dummy regulator|probe deferred|using dummy regulator|EEXIST' || true
        KVM_CAPTURED_DIR="$kvm_log_dir"
    fi
    if [ "${DMESG_ACCESS_STATUS:-unknown}" != available ]; then
        log_warn "KVM kernel log access: ${DMESG_ACCESS_STATUS:-unknown}, see $kvm_log_dir"
    fi
    # The generic error filter does not include all HYP availability messages.
    grep -Ei '(^|[^[:alnum:]_])(kvm|hyp|el2|vgic|gicv)([^[:alnum:]_]|$)' "$kvm_log_dir/dmesg_snapshot.log" \
        | grep -vE 'Kernel command line:|Command line:' >"$kvm_log_dir/kvm_dmesg.log" 2>/dev/null || true
    cp "$kvm_log_dir/dmesg_errors.log" "$kvm_log_dir/kvm_errors.log" || return 1
    grep -Ei '(^|[^[:alnum:]_])(failed|failure|error|unavailable|panic|BUG|Oops)([^[:alnum:]_]|$)|not available|not in hyp|(^|:)[[:space:]]*KVM[[:space:]]+(is[[:space:]]+)?disabled' \
        "$kvm_log_dir/kvm_dmesg.log" >>"$kvm_log_dir/kvm_errors.log" || true
    # arm_arch_timer reports a timer node without the EL2 virtual timer PPI as
    # a firmware bug and falls back to the EL2 physical timer
    # (arch_timer_select_ppi). KVM still initializes and guests keep the EL1
    # virtual timer, so this is a DT gap to report, not a KVM fault.
    kvm_timer_note='arch_timer: \[Firmware Bug\]: VHE-capable CPU without EL2 virtual timer interrupt'
    if grep -Eq "$kvm_timer_note" "$kvm_log_dir/kvm_errors.log"; then
        grep -E "$kvm_timer_note" "$kvm_log_dir/kvm_errors.log" >"$kvm_log_dir/kvm_platform_notes.log"
        log_warn "Platform DT gap, not a KVM fault: the arch timer node lacks the EL2 virtual timer (hyp-virt) interrupt, see $kvm_log_dir/kvm_platform_notes.log"
        grep -Ev "$kvm_timer_note" "$kvm_log_dir/kvm_errors.log" >"$kvm_log_dir/kvm_errors.filtered" || true
        mv "$kvm_log_dir/kvm_errors.filtered" "$kvm_log_dir/kvm_errors.log" || return 1
    fi
    if [ "${2:-}" = allow-unavailable ]; then
        # These exact arm64 initialization messages return ENODEV, not a
        # functional KVM fault. Retain every other error, including when an
        # availability message is present alongside an unrelated KVM fault.
        awk '!/kvm([[:space:]]+\[[0-9]+\])?:[[:space:]]+(HYP mode not available|KVM disabled from command line)[[:space:]]*$/' \
            "$kvm_log_dir/kvm_errors.log" >"$kvm_log_dir/kvm_faults.log" || return 1
        if [ ! -s "$kvm_log_dir/kvm_faults.log" ]; then
            return 0
        fi
    fi
    if [ -s "$kvm_log_dir/kvm_errors.log" ]; then
        cat "$kvm_log_dir/kvm_errors.log"
        log_fail "KVM/EL2 initialization errors found in $kvm_log_dir/kvm_errors.log"
        return 1
    fi
    return 0
}

# kvm_check_host_ready <output-directory>
# Check build and runtime prerequisites before guest tools or assets. Returns
# 0 when ready, 1 for a host fault, or 2 when inapplicable or evidence is missing.
# KVM_HOST_REASON explains a nonzero result for the caller's shared result writer.
# No hypervisor switch, module loading, or firmware change is performed.
# shellcheck disable=SC2034 # KVM_HOST_REASON is consumed by the suite runners.
kvm_check_host_ready() {
    kvm_host_dir="$1"
    KVM_HOST_REASON=""
    kvm_host_config=$(kernel_config_state CONFIG_KVM) || kvm_host_config=unknown
    kvm_host_virtualization=$(kernel_config_state CONFIG_VIRTUALIZATION) || kvm_host_virtualization=unknown
    log_info "KVM host: kernel=$(uname -r) architecture=$(uname -m) CONFIG_KVM=$kvm_host_config CONFIG_VIRTUALIZATION=$kvm_host_virtualization"
    kvm_host_device=0
    kvm_check_device_node || kvm_host_device=$?
    if [ "$kvm_host_device" -eq 1 ]; then
        KVM_HOST_REASON="Existing /dev/kvm is unusable, check character-device provisioning and read/write permissions"
        return 1
    fi
    if [ "$kvm_host_config" = n ] || [ "$kvm_host_virtualization" = n ]; then
        if [ "$kvm_host_device" -eq 0 ]; then
            KVM_HOST_REASON="Disabled kernel virtualization configuration conflicts with an existing /dev/kvm, verify the running-kernel configuration and device provisioning"
            return 1
        fi
        KVM_HOST_REASON="Running kernel disables KVM (CONFIG_KVM=$kvm_host_config CONFIG_VIRTUALIZATION=$kvm_host_virtualization), use a KVM-enabled image and firmware boot mode to run guest tests"
        return 2
    fi

    kvm_host_policy=""
    if [ "$kvm_host_device" -eq 2 ]; then
        kvm_host_policy=allow-unavailable
    fi
    if ! kvm_check_boot_dmesg_errors "$kvm_host_dir" "$kvm_host_policy"; then
        KVM_HOST_REASON="KVM initialization contains faults, inspect $kvm_host_dir/kvm_errors.log and correct the kernel or firmware fault"
        return 1
    fi
    log_file_with_label KVM-boot "$kvm_host_dir/kvm_dmesg.log"
    if [ "${DMESG_ACCESS_STATUS:-unavailable}" != available ]; then
        KVM_HOST_REASON="Kernel logs are unavailable, provide readable boot logs to establish KVM host availability and pre/post health"
        return 2
    fi
    if [ "$kvm_host_device" -eq 0 ]; then
        log_info "KVM host prerequisites available, proceeding to hardware-accelerated guest validation"
        return 0
    fi

    if grep -Eq 'kvm([[:space:]]+\[[0-9]+\])?:[[:space:]]+HYP mode not available[[:space:]]*$' "$kvm_host_dir/kvm_dmesg.log"; then
        KVM_HOST_REASON="Kernel reports HYP mode not available and /dev/kvm is absent, use firmware that exposes EL2 to Linux, a Gunyah boot without KVM cannot run these tests"
        return 2
    fi
    if grep -Eq 'kvm([[:space:]]+\[[0-9]+\])?:[[:space:]]+KVM disabled from command line[[:space:]]*$' "$kvm_host_dir/kvm_dmesg.log"; then
        KVM_HOST_REASON="Kernel reports KVM disabled from command line, boot without kvm-arm.mode=none to run KVM tests"
        return 2
    fi
    case "$kvm_host_config" in
        y)
            KVM_HOST_REASON="CONFIG_KVM=y but /dev/kvm is absent without a recorded availability opt-out, check KVM initialization, firmware EL2 handoff and device provisioning"
            return 1
            ;;
        m)
            if [ -d /sys/module/kvm ]; then
                KVM_HOST_REASON="The KVM module is loaded but /dev/kvm is absent, check module initialization and device provisioning"
                return 1
            fi
            KVM_HOST_REASON="CONFIG_KVM=m but /dev/kvm is absent, provision and load the running-kernel KVM module before validation"
            ;;
        *)
            KVM_HOST_REASON="No /dev/kvm and running-kernel KVM configuration is unavailable, provide the matching kernel config and a KVM-capable boot environment"
            ;;
    esac
    return 2
}

# kvm_log_readiness <output-directory>
# Capture readiness before callers gate on config, /dev/kvm, or optional clients.
# This diagnostic does not replace ioctl or QEMU functional validation.
kvm_log_readiness() {
    kvm_readiness_dir="$1"
    KVM_CAPTURED_DIR=""
    log_info "KVM runtime: kernel=$(uname -r) architecture=$(uname -m)"
    kvm_log_dt_identity
    for kvm_config in CONFIG_VIRTUALIZATION CONFIG_KVM; do
        check_kernel_config "$kvm_config" || true
    done
    ls -l /dev/kvm 2>&1 || true
    if ! kvm_check_boot_dmesg_errors "$kvm_readiness_dir"; then
        log_fail "KVM initialization failed, check firmware EL2 handoff and kernel diagnostics above"
        return 1
    fi
    return 0
}

# Print available live device-tree root paths.
#
# Device-tree may be exposed through either:
# /proc/device-tree
# /sys/firmware/devicetree/base
#
# Returns:
# Prints existing DT roots to stdout
kvm_dt_roots() {
    for root in /proc/device-tree /sys/firmware/devicetree/base; do
        if [ -d "$root" ]; then
            readlink -f "$root"
        fi
    done
}

# Log live device-tree identity information.
#
# Logs:
# - DT root path
# - model
# - compatible
#
# This helper is logging-only.
#
# Returns:
# Always returns 0
kvm_log_dt_identity() {
    for root in $(kvm_dt_roots); do
        log_info "DT root: $root"

        if [ -r "$root/model" ]; then
            model="$(tr '\000' ' ' <"$root/model" 2>/dev/null)"
            log_info "DT model: $model"
        fi

        if [ -r "$root/compatible" ]; then
            compat="$(tr '\000' ' ' <"$root/compatible" 2>/dev/null)"
            log_info "DT compatible: $compat"
        fi
    done

    return 0
}

# Find likely remoteproc/rproc nodes from the live device tree.
#
# Returns:
# Prints matching DT node paths to stdout.
kvm_dt_find_remoteproc_nodes() (
    for kdfn_rproc in /sys/class/remoteproc/remoteproc*; do
        [ -d "$kdfn_rproc" ] || continue
        kdfn_owner=$(readlink -f "$kdfn_rproc/device" 2>/dev/null || true)
        if [ -z "$kdfn_owner" ]; then
            kdfn_owner=$(readlink -f "$kdfn_rproc" 2>/dev/null || true)
            kdfn_owner=${kdfn_owner%/remoteproc/*}
        fi
        kdfn_node=$(readlink -f "$kdfn_owner/of_node" 2>/dev/null || true)
        [ -d "$kdfn_node" ] || continue
        dt_node_enabled "$kdfn_node" || continue
        printf '%s\n' "$kdfn_node"
    done
)

# Check whether live DT has remoteproc IOMMU evidence.
#
# Checks:
# - remoteproc/rproc DT nodes exist
# - at least one matching node or path has an iommus property
#
# Returns:
# 0 if remoteproc DT IOMMU evidence is found
# 1 if remoteproc DT nodes exist but no IOMMU evidence is found
# 2 if no remoteproc DT nodes are found
kvm_dt_remoteproc_has_iommus() (
    kdr_nodes=$(kvm_dt_find_remoteproc_nodes) || return 1
    [ -n "$kdr_nodes" ] || return 2
    while IFS= read -r kdr_node; do
        if [ -s "$kdr_node/iommus" ]; then
            log_info "Remoteproc DT declares DMA translation: $kdr_node, runtime attachment must also be verified"
            return 0
        fi
    done <<KVM_DT_NODES
$kdr_nodes
KVM_DT_NODES
    return 1
)

# Log remoteproc instances using sysfs and functestlib.sh helpers when present.
#
# This helper is logging-only. It must not stop, start, or reset remoteprocs.
#
# Returns:
# 0 if at least one remoteproc instance is logged
# 2 if no remoteproc entries are found
kvm_log_remoteproc_state_summary() {
    found=0
    entries=""
    fw=""
    rpath=""
    rstate=""
    rfirm=""
    rname=""

    for rproc in /sys/class/remoteproc/remoteproc*; do
        [ -e "$rproc" ] || continue
        found=1

        fw="$(cat "$rproc/firmware" 2>/dev/null || echo unknown)"
        rstate="$(cat "$rproc/state" 2>/dev/null || echo unknown)"
        rname="$(cat "$rproc/name" 2>/dev/null || echo unknown)"

        log_info "[remoteproc] path=$rproc name=$rname firmware=$fw state=$rstate"
    done

    if command -v get_remoteproc_by_firmware >/dev/null 2>&1; then
        for fw in adsp cdsp cdsp0 cdsp1 gpdsp gpdsp0 gpdsp1 wpss modem; do
            entries="$(get_remoteproc_by_firmware "$fw" "" all 2>/dev/null || true)"
            [ -n "$entries" ] || continue

            while IFS='|' read -r rpath rstate rfirm rname; do
                [ -n "$rpath" ] || continue
                found=1
                log_info "[remoteproc-helper] fw=$fw path=$rpath state=$rstate firmware=$rfirm name=$rname"
            done <<__KVM_RPROC_ENTRIES__
$entries
__KVM_RPROC_ENTRIES__
        done
    fi

    if [ "$found" -eq 0 ]; then
        log_info "No /sys/class/remoteproc entries found"
        return 2
    fi

    return 0
}

# Check runtime sysfs evidence that remoteproc devices are connected through
# IOMMU/devlink/platform relationships.
#
# This is used as runtime DMA attachment evidence and avoids hardcoding board names.
#
# Returns:
# 0 if at least one sysfs evidence path is found
# 1 if no evidence path is found
kvm_sysfs_remoteproc_iommu_evidence() (
    ksri_out=$(test_create_run_directory "$PWD/results/kvm-iommu") || return 1
    iommu_validate_runtime_devices "$ksri_out" registered
    ksri_rc=$?
    [ "$ksri_rc" -le 1 ] || return 1
    [ -r "$ksri_out/iommu_contexts.tsv" ] || return 1
    ksri_nodes=$(kvm_dt_find_remoteproc_nodes) || return 1
    [ -n "$ksri_nodes" ] || return 1
    while IFS= read -r ksri_node; do
        if awk -F '|' -v node="$ksri_node" '
            ($1 == node || index($1, node "/") == 1) {
                found=1
                if ($NF != "PASS") failed=1
            }
            END { exit (!found || failed) }
        ' "$ksri_out/iommu_contexts.tsv"; then
            log_info "Remoteproc has verified runtime DMA group attachment: $ksri_node"
            return 0
        fi
    done <<KVM_IOMMU_NODES
$ksri_nodes
KVM_IOMMU_NODES
    return 1
)

# Validate runtime remoteproc DMA attachment evidence.
#
# This helper reuses functestlib.sh remoteproc discovery when available, but it
# does not duplicate secure PIL or remoteproc lifecycle validation.
#
# Checks:
# - live DT identity
# - remoteproc state summary
# - remoteproc DT iommus evidence
# - exact runtime DMA group and reverse device membership
#
# Returns:
# 0 if remoteproc DMA/IOMMU runtime evidence is found
# 1 if remoteproc exists but verified DMA attachment is missing
# 2 if no remoteproc DT/sysfs entries exist, so validation is not applicable
kvm_check_el2_runtime_evidence() {
    dt_rc=1
    sysfs_rc=1
    rproc_rc=2

    kvm_log_dt_identity

    kvm_log_remoteproc_state_summary
    rproc_rc=$?

    kvm_dt_remoteproc_has_iommus
    dt_rc=$?

    kvm_sysfs_remoteproc_iommu_evidence
    sysfs_rc=$?

    if [ "$rproc_rc" -eq 2 ] && [ "$dt_rc" -eq 2 ]; then
        log_info "No remoteproc DT/sysfs entries found; remoteproc DMA validation is not applicable."
        return 2
    fi

    if [ "$sysfs_rc" -eq 0 ]; then
        log_pass "Runtime remoteproc/IOMMU attachment verified, this does not identify a FIT configuration."
        return 0
    fi

    log_fail "Remoteproc entries exist, but no remoteproc DMA/IOMMU runtime evidence was found."
    return 1
}

# Locate a QEMU system emulator suitable for KVM validation.
#
# Search order:
# qemu-system-aarch64
# qemu-system-arm
# qemu-kvm
#
# Returns:
# 0 and prints binary path if found
# 1 if no suitable QEMU binary is found
kvm_find_qemu_binary() {
    for bin in qemu-system-aarch64 qemu-system-arm qemu-kvm; do
        if command -v "$bin" >/dev/null 2>&1; then
            command -v "$bin"
            return 0
        fi
    done

    return 1
}

# Locate qemu-img.
#
# Returns:
# 0 and prints binary path if found
# 1 if qemu-img is not found
kvm_find_qemu_img() {
    if command -v qemu-img >/dev/null 2>&1; then
        command -v qemu-img
        return 0
    fi

    return 1
}

# Validate whether QEMU advertises KVM acceleration support.
#
# Args:
# $1 - QEMU system binary path
#
# Returns:
# 0 if "kvm" is listed in "-accel help"
# 1 otherwise
kvm_check_qemu_kvm_accel() {
    qemu_bin="$1"
    accel_log="$PWD/kvm_qemu_accel_help.$$"

    [ -n "$qemu_bin" ] || return 1

    run_with_bounded_timeout_capture 10 "${accel_log}.process" "$qemu_bin" -accel help >"$accel_log" 2>&1
    rc=$?

    if [ "$rc" -ne 0 ]; then
        log_warn "$qemu_bin -accel help failed"
        while IFS= read -r line; do
            log_warn "[qemu-accel] $line"
        done <"$accel_log"
        return 1
    fi

    while IFS= read -r line; do
        log_info "[qemu-accel] $line"
    done <"$accel_log"

    if grep -Ei '(^|[[:space:]])kvm($|[[:space:]])' "$accel_log" >/dev/null 2>&1; then
        log_pass "QEMU advertises KVM acceleration"
        return 0
    fi
    log_fail "QEMU does not advertise KVM acceleration"
    return 1
}

# Log basic QEMU version, machine, and CPU capability information.
#
# Args:
# $1 - QEMU system binary path
#
# This helper is logging-only and should not fail the test by itself.
#
# Returns:
# 0 if called with a non-empty binary path
# 1 if no binary path is provided
kvm_qemu_probe() {
    qemu_bin="$1"
    machine_log="$PWD/kvm_qemu_machine_help.$$"
    cpu_log="$PWD/kvm_qemu_cpu_help.$$"

    [ -n "$qemu_bin" ] || return 1

    run_with_bounded_timeout 10 "$qemu_bin" -version 2>&1 | while IFS= read -r line; do
        log_info "[qemu-version] $line"
    done

    run_with_bounded_timeout_capture 10 "${machine_log}.process" "$qemu_bin" -machine help >"$machine_log" 2>&1 || true
    head -n 20 "$machine_log" 2>/dev/null | while IFS= read -r line; do
        log_info "[qemu-machine] $line"
    done

    run_with_bounded_timeout_capture 10 "${cpu_log}.process" "$qemu_bin" -cpu help >"$cpu_log" 2>&1 || true
    head -n 20 "$cpu_log" 2>/dev/null | while IFS= read -r line; do
        log_info "[qemu-cpu] $line"
    done

    return 0
}

# Validate /dev/net/tun availability for VM networking.
#
# This is optional infrastructure. Missing tun should warn, not fail,
# unless the caller explicitly requires networking.
#
# Returns:
# 0 if /dev/net/tun exists
# 1 otherwise
kvm_check_tun_device() {
    if [ -c /dev/net/tun ]; then
        log_pass "/dev/net/tun is present"
        return 0
    fi

    log_warn "/dev/net/tun is not present; VM networking may be limited"
    return 1
}

# Validate vhost-net availability for accelerated virtio-net.
#
# This is optional infrastructure. Missing vhost-net should warn, not fail,
# unless the caller explicitly requires accelerated networking.
#
# Returns:
# 0 if /dev/vhost-net exists or vhost_net module is loaded
# 1 otherwise
kvm_check_vhost_net() {
    if [ -c /dev/vhost-net ]; then
        log_pass "/dev/vhost-net is present"
        return 0
    fi

    if grep -qw vhost_net /proc/modules 2>/dev/null; then
        log_pass "vhost_net module is loaded"
        return 0
    fi

    log_warn "vhost-net is not available; virtio-net acceleration may be limited"
    return 1
}

# Log optional KVM kernel config without emitting FAIL on missing configs.
#
# Args:
#   $1 - kernel config name
#
# Returns:
#   0 if config is enabled as y/m
#   1 if config is missing or config source is unavailable
kvm_log_optional_kernel_config() {
    cfg="$1"

    if [ -z "$cfg" ]; then
        return 1
    fi

    if [ -r /proc/config.gz ]; then
        if command -v zgrep >/dev/null 2>&1; then
            if zgrep -Eq "^${cfg}=(y|m)$" /proc/config.gz 2>/dev/null; then
                log_info "Optional KVM config $cfg is enabled"
                return 0
            fi
        elif command -v gzip >/dev/null 2>&1; then
            if gzip -dc /proc/config.gz 2>/dev/null | grep -Eq "^${cfg}=(y|m)$"; then
                log_info "Optional KVM config $cfg is enabled"
                return 0
            fi
        fi
    fi

    log_warn "Optional KVM config not enabled or not visible: $cfg"
    return 1
}

# kvm_kernel_log_faults <window-file>
# Print KVM fault evidence from a kernel log window saved with
# kernel_log_since: error or failure reports logged under the kvm prefix and
# oops/WARN blocks attributed to KVM code. Lines logged before the window and
# unrelated drivers are not evidence about the measured guest run.
# Output: matching evidence on stdout. Returns 1 when the window is unreadable.
kvm_kernel_log_faults() {
    kklf_window=$1
    [ -r "$kklf_window" ] || return 1
    grep -Ei '(^|[^[:alnum:]_])kvm([[:space:]]+\[[0-9]+\])?:.*(error|fail|invalid|unexpected|bug)' \
        "$kklf_window" || true
    kernel_log_filter_faults "$kklf_window" 'kvm|vgic'
}

# Sum the display controller interrupt counts (vblank, frame done) of the
# dpu/mdss/mdp/drm lines in /proc/interrupts. Prints the sum, or "none" when
# no such line exists.
display_irq_sum() {
    awk 'tolower($0) ~ /dpu|mdss|mdp|drm/ {
        for (i = 2; i <= NF; i++) { if ($i ~ /^[0-9]+$/) s += $i; else break }
        f = 1
    } END { if (f) print s + 0; else print "none" }' /proc/interrupts 2>/dev/null
}

# Frame source for display suites. An idle display raises no dpu/mdss
# interrupts, so "keeps presenting" is only observable while a client flips
# frames. With a running compositor the client is weston-simple-shm on its
# socket; otherwise modetest page-flips (-v) the connector in its current mode.
# Usage: kvm_display_frame_source_start CONNECTOR(cardN-NAME) LOGFILE [MODE]
# Sets KVM_FRAME_PID and KVM_FRAME_DESC. Returns 0 when a source is running,
# 1 when none could be started (KVM_FRAME_DESC names the reason).
KVM_FRAME_PID=""
KVM_FRAME_DESC=""
KVM_FRAME_DIED=""
kvm_display_frame_source_start() {
    kfs_conn="$1"
    kfs_log="$2"
    kfs_mode="${3:-}"
    KVM_FRAME_PID=""
    KVM_FRAME_DESC="none"
    kfs_name="${kfs_conn#card*-}"
    if weston_is_running >/dev/null 2>&1; then
        if ! command -v weston-simple-shm >/dev/null 2>&1; then
            KVM_FRAME_DESC="weston running but weston-simple-shm is not installed"
            return 1
        fi
        kfs_tried=""
        for kfs_s in /run/user/*/wayland-[0-9]* /run/wayland-[0-9]*; do
            case "$kfs_s" in *.lock) continue ;; esac
            [ -S "$kfs_s" ] || continue
            log_info "Frame source: XDG_RUNTIME_DIR=$(dirname "$kfs_s") WAYLAND_DISPLAY=$(basename "$kfs_s") weston-simple-shm"
            XDG_RUNTIME_DIR=$(dirname "$kfs_s") WAYLAND_DISPLAY=$(basename "$kfs_s") \
                weston-simple-shm >"$kfs_log" 2>&1 &
            KVM_FRAME_PID=$!
            sleep 2
            if kill -0 "$KVM_FRAME_PID" >/dev/null 2>&1; then
                KVM_FRAME_DESC="weston-simple-shm on $kfs_s"
                return 0
            fi
            wait "$KVM_FRAME_PID" >/dev/null 2>&1
            kfs_rc=$?
            kfs_tried="$kfs_tried $kfs_s(rc=$kfs_rc: $(head -c 120 "$kfs_log" 2>/dev/null | tr '\n' ' '))"
            log_info "Frame source on $kfs_s exited early, trying the next socket"
            KVM_FRAME_PID=""
        done
        KVM_FRAME_DESC="weston running but no wayland socket accepted weston-simple-shm (tried:${kfs_tried:- none})"
        return 1
    else
        if ! command -v modetest >/dev/null 2>&1; then
            KVM_FRAME_DESC="no compositor running and modetest not installed"
            return 1
        fi
        kfs_cid=$(modetest -M msm -c 2>/dev/null | awk -v n="$kfs_name" '$4 == n && $1 ~ /^[0-9]+$/ {print $1; exit}')
        if [ -z "$kfs_cid" ]; then
            KVM_FRAME_DESC="modetest lists no connector named $kfs_name"
            return 1
        fi
        kfs_want=$(printf '%s\n' "$kfs_mode" | sed 's/^sysfs://' | grep -Eo '[0-9]+x[0-9]+' | head -n 1)
        kfs_mname=$(modetest -M msm -c 2>/dev/null | awk -v id="$kfs_cid" -v want="$kfs_want" '
            $1 == id && $1 ~ /^[0-9]+$/ { inc = 1; next }
            inc && $1 ~ /^[0-9]+$/ { inc = 0 }
            inc && $1 ~ /^#[0-9]+$/ { if (first == "") first = $2; if (want != "" && $2 == want && hit == "") hit = $2 }
            END { if (hit != "") print hit; else print first }')
        if [ -z "$kfs_mname" ]; then
            KVM_FRAME_DESC="modetest lists no mode for connector $kfs_cid ($kfs_name)"
            return 1
        fi
        log_info "Frame source: modetest -M msm -s ${kfs_cid}:${kfs_mname} -v (connector $kfs_name, wanted mode '${kfs_want:-preferred}')"
        modetest -M msm -s "${kfs_cid}:${kfs_mname}" -v >"$kfs_log" 2>&1 &
        KVM_FRAME_PID=$!
        KVM_FRAME_DESC="modetest page flip ${kfs_cid}:${kfs_mname}"
    fi
    sleep 2
    if ! kill -0 "$KVM_FRAME_PID" >/dev/null 2>&1; then
        wait "$KVM_FRAME_PID" >/dev/null 2>&1
        kfs_rc=$?
        KVM_FRAME_DESC="$KVM_FRAME_DESC exited early (rc=$kfs_rc), output: $(head -c 300 "$kfs_log" 2>/dev/null | tr '\n' ' ')"
        KVM_FRAME_PID=""
        return 1
    fi
    return 0
}

# kvm_display_frame_source_alive LOGFILE: 0 while the source is running.
# When it died, sets KVM_FRAME_DIED to its exit status and log tail, returns 1.
# shellcheck disable=SC2034 # KVM_FRAME_DIED is read by the display suites.
kvm_display_frame_source_alive() {
    kfa_log="${1:-}"
    if [ -z "$KVM_FRAME_PID" ]; then
        KVM_FRAME_DIED="no frame source pid"
        return 1
    fi
    if kill -0 "$KVM_FRAME_PID" >/dev/null 2>&1; then
        KVM_FRAME_DIED=""
        return 0
    fi
    wait "$KVM_FRAME_PID" >/dev/null 2>&1
    kfa_rc=$?
    KVM_FRAME_DIED="frame source pid $KVM_FRAME_PID exited (rc=$kfa_rc), log tail: $(tail -c 300 "$kfa_log" 2>/dev/null | tr '\n' ' ')"
    KVM_FRAME_PID=""
    return 1
}

kvm_display_frame_source_stop() {
    if [ -n "$KVM_FRAME_PID" ]; then
        kill "$KVM_FRAME_PID" >/dev/null 2>&1
        wait "$KVM_FRAME_PID" >/dev/null 2>&1
        KVM_FRAME_PID=""
    fi
    return 0
}
