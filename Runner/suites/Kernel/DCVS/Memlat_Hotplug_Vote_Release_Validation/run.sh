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

# Checks that a CPU cluster taken offline while it carries a pointer-chase
# load releases the memory-latency votes it held, and that the votes follow
# the load again once the cluster is back online, for --cycles cycles of
# every policy whose CPUs can all be hotplugged (never the boot CPU). Each
# cycle takes a baseline (on the CPU OPP path with every policy capped at
# cpuinfo_min_freq, since an idle CPU keeps its last frequency and vote), runs
# a control load stopped with the cluster online, then loads again, stops and
# offlines the whole cluster at once: every vote the load raised must fall to
# the baseline (devfreq path: every vote that fell in the control). The driver
# paths: qcom-cpufreq-hw votes OPP bandwidth only from target_index and has
# no offline hook that drops it, and the SCMI memlat firmware samples the
# AMU counters of every CPU in a monitor's cpu_mask, online or not.

TESTNAME="Memlat_Hotplug_Vote_Release_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CYCLES=3
LOAD_MS=3000
RELEASE_TIMEOUT_MS=5000
INTERVAL_MS=100
SIZE_MIB=64

usage() {
    printf '%s\n' "Usage: $0 [options]" \
        "  --cycles N               offline/online cycles per policy, 1 to 100, default $CYCLES" \
        "  --load-ms N              load window, 1000 to 60000, default $LOAD_MS" \
        "  --release-timeout-ms N   time allowed for the votes to fall back, 500 to 60000, default $RELEASE_TIMEOUT_MS" \
        "  --interval-ms N          vote sampling interval, 10 to 1000, default $INTERVAL_MS" \
        "  --size-mib N             pointer-chase buffer, default $SIZE_MIB"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --cycles|--load-ms|--release-timeout-ms|--interval-ms|--size-mib)
            if [ "$#" -lt 2 ]; then
                usage >&2
                exit 2
            fi
            case "$1" in
                --cycles) CYCLES=$2 ;;
                --load-ms) LOAD_MS=$2 ;;
                --release-timeout-ms) RELEASE_TIMEOUT_MS=$2 ;;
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

CAP_STATE=""

# cleanup
# Stops the load, brings every CPU this test took offline back online and
# writes back the scaling_max_freq limits of the baseline cap. Returns 1 when
# a CPU stays offline or a limit cannot be written.
# shellcheck disable=SC2317
cleanup() {
    memory_load_workers_stop >/dev/null 2>&1 || true
    cl_rc=0
    cpu_hotplug_cleanup_registered || cl_rc=1
    if [ -n "$CAP_STATE" ]; then
        cpufreq_policies_restore_max "$CAP_STATE" || cl_rc=1
    fi
    return "$cl_rc"
}

# cap_baseline <phase> <consumer>
# Cap every policy at cpuinfo_min_freq, sample the votes for 1500 ms after a
# 1 s settle as <phase>, and release the cap.
# shellcheck disable=SC2317
cap_baseline() {
    cpufreq_policies_cap_min "$CAP_STATE" ||
        test_result_finish FAIL "$TESTNAME FAIL: capping scaling_max_freq at cpuinfo_min_freq for the baseline failed, see $CAP_STATE"
    sleep 1
    memlat_sample_window "$1" "$samples_file" 1500 "$INTERVAL_MS" "$2" || true
    cpufreq_policies_restore_max "$CAP_STATE" ||
        test_result_finish FAIL "$TESTNAME FAIL: restoring scaling_max_freq after the baseline failed, see $CAP_STATE"
}

# load_window <phase> <cpu> <consumer>
# Starts one pointer-chase worker on <cpu> and samples the votes for LOAD_MS.
# Leaves the worker running. Returns 1 when no load tool is available.
# shellcheck disable=SC2317
load_window() {
    memory_load_workers_start chase "$((LOAD_MS / 1000 + 10))" 1 "$SIZE_MIB" "$OUT_DIR" "$2" || return 1
    tool=$MEMORY_LOAD_TOOL
    memlat_sample_window "$1" "$samples_file" "$LOAD_MS" "$INTERVAL_MS" "$3" || true
}

# released_after <phase> <idle-stats> <keys-file> <t0>
# For every key in <keys-file>, print "<key> <ms>" with the time after <t0>
# at which it fell to its idle median, or "<key> none". Returns 1 when a key
# never fell back.
# shellcheck disable=SC2317
released_after() {
    ra_rc=0
    while read -r ra_key; do
        ra_idle=$(printf '%s\n' "$2" | awk -v k="$ra_key" '$1 == k { print $4 }')
        if [ -n "$ra_idle" ] && ra_at=$(keyed_samples_first_crossing "$samples_file" "$1" "$ra_key" le "$ra_idle"); then
            printf '%s %s\n' "$ra_key" "$((ra_at - $4))"
        else
            printf '%s none\n' "$ra_key"
            ra_rc=1
        fi
    done <"$3"
    return "$ra_rc"
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM

log_info "-----------------------------------------------------------------------------------------"
log_info "-------------------Starting $TESTNAME Testcase----------------------------"

is_decimal_in_range "$CYCLES" 1 100 ||
    test_result_finish FAIL "$TESTNAME FAIL: --cycles must be an integer from 1 to 100, got '$CYCLES'"
is_decimal_in_range "$LOAD_MS" 1000 60000 ||
    test_result_finish FAIL "$TESTNAME FAIL: --load-ms must be an integer from 1000 to 60000, got '$LOAD_MS'"
is_decimal_in_range "$RELEASE_TIMEOUT_MS" 500 60000 ||
    test_result_finish FAIL "$TESTNAME FAIL: --release-timeout-ms must be an integer from 500 to 60000, got '$RELEASE_TIMEOUT_MS'"
is_decimal_in_range "$INTERVAL_MS" 10 1000 ||
    test_result_finish FAIL "$TESTNAME FAIL: --interval-ms must be an integer from 10 to 1000, got '$INTERVAL_MS'"
is_decimal_in_range "$SIZE_MIB" 4 4096 ||
    test_result_finish FAIL "$TESTNAME FAIL: --size-mib must be an integer from 4 to 4096, got '$SIZE_MIB'"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr readlink taskset; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities or taskset (util-linux) are missing from the image, the load must be placed on the cluster under test"
fi

OUT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $SCRIPT_DIR/results"
log_info "Evidence: $OUT_DIR"
samples_file="$OUT_DIR/samples.txt"
: >"$samples_file"
CAP_STATE="$OUT_DIR/cpufreq_caps.txt"
cpu_hotplug_reset_registry

memlat_path_discover
case $? in
    0) ;;
    1) test_result_finish FAIL "$TESTNAME FAIL: $MEMLAT_REASON" ;;
    *) test_result_finish SKIP "$TESTNAME SKIP: $MEMLAT_REASON" ;;
esac
memlat_policies >"$OUT_DIR/policies.txt" ||
    test_result_finish SKIP "$TESTNAME SKIP: no CPUFreq policy with an online CPU, the memlat votes follow the CPU frequency"

# Policies whose CPUs can all go offline, without the boot CPU, and at least
# one CPU outside them left online.
: >"$OUT_DIR/hotpluggable.txt"
online_total=$(get_online_cpus | awk 'END { print NR }')
while read -r policy cpu related; do
    count=0
    ok=1
    for c in $(printf '%s\n' "$related" | tr ',' ' '); do
        count=$((count + 1))
        if [ "$c" = 0 ] || [ ! -w "$(cpu_hotplug_control_file "$c")" ] || [ "$(cpu_hotplug_read_state "$c")" != 1 ]; then
            ok=0
        fi
    done
    if [ "$ok" -ne 1 ] || [ "$count" -ge "$online_total" ]; then
        continue
    fi
    consumer="-"
    if [ "$MEMLAT_MODE" = cpu ]; then
        consumer=$(memlat_policy_consumer "$related") || continue
    fi
    printf '%s %s %s %s\n' "$policy" "$cpu" "$related" "$consumer" >>"$OUT_DIR/hotpluggable.txt"
done <"$OUT_DIR/policies.txt"
if [ ! -s "$OUT_DIR/hotpluggable.txt" ]; then
    test_result_finish SKIP "$TESTNAME SKIP: no CPUFreq policy has every CPU hotpluggable without the boot CPU ($(awk '{ printf "%s%s=%s", sep, $1, $3; sep = " " }' "$OUT_DIR/policies.txt")), so no cluster can be taken offline"
fi
log_info "[MEMLAT-HOTPLUG] kernel=$(uname -r 2>/dev/null) machine=$MEMLAT_MACHINE mode=$MEMLAT_MODE devfreq='$MEMLAT_DEVICES' cpu_consumers='$MEMLAT_CPU_CONSUMERS'"
log_info "[MEMLAT-HOTPLUG] clusters cycled: $(awk '{ printf "%s%s(cpus %s)", sep, $1, $3; sep = " " }' "$OUT_DIR/hotpluggable.txt"), cycles=$CYCLES"

log_mark=$(kernel_log_mark 2>/dev/null || true)
tool=""

while read -r policy cpu related consumer; do
    [ "$consumer" != - ] || consumer=""
    keys_file="$OUT_DIR/keys-$policy.txt"
    cycle=1
    while [ "$cycle" -le "$CYCLES" ]; do
        tag="$policy-$cycle"
        # Baseline. CPU OPP votes: every policy capped at cpuinfo_min_freq,
        # since an idle CPU keeps its last frequency and vote. devfreq: idle.
        if [ "$MEMLAT_MODE" = cpu ]; then
            cap_baseline "idle-$tag" "$consumer"
        else
            memlat_sample_window "idle-$tag" "$samples_file" 1500 "$INTERVAL_MS" "$consumer" || true
        fi
        idle_stats=$(keyed_samples_stats "$samples_file" "idle-$tag" || true)

        # Control: load, then stop with the cluster online.
        load_window "control-load-$tag" "$cpu" "$consumer" ||
            test_result_finish SKIP "$TESTNAME SKIP: no pointer-chase load tool is available, provide stress-ng (randlist stressor) or lmbench lat_mem_rd in the image"
        memory_load_workers_stop "$OUT_DIR/control-status-$tag.txt" ||
            test_result_record FAIL "$tag: the control pointer-chase load failed, see $OUT_DIR/memory-load-0.log"
        monotonic_ms_now
        t0=$MONOTONIC_MS
        memlat_sample_window "control-drop-$tag" "$samples_file" "$RELEASE_TIMEOUT_MS" "$INTERVAL_MS" "$consumer" || true
        load_stats=$(keyed_samples_stats "$samples_file" "control-load-$tag" || true)
        # Votes the load raised above the baseline are the ones judged.
        printf '%s\n' "$load_stats" | while read -r key _ _ _ max; do
            memlat_key_is_vote "$key" || continue
            [ -z "$consumer" ] || case "$key" in "$consumer@"*) ;; *) continue ;; esac
            idle=$(printf '%s\n' "$idle_stats" | awk -v k="$key" '$1 == k { print $4 }')
            if [ -n "$idle" ] && [ "$max" -gt "$idle" ]; then
                printf '%s\n' "$key"
            fi
        done >"$keys_file"
        if [ ! -s "$keys_file" ]; then
            test_result_record FAIL "$tag: no memlat vote rose above the baseline with the cluster loaded ($(printf '%s\n' "$load_stats" | awk '{ printf "%s%s max %s", sep, $1, $5; sep = ", " }')), so release cannot be judged"
            cycle=$((cycle + 1))
            continue
        fi
        control=$(released_after "control-drop-$tag" "$idle_stats" "$keys_file" "$t0") || true
        if [ "$MEMLAT_MODE" = cpu ]; then
            # CPUFreq keeps an idle online CPU's frequency, so the online
            # control is reported only; every raised vote is judged offline.
            log_info "$tag control: after the load stopped with the cluster online: $(printf '%s\n' "$control" | tr '\n' ' ')"
            cp "$keys_file" "$keys_file.judged"
        else
            if printf '%s\n' "$control" | grep -q ' none$'; then
                log_warn "$tag control: with the cluster online some votes did not fall back to idle in ${RELEASE_TIMEOUT_MS}ms ($(printf '%s\n' "$control" | tr '\n' ' ')); the offline release is not judged for them"
            fi
            printf '%s\n' "$control" | awk '$2 != "none" { print $1 }' >"$keys_file.judged"
        fi

        # Load again, then stop it and take the whole cluster offline.
        load_window "load-$tag" "$cpu" "$consumer" || true
        memory_load_workers_stop "$OUT_DIR/load-status-$tag.txt" ||
            test_result_record FAIL "$tag: the pointer-chase load failed, see $OUT_DIR/memory-load-0.log"
        monotonic_ms_now
        t0=$MONOTONIC_MS
        offline_ok=1
        for c in $(printf '%s\n' "$related" | tr ',' ' '); do
            if cpu_hotplug_try_offline_with_retry "$c" 3 1 "$OUT_DIR" >/dev/null 2>&1; then
                cpu_hotplug_record_offlined_cpu "$c"
            else
                offline_ok=0
                test_result_record FAIL "$tag: CPU$c could not be taken offline, see $OUT_DIR/hotplug_cpu${c}_*.err"
                break
            fi
        done
        if [ "$offline_ok" -eq 1 ]; then
            memlat_sample_window "offline-$tag" "$samples_file" "$RELEASE_TIMEOUT_MS" "$INTERVAL_MS" "$consumer" || true
            if [ ! -s "$keys_file.judged" ]; then
                test_result_record SKIP "$tag: no vote fell back to idle in the online control within ${RELEASE_TIMEOUT_MS}ms, so the release on offline cannot be judged; raise --release-timeout-ms"
            elif released=$(released_after "offline-$tag" "$idle_stats" "$keys_file.judged" "$t0"); then
                test_result_record PASS "$tag: with cpus $related offline every vote fell back to the baseline: $(printf '%s\n' "$released" | awk '{ printf "%s%s in %sms", sep, $1, $2; sep = ", " }')"
            else
                offline_stats=$(keyed_samples_stats "$samples_file" "offline-$tag" || true)
                stuck=$(printf '%s\n' "$released" | awk '$2 == "none" { print $1 }' | while read -r key; do
                    printf '%s(baseline %s, offline %s) ' "$key" \
                        "$(printf '%s\n' "$idle_stats" | awk -v k="$key" '$1 == k { print $4 }')" \
                        "$(printf '%s\n' "$offline_stats" | awk -v k="$key" '$1 == k { print $3 }')"
                done)
                test_result_record FAIL "$tag: with cpus $related offline these votes stayed above the baseline for ${RELEASE_TIMEOUT_MS}ms: ${stuck}; the offline cluster keeps its vote (qcom-cpufreq-hw votes OPP bandwidth only from target_index and has no offline release, or the memlat firmware still counts the offline CPUs), see $samples_file phase offline-$tag"
            fi
        fi

        # Back online: the votes must follow the load again.
        for c in $(printf '%s\n' "$related" | tr ',' ' '); do
            [ "$(cpu_hotplug_read_state "$c")" = 1 ] && continue
            log_info "$tag: CPU$c online <- 1"
            if ! cpu_hotplug_write_state "$c" 1 "online-$tag" "$OUT_DIR" >/dev/null 2>&1; then
                test_result_finish FAIL "$TESTNAME FAIL: $tag: CPU$c could not be brought back online, see $OUT_DIR/hotplug_cpu${c}_online-$tag.err"
            fi
        done
        sleep 1
        if [ "$MEMLAT_MODE" = cpu ]; then
            cap_baseline "online-$tag" "$consumer"
            resume_base=$(keyed_samples_stats "$samples_file" "online-$tag" || true)
        else
            resume_base=$idle_stats
        fi
        load_window "resume-$tag" "$cpu" "$consumer" || true
        memory_load_workers_stop "$OUT_DIR/resume-status-$tag.txt" ||
            test_result_record FAIL "$tag: the pointer-chase load after online failed, see $OUT_DIR/memory-load-0.log"
        resume_stats=$(keyed_samples_stats "$samples_file" "resume-$tag" || true)
        stuck=""
        while read -r key; do
            base=$(printf '%s\n' "$resume_base" | awk -v k="$key" '$1 == k { print $4 }')
            max=$(printf '%s\n' "$resume_stats" | awk -v k="$key" '$1 == k { print $5 }')
            if [ -z "$base" ] || [ -z "$max" ] || [ "$max" -le "$base" ]; then
                stuck="$stuck $key(baseline ${base:-unsampled}, max ${max:-unsampled})"
            fi
        done <"$keys_file"
        if [ -n "$stuck" ]; then
            test_result_record FAIL "$tag: after cpus $related came back online the load no longer raised:$stuck"
        else
            test_result_record PASS "$tag: after cpus $related came back online the load raised every vote above the baseline again"
        fi
        sleep 1
        cycle=$((cycle + 1))
    done
done <"$OUT_DIR/hotpluggable.txt"
log_info "Load tool: ${tool:-none}"

# Console evidence: the votes per phase and sample.
memlat_log_samples hotplug "$samples_file" "" 300

if [ -n "$log_mark" ] && kernel_log_since "$log_mark" "$OUT_DIR/kernel_log.txt" 2>/dev/null; then
    if memlat_scan_kernel_errors "$OUT_DIR/kernel_log.txt" "$OUT_DIR/kernel_errors.txt"; then
        test_result_record FAIL "memlat, CPUFreq or interconnect errors were logged during the test: $(head -n 2 "$OUT_DIR/kernel_errors.txt" | tr '\n' ' ')"
        memlat_log_kernel_errors "$OUT_DIR/kernel_errors.txt"
    fi
    if cpu_hotplug_scan_kernel_faults "$OUT_DIR/kernel_log.txt" "$OUT_DIR/hotplug_faults.txt"; then
        test_result_record FAIL "CPU hotplug faults were logged during the test: $(head -n 2 "$OUT_DIR/hotplug_faults.txt" | tr '\n' ' ')"
        log_file_with_label_escaped "hotplug faults" "$OUT_DIR/hotplug_faults.txt" 60
    fi
else
    log_warn "The kernel log is not readable, scaling and hotplug errors during the test were not checked"
fi

test_result_finish
