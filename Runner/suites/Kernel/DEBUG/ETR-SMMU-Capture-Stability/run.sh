#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat CoreSight TMC-ETR captures behind the SMMU for each ETR with iommus
# and each offered flat/tmc-sg buffer mode. Every iteration must capture
# decodable trace from the source and raise no SMMU context fault. Process
# count, kernel-held memory and the ETR IOMMU group must stay healthy across the run.
# Each capture's oldest and newest --decode-bytes are decoded and a
# --time-budget guard publishes the verdict inside the LAVA test timeout.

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

TESTNAME="ETR-SMMU-Capture-Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CS_DEVICES=/sys/bus/coresight/devices
ITERATIONS=${ITERATIONS:-5}
BUFFER_SIZE=${BUFFER_SIZE:-0x400000}
KERNEL_GROWTH_KB=${KERNEL_GROWTH_KB:-32768}
DECODE_BYTES=0x40000
TIME_BUDGET=840
ETR_MODES="flat tmc-sg"
RESTORE_LIST=""

usage() {
    cat <<EOF2
Usage: $0 [--iterations N] [--buffer-size BYTES] [--kernel-growth-kb KB] [--decode-bytes BYTES] [--time-budget S] [--help]

  --iterations   captures per ETR and buffer mode (default $ITERATIONS)
  --buffer-size  ETR buffer size, decimal or 0x hex page multiple (default $BUFFER_SIZE)
  --kernel-growth-kb  growth allowed in kernel-held memory and slab after the warm-up capture (default $KERNEL_GROWTH_KB)
  --decode-bytes decode the oldest and the newest BYTES of each capture, a
                 multiple of 16, 0 for the whole capture (default $DECODE_BYTES)
  --time-budget  do not start a capture that could end past S seconds of run
                 time, so the verdict is always published (default $TIME_BUDGET)
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--iterations needs a value"
            ITERATIONS=$2
            shift 2
            ;;
        --buffer-size)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--buffer-size needs a value"
            BUFFER_SIZE=$2
            shift 2
            ;;
        --kernel-growth-kb)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--kernel-growth-kb needs a value"
            KERNEL_GROWTH_KB=$2
            shift 2
            ;;
        --decode-bytes)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--decode-bytes needs a value"
            DECODE_BYTES=$2
            shift 2
            ;;
        --time-budget)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--time-budget needs a value"
            TIME_BUDGET=$2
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
START_S=$(get_monotonic_seconds)
case "$ITERATIONS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--iterations must be a positive integer, got '$ITERATIONS'" ;;
esac
case "$TIME_BUDGET" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--time-budget must be a positive number of seconds, got '$TIME_BUDGET'" ;;
esac
case "$DECODE_BYTES" in
    0x*|0X*)
        case "${DECODE_BYTES#0[xX]}" in
            ''|*[!0-9a-fA-F]*) test_result_finish FAIL "--decode-bytes must be a decimal or 0x hex byte count, got '$DECODE_BYTES'" ;;
        esac
        ;;
    ''|*[!0-9]*)
        test_result_finish FAIL "--decode-bytes must be a decimal or 0x hex byte count, got '$DECODE_BYTES'"
        ;;
esac
DECODE_BYTES=$((DECODE_BYTES))
[ $((DECODE_BYTES % 16)) -eq 0 ] ||
    test_result_finish FAIL "--decode-bytes $DECODE_BYTES must be a multiple of the 16-byte formatter frame"
case "$KERNEL_GROWTH_KB" in
    ''|*[!0-9]*) test_result_finish FAIL "--kernel-growth-kb must be a non-negative integer, got '$KERNEL_GROWTH_KB'" ;;
esac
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
BUFFER_SIZE=$(printf '0x%x' "$((BUFFER_SIZE))")

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies taskset awk grep od find readlink wc; then
    test_result_finish SKIP "Image-provided utilities for the ETR capture are unavailable (taskset is needed to run the traced workload)"
fi
[ -d "$CS_DEVICES" ] ||
    test_result_finish SKIP "No runtime CoreSight bus at $CS_DEVICES, the kernel needs CONFIG_CORESIGHT and the device tree a TMC-ETR"
[ "$(id -u)" -eq 0 ] ||
    test_result_finish SKIP "Configuring ETR buffers and trace sources needs root"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
RESTORE_LIST="$OUT_DIR/etr-restore.txt"
: >"$RESTORE_LIST" || test_result_finish FAIL "Cannot write $RESTORE_LIST"
log_info "Evidence: $OUT_DIR iterations=$ITERATIONS buffer=$BUFFER_SIZE kernel_growth_kb=$KERNEL_GROWTH_KB decode_bytes=$DECODE_BYTES time_budget=${TIME_BUDGET}s"

# cleanup
# Restore the buffer mode and size of every ETR this test changed.
cleanup() {
    coresight_ctcu_release
    if ! coresight_etr_restore_buffers "$RESTORE_LIST"; then
        log_fail "Could not restore the ETR buffer mode or size recorded in $RESTORE_LIST"
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "ETR SMMU stability run interrupted, inspect $OUT_DIR"' HUP INT TERM

mem_avail_kb() {
    system_resource_field "$(system_resource_snapshot)" mem_available_kb
}
proc_count() {
    find /proc -maxdepth 1 -name '[0-9]*' 2>/dev/null | wc -l | tr -d '[:space:]'
}

LOG_MARK=$(kernel_log_mark) || LOG_MARK=""

if ! coresight_etr_devices "$CS_DEVICES" >"$OUT_DIR/etr-devices.txt"; then
    test_result_finish SKIP "No CoreSight TMC-ETR with buffer mode controls (buf_modes_available) is registered"
fi

# A TMC control unit (CTCU) filters the trace IDs each ETR accepts. Without a
# registered CTCU the ETR receives no trace, so load coresight_ctcu (released
# in cleanup when loaded here) and report the state on the console.
coresight_ctcu_prepare "$CS_DEVICES" >"$OUT_DIR/ctcu.txt"
log_info "CTCU: $(cat "$OUT_DIR/ctcu.txt")"

ETR_SIDS="$OUT_DIR/etr-stream-ids.txt"
: >"$ETR_SIDS"
smmu_etrs=0
total_caps=0
mem_start=$(mem_avail_kb)
proc_start=$(proc_count)
log_info "Baseline: MemAvailable=${mem_start:-unknown} kB processes=$proc_start"
# Enable state of every CoreSight source and sink before the first capture, so
# only a node this run left enabled is reported (state owned by others is not).
EN_BASE="$OUT_DIR/enable-baseline.txt"
: >"$EN_BASE"
for e in "$CS_DEVICES"/*/enable_source "$CS_DEVICES"/*/enable_sink; do
    [ -e "$e" ] || continue
    printf '%s %s\n' "$e" "$(cat "$e" 2>/dev/null)" >>"$EN_BASE"
done
log_info "Enable baseline ($(wc -l <"$EN_BASE" | tr -d '[:space:]') nodes), enabled before the run:"
grep ' 1$' "$EN_BASE" || log_info "  none"
# Resource snapshot after each capture. The first capture is a warm-up (buffer
# allocation, page cache of trace.bin), the leak gate starts after it. The gate
# judges kernel_kb (kernel-held memory without page cache and process memory),
# slab, open files and tasks; MemAvailable moves with page cache and unrelated
# services and is only logged.
MEM_TABLE="$OUT_DIR/memavail.txt"
printf 'etr mode iter memavail_kb kernel_kb slab_kb file_handles tasks\n' >"$MEM_TABLE"
snap_last=""
printf 'etr mode iter bytes result detail\n' >"$OUT_DIR/iterations.txt"
# The longest capture so far, so a capture that could overrun the budget is not started.
CAP_MAX_S=0
# The kernel log is saved per capture, from the mark taken before it to the
# mark taken after it, so a window stays far shorter than the time the
# printk ring takes to wrap. The windows are concatenated in KLOG for the
# fault scans; a window whose start mark is gone is reported, not hidden.
KLOG="$OUT_DIR/kernel-during-test.log"
: >"$KLOG"
WIN_MARK=$LOG_MARK
KLOG_WINDOWS=0
KLOG_GAPS=""

while IFS= read -r etr; do
    [ -n "$etr" ] || continue
    etr_name=${etr##*/}
    etr_parent=$(readlink -f "$etr") || etr_parent=""
    etr_parent=${etr_parent%/*}
    etr_node=$(readlink -f "$etr_parent/of_node" 2>/dev/null || true)
    if [ -z "$etr_node" ] || [ ! -d "$etr_node" ] || ! dt_node_has_property "$etr_node" iommus; then
        log_info "$etr_name has no device-tree iommus, not behind an SMMU, not exercised"
        continue
    fi
    smmu_etrs=$((smmu_etrs + 1))
    group0=$(iommu_device_group "$etr_parent") || group0=""
    if [ -z "$group0" ]; then
        test_result_record FAIL "$etr_name has iommus in the device tree but ${etr_parent##*/} has no IOMMU group before the run"
        continue
    fi
    if etr_sids=$(iommu_dt_stream_ids "$etr_node"); then
        printf '%s\n' "$etr_sids" | sed "s/^/$etr_name /" >>"$ETR_SIDS"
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
                log_info "$etr_name does not offer $mode (available: $etr_modes)"
                continue
                ;;
        esac
        if ! coresight_write "$etr/buf_mode_preferred" "$mode" ||
           ! coresight_write "$etr/buffer_size" "$BUFFER_SIZE"; then
            test_result_record FAIL "$etr_name rejected buf_mode_preferred=$mode or buffer_size=$BUFFER_SIZE"
            continue
        fi
        i=1
        mode_ok=1
        mode_stop=0
        mode_warm=""
        mode_caps=0
        mode_runs=0
        invalid=0
        invalid_list=""
        while [ "$i" -le "$ITERATIONS" ]; do
            if ! used=$(time_budget_fits "$START_S" "$TIME_BUDGET" "$CAP_MAX_S"); then
                test_result_record FAIL "$etr_name $mode stopped after $((i - 1)) of $ITERATIONS captures: $used s of the --time-budget $TIME_BUDGET s are used and the longest capture so far took $CAP_MAX_S s; raise --time-budget or lower --iterations or --decode-bytes"
                mode_ok=0
                break
            fi
            cap_t0=$(get_monotonic_seconds)
            cap_dir="$OUT_DIR/$etr_name-$mode-$i"
            mkdir -p "$cap_dir" || test_result_finish FAIL "Cannot create $cap_dir"
            t0=$(get_monotonic_ms)
            coresight_capture "$CS_DEVICES" /dev "$cap_dir" "" "$etr" >"$cap_dir/capture.log" 2>&1
            cap_rc=$?
            t1=$(get_monotonic_ms)
            mode_runs=$((mode_runs + 1))
            next_mark=$(kernel_log_mark) || next_mark=""
            KLOG_WINDOWS=$((KLOG_WINDOWS + 1))
            if [ -n "$WIN_MARK" ] && kernel_log_since "$WIN_MARK" "$cap_dir/kernel.log" "" "$next_mark"; then
                cat "$cap_dir/kernel.log" >>"$KLOG"
                win_note="kernel log $(wc -l <"$cap_dir/kernel.log" | tr -d '[:space:]') lines"
                if [ "$KERNEL_LOG_SINCE_STATUS" != exact ]; then
                    win_note="$win_note, INCOMPLETE: start mark $KERNEL_LOG_SINCE_STATUS"
                    KLOG_GAPS="$KLOG_GAPS $etr_name-$mode-$i"
                    log_warn "Kernel log window of $etr_name $mode iteration $i is incomplete: its start mark is $KERNEL_LOG_SINCE_STATUS (the printk ring buffer wrapped or was cleared), faults logged early in this capture may be missing"
                fi
            else
                win_note="kernel log unreadable"
                KLOG_GAPS="$KLOG_GAPS $etr_name-$mode-$i"
            fi
            WIN_MARK=$next_mark
            case "$cap_rc" in
                0)
                    cap_bytes=$(wc -c <"$cap_dir/trace.bin" | tr -d '[:space:]')
                    if cap_detail=$(coresight_source_window_check "$cap_dir" "$DECODE_BYTES"); then
                        printf '%s %s %s %s PASS %s\n' "$etr_name" "$mode" "$i" "$cap_bytes" "$cap_detail" >>"$OUT_DIR/iterations.txt"
                        log_info "[$etr_name/$mode #$i/$ITERATIONS] PASS bytes=$cap_bytes in $((t1 - t0)) ms $cap_detail; $win_note"
                        total_caps=$((total_caps + 1))
                        snap_last=$(system_resource_snapshot)
                        printf '%s %s %s %s %s %s %s %s\n' "$etr_name" "$mode" "$i" \
                            "$(system_resource_field "$snap_last" mem_available_kb)" \
                            "$(system_resource_field "$snap_last" kernel_kb)" \
                            "$(system_resource_field "$snap_last" slab_kb)" \
                            "$(system_resource_field "$snap_last" file_handles)" \
                            "$(system_resource_field "$snap_last" tasks)" >>"$MEM_TABLE"
                        mode_caps=$((mode_caps + 1))
                        if [ -z "$mode_warm" ]; then
                            mode_warm=$snap_last
                        fi
                    else
                        printf '%s %s %s %s FAIL %s\n' "$etr_name" "$mode" "$i" "$cap_bytes" "$cap_detail" >>"$OUT_DIR/iterations.txt"
                        # Everything needed to tell a short read, an empty route
                        # and a trace ID filter problem apart, on the console.
                        log_info "[$etr_name/$mode #$i/$ITERATIONS] invalid: capture $cap_bytes bytes in $((t1 - t0)) ms, $win_note; capture.log:"
                        cat "$cap_dir/capture.log"
                        log_file_with_label "trace-ids (id bytes async)" "$cap_dir/trace-ids.txt" 16
                        log_file_with_label "trace-ids-newest (id bytes async)" "$cap_dir/trace-ids-newest.txt" 16
                        log_file_with_label_escaped "kernel-window" "$cap_dir/kernel.log" 40
                        test_result_record FAIL "$etr_name $mode iteration $i/$ITERATIONS read $cap_bytes bytes in $((t1 - t0)) ms without decodable source trace: $cap_detail; trace IDs (id bytes async): $(awk 'NR <= 16 { printf "%s%s", (NR > 1 ? "; " : ""), $0 }' "$cap_dir/trace-ids.txt"), see $cap_dir"
                        mode_ok=0
                        invalid=$((invalid + 1))
                        invalid_list="$invalid_list $i"
                    fi
                    ;;
                4)
                    cat "$cap_dir/capture.log"
                    log_file_with_label_escaped "kernel-window" "$cap_dir/kernel.log" 40
                    test_result_record SKIP "$etr_name $mode iteration $i was not exercised: $(tail -n 1 "$cap_dir/capture.log")"
                    mode_ok=0
                    mode_stop=1
                    ;;
                *)
                    cat "$cap_dir/capture.log"
                    log_file_with_label_escaped "kernel-window" "$cap_dir/kernel.log" 40
                    test_result_record FAIL "$etr_name $mode iteration $i/$ITERATIONS capture failed: $(tail -n 1 "$cap_dir/capture.log"), see $cap_dir"
                    mode_ok=0
                    mode_stop=1
                    ;;
            esac
            cap_s=$(($(get_monotonic_seconds) - cap_t0))
            [ "$cap_s" -le "$CAP_MAX_S" ] || CAP_MAX_S=$cap_s
            [ "$mode_stop" -eq 0 ] || break
            i=$((i + 1))
        done
        if [ "$invalid" -gt 0 ]; then
            test_result_record FAIL "$etr_name $mode: $invalid of $mode_runs captures held no decodable source trace (iterations:$invalid_list)"
        fi
        if [ "$mode_ok" -eq 1 ] && [ "$mode_caps" -gt 1 ]; then
            # Per mode: the first capture of each mode (first tmc-sg table or flat buffer
            # allocation) is its own warm-up, so one-time allocations do not count as growth.
            log_info "$etr_name $mode warm-up snapshot: $mode_warm"
            log_info "$etr_name $mode final snapshot:   $snap_last"
            if growth=$(system_resource_growth "$mode_warm" "$snap_last" 64 20 "$KERNEL_GROWTH_KB" "$KERNEL_GROWTH_KB"); then
                log_info "$etr_name $mode resource growth within limits: $(system_resource_summary "$mode_warm" "$snap_last")"
            else
                test_result_record FAIL "$etr_name $mode kernel resources grew after the mode warm-up capture across $mode_caps captures: $growth, ETR buffers may leak, see $MEM_TABLE"
                mode_ok=0
            fi
        fi
        if [ "$mode_ok" -eq 1 ]; then
            group1=$(iommu_device_group "$etr_parent") || group1=""
            if [ "$group1" = "$group0" ]; then
                test_result_record PASS "$etr_name $mode: $ITERATIONS/$ITERATIONS captures held decodable trace and the IOMMU group stayed '$group0'"
            else
                test_result_record FAIL "$etr_name $mode: IOMMU group changed from '$group0' to '${group1:-none}' during $ITERATIONS captures"
            fi
        fi
    done
done <"$OUT_DIR/etr-devices.txt"

if [ "$smmu_etrs" -eq 0 ]; then
    test_result_finish SKIP "No TMC-ETR has iommus in the device tree, ETR DMA is not behind an SMMU on this target"
fi

mem_end=$(mem_avail_kb)
proc_end=$(proc_count)
log_info "Summary: captures=$total_caps longest_capture=${CAP_MAX_S}s run_time=$(($(get_monotonic_seconds) - START_S))s of ${TIME_BUDGET}s MemAvailable ${mem_start:-?} -> ${mem_end:-?} kB processes $proc_start -> $proc_end"
log_info "Resource snapshot after each capture (first capture of each mode is its warm-up baseline):"
cat "$MEM_TABLE"
if [ "$proc_end" -gt $((proc_start + 20)) ]; then
    test_result_record FAIL "Process count grew from $proc_start to $proc_end across the run, a capture workload was left running"
fi
for e in "$CS_DEVICES"/*/enable_source "$CS_DEVICES"/*/enable_sink; do
    [ -e "$e" ] || continue
    if [ "$(cat "$e" 2>/dev/null)" = 1 ]; then
        if grep -qx "$e 1" "$EN_BASE"; then
            log_info "$e was already enabled before the run, not attributed to this test"
        else
            test_result_record FAIL "$e was disabled before the run and is enabled after it, a capture left tracing active"
        fi
    fi
done

if [ -n "$LOG_MARK" ]; then
    # The rest of the run after the last capture is the last window.
    if [ -n "$WIN_MARK" ] && kernel_log_since "$WIN_MARK" "$OUT_DIR/kernel-after-captures.log"; then
        cat "$OUT_DIR/kernel-after-captures.log" >>"$KLOG"
        [ "$KERNEL_LOG_SINCE_STATUS" = exact ] || KLOG_GAPS="$KLOG_GAPS after-captures"
    else
        KLOG_GAPS="$KLOG_GAPS after-captures"
    fi
    while read -r f_etr f_sid f_mask; do
        [ -n "$f_etr" ] || continue
        if smmu_context_fault_lines "$KLOG" "$f_sid" "$f_mask" >"$OUT_DIR/faults-$f_etr.log"; then
            test_result_record FAIL "SMMU context faults for $f_etr stream $f_sid during $total_caps captures: $(head -n 1 "$OUT_DIR/faults-$f_etr.log")"
            log_file_with_label_escaped "smmu-fault" "$OUT_DIR/faults-$f_etr.log" 40
        fi
    done <"$ETR_SIDS"
    if coresight_kernel_faults "$KLOG" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        test_result_record FAIL "The kernel logged a CoreSight fault during the run: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
        log_file_with_label_escaped "kernel-fault" "$OUT_DIR/kernel-faults.log" 40
    fi
    if [ -n "$KLOG_GAPS" ]; then
        log_warn "Kernel log evidence is incomplete for $(echo "$KLOG_GAPS" | wc -w | tr -d '[:space:]') of the kernel log windows ($KLOG_WINDOWS captures and the rest of the run):$KLOG_GAPS; the start mark had left the printk ring buffer or the log was unreadable, SMMU and CoreSight faults in those windows were not checked"
    else
        log_info "SMMU and CoreSight fault scan covered the kernel log of all $KLOG_WINDOWS capture windows"
    fi
else
    log_warn "Kernel log is unavailable, SMMU faults during the run were not checked"
fi

if [ "$total_caps" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No ETR capture completed behind the SMMU on this target"
fi
test_result_finish
