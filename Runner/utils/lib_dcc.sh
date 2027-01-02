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

# dcc_free_lists <snapshot-dir>
# Print every list that has no configuration and is disabled in the
# snapshot, highest-numbered first, so test lists stay clear of the driver's
# default lists. Return 1 when none is free.
dcc_free_lists() {
    dfls_any=1
    for dfls in $(dcc_lists | sort -rn); do
        [ -s "$1/list-$dfls.config" ] && continue
        [ "$(cat "$1/list-$dfls.enable")" = "Y" ] && continue
        printf '%s\n' "$dfls"
        dfls_any=0
    done
    return "$dfls_any"
}

# dcc_disable_enabled_lists
# Disable every enabled list and print their numbers on one line. A software
# trigger runs every enabled list, and the kernel default lists read
# registers that are not safe at runtime (a trigger with them enabled reset
# several boards), so tests disable them first and restore them from the
# dcc_snapshot afterwards. Return 1 when a list could not be disabled.
dcc_disable_enabled_lists() {
    ddel_out=""
    for ddel in $(dcc_lists); do
        dcc_list_enabled "$ddel" || continue
        dcc_write "$DCC_DEV_DIR/$ddel/enable" 0 || return 1
        ddel_out="$ddel_out $ddel"
    done
    printf '%s\n' "${ddel_out# }"
}

# dcc_first_live_word <sram-file>
# Print the index of the first 32-bit SRAM word that does not hold the
# driver's 0xdededede fill pattern, or -1 when every word holds it. Right
# after the first list is enabled, the SRAM is freshly filled, so this is
# where the driver placed that list's linked list.
dcc_first_live_word() {
    od -An -v -tx4 "$1" 2>/dev/null |
        awk '{ for (i = 1; i <= NF; i++) { if ($i != "dededede") { print n + 0; f = 1; exit } n++ } } END { if (!f) print -1 }'
}

# dcc_sram_log_changes <before-file> <after-file> <label> [max-lines]
# Log on the console the first live word of each dump and every 32-bit SRAM
# word that differs between them as "[label] word <n>: 0x<before> ->
# 0x<after>", at most [max-lines] (default 16) with a count of the rest.
# The changed words are what the triggers captured (or overwrote).
dcc_sram_log_changes() {
    log_info "[$3] list placement: first live word $(dcc_first_live_word "$1") before, $(dcc_first_live_word "$2") after, $(dcc_poison_words "$1") -> $(dcc_poison_words "$2") fill words of $(($(wc -c <"$1" | tr -d ' ') / 4))"
    od -An -v -tx4 "$1" 2>/dev/null | tr -s ' ' '\n' | sed '/^$/d' >"$2.words-before"
    od -An -v -tx4 "$2" 2>/dev/null | tr -s ' ' '\n' | sed '/^$/d' >"$2.words-after"
    awk -v max="${4:-16}" -v l="$3" '
        NR == FNR { b[FNR] = "w" $1; next }
        ("w" $1) != b[FNR] { n++; if (n <= max) printf "[%s] word %d: 0x%s -> 0x%s\n", l, FNR - 1, substr(b[FNR], 2), $1 }
        END { if (n > max) printf "[%s] ... %d of %d changed words omitted\n", l, n - max, n; if (!n) printf "[%s] no SRAM word changed\n", l }
    ' "$2.words-before" "$2.words-after" >"$2.changes"
    while IFS= read -r dslc_line; do
        log_info "$dslc_line"
    done <"$2.changes"
    rm -f "$2.words-before" "$2.words-after" "$2.changes"
    return 0
}

# dcc_config_reader <list> <expected-config> <reads> <output-file>
# Read the list's config, enable and the global ready file <reads> times, as
# a concurrent debugfs client would, and write "reads=N config_mismatch=N
# enable_mismatch=N ready_mismatch=N errors=N" to <output-file>. The list is
# expected to stay enabled with <expected-config> and DCC ready. Return 1
# when any read failed or did not match.
dcc_config_reader() {
    dcr_n=0
    dcr_cfg=0
    dcr_en=0
    dcr_rdy=0
    dcr_err=0
    while [ "$dcr_n" -lt "$3" ]; do
        dcr_n=$((dcr_n + 1))
        if dcr_val=$(cat "$DCC_DEV_DIR/$1/config" 2>/dev/null); then
            [ "$dcr_val" = "$2" ] || dcr_cfg=$((dcr_cfg + 1))
        else
            dcr_err=$((dcr_err + 1))
        fi
        if dcr_val=$(cat "$DCC_DEV_DIR/$1/enable" 2>/dev/null); then
            [ "$dcr_val" = Y ] || dcr_en=$((dcr_en + 1))
        else
            dcr_err=$((dcr_err + 1))
        fi
        if dcr_val=$(tr -d '\0\n' <"$DCC_DEBUGFS_ROOT/ready" 2>/dev/null); then
            [ "$dcr_val" = Y ] || dcr_rdy=$((dcr_rdy + 1))
        else
            dcr_err=$((dcr_err + 1))
        fi
    done
    printf 'reads=%s config_mismatch=%s enable_mismatch=%s ready_mismatch=%s errors=%s\n' \
        "$dcr_n" "$dcr_cfg" "$dcr_en" "$dcr_rdy" "$dcr_err" >"$4"
    [ $((dcr_cfg + dcr_en + dcr_rdy + dcr_err)) -eq 0 ]
}

# dcc_kernel_faults <kernel-log> <output-file>
# Save DCC fault evidence from a kernel log window: fault blocks whose header
# or stack names the qcom-dcc driver, and its busy, access-error or rejection
# messages, anchored on the "qcom-dcc <device>: " prefix. Return 0 when
# evidence was found.
dcc_kernel_faults() {
    {
        kernel_log_filter_faults "$1" 'qcom_dcc|dcc_' 2>/dev/null
        grep -E '(^|[] ])qcom-dcc [^ :]+: .*([Bb]usy|[Ee]rror|[Ii]nvalid|[Mm]alformed|[Ff]ail)' "$1" 2>/dev/null
    } >"$2"
    [ -s "$2" ]
}

# dcc_enable_list <list>
# Enable a programmed list. When the driver rejects it, return 3 if the
# kernel reports the list hardware-locked ("List N is already locked"), so
# another DCC owner such as firmware holds it, else 1. Sets DCC_REASON.
dcc_enable_list() {
    del_mark=$(kernel_log_mark 2>/dev/null || printf '0\n')
    dcc_write "$DCC_DEV_DIR/$1/enable" 1 && return 0
    del_log=$(mktemp "${TMPDIR:-/tmp}/dcc-enable.XXXXXX") || del_log=""
    if [ -n "$del_log" ] && kernel_log_since "$del_mark" "$del_log" &&
       grep -q "List $1 is already locked" "$del_log"; then
        rm -f "$del_log"
        DCC_REASON="DCC list $1 is locked by another DCC owner (the kernel logged 'List $1 is already locked')"
        return 3
    fi
    [ -z "$del_log" ] || rm -f "$del_log"
    DCC_REASON="Enabling DCC list $1 was rejected, see the kernel log for qcom-dcc errors"
    return 1
}

# dcc_program_read <list> <address> <words> <bus>
# Append the read instruction "R <address> <words> <bus>" to a list and check
# that the driver reports it in its normalized "R 0x%x 0x%x <bus>" form,
# which is printed on stdout. Sets DCC_REASON and returns 1 when the write
# is rejected or reads back differently.
dcc_program_read() {
    dpr_want=$(printf 'R 0x%x 0x%x %s' "$(($2))" "$(($3))" "$4")
    if ! dcc_write "$DCC_DEV_DIR/$1/config" "R $2 $3 $4"; then
        DCC_REASON="DCC list $1 rejected the read instruction 'R $2 $3 $4'"
        return 1
    fi
    dpr_got=$(cat "$DCC_DEV_DIR/$1/config" 2>/dev/null)
    if [ "$dpr_got" != "$dpr_want" ]; then
        DCC_REASON="DCC list $1 config reads '$dpr_got', expected '$dpr_want'"
        return 1
    fi
    printf '%s\n' "$dpr_want"
}

# dcc_trigger_repeat <count> <output-file>
# Fire the software trigger <count> times and write "triggers=N failed=N" to
# <output-file>. Return 1 when a trigger failed.
dcc_trigger_repeat() {
    dtr_n=0
    dtr_fail=0
    while [ "$dtr_n" -lt "$1" ]; do
        dtr_n=$((dtr_n + 1))
        dcc_write "$DCC_DEBUGFS_ROOT/trigger" 1 || dtr_fail=$((dtr_fail + 1))
    done
    printf 'triggers=%s failed=%s\n' "$dtr_n" "$dtr_fail" >"$2"
    [ "$dtr_fail" -eq 0 ]
}

# dcc_sram_reader <count> <scratch-file> <output-file>
# Read the whole SRAM <count> times through the scratch file, as a
# concurrent dump client would, and write "reads=N failed=N short=N" to
# <output-file>. A read is short when its size differs from the first one.
# Return 1 when a read failed or was short.
dcc_sram_reader() {
    dsr_n=0
    dsr_fail=0
    dsr_short=0
    dsr_size=""
    while [ "$dsr_n" -lt "$1" ]; do
        dsr_n=$((dsr_n + 1))
        if ! dcc_read_sram "$2"; then
            dsr_fail=$((dsr_fail + 1))
            continue
        fi
        dsr_now=$(wc -c <"$2" | tr -d ' ')
        [ -n "$dsr_size" ] || dsr_size=$dsr_now
        [ "$dsr_now" = "$dsr_size" ] || dsr_short=$((dsr_short + 1))
    done
    printf 'reads=%s failed=%s short=%s bytes=%s\n' "$dsr_n" "$dsr_fail" "$dsr_short" "${dsr_size:-0}" >"$3"
    [ $((dsr_fail + dsr_short)) -eq 0 ]
}

# dcc_sram_diff_words <before-file> <after-file>
# Print how many 32-bit words differ between two SRAM dumps, counting the
# size difference too. A disabled list must give 0 after a software trigger.
dcc_sram_diff_words() {
    od -An -v -tx4 "$1" 2>/dev/null | tr -s ' ' '\n' | sed '/^$/d' >"$2.diff-a"
    od -An -v -tx4 "$2" 2>/dev/null | tr -s ' ' '\n' | sed '/^$/d' >"$2.diff-b"
    awk 'NR == FNR { a[FNR] = "w" $1; na = FNR; next } { nb = FNR; if (a[FNR] != ("w" $1)) n++ }
        END { d = na - nb; if (d < 0) d = -d; print n + d }' "$2.diff-a" "$2.diff-b"
    rm -f "$2.diff-a" "$2.diff-b"
}

# dcc_sram_words <sram-file> <words-file>
# Write the SRAM as one lower-case 32-bit hex word per line, in SRAM order.
dcc_sram_words() {
    od -An -v -tx4 "$1" 2>/dev/null | tr -s ' ' '\n' | sed '/^$/d' >"$2"
}

# dcc_read_descriptor <address>
# Print, as 8 hex digits, the AHB read address word dcc_emit_read stores in
# the SRAM for <address>: (base >> 4) & GENMASK(27, 0) with the read and AHB
# bits clear (drivers/misc/qcom-dcc.c).
dcc_read_descriptor() {
    printf '%08x\n' $(((($1) >> 4) & 268435455))
}

# dcc_word_index <words-file> <hex-word>
# Print the index of the first word equal to <hex-word>, nothing when absent.
dcc_word_index() {
    awk -v w="$2" 'BEGIN { w = tolower(w) } tolower($1) == w { print NR - 1; exit }' "$1"
}

# dcc_word_at <words-file> <index>
# Print the word at <index>, nothing past the end.
dcc_word_at() {
    awk -v i="$2" 'NR == i + 1 { print $1; exit }' "$1"
}

# dcc_sram_filled_words <before-words> <after-words>
# Print "index:value" for every word that holds the 0xdededede fill pattern
# in <before-words> and something else in <after-words>: the words a
# trigger stored.
dcc_sram_filled_words() {
    awk 'NR == FNR { a[FNR] = "w" $1; next }
        a[FNR] == "wdededede" && $1 != "dededede" { print FNR - 1 ":" $1 }' "$1" "$2"
}

# dcc_enabled_lists
# Print the enabled link lists on one line, nothing when none is enabled.
dcc_enabled_lists() {
    dels_out=""
    for dels_l in $(dcc_lists); do
        dcc_list_enabled "$dels_l" && dels_out="$dels_out $dels_l"
    done
    printf '%s\n' "${dels_out# }"
}

# dcc_log_sram_words <label> <words-file> [max]
# Log the word count, the number of words that are not the 0xdededede fill
# and the first [max] (default 24) of them as "[label] word <line>:<value>".
dcc_log_sram_words() {
    log_info "[$1] SRAM words: $(wc -l <"$2" | tr -d ' '), live (not 0xdededede): $(grep -vc '^dededede$' "$2")"
    grep -vn '^dededede$' "$2" | head -n "${3:-24}" | sed "s/^/    [$1] word /"
}

# dcc_sram_bit_distance <sram-a> <sram-b>
# Print "<differing bits> <compared bits> <percent>" over the common length
# of two SRAM dumps. SRAM cells power up to a device-specific pattern, so a
# dump taken after the SRAM lost power is well under 50% apart from another
# power-up dump of the same board, while retained content is not.
dcc_sram_bit_distance() {
    od -An -v -tx1 "$1" 2>/dev/null | tr -s ' ' '\n' | sed '/^$/d' >"$2.bits-a"
    od -An -v -tx1 "$2" 2>/dev/null | tr -s ' ' '\n' | sed '/^$/d' >"$2.bits-b"
    awk 'function val(h) { return (index("0123456789abcdef", substr(h, 1, 1)) - 1) * 16 + index("0123456789abcdef", substr(h, 2, 1)) - 1 }
        NR == FNR { a[FNR] = $1; next }
        FNR in a {
            x = val(a[FNR]); y = val($1); n += 8
            for (k = 0; k < 8; k++) { if ((x % 2) != (y % 2)) d++; x = int(x / 2); y = int(y / 2) }
        }
        END { printf "%d %d %d\n", d, n, (n ? int(d * 100 / n) : 0) }' "$2.bits-a" "$2.bits-b"
    rm -f "$2.bits-a" "$2.bits-b"
}
