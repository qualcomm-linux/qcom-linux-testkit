#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Shared helpers for the Memory Dump V2 CPUSS dump suites. They drive the
# msm_mem_dump sysfs attributes of drivers/firmware/qcom/memory_dump_v2.c:
#   per-core and system register dump: core_reg_num, register_config,
#                                      register_reset, format_version
#   per-CPU SPR dump:                  spr_config, sprs_register_reset,
#                                      sprs_format_version
# Source after functestlib.sh. Callers set OUT_DIR before memdump_prepare.

# The driver keeps MAX_CORE_NUM per-CPU SPR slots: 12 at the meta-qcom
# linux-qcom-next SRCREV (qcom-next head moved to 18 with instance_id support).
MEMDUMP_MAX_CORE=${MEMDUMP_MAX_CORE:-12}

# memdump_prepare <required 0|1> <spr|reg|any>
# Check root, kernel config, the msm_mem_dump device, its driver binding and
# that the attribute sets are complete. Finishes the test with SKIP (FAIL when
# required is 1 and the feature is absent from the kernel) or FAIL on a broken
# probe. Sets MD_DEV, MD_HAS_SPR and MD_HAS_REG and prints the selection.
memdump_prepare() {
    mp_req=$1
    mp_need=$2
    MD_DEV=${MEMDUMP_DEVICE:-/sys/bus/platform/devices/msm_mem_dump}
    MD_HAS_SPR=0
    MD_HAS_REG=0
    # MEMDUMP_TEST_UID lets the offline host test run the argument and SKIP
    # paths without root; it is unset on targets.
    if [ "${MEMDUMP_TEST_UID:-$(id -u 2>/dev/null)}" != 0 ]; then
        test_result_finish SKIP "Memory Dump V2 sysfs configuration needs root"
    fi
    mp_v2=$(kernel_config_state CONFIG_QCOM_MEMORY_DUMP_V2 2>/dev/null || printf 'unknown\n')
    mp_dev=$(kernel_config_state CONFIG_QCOM_MEMORY_DUMP_DEV 2>/dev/null || printf 'unknown\n')
    log_info "Selection: device=$MD_DEV CONFIG_QCOM_MEMORY_DUMP_V2=$mp_v2 CONFIG_QCOM_MEMORY_DUMP_DEV=$mp_dev required=$mp_req need=$mp_need soc_id=$(cat /sys/devices/soc0/soc_id 2>/dev/null || printf unknown) nproc=$(getconf _NPROCESSORS_CONF 2>/dev/null || printf '?')"
    if [ ! -d "$MD_DEV" ]; then
        if ! kernel_config_is_enabled CONFIG_QCOM_MEMORY_DUMP_V2 ||
           ! kernel_config_is_enabled CONFIG_QCOM_MEMORY_DUMP_DEV; then
            test_result_finish_unavailable "$mp_req" "Memory Dump V2 is not enabled in this kernel (CONFIG_QCOM_MEMORY_DUMP_V2=$mp_v2, CONFIG_QCOM_MEMORY_DUMP_DEV=$mp_dev); the debug distribution enables both through qcom_debug.config"
        fi
        test_result_finish SKIP "Memory Dump V2 is enabled but there is no msm_mem_dump device: memory_dump_dev registers it only for SoCs in its dump tables"
    fi
    mp_drv=$(platform_device_driver_name "$MD_DEV" || true)
    if [ "$mp_drv" != "msm_mem_dump" ]; then
        test_result_finish FAIL "msm_mem_dump is not bound to the Memory Dump V2 driver (driver: ${mp_drv:-none}), its dump table was not set up"
    fi
    mp_miss=""
    mp_n=0
    for mp_a in spr_config sprs_register_reset sprs_format_version; do
        if [ -e "$MD_DEV/$mp_a" ]; then mp_n=$((mp_n + 1)); else mp_miss="$mp_miss $mp_a"; fi
    done
    if [ "$mp_n" -eq 3 ]; then
        MD_HAS_SPR=1
    elif [ "$mp_n" -gt 0 ]; then
        test_result_finish FAIL "The per-CPU SPR dump attribute set is incomplete, missing:$mp_miss (sysfs file creation failed in the driver)"
    fi
    mp_miss=""
    mp_n=0
    for mp_a in core_reg_num register_config register_reset format_version; do
        if [ -e "$MD_DEV/$mp_a" ]; then mp_n=$((mp_n + 1)); else mp_miss="$mp_miss $mp_a"; fi
    done
    if [ "$mp_n" -eq 4 ]; then
        MD_HAS_REG=1
    elif [ "$mp_n" -gt 0 ]; then
        test_result_finish FAIL "The CPUSS register dump attribute set is incomplete, missing:$mp_miss (sysfs file creation failed in the driver)"
    fi
    log_info "Dump regions: per-CPU SPR attributes=$MD_HAS_SPR, CPUSS register dump attributes=$MD_HAS_REG"
    case "$mp_need" in
        spr) [ "$MD_HAS_SPR" -eq 1 ] || test_result_finish SKIP "This SoC's dump table has no per-CPU SPR dump regions, so msm_mem_dump has no spr_config" ;;
        reg) [ "$MD_HAS_REG" -eq 1 ] || test_result_finish SKIP "This SoC's dump table has no CPUSS_REGDUMP (0xEF) region, so msm_mem_dump has no register_config" ;;
        *) if [ "$MD_HAS_SPR" -eq 0 ] && [ "$MD_HAS_REG" -eq 0 ]; then
               test_result_finish SKIP "This SoC's dump table has neither per-CPU SPR nor CPUSS register dump regions"
           fi ;;
    esac
}

# memdump_spr_cpu_list <outfile>
# Save "<cpu> <version>" lines from sprs_format_version. Returns 1 when none.
memdump_spr_cpu_list() {
    cat "$MD_DEV/sprs_format_version" >"$1.raw" 2>/dev/null || return 1
    memdump_spr_format_versions "$1.raw" >"$1"
}

# memdump_spr_entries <outfile>
# Save "<cpu> <spr>" lines of spr_config, in listed order. Returns 1 when
# spr_config is unreadable. An empty list gives an empty file.
memdump_spr_entries() {
    cat "$MD_DEV/spr_config" >"$1.raw" 2>/dev/null || return 1
    memdump_spr_config_entries "$1.raw" >"$1" || true
}

# memdump_spr_bad_lines <spr_config capture>
# Print lines spr_config must never emit (anything but its three line forms).
memdump_spr_bad_lines() {
    grep -Ev '^spr data list below:$|^spr data for CPU\[[0-9]+\] below:$|^-?[0-9]+$' "$1" 2>/dev/null
}

# memdump_spr_reset <errfile>
memdump_spr_reset() {
    sysfs_attr_write "$MD_DEV/sprs_register_reset" 1 "$1"
}

# memdump_spr_fill <cpu> <value> <limit> <errfile>
# Add <value> to <cpu> until spr_config fails or <limit> adds were accepted.
# Prints the accepted count; returns 0 when the driver stopped the list with
# an error (text in <errfile>), 1 when <limit> was reached first.
memdump_spr_fill() {
    msf_n=0
    : >"$4"
    while [ "$msf_n" -lt "$3" ]; do
        sysfs_attr_write "$MD_DEV/spr_config" "$2 $1" "$4" || { printf '%s\n' "$msf_n"; return 0; }
        msf_n=$((msf_n + 1))
    done
    printf '%s\n' "$msf_n"
    return 1
}

# memdump_reg_entries <register_config capture>
# Print "<p|s> <offset> <value> <cmd>" per configured register, per-core (p)
# before system (s). Returns 1 when the capture has lines of any other form.
memdump_reg_entries() {
    awk '
        /^per-core registers:$/ { sec = "p"; next }
        /^system registers:$/ { sec = "s"; next }
        /^0x[0-9a-f]+, 0x[0-9a-f]+, [rwdR]$/ && sec != "" {
            gsub(",", ""); print sec, $1, $2, $3; next
        }
        { bad++; print "unexpected line: " $0 > "/dev/stderr" }
        END { exit bad ? 1 : 0 }
    ' "$1"
}

# memdump_reg_snapshot <name>
# Save register_config, core_reg_num and format_version as
# $OUT_DIR/reg-<name>.{txt,entries,num,ver}. Returns 1 on an unreadable or
# malformed attribute.
memdump_reg_snapshot() {
    cat "$MD_DEV/register_config" >"$OUT_DIR/reg-$1.txt" 2>/dev/null || return 1
    memdump_reg_entries "$OUT_DIR/reg-$1.txt" >"$OUT_DIR/reg-$1.entries" 2>"$OUT_DIR/reg-$1.bad" || return 1
    sysfs_attr_read "$MD_DEV/core_reg_num" >"$OUT_DIR/reg-$1.num" || return 1
    sysfs_attr_read "$MD_DEV/format_version" >"$OUT_DIR/reg-$1.ver" || return 1
}

# memdump_reg_add <errfile> <register_config request>
memdump_reg_add() {
    mra_err=$1
    shift
    sysfs_attr_write "$MD_DEV/register_config" "$*" "$mra_err"
}

# memdump_reg_reset <errfile>
memdump_reg_reset() {
    sysfs_attr_write "$MD_DEV/register_reset" 1 "$1"
}

# memdump_reg_is_default
# Return 0 when core_reg_num is 1 and no register is configured.
memdump_reg_is_default() {
    memdump_reg_snapshot default-check || return 1
    [ "$(cat "$OUT_DIR/reg-default-check.num")" = 1 ] &&
        [ ! -s "$OUT_DIR/reg-default-check.entries" ]
}

# memdump_reg_is_pristine
# Return 0 when the register dump region was never initialised since boot:
# core_reg_num 0, format_version 0 and no register. The driver probe does not
# call update_reg_dump_table, the first register_reset 1 does.
memdump_reg_is_pristine() {
    memdump_reg_snapshot pristine-check || return 1
    [ "$(cat "$OUT_DIR/reg-pristine-check.num")" = 0 ] &&
        [ "$(cat "$OUT_DIR/reg-pristine-check.ver")" = 0 ] &&
        [ ! -s "$OUT_DIR/reg-pristine-check.entries" ]
}

# memdump_reg_prepare_default
# Return 0 when the register dump is at its default (core_reg_num 1, no
# register), writing register_reset 1 first when it is still uninitialised.
# Return 1 when a register is configured or the reset failed.
memdump_reg_prepare_default() {
    if memdump_reg_is_pristine; then
        log_info "CPUSS register dump is uninitialised since boot (core_reg_num=0 format_version=0), writing register_reset 1 to initialise it"
        memdump_reg_reset "$OUT_DIR/prepare-reset.err" || return 1
    fi
    memdump_reg_is_default
}

# memdump_kernel_faults <mark> <label>
# Save the kernel log since <mark>, print memory-dump faults. Returns 1 when a
# fault block names the driver, 2 when the kernel log is unavailable.
memdump_kernel_faults() {
    [ -n "$1" ] && kernel_log_since "$1" "$OUT_DIR/kernel-$2.log" 2>/dev/null || return 2
    kernel_log_filter_faults "$OUT_DIR/kernel-$2.log" 'memory_dump|spr_config|sprs_|msm_mem_dump|register_config' >"$OUT_DIR/kernel-faults-$2.log" || true
    if [ -s "$OUT_DIR/kernel-faults-$2.log" ]; then
        log_file_with_label "kernel fault ($2)" "$OUT_DIR/kernel-faults-$2.log" 40
        return 1
    fi
    return 0
}

# memdump_errno_matches <errfile> <einval|enomem|eperm>
memdump_errno_matches() {
    case "$2:$(cat "$1" 2>/dev/null)" in
        einval:*"Invalid argument"*|enomem:*"Cannot allocate memory"*|eperm:*"Operation not permitted"*) return 0 ;;
    esac
    return 1
}

# memdump_possible_cpus
# Print the possible CPU numbers, one per line.
memdump_possible_cpus() {
    mpc_raw=$(read_first_line /sys/devices/system/cpu/possible)
    [ -n "$mpc_raw" ] || return 1
    expand_cpu_list "$mpc_raw"
}

# memdump_finish_skip_keep_fail <reason>
# Finish with SKIP for a part that cannot run, unless a FAIL was already
# recorded: recorded failures must never be replaced by a SKIP.
memdump_finish_skip_keep_fail() {
    if [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt 0 ]; then
        test_result_finish FAIL "$1 (earlier recorded FAIL results are kept)"
    fi
    test_result_finish SKIP "$1"
}
