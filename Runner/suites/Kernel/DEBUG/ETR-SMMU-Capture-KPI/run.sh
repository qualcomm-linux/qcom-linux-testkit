#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure CoreSight TMC-ETR capture wall time and trace throughput behind the
# SMMU per ETR and buffer mode: warm-up captures, then SAMPLES measured ones,
# reporting median/min/max. Optional goals fail the test when missed.
# Each capture's oldest and newest --decode-bytes are decoded for the source
# trace and a --time-budget guard publishes the verdict inside the LAVA test
# timeout.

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

TESTNAME="ETR-SMMU-Capture-KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CS_DEVICES=/sys/bus/coresight/devices
SAMPLES=${SAMPLES:-5}
WARMUP=${WARMUP:-1}
BUFFER_SIZE=${BUFFER_SIZE:-0x400000}
MAX_CAPTURE_MS=${MAX_CAPTURE_MS:-}
MIN_BYTES=${MIN_BYTES:-}
DECODE_BYTES=0x40000
TIME_BUDGET=840
ETR_MODES="flat tmc-sg"
RESTORE_LIST=""

usage() {
    cat <<EOF2
Usage: $0 [--samples N] [--warmup N] [--buffer-size BYTES] [--max-capture-ms MS] [--min-bytes N]
          [--decode-bytes BYTES] [--time-budget S] [--help]

  --samples         measured captures per ETR and mode (default $SAMPLES)
  --warmup          unmeasured captures first (default $WARMUP)
  --buffer-size     ETR buffer size, page multiple (default $BUFFER_SIZE)
  --max-capture-ms  optional goal for the median capture wall time
  --min-bytes       optional goal for the median trace bytes read
  --decode-bytes    decode the oldest and the newest BYTES of each capture, a
                    multiple of 16, 0 for the whole capture (default $DECODE_BYTES)
  --time-budget     do not start a capture that could end past S seconds of
                    run time, so the verdict is always published (default $TIME_BUDGET)
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples|--warmup|--buffer-size|--max-capture-ms|--min-bytes|--decode-bytes|--time-budget)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --samples) SAMPLES=$2 ;;
                --warmup) WARMUP=$2 ;;
                --buffer-size) BUFFER_SIZE=$2 ;;
                --max-capture-ms) MAX_CAPTURE_MS=$2 ;;
                --min-bytes) MIN_BYTES=$2 ;;
                --decode-bytes) DECODE_BYTES=$2 ;;
                --time-budget) TIME_BUDGET=$2 ;;
            esac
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
case "$SAMPLES" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--samples must be a positive integer, got '$SAMPLES'" ;;
esac
case "$TIME_BUDGET" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--time-budget must be a positive number of seconds, got '$TIME_BUDGET'" ;;
esac
case "$WARMUP" in
    ''|*[!0-9]*) test_result_finish FAIL "--warmup must be a non-negative integer, got '$WARMUP'" ;;
esac
case "$MAX_CAPTURE_MS" in
    *[!0-9]*) test_result_finish FAIL "--max-capture-ms must be an integer, got '$MAX_CAPTURE_MS'" ;;
esac
case "$MIN_BYTES" in
    *[!0-9]*) test_result_finish FAIL "--min-bytes must be an integer, got '$MIN_BYTES'" ;;
esac
for spec in "buffer-size:$BUFFER_SIZE" "decode-bytes:$DECODE_BYTES"; do
    val=${spec#*:}
    case "$val" in
        0x*|0X*)
            case "${val#0[xX]}" in
                ''|*[!0-9a-fA-F]*) test_result_finish FAIL "--${spec%%:*} must be a decimal or 0x hex byte count, got '$val'" ;;
            esac
            ;;
        ''|*[!0-9]*)
            test_result_finish FAIL "--${spec%%:*} must be a decimal or 0x hex byte count, got '$val'"
            ;;
    esac
done
DECODE_BYTES=$((DECODE_BYTES))
[ $((DECODE_BYTES % 16)) -eq 0 ] ||
    test_result_finish FAIL "--decode-bytes $DECODE_BYTES must be a multiple of the 16-byte formatter frame"
PAGE_SIZE=$(getconf PAGESIZE 2>/dev/null || printf '4096\n')
if [ $((BUFFER_SIZE)) -le 0 ] || [ $((BUFFER_SIZE % PAGE_SIZE)) -ne 0 ]; then
    test_result_finish FAIL "--buffer-size $BUFFER_SIZE must be a positive multiple of the $PAGE_SIZE-byte page size"
fi
BUFFER_SIZE=$(printf '0x%x' "$((BUFFER_SIZE))")

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies taskset awk grep od find readlink wc sort; then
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
log_info "Evidence: $OUT_DIR samples=$SAMPLES warmup=$WARMUP buffer=$BUFFER_SIZE decode_bytes=$DECODE_BYTES time_budget=${TIME_BUDGET}s goals: max_capture_ms=${MAX_CAPTURE_MS:-none} min_bytes=${MIN_BYTES:-none}"
log_info "Workload: bounded CPU workload traced by an ETM/ETE into the ETR, debug build"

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
trap 'test_result_finish FAIL "ETR SMMU KPI run interrupted, inspect $OUT_DIR"' HUP INT TERM

# stats_line <file>: print "median min max" of the integers in <file>.
stats_line() {
    sort -n "$1" | awk '{v[NR]=$1} END {if (NR==0) exit 1; m=(NR%2)?v[(NR+1)/2]:int((v[NR/2]+v[NR/2+1])/2); print m, v[1], v[NR]}'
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
RESULTS_TSV="$OUT_DIR/kpi-results.tsv"
printf 'etr\tmode\tmetric\tunit\tmedian\tmin\tmax\n' >"$RESULTS_TSV"
smmu_etrs=0
measured=0
# The longest capture and source check so far, so a capture that could
# overrun the budget is not started.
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
        log_info "$etr_name has no device-tree iommus, not behind an SMMU, not measured"
        continue
    fi
    smmu_etrs=$((smmu_etrs + 1))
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
        ms_file="$OUT_DIR/$etr_name-$mode-ms.txt"
        by_file="$OUT_DIR/$etr_name-$mode-bytes.txt"
        : >"$ms_file"
        : >"$by_file"
        n=1
        total=$((WARMUP + SAMPLES))
        bad=0
        invalid=0
        invalid_list=""
        printf '%s\n' "[$etr_name/$mode] sample kind capture_ms bytes (capture and check seconds: source check; kernel log window)"
        while [ "$n" -le "$total" ]; do
            if ! used=$(time_budget_fits "$START_S" "$TIME_BUDGET" "$CAP_MAX_S"); then
                test_result_record FAIL "$etr_name $mode was not measured: stopped after $((n - 1)) of $total captures ($WARMUP warm-up), $used s of the --time-budget $TIME_BUDGET s are used and the longest capture so far took $CAP_MAX_S s; raise --time-budget or lower --samples or --decode-bytes"
                bad=1
                break
            fi
            cap_t0=$(get_monotonic_seconds)
            cap_dir="$OUT_DIR/$etr_name-$mode-$n"
            mkdir -p "$cap_dir" || test_result_finish FAIL "Cannot create $cap_dir"
            t0=$(get_monotonic_ms)
            coresight_capture "$CS_DEVICES" /dev "$cap_dir" "" "$etr" >"$cap_dir/capture.log" 2>&1
            cap_rc=$?
            t1=$(get_monotonic_ms)
            next_mark=$(kernel_log_mark) || next_mark=""
            KLOG_WINDOWS=$((KLOG_WINDOWS + 1))
            if [ -n "$WIN_MARK" ] && kernel_log_since "$WIN_MARK" "$cap_dir/kernel.log" "" "$next_mark"; then
                cat "$cap_dir/kernel.log" >>"$KLOG"
                win_note="kernel log $(wc -l <"$cap_dir/kernel.log" | tr -d '[:space:]') lines"
                if [ "$KERNEL_LOG_SINCE_STATUS" != exact ]; then
                    win_note="$win_note, INCOMPLETE: start mark $KERNEL_LOG_SINCE_STATUS"
                    KLOG_GAPS="$KLOG_GAPS $etr_name-$mode-$n"
                    log_warn "Kernel log window of $etr_name $mode sample $n is incomplete: its start mark is $KERNEL_LOG_SINCE_STATUS (the printk ring buffer wrapped or was cleared), faults logged early in this capture may be missing"
                fi
            else
                win_note="kernel log unreadable"
                KLOG_GAPS="$KLOG_GAPS $etr_name-$mode-$n"
            fi
            WIN_MARK=$next_mark
            if [ "$cap_rc" -ne 0 ]; then
                cat "$cap_dir/capture.log"
                log_file_with_label_escaped "kernel-window" "$cap_dir/kernel.log" 40
                if [ "$cap_rc" -eq 4 ]; then
                    test_result_record SKIP "$etr_name $mode sample $n was not exercised: $(tail -n 1 "$cap_dir/capture.log")"
                else
                    test_result_record FAIL "$etr_name $mode sample $n capture failed: $(tail -n 1 "$cap_dir/capture.log"), measurement invalid, see $cap_dir"
                fi
                bad=1
                break
            fi
            cap_bytes=$(wc -c <"$cap_dir/trace.bin" | tr -d '[:space:]')
            cap_detail=$(coresight_source_window_check "$cap_dir" "$DECODE_BYTES")
            chk_rc=$?
            cap_s=$(($(get_monotonic_seconds) - cap_t0))
            [ "$cap_s" -le "$CAP_MAX_S" ] || CAP_MAX_S=$cap_s
            if [ "$chk_rc" -ne 0 ]; then
                # Everything needed to tell a short read, an empty route and
                # a trace ID filter problem apart, on the console.
                log_info "[$etr_name/$mode] sample $n is invalid: capture $cap_bytes bytes in $((t1 - t0)) ms, capture and check ${cap_s}s, $win_note; capture.log:"
                cat "$cap_dir/capture.log"
                log_file_with_label "trace-ids (id bytes async)" "$cap_dir/trace-ids.txt" 16
                log_file_with_label "trace-ids-newest (id bytes async)" "$cap_dir/trace-ids-newest.txt" 16
                log_file_with_label_escaped "kernel-window" "$cap_dir/kernel.log" 40
                test_result_record FAIL "$etr_name $mode sample $n holds no decodable source trace: $cap_detail; capture $cap_bytes bytes in $((t1 - t0)) ms, trace IDs (id bytes async): $(awk 'NR <= 16 { printf "%s%s", (NR > 1 ? "; " : ""), $0 }' "$cap_dir/trace-ids.txt"), measurement invalid, see $cap_dir"
                invalid=$((invalid + 1))
                invalid_list="$invalid_list $n"
                n=$((n + 1))
                continue
            fi
            kind=measured
            if [ "$n" -le "$WARMUP" ]; then
                kind=warmup
            else
                printf '%s\n' "$((t1 - t0))" >>"$ms_file"
                printf '%s\n' "$cap_bytes" >>"$by_file"
            fi
            printf '%s\n' "[$etr_name/$mode] $n $kind $((t1 - t0)) $cap_bytes (capture and check ${cap_s}s: $cap_detail; $win_note)"
            n=$((n + 1))
        done
        if [ "$invalid" -gt 0 ]; then
            test_result_record FAIL "$etr_name $mode: $invalid of $((n - 1)) captures ($WARMUP warm-up) held no decodable source trace (samples:$invalid_list), the mode is not measured"
            continue
        fi
        [ "$bad" -eq 0 ] || continue
        ms_stats=$(stats_line "$ms_file") || ms_stats=""
        by_stats=$(stats_line "$by_file") || by_stats=""
        if [ -z "$ms_stats" ] || [ -z "$by_stats" ]; then
            test_result_record FAIL "$etr_name $mode produced no measured samples"
            continue
        fi
        # shellcheck disable=SC2086
        set -- $ms_stats
        ms_med=$1
        ms_min=$2
        ms_max=$3
        # shellcheck disable=SC2086
        set -- $by_stats
        by_med=$1
        by_min=$2
        by_max=$3
        printf '%s\t%s\tcapture_time\tms\t%s\t%s\t%s\n' "$etr_name" "$mode" "$ms_med" "$ms_min" "$ms_max" >>"$RESULTS_TSV"
        printf '%s\t%s\ttrace_bytes\tbytes\t%s\t%s\t%s\n' "$etr_name" "$mode" "$by_med" "$by_min" "$by_max" >>"$RESULTS_TSV"
        log_info "[$etr_name/$mode] capture_time ms median=$ms_med min=$ms_min max=$ms_max; trace_bytes median=$by_med min=$by_min max=$by_max (buffer $BUFFER_SIZE, $SAMPLES samples)"
        measured=$((measured + 1))
        goal_ok=1
        if [ -n "$MAX_CAPTURE_MS" ] && [ "$ms_med" -gt "$MAX_CAPTURE_MS" ]; then
            test_result_record FAIL "$etr_name $mode median capture time $ms_med ms exceeds the goal $MAX_CAPTURE_MS ms"
            goal_ok=0
        fi
        if [ -n "$MIN_BYTES" ] && [ "$by_med" -lt "$MIN_BYTES" ]; then
            test_result_record FAIL "$etr_name $mode median trace $by_med bytes is below the goal $MIN_BYTES bytes"
            goal_ok=0
        fi
        if [ "$goal_ok" -eq 1 ]; then
            test_result_record PASS "$etr_name $mode measured $SAMPLES captures: median ${ms_med} ms (min $ms_min, max $ms_max), median $by_med bytes"
        fi
    done
done <"$OUT_DIR/etr-devices.txt"

if [ "$smmu_etrs" -eq 0 ]; then
    test_result_finish SKIP "No TMC-ETR has iommus in the device tree, ETR DMA is not behind an SMMU on this target"
fi
if mkdir -p "$PWD/results"; then
    cp "$RESULTS_TSV" "$PWD/results/$TESTNAME-kpi.tsv" || log_warn "Could not copy the KPI table to $PWD/results"
fi
log_info "Run time $(($(get_monotonic_seconds) - START_S)) s of the $TIME_BUDGET s budget, longest capture and check ${CAP_MAX_S}s"
log_info "KPI table:"
cat "$RESULTS_TSV"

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
            test_result_record FAIL "SMMU context faults for $f_etr stream $f_sid during the measurement: $(head -n 1 "$OUT_DIR/faults-$f_etr.log")"
            log_file_with_label_escaped "smmu-fault" "$OUT_DIR/faults-$f_etr.log" 40
        fi
    done <"$ETR_SIDS"
    if coresight_kernel_faults "$KLOG" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        test_result_record FAIL "The kernel logged a CoreSight fault during the measurement: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
        log_file_with_label_escaped "kernel-fault" "$OUT_DIR/kernel-faults.log" 40
    fi
    if [ -n "$KLOG_GAPS" ]; then
        log_warn "Kernel log evidence is incomplete for $(echo "$KLOG_GAPS" | wc -w | tr -d '[:space:]') of the kernel log windows ($KLOG_WINDOWS captures and the rest of the run):$KLOG_GAPS; the start mark had left the printk ring buffer or the log was unreadable, SMMU and CoreSight faults in those windows were not checked"
    else
        log_info "SMMU and CoreSight fault scan covered the kernel log of all $KLOG_WINDOWS capture windows"
    fi
else
    log_warn "Kernel log is unavailable, SMMU faults during the measurement were not checked"
fi

if [ "$measured" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No ETR capture was measured behind the SMMU on this target"
fi
test_result_finish
