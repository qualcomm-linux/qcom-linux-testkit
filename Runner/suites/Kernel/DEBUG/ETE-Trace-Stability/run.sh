#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate Armv9 ETE trace stability: repeat enable, capture and disable of
# one ETE source into its sysfs sink for ITERATIONS or DURATION. Every capture
# must hold the source's trace ID with an alignment synchronization packet,
# the source, sink and the CPU's idle states must be released after each
# capture, and system resources must stay stable.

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

TESTNAME="ETE-Trace-Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"

ITERATIONS=0
DURATION=120
SOURCE=""
BUFFER_SIZE=0x10000
HEALTH_EVERY=10
MAX_FILE_GROWTH=256
MAX_SLAB_GROWTH_KB=16384
MAX_KERNEL_GROWTH_KB=65536
MAX_TASK_GROWTH=32

usage() {
    cat <<EOF
Usage: $0 [options]

  --iterations N        Captures to run, 0 for no limit (default $ITERATIONS)
  --duration S          Seconds to run, 0 for no limit (default $DURATION).
                        The run stops at whichever limit comes first.
  --source eteN         ETE source to trace. By default the first ETE on a
                        schedulable CPU with a readable sink.
  --buffer-size BYTES   ETR buffer size used while the sink is an ETR,
                        restored afterwards (default $BUFFER_SIZE)
  --health-every N      Check system resources every N captures (default $HEALTH_EVERY)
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
        --iterations|--duration|--source|--buffer-size|--health-every|--max-file-growth|--max-slab-growth-kb|--max-kernel-growth-kb|--max-task-growth)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --duration) DURATION=$2 ;;
                --source) SOURCE=$2 ;;
                --buffer-size) BUFFER_SIZE=$2 ;;
                --health-every) HEALTH_EVERY=$2 ;;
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
            "max-file-growth:$MAX_FILE_GROWTH:0" "max-slab-growth-kb:$MAX_SLAB_GROWTH_KB:0" "max-kernel-growth-kb:$MAX_KERNEL_GROWTH_KB:0" \
            "max-task-growth:$MAX_TASK_GROWTH:0"; do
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
case "$SOURCE" in
    ''|ete[0-9]|ete[0-9][0-9]|ete[0-9][0-9][0-9]) ;;
    *) test_result_finish FAIL "--source must name an ETE device such as ete0, got '$SOURCE'" ;;
esac
case "$BUFFER_SIZE" in
    0x*|0X*)
        case "${BUFFER_SIZE#0[xX]}" in
            ''|*[!0-9a-fA-F]*) test_result_finish FAIL "--buffer-size must be a decimal or 0x hex byte count, got '$BUFFER_SIZE'" ;;
        esac
        ;;
    ''|*[!0-9]*) test_result_finish FAIL "--buffer-size must be a decimal or 0x hex byte count, got '$BUFFER_SIZE'" ;;
esac
PAGE_SIZE=$(getconf PAGESIZE 2>/dev/null || printf '4096\n')
if [ $((BUFFER_SIZE)) -le 0 ] || [ $((BUFFER_SIZE % PAGE_SIZE)) -ne 0 ]; then
    test_result_finish FAIL "--buffer-size $BUFFER_SIZE must be a positive multiple of the $PAGE_SIZE-byte page size"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat readlink taskset wc sort; then
    test_result_finish SKIP "Image-provided utilities for ETE validation are unavailable (awk od cat readlink taskset wc sort)"
fi
if [ ! -d "$CS_ROOT" ]; then
    reason=$(coresight_bus_absent_reason)
    case $? in
        1) test_result_finish FAIL "$reason" ;;
        *) test_result_finish SKIP "$reason" ;;
    esac
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "Enabling CoreSight sources needs root"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
ETR_RESTORE="$OUT_DIR/etr-restore.txt"
: >"$ETR_RESTORE" || test_result_finish FAIL "Cannot write $ETR_RESTORE"

# cleanup
# Restore the ETR buffer size this test changed.
cleanup() {
    if ! coresight_etr_restore_buffers "$ETR_RESTORE"; then
        log_fail "Could not restore the ETR buffer settings recorded in $ETR_RESTORE"
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "ETE stability validation interrupted, inspect $OUT_DIR"' HUP INT TERM

coresight_cpu_sources "$CS_ROOT" 'ete*' >"$OUT_DIR/ete-sources.txt"
if [ ! -s "$OUT_DIR/ete-sources.txt" ]; then
    # No ETE is registered: prove from TRCDEVARCH that the CPU trace units
    # are ETMv4, and fail when one reports ETE under another name.
    coresight_cpu_sources "$CS_ROOT" >"$OUT_DIR/cpu-sources.txt"
    [ -s "$OUT_DIR/cpu-sources.txt" ] ||
        test_result_finish FAIL "The CoreSight bus has no CPU trace source on a schedulable CPU (no ete or etm device with a cpu attribute), see $CS_ROOT"
    : >"$OUT_DIR/cpu-arch.txt"
    while read -r name cpu; do
        arch=$(coresight_source_arch "$CS_ROOT/$name") || arch="unreadable -"
        printf '%s %s %s\n' "$name" "$cpu" "$arch" >>"$OUT_DIR/cpu-arch.txt"
    done <"$OUT_DIR/cpu-sources.txt"
    if awk '$3 == "ete" { found = 1 } END { exit !found }' "$OUT_DIR/cpu-arch.txt"; then
        test_result_finish FAIL "No ete device is registered, but $(awk '$3 == "ete" { printf "%s ", $1 }' "$OUT_DIR/cpu-arch.txt")report the ETE architecture in TRCDEVARCH, see $OUT_DIR/cpu-arch.txt"
    fi
    if awk '$3 != "etmv4" { found = 1 } END { exit !found }' "$OUT_DIR/cpu-arch.txt"; then
        test_result_finish FAIL "No ete device is registered and the CPU trace architecture cannot be confirmed as ETMv4: $(awk '$3 != "etmv4" { printf "%s=%s %s; ", $1, $3, $4 }' "$OUT_DIR/cpu-arch.txt")see $OUT_DIR/cpu-arch.txt"
    fi
    test_result_finish SKIP "This SoC has no ETE: all $(wc -l <"$OUT_DIR/cpu-arch.txt" | tr -d ' ') CPU trace sources are ETMv4 by TRCDEVARCH ($(awk 'NR == 1 { printf "%s %s", $1, $4 }' "$OUT_DIR/cpu-arch.txt"), ...), ETE stability does not apply, ETMv4 capture is covered by etm_trace, CoreSight-Multi-Source-Trace-Concurrency and CoreSight-Trace-Throughput-KPI"
fi
if [ -n "$SOURCE" ]; then
    grep -q "^$SOURCE " "$OUT_DIR/ete-sources.txt" ||
        test_result_finish FAIL "--source $SOURCE is not an ETE source on a schedulable CPU (available: $(awk '{ printf "%s ", $1 }' "$OUT_DIR/ete-sources.txt"))"
    candidates=$SOURCE
else
    candidates=$(awk '{ printf "%s ", $1 }' "$OUT_DIR/ete-sources.txt")
fi
pair=$(coresight_find_pair "$CS_ROOT" /dev "$candidates" 2>"$OUT_DIR/route.err") ||
    test_result_finish SKIP "No idle ETE source reaches a sysfs-readable sink: $(cat "$OUT_DIR/route.err")"
SRC=${pair%%|*}
tail=${pair#*|}
SINK=${tail%%|*}
CPU=${tail##*|}
SRC_NAME=${SRC##*/}
SINK_NAME=${SINK##*/}
if [ -e "$SINK/buf_modes_available" ]; then
    coresight_etr_set_buffer "$SINK" "$BUFFER_SIZE" "$ETR_RESTORE" ||
        test_result_finish FAIL "$SINK_NAME rejected buffer_size=$BUFFER_SIZE"
fi
cat "/sys/devices/system/cpu/cpu$CPU/cpuidle/"state*/disable >"$OUT_DIR/cpuidle-before.txt" 2>/dev/null || : >"$OUT_DIR/cpuidle-before.txt"
log_info "Tracing $SRC_NAME (CPU $CPU) into $SINK_NAME, buffer $(cat "$SINK/buffer_size" 2>/dev/null || printf 'fixed'), limits: iterations=$ITERATIONS duration=${DURATION}s"

LOG_MARK=$(kernel_log_mark || printf '0\n')
BASE=$(system_resource_snapshot)
log_info "Resources at start: $BASE"
printf 'iteration\tresult\tcapture_ms\tbytes\ttrace_id\tsource_bytes\tfile_handles\tsunreclaim_kb\ttasks\n' >"$OUT_DIR/iterations.tsv"
CAP="$OUT_DIR/capture"
START=$(get_monotonic_seconds)
FIRST_FAIL=""
IDS=""
i=0
while :; do
    if [ "$ITERATIONS" -gt 0 ] && [ "$i" -ge "$ITERATIONS" ]; then
        break
    fi
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - START)) -ge "$DURATION" ]; then
        break
    fi
    i=$((i + 1))
    rm -rf "$CAP"
    mkdir -p "$CAP" || test_result_finish FAIL "Cannot create $CAP"
    t0=$(get_clock_ns || printf '0\n')
    coresight_capture "$CS_ROOT" /dev "$CAP" "$SRC_NAME" "$SINK" >"$CAP/capture.log" 2>&1
    rc=$?
    t1=$(get_clock_ns || printf '0\n')
    reason=""
    bytes=-
    id=-
    sbytes=-
    case "$rc" in
        0)
            bytes=$(wc -c <"$CAP/trace.bin" | tr -d ' ')
            id=$(cat "$CAP/traceid.txt" 2>/dev/null || printf '%s' -)
            if detail=$(coresight_source_stream_check "$CAP"); then
                sbytes=${detail%% *}
            else
                reason="the capture holds no usable trace from $SRC_NAME: $detail"
            fi
            ;;
        4) reason="the route became busy: $(tail -n 1 "$CAP/capture.log")" ;;
        *) reason="the capture failed: $(tail -n 1 "$CAP/capture.log")" ;;
    esac
    if [ -z "$reason" ]; then
        if [ "$(cat "$SRC/enable_source" 2>/dev/null)" != 0 ] || [ "$(cat "$SINK/enable_sink" 2>/dev/null)" != 0 ]; then
            reason="$SRC_NAME or $SINK_NAME is still enabled after the capture"
        elif [ -s "$OUT_DIR/cpuidle-before.txt" ] &&
             ! cat "/sys/devices/system/cpu/cpu$CPU/cpuidle/"state*/disable 2>/dev/null | cmp -s - "$OUT_DIR/cpuidle-before.txt"; then
            reason="the idle states of CPU $CPU were not restored after the capture"
        fi
    fi
    case " $IDS " in
        *" $id "*) ;;
        *) IDS="$IDS $id" ;;
    esac
    snap=""
    if [ -z "$reason" ] && [ $((i % HEALTH_EVERY)) -eq 0 ]; then
        snap=$(system_resource_snapshot)
        [ -d "$SRC" ] && [ -c "/dev/$SINK_NAME" ] || reason="$SRC_NAME or /dev/$SINK_NAME disappeared"
        if [ -z "$reason" ] && ! growth=$(system_resource_growth "$BASE" "$snap" "$MAX_FILE_GROWTH" "$MAX_TASK_GROWTH" "$MAX_SLAB_GROWTH_KB" "$MAX_KERNEL_GROWTH_KB"); then
            reason="resources grew: $growth"
        fi
    fi
    ms=$(awk -v a="$t0" -v b="$t1" 'BEGIN { if (a > 0 && b >= a) printf "%.1f", (b - a) / 1e6; else print "-" }')
    state=ok
    [ -z "$reason" ] || state=FAIL
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "$state" "$ms" "$bytes" "$id" "$sbytes" \
        "$(system_resource_field "$snap" file_handles)" "$(system_resource_field "$snap" sunreclaim_kb)" \
        "$(system_resource_field "$snap" tasks)" >>"$OUT_DIR/iterations.tsv"
    if [ -n "$reason" ]; then
        FIRST_FAIL=$i
        log_info "[CAPTURE] $i FAIL ms=$ms bytes=$bytes trace_id=$id source_bytes=$sbytes IDs (id bytes async): $(tr '\n' ';' <"$CAP/trace-ids.txt" 2>/dev/null)"
        cat "$CAP/capture.log"
        mv "$CAP" "$OUT_DIR/iteration-$i-failed" 2>/dev/null || true
        test_result_record FAIL "First failing capture $i of $SRC_NAME into $SINK_NAME: $reason, see $OUT_DIR/iteration-$i-failed"
        break
    fi
    if [ "$i" -le 10 ] || [ $((i % HEALTH_EVERY)) -eq 0 ]; then
        log_info "[CAPTURE] $i ok ms=$ms bytes=$bytes trace_id=$id ($detail) IDs (id bytes async): $(tr '\n' ';' <"$CAP/trace-ids.txt" 2>/dev/null)${snap:+, $snap}"
    fi
done
ELAPSED=$(($(get_monotonic_seconds) - START))
END_SNAP=$(system_resource_snapshot)
log_info "Resources at end: $END_SNAP"
log_info "Trace IDs seen for $SRC_NAME:$IDS"
tsv_group_summary "$OUT_DIR/iterations.tsv" 4 5 >"$OUT_DIR/bytes-summary.txt"
log_info "[bytes-per-id] columns: trace_id rows bytes min avg max, into $SINK_NAME"
log_file_with_label bytes-per-id "$OUT_DIR/bytes-summary.txt" 20
tsv_group_summary "$OUT_DIR/iterations.tsv" 3 2 >"$OUT_DIR/ms-summary.txt"
log_file_with_label capture-ms "$OUT_DIR/ms-summary.txt" 5
if [ -z "$FIRST_FAIL" ]; then
    if [ "$i" -eq 0 ]; then
        test_result_record FAIL "No capture ran within the limits"
    else
        test_result_record PASS "$i enable/capture/disable cycles of $SRC_NAME into $SINK_NAME in ${ELAPSED}s: every capture held its trace ID with an alignment synchronization packet and released the source, sink and CPU $CPU idle states"
        if growth=$(system_resource_growth "$BASE" "$END_SNAP" "$MAX_FILE_GROWTH" "$MAX_TASK_GROWTH" "$MAX_SLAB_GROWTH_KB" "$MAX_KERNEL_GROWTH_KB"); then
            test_result_record PASS "Resources stable across the run: $(system_resource_summary "$BASE" "$END_SNAP")"
        else
            test_result_record FAIL "Resources grew across the run: $growth"
        fi
    fi
fi
rm -rf "$CAP"

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        test_result_record FAIL "Kernel logged CoreSight errors during the run, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
        log_file_with_label "kernel-fault" "$OUT_DIR/kernel-faults.log" 40
    fi
else
    log_warn "Kernel log is unavailable, trace driver messages during the run were not checked"
fi

test_result_finish
