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

    # The KVM init lines are logged at boot. kernel_boot_log_capture prefers
    # the journal's boot kernel log, which keeps early boot after later
    # messages overwrote the ring buffer start; when no source reaches the
    # boot banner, the absence of an opt-out line proves nothing.
    kvm_host_mode="$(kernel_cmdline_param kvm-arm.mode 2>/dev/null || true)"
    if [ "$kvm_host_mode" = none ]; then
        log_info "KVM host: kernel command line has kvm-arm.mode=none"
        KVM_HOST_REASON="Kernel command line sets kvm-arm.mode=none, boot without it to run KVM tests"
        return 2
    fi
    kvm_host_boot_rc=0
    kernel_boot_log_capture "$kvm_host_dir/kvm_boot.log" || kvm_host_boot_rc=$?
    if [ "$kvm_host_boot_rc" -eq 0 ]; then
        log_info "KVM host: boot kernel log source=$KERNEL_BOOT_LOG_SOURCE ($kvm_host_dir/kvm_boot.log)"
    else
        log_info "KVM host: no kernel log source reaches the boot banner (last tried $KERNEL_BOOT_LOG_SOURCE), the log starts at '$(head -n 1 "$kvm_host_dir/kvm_boot.log" 2>/dev/null | cut -c1-120)'"
    fi
    if grep -Eq 'kvm([[:space:]]+\[[0-9]+\])?:[[:space:]]+HYP mode not available[[:space:]]*$' "$kvm_host_dir/kvm_boot.log"; then
        log_info "KVM host: $(grep -m 1 -E 'kvm([[:space:]]+\[[0-9]+\])?:[[:space:]]+HYP mode not available' "$kvm_host_dir/kvm_boot.log")"
        KVM_HOST_REASON="Kernel reports HYP mode not available and /dev/kvm is absent, use firmware that exposes EL2 to Linux, a Gunyah boot without KVM cannot run these tests"
        return 2
    fi
    if grep -Eq 'kvm([[:space:]]+\[[0-9]+\])?:[[:space:]]+KVM disabled from command line[[:space:]]*$' "$kvm_host_dir/kvm_boot.log"; then
        log_info "KVM host: $(grep -m 1 -E 'kvm([[:space:]]+\[[0-9]+\])?:[[:space:]]+KVM disabled from command line' "$kvm_host_dir/kvm_boot.log")"
        KVM_HOST_REASON="Kernel reports KVM disabled from command line, boot without kvm-arm.mode=none to run KVM tests"
        return 2
    fi
    if [ "$kvm_host_boot_rc" -ne 0 ]; then
        KVM_HOST_REASON="/dev/kvm is absent and no kernel log reaches the boot KVM init lines (the ring buffer wrapped and no journal boot log is readable), so KVM availability cannot be established on this boot"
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

            while IFS= read -r rentry; do
                rpath=${rentry%%|*}
                case "$rentry" in
                    *"|"*) rrest=${rentry#*|} ;;
                    *) rrest="" ;;
                esac
                rstate=${rrest%%|*}
                case "$rrest" in
                    *"|"*) rrest=${rrest#*|} ;;
                    *) rrest="" ;;
                esac
                rfirm=${rrest%%|*}
                case "$rrest" in
                    *"|"*) rname=${rrest#*|} ;;
                    *) rname="" ;;
                esac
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

# KVM_KERNEL_ERROR_ERE (grep -Ei) matches the error or failure reports logged
# under the kvm prefix.
KVM_KERNEL_ERROR_ERE='(^|[^[:alnum:]_])kvm([[:space:]]+\[[0-9]+\])?:.*(error|fail|invalid|unexpected|bug)'

# kvm_kernel_log_faults <window-file>
# Print KVM fault evidence from a kernel log window saved with
# kernel_log_since: error or failure reports logged under the kvm prefix and
# oops/WARN blocks attributed to KVM code. Lines logged before the window and
# unrelated drivers are not evidence about the measured guest run.
# Output: matching evidence on stdout. Returns 1 when the window is unreadable.
kvm_kernel_log_faults() {
    kklf_window=$1
    [ -r "$kklf_window" ] || return 1
    grep -Ei "$KVM_KERNEL_ERROR_ERE" "$kklf_window" || true
    kernel_log_filter_faults "$kklf_window" 'kvm|vgic'
}

# kvm_kernel_log_scan <window-file> <out-dir> <what>
# Annotated KVM scan of a kernel log window saved with kernel_log_since. It
# prints the source, the line count and both rules (KVM_KERNEL_ERROR_ERE for kvm
# error reports, KERNEL_FAULT_HEADER_ERE blocks attributed to kvm|vgic through
# kernel_fault_report), every counted kvm error line, the fault blocks as
# KERNEL-FAULT (counted) and KERNEL-OTHER-FAULT (not counted) lines, and a
# summary. <what> names the exercised path in the messages. Sets
# KVM_SCAN_ERR_N and KVM_SCAN_ERR_FIRST (kvm error lines), KVM_SCAN_FAULT_N and
# KVM_SCAN_FAULT_FIRST (attributed fault header lines) and KVM_SCAN_FAULT_RC
# (kernel_fault_report: 0 fault, 1 clean, 2 unreadable) for the caller's
# verdict. Keeps kvm-errors.log, kernel-faults.log and kernel-other-faults.log
# in <out-dir>. Returns 0 when something was counted, 1 when clean, 2 when the
# window is unreadable.
# shellcheck disable=SC2034 # the KVM_SCAN_* results are read by callers.
kvm_kernel_log_scan() {
    kkls_win=$1
    kkls_out=$2
    kkls_what=${3:-the KVM run}
    KVM_SCAN_ERR_N=0
    KVM_SCAN_ERR_FIRST=""
    KVM_SCAN_FAULT_N=0
    KVM_SCAN_FAULT_FIRST=""
    KVM_SCAN_FAULT_RC=2
    if [ ! -r "$kkls_win" ]; then
        log_warn "[KVM-FAULT-SCAN] $kkls_win is unreadable, $kkls_what was not checked"
        return 2
    fi
    log_info "[KVM-FAULT-SCAN] source=$kkls_win lines=$(awk 'END { print NR }' "$kkls_win") what=$kkls_what"
    log_info "[KVM-FAULT-SCAN] kvm-error rule (grep -Ei, counted): $KVM_KERNEL_ERROR_ERE"
    log_info "[KVM-FAULT-SCAN] fault-block rule: header $KERNEL_FAULT_HEADER_ERE; counted when the block names kvm|vgic, otherwise printed as KERNEL-OTHER-FAULT and not counted"
    grep -Ei "$KVM_KERNEL_ERROR_ERE" "$kkls_win" >"$kkls_out/kvm-errors.log" 2>/dev/null || :
    while IFS= read -r kkls_l; do
        log_info "[KVM-FAULT-SCAN] counted (kvm-error rule): $kkls_l"
    done <"$kkls_out/kvm-errors.log"
    KVM_SCAN_ERR_N=$(awk 'END { print NR }' "$kkls_out/kvm-errors.log" 2>/dev/null)
    KVM_SCAN_ERR_N=${KVM_SCAN_ERR_N:-0}
    KVM_SCAN_ERR_FIRST=$(head -n 1 "$kkls_out/kvm-errors.log" 2>/dev/null | cut -c1-200)
    KVM_SCAN_FAULT_RC=0
    kernel_fault_report "$kkls_win" 'kvm|vgic' "$kkls_out" "$kkls_what" || KVM_SCAN_FAULT_RC=$?
    kkls_other=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$kkls_out/kernel-other-faults.log" 2>/dev/null) || kkls_other=0
    KVM_SCAN_FAULT_N=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$kkls_out/kernel-faults.log" 2>/dev/null) || KVM_SCAN_FAULT_N=0
    if [ "$KVM_SCAN_FAULT_RC" -eq 0 ]; then
        KVM_SCAN_FAULT_FIRST=$(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$kkls_out/kernel-faults.log" 2>/dev/null | cut -c1-200)
        [ -n "$KVM_SCAN_FAULT_FIRST" ] || KVM_SCAN_FAULT_FIRST=$(head -n 1 "$kkls_out/kernel-faults.log" 2>/dev/null | cut -c1-200)
    fi
    case "$KVM_SCAN_FAULT_RC" in
        0) kkls_outcome=fault ;;
        1) kkls_outcome=clean ;;
        *) kkls_outcome=unreadable ;;
    esac
    [ "$KVM_SCAN_ERR_N" -gt 0 ] && kkls_outcome="$kkls_outcome+kvm-error"
    log_info "[KVM-FAULT-SCAN] summary: kvm error lines counted=$KVM_SCAN_ERR_N; fault block header lines collected=$((kkls_other + KVM_SCAN_FAULT_N)) not-counted=$kkls_other counted=$KVM_SCAN_FAULT_N; outcome=$kkls_outcome"
    [ "$KVM_SCAN_FAULT_RC" -eq 2 ] && return 2
    if [ "$KVM_SCAN_ERR_N" -gt 0 ] || [ "$KVM_SCAN_FAULT_RC" -eq 0 ]; then
        return 0
    fi
    return 1
}

# kvm_stream_start <tag> <log-file> <command> [args...]
# Start <command> in the background with its stdout and stderr saved to
# <log-file>, and a reader that copies each new line of <log-file> to stdout
# as "[<tag>] <line>" while the command runs, so a nested runner or guest stays
# debuggable from the console log alone. Sets KVM_STREAM_PID (the command) and
# KVM_STREAM_READER (the reader); pass both to kvm_stream_finish. The reader
# polls once per second and exits when kvm_stream_finish ends the stream or the
# calling shell is gone.
# shellcheck disable=SC2034 # KVM_STREAM_PID and KVM_STREAM_READER are read by callers.
kvm_stream_start() {
    kss_tag="$1"
    kss_log="$2"
    shift 2
    rm -f "$kss_log.done"
    : >"$kss_log" || return 1
    log_info "[$kss_tag] run: cd $(shell_quote_args "$PWD") && $(shell_quote_args "$@") >$(shell_quote_args "$kss_log") 2>&1 &"
    "$@" >"$kss_log" 2>&1 &
    KVM_STREAM_PID=$!
    log_info "[$kss_tag] started pid=$KVM_STREAM_PID"
    kss_parent=$$
    (
        kss_n=0
        while :; do
            kss_last=0
            [ -e "$kss_log.done" ] && kss_last=1
            kill -0 "$kss_parent" 2>/dev/null || kss_last=1
            kss_c=$(wc -l <"$kss_log" 2>/dev/null | tr -d '[:space:]')
            case "$kss_c" in
                ''|*[!0-9]*) kss_c=$kss_n ;;
            esac
            if [ "$kss_last" -eq 1 ]; then
                sed -n "$((kss_n + 1)),\$p" "$kss_log" 2>/dev/null | sed "s|^|[$kss_tag] |"
                exit 0
            fi
            if [ "$kss_c" -gt "$kss_n" ]; then
                sed -n "$((kss_n + 1)),${kss_c}p" "$kss_log" 2>/dev/null | sed "s|^|[$kss_tag] |"
                kss_n=$kss_c
            fi
            sleep 1
        done
    ) &
    KVM_STREAM_READER=$!
    return 0
}

# kvm_stream_finish <pid> <reader-pid> <log-file>
# Wait for the command started by kvm_stream_start, let the reader print the
# remaining lines of <log-file> and return the command's exit status.
kvm_stream_finish() {
    wait "$1"
    ksf_rc=$?
    : >"$3.done"
    wait "$2" 2>/dev/null
    rm -f "$3.done"
    return "$ksf_rc"
}

# kvm_uki_u32 <file> <offset>
# Print the 32-bit value at <offset> in host byte order (little endian on
# arm64 and x86), empty when it cannot be read.
kvm_uki_u32() {
    od -An -v -tu4 -j "$2" -N 4 "$1" 2>/dev/null | tr -d ' \n'
}

# kvm_uki_u16 <file> <offset>
# Print the 16-bit value at <offset> in host byte order.
kvm_uki_u16() {
    od -An -v -tu2 -j "$2" -N 2 "$1" 2>/dev/null | tr -d ' \n'
}

# kvm_uki_extract_linux <uki> <dest>
# Copy the .linux section (the kernel Image) of a systemd-stub unified kernel
# image to <dest> by walking the PE section table with od, tail and head, so it
# needs neither objcopy nor python. Prints the section size on success and
# returns 1 when <uki> is not a PE file or has no .linux section.
kvm_uki_extract_linux() {
    kue_pe=$(kvm_uki_u32 "$1" 60)
    [ -n "$kue_pe" ] || return 1
    [ "$(kvm_uki_u32 "$1" "$kue_pe")" = "17744" ] || return 1
    kue_n=$(kvm_uki_u16 "$1" $((kue_pe + 6)))
    kue_opt=$(kvm_uki_u16 "$1" $((kue_pe + 20)))
    [ -n "$kue_n" ] && [ -n "$kue_opt" ] || return 1
    kue_i=0
    kue_tab=$((kue_pe + 24 + kue_opt))
    while [ "$kue_i" -lt "$kue_n" ]; do
        kue_off=$((kue_tab + kue_i * 40))
        kue_name=$(od -An -v -tx1 -j "$kue_off" -N 8 "$1" 2>/dev/null | tr -d ' \n')
        if [ "$kue_name" = "2e6c696e75780000" ]; then
            kue_vs=$(kvm_uki_u32 "$1" $((kue_off + 8)))
            kue_rs=$(kvm_uki_u32 "$1" $((kue_off + 16)))
            kue_ptr=$(kvm_uki_u32 "$1" $((kue_off + 20)))
            [ -n "$kue_vs" ] && [ -n "$kue_rs" ] && [ -n "$kue_ptr" ] || return 1
            kue_sz="$kue_rs"
            if [ "$kue_vs" -gt 0 ] && [ "$kue_vs" -lt "$kue_rs" ]; then
                kue_sz="$kue_vs"
            fi
            tail -c +$((kue_ptr + 1)) "$1" 2>/dev/null | head -c "$kue_sz" >"$2" || return 1
            [ -s "$2" ] || return 1
            printf '%s\n' "$kue_sz"
            return 0
        fi
        kue_i=$((kue_i + 1))
    done
    return 1
}

# kvm_image_is_arm64 <file>
# True when <file> carries the arm64 Image magic "ARM\x64" at offset 56.
kvm_image_is_arm64() {
    [ "$(od -An -v -tx1 -j 56 -N 4 "$1" 2>/dev/null | tr -d ' \n')" = "41524d64" ]
}

# kvm_host_log_since <mark> <file> <label>
# Print the host kernel log written since kernel_log_mark printed <mark>: the
# last 80 lines as "[<label>] <line>", with the whole window saved to <file>,
# so a FAIL carries the host side of a guest run on the console. Prints why
# when the kernel log is unavailable.
kvm_host_log_since() {
    if [ -n "$1" ] && kernel_log_since "$1" "$2" 2>/dev/null; then
        log_info "host kernel log since the run started ($KERNEL_LOG_SINCE_STATUS window, $(wc -l <"$2" | tr -d ' ') lines, last 80 shown):"
        log_file_tail_with_label "$3" "$2" 80
    else
        log_warn "host kernel log window unavailable (no dmesg access or no start mark)"
    fi
}

# kvm_newc_pad <bytes-written>
# Print the NUL bytes that pad <bytes-written> to a 4-byte boundary.
kvm_newc_pad() {
    knp_n=$(( $1 % 4 ))
    if [ "$knp_n" -gt 0 ]; then
        knp_n=$((4 - knp_n))
    fi
    while [ "$knp_n" -gt 0 ]; do
        printf '\000'
        knp_n=$((knp_n - 1))
    done
}

# kvm_newc_entry <name> <mode> <nlink> <size> <rdevmajor> <rdevminor>
# Print one newc header and its NUL-padded name; the caller prints the data.
kvm_newc_entry() {
    KVM_NEWC_INO=$((KVM_NEWC_INO + 1))
    kne_len=$(( $(printf '%s' "$1" | wc -c) + 1 ))
    printf '070701%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X' \
        "$KVM_NEWC_INO" "$2" 0 0 "$3" 0 "$4" 0 0 "$5" "$6" "$kne_len" 0
    printf '%s\000' "$1"
    kvm_newc_pad $((110 + kne_len))
}

# kvm_initramfs_write <root-dir> <out-file>
# Write <root-dir> as an uncompressed newc cpio archive, the initramfs format
# every kernel unpacks, using only find, wc, cat and printf: image busybox
# builds lack "cpio -o" (FEATURE_CPIO_O is off in the openembedded-core
# defconfig). Directories, regular files (mode 755 when executable, else 644)
# and symlinks are stored owned by root; a /dev/console character device
# (5:1) is added so the guest init has a console before it mounts devtmpfs.
# Prints the entry count and archive size; returns 1 when an entry cannot be
# stored or the archive cannot be written.
kvm_initramfs_write() {
    kiw_root="$1"
    kiw_out="$2"
    KVM_NEWC_INO=0
    kiw_n=0
    {
        kvm_newc_entry dev 16877 2 0 0 0
        kvm_newc_entry dev/console 8576 1 0 5 1
        ( cd "$kiw_root" && find . ! -name . ) | while IFS= read -r kiw_p; do
            kiw_name=${kiw_p#./}
            kiw_f="$kiw_root/$kiw_name"
            [ "$kiw_name" = dev ] && continue
            [ "$kiw_name" = dev/console ] && continue
            if [ -L "$kiw_f" ]; then
                kiw_t=$(readlink "$kiw_f") || exit 1
                kiw_sz=$(printf '%s' "$kiw_t" | wc -c | tr -d ' ')
                kvm_newc_entry "$kiw_name" 41471 1 "$kiw_sz" 0 0
                printf '%s' "$kiw_t"
                kvm_newc_pad "$kiw_sz"
            elif [ -d "$kiw_f" ]; then
                kvm_newc_entry "$kiw_name" 16877 2 0 0 0
            elif [ -f "$kiw_f" ]; then
                kiw_sz=$(wc -c <"$kiw_f" | tr -d ' ')
                kiw_mode=33188
                [ -x "$kiw_f" ] && kiw_mode=33261
                kvm_newc_entry "$kiw_name" "$kiw_mode" 1 "$kiw_sz" 0 0
                cat "$kiw_f" || exit 1
                kvm_newc_pad "$kiw_sz"
            else
                printf 'cannot store %s: not a file, directory or symlink\n' "$kiw_f" >&2
                exit 1
            fi
        done || return 1
        kvm_newc_entry TRAILER!!! 0 1 0 0 0
    } >"$kiw_out" || return 1
    kiw_n=$( (cd "$kiw_root" && find . ! -name .) | wc -l | tr -d ' ')
    printf 'initramfs %s: %s entries plus /dev/console, %s bytes (newc, uncompressed)\n' \
        "$kiw_out" "$kiw_n" "$(wc -c <"$kiw_out" | tr -d ' ')"
}
