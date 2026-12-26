#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Robustly find and source init_env
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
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

# Only source if not already loaded (idempotent)
if [ -z "$__INIT_ENV_LOADED" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
fi
# Always source functestlib.sh, using $TOOLS exported by init_env
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_memlat.sh"

# Repeats the memory-latency scaling cycle for --iterations or --duration,
# rotating the load over every CPUFreq policy: CPUs capped at
# cpuinfo_min_freq for an idle baseline, the cap lifted with a pointer-chase
# load on the policy's CPU, then the load stopped and the cap restored. Every
# iteration the votes that rose in that policy's first cycle must rise above
# the baseline again and fall back to it, the load must complete, the memlat
# devfreq devices (remote governor) or the cpuN interconnect requests must
# still be registered. The run stops at the first failing iteration. Across
# the run, file handles, tasks, slab and kernel memory must not grow beyond
# the limits and the kernel log must stay free of scaling errors.

TESTNAME="Memlat_Scaling_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=30
DURATION=240
LOAD_MS=3000
DROP_TIMEOUT_MS=5000
INTERVAL_MS=100
SIZE_MIB=64
MAX_FILE_HANDLES=64
MAX_TASKS=16
MAX_SLAB_KB=8192
MAX_KERNEL_KB=16384
CAP_STATE=""

usage() {
    printf '%s\n' "Usage: $0 [options]" \
        "  --iterations N       cycles to run, 0 for no limit, default $ITERATIONS" \
        "  --duration S         seconds to run, 0 for no limit, default $DURATION (the first limit reached stops the run)" \
        "  --load-ms N          load window per cycle, 1000 to 60000, default $LOAD_MS" \
        "  --drop-timeout-ms N  time allowed to fall back to the baseline, 500 to 60000, default $DROP_TIMEOUT_MS" \
        "  --interval-ms N      vote sampling interval, 10 to 1000, default $INTERVAL_MS" \
        "  --size-mib N         pointer-chase buffer, default $SIZE_MIB"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--duration|--load-ms|--drop-timeout-ms|--interval-ms|--size-mib)
            if [ "$#" -lt 2 ]; then
                usage >&2
                exit 2
            fi
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --duration) DURATION=$2 ;;
                --load-ms) LOAD_MS=$2 ;;
                --drop-timeout-ms) DROP_TIMEOUT_MS=$2 ;;
                --interval-ms) INTERVAL_MS=$2 ;;
                --size-mib) SIZE_MIB=$2 ;;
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

# cleanup
# Stops the load worker and restores the CPUFreq limits this run capped.
# Returns 1 when a limit cannot be restored.
# shellcheck disable=SC2317
cleanup() {
    memory_load_workers_stop >/dev/null 2>&1 || true
    [ -n "$CAP_STATE" ] || return 0
    cpufreq_policies_restore_max "$CAP_STATE"
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM

log_info "-----------------------------------------------------------------------------------------"
log_info "-------------------Starting $TESTNAME Testcase----------------------------"

case "$ITERATIONS" in
    0) ;;
    *) is_decimal_in_range "$ITERATIONS" 1 100000 ||
        test_result_finish FAIL "$TESTNAME FAIL: --iterations must be 0 or an integer from 1 to 100000, got '$ITERATIONS'" ;;
esac
case "$DURATION" in
    0) ;;
    *) is_decimal_in_range "$DURATION" 1 864000 ||
        test_result_finish FAIL "$TESTNAME FAIL: --duration must be 0 or an integer from 1 to 864000, got '$DURATION'" ;;
esac
if [ "$ITERATIONS" = 0 ] && [ "$DURATION" = 0 ]; then
    test_result_finish FAIL "$TESTNAME FAIL: --iterations and --duration cannot both be 0, the run would not end"
fi
is_decimal_in_range "$LOAD_MS" 1000 60000 ||
    test_result_finish FAIL "$TESTNAME FAIL: --load-ms must be an integer from 1000 to 60000, got '$LOAD_MS'"
is_decimal_in_range "$DROP_TIMEOUT_MS" 500 60000 ||
    test_result_finish FAIL "$TESTNAME FAIL: --drop-timeout-ms must be an integer from 500 to 60000, got '$DROP_TIMEOUT_MS'"
is_decimal_in_range "$INTERVAL_MS" 10 1000 ||
    test_result_finish FAIL "$TESTNAME FAIL: --interval-ms must be an integer from 10 to 1000, got '$INTERVAL_MS'"
is_decimal_in_range "$SIZE_MIB" 4 4096 ||
    test_result_finish FAIL "$TESTNAME FAIL: --size-mib must be an integer from 4 to 4096, got '$SIZE_MIB'"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr readlink taskset; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities or taskset (util-linux) are missing from the image, the load must be placed on one policy's CPU"
fi

OUT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $SCRIPT_DIR/results"
log_info "Evidence: $OUT_DIR"
samples_file="$OUT_DIR/samples.txt"
cycles_file="$OUT_DIR/cycles.tsv"
: >"$samples_file"
printf 'iteration\tpolicy\tkey\tbaseline_median\tbaseline_max\tload_median\tload_max\tdrop_ms\n' >"$cycles_file"

memlat_path_discover
case $? in
    0) ;;
    1) test_result_finish FAIL "$TESTNAME FAIL: $MEMLAT_REASON" ;;
    *) test_result_finish SKIP "$TESTNAME SKIP: $MEMLAT_REASON" ;;
esac
memlat_policies >"$OUT_DIR/policies.txt" ||
    test_result_finish SKIP "$TESTNAME SKIP: no CPUFreq policy with an online CPU, the memlat votes follow the CPU frequency"
if [ "$MEMLAT_MODE" = cpu ]; then
    # Only policies with their own cpuN request are cycled.
    while read -r policy cpu related; do
        consumer=$(memlat_policy_consumer "$related") || continue
        printf '%s %s %s %s\n' "$policy" "$cpu" "$related" "$consumer"
    done <"$OUT_DIR/policies.txt" >"$OUT_DIR/cycled.txt"
else
    awk '{ print $1, $2, $3, "-" }' "$OUT_DIR/policies.txt" >"$OUT_DIR/cycled.txt"
fi
[ -s "$OUT_DIR/cycled.txt" ] ||
    test_result_finish FAIL "$TESTNAME FAIL: no CPUFreq policy has a cpuN interconnect request ($MEMLAT_CPU_CONSUMERS), so none can be cycled"
cycled_count=$(awk 'END { print NR }' "$OUT_DIR/cycled.txt")
log_info "[MEMLAT-STAB] kernel=$(uname -r 2>/dev/null) machine=$MEMLAT_MACHINE mode=$MEMLAT_MODE devfreq='$MEMLAT_DEVICES' cpu_consumers='$MEMLAT_CPU_CONSUMERS'"
log_info "[MEMLAT-STAB] iterations=$ITERATIONS duration=${DURATION}s load=${LOAD_MS}ms drop_timeout=${DROP_TIMEOUT_MS}ms, cycling $(awk '{ printf "%s%s(cpu%s)", sep, $1, $2; sep = " " }' "$OUT_DIR/cycled.txt")"

CAP_STATE="$OUT_DIR/cpufreq_caps.txt"
cpufreq_policies_cap_min "$CAP_STATE" ||
    test_result_finish SKIP "$TESTNAME SKIP: CPUFreq scaling_max_freq cannot be capped at cpuinfo_min_freq, so no reproducible idle baseline is available"

log_mark=$(kernel_log_mark 2>/dev/null || true)
resources_before=$(system_resource_snapshot)
log_info "Resources before: $resources_before"
monotonic_ms_now
run_end=""
[ "$DURATION" = 0 ] || run_end=$((MONOTONIC_MS + DURATION * 1000))
iteration=0
first_failure=""
tool=""

while :; do
    iteration=$((iteration + 1))
    if [ "$ITERATIONS" != 0 ] && [ "$iteration" -gt "$ITERATIONS" ]; then
        iteration=$((iteration - 1))
        break
    fi
    monotonic_ms_now
    if [ -n "$run_end" ] && [ "$MONOTONIC_MS" -ge "$run_end" ]; then
        iteration=$((iteration - 1))
        break
    fi
    line=$(sed -n "$(((iteration - 1) % cycled_count + 1))p" "$OUT_DIR/cycled.txt")
    # shellcheck disable=SC2086 # Four words.
    set -- $line
    policy=$1
    cpu=$2
    consumer=$4
    [ "$consumer" != - ] || consumer=""

    # Baseline at the lowest CPU OPPs.
    if ! cpufreq_policies_cap_min "$CAP_STATE"; then
        first_failure="iteration $iteration: CPUFreq could not be capped at cpuinfo_min_freq again"
        break
    fi
    sleep 1
    memlat_sample_window "base-$iteration" "$samples_file" 500 "$INTERVAL_MS" "$consumer" || true

    # Load with the cap lifted.
    if ! cpufreq_policies_restore_max "$CAP_STATE"; then
        first_failure="iteration $iteration: the CPUFreq limits could not be restored for the load"
        break
    fi
    if ! memory_load_workers_start chase "$((LOAD_MS / 1000 + 5))" 1 "$SIZE_MIB" "$OUT_DIR" "$cpu"; then
        test_result_finish SKIP "$TESTNAME SKIP: no pointer-chase load tool is available, provide stress-ng (randlist stressor) or lmbench lat_mem_rd in the image"
    fi
    tool=$MEMORY_LOAD_TOOL
    monotonic_ms_now
    t_load=$MONOTONIC_MS
    memlat_sample_window "load-$iteration" "$samples_file" "$LOAD_MS" "$INTERVAL_MS" "$consumer" || true
    if ! memory_load_workers_stop "$OUT_DIR/load-status-$iteration.txt"; then
        cp "$OUT_DIR/memory-load-0.log" "$OUT_DIR/load-failed-$iteration.log" 2>/dev/null || true
        first_failure="iteration $iteration ($policy): the pointer-chase load failed, see $OUT_DIR/load-failed-$iteration.log"
        break
    fi

    # Stop and fall back to the baseline.
    if ! cpufreq_policies_cap_min "$CAP_STATE"; then
        first_failure="iteration $iteration: CPUFreq could not be capped after the load"
        break
    fi
    monotonic_ms_now
    t_stop=$MONOTONIC_MS
    memlat_sample_window "drop-$iteration" "$samples_file" "$DROP_TIMEOUT_MS" "$INTERVAL_MS" "$consumer" || true

    base_stats=$(keyed_samples_stats "$samples_file" "base-$iteration" || true)
    load_stats=$(keyed_samples_stats "$samples_file" "load-$iteration" || true)
    # The rise is judged on the median of the second half of the load window,
    # as in Memlat_Scaling_Response_KPI: one sample a short-lived system
    # request raised during the load is not a sustained memlat response.
    steady_stats=$(keyed_samples_stats "$samples_file" "load-$iteration" "$((t_load + LOAD_MS / 2))" || true)
    if [ -z "$base_stats" ] || [ -z "$load_stats" ] || [ -z "$steady_stats" ]; then
        first_failure="iteration $iteration ($policy): no memlat vote could be read, see $samples_file"
        break
    fi
    # Votes this policy raised in its first cycle are its tracked votes.
    tracked_file="$OUT_DIR/tracked-$policy.txt"
    if [ ! -f "$tracked_file" ]; then
        printf '%s\n' "$steady_stats" | while read -r key _ _ steady _; do
            memlat_key_is_vote "$key" || continue
            [ -z "$consumer" ] || case "$key" in "$consumer@"*) ;; *) continue ;; esac
            bmed=$(printf '%s\n' "$base_stats" | awk -v k="$key" '$1 == k { print $4 }')
            [ -n "$bmed" ] && [ "$steady" -gt "$bmed" ] && printf '%s\n' "$key"
        done >"$tracked_file"
        if [ ! -s "$tracked_file" ]; then
            first_failure="iteration $iteration ($policy): no memlat vote rose above the capped baseline median for the second half of the pointer-chase load ($(printf '%s\n' "$steady_stats" | awk '{ printf "%s%s median %s", sep, $1, $4; sep = ", " }')), check scaling_cur_freq under load"
            break
        fi
        log_info "$policy tracked votes: $(tr '\n' ' ' <"$tracked_file")"
    fi
    while read -r key; do
        # The capped baseline is the median of its window: one sample a
        # short-lived system request raised there is not the settled level,
        # and a max taken from it can sit at the top level so that no rise
        # under load is possible.
        bmed=$(printf '%s\n' "$base_stats" | awk -v k="$key" '$1 == k { print $4 }')
        bmax=$(printf '%s\n' "$base_stats" | awk -v k="$key" '$1 == k { print $5 }')
        lmed=$(printf '%s\n' "$steady_stats" | awk -v k="$key" '$1 == k { print $4 }')
        lmax=$(printf '%s\n' "$load_stats" | awk -v k="$key" '$1 == k { print $5 }')
        if [ -z "$bmed" ] || [ -z "$bmax" ] || [ -z "$lmed" ] || [ -z "$lmax" ]; then
            first_failure="iteration $iteration ($policy): $key is no longer sampled, its devfreq device or interconnect request disappeared"
            break
        fi
        if [ "$bmax" -gt "$bmed" ] && [ "$lmax" -le "$bmax" ]; then
            hits=$(awk -v p="base-$iteration" -v k="$key" -v v="$bmax" '$1 == p && $2 == k && $3 == v' "$samples_file" | wc -l | tr -d ' ')
            total=$(printf '%s\n' "$base_stats" | awk -v k="$key" '$1 == k { print $2 }')
            log_warn "iteration $iteration ($policy): $key reached $bmax in $hits of $total capped baseline samples, as high as under load; judging against the baseline median $bmed"
        fi
        if [ "$lmed" -le "$bmed" ]; then
            first_failure="iteration $iteration ($policy): $key did not rise above its capped baseline median $bmed for the second half of the load (load median $lmed, max $lmax)"
            break
        fi
        if at=$(keyed_samples_first_crossing "$samples_file" "drop-$iteration" "$key" le "$bmed"); then
            drop=$((at - t_stop))
            [ "$drop" -ge 0 ] || drop=0
        else
            drop=none
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$iteration" "$policy" "$key" "$bmed" "$bmax" "$lmed" "$lmax" "$drop" >>"$cycles_file"
        if [ "$drop" = none ]; then
            first_failure="iteration $iteration ($policy): $key stayed above its capped baseline median $bmed for ${DROP_TIMEOUT_MS}ms after the load stopped and the CPUs were capped again"
            break
        fi
    done <"$tracked_file"
    [ -z "$first_failure" ] || break

    if [ "$MEMLAT_MODE" = devfreq ]; then
        for dev in $MEMLAT_DEVICES; do
            if [ "$(read_first_line "$dev/governor")" != remote ]; then
                first_failure="iteration $iteration: ${dev##*/} lost its remote governor ($(read_first_line "$dev/governor"))"
                break
            fi
        done
        [ -z "$first_failure" ] || break
    elif ! interconnect_summary_consumer_rows "$MEMLAT_ICC_DIR/interconnect_summary" "$consumer" >/dev/null 2>&1; then
        first_failure="iteration $iteration ($policy): the $consumer interconnect request is no longer listed in interconnect_summary"
        break
    fi
done

cpufreq_policies_restore_max "$CAP_STATE" ||
    test_result_record FAIL "the original CPUFreq scaling_max_freq limits could not be restored, see $CAP_STATE"
resources_after=$(system_resource_snapshot)
log_info "Resources after: $resources_after"
log_info "Load tool: ${tool:-none}"

if [ -n "$first_failure" ]; then
    test_result_record FAIL "First failing cycle: $first_failure"
else
    drops=$(awk -F '\t' 'NR > 1 && $8 != "none" { print $8 }' "$cycles_file" | values_summary_stats || true)
    test_result_record PASS "$iteration scaling cycles over $cycled_count policy(ies) rose and fell back every time; drop time count/min/median/max ms: ${drops:-none}"
fi
if growth=$(system_resource_growth "$resources_before" "$resources_after" "$MAX_FILE_HANDLES" "$MAX_TASKS" "$MAX_SLAB_KB" "$MAX_KERNEL_KB"); then
    test_result_record PASS "resources stayed within the limits: $(system_resource_summary "$resources_before" "$resources_after")"
else
    test_result_record FAIL "resources grew over $iteration cycles: $(printf '%s\n' "$growth" | tr '\n' ';')"
fi

# Console evidence: one row per cycle and the votes per phase.
log_file_with_label "stab cycles" "$cycles_file" 200
memlat_log_samples stab "$samples_file" "" 0

if [ -n "$log_mark" ] && kernel_log_since "$log_mark" "$OUT_DIR/kernel_log.txt" 2>/dev/null; then
    if memlat_scan_kernel_errors "$OUT_DIR/kernel_log.txt" "$OUT_DIR/kernel_errors.txt"; then
        test_result_record FAIL "memlat, CPUFreq or interconnect errors were logged during the run: $(head -n 2 "$OUT_DIR/kernel_errors.txt" | tr '\n' ' ')"
        memlat_log_kernel_errors "$OUT_DIR/kernel_errors.txt"
    fi
else
    log_warn "The kernel log is not readable, scaling errors during the run were not checked"
fi

test_result_finish
