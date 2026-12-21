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

# Runs a pointer-chase load on one CPU of every CPUFreq policy at the same
# time and checks that the shared memory-latency scaling path serves all of
# them: no cluster's vote falls below the level it reached with its cluster
# loaded alone, the votes stay raised together for the whole window, an
# added bandwidth load on the other CPUs of each policy never lowers them,
# and on CPU OPP bandwidth SoCs every interconnect node keeps an aggregated
# peak at least as high as every CPU request on it (icc_std_aggregate takes
# the maximum). Every load worker must finish its runs; stress-ng randlist
# verifies the list data it walks.

TESTNAME="Memlat_Cluster_Load_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
LOAD_MS=5000
INTERVAL_MS=100
SIZE_MIB=64
SETTLE_MS=1000

usage() {
    printf '%s\n' "Usage: $0 [options]" \
        "  --load-ms N      sampling window of each load phase, 2000 to 600000, default $LOAD_MS" \
        "  --interval-ms N  vote sampling interval, 10 to 1000, default $INTERVAL_MS" \
        "  --size-mib N     buffer per load worker, default $SIZE_MIB"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --load-ms|--interval-ms|--size-mib)
            if [ "$#" -lt 2 ]; then
                usage >&2
                exit 2
            fi
            case "$1" in
                --load-ms) LOAD_MS=$2 ;;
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

CHASE_PIDS=""
BANDWIDTH_PIDS=""

# stop_set <pids> <dir> <status-file>
# Stops one set of memory load workers started into <dir>.
# shellcheck disable=SC2317
stop_set() {
    [ -n "$1" ] || return 0
    MEMORY_LOAD_PIDS=$1
    # shellcheck disable=SC2034 # Read by memory_load_workers_stop.
    MEMORY_LOAD_DIR=$2
    memory_load_workers_stop "$3"
}

CAP_STATE=""

# cleanup
# Stops every load worker this test started and writes back the
# scaling_max_freq limits of the idle baseline cap.
# shellcheck disable=SC2317
cleanup() {
    stop_set "$BANDWIDTH_PIDS" "${OUT_DIR:-.}/bandwidth" "${OUT_DIR:-.}/bandwidth-status-cleanup.txt" >/dev/null 2>&1 || true
    stop_set "$CHASE_PIDS" "${OUT_DIR:-.}/concurrent" "${OUT_DIR:-.}/concurrent-status-cleanup.txt" >/dev/null 2>&1 || true
    BANDWIDTH_PIDS=""
    CHASE_PIDS=""
    memory_load_workers_stop >/dev/null 2>&1 || true
    [ -n "$CAP_STATE" ] || return 0
    cpufreq_policies_restore_max "$CAP_STATE"
}

# policy_limits <phase>
# Records "<phase> <policy> <scaling_max_freq> <scaling_cur_freq>" for every
# policy, so a thermal or LMh cap during a phase can be told apart.
# shellcheck disable=SC2317
policy_limits() {
    while read -r pl_policy _; do
        pl_dir=/sys/devices/system/cpu/cpufreq/$pl_policy
        printf '%s %s %s %s\n' "$1" "$pl_policy" "$(read_first_line "$pl_dir/scaling_max_freq")" \
            "$(read_first_line "$pl_dir/scaling_cur_freq")" >>"$OUT_DIR/limits.txt"
    done <"$OUT_DIR/policies.txt"
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM

log_info "-----------------------------------------------------------------------------------------"
log_info "-------------------Starting $TESTNAME Testcase----------------------------"

is_decimal_in_range "$LOAD_MS" 2000 600000 ||
    test_result_finish FAIL "$TESTNAME FAIL: --load-ms must be an integer from 2000 to 600000, got '$LOAD_MS'"
is_decimal_in_range "$INTERVAL_MS" 10 1000 ||
    test_result_finish FAIL "$TESTNAME FAIL: --interval-ms must be an integer from 10 to 1000, got '$INTERVAL_MS'"
is_decimal_in_range "$SIZE_MIB" 4 4096 ||
    test_result_finish FAIL "$TESTNAME FAIL: --size-mib must be an integer from 4 to 4096, got '$SIZE_MIB'"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr readlink taskset; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities or taskset (util-linux) are missing from the image, the loads must be placed on one CPU of each policy"
fi

OUT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $SCRIPT_DIR/results"
log_info "Evidence: $OUT_DIR"
samples_file="$OUT_DIR/samples.txt"
: >"$samples_file"
: >"$OUT_DIR/limits.txt"

memlat_path_discover
case $? in
    0) ;;
    1) test_result_finish FAIL "$TESTNAME FAIL: $MEMLAT_REASON" ;;
    *) test_result_finish SKIP "$TESTNAME SKIP: $MEMLAT_REASON" ;;
esac
memlat_policies >"$OUT_DIR/policies.txt" ||
    test_result_finish SKIP "$TESTNAME SKIP: no CPUFreq policy with an online CPU, the memlat votes follow the CPU frequency"
policy_count=$(awk 'END { print NR }' "$OUT_DIR/policies.txt")
[ "$policy_count" -ge 2 ] ||
    test_result_finish SKIP "$TESTNAME SKIP: one CPUFreq policy ($(cat "$OUT_DIR/policies.txt")), there is no second cluster to load concurrently"
load_cpus=$(awk '{ printf "%s%s", sep, $2; sep = "," }' "$OUT_DIR/policies.txt")
# A second online CPU of each policy carries the bandwidth load.
bandwidth_cpus=""
while read -r policy cpu related; do
    for other in $(printf '%s\n' "$related" | tr ',' ' '); do
        [ "$other" != "$cpu" ] || continue
        [ "$(cpu_hotplug_read_state "$other" 2>/dev/null || printf '1\n')" != 0 ] || continue
        bandwidth_cpus="$bandwidth_cpus${bandwidth_cpus:+,}$other"
        break
    done
done <"$OUT_DIR/policies.txt"
log_info "[MEMLAT-CONC] kernel=$(uname -r 2>/dev/null) machine=$MEMLAT_MACHINE mode=$MEMLAT_MODE devfreq='$MEMLAT_DEVICES' cpu_consumers='$MEMLAT_CPU_CONSUMERS'"
log_info "[MEMLAT-CONC] pointer-chase CPUs $load_cpus (one per policy), bandwidth CPUs ${bandwidth_cpus:-none}, window ${LOAD_MS}ms, buffer ${SIZE_MIB}MiB"

log_mark=$(kernel_log_mark 2>/dev/null || true)
worker_seconds=$(((SETTLE_MS + 2 * LOAD_MS) / 1000 + 10))
mkdir -p "$OUT_DIR/single" "$OUT_DIR/concurrent" "$OUT_DIR/bandwidth"
failed_runs=""

# Idle baseline with every policy at cpuinfo_min_freq: CPUFreq does not lower
# an idle CPU's frequency until it runs again, so an uncapped idle vote can sit
# at the top OPP.
CAP_STATE="$OUT_DIR/cpufreq_caps.txt"
cpufreq_policies_cap_min "$CAP_STATE" ||
    test_result_finish FAIL "$TESTNAME FAIL: capping scaling_max_freq at cpuinfo_min_freq for the idle baseline failed, see $CAP_STATE"
sleep 1
memlat_sample_window idle "$samples_file" 1500 "$INTERVAL_MS" || true
cpufreq_policies_restore_max "$CAP_STATE" ||
    test_result_finish FAIL "$TESTNAME FAIL: restoring scaling_max_freq after the idle baseline failed, see $CAP_STATE"

# Each cluster alone.
while read -r policy cpu related; do
    if ! memory_load_workers_start chase "$worker_seconds" 1 "$SIZE_MIB" "$OUT_DIR/single" "$cpu"; then
        test_result_finish SKIP "$TESTNAME SKIP: no pointer-chase load tool is available, provide stress-ng (randlist stressor) or lmbench lat_mem_rd in the image"
    fi
    tool=$MEMORY_LOAD_TOOL
    sleep "$(awk -v ms="$SETTLE_MS" 'BEGIN { printf "%.3f", ms / 1000 }')"
    memlat_sample_window "single-$policy" "$samples_file" "$LOAD_MS" "$INTERVAL_MS" || true
    policy_limits "single-$policy"
    cp "$OUT_DIR/single/memory-load-0.log" "$OUT_DIR/single/$policy.log" 2>/dev/null || true
    memory_load_workers_stop "$OUT_DIR/single/$policy-status.txt" || failed_runs="$failed_runs single-$policy"
    sleep 2
done <"$OUT_DIR/policies.txt"
log_info "Load tool: $tool"

# All clusters at once, then with bandwidth load added on the other CPUs.
memory_load_workers_start chase "$worker_seconds" "$policy_count" "$SIZE_MIB" "$OUT_DIR/concurrent" "$load_cpus" ||
    test_result_finish FAIL "$TESTNAME FAIL: the concurrent pointer-chase workers could not be started"
CHASE_PIDS=$MEMORY_LOAD_PIDS
sleep "$(awk -v ms="$SETTLE_MS" 'BEGIN { printf "%.3f", ms / 1000 }')"
memlat_sample_window concurrent "$samples_file" "$LOAD_MS" "$INTERVAL_MS" || true
policy_limits concurrent
mixed=0
if [ -n "$bandwidth_cpus" ]; then
    bw_count=$(printf '%s\n' "$bandwidth_cpus" | tr ',' '\n' | awk 'END { print NR }')
    if memory_load_workers_start bandwidth "$(((SETTLE_MS + LOAD_MS) / 1000 + 10))" "$bw_count" "$SIZE_MIB" "$OUT_DIR/bandwidth" "$bandwidth_cpus"; then
        BANDWIDTH_PIDS=$MEMORY_LOAD_PIDS
        log_info "Bandwidth load: $bw_count worker(s) of $MEMORY_LOAD_TOOL on CPUs $bandwidth_cpus"
        mixed=1
        sleep "$(awk -v ms="$SETTLE_MS" 'BEGIN { printf "%.3f", ms / 1000 }')"
        memlat_sample_window mixed "$samples_file" "$LOAD_MS" "$INTERVAL_MS" || true
        policy_limits mixed
    else
        log_warn "No bandwidth load tool (lmbench bw_mem or dd) is available, the mixed-load phase is not run"
    fi
fi
stop_set "$BANDWIDTH_PIDS" "$OUT_DIR/bandwidth" "$OUT_DIR/bandwidth-status.txt" || failed_runs="$failed_runs bandwidth"
BANDWIDTH_PIDS=""
stop_set "$CHASE_PIDS" "$OUT_DIR/concurrent" "$OUT_DIR/concurrent-status.txt" || failed_runs="$failed_runs concurrent"
CHASE_PIDS=""

if [ -n "$failed_runs" ]; then
    test_result_record FAIL "load workers failed in:$failed_runs, so those phases did not carry the intended load, see $OUT_DIR/*/memory-load-*.log"
else
    test_result_record PASS "every load worker completed its runs in every phase ($tool)"
fi

idle_stats=$(keyed_samples_stats "$samples_file" idle || true)
conc_stats=$(keyed_samples_stats "$samples_file" concurrent || true)
mixed_stats=""
[ "$mixed" -eq 1 ] && mixed_stats=$(keyed_samples_stats "$samples_file" mixed || true)
if [ -z "$idle_stats" ] || [ -z "$conc_stats" ]; then
    test_result_finish FAIL "$TESTNAME FAIL: no memlat vote was sampled (idle or concurrent phase empty), see $samples_file"
fi

# thermal_capped <policy>
# Returns 0 when the policy's scaling_max_freq was lower in the concurrent or
# mixed phase than with its cluster loaded alone.
# shellcheck disable=SC2317
thermal_capped() {
    awk -v p="$1" '
        $2 == p && $1 == "single-" p { s = $3 }
        $2 == p && ($1 == "concurrent" || $1 == "mixed") && (low == "" || $3 + 0 < low + 0) { low = $3 }
        END { exit !(s != "" && low != "" && low + 0 < s + 0) }
    ' "$OUT_DIR/limits.txt"
}

# any_thermal_capped
# Returns 0 when thermal_capped holds for any policy.
# shellcheck disable=SC2317
any_thermal_capped() {
    while read -r atc_policy _; do
        thermal_capped "$atc_policy" && return 0
    done <"$OUT_DIR/policies.txt"
    return 1
}

# capped_for <policy-or-empty>
# thermal_capped for one policy, any_thermal_capped for a shared devfreq bus.
# shellcheck disable=SC2317
capped_for() {
    if [ -n "$1" ]; then
        thermal_capped "$1"
    else
        any_thermal_capped
    fi
}

# judge <key> <single-median> <policy-or-empty>
# Compare one responsive vote against its single-cluster level in the
# concurrent and mixed phases.
# shellcheck disable=SC2317
judge() {
    jd_idle=$(printf '%s\n' "$idle_stats" | awk -v k="$1" '$1 == k { print $4 }')
    jd_conc=$(printf '%s\n' "$conc_stats" | awk -v k="$1" '$1 == k { print $4, $5 }')
    if [ -z "$jd_idle" ] || [ -z "$jd_conc" ]; then
        test_result_record FAIL "$1 was not sampled in the idle or concurrent phase, see $samples_file"
        return
    fi
    jd_med=${jd_conc% *}
    jd_max=${jd_conc#* }
    jd_note="$1: idle $jd_idle, alone $2, concurrent median $jd_med max $jd_max"
    if [ "$jd_med" -le "$jd_idle" ]; then
        test_result_record FAIL "$jd_note: the vote did not stay raised while every cluster was loaded"
        return
    fi
    if [ "$jd_max" -lt "$2" ]; then
        if capped_for "$3"; then
            log_warn "$jd_note: below its single-cluster level while ${3:-a policy} was frequency-capped (thermal or LMh), see $OUT_DIR/limits.txt"
        else
            test_result_record FAIL "$jd_note: loading the other clusters lowered the vote below the level this load reached alone"
            return
        fi
    fi
    if [ "$mixed" -eq 1 ]; then
        jd_mix=$(printf '%s\n' "$mixed_stats" | awk -v k="$1" '$1 == k { print $5 }')
        if [ -n "$jd_mix" ] && [ "$jd_mix" -lt "$2" ] && ! capped_for "$3"; then
            test_result_record FAIL "$jd_note, mixed max $jd_mix: adding bandwidth load lowered the vote below its single-cluster level"
            return
        fi
        jd_note="$jd_note, mixed max ${jd_mix:-unsampled}"
    fi
    test_result_record PASS "$jd_note"
}

responsive=0
if [ "$MEMLAT_MODE" = devfreq ]; then
    for dev in $MEMLAT_DEVICES; do
        key=${dev##*/}
        single=$(while read -r policy _; do
            keyed_samples_stats "$samples_file" "single-$policy" | awk -v k="$key" '$1 == k { print $4 }'
        done <"$OUT_DIR/policies.txt" | sort -n | tail -n 1)
        idle=$(printf '%s\n' "$idle_stats" | awk -v k="$key" '$1 == k { print $4 }')
        if [ -z "$single" ] || [ -z "$idle" ] || [ "$single" -le "$idle" ]; then
            log_info "$key: no single-cluster load raised it (idle ${idle:-unsampled}, best single ${single:-unsampled}), not judged"
            continue
        fi
        responsive=$((responsive + 1))
        judge "$key" "$single" ""
    done
    [ "$responsive" -gt 0 ] ||
        test_result_record FAIL "no memlat devfreq bus rose with any single cluster loaded, so concurrency could not be judged; check trans_stat under /sys/class/devfreq and dmesg for scmi-qcom-devfreq-memlat errors"
else
    while read -r policy cpu related; do
        consumer=$(memlat_policy_consumer "$related") || continue
        single_stats=$(keyed_samples_stats "$samples_file" "single-$policy" || true)
        policy_responsive=0
        for key in $(printf '%s\n' "$single_stats" | awk -v c="$consumer@" 'index($1, c) == 1 { print $1 }'); do
            single=$(printf '%s\n' "$single_stats" | awk -v k="$key" '$1 == k { print $4 }')
            idle=$(printf '%s\n' "$idle_stats" | awk -v k="$key" '$1 == k { print $4 }')
            if [ -z "$idle" ] || [ "$single" -le "$idle" ]; then
                continue
            fi
            policy_responsive=1
            judge "$key" "$single" "$policy"
        done
        if [ "$policy_responsive" -eq 0 ]; then
            test_result_record FAIL "$policy ($consumer): none of its OPP bandwidth votes rose with its cluster loaded alone, so concurrency could not be judged; check its scaling_cur_freq under load"
        fi
    done <"$OUT_DIR/policies.txt"

    # Aggregation: per sample, every node's peak covers every CPU request on
    # it. interconnect_summary is not one consistent snapshot (icc_set_bw
    # updates under icc_bw_lock, the summary prints under icc_lock), so a
    # shortfall counts only when the next sample of the phase repeats it.
    violations=$(awk '
        $1 == "concurrent" || $1 == "mixed" {
            id = $1 SUBSEP $4
            if (!(id in seen)) {
                seen[id] = 1
                at[$1, ++nt[$1]] = $4
            }
            if (index($2, "node:") == 1) {
                node = substr($2, 6)
                agg[id, node] = $3
                nodes[$1, node] = 1
            } else {
                split($2, kv, "@")
                node = substr($2, length(kv[1]) + 2)
                if ($3 + 0 > req[id, node] + 0) {
                    req[id, node] = $3
                    who[id, node] = kv[1]
                }
            }
        }
        function short(ph, t, node,    k) {
            k = ph SUBSEP t SUBSEP node
            return (k in agg) && req[k] + 0 > agg[k] + 0
        }
        END {
            for (pn in nodes) {
                split(pn, q, SUBSEP)
                ph = q[1]
                node = q[2]
                for (i = 1; i < nt[ph]; i++) {
                    t = at[ph, i]
                    u = at[ph, i + 1]
                    if (short(ph, t, node) && short(ph, u, node)) {
                        k = ph SUBSEP t SUBSEP node
                        n++
                        if (n <= 3) printf "%s at %sms and the next sample: node %s aggregate %s < %s request %s; ", ph, t, node, agg[k], who[k], req[k]
                    } else if (short(ph, t, node)) {
                        torn++
                    }
                }
            }
            if (n) printf "%d repeated violation(s)\n", n
            else if (torn) printf "TORN %d\n", torn
        }
    ' "$samples_file")
    case "$violations" in
        TORN*)
            log_info "${violations#TORN } single-sample aggregate shortfall(s) not repeated in the next sample, read as torn interconnect_summary snapshots"
            violations=""
            ;;
    esac
    if [ -n "$violations" ]; then
        test_result_record FAIL "an interconnect node aggregate was below a CPU request on it, the provider programs less than requested: $violations"
    else
        test_result_record PASS "every interconnect node aggregate covered every CPU request on it in the concurrent and mixed samples (no shortfall repeated in consecutive samples)"
    fi
fi

# Console evidence: votes per phase and sample, and the CPUFreq limits.
memlat_log_samples conc "$samples_file" "" 250
log_file_with_label "conc limits (phase policy scaling_max scaling_cur)" "$OUT_DIR/limits.txt" 100

if [ -n "$log_mark" ] && kernel_log_since "$log_mark" "$OUT_DIR/kernel_log.txt" 2>/dev/null; then
    if memlat_scan_kernel_errors "$OUT_DIR/kernel_log.txt" "$OUT_DIR/kernel_errors.txt"; then
        test_result_record FAIL "memlat, CPUFreq or interconnect errors were logged during the test: $(head -n 2 "$OUT_DIR/kernel_errors.txt" | tr '\n' ' ')"
        memlat_log_kernel_errors "$OUT_DIR/kernel_errors.txt"
    fi
else
    log_warn "The kernel log is not readable, scaling errors during the test were not checked"
fi

test_result_finish
