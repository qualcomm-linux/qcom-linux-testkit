#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# shellcheck disable=SC2034 # GUNYAH_* results are read by the sourcing run.sh.
# Gunyah hypervisor guest helpers. Source after functestlib.sh.

# Classify the exception level Linux booted at on arm64. Saves this boot's
# kernel log to <log-file> through kernel_boot_log_capture (journal, then
# dmesg when the journal lacks the boot banner) and reads, first match wins:
# the arch/arm64/kernel/smp.c hyp_mode_check() line ("CPU: All CPU(s)
# started at EL1|EL2", "CPU: CPUs started in inconsistent modes"), then the
# arch/arm64/kvm/arm.c init line ("kvm [n]: HYP mode not available" means
# EL1, "... mode initialized successfully" means EL2).
# Sets KERNEL_BOOT_EL (EL1, EL2, mixed or unknown), KERNEL_BOOT_EL_LINE (the
# deciding line, empty when unknown), KERNEL_BOOT_EL_SOURCE (hyp_mode_check,
# kvm or none), KERNEL_BOOT_EL_LINES (lines read), KERNEL_BOOT_EL_LOG (the
# log file, for further boot-time lookups), KERNEL_BOOT_EL_LOG_SOURCE and
# KERNEL_BOOT_EL_COVERS_BOOT (yes when the log reaches the boot banner).
# Call directly, not in a command substitution.
# Returns 0 when classified, 1 when unknown.
# shellcheck disable=SC2034 # KERNEL_BOOT_EL_* are read by the calling suite.
kernel_boot_el() {
    KERNEL_BOOT_EL=unknown
    KERNEL_BOOT_EL_LINE=""
    KERNEL_BOOT_EL_SOURCE=none
    KERNEL_BOOT_EL_LOG="$1"
    KERNEL_BOOT_EL_COVERS_BOOT=no
    if kernel_boot_log_capture "$KERNEL_BOOT_EL_LOG"; then
        KERNEL_BOOT_EL_COVERS_BOOT=yes
    fi
    KERNEL_BOOT_EL_LOG_SOURCE="${KERNEL_BOOT_LOG_SOURCE:-none}"
    KERNEL_BOOT_EL_LINES=$(grep -c . "$KERNEL_BOOT_EL_LOG" 2>/dev/null)
    [ -n "$KERNEL_BOOT_EL_LINES" ] || KERNEL_BOOT_EL_LINES=0
    kbe_line="$(grep -m1 -E 'CPU: (All CPU\(s\) started at EL[12]|CPUs started in inconsistent modes)' "$KERNEL_BOOT_EL_LOG" 2>/dev/null)"
    if [ -n "$kbe_line" ]; then
        KERNEL_BOOT_EL_SOURCE=hyp_mode_check
        case "$kbe_line" in
            *"started at EL1"*) KERNEL_BOOT_EL=EL1 ;;
            *"started at EL2"*) KERNEL_BOOT_EL=EL2 ;;
            *) KERNEL_BOOT_EL=mixed ;;
        esac
    else
        kbe_line="$(grep -m1 -E 'kvm( \[[0-9]+\])?: (HYP mode not available|.*mode initialized successfully)' "$KERNEL_BOOT_EL_LOG" 2>/dev/null)"
        if [ -n "$kbe_line" ]; then
            KERNEL_BOOT_EL_SOURCE=kvm
            case "$kbe_line" in
                *"HYP mode not available"*) KERNEL_BOOT_EL=EL1 ;;
                *) KERNEL_BOOT_EL=EL2 ;;
            esac
        fi
    fi
    KERNEL_BOOT_EL_LINE="$kbe_line"
    [ "$KERNEL_BOOT_EL" != unknown ]
}

GUNYAH_WDT_DEV=/sys/bus/platform/devices/gunyah-wdt

# gunyah_add_evidence <item>: append one item to GUNYAH_EVIDENCE.
gunyah_add_evidence() {
    if [ -n "$GUNYAH_EVIDENCE" ]; then
        GUNYAH_EVIDENCE="$GUNYAH_EVIDENCE, $1"
    else
        GUNYAH_EVIDENCE="$1"
    fi
}

# gunyah_collect_evidence [<boot-log-file>]
# Look for runtime proof that Linux runs as a Gunyah guest and log each item.
# Gunyah-specific items:
#   gunyah-wdt platform device: qcom_scm registers it only when the SMCCC
#     hypervisor UUID is Gunyah's (drivers/firmware/qcom/qcom_scm.c,
#     qcom_scm_gunyah_wdt_init);
#   an enabled reserved-memory node named gunyah* (board DT carve-out for the
#     hypervisor, e.g. gunyah-hyp@80000000, gunyah-md@91a80000);
#   a DT node whose compatible carries "gunyah".
# Hypervisor-guest item (not Gunyah-specific), read from <boot-log-file>:
#   "arm-pv: using stolen time PV" (arch/arm64/kernel/paravirt.c
#     pv_time_init, printed only when a hypervisor answers
#     ARM_SMCCC_HV_PV_TIME_FEATURES), counted only on a Qualcomm SCM platform
#     (an enabled qcom,scm DT node), whose hypervisor is Gunyah when Linux
#     does not own EL2.
# Sets GUNYAH_EVIDENCE (items separated by ", ", empty when none),
# GUNYAH_EVIDENCE_SPECIFIC (1 when a Gunyah-specific item was found) and
# GUNYAH_DT_ROOT. Returns 0 when at least one item was found, 1 otherwise.
gunyah_collect_evidence() {
    GUNYAH_EVIDENCE=""
    GUNYAH_EVIDENCE_SPECIFIC=0
    GUNYAH_DT_ROOT="$(dt_runtime_root 2>/dev/null)"
    if [ -e "$GUNYAH_WDT_DEV" ]; then
        log_info "Gunyah evidence: gunyah-wdt platform device $GUNYAH_WDT_DEV present"
        gunyah_add_evidence "gunyah-wdt platform device"
        GUNYAH_EVIDENCE_SPECIFIC=1
    else
        log_info "Gunyah evidence: no gunyah-wdt platform device ($GUNYAH_WDT_DEV)"
    fi
    gce_scm=""
    if [ -n "$GUNYAH_DT_ROOT" ]; then
        gce_nodes="$(dt_list_enabled_reserved_memory_nodes "$GUNYAH_DT_ROOT" 2>/dev/null)"
        for gce_node in $gce_nodes; do
            gce_name="${gce_node##*/}"
            case "$gce_name" in
                gunyah*)
                    log_info "Gunyah evidence: enabled reserved-memory node $gce_node"
                    gunyah_add_evidence "DT reserved-memory $gce_name"
                    GUNYAH_EVIDENCE_SPECIFIC=1
                    ;;
            esac
        done
        while read -r gce_path gce_status; do
            [ -n "$gce_path" ] || continue
            if [ "$gce_status" = okay ]; then
                log_info "Gunyah evidence: enabled DT node $gce_path with a gunyah compatible"
                gunyah_add_evidence "DT compatible node $gce_path"
                GUNYAH_EVIDENCE_SPECIFIC=1
            else
                log_info "Gunyah evidence not counted: DT node $gce_path status=$gce_status"
            fi
        done <<EOF
$(dt_compatible_node_status "$GUNYAH_DT_ROOT" 'gunyah' 2>/dev/null | tr '|' ' ')
EOF
        gce_scm_nodes="$(dt_compatible_node_status "$GUNYAH_DT_ROOT" "^qcom,scm\$" 2>/dev/null | tr '|' ' ')"
        gce_scm="$(printf '%s\n' "$gce_scm_nodes" | awk '$2 == "okay" { print $1; exit }')"
        [ -n "$gce_scm" ] || gce_scm="none"
        log_info "Gunyah evidence: DT root $GUNYAH_DT_ROOT scanned (reserved-memory node names gunyah*, compatible containing gunyah; enabled qcom,scm node: $gce_scm)"
    else
        gce_scm="none"
        log_info "Gunyah evidence: no runtime device tree root (/sys/firmware/devicetree/base, /proc/device-tree)"
    fi
    gce_pv=""
    gce_log="${1:-}"
    [ -n "$gce_log" ] || gce_log="(no boot log given)"
    if [ -r "$gce_log" ]; then
        gce_pv="$(grep -m1 'arm-pv: using stolen time PV' "$gce_log" 2>/dev/null)"
    fi
    if [ -z "$gce_pv" ]; then
        log_info "Hypervisor-guest evidence: no 'arm-pv: using stolen time PV' line in $gce_log"
    elif [ "$gce_scm" = none ]; then
        log_info "Hypervisor-guest evidence not counted: '$gce_pv' but no enabled qcom,scm DT node, so the hypervisor is not known to be Gunyah"
    else
        log_info "Hypervisor-guest evidence: '$gce_pv' on a Qualcomm SCM platform ($gce_scm)"
        gunyah_add_evidence "stolen-time PV from the hypervisor on a qcom,scm platform ($gce_pv)"
    fi
    [ -n "$GUNYAH_EVIDENCE" ]
}

# gunyah_wdt_check
# Check the Gunyah watchdog path that qcom_scm sets up under Gunyah. Read-only:
# the watchdog is never opened, because systemd or another service may own it.
# Call after gunyah_collect_evidence.
# Status: 0 the gunyah-wdt device is bound to the gunyah-wdt driver and its
# watchdog device is registered, 1 fault, 2 not judged: not registered by
# design (the DT has an available qcom,kpss-wdt or arm,sbsa-gwdt node, so
# qcom_scm leaves the emulated watchdog to that driver), or absent while only
# hypervisor-guest evidence identified the board, which does not prove the
# Gunyah UUID that qcom_scm checks, or registered but unbound on a kernel whose
# readable config has CONFIG_GUNYAH_WATCHDOG absent or n (driver not built).
# GUNYAH_WDT_REASON names the deciding path or value in every case.
gunyah_wdt_check() {
    GUNYAH_WDT_REASON=""
    if [ ! -e "$GUNYAH_WDT_DEV" ]; then
        gwc_dt=""
        if [ -n "${GUNYAH_DT_ROOT:-}" ]; then
            gwc_dt="$(dt_compatible_node_status "$GUNYAH_DT_ROOT" '^(qcom,kpss-wdt|arm,sbsa-gwdt)$' 2>/dev/null | tr '|' ' ')"
        fi
        while read -r gwc_path gwc_status; do
            [ -n "$gwc_path" ] || continue
            log_info "DT watchdog node $gwc_path status=$gwc_status"
            if [ "$gwc_status" = okay ]; then
                GUNYAH_WDT_REASON="gunyah-wdt not registered by design: DT watchdog $gwc_path is available, so qcom_scm_gunyah_wdt_init() leaves the watchdog to its driver"
                return 2
            fi
        done <<EOF
$gwc_dt
EOF
        gwc_list="$(printf '%s\n' "$gwc_dt" | grep . | tr '\n' ',' | sed 's/,$//')"
        [ -n "$gwc_list" ] || gwc_list="none found"
        if [ "${GUNYAH_EVIDENCE_SPECIFIC:-0}" != 1 ]; then
            GUNYAH_WDT_REASON="no $GUNYAH_WDT_DEV and no available qcom,kpss-wdt or arm,sbsa-gwdt DT node (nodes with status: $gwc_list), but only hypervisor-guest evidence identified the board, which does not prove the Gunyah UUID qcom_scm checks"
            return 2
        fi
        gwc_err="$(get_kernel_log 2>/dev/null | grep -m1 'Failed to register Gunyah watchdog device')"
        [ -n "$gwc_err" ] || gwc_err="no registration error line in the kernel log"
        GUNYAH_WDT_REASON="no $GUNYAH_WDT_DEV although no qcom,kpss-wdt or arm,sbsa-gwdt DT node is available (nodes with status: $gwc_list), so qcom_scm did not register the Gunyah watchdog: $gwc_err"
        return 1
    fi
    gwc_drv="$(platform_device_driver_name "$GUNYAH_WDT_DEV" 2>/dev/null)"
    [ -n "$gwc_drv" ] || gwc_drv="no driver"
    log_info "gunyah-wdt driver binding: $gwc_drv"
    if [ "$gwc_drv" != "gunyah-wdt" ]; then
        gwc_src="$(kernel_config_source 2>/dev/null | cut -d'|' -f1)"
        gwc_cfg=""
        if [ -n "$gwc_src" ]; then
            gwc_cfg="$(kernel_config_state CONFIG_GUNYAH_WATCHDOG 2>/dev/null)" || gwc_cfg="absent"
        fi
        case "$gwc_cfg" in
            absent|n)
                GUNYAH_WDT_REASON="gunyah-wdt registered by qcom_scm but CONFIG_GUNYAH_WATCHDOG=$gwc_cfg in $gwc_src: driver not built"
                return 2
                ;;
            "")
                gwc_cfg="unknown, kernel config not readable"
                ;;
        esac
        GUNYAH_WDT_REASON="$GUNYAH_WDT_DEV is registered but bound to '$gwc_drv', expected the gunyah-wdt driver (CONFIG_GUNYAH_WATCHDOG=$gwc_cfg)"
        return 1
    fi
    for gwc_wd in "$GUNYAH_WDT_DEV"/watchdog/watchdog*; do
        [ -d "$gwc_wd" ] || continue
        gwc_id="$(kernel_attribute_value "$gwc_wd/identity" 2>/dev/null)"
        [ -n "$gwc_id" ] || gwc_id="unreadable, no watchdog sysfs"
        gwc_attrs=""
        for gwc_attr in state timeout min_timeout max_timeout; do
            gwc_val="$(kernel_attribute_value "$gwc_wd/$gwc_attr" 2>/dev/null)"
            [ -n "$gwc_val" ] || gwc_val=unreadable
            gwc_attrs="$gwc_attrs $gwc_attr=$gwc_val"
        done
        log_info "gunyah-wdt watchdog ${gwc_wd##*/}: identity='$gwc_id'$gwc_attrs"
        case "$gwc_id" in
            "Gunyah Watchdog"|"unreadable, no watchdog sysfs")
                GUNYAH_WDT_REASON="gunyah-wdt bound, /dev/${gwc_wd##*/} identity='$gwc_id'"
                return 0
                ;;
        esac
        GUNYAH_WDT_REASON="${gwc_wd##*/} under gunyah-wdt reports identity '$gwc_id', expected 'Gunyah Watchdog'"
        return 1
    done
    GUNYAH_WDT_REASON="gunyah-wdt is bound but registered no watchdog device under $GUNYAH_WDT_DEV/watchdog"
    return 1
}

# gunyah_dmesg_check <label>
# Annotated kernel-log scan of Gunyah and resource-manager lines through
# scan_dmesg_errors (parameters, benign and counted lines with their rules and
# a summary go to stdout; artifacts under ./results/dmesg_<label>). The module
# regex also matches device-name prefixes such as "gunyah-wdt gunyah-wdt:".
# Status: 0 clean, 1 counted errors (GUNYAH_DMESG_REASON names the first
# counted line), 2 kernel log unreadable (GUNYAH_DMESG_REASON says why).
gunyah_dmesg_check() {
    GUNYAH_DMESG_REASON=""
    gdc_dir="./results/dmesg_$1"
    log_info "$1: kernel-log scan of Gunyah/RM lines, output $gdc_dir"
    if scan_dmesg_errors "$gdc_dir" 'gunyah[[:alnum:]_-]*|gh[_-]rm|rsc_mgr|resource.?manager'; then
        GUNYAH_DMESG_REASON="${DMESG_ERROR_COUNT:-?} counted Gunyah/RM kernel-log line(s), first: ${DMESG_FIRST_ERROR:-see $gdc_dir/dmesg_errors.log}"
        return 1
    fi
    if [ "${DMESG_ACCESS_STATUS:-unavailable}" != "available" ]; then
        GUNYAH_DMESG_REASON="kernel log unreadable (provider=${DMESG_ACCESS_PROVIDER:-?} rc=${DMESG_ACCESS_RC:-?}, see $gdc_dir/dmesg_access.log)"
        return 2
    fi
    return 0
}

# gunyah_guest_prereq
# Shared prerequisite gate of the Gunyah guest suites. Ends the suite through
# test_result_finish: SKIP on a non-arm64 target, an EL2 (KVM host) boot, a
# missing boot-EL line with /dev/kvm present, or no hypervisor-guest evidence;
# FAIL on CPUs booted at inconsistent levels. Returns when the board is a
# Gunyah guest; GUNYAH_EVIDENCE and KERNEL_BOOT_EL_* describe it.
gunyah_guest_prereq() {
    ggp_arch="$(uname -m 2>/dev/null)"
    if [ "$ggp_arch" != "aarch64" ]; then
        test_result_finish SKIP "not an arm64 target (uname -m=$ggp_arch): Gunyah runs only on arm64"
    fi
    mkdir -p ./results || test_result_finish FAIL "cannot create $(pwd)/results for the boot log"
    kernel_boot_el ./results/kernel_boot.log
    log_info "Boot EL: $KERNEL_BOOT_EL (source=$KERNEL_BOOT_EL_SOURCE, lines=$KERNEL_BOOT_EL_LINES, line: ${KERNEL_BOOT_EL_LINE:-none})"
    case "$KERNEL_BOOT_EL" in
        EL2)
            test_result_finish SKIP "Linux booted at EL2, so it owns the hypervisor level (KVM host), not a Gunyah guest: $KERNEL_BOOT_EL_LINE"
            ;;
        mixed)
            test_result_finish FAIL "CPUs booted at inconsistent exception levels: $KERNEL_BOOT_EL_LINE"
            ;;
        unknown)
            if [ -e /dev/kvm ]; then
                test_result_finish SKIP "KVM host: /dev/kvm is present and no boot-EL line is left in $KERNEL_BOOT_EL_LINES kernel-log lines"
            fi
            ;;
    esac
    if ! gunyah_collect_evidence "$KERNEL_BOOT_EL_LOG"; then
        test_result_finish SKIP "no hypervisor-guest evidence visible to Linux: no $GUNYAH_WDT_DEV, no enabled gunyah reserved-memory or compatible DT node, no stolen-time line; boot EL=$KERNEL_BOOT_EL"
    fi
    log_info "Gunyah guest identified by: $GUNYAH_EVIDENCE"
    return 0
}
