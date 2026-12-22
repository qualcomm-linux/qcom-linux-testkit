#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate CoreSight TMC-ETR trace capture behind the SMMU: every ETR whose
# device-tree node has iommus is attached to an IOMMU group with a translating
# DMA domain, captures fresh CPU trace into a user-sized buffer in each
# supported buffer mode, and raises no SMMU context fault for its stream ID.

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
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/coresight_common.sh"

TESTNAME="ETR-SMMU-Trace-Capture"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CS_DEVICES=/sys/bus/coresight/devices
BUFFER_SIZE=0x400000
# The ETR buffer modes that place trace in DMA memory mapped through the SMMU.
ETR_MODES="flat tmc-sg"
RESTORE_LIST=""

usage() {
    cat <<EOF
Usage: $0 [--buffer-size BYTES] [--help]

  --buffer-size  ETR trace buffer size for every capture, decimal or 0x hex,
                 a multiple of the page size (default $BUFFER_SIZE)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --buffer-size)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--buffer-size needs a value"
            BUFFER_SIZE=$2
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
case "$BUFFER_SIZE" in
    0x*|0X*)
        case "${BUFFER_SIZE#0[xX]}" in
            ''|*[!0-9a-fA-F]*) test_result_finish FAIL "--buffer-size must be a decimal or 0x hex byte count, got '$BUFFER_SIZE'" ;;
        esac
        ;;
    ''|*[!0-9]*)
        test_result_finish FAIL "--buffer-size must be a decimal or 0x hex byte count, got '$BUFFER_SIZE'"
        ;;
esac
PAGE_SIZE=$(getconf PAGESIZE 2>/dev/null || printf '4096\n')
if [ $((BUFFER_SIZE)) -le 0 ] || [ $((BUFFER_SIZE % PAGE_SIZE)) -ne 0 ]; then
    test_result_finish FAIL "--buffer-size $BUFFER_SIZE must be a positive multiple of the $PAGE_SIZE-byte page size"
fi
# buffer_size reads back as %#x, so write the same form.
BUFFER_SIZE=$(printf '0x%x' "$((BUFFER_SIZE))")

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies taskset awk grep od find readlink wc; then
    test_result_finish SKIP "Image-provided utilities for the ETR capture are unavailable (taskset is needed to run the traced workload on the source CPU)"
fi
[ -d "$CS_DEVICES" ] ||
    test_result_finish SKIP "No runtime CoreSight bus at $CS_DEVICES, the kernel needs CONFIG_CORESIGHT and the device tree a TMC-ETR"
[ "$(id -u)" -eq 0 ] ||
    test_result_finish SKIP "Configuring ETR buffers and trace sources needs root"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
RESTORE_LIST="$OUT_DIR/etr-restore.txt"
: >"$RESTORE_LIST" || test_result_finish FAIL "Cannot write $RESTORE_LIST"

CTCU_LOADED=0
DYNDBG_SAVED="$OUT_DIR/dyndbg-tmc-etr.txt"
DYNDBG_ON=0

# cleanup
# Restore the buffer mode and size of every ETR this test changed, the
# coresight-tmc-etr.c dynamic debug sites it enabled, then unload
# coresight_ctcu only when this test loaded it.
cleanup() {
    cleanup_rc=0
    if [ "$DYNDBG_ON" -eq 1 ]; then
        DYNDBG_ON=0
        if ! kernel_dynamic_debug_restore coresight-tmc-etr.c "$DYNDBG_SAVED"; then
            log_fail "Could not restore the coresight-tmc-etr.c dynamic debug sites saved in $DYNDBG_SAVED"
            cleanup_rc=1
        fi
    fi
    [ -e "$RESTORE_LIST" ] || : >"$RESTORE_LIST"
    while IFS='|' read -r r_etr r_mode r_size; do
        [ -n "$r_etr" ] || continue
        if ! coresight_write "$r_etr/buf_mode_preferred" "$r_mode" ||
           ! coresight_write "$r_etr/buffer_size" "$r_size"; then
            log_fail "Could not restore ${r_etr##*/} buf_mode_preferred=$r_mode buffer_size=$r_size"
            cleanup_rc=1
        fi
    done <"$RESTORE_LIST"
    : >"$RESTORE_LIST"
    if [ "$CTCU_LOADED" -eq 1 ]; then
        CTCU_LOADED=0
        if modprobe -r coresight_ctcu >/dev/null 2>&1; then
            log_info "Unloaded the coresight_ctcu module loaded by this test"
        else
            log_warn "The coresight_ctcu module loaded by this test is still in use"
        fi
    fi
    if [ "$cleanup_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "ETR SMMU capture interrupted, inspect $OUT_DIR"' HUP INT TERM

LOG_MARK=$(kernel_log_mark || printf '0\n')

if ! coresight_etr_devices "$CS_DEVICES" >"$OUT_DIR/etr-devices.txt"; then
    test_result_finish SKIP "No CoreSight TMC-ETR with buffer mode controls (buf_modes_available) is registered, the device tree has no enabled ETR or the kernel lacks CONFIG_CORESIGHT_LINK_AND_SINK_TMC"
fi

# A TMC control unit (CTCU) filters the trace IDs each ETR accepts, and its
# driver opens the filter for the trace ID of every enabled path. Without a
# bound CTCU the ETR receives no trace, so report that and load the driver to
# still exercise the ETR behind the SMMU.
if dt_list_compatible_nodes '(^|[[:space:]])qcom,[a-z0-9]+-ctcu([[:space:]]|$)' regex >"$OUT_DIR/ctcu-dt-nodes.txt"; then
    ctcu_nodes=$(sed 's#.*/##' "$OUT_DIR/ctcu-dt-nodes.txt" | tr '\n' ' ')
    ctcu_nodes=${ctcu_nodes% }
    ctcu_bound=0
    for dev in "$CS_DEVICES"/ctcu*; do
        [ -e "$dev" ] && ctcu_bound=1
    done
    if [ "$ctcu_bound" -eq 0 ]; then
        ctcu_cfg=$(kernel_config_state CONFIG_CORESIGHT_CTCU 2>/dev/null || printf '%s\n' unknown)
        test_result_record FAIL "The device tree has TMC control units ($ctcu_nodes) that filter the trace IDs each ETR accepts, but no CTCU is registered: coresight_ctcu was not loaded automatically (CONFIG_CORESIGHT_CTCU=$ctcu_cfg)"
        if [ "$ctcu_cfg" = m ] || [ "$ctcu_cfg" = unknown ]; then
            if modprobe coresight_ctcu >/dev/null 2>&1; then
                CTCU_LOADED=1
                log_info "Loaded the coresight_ctcu module to exercise the ETRs"
            else
                log_warn "coresight_ctcu could not be loaded, ETR captures are expected to hold no trace"
            fi
        fi
    else
        ctcu_devs=$(find "$CS_DEVICES" -maxdepth 1 -name 'ctcu*' | sed 's#.*/##' | tr '\n' ' ')
        log_info "TMC control units ($ctcu_nodes) are registered: ${ctcu_devs% }"
    fi
fi

# buf_mode_preferred is only the first mode tmc_alloc_etr_buf() tries, it
# falls back silently. Its dynamic debug message names the mode allocated.
kernel_dynamic_debug_enable coresight-tmc-etr.c "$DYNDBG_SAVED"
case $? in
    0)
        DYNDBG_ON=1
        log_info "Enabled the coresight-tmc-etr.c dynamic debug messages to verify the allocated buffer mode"
        ;;
    2) log_info "Dynamic debug for coresight-tmc-etr.c is unavailable, the buffer mode is reported as buf_mode_preferred only" ;;
    *) log_warn "Enabling the coresight-tmc-etr.c dynamic debug messages failed, the buffer mode is reported as buf_mode_preferred only" ;;
esac

smmu_etrs=0
no_trace=0
captures=0
capture_skip=""
ETR_SIDS="$OUT_DIR/etr-stream-ids.txt"
: >"$ETR_SIDS"
while IFS= read -r etr; do
    [ -n "$etr" ] || continue
    etr_name=${etr##*/}
    # The CoreSight device is a child of the AMBA or platform TMC device,
    # which owns the DT node, the DMA mapping and the IOMMU group.
    etr_parent=$(readlink -f "$etr") || etr_parent=""
    etr_parent=${etr_parent%/*}
    etr_node=$(readlink -f "$etr_parent/of_node" 2>/dev/null || true)
    if [ -z "$etr_node" ] || [ ! -d "$etr_node" ]; then
        log_warn "$etr_name (${etr_parent##*/}) has no device-tree node, its SMMU attachment was not checked"
        continue
    fi
    if ! dt_node_has_property "$etr_node" iommus; then
        log_info "$etr_name (${etr_node##*/}) has no iommus in the device tree, its DMA is not translated by an SMMU, not checked"
        continue
    fi
    smmu_etrs=$((smmu_etrs + 1))
    log_info "[ETR] $etr_name device=${etr_parent##*/} dt=${etr_node##*/} modes=$(cat "$etr/buf_modes_available" 2>/dev/null) preferred=$(cat "$etr/buf_mode_preferred" 2>/dev/null) size=$(cat "$etr/buffer_size" 2>/dev/null)"

    if etr_group=$(iommu_device_group "$etr_parent"); then
        group_id=${etr_group%% *}
        group_type=${etr_group#* }
        printf '%s group=%s type=%s\n' "$etr_name" "$group_id" "$group_type" >>"$OUT_DIR/etr-iommu-groups.txt"
        case "$group_type" in
            DMA|DMA-FQ)
                test_result_record PASS "$etr_name is attached to IOMMU group $group_id with a translating $group_type domain"
                ;;
            identity)
                test_result_record FAIL "$etr_name is in IOMMU group $group_id with an identity domain, so ETR DMA bypasses SMMU translation; check iommu.passthrough on the kernel command line and the SMMU default domain"
                ;;
            unknown)
                test_result_record PASS "$etr_name is attached to IOMMU group $group_id (this kernel does not report the domain type)"
                ;;
            *)
                test_result_record FAIL "$etr_name is in IOMMU group $group_id with a $group_type domain, which does not provide DMA translation for the ETR"
                ;;
        esac
    else
        test_result_record FAIL "$etr_name: the device tree gives ${etr_node##*/} iommus but ${etr_parent##*/} has no IOMMU group, so the SMMU did not attach the ETR; check the SMMU driver probe and the iommus specifier"
    fi

    if etr_sids=$(iommu_dt_stream_ids "$etr_node"); then
        printf '%s\n' "$etr_sids" | sed "s/^/$etr_name /" >>"$ETR_SIDS"
    else
        log_warn "$etr_name: the iommus stream IDs could not be decoded, SMMU faults are not attributed to it"
    fi

    etr_modes=$(cat "$etr/buf_modes_available" 2>/dev/null || true)
    orig_mode=$(cat "$etr/buf_mode_preferred" 2>/dev/null || true)
    orig_size=$(cat "$etr/buffer_size" 2>/dev/null || true)
    if [ -z "$orig_mode" ] || [ -z "$orig_size" ]; then
        test_result_record FAIL "$etr_name buf_mode_preferred or buffer_size is unreadable"
        continue
    fi
    printf '%s|%s|%s\n' "$etr" "$orig_mode" "$orig_size" >>"$RESTORE_LIST"

    for mode in $ETR_MODES; do
        case " $etr_modes " in
            *" $mode "*) ;;
            *)
                log_info "$etr_name does not offer the $mode buffer mode (available: $etr_modes)"
                continue
                ;;
        esac
        cap_dir="$OUT_DIR/$etr_name-$mode"
        mkdir -p "$cap_dir" || test_result_finish FAIL "Cannot create $cap_dir"
        if ! coresight_write "$etr/buf_mode_preferred" "$mode"; then
            test_result_record FAIL "$etr_name rejected buf_mode_preferred=$mode although buf_modes_available lists it"
            continue
        fi
        if ! coresight_write "$etr/buffer_size" "$BUFFER_SIZE"; then
            test_result_record FAIL "$etr_name rejected buffer_size=$BUFFER_SIZE"
            continue
        fi
        cap_mark=$(kernel_log_mark || printf '0\n')
        coresight_capture "$CS_DEVICES" /dev "$cap_dir" "" "$etr" >"$cap_dir/capture.log" 2>&1
        cap_rc=$?
        cat "$cap_dir/capture.log"
        case "$cap_rc" in
            0)
                captures=$((captures + 1))
                cap_bytes=$(wc -c <"$cap_dir/trace.bin" | tr -d '[:space:]')
                cap_source=$(cut -d'|' -f1 "$cap_dir/route.txt")
                mode_desc="with buf_mode_preferred=$mode (allocated mode not verified)"
                if [ "$DYNDBG_ON" -eq 1 ]; then
                    if kernel_log_since "$cap_mark" "$cap_dir/kernel.log" &&
                       used_mode=$(coresight_etr_allocated_mode "$cap_dir/kernel.log" "$etr_name"); then
                        log_info "$etr_name allocated its trace buffer in $used_mode mode: $(grep -F "coresight $etr_name: allocated buffer" "$cap_dir/kernel.log" | tail -n 1)"
                        if [ "$used_mode" = "$mode" ]; then
                            mode_desc="in $mode mode"
                        else
                            mode_desc="with buf_mode_preferred=$mode, allocated in $used_mode mode"
                            test_result_record FAIL "$etr_name allocated its trace buffer in $used_mode mode although buf_mode_preferred=$mode and buf_modes_available lists $mode: the driver fell back after the $mode allocation of $BUFFER_SIZE bytes failed, so $mode mode was not exercised, see $cap_dir/kernel.log"
                        fi
                    else
                        log_warn "$etr_name: no 'allocated buffer ... in mode' message in the capture window, the allocated buffer mode is not verified, see $cap_dir/kernel.log"
                    fi
                fi
                # A non-empty buffer can hold only formatter padding, so the
                # source's own trace ID must carry decodable trace.
                if cap_detail=$(coresight_source_stream_check "$cap_dir"); then
                    test_result_record PASS "$etr_name captured trace from ${cap_source##*/} through the SMMU $mode_desc with a $BUFFER_SIZE buffer: $cap_bytes bytes, $cap_detail"
                else
                    test_result_record FAIL "$etr_name read $cap_bytes bytes $mode_desc with a $BUFFER_SIZE buffer, but they hold no trace from ${cap_source##*/}: $cap_detail, see $cap_dir"
                    no_trace=1
                fi
                ;;
            4)
                [ -n "$capture_skip" ] || capture_skip="$etr_name: $(tail -n 1 "$cap_dir/capture.log")"
                test_result_record SKIP "$etr_name was not exercised: $(tail -n 1 "$cap_dir/capture.log")"
                break
                ;;
            *)
                test_result_record FAIL "$etr_name capture in $mode mode with a $BUFFER_SIZE buffer failed: $(tail -n 1 "$cap_dir/capture.log"), see $cap_dir"
                ;;
        esac
    done
done <"$OUT_DIR/etr-devices.txt"

if [ "$smmu_etrs" -eq 0 ]; then
    test_result_finish SKIP "No TMC-ETR has iommus in the device tree, ETR DMA is not behind an SMMU on this target"
fi

# An ETR helper such as the TMC control unit (CTCU) filters the trace IDs the
# ETR accepts, so record the helpers and their kernel messages for triage.
if [ "$no_trace" -eq 1 ]; then
    while IFS= read -r etr; do
        helpers=""
        for link in "$etr"/out:* "$etr"/connections/out:*; do
            [ -e "$link" ] || continue
            helpers="$helpers $(basename "$(readlink -f "$link")")"
        done
        log_info "${etr##*/} output connections:${helpers:- none}"
    done <"$OUT_DIR/etr-devices.txt"
    ctcus=$(find "$CS_DEVICES" -maxdepth 1 -name 'ctcu*' 2>/dev/null | sed 's#.*/##' | tr '\n' ' ')
    ctcu_module="not loaded"
    [ -d /sys/module/coresight_ctcu ] && ctcu_module="loaded"
    log_info "Registered CoreSight control units: ${ctcus:-none}, coresight_ctcu module $ctcu_module"
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if [ "$no_trace" -eq 1 ]; then
        grep -iE 'ctcu|tmc|coresight' "$OUT_DIR/kernel-during-test.log" >"$OUT_DIR/kernel-trace-path.log" 2>/dev/null || true
        log_file_with_label "kernel-trace-path" "$OUT_DIR/kernel-trace-path.log" 40
    fi
    : >"$OUT_DIR/etr-smmu-faults.log"
    while read -r f_etr f_sid f_mask; do
        [ -n "$f_etr" ] || continue
        if smmu_context_fault_lines "$OUT_DIR/kernel-during-test.log" "$f_sid" "$f_mask" >"$OUT_DIR/faults-$f_etr.log"; then
            cat "$OUT_DIR/faults-$f_etr.log" >>"$OUT_DIR/etr-smmu-faults.log"
            test_result_record FAIL "The SMMU reported context faults for $f_etr stream $f_sid during the capture: $(head -n 1 "$OUT_DIR/faults-$f_etr.log")"
            log_file_with_label "smmu-fault" "$OUT_DIR/faults-$f_etr.log" 40
        fi
    done <"$ETR_SIDS"
    if smmu_context_fault_lines "$OUT_DIR/kernel-during-test.log" >"$OUT_DIR/smmu-faults-all.log" &&
       [ "$(wc -l <"$OUT_DIR/smmu-faults-all.log")" -gt "$(wc -l <"$OUT_DIR/etr-smmu-faults.log")" ]; then
        log_warn "The SMMU reported context faults for other stream IDs during the test, not attributed to an ETR, see $OUT_DIR/smmu-faults-all.log"
    fi
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        test_result_record FAIL "The kernel logged a CoreSight fault or device error during the capture: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
        # Replay the fault block, which names the device and the call path.
        log_file_with_label "kernel-fault" "$OUT_DIR/kernel-faults.log" 40
    fi
else
    log_warn "Kernel log is unavailable, SMMU context faults during the capture were not checked"
fi

# The IOMMU group PASS records alone do not validate capture through the SMMU.
if [ "$captures" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No ETR trace capture ran through the SMMU: ${capture_skip:-no ETR with iommus offers the $(printf '%s' "$ETR_MODES" | sed 's/ / or /') buffer mode}"
fi
test_result_finish
