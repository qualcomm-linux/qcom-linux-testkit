#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Helpers for the TMC crash trace retention suites. A TMC (ETF or ETR) that
# declares the reserved regions "tracedata" and "metadata" in its
# memory-region-names keeps its trace across a panic reset; the next boot
# registers /dev/crash_<sink> when the metadata version, trace address and
# both CRCs check out (is_tmc_crashdata_valid, coresight-tmc-core.c).
# Needs functestlib.sh and coresight_common.sh sourced first.

# tcr_metadata_min
# Print sizeof(struct tmc_crash_metadata) from coresight-tmc.h: ten u32 fields
# then four u64 registers/addresses and three reserved u64.
tcr_metadata_min() {
    printf '96\n'
}

# tcr_arm_state <state-file> <kind> <sink> <node> <source> <cpu> <boot-id>
tcr_arm_state() {
    tcr_state_put "$1" kind "$2" || return 1
    tcr_state_put "$1" sink "$3" || return 1
    tcr_state_put "$1" node "$4" || return 1
    tcr_state_put "$1" source "$5" || return 1
    tcr_state_put "$1" cpu "$6" || return 1
    tcr_state_put "$1" boot_id "$7" || return 1
    tcr_state_put "$1" status armed
}

# tcr_region_names <tmc-node-dir>
# Print the memory-region-names strings of a node, one per line.
tcr_region_names() {
    [ -r "$1/memory-region-names" ] || return 1
    tr '\0' '\n' <"$1/memory-region-names" 2>/dev/null
}

# tcr_has_region <tmc-node-dir> <name>
tcr_has_region() {
    tcr_region_names "$1" 2>/dev/null | awk -v n="$2" '$0 == n { f = 1 } END { exit !f }'
}

# tcr_nodes
# Print every enabled arm,coresight-tmc node that has memory-region-names
# (the property is only used for the crash regions), one per line.
tcr_nodes() {
    for tn_node in $(dt_list_compatible_nodes 'arm,coresight-tmc' fixed 2>/dev/null); do
        [ -r "$tn_node/memory-region-names" ] || continue
        printf '%s\n' "$tn_node"
    done
}

# tcr_region_node <tmc-node-dir> <name>
# Print the reserved-memory node a named region points at. Return 1 when the
# name or its phandle cannot be resolved.
tcr_region_node() {
    trn_idx=$(tcr_region_names "$1" 2>/dev/null | awk -v n="$2" '$0 == n { print NR; exit }')
    [ -n "$trn_idx" ] || return 1
    trn_cells=$(dt_property_u32_cells "$1" memory-region 2>/dev/null) || return 1
    trn_ph=$(printf '%s\n' "$trn_cells" | awk -v i="$trn_idx" '{ if (i <= NF) printf "%08x", $i }')
    [ -n "$trn_ph" ] || return 1
    dt_phandle_node "$trn_ph"
}

# tcr_region_size <reserved-memory-node-dir>
# Print the size in bytes of the first reg entry, return 1 when unreadable.
tcr_region_size() {
    trs_size=$(dt_reg_ranges "$1" 2>/dev/null | awk 'NR == 1 { print $2 }')
    case "$trs_size" in
        ''|*[!0-9]*) return 1 ;;
    esac
    printf '%s\n' "$trs_size"
}

# tcr_state_get <state-file> <key>
tcr_state_get() {
    [ -r "$1" ] || return 1
    sed -n "s/^$2=//p" "$1" | tail -n 1
}

# tcr_state_put <state-file> <key> <value>
# Replace or add key=value (value without newline), then flush to storage.
tcr_state_put() {
    tsp_tmp="$1.tmp.$$"
    if [ -r "$1" ]; then
        grep -v "^$2=" "$1" >"$tsp_tmp" 2>/dev/null || true
    else
        printf '' 2>/dev/null >"$tsp_tmp" || return 1
    fi
    printf '%s=%s\n' "$2" "$3" >>"$tsp_tmp" || return 1
    mv -f "$tsp_tmp" "$1" || return 1
    sync 2>/dev/null || true
}

# tcr_crash_devices <dev-dir>
# Print every retained trace device node (crash_tmc_*) below <dev-dir>.
tcr_crash_devices() {
    for tcd_dev in "$1"/crash_tmc_*; do
        [ -e "$tcd_dev" ] || continue
        printf '%s\n' "$tcd_dev"
    done
}

# tcr_log_tmc_inventory <coresight-root>
# Print the DT and driver evidence behind a crash-region verdict: every enabled
# arm,coresight-tmc node with its property names and CoreSight device, then the
# buffer modes of each TMC device that exports them (resrv only appears when
# the driver mapped a tracedata region).
tcr_log_tmc_inventory() {
    tli_any=0
    for tli_node in $(dt_list_compatible_nodes 'arm,coresight-tmc' fixed 2>/dev/null); do
        tli_any=1
        tli_props=""
        for tli_p in "$tli_node"/*; do
            [ -f "$tli_p" ] && tli_props="$tli_props ${tli_p##*/}"
        done
        tli_dev=$(coresight_device_for_dt_node "$1" "$tli_node" 2>/dev/null) || tli_dev=""
        tli_name=${tli_dev##*/}
        log_info "TMC-NODE $tli_node device ${tli_name:-none} properties:$tli_props"
    done
    [ "$tli_any" -eq 1 ] || log_info "TMC-NODE none: no enabled arm,coresight-tmc node in the device tree"
    for tli_dev in "$1"/tmc_*; do
        [ -r "$tli_dev/buf_modes_available" ] || continue
        log_info "TMC-MODES ${tli_dev##*/} buf_modes_available '$(cat "$tli_dev/buf_modes_available" 2>/dev/null)' buf_mode_preferred '$(cat "$tli_dev/buf_mode_preferred" 2>/dev/null)'"
    done
}

# tcr_mode_put <file> <value>
# Write a sysfs mode and print what it reads back; return 1 when it is not writable.
tcr_mode_put() {
    [ -w "$1" ] || return 1
    printf '%s\n' "$2" >"$1" 2>/dev/null || return 1
    cat "$1" 2>/dev/null
}

# tcr_warm_panic_prepare <state-file> <download-mode-file> <reboot-mode-file>
# Make the panic reboot back into Linux with DDR kept. A qcom_scm download mode
# other than off sends the panic into the crash-dump mode, where the target
# waits for a ramdump and never logs in again, so turn it off; ask the reboot
# core for a warm reset. The previous values are recorded as dl_mode_orig and
# reboot_mode_orig for tcr_warm_panic_restore. Return 1 with the reason in
# TCR_WARM_REASON when the download mode stays on.
# shellcheck disable=SC2034 # TCR_WARM_REASON is read by the caller.
tcr_warm_panic_prepare() {
    TCR_WARM_REASON=""
    twp_dl=$(cat "$2" 2>/dev/null) || twp_dl=""
    log_info "qcom_scm download_mode ($2) = '${twp_dl:-absent}'"
    tcr_state_put "$1" dl_mode_orig "$twp_dl"
    case "$twp_dl" in
        ''|off|N|n|0) ;;
        *)
            twp_now=$(tcr_mode_put "$2" off) || twp_now="$twp_dl"
            case "$twp_now" in
                off|N|n|0)
                    log_info "qcom_scm download_mode '$twp_dl' -> '$twp_now' so the panic resets instead of entering the crash-dump mode"
                    ;;
                *)
                    TCR_WARM_REASON="qcom_scm download_mode stays '$twp_now' ($2 not writable): the panic would enter the crash-dump mode instead of a warm reset"
                    return 1
                    ;;
            esac
            ;;
    esac
    twp_rb=$(cat "$3" 2>/dev/null) || twp_rb=""
    tcr_state_put "$1" reboot_mode_orig "$twp_rb"
    if [ -n "$twp_rb" ] && [ "$twp_rb" != "warm" ]; then
        if twp_now=$(tcr_mode_put "$3" warm); then
            log_info "reboot mode ($3) '$twp_rb' -> '$twp_now' so the reset keeps DDR"
        else
            log_warn "reboot mode ($3) is '$twp_rb' and cannot be set to warm, the reset may clear DDR"
        fi
    else
        log_info "reboot mode ($3) = '${twp_rb:-absent}'"
    fi
    return 0
}

# tcr_warm_panic_restore <state-file> <download-mode-file> <reboot-mode-file>
# Write back the download and reboot modes tcr_warm_panic_prepare recorded,
# when the current boot differs from them.
tcr_warm_panic_restore() {
    for twr_pair in "dl_mode_orig $2" "reboot_mode_orig $3"; do
        twr_key=${twr_pair%% *}
        twr_file=${twr_pair#* }
        twr_want=$(tcr_state_get "$1" "$twr_key") || continue
        [ -n "$twr_want" ] || continue
        twr_cur=$(cat "$twr_file" 2>/dev/null) || continue
        [ "$twr_cur" != "$twr_want" ] || continue
        if twr_now=$(tcr_mode_put "$twr_file" "$twr_want"); then
            log_info "restored $twr_file '$twr_cur' -> '$twr_now'"
        else
            log_warn "cannot restore $twr_file to '$twr_want' (now '$twr_cur')"
        fi
    done
}

# tcr_crash_outcome <state-file> <boot-id-file>
# Classify the retention state for a phase that runs after the reset and print
# the reason. Return 0 when a crash was triggered and the target booted again
# since, 1 when the arm phase did not arm (SKIP, its reason is kept), 2 when
# the arm or trigger phase failed or no reset happened (FAIL).
tcr_crash_outcome() {
    tco_status=$(tcr_state_get "$1" status)
    tco_err=$(tcr_state_get "$1" trigger_error)
    tco_arm=$(tcr_state_get "$1" arm_result)
    tco_why=$(tcr_state_get "$1" arm_reason)
    if [ -n "$tco_err" ]; then
        printf 'The trigger phase failed: %s\n' "$tco_err"
        return 2
    fi
    case "$tco_status" in
        triggered|done) ;;
        armed)
            printf 'Armed but the trigger phase never ran (state %s)\n' "$1"
            return 2
            ;;
        *)
            case "$tco_arm" in
                SKIP)
                    printf 'Not armed, the arm phase skipped: %s\n' "$tco_why"
                    return 1
                    ;;
                FAIL)
                    printf 'The arm phase failed: %s\n' "$tco_why"
                    return 2
                    ;;
                PASS)
                    printf 'The trigger phase did not complete (status %s)\n' "${tco_status:-none}"
                    return 2
                    ;;
            esac
            printf 'No arm state in %s (status %s): run --phase arm and --phase trigger first\n' "$1" "${tco_status:-none}"
            return 1
            ;;
    esac
    tco_boot=$(tcr_state_get "$1" boot_id)
    tco_cur=$(cat "$2" 2>/dev/null)
    if [ -z "$tco_cur" ] || [ "$tco_cur" = "$tco_boot" ]; then
        printf 'No reset happened after the trigger: boot_id unchanged (%s)\n' "${tco_cur:-unreadable}"
        return 2
    fi
    printf 'Crash triggered in boot %s, this is boot %s\n' "$tco_boot" "$tco_cur"
    return 0
}

# tcr_reboot_later <delay-seconds> <log-file>
# Reboot the target in the background after the delay, for a phased job whose
# next action waits for a login although nothing armed the panic.
tcr_reboot_later() {
    (
        sleep "$1"
        sync
        printf 'reboot requested\n'
        reboot
        printf 'reboot returned %s\n' "$?"
    ) </dev/null >>"$2" 2>&1 &
}

# tcr_retained_phase <phase> <kind> <state-dir> <crash-delay> <retention-run.sh>
# Shared phases of the suites that measure the retained device after the
# reset (KPI, stability). The test result must be initialised.
#   arm, or auto without a triggered crash in <state-dir>: run the retention
#   suite's arm phase into <state-dir> and finish the test with its verdict;
#   the YAML's next step runs the retention trigger.
#   verify, or auto after a triggered crash: finish SKIP or FAIL unless a
#   crash was triggered and the target booted again, else return 0.
tcr_retained_phase() {
    trp_state="$3/state"
    trp_phase=$1
    if [ "$trp_phase" = "auto" ]; then
        case "$(tcr_state_get "$trp_state" status)" in
            triggered|done) trp_phase=verify ;;
            *) trp_phase=arm ;;
        esac
        log_info "auto selected phase $trp_phase"
    fi
    if [ "$trp_phase" = "arm" ]; then
        log_info "Arming through $5 --phase arm --source-kind $2 --state-dir $3"
        "$5" --phase arm --source-kind "$2" --state-dir "$3" --crash-delay "$4"
        trp_res=$(tcr_state_get "$trp_state" arm_result)
        trp_why=$(tcr_state_get "$trp_state" arm_reason)
        case "$trp_res" in
            PASS) test_result_finish PASS "Armed through TMC_Crash_Trace_Retention, the trigger step panics the target: $trp_why" ;;
            SKIP|FAIL) test_result_finish "$trp_res" "TMC_Crash_Trace_Retention arm phase: $trp_why" ;;
        esac
        test_result_finish FAIL "The TMC_Crash_Trace_Retention arm phase recorded no verdict in $trp_state"
    fi
    tcr_warm_panic_restore "$trp_state" /sys/module/qcom_scm/parameters/download_mode /sys/kernel/reboot/mode
    trp_why=$(tcr_crash_outcome "$trp_state" /proc/sys/kernel/random/boot_id)
    trp_rc=$?
    case "$trp_rc" in
        0) log_info "$trp_why" ;;
        1) test_result_finish SKIP "$trp_why" ;;
        *)
            [ -s "$3/trigger.log" ] && log_file_with_label_escaped TRIGGER-LOG "$3/trigger.log" 20
            test_result_finish FAIL "$trp_why"
            ;;
    esac
    return 0
}

# tcr_require_retained <dev-dir>
# Set TCR_RETAINED to the retained devices; finish FAIL with the kernel's TMC
# lines when the reset after a triggered crash left none (the retention verify
# names the cause). Call it in the current shell, not in $(...).
tcr_require_retained() {
    TCR_RETAINED=$(tcr_crash_devices "$1")
    if [ -z "$TCR_RETAINED" ]; then
        dmesg 2>/dev/null | grep -i -E "tmc|crash" | tail -n 20 | while IFS= read -r trr_l; do log_info "DMESG $trr_l"; done
        test_result_finish FAIL "No $1/crash_tmc_* device after the triggered crash and reset: the trace was not retained, see TMC_Crash_Trace_Retention verify"
    fi
}

# tcr_fault_scan <kernel-log> <what>
# kernel_fault_report for the CoreSight/TMC paths, with the scan printed for the
# console: the source, the lines read, the attribution rule and the fault
# header rule before the scan, then the counted and not-counted block totals.
# Returns kernel_fault_report's status; on 0, TCR_FAULT_FIRST holds the first
# counted fault header line for the caller's FAIL.
tcr_fault_scan() {
    tfs_lines=$(wc -l <"$1" 2>/dev/null | tr -d ' ')
    log_info "FAULT-SCAN source=$1 window=this boot lines=${tfs_lines:-0} attributed='coresight|tmc' headers='$KERNEL_FAULT_HEADER_ERE'"
    kernel_fault_report "$1" 'coresight|tmc' "$(dirname "$1")" "$2"
    tfs_rc=$?
    tfs_counted=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$(dirname "$1")/kernel-faults.log" 2>/dev/null) || tfs_counted=0
    tfs_other=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$(dirname "$1")/kernel-other-faults.log" 2>/dev/null) || tfs_other=0
    # shellcheck disable=SC2034 # Read by the calling runner.
    TCR_FAULT_FIRST=$(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$(dirname "$1")/kernel-faults.log" 2>/dev/null | cut -c1-200)
    log_info "FAULT-SCAN summary: lines=${tfs_lines:-0} counted=$tfs_counted (CoreSight/TMC) not-counted=$tfs_other (other paths) rc=$tfs_rc"
    return "$tfs_rc"
}
