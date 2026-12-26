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

# Measures how fast the memory-latency scaling path follows a pointer-chase
# load started on one CPU of each CPUFreq policy in turn: the time from load
# start until a vote reaches 90% of its rise (ramp), the steady level it
# holds, and the time from load stop until it falls back within 10% of the
# idle level (drop). The votes are the memlat devfreq buses (DDR, LLCC, DDR
# QoS) or, on CPU OPP bandwidth SoCs, the loaded policy's L3 and DDR path
# votes. Each policy is measured --samples times from a baseline taken with
# every policy capped at cpuinfo_min_freq: CPUFreq does not lower an idle
# CPU's frequency until it runs again, so an uncapped idle vote can sit at
# the top OPP. The cap is released when the load starts, so the ramp is the
# governor and memlat response to the load; the drop is measured uncapped.

TESTNAME="Memlat_Scaling_Response_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
SAMPLES=5
IDLE_MS=1500
LOAD_MS=4000
DROP_MS=4000
INTERVAL_MS=50
SIZE_MIB=64
MAX_RAMP_MS=""
MAX_DROP_MS=""

usage() {
    printf '%s\n' "Usage: $0 [options]" \
        "  --samples N         measurements per CPUFreq policy, 3 to 50, default $SAMPLES" \
        "  --idle-ms N         idle sampling before each load, default $IDLE_MS" \
        "  --load-ms N         load window, at least 1000, default $LOAD_MS" \
        "  --drop-ms N         sampling window after the load stops, default $DROP_MS" \
        "  --interval-ms N     vote sampling interval, 10 to 1000, default $INTERVAL_MS" \
        "  --size-mib N        pointer-chase buffer per worker, default $SIZE_MIB" \
        "  --max-ramp-ms N     optional goal for the median ramp time of every responsive vote" \
        "  --max-drop-ms N     optional goal for the median drop time of every responsive vote"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples|--idle-ms|--load-ms|--drop-ms|--interval-ms|--size-mib|--max-ramp-ms|--max-drop-ms)
            if [ "$#" -lt 2 ]; then
                usage >&2
                exit 2
            fi
            case "$1" in
                --samples) SAMPLES=$2 ;;
                --idle-ms) IDLE_MS=$2 ;;
                --load-ms) LOAD_MS=$2 ;;
                --drop-ms) DROP_MS=$2 ;;
                --interval-ms) INTERVAL_MS=$2 ;;
                --size-mib) SIZE_MIB=$2 ;;
                --max-ramp-ms) MAX_RAMP_MS=$2 ;;
                --max-drop-ms) MAX_DROP_MS=$2 ;;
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
# Stops the load worker and writes back the scaling_max_freq limits the
# baseline cap changed. Returns 1 when a limit cannot be written.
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

is_decimal_in_range "$SAMPLES" 3 50 ||
    test_result_finish FAIL "$TESTNAME FAIL: --samples must be an integer from 3 to 50, got '$SAMPLES'"
is_decimal_in_range "$IDLE_MS" 200 60000 ||
    test_result_finish FAIL "$TESTNAME FAIL: --idle-ms must be an integer from 200 to 60000, got '$IDLE_MS'"
is_decimal_in_range "$LOAD_MS" 1000 600000 ||
    test_result_finish FAIL "$TESTNAME FAIL: --load-ms must be an integer from 1000 to 600000, got '$LOAD_MS'"
is_decimal_in_range "$DROP_MS" 200 600000 ||
    test_result_finish FAIL "$TESTNAME FAIL: --drop-ms must be an integer from 200 to 600000, got '$DROP_MS'"
is_decimal_in_range "$INTERVAL_MS" 10 1000 ||
    test_result_finish FAIL "$TESTNAME FAIL: --interval-ms must be an integer from 10 to 1000, got '$INTERVAL_MS'"
is_decimal_in_range "$SIZE_MIB" 4 4096 ||
    test_result_finish FAIL "$TESTNAME FAIL: --size-mib must be an integer from 4 to 4096, got '$SIZE_MIB'"
for goal in "$MAX_RAMP_MS" "$MAX_DROP_MS"; do
    [ -z "$goal" ] || is_decimal_in_range "$goal" 1 600000 ||
        test_result_finish FAIL "$TESTNAME FAIL: --max-ramp-ms and --max-drop-ms must be integers from 1 to 600000, got '$goal'"
done

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr readlink; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities (awk grep sed sort tr readlink) are missing from the image"
fi

OUT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $SCRIPT_DIR/results"
log_info "Evidence: $OUT_DIR"
samples_file="$OUT_DIR/samples.txt"
kpi_file="$OUT_DIR/kpi.tsv"
: >"$samples_file"
printf 'policy\tsample\tkey\tidle\tsteady\tramp_ms\tdrop_ms\n' >"$kpi_file"

memlat_path_discover
case $? in
    0) ;;
    1) test_result_finish FAIL "$TESTNAME FAIL: $MEMLAT_REASON" ;;
    *) test_result_finish SKIP "$TESTNAME SKIP: $MEMLAT_REASON" ;;
esac
policies=$(memlat_policies) ||
    test_result_finish SKIP "$TESTNAME SKIP: no CPUFreq policy with an online CPU, the memlat votes follow the CPU frequency"
log_info "[MEMLAT-KPI] kernel=$(uname -r 2>/dev/null) machine=$MEMLAT_MACHINE mode=$MEMLAT_MODE devfreq='$MEMLAT_DEVICES' cpu_consumers='$MEMLAT_CPU_CONSUMERS'"
log_info "[MEMLAT-KPI] policies: $(printf '%s\n' "$policies" | awk '{ printf "%s%s(load cpu%s, cpus %s)", sep, $1, $2, $3; sep = " " }')"
log_info "[MEMLAT-KPI] samples=$SAMPLES idle=${IDLE_MS}ms load=${LOAD_MS}ms drop=${DROP_MS}ms interval=${INTERVAL_MS}ms buffer=${SIZE_MIB}MiB"

log_mark=$(kernel_log_mark 2>/dev/null || true)
worker_failures=0
tool=""

printf '%s\n' "$policies" >"$OUT_DIR/policies.txt"
CAP_STATE="$OUT_DIR/cpufreq_caps.txt"

while read -r policy cpu related; do
    consumer=""
    if [ "$MEMLAT_MODE" = cpu ]; then
        if ! consumer=$(memlat_policy_consumer "$related"); then
            log_info "$policy (cpus $related) has no cpuN interconnect consumer, its CPUs vote through another policy"
            continue
        fi
    fi
    sample=1
    while [ "$sample" -le "$SAMPLES" ]; do
        tag="$policy-$sample"
        cpufreq_policies_cap_min "$CAP_STATE" ||
            test_result_finish FAIL "$TESTNAME FAIL: capping scaling_max_freq at cpuinfo_min_freq for the baseline failed, see $CAP_STATE"
        sleep 1
        memlat_sample_window "idle-$tag" "$samples_file" "$IDLE_MS" "$INTERVAL_MS" "$consumer" || true
        cpufreq_policies_restore_max "$CAP_STATE" ||
            test_result_finish FAIL "$TESTNAME FAIL: restoring scaling_max_freq after the baseline failed, see $CAP_STATE"
        if ! memory_load_workers_start chase "$(((LOAD_MS + 999) / 1000 + 5))" 1 "$SIZE_MIB" "$OUT_DIR" "$cpu"; then
            test_result_finish SKIP "$TESTNAME SKIP: no pointer-chase load tool is available, provide stress-ng (randlist stressor) or lmbench lat_mem_rd in the image"
        fi
        tool=$MEMORY_LOAD_TOOL
        case "$tool" in
            *unpinned)
                test_result_finish SKIP "$TESTNAME SKIP: taskset is not available, so the load cannot be placed on one policy's CPU and the votes cannot be attributed, install util-linux taskset"
                ;;
        esac
        monotonic_ms_now
        t0=$MONOTONIC_MS
        memlat_sample_window "load-$tag" "$samples_file" "$LOAD_MS" "$INTERVAL_MS" "$consumer" || true
        cp "$OUT_DIR/memory-load-0.log" "$OUT_DIR/load-$tag.log" 2>/dev/null || true
        memory_load_workers_stop "$OUT_DIR/load-$tag.status" || worker_failures=$((worker_failures + 1))
        monotonic_ms_now
        t1=$MONOTONIC_MS
        memlat_sample_window "drop-$tag" "$samples_file" "$DROP_MS" "$INTERVAL_MS" "$consumer" || true

        idle_stats=$(keyed_samples_stats "$samples_file" "idle-$tag" || true)
        steady_stats=$(keyed_samples_stats "$samples_file" "load-$tag" "$((t0 + LOAD_MS / 2))" || true)
        for key in $(printf '%s\n' "$steady_stats" | awk '{ print $1 }'); do
            memlat_key_is_vote "$key" || continue
            idle=$(printf '%s\n' "$idle_stats" | awk -v k="$key" '$1 == k { print $4 }')
            steady=$(printf '%s\n' "$steady_stats" | awk -v k="$key" '$1 == k { print $4 }')
            if [ -z "$idle" ] || [ -z "$steady" ]; then
                continue
            fi
            ramp="-"
            drop="-"
            if [ "$steady" -gt "$idle" ]; then
                up=$(awk -v i="$idle" -v s="$steady" 'BEGIN { printf "%.0f", i + 0.9 * (s - i) }')
                down=$(awk -v i="$idle" -v s="$steady" 'BEGIN { printf "%.0f", i + 0.1 * (s - i) }')
                if at=$(keyed_samples_first_crossing "$samples_file" "load-$tag" "$key" ge "$up"); then
                    ramp=$((at - t0))
                    [ "$ramp" -ge 0 ] || ramp=0
                fi
                if at=$(keyed_samples_first_crossing "$samples_file" "drop-$tag" "$key" le "$down"); then
                    drop=$((at - t1))
                    [ "$drop" -ge 0 ] || drop=0
                else
                    drop=none
                fi
            fi
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$policy" "$sample" "$key" "$idle" "$steady" "$ramp" "$drop" >>"$kpi_file"
        done
        sample=$((sample + 1))
    done
done <"$OUT_DIR/policies.txt"

[ -n "$tool" ] || test_result_finish SKIP "$TESTNAME SKIP: no CPUFreq policy has a memlat vote to measure on $MEMLAT_MACHINE"
log_info "Load tool: $tool"
case "$tool" in
    lat_mem_rd*)
        log_warn "stress-ng randlist is not available, lat_mem_rd sweeps from cache-resident sizes, so the ramp includes its sweep time"
        ;;
esac
[ "$worker_failures" -eq 0 ] ||
    test_result_record FAIL "$worker_failures pointer-chase load run(s) failed, so their samples do not show the intended load, see $OUT_DIR/load-*.log"

# Per policy and vote: samples that rose, and median/min/max of ramp and drop.
summary_file="$OUT_DIR/kpi-summary.txt"
awk -F '\t' -v need="$(((SAMPLES + 1) / 2))" '
    NR == 1 { next }
    {
        id = $1 SUBSEP $3
        if (!(id in total)) { order[++n] = id; pol[id] = $1; key[id] = $3 }
        total[id]++
        if ($6 != "-") {
            rose[id]++
            ramp[id, rose[id]] = $6
            steady[id, rose[id]] = $5
            idle[id, rose[id]] = $4
            if ($7 == "none") nodrop[id]++
            else { drops[id]++; drop[id, drops[id]] = $7 }
        }
    }
    function stats(arr, id, c,    a, b, x, v) {
        for (a = 1; a <= c; a++) v[a] = arr[id, a] + 0
        for (a = 2; a <= c; a++) { x = v[a]; for (b = a - 1; b >= 1 && v[b] > x; b--) v[b + 1] = v[b]; v[b + 1] = x }
        return sprintf("%d/%d/%d", v[int((c + 1) / 2)], v[1], v[c])
    }
    END {
        for (i = 1; i <= n; i++) {
            id = order[i]
            r = rose[id] + 0
            line = pol[id] " " key[id] " rose=" r "/" total[id]
            if (r > 0) {
                line = line " idle=" stats(idle, id, r) " steady=" stats(steady, id, r) " ramp_ms=" stats(ramp, id, r)
                line = line " drop_ms=" ((drops[id] + 0) ? stats(drop, id, drops[id]) : "-") " no_drop=" (nodrop[id] + 0)
            }
            line = line ((r >= need) ? " responsive" : " unresponsive")
            print line
        }
    }
' "$kpi_file" >"$summary_file"
log_info "KPI (median/min/max, frequencies in Hz or levels for devfreq, kBps for CPU OPP votes):"
while IFS= read -r line; do
    log_info "  $line"
done <"$summary_file"

responsive=$(grep -c ' responsive$' "$summary_file" 2>/dev/null)
responsive=${responsive:-0}
if [ "$MEMLAT_MODE" = cpu ]; then
    while read -r policy _; do
        grep -q "^$policy " "$summary_file" || continue
        if grep -q "^$policy .* responsive$" "$summary_file"; then
            test_result_record PASS "$policy: $(grep "^$policy .* responsive$" "$summary_file" | awk '{ printf "%s%s %s %s", sep, $2, $4, $5; sep = "; " }')"
        else
            test_result_record FAIL "$policy: no OPP bandwidth vote rose in at least half of $SAMPLES pointer-chase samples ($(grep "^$policy " "$summary_file" | awk '{ printf "%s%s %s", sep, $2, $3; sep = "; " }')), check its scaling_cur_freq under load and the CPU OPP table opp-peak-kBps"
        fi
    done <"$OUT_DIR/policies.txt"
elif [ "$responsive" -gt 0 ]; then
    test_result_record PASS "memlat votes that followed the load: $(grep ' responsive$' "$summary_file" | awk '{ printf "%s%s %s %s %s", sep, $1, $2, $4, $5; sep = "; " }')"
else
    test_result_record FAIL "no memlat devfreq bus rose in at least half of $SAMPLES pointer-chase samples on any policy, see $summary_file and $samples_file; check trans_stat under /sys/class/devfreq and dmesg for scmi-qcom-devfreq-memlat errors"
fi

nodrop=$(awk '/ responsive$/ { split($0, f, "no_drop="); split(f[2], g, " "); n += g[1] } END { print n + 0 }' "$summary_file")
[ "$nodrop" -eq 0 ] ||
    log_warn "$nodrop responsive sample(s) did not fall back within 10% of idle in ${DROP_MS}ms after the load stopped, see $kpi_file"

for goal_name in ramp drop; do
    goal=$MAX_RAMP_MS
    [ "$goal_name" = drop ] && goal=$MAX_DROP_MS
    [ -n "$goal" ] || continue
    over=$(awk -v g="$goal" -v n="$goal_name" '/ responsive$/ {
            split($0, f, n "_ms=")
            split(f[2], m, "/")
            if (m[1] != "-" && m[1] + 0 > g + 0) {
                printf "%s%s %s %s_ms median %s", sep, $1, $2, n, m[1]
                sep = "; "
            }
        }' "$summary_file")
    if [ -n "$over" ]; then
        test_result_record FAIL "median $goal_name time above the --max-$goal_name-ms goal of ${goal}ms: $over"
    else
        test_result_record PASS "every responsive vote met the --max-$goal_name-ms goal of ${goal}ms"
    fi
done

# Console evidence: the per-phase vote summary, the first sample of every
# policy sample by sample, and the per-sample KPI rows.
memlat_log_samples kpi "$samples_file" "" 0
while read -r policy _; do
    memlat_log_samples "kpi $policy sample 1" "$samples_file" "^(idle|load|drop)-$policy-1\$" 200
done <"$OUT_DIR/policies.txt"
log_file_with_label "kpi rows (policy sample key idle steady ramp_ms drop_ms)" "$kpi_file" 300

if [ -n "$log_mark" ] && kernel_log_since "$log_mark" "$OUT_DIR/kernel_log.txt" 2>/dev/null; then
    if memlat_scan_kernel_errors "$OUT_DIR/kernel_log.txt" "$OUT_DIR/kernel_errors.txt"; then
        test_result_record FAIL "memlat, CPUFreq or interconnect errors were logged during the test: $(head -n 2 "$OUT_DIR/kernel_errors.txt" | tr '\n' ' ')"
        memlat_log_kernel_errors "$OUT_DIR/kernel_errors.txt"
    fi
else
    log_warn "The kernel log is not readable, scaling errors during the test were not checked"
fi

test_result_finish
