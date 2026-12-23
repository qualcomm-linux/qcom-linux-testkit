#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate Qualcomm bandwidth monitor (qcom-bwmon) stability: repeat memory
# load on and off cycles for ITERATIONS or DURATION. In every iteration each
# monitor must raise its median interconnect vote under load above its idle
# median and return to its settled idle vote after the load, with OPP-table
# votes only. Across the run the monitor interrupts must keep firing, the
# drivers stay bound and file handles, tasks, unreclaimable slab and kernel
# memory must not grow. Reports the first failing iteration.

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
. "$TOOLS/lib_interconnect.sh"

TESTNAME="BWMON_Load_Cycle_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=0
DURATION=180
LOAD_SECONDS=3
IDLE_SECONDS=3
BASELINE_WINDOWS=3
HEALTH_EVERY=10
# Leak gates, from the first health check, past the warm-up, to the end.
# File handles and tasks are exact counts and unreclaimable slab
# (SUnreclaim) moves little with other kernel users: their growth is
# limited. Total slab holds the reclaimable dentry and inode caches the
# memory load moves, so it is logged only. Kernel-held memory (kernel_kb),
# derived system-wide, moves by tens of MB between two snapshots, so it and
# SUnreclaim are sampled after every iteration and judged on their trend
# (system_resource_trend_growth): it fails only when both the median and
# the trimmed mean of the per-iteration increments, scaled over those
# iterations, exceed MAX_KERNEL_GROWTH_KB or MAX_UNRECLAIM_TREND_KB. A
# single low or high snapshot changes at most two increments, one up and
# one down, and raises neither statistic. MAX_UNRECLAIM_TREND_KB is above
# the +60 to +2336 kB SUnreclaim grew over the rebind cycles, and the
# +1488 kB of one 20 s concurrent window, on healthy boards; it catches
# about 400 kB kept by every one of 10 iterations.
MAX_FILE_GROWTH=256
MAX_TASK_GROWTH=32
MAX_UNRECLAIM_GROWTH_KB=8192
MAX_UNRECLAIM_TREND_KB=4096
MAX_KERNEL_GROWTH_KB=32768

usage() {
    cat <<EOF
Usage: $0 [options]

  --iterations N        Iterations to run, 0 for no limit (default $ITERATIONS)
  --duration S          Seconds to run, 0 for no limit (default $DURATION).
                        The run stops at whichever limit comes first, at
                        least one must be set.
  --load-seconds N      Memory load window of each iteration (default $LOAD_SECONDS)
  --idle-seconds N      Recovery window of each iteration (default $IDLE_SECONDS)
  --health-every N      Check bindings and resources every N iterations (default $HEALTH_EVERY)
EOF
}

# parse_args <arguments...>
# Set the options above from the command line; exits 2 on an invalid option.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --iterations|--duration|--load-seconds|--idle-seconds|--health-every)
                [ "$#" -ge 2 ] || {
                    usage >&2
                    exit 2
                }
                case "$1" in
                    --iterations) ITERATIONS=$2 ;;
                    --duration) DURATION=$2 ;;
                    --load-seconds) LOAD_SECONDS=$2 ;;
                    --idle-seconds) IDLE_SECONDS=$2 ;;
                    *) HEALTH_EVERY=$2 ;;
                esac
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                log_error "Unknown argument: $1"
                usage >&2
                exit 2
                ;;
        esac
    done
}

parse_args "$@"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# cleanup
# Stops the memory load workers this run started.
# shellcheck disable=SC2317
cleanup() {
    memory_load_workers_stop >/dev/null 2>&1 || true
    return 0
}
trap cleanup 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM

for value in "$ITERATIONS" "$DURATION"; do
    case "$value" in
        ''|*[!0-9]*) test_result_finish FAIL "$TESTNAME FAIL: --iterations and --duration must be integers, got '$value'" ;;
    esac
done
[ "$ITERATIONS" -gt 0 ] || [ "$DURATION" -gt 0 ] ||
    test_result_finish FAIL "$TESTNAME FAIL: --iterations or --duration must be set, both are 0"
for value in "$LOAD_SECONDS" "$IDLE_SECONDS" "$HEALTH_EVERY"; do
    case "$value" in
        ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME FAIL: --load-seconds, --idle-seconds and --health-every must be positive integers, got '$value'" ;;
    esac
done

log_info "-------------------- Starting $TESTNAME --------------------"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort find readlink cat od tr; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities (awk grep sed sort find readlink cat od tr) are missing from the image"
fi
OUT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $SCRIPT_DIR/results"
log_info "Evidence: $OUT_DIR"

DEVICES="$OUT_DIR/bwmon_devices.txt"
problems=$(bwmon_bound_devices "$OUT_DIR/bwmon_nodes.txt" "$DEVICES")
case $? in
    2) test_result_finish SKIP "$TESTNAME SKIP: the runtime device tree has no enabled qcom CPU or LLCC bandwidth monitor node (qcom,*-cpu-bwmon, *-llcc-bwmon, msm8998-bwmon, sdm845-bwmon)" ;;
esac
if [ -n "$problems" ]; then
    test_result_record FAIL "$(printf '%s\n' "$problems" | awk 'END { print NR }') BWMON node(s) are not bound to qcom-bwmon: $(printf '%s\n' "$problems" | head -n 1)"
fi
[ -s "$DEVICES" ] || test_result_finish FAIL "$TESTNAME FAIL: no device is bound to qcom-bwmon although the device tree enables BWMON node(s)"
if ! icc_dir=$(interconnect_debugfs_dir); then
    test_result_finish SKIP "$TESTNAME SKIP: /sys/kernel/debug/interconnect/interconnect_summary is not readable, mount debugfs on /sys/kernel/debug (CONFIG_DEBUG_FS, CONFIG_INTERCONNECT) to read the BWMON votes"
fi
SUMMARY="$icc_dir/interconnect_summary"
ERE=$(bwmon_consumer_ere "$DEVICES")
: >"$OUT_DIR/llcc.txt"
while read -r dev _ node; do
    bwmon_opp_peaks "$node" >"$OUT_DIR/opp-$dev.txt" 2>/dev/null || :
    ! bwmon_is_llcc "$node" || printf '%s\n' "$dev" >>"$OUT_DIR/llcc.txt"
done <"$DEVICES"

workers=$(get_online_cpus 2>/dev/null | awk 'END { print NR }')
[ "${workers:-0}" -gt 0 ] || workers=1
size_mib=$(memory_load_size_mib "$workers" 64) || size_mib=16
ITER_LOG="$OUT_DIR/iterations.tsv"
printf 'iteration\tdevice\tidle_median_kBps\tidle_max_kBps\tload_median_kBps\trecover_min_kBps\tsettled_idle_kBps\tresult\n' >"$ITER_LOG"
# One "<device> <median>" line per idle window sampled before the first load;
# their lower median is the settled idle vote every recovery must reach.
IDLE_MEDIANS="$OUT_DIR/idle-medians.txt"
: >"$IDLE_MEDIANS"
LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
IRQ_START=$(bwmon_irq_total "$DEVICES")
BASE=""
BASE_ITER=0
# "<iteration> <snapshot>" after every iteration, for the trend.
RESOURCES="$OUT_DIR/resources.log"
: >"$RESOURCES"
start=$(get_monotonic_seconds)
log_info "Configuration: iterations=$ITERATIONS duration=${DURATION}s load=${LOAD_SECONDS}s idle=${IDLE_SECONDS}s, $BASELINE_WINDOWS idle windows before the first load, load $(memory_load_plan "$workers" "$size_mib")"
bwmon_irq_lines "$DEVICES" | while read -r line; do log_info "[BWMON-IRQ] start $line"; done
log_info "Per iteration: <device> idle median/max, load median, recovery min and settled idle kBps <result>, and the bw_mem load"

# The settled idle vote comes from BASELINE_WINDOWS densely traced idle
# windows before the first load and stays fixed, so no recovery window can raise it. The last of
# them is the idle window of the first iteration; the idle window of every
# later iteration is the previous recovery window.
: >"$OUT_DIR/baseline.txt"
bwmon_idle_baseline "$SUMMARY" "$ERE" "$BASELINE_WINDOWS" "$IDLE_SECONDS" "$OUT_DIR/baseline.txt" "$IDLE_MEDIANS" recover dense ||
    test_result_finish FAIL "$TESTNAME FAIL: interconnect_summary could not be sampled, see $OUT_DIR"
bwmon_idle_baseline_log "$IDLE_MEDIANS" "$DEVICES"
TRACE="$OUT_DIR/votes-0.txt"
awk '$1 == "recover"' "$OUT_DIR/baseline.txt" >"$TRACE"

iter=0
failure=""
while :; do
    [ "$ITERATIONS" -eq 0 ] || [ "$iter" -lt "$ITERATIONS" ] || break
    [ "$DURATION" -eq 0 ] || [ $(($(get_monotonic_seconds) - start)) -lt "$DURATION" ] || break
    iter=$((iter + 1))
    PREV="$TRACE"
    TRACE="$OUT_DIR/votes-$iter.txt"
    : >"$TRACE"
    if ! memory_load_workers_start bandwidth "$((LOAD_SECONDS + 3))" "$workers" "$size_mib" "$OUT_DIR"; then
        test_result_finish SKIP "$TESTNAME SKIP: no memory load tool is available, provide lmbench bw_mem or dd in the image"
    fi
    [ "$iter" -gt 1 ] || log_info "Memory load tool: $MEMORY_LOAD_TOOL"
    interconnect_vote_sample_window load "$SUMMARY" "$ERE" "$LOAD_SECONDS" "$TRACE" || failure="interconnect_summary could not be sampled under load"
    memory_load_workers_stop || failure="${failure:+$failure; }$MEMORY_LOAD_FAILED memory load worker(s) failed, see $OUT_DIR/memory-load-*.log"
    # Sampled densely like the baseline: a vote that toggles between its two
    # lowest OPPs every few tens of ms dips below the upper one between
    # 500 ms snapshots.
    t0=$(get_clock_ns) || t0=0
    interconnect_vote_trace recover "$SUMMARY" "$ERE" "$t0" "$((IDLE_SECONDS * 1000))" "$TRACE" ||
        failure="${failure:+$failure; }interconnect_summary could not be sampled after the load"

    # The idle window of this iteration is the previous recovery window, or
    # the last baseline window.
    awk '$1 == "recover" { $1 = "idle"; print }' "$PREV" >>"$TRACE"
    while read -r dev top _; do
        ref=$(bwmon_idle_reference "$IDLE_MEDIANS" "$dev" majority) || ref=-
        llcc=-
        ! grep -qx "$dev" "$OUT_DIR/llcc.txt" || llcc=any
        judged=$(bwmon_vote_judge "$TRACE" "$dev" idle load recover "$ref" "$top" "$llcc")
        # shellcheck disable=SC2086 # Eleven words.
        set -- $judged
        result=$1
        case "$result" in
            unsampled)
                failure="${failure:+$failure; }$dev votes were not sampled in every window"
                ;;
            no-rise)
                failure="${failure:+$failure; }$dev did not raise its median vote under load above the higher of its idle median and its settled idle vote (idle median/max $3/$4, settled ${11}, load median $6 kBps, top $top kBps)"
                ;;
            no-fall)
                failure="${failure:+$failure; }$dev did not return to its settled idle vote ${11} kBps after the load: recovery min/median $8/$9 kBps from a loaded median of $6 kBps, $(bwmon_hold_detail "$TRACE" recover "$dev")"
                ;;
            ambient)
                log_info "Iteration $iter: $dev, an LLCC monitor, fell from its loaded median $6 to a recovery median $9 kBps, above the settled idle vote ${11} kBps: the ambient traffic of the other DDR masters"
                ;;
        esac
        if [ -s "$OUT_DIR/opp-$dev.txt" ]; then
            off=$(awk -v d="$dev" 'FNR == NR { ok[$1] = 1; next } $2 == d && !($3 in ok) { print $3; exit }' "$OUT_DIR/opp-$dev.txt" "$TRACE")
            if [ -n "$off" ]; then
                result=off_table
                failure="${failure:+$failure; }$dev voted $off kBps, not an OPP of its table"
            fi
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$iter" "$dev" "${3:--}" "${4:--}" "${6:--}" "${8:--}" "${11:--}" "$result" >>"$ITER_LOG"
    done <"$DEVICES"
    load_rate=$(memory_load_throughput 2>/dev/null) || load_rate="no bw_mem rate"
    log_info "Iteration $iter: $(awk -F '\t' -v i="$iter" '$1 == i { printf "%s %s/%s/%s/%s/%s %s; ", $2, $3, $4, $5, $6, $7, $8 }' "$ITER_LOG")load $load_rate"
    if [ -n "$failure" ]; then
        interconnect_trace_log "$TRACE" idle "iteration $iter idle before the load" || true
        interconnect_trace_log "$TRACE" load "iteration $iter load" || true
        interconnect_trace_log "$TRACE" recover "iteration $iter recovery" || true
        log_info "Iteration $iter workers: $(memory_load_worker_rates 2>/dev/null || printf 'unknown'), ${MEMORY_LOAD_LEFTOVER:-0} forked process(es) needed KILL"
    fi
    rm -f "$PREV"
    snap=$(system_resource_snapshot)
    printf '%s %s\n' "$iter" "$snap" >>"$RESOURCES"

    if [ -z "$failure" ] && [ $((iter % HEALTH_EVERY)) -eq 0 ]; then
        missing=$(bwmon_drivers_bound "$DEVICES" | tr '\n' ' ')
        [ -z "$missing" ] || failure="BWMON device(s) lost their qcom-bwmon binding: $missing"
        if [ -z "$BASE" ]; then
            BASE=$snap
            BASE_ITER=$iter
        fi
        printf '%s\t%s\n' "$iter" "$snap" >>"$OUT_DIR/health.tsv"
    fi
    if [ -n "$failure" ]; then
        test_result_record FAIL "First failing iteration $iter: $failure (load $load_rate), see $ITER_LOG"
        break
    fi
done

[ "$iter" -gt 0 ] || test_result_finish FAIL "$TESTNAME FAIL: no iteration ran"
IRQ_END=$(bwmon_irq_total "$DEVICES")
bwmon_irq_lines "$DEVICES" | while read -r line; do log_info "[BWMON-IRQ] end $line"; done
top_only=$(awk -F '\t' 'NR > 1 && $8 == "top" { t[$2]++ } NR > 1 { n[$2]++ } END { for (d in n) if (t[d] == n[d]) printf "%s ", d }' "$ITER_LOG")
[ -z "$top_only" ] || test_result_record SKIP "Monitor(s) at their top OPP in every iteration, their rise and fall could not be checked: $top_only"
if [ -z "$failure" ]; then
    test_result_record PASS "Every monitor raised its median vote under load and returned to its settled idle vote with OPP-table votes only in all $iter iterations"
fi
if [ "$IRQ_END" -gt "$IRQ_START" ]; then
    test_result_record PASS "BWMON interrupts kept firing: $IRQ_START -> $IRQ_END over $iter iterations"
else
    test_result_record FAIL "BWMON interrupts did not grow over $iter iterations ($IRQ_START -> $IRQ_END), the monitors stopped interrupting"
fi
# Resource health from the first health check, past the warm-up, to the end.
END_SNAP=$(system_resource_snapshot)
if [ -n "$BASE" ]; then
    WINDOW="$OUT_DIR/resources-window.log"
    system_resource_series_from "$RESOURCES" "$BASE_ITER" "$WINDOW" >/dev/null || : >"$WINDOW"
    log_info "Resources from iteration $BASE_ITER: $(system_resource_summary "$BASE" "$END_SNAP"), sunreclaim_kb $(system_resource_field "$BASE" sunreclaim_kb) -> $(system_resource_field "$END_SNAP" sunreclaim_kb); per iteration, iteration:kB, kernel_kb $(system_resource_series_field "$WINDOW" kernel_kb), sunreclaim_kb $(system_resource_series_field "$WINDOW" sunreclaim_kb)"
    if growth=$(system_resource_growth "$BASE" "$END_SNAP" "$MAX_FILE_GROWTH" "$MAX_TASK_GROWTH" - - "$MAX_UNRECLAIM_GROWTH_KB"); then
        test_result_record PASS "File handles, tasks and unreclaimable slab stable from iteration $BASE_ITER to the end: file_handles $(system_resource_field "$BASE" file_handles) -> $(system_resource_field "$END_SNAP" file_handles), tasks $(system_resource_field "$BASE" tasks) -> $(system_resource_field "$END_SNAP" tasks), sunreclaim_kb $(system_resource_field "$BASE" sunreclaim_kb) -> $(system_resource_field "$END_SNAP" sunreclaim_kb), within +$MAX_FILE_GROWTH, +$MAX_TASK_GROWTH and +$MAX_UNRECLAIM_GROWTH_KB kB"
    else
        test_result_record FAIL "Resources grew from iteration $BASE_ITER to the end: $(printf '%s\n' "$growth" | tr '\n' ';' | sed 's/;$//'), see $RESOURCES"
    fi
    for counter in kernel_kb sunreclaim_kb; do
        limit=$MAX_KERNEL_GROWTH_KB
        label="Kernel-held memory"
        if [ "$counter" = sunreclaim_kb ]; then
            limit=$MAX_UNRECLAIM_TREND_KB
            label="Unreclaimable slab"
        fi
        trend=$(system_resource_trend_growth "$counter" "$WINDOW" "$limit" iteration)
        case $? in
            0) test_result_record PASS "$label has no steady growth from iteration $BASE_ITER to $iter: $counter $trend, not both above +$limit kB" ;;
            1) test_result_record FAIL "$label grew steadily from iteration $BASE_ITER to $iter: $counter $trend, both above +$limit kB, iteration:kB $(system_resource_series_field "$WINDOW" "$counter"): a load cycle may leak, see $RESOURCES" ;;
            *) log_info "$label growth from iteration $BASE_ITER to $iter was not judged: fewer than 2 increments with a readable $counter in $WINDOW" ;;
        esac
    done
else
    log_info "Fewer than $HEALTH_EVERY iterations ran, resource growth was not judged"
fi
missing=$(bwmon_drivers_bound "$DEVICES" | tr '\n' ' ')
[ -z "$missing" ] || test_result_record FAIL "BWMON device(s) are not bound to qcom-bwmon at the end: $missing"

interconnect_kernel_log_check "$LOG_MARK" "$OUT_DIR"
case $? in
    0) test_result_record PASS "Kernel log has no interconnect or qcom-bwmon errors during the run" ;;
    1) test_result_record FAIL "Kernel logged interconnect or qcom-bwmon errors during the run: $(head -n 2 "$OUT_DIR/kernel-faults.log" | tr '\n' ' '), see $OUT_DIR/kernel-faults.log" ;;
    *) log_warn "The kernel log is not readable, errors during the run were not checked" ;;
esac

test_result_finish
