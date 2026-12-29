#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate CoreSight TMC-ETR stability behind the SMMU: repeat CPU trace
# captures through every ETR that has iommus, rotating the flat and
# scatter-gather buffer modes and two buffer sizes so the driver allocates
# and frees its DMA buffer on every capture, for ITERATIONS or DURATION.
# Every capture must hold the source's trace, the buffers must be released
# afterwards without memory loss, and no SMMU context fault may hit an ETR.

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
# shellcheck disable=SC1091
. "$TOOLS/coresight_common.sh"

TESTNAME="ETR-SMMU-Trace-Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"

ITERATIONS=0
DURATION=120
BUFFER_SIZES="0x10000 0x20000"
HEALTH_EVERY=10
MAX_FILE_GROWTH=256
MAX_SLAB_GROWTH_KB=16384
MAX_KERNEL_GROWTH_KB=65536
MAX_TASK_GROWTH=32
MAX_MEM_DROP_KB=65536
ETR_MODES="flat tmc-sg"

usage() {
    cat <<EOF
Usage: $0 [options]

  --iterations N        Captures to run, 0 for no limit (default $ITERATIONS)
  --duration S          Seconds to run, 0 for no limit (default $DURATION).
                        The run stops at whichever limit comes first.
  --buffer-sizes LIST   Space or comma separated ETR buffer sizes to rotate,
                        page multiples (default "$BUFFER_SIZES")
  --health-every N      Check system resources every N captures (default $HEALTH_EVERY)
  --max-mem-drop-kb N   Allowed MemAvailable drop after the buffers are
                        released (default $MAX_MEM_DROP_KB)
  --max-file-growth N   Allowed growth of allocated file handles (default $MAX_FILE_GROWTH)
  --max-slab-growth-kb N
                        Allowed growth of slab (default $MAX_SLAB_GROWTH_KB)
  --max-kernel-growth-kb N
                        Allowed growth of kernel-held memory (default $MAX_KERNEL_GROWTH_KB)
  --max-task-growth N   Allowed growth of the task count (default $MAX_TASK_GROWTH)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--duration|--buffer-sizes|--health-every|--max-mem-drop-kb|--max-file-growth|--max-slab-growth-kb|--max-kernel-growth-kb|--max-task-growth)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --duration) DURATION=$2 ;;
                --buffer-sizes) BUFFER_SIZES=$(printf '%s\n' "$2" | tr ',' ' ') ;;
                --health-every) HEALTH_EVERY=$2 ;;
                --max-mem-drop-kb) MAX_MEM_DROP_KB=$2 ;;
                --max-file-growth) MAX_FILE_GROWTH=$2 ;;
                --max-slab-growth-kb) MAX_SLAB_GROWTH_KB=$2 ;;
                --max-kernel-growth-kb) MAX_KERNEL_GROWTH_KB=$2 ;;
                --max-task-growth) MAX_TASK_GROWTH=$2 ;;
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
for spec in "iterations:$ITERATIONS:0" "duration:$DURATION:0" "health-every:$HEALTH_EVERY:1" \
            "max-mem-drop-kb:$MAX_MEM_DROP_KB:0" "max-file-growth:$MAX_FILE_GROWTH:0" \
            "max-slab-growth-kb:$MAX_SLAB_GROWTH_KB:0" "max-kernel-growth-kb:$MAX_KERNEL_GROWTH_KB:0" "max-task-growth:$MAX_TASK_GROWTH:0"; do
    name=${spec%%:*}
    val=${spec#*:}
    min=${val#*:}
    val=${val%:*}
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "--$name must be a number, got '$val'" ;;
    esac
    [ "$val" -ge "$min" ] || test_result_finish FAIL "--$name must be at least $min, got $val"
done
if [ "$ITERATIONS" -eq 0 ] && [ "$DURATION" -eq 0 ]; then
    test_result_finish FAIL "--iterations and --duration are both 0, set at least one limit"
fi
PAGE_SIZE=$(getconf PAGESIZE 2>/dev/null || printf '4096\n')
[ -n "$BUFFER_SIZES" ] || test_result_finish FAIL "--buffer-sizes needs at least one size"
for size in $BUFFER_SIZES; do
    case "$size" in
        0x*|0X*)
            case "${size#0[xX]}" in
                ''|*[!0-9a-fA-F]*) test_result_finish FAIL "--buffer-sizes entries must be decimal or 0x hex byte counts, got '$size'" ;;
            esac
            ;;
        ''|*[!0-9]*) test_result_finish FAIL "--buffer-sizes entries must be decimal or 0x hex byte counts, got '$size'" ;;
    esac
    if [ $((size)) -le 0 ] || [ $((size % PAGE_SIZE)) -ne 0 ]; then
        test_result_finish FAIL "--buffer-sizes entry $size must be a positive multiple of the $PAGE_SIZE-byte page size"
    fi
done

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat readlink taskset wc sort grep; then
    test_result_finish SKIP "Image-provided utilities for the ETR capture are unavailable (awk od cat readlink taskset wc sort grep)"
fi
if [ ! -d "$CS_ROOT" ]; then
    reason=$(coresight_bus_absent_reason)
    case $? in
        1) test_result_finish FAIL "$reason" ;;
        *) test_result_finish SKIP "$reason" ;;
    esac
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "Configuring ETR buffers and trace sources needs root"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
ETR_RESTORE="$OUT_DIR/etr-restore.txt"
: >"$ETR_RESTORE" || test_result_finish FAIL "Cannot write $ETR_RESTORE"
IDLE_RESTORE="$OUT_DIR/cpuidle-restore.txt"
WINDOWS="$OUT_DIR/capture-windows.tsv"
: >"$WINDOWS" || test_result_finish FAIL "Cannot write $WINDOWS"

# cleanup
# Restore every ETR buffer mode and size this test changed and unload the
# CTCU driver when this test loaded it.
cleanup() {
    cleanup_rc=0
    coresight_idle_release_all "$IDLE_RESTORE" || cleanup_rc=1
    if ! coresight_etr_restore_buffers "$ETR_RESTORE"; then
        log_fail "Could not restore the ETR buffer settings recorded in $ETR_RESTORE"
        cleanup_rc=1
    fi
    if [ "${CORESIGHT_CTCU_LOADED:-0}" = 1 ]; then
        coresight_ctcu_release
        [ -e /sys/module/coresight_ctcu ] || log_info "Unloaded coresight_ctcu, which this test loaded"
    fi
    if [ "$cleanup_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "ETR SMMU stability validation interrupted, inspect $OUT_DIR"' HUP INT TERM

LOG_MARK=$(kernel_log_mark || printf '0\n')
coresight_etr_devices "$CS_ROOT" >"$OUT_DIR/etr-devices.txt" ||
    test_result_finish SKIP "No CoreSight TMC-ETR with buffer mode controls is registered, the device tree has no enabled ETR or the kernel lacks CONFIG_CORESIGHT_LINK_AND_SINK_TMC"
# Called directly so CORESIGHT_CTCU_LOADED reaches the cleanup.
coresight_ctcu_prepare "$CS_ROOT" >"$OUT_DIR/ctcu.txt"
log_info "$(cat "$OUT_DIR/ctcu.txt")"

# One plan row per ETR behind the SMMU, buffer mode and size.
: >"$OUT_DIR/plan.txt"
: >"$OUT_DIR/etr-stream-ids.txt"
while IFS= read -r etr; do
    [ -n "$etr" ] || continue
    name=${etr##*/}
    parent=$(readlink -f "$etr") || parent=""
    parent=${parent%/*}
    node=$(readlink -f "$parent/of_node" 2>/dev/null || true)
    if [ -z "$node" ] || ! dt_node_has_property "$node" iommus; then
        log_info "$name has no iommus in the device tree, its DMA is not behind an SMMU, not exercised"
        continue
    fi
    if ! iommu_device_group "$parent" >/dev/null 2>&1; then
        log_warn "$name has iommus but no IOMMU group, ETR-SMMU-Trace-Capture reports this; its captures still run"
    fi
    iommu_dt_stream_ids "$node" 2>/dev/null | sed "s/^/$name /" >>"$OUT_DIR/etr-stream-ids.txt"
    modes=$(cat "$etr/buf_modes_available" 2>/dev/null || true)
    for mode in $ETR_MODES; do
        case " $modes " in
            *" $mode "*) ;;
            *) continue ;;
        esac
        for size in $BUFFER_SIZES; do
            printf '%s %s %#x\n' "$etr" "$mode" "$((size))" >>"$OUT_DIR/plan.txt"
        done
    done
done <"$OUT_DIR/etr-devices.txt"
[ -s "$OUT_DIR/plan.txt" ] ||
    test_result_finish SKIP "No TMC-ETR has iommus in the device tree with a flat or tmc-sg buffer mode, ETR DMA is not behind an SMMU on this target"
PLAN_ROWS=$(wc -l <"$OUT_DIR/plan.txt" | tr -d ' ')
log_info "Rotating $PLAN_ROWS ETR/mode/size combinations: $(awk '{ sub(".*/", "", $1); printf "%s:%s:%s ", $1, $2, $3 }' "$OUT_DIR/plan.txt")"
while read -r etr _; do
    grep -q "^$etr|" "$ETR_RESTORE" 2>/dev/null && continue
    printf '%s|%s|%s\n' "$etr" "$(cat "$etr/buf_mode_preferred" 2>/dev/null)" "$(cat "$etr/buffer_size" 2>/dev/null)" >>"$ETR_RESTORE"
done <"$OUT_DIR/plan.txt"

# Every online CPU stays out of power-down idle for all captures, so the TMC
# ready timeouts the maintainers attribute to trace throughput
# (qualcomm-linux/kernel#1726) are not mixed with CPU PM saves of the path.
coresight_idle_hold_all "$IDLE_RESTORE"
[ "$?" -ne 1 ] || test_result_finish FAIL "Could not hold every online CPU out of power-down idle for the captures, see $IDLE_RESTORE"

BASE=$(system_resource_snapshot)
log_info "Resources at start: $BASE"
printf 'iteration\tresult\tetr\tmode\tsize\tcapture_ms\tbytes\tsource\tsource_bytes\tmem_available_kb\tsunreclaim_kb\n' >"$OUT_DIR/iterations.tsv"
CAP="$OUT_DIR/capture"
START=$(get_monotonic_seconds)
FIRST_FAIL=""
SKIPPED=""
i=0
while :; do
    if [ "$ITERATIONS" -gt 0 ] && [ "$i" -ge "$ITERATIONS" ]; then
        break
    fi
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - START)) -ge "$DURATION" ]; then
        break
    fi
    i=$((i + 1))
    row=$(sed -n "$(((i - 1) % PLAN_ROWS + 1))p" "$OUT_DIR/plan.txt")
    read -r etr mode size <<EOF
$row
EOF
    name=${etr##*/}
    case " $SKIPPED " in
        *" $name "*) continue ;;
    esac
    rm -rf "$CAP"
    mkdir -p "$CAP" || test_result_finish FAIL "Cannot create $CAP"
    reason=""
    bytes=-
    src=-
    sbytes=-
    intact=-
    w0=$(coresight_uptime)
    t0=$(get_clock_ns || printf '0\n')
    if ! coresight_write "$etr/buf_mode_preferred" "$mode"; then
        reason="$name rejected buf_mode_preferred=$mode although buf_modes_available lists it"
    elif ! coresight_write "$etr/buffer_size" "$size"; then
        reason="$name rejected buffer_size=$size"
    else
        coresight_capture "$CS_ROOT" /dev "$CAP" "" "$etr" >"$CAP/capture.log" 2>&1
        rc=$?
        case "$rc" in
            0)
                bytes=$(wc -c <"$CAP/trace.bin" | tr -d ' ')
                src=$(cut -d'|' -f1 "$CAP/route.txt")
                src=${src##*/}
                if detail=$(coresight_source_stream_check "$CAP"); then
                    sbytes=${detail%% *}
                    intact=1
                    [ "$bytes" -le $((size)) ] ||
                        reason="$name returned $bytes bytes from a $size buffer"
                else
                    intact=0
                    reason="$name read $bytes bytes in $mode mode with a $size buffer, but they hold no trace from $src: $detail"
                fi
                ;;
            4)
                log_info "$name not exercised: $(tail -n 1 "$CAP/capture.log")"
                SKIPPED="$SKIPPED $name"
                continue
                ;;
            *)
                intact=0
                reason="$name capture in $mode mode with a $size buffer failed: $(tail -n 1 "$CAP/capture.log")"
                ;;
        esac
        [ -z "$reason" ] || intact=0
        if [ -z "$reason" ] && [ "$(cat "$etr/enable_sink" 2>/dev/null)" != 0 ]; then
            reason="$name is still enabled after the capture"
        fi
    fi
    t1=$(get_clock_ns || printf '0\n')
    [ "$intact" = - ] || coresight_capture_window "$WINDOWS" "$i" "$name mode=$mode size=$size" "$w0" "$bytes" "$intact" \
        "$(awk -v a="$t0" -v b="$t1" -v n="$bytes" 'BEGIN { if (a > 0 && b > a && n ~ /^[0-9]+$/) printf "%.0f", n / ((b - a) / 1e9); else print "-" }')"
    snap=""
    if [ -z "$reason" ] && [ $((i % HEALTH_EVERY)) -eq 0 ]; then
        snap=$(system_resource_snapshot)
        if ! growth=$(system_resource_growth "$BASE" "$snap" "$MAX_FILE_GROWTH" "$MAX_TASK_GROWTH" "$MAX_SLAB_GROWTH_KB" "$MAX_KERNEL_GROWTH_KB"); then
            reason="resources grew: $growth"
        fi
    fi
    ms=$(awk -v a="$t0" -v b="$t1" 'BEGIN { if (a > 0 && b >= a) printf "%.1f", (b - a) / 1e6; else print "-" }')
    state=ok
    [ -z "$reason" ] || state=FAIL
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "$state" "$name" "$mode" "$size" "$ms" "$bytes" "$src" "$sbytes" \
        "$(system_resource_field "$snap" mem_available_kb)" "$(system_resource_field "$snap" sunreclaim_kb)" >>"$OUT_DIR/iterations.tsv"
    if [ -n "$reason" ]; then
        FIRST_FAIL=$i
        log_info "[CAPTURE] $i FAIL $name mode=$mode size=$size ms=$ms bytes=$bytes source=$src source_bytes=$sbytes IDs (id bytes async): $(tr '\n' ';' <"$CAP/trace-ids.txt" 2>/dev/null)"
        cat "$CAP/capture.log" 2>/dev/null
        mv "$CAP" "$OUT_DIR/iteration-$i-failed" 2>/dev/null || true
        test_result_record FAIL "First failing capture $i: $reason, see $OUT_DIR/iteration-$i-failed"
        break
    fi
    if [ "$i" -le "$PLAN_ROWS" ] || [ $((i % HEALTH_EVERY)) -eq 0 ]; then
        log_info "[CAPTURE] $i ok $name mode=$mode size=$size ms=$ms bytes=$bytes source=$src ($detail) IDs (id bytes async): $(tr '\n' ';' <"$CAP/trace-ids.txt" 2>/dev/null)${snap:+, $snap}"
    fi
done
ELAPSED=$(($(get_monotonic_seconds) - START))
rm -rf "$CAP"

# Free the buffers the disabled ETRs retain so memory can be compared.
while IFS= read -r etr; do
    [ -n "$etr" ] && coresight_sink_drain "$etr" /dev "$OUT_DIR"
done <"$OUT_DIR/etr-devices.txt"
if ! coresight_etr_restore_buffers "$ETR_RESTORE"; then
    test_result_record FAIL "Could not restore the ETR buffer settings recorded in $ETR_RESTORE"
fi
coresight_idle_release_all "$IDLE_RESTORE" ||
    test_result_record FAIL "Could not restore the cpuidle states recorded in $IDLE_RESTORE"
END_SNAP=$(system_resource_snapshot)
log_info "Resources at end, buffers released: $END_SNAP"
tsv_group_summary "$OUT_DIR/iterations.tsv" 7 3 4 5 >"$OUT_DIR/bytes-summary.txt"
log_info "[etr-bytes] columns: etr mode size rows bytes min avg max"
log_file_with_label etr-bytes "$OUT_DIR/bytes-summary.txt" 40
tsv_group_summary "$OUT_DIR/iterations.tsv" 9 3 8 >"$OUT_DIR/source-bytes-summary.txt"
log_info "[etr-source-bytes] columns: etr source rows source_bytes min avg max"
log_file_with_label etr-source-bytes "$OUT_DIR/source-bytes-summary.txt" 40
ran=$(awk -F'\t' 'NR > 1 && $2 == "ok"' "$OUT_DIR/iterations.tsv" | wc -l | tr -d ' ')
if [ -z "$FIRST_FAIL" ]; then
    if [ "$ran" -eq 0 ]; then
        test_result_record SKIP "No ETR behind the SMMU could be exercised:${SKIPPED:- no capture ran within the limits}"
    else
        test_result_record PASS "$ran captures in ${ELAPSED}s rotating $PLAN_ROWS ETR/mode/size combinations through the SMMU: every capture held the source trace ID with an alignment synchronization packet and released its sink"
        if growth=$(system_resource_growth "$BASE" "$END_SNAP" "$MAX_FILE_GROWTH" "$MAX_TASK_GROWTH" "$MAX_SLAB_GROWTH_KB" "$MAX_KERNEL_GROWTH_KB"); then
            test_result_record PASS "Resources stable across the run: $(system_resource_summary "$BASE" "$END_SNAP")"
        else
            test_result_record FAIL "Resources grew across the run: $growth"
        fi
        mb=$(system_resource_field "$BASE" mem_available_kb)
        me=$(system_resource_field "$END_SNAP" mem_available_kb)
        if [ "$mb" -ge 0 ] && [ "$me" -ge 0 ]; then
            if [ $((mb - me)) -gt "$MAX_MEM_DROP_KB" ]; then
                test_result_record FAIL "MemAvailable dropped from $mb to $me kB after $ran ETR buffer allocations were released (limit -$MAX_MEM_DROP_KB kB), the ETR DMA buffers may not be freed"
            else
                test_result_record PASS "ETR DMA buffers released: MemAvailable $mb -> $me kB after $ran allocations"
            fi
        fi
    fi
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    while read -r f_etr f_sid f_mask; do
        [ -n "$f_etr" ] || continue
        if smmu_context_fault_lines "$OUT_DIR/kernel-during-test.log" "$f_sid" "$f_mask" >"$OUT_DIR/smmu-faults-$f_etr.log"; then
            test_result_record FAIL "The SMMU reported context faults for $f_etr stream $f_sid during the run: $(head -n 1 "$OUT_DIR/smmu-faults-$f_etr.log")"
        fi
    done <"$OUT_DIR/etr-stream-ids.txt"
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log" ||
        [ -s "$OUT_DIR/kernel-known-issues.log" ]; then
        coresight_tmc_ready_report "$OUT_DIR/kernel-faults.log" "$WINDOWS" "$OUT_DIR" run "$OUT_DIR/kernel-known-issues.log"
    fi
else
    log_warn "Kernel log is unavailable, SMMU and trace driver messages during the run were not checked"
fi

test_result_finish
