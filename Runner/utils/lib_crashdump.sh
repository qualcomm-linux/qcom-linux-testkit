#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Qualcomm crash dump controls: the qcom_scm download_mode and minidump_dest
# parameters and the Memory Dump V2 (msm_mem_dump) device.
#
# download_mode selects what boot firmware does after a crash: off reboots,
# full or mini keeps the target in crash dump mode for a dump. The kernel
# applies a write through an SCM call or the TCSR download-mode register and
# only logs a failure. The parameter reads back the value the kernel cached,
# not the register, so a write is known to be accepted, not applied. The
# secure debug image (SDI) is disabled only at probe, never by a later
# write. The ABI is in drivers/firmware/qcom/qcom_scm.c of the running
# kernel. Memory Dump V2 (drivers/firmware/qcom/memory_dump_v2.c, debug
# builds) registers the per-SoC dump table with the firmware and exposes the
# CPUSS register dump list on the msm_mem_dump platform device.

# shellcheck disable=SC2034 # CRASHDUMP_* values are read by sourcing runners.
CRASHDUMP_PARAM_DIR="/sys/module/qcom_scm/parameters"
CRASHDUMP_MEMDUMP_DEVICE="/sys/bus/platform/devices/msm_mem_dump"
CRASHDUMP_REASON=""
CRASHDUMP_SDI_STATE=""
# Kernel messages that report a download mode the firmware did not take. A
# rejected value only logs "qcom_scm: err: <errno>", which is not a failure.
CRASHDUMP_MODE_ERRORS='failed to set download mode|No available mechanism for setting download mode'
# Memory Dump V2 setup failures (memory_dump_v2.c and memory_dump_dev.c).
CRASHDUMP_MEMDUMP_ERRORS='mem dump base table|mem dump apps data table register failed|Memory Dump table set up is failed|Data dump setup failed|Failed to create shm bridge|Fail to create files for (cpuss register|spr) dump|Failed to register memory dump platform device|msm_mem_dump.*Invalid SoC ID'

# crashdump_param_file <download_mode|minidump_dest>
# Print the qcom_scm parameter path. Returns 1 when it is not present.
crashdump_param_file() {
    [ -e "$CRASHDUMP_PARAM_DIR/$1" ] || return 1
    printf '%s\n' "$CRASHDUMP_PARAM_DIR/$1"
}

# crashdump_attr_read <file>
# Print the first line of a sysfs attribute without surrounding whitespace.
crashdump_attr_read() {
    car_value=$(head -n 1 "$1" 2>/dev/null) || return 1
    printf '%s\n' "$car_value" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

# crashdump_mode_normalize <value>
# Print the download_mode name for a value accepted by the parameter
# (off/0/n, full/on/1/y, mini, full,mini). Returns 1 for other values.
crashdump_mode_normalize() {
    case "$1" in
        off|0|n|N|no|false) printf '%s\n' off ;;
        full|on|1|y|Y|yes|true) printf '%s\n' full ;;
        mini) printf '%s\n' mini ;;
        full,mini) printf '%s\n' full,mini ;;
        *) return 1 ;;
    esac
}

# crashdump_mode_boot_default
# Print the download mode requested by qcom_scm.download_mode= on the kernel
# command line. Returns 1 when the command line does not set it.
crashdump_mode_boot_default() {
    cmbd_value=$(tr ' ' '\n' </proc/cmdline 2>/dev/null |
        awk -F= '$1 == "qcom_scm.download_mode" { v = substr($0, index($0, "=") + 1) } END { if (v != "") print v; else exit 1 }') ||
        return 1
    crashdump_mode_normalize "$cmbd_value"
}

# crashdump_mode_set <value> <evidence-dir> <label>
# Write download_mode. Returns 0 when the parameter accepted the value, it
# reads back and the kernel logged no failure, 1 when the write was
# rejected, 2 when it reads back another value and 3 when the kernel
# reported that the firmware did not take it. The read-back is the kernel's
# cached value (get_download_mode()), so 0 does not show the register state
# the firmware acts on, which cannot be read back, nor any SDI change (see
# crashdump_sdi_state). CRASHDUMP_REASON explains a failure; the kernel log
# window is kept in <evidence-dir>/download-mode-<label>.log.
crashdump_mode_set() {
    CRASHDUMP_REASON=""
    cms_file=$(crashdump_param_file download_mode) || {
        CRASHDUMP_REASON="qcom_scm has no download_mode parameter"
        return 1
    }
    cms_mark=$(kernel_log_mark 2>/dev/null || printf '0\n')
    if ! sysfs_attr_write "$cms_file" "$1" "$2/download-mode-$3.err"; then
        CRASHDUMP_REASON="writing download_mode=$1 failed: $(cat "$2/download-mode-$3.err" 2>/dev/null)"
        return 1
    fi
    cms_now=$(crashdump_attr_read "$cms_file" || printf 'unreadable\n')
    kernel_log_since "$cms_mark" "$2/download-mode-$3.log" 2>/dev/null || : >"$2/download-mode-$3.log"
    if cms_msg=$(grep -E "$CRASHDUMP_MODE_ERRORS" "$2/download-mode-$3.log" | head -n 1) && [ -n "$cms_msg" ]; then
        CRASHDUMP_REASON="the kernel could not apply download_mode=$1: $cms_msg"
        return 3
    fi
    cms_want=$(crashdump_mode_normalize "$1" || printf '%s\n' "$1")
    if [ "$cms_now" != "$cms_want" ]; then
        CRASHDUMP_REASON="download_mode reads back '$cms_now' after the parameter accepted $1"
        return 2
    fi
    return 0
}

# crashdump_sdi_state
# Print what qcom_scm_probe() did with the firmware's watchdog debug and
# secure debug image (SDI): "disabled" when it requested their disable,
# because the boot-time download mode was off or an enabled qcom,scm
# devicetree node has qcom,sdi-enabled, otherwise "firmware-default". The
# probe ignores the result of qcom_scm_disable_sdi() and logs nothing, so
# "disabled" means requested, not confirmed. A later download_mode
# write changes only the download-mode bits and never disables SDI, so with
# "firmware-default" a panic that hangs until a watchdog bite can still
# enter the SDI and RAM dump path after download_mode=off. The boot-time
# mode is qcom_scm.download_mode= on the kernel command line, else the
# built-in default: off, or full on kernels that have
# CONFIG_QCOM_SCM_DOWNLOAD_MODE_DEFAULT=y. The state is also left in
# CRASHDUMP_SDI_STATE and its evidence in CRASHDUMP_REASON, for callers
# that run it outside a command substitution.
crashdump_sdi_state() {
    CRASHDUMP_REASON=""
    CRASHDUMP_SDI_STATE=firmware-default
    css_nodes=$(dt_list_compatible_nodes qcom,scm 2>/dev/null || true)
    css_sdi=""
    for css_node in $css_nodes; do
        if [ -e "$css_node/qcom,sdi-enabled" ]; then
            css_sdi=$css_node
            break
        fi
    done
    if css_boot=$(crashdump_mode_boot_default); then
        css_src="set by qcom_scm.download_mode= on the kernel command line"
    elif kernel_config_is_enabled CONFIG_QCOM_SCM_DOWNLOAD_MODE_DEFAULT; then
        css_boot=full
        css_src="not on the kernel command line, CONFIG_QCOM_SCM_DOWNLOAD_MODE_DEFAULT=y"
    else
        css_boot=off
        css_src="not on the kernel command line, built-in default off"
    fi
    if [ -n "$css_sdi" ]; then
        CRASHDUMP_REASON="$css_sdi has qcom,sdi-enabled, so qcom_scm requested the SDI disable at probe; the result is not logged (boot-time download mode $css_boot: $css_src)"
        CRASHDUMP_SDI_STATE=disabled
    elif [ "$css_boot" = off ]; then
        CRASHDUMP_REASON="boot-time download mode off ($css_src), so qcom_scm requested the SDI disable at probe; the result is not logged"
        CRASHDUMP_SDI_STATE=disabled
    else
        css_list=$(printf '%s\n' "$css_nodes" | sed '/^$/d' | tr '\n' ' ' | sed 's/ $//')
        CRASHDUMP_REASON="boot-time download mode $css_boot ($css_src) and no qcom,scm node with qcom,sdi-enabled (${css_list:-no qcom,scm node found}): qcom_scm disables SDI only at probe when the boot mode is off, so the firmware's SDI setting stays and a runtime download_mode=off does not change it"
    fi
    printf '%s\n' "$CRASHDUMP_SDI_STATE"
    return 0
}

# crashdump_minidump_support
# Check that the minidump download modes (mini, full,mini) are applicable:
# an enabled qcom,scm node must declare qcom,dload-mode, the TCSR register
# whose mode bits qcom_scm_set_download_mode() programs (without it the
# kernel falls back to the boolean QCOM_SCM_BOOT_SET_DLOAD_MODE call, so mini
# would be applied as a full dump), and an sram phandle to the minidump
# configuration SRAM that the boot firmware reads on a warm reset
# (qcom_scm_map_minidump_sram()). Returns 0 when both are present, 1
# otherwise. CRASHDUMP_REASON holds the node, both properties and the SRAM
# node either way.
crashdump_minidump_support() {
    CRASHDUMP_REASON=""
    cmss_nodes=$(dt_list_compatible_nodes qcom,scm 2>/dev/null || true)
    if [ -z "$cmss_nodes" ]; then
        CRASHDUMP_REASON="the runtime device tree has no enabled qcom,scm node"
        return 1
    fi
    cmss_ev=""
    for cmss_node in $cmss_nodes; do
        cmss_dload=absent
        cmss_sram=absent
        dt_node_has_property "$cmss_node" qcom,dload-mode && cmss_dload="present ($(dt_property_hex "$cmss_node" qcom,dload-mode 2>/dev/null))"
        if cmss_ph=$(dt_property_hex "$cmss_node" sram 2>/dev/null) && [ -n "$cmss_ph" ]; then
            cmss_sram_node=$(dt_phandle_node "$(printf '%s' "$cmss_ph" | cut -c1-8)" 2>/dev/null || true)
            cmss_sram="phandle $cmss_ph -> ${cmss_sram_node:-unresolved}"
        fi
        cmss_ev="${cmss_ev:+$cmss_ev; }$cmss_node: qcom,dload-mode $cmss_dload, sram $cmss_sram"
        case "$cmss_dload:$cmss_sram" in
            absent:*|*:absent|*:*unresolved) ;;
            *)
                CRASHDUMP_REASON="$cmss_ev"
                return 0
                ;;
        esac
    done
    CRASHDUMP_REASON="$cmss_ev"
    return 1
}

# crashdump_mode_collects <value>
# Return 0 when the download mode keeps the target in crash dump mode.
crashdump_mode_collects() {
    case "$1" in
        full|mini|full,mini) return 0 ;;
    esac
    return 1
}

# crashdump_boot_errors <output-file>
# Save this boot's download mode failure messages. Returns 0 when there are
# any.
crashdump_boot_errors() {
    dmesg 2>/dev/null | grep -E "$CRASHDUMP_MODE_ERRORS" >"$1"
    [ -s "$1" ]
}

# crashdump_memdump_log <output-file> <errors-file>
# Save this boot's Memory Dump V2 messages, and its setup failures in
# <errors-file>. Returns 0 when the dump table set-up message is present.
crashdump_memdump_log() {
    dmesg 2>/dev/null | grep -Ei 'memory dump|mem dump|msm_mem_dump|mem_dump' >"$1"
    grep -E "$CRASHDUMP_MEMDUMP_ERRORS" "$1" >"$2" 2>/dev/null || : >"$2"
    grep -q 'MSM Memory Dump \(base\|apps data\) table set up' "$1"
}

# crashdump_memdump_ready <evidence-dir>
# Check that Memory Dump V2 registered its device and driver. Returns 0 when
# msm_mem_dump is bound, 1 when the kernel does not enable Memory Dump V2 (a
# non-debug build) and 2 when it is enabled but the device is missing or
# unbound. CRASHDUMP_REASON explains 1 and 2; the kernel messages are kept in
# <evidence-dir>/memdump-kernel.log and memdump-errors.log.
crashdump_memdump_ready() {
    CRASHDUMP_REASON=""
    cmr_v2=$(kernel_config_state_text CONFIG_QCOM_MEMORY_DUMP_V2)
    cmr_dev=$(kernel_config_state_text CONFIG_QCOM_MEMORY_DUMP_DEV)
    log_info "CONFIG_QCOM_MEMORY_DUMP_V2=$cmr_v2 CONFIG_QCOM_MEMORY_DUMP_DEV=$cmr_dev"
    crashdump_memdump_log "$1/memdump-kernel.log" "$1/memdump-errors.log" || true
    cmr_err=$(head -n 1 "$1/memdump-errors.log" 2>/dev/null)
    if [ ! -d "$CRASHDUMP_MEMDUMP_DEVICE" ]; then
        if ! kernel_config_is_enabled CONFIG_QCOM_MEMORY_DUMP_V2 ||
           ! kernel_config_is_enabled CONFIG_QCOM_MEMORY_DUMP_DEV; then
            CRASHDUMP_REASON="Memory Dump V2 is not enabled in this kernel (CONFIG_QCOM_MEMORY_DUMP_V2=$cmr_v2, CONFIG_QCOM_MEMORY_DUMP_DEV=$cmr_dev); the debug distribution enables both through arch/arm64/configs/qcom_debug.config"
            return 1
        fi
        CRASHDUMP_REASON="Memory Dump V2 is enabled but no msm_mem_dump device exists (soc_id $(cat /sys/devices/soc0/soc_id 2>/dev/null || printf 'unknown')): memory_dump_dev registers it only for SoCs listed in its dump tables${cmr_err:+ ($cmr_err)}"
        return 2
    fi
    cmr_drv=$(platform_device_driver_name "$CRASHDUMP_MEMDUMP_DEVICE" || true)
    if [ "$cmr_drv" != "msm_mem_dump" ]; then
        CRASHDUMP_REASON="msm_mem_dump is not bound to its driver (driver: ${cmr_drv:-none})${cmr_err:+: $cmr_err}"
        return 2
    fi
    return 0
}
