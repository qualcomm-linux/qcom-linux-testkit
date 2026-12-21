#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Qualcomm Data Capture and Compare (DCC) helpers.
#
# The qcom-dcc driver (drivers/misc/qcom-dcc.c) names its debugfs directory
# after KBUILD_MODNAME, which kbuild derives from qcom-dcc.o with '-' mapped
# to '_'. It exposes per-link-list "config" and "enable" files under
# /sys/kernel/debug/qcom_dcc/<device>/<n>/, global "trigger", "ready" and
# "config_reset" files under /sys/kernel/debug/qcom_dcc/, and the capture
# SRAM as /dev/dcc_sram. dcc_locate discovers the directory at runtime. The
# qcom-dcc-dev module instantiates the device for supported SoC IDs and
# enables the per-SoC default link lists at probe. The ABI is documented in
# Documentation/ABI/testing/debugfs-driver-dcc.
#
# Suites snapshot every list with dcc_snapshot before changing anything and
# call dcc_restore from cleanup. The driver has no per-list delete, so a
# changed configuration is restored by disabling every list, resetting the
# configuration and replaying the saved lists in order.

# shellcheck disable=SC2034 # DCC_* results are read by sourcing runners.
DCC_DEBUGFS_BASE="${DCC_DEBUGFS_BASE:-/sys/kernel/debug}"
DCC_DEBUGFS_ROOT="$DCC_DEBUGFS_BASE/qcom_dcc"
DCC_SRAM_DEV="/dev/dcc_sram"
DCC_DEV_DIR=""
DCC_REASON=""
DCC_DEBUGFS_MOUNTED=0
DCC_MODULES_LOADED=""

# dcc_mount_debugfs
# Mount debugfs when it is not mounted. Sets DCC_DEBUGFS_MOUNTED=1 when this
# call mounted it. Returns 1 when debugfs is unavailable.
dcc_mount_debugfs() {
    if awk '$2 == "/sys/kernel/debug" && $3 == "debugfs" { f = 1 } END { exit !f }' /proc/mounts 2>/dev/null; then
        return 0
    fi
    [ -d /sys/kernel/debug ] || return 1
    mount -t debugfs debugfs /sys/kernel/debug 2>/dev/null || return 1
    DCC_DEBUGFS_MOUNTED=1
}

# dcc_release_environment
# Unmount debugfs and unload modules only when this test mounted or loaded them.
dcc_release_environment() {
    for dre_mod in $DCC_MODULES_LOADED; do
        modprobe -r "$dre_mod" >/dev/null 2>&1 ||
            log_warn "Module $dre_mod loaded by this test is still in use"
    done
    DCC_MODULES_LOADED=""
    if [ "$DCC_DEBUGFS_MOUNTED" -eq 1 ]; then
        umount /sys/kernel/debug 2>/dev/null ||
            log_warn "debugfs mounted by this test could not be unmounted"
        DCC_DEBUGFS_MOUNTED=0
    fi
}

# dcc_device_dir_in <root>
# Print the per-device directory under a DCC debugfs root, the one holding
# numbered link list directories with a config file.
dcc_device_dir_in() {
    for ddi_dev in "$1"/*; do
        for ddi_list in "$ddi_dev"/[0-9]*; do
            [ -e "$ddi_list/config" ] || continue
            printf '%s\n' "$ddi_dev"
            return 0
        done
    done
    return 1
}

# dcc_find_interface
# Set DCC_DEBUGFS_ROOT and DCC_DEV_DIR to the DCC debugfs interface. The
# kbuild name qcom_dcc is tried first, then qcom-dcc, then any debugfs
# directory holding trigger, config_reset and a <device>/<n>/config list.
# Returns 1 when no interface is present.
dcc_find_interface() {
    for dfi_root in "$DCC_DEBUGFS_BASE/qcom_dcc" "$DCC_DEBUGFS_BASE/qcom-dcc"; do
        [ -d "$dfi_root" ] || continue
        dfi_dev=$(dcc_device_dir_in "$dfi_root") || continue
        DCC_DEBUGFS_ROOT=$dfi_root
        DCC_DEV_DIR=$dfi_dev
        return 0
    done
    for dfi_root in "$DCC_DEBUGFS_BASE"/*; do
        [ -e "$dfi_root/trigger" ] || continue
        [ -e "$dfi_root/config_reset" ] || continue
        dfi_dev=$(dcc_device_dir_in "$dfi_root") || continue
        DCC_DEBUGFS_ROOT=$dfi_root
        DCC_DEV_DIR=$dfi_dev
        return 0
    done
    DCC_DEV_DIR=""
    return 1
}

# dcc_locate
# Find the DCC debugfs interface and SRAM node, loading modular drivers when
# the kernel configuration builds them as modules. Sets DCC_DEV_DIR and
# DCC_REASON. Returns 0 ready, 2 not applicable to this image or SoC,
# 1 when the image enables DCC but the device is missing or unusable.
dcc_locate() {
    DCC_REASON=""
    if ! dcc_mount_debugfs; then
        DCC_REASON="debugfs is not mounted at /sys/kernel/debug and could not be mounted, the DCC interface lives in debugfs"
        return 2
    fi
    dl_cfg=$(kernel_config_state CONFIG_QCOM_DCC 2>/dev/null || printf '%s\n' unknown)
    dl_dev_cfg=$(kernel_config_state CONFIG_QCOM_DCC_DEV 2>/dev/null || printf '%s\n' unknown)
    if ! dcc_find_interface; then
        for dl_mod in qcom-dcc qcom-dcc-dev; do
            if ! is_module_loaded "$(printf '%s\n' "$dl_mod" | tr '-' '_')" &&
               modprobe "$dl_mod" >/dev/null 2>&1; then
                DCC_MODULES_LOADED="$dl_mod $DCC_MODULES_LOADED"
            fi
        done
        dcc_find_interface || true
    fi
    if [ -z "$DCC_DEV_DIR" ]; then
        case "$dl_cfg" in
            y|m) ;;
            unknown)
                DCC_REASON="No DCC debugfs interface under $DCC_DEBUGFS_BASE and the kernel config is unreadable, DCC is enabled only by kernels with CONFIG_QCOM_DCC (qcom_debug.config, applied by the meta-qcom debug image profile with DEBUG_BUILD=1)"
                return 2
                ;;
            *)
                DCC_REASON="CONFIG_QCOM_DCC=$dl_cfg, DCC is enabled only by debug kernels, run on a meta-qcom debug image (DEBUG_BUILD=1 merges qcom_debug.config)"
                return 2
                ;;
        esac
        case "$dl_dev_cfg" in
            y|m|unknown) ;;
            *)
                DCC_REASON="CONFIG_QCOM_DCC=$dl_cfg but CONFIG_QCOM_DCC_DEV=$dl_dev_cfg, no DCC device instance is created"
                return 2
                ;;
        esac
        if dmesg 2>/dev/null | grep -q 'DCC: Invalid SoC ID'; then
            DCC_REASON="The qcom-dcc-dev device table does not list this SoC (kernel logged 'DCC: Invalid SoC ID'), DCC is not supported on this SoC by this kernel"
            return 2
        fi
        DCC_REASON="CONFIG_QCOM_DCC=$dl_cfg CONFIG_QCOM_DCC_DEV=$dl_dev_cfg but no DCC device registered under $DCC_DEBUGFS_BASE/qcom_dcc, check the kernel log for qcom-dcc probe errors"
        return 1
    fi
    if [ ! -c "$DCC_SRAM_DEV" ]; then
        DCC_REASON="DCC debugfs exists at $DCC_DEV_DIR but $DCC_SRAM_DEV is missing, the driver did not register its SRAM misc device"
        return 1
    fi
    for dl_file in trigger config_reset; do
        if [ ! -e "$DCC_DEBUGFS_ROOT/$dl_file" ]; then
            DCC_REASON="DCC global control $DCC_DEBUGFS_ROOT/$dl_file is missing"
            return 1
        fi
    done
    return 0
}

# dcc_lists
# Print the link list numbers in ascending order.
dcc_lists() {
    for dls in "$DCC_DEV_DIR"/*; do
        [ -e "$dls/config" ] || continue
        printf '%s\n' "${dls##*/}"
    done | sort -n
}

# dcc_list_enabled <list>
# Return 0 when the list reads enabled (Y).
dcc_list_enabled() {
    [ "$(cat "$DCC_DEV_DIR/$1/enable" 2>/dev/null)" = "Y" ]
}

# dcc_snapshot <dir>
# Save each list's configuration text and enable state.
dcc_snapshot() {
    mkdir -p "$1" || return 1
    for dsn in $(dcc_lists); do
        cat "$DCC_DEV_DIR/$dsn/config" >"$1/list-$dsn.config" 2>/dev/null || return 1
        cat "$DCC_DEV_DIR/$dsn/enable" >"$1/list-$dsn.enable" 2>/dev/null || return 1
    done
}

# dcc_matches_snapshot <dir>
# Return 0 when every list's configuration and enable state equal the snapshot.
dcc_matches_snapshot() {
    dms_tmp="$1/.current"
    for dms in $(dcc_lists); do
        cat "$DCC_DEV_DIR/$dms/config" >"$dms_tmp" 2>/dev/null || return 1
        cmp -s "$dms_tmp" "$1/list-$dms.config" || return 1
        [ "$(cat "$DCC_DEV_DIR/$dms/enable" 2>/dev/null)" = "$(cat "$1/list-$dms.enable")" ] || return 1
    done
    rm -f "$dms_tmp"
}

# dcc_write <file> <text>
# Write text to a DCC control file and return the write status.
dcc_write() {
    printf '%s\n' "$2" >"$1" 2>/dev/null
}

# dcc_replay_config <list> <config-file>
# Write a saved configuration back to a list, one instruction per write.
dcc_replay_config() {
    while IFS= read -r drc_line || [ -n "$drc_line" ]; do
        [ -n "$drc_line" ] || continue
        dcc_write "$DCC_DEV_DIR/$1/config" "$drc_line" || return 1
    done <"$2"
}

# dcc_restore <dir>
# Restore the snapshot taken by dcc_snapshot. A matching state is left alone.
# Otherwise every list is disabled, the configuration is reset, saved lists
# are replayed and previously enabled lists are enabled again in ascending
# list order. The original enable order cannot be recovered: probe enables
# the default lists in the per-SoC table order and debugfs exposes no enable
# order or SRAM base per list. The order only decides where each list's
# linked list and data sit in SRAM; the configured captures are identical.
# Returns 0 only when the final state matches the snapshot.
dcc_restore() {
    dcc_matches_snapshot "$1" && return 0
    for drs in $(dcc_lists); do
        if dcc_list_enabled "$drs"; then
            dcc_write "$DCC_DEV_DIR/$drs/enable" 0 || return 1
        fi
    done
    dcc_write "$DCC_DEBUGFS_ROOT/config_reset" 1 || return 1
    for drs in $(dcc_lists); do
        [ -s "$1/list-$drs.config" ] || continue
        dcc_replay_config "$drs" "$1/list-$drs.config" || return 1
    done
    for drs in $(dcc_lists); do
        if [ "$(cat "$1/list-$drs.enable")" = "Y" ]; then
            dcc_write "$DCC_DEV_DIR/$drs/enable" 1 || return 1
        fi
    done
    dcc_matches_snapshot "$1"
}

# dcc_free_list <snapshot-dir>
# Print the highest-numbered list that has no configuration and is disabled,
# so test instructions never mix with the driver's default lists.
dcc_free_list() {
    dfl_pick=""
    for dfl in $(dcc_lists); do
        [ -s "$1/list-$dfl.config" ] && continue
        [ "$(cat "$1/list-$dfl.enable")" = "Y" ] && continue
        dfl_pick=$dfl
    done
    [ -n "$dfl_pick" ] || return 1
    printf '%s\n' "$dfl_pick"
}

# dcc_gcc_read
# Print "<address> 1 ahb" for the first register of the enabled Qualcomm
# global clock controller (GCC) in the runtime device tree. Requires
# functestlib.sh. GCC offset 0 is the GPLL0 mode register (gcc_gpll0 .offset
# 0x0 in the gcc-<soc>.c drivers), GCC is in the always-on CX domain, and the
# qcs615 kernel default list reads the same register over AHB, so one word
# there is safe for a runtime software-triggered capture. The kernel default
# lists are not: they are meant for crash-time capture, and a software trigger
# with them enabled reset lemans, monaco, kodiak, pakala and shikra boards.
dcc_gcc_read() {
    dgr_root=$(dt_runtime_root) || return 1
    for dgr_node in "$dgr_root"/clock-controller@* "$dgr_root"/soc*/clock-controller@*; do
        [ -d "$dgr_node" ] || continue
        dt_property_text "$dgr_node" compatible 2>/dev/null |
            grep -Eq '(^| )qcom,([a-z0-9]+-gcc|gcc-[a-z0-9]+)( |$)' || continue
        dt_node_enabled "$dgr_node" || continue
        dgr_addr=${dgr_node##*@}
        case "$dgr_addr" in
            ''|*[!0-9a-fA-F]*) continue ;;
        esac
        printf '0x%s 1 ahb\n' "$dgr_addr"
        return 0
    done
    return 1
}

# dcc_poison_words <sram-file>
# Count 32-bit SRAM words still holding the driver's 0xdededede fill pattern.
dcc_poison_words() {
    od -An -v -tx4 "$1" 2>/dev/null |
        awk '{ for (i = 1; i <= NF; i++) if ($i == "dededede") n++ } END { print n + 0 }'
}

# dcc_read_sram <file>
# Copy the complete DCC SRAM to a file. Returns 1 when it is empty.
dcc_read_sram() {
    cat "$DCC_SRAM_DEV" >"$1" 2>/dev/null || return 1
    [ -s "$1" ]
}

# dcc_sram_cleared <sram-file>
# Return 0 when every SRAM byte is zero. dcc_enable clears the whole SRAM
# when the programmed lists and their data no longer fit, so an all-zero
# SRAM after a rejected enable identifies an SRAM-full condition.
dcc_sram_cleared() {
    [ -s "$1" ] || return 1
    od -An -v -tx1 "$1" 2>/dev/null |
        awk '{ for (i = 1; i <= NF; i++) if ($i != "00") { nz = 1; exit } } END { exit nz }'
}
