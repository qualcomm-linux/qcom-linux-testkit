#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate that the Qualcomm bandwidth monitor votes (qcom-bwmon) are not
# held high when CPUs go offline under load: with a memory load on every CPU
# the votes rise, the CPUs of the last CPU cluster are taken offline while
# the load runs, then the load stops and every vote must return to its idle
# vote with that cluster still offline (an LLCC monitor, which counts every
# DDR master, must leave its loaded level); a monitor counts as raised when
# its load median is above the higher of the idle window's median and the
# settled idle vote. After the cluster returns, the median votes must rise
# again under load above the idle median of that window. This is the "bus
# votes stuck at the top after the big CPUs are hotplugged" scenario.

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

TESTNAME="BWMON_CPU_Hotplug_Vote_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
LOAD_SECONDS=5
FALL_SECONDS=4
CPU_HOTPLUG_OFFLINED_CPUS=""

usage() {
    cat <<EOF
Usage: $0 [options]

  --load-seconds N   Memory load window before and after the hotplug (default $LOAD_SECONDS)
  --fall-seconds N   Time the votes have to fall after the load stops (default $FALL_SECONDS)
EOF
}

# parse_args <arguments...>
# Set the options above from the command line; exits 2 on an invalid option.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --load-seconds|--fall-seconds)
                [ "$#" -ge 2 ] || {
                    usage >&2
                    exit 2
                }
                case "$1" in
                    --load-seconds) LOAD_SECONDS=$2 ;;
                    *) FALL_SECONDS=$2 ;;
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
# Stops the memory load and brings the CPUs this run took offline back.
# shellcheck disable=SC2317
cleanup() {
    memory_load_workers_stop >/dev/null 2>&1 || true
    if [ -n "$CPU_HOTPLUG_OFFLINED_CPUS" ] && ! cpu_hotplug_cleanup_registered; then
        test_result_record FAIL "Cleanup could not bring CPUs$CPU_HOTPLUG_OFFLINED_CPUS back online"
        return 1
    fi
    return 0
}
# test_result_finalize runs the cleanup before it writes the result, so a CPU
# left offline fails the test with its number.
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap '[ "${TEST_RESULT_CLEANUP_DONE:-0}" -eq 1 ] || cleanup' 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM

for value in "$LOAD_SECONDS" "$FALL_SECONDS"; do
    case "$value" in
        ''|*[!0-9]*|0|1) test_result_finish FAIL "$TESTNAME FAIL: --load-seconds and --fall-seconds must be integers of at least 2, got '$value'" ;;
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
TRACE="$OUT_DIR/votes.txt"
: >"$TRACE"

# The cluster to unplug: the one holding the highest-numbered online CPU,
# never CPU0. Its CPUs must all be hotpluggable.
online=$(get_online_cpus 2>/dev/null | sort -n | tr '\n' ' ')
last=$(printf '%s\n' "$online" | awk '{ print $NF }')
if [ -z "$last" ] || [ "$last" -eq 0 ]; then
    test_result_finish SKIP "$TESTNAME SKIP: only CPU0 is online, no CPU can be taken offline"
fi
key=$(cpu_cluster_key "$last")
targets=""
for cpu in $online; do
    [ "$cpu" -gt 0 ] || continue
    [ "$(cpu_cluster_key "$cpu")" = "$key" ] && targets="$targets $cpu"
done
for cpu in $targets; do
    [ -w "$(cpu_hotplug_control_file "$cpu")" ] ||
        test_result_finish SKIP "$TESTNAME SKIP: CPU$cpu of $key has no writable online control, CPU hotplug is unavailable (CONFIG_HOTPLUG_CPU)"
done
log_info "Cluster to unplug: $key, CPUs$targets"

workers=$(printf '%s\n' "$online" | awk '{ print NF }')
size_mib=$(memory_load_size_mib "$workers" 64) || size_mib=16
LOG_MARK=$(kernel_log_mark 2>/dev/null || true)

# Three densely traced idle windows before the load: the last is the idle
# window the rise is judged against, the lower median of their medians the
# settled idle vote.
IDLE_MEDIANS="$OUT_DIR/idle-medians.txt"
: >"$IDLE_MEDIANS"
bwmon_idle_baseline "$SUMMARY" "$ERE" 3 2 "$TRACE" "$IDLE_MEDIANS" idle dense ||
    test_result_finish FAIL "$TESTNAME FAIL: interconnect_summary could not be sampled, see $OUT_DIR"
bwmon_idle_baseline_log "$IDLE_MEDIANS" "$DEVICES"
if ! memory_load_workers_start bandwidth "$((LOAD_SECONDS * 3))" "$workers" "$size_mib" "$OUT_DIR"; then
    test_result_finish SKIP "$TESTNAME SKIP: no memory load tool is available, provide lmbench bw_mem or dd in the image"
fi
log_info "Memory load: $MEMORY_LOAD_TOOL, $(memory_load_plan "$workers" "$size_mib")"
bwmon_irq_lines "$DEVICES" | while read -r line; do log_info "[BWMON-IRQ] start $line"; done
sleep 1
interconnect_vote_sample_window load "$SUMMARY" "$ERE" "$LOAD_SECONDS" "$TRACE" || true

# Take the cluster offline while its CPUs carry load and the votes are high.
for cpu in $targets; do
    if cpu_hotplug_try_offline_with_retry "$cpu" 3 1 "$OUT_DIR" >/dev/null; then
        cpu_hotplug_record_offlined_cpu "$cpu"
    else
        test_result_finish FAIL "$TESTNAME FAIL: CPU$cpu of $key could not be taken offline, see $OUT_DIR/hotplug_cpu${cpu}_*.err"
    fi
done
interconnect_vote_sample_window offline-load "$SUMMARY" "$ERE" 2 "$TRACE" || true
memory_load_workers_stop || log_info "Load workers ended with status 1 after their CPUs went offline: $MEMORY_LOAD_FAILED"
log_info "Memory load before and during the hotplug: $(memory_load_throughput 2>/dev/null || printf 'no bw_mem rate'); workers $(memory_load_worker_rates 2>/dev/null || printf 'unknown')"
# Traced densely like the baseline, so a vote toggling between OPPs is seen.
t0=$(get_clock_ns) || t0=0
interconnect_vote_trace offline-idle "$SUMMARY" "$ERE" "$t0" "$((FALL_SECONDS * 1000))" "$TRACE" || true
for phase in idle-1 idle-2 idle load offline-load offline-idle; do
    interconnect_trace_log "$TRACE" "$phase" "$phase" || log_warn "No BWMON vote was sampled in the $phase window"
done

while read -r dev top node; do
    llcc=-
    ! bwmon_is_llcc "$node" || llcc=any
    ref=$(bwmon_idle_reference "$IDLE_MEDIANS" "$dev" majority) || ref=-
    judged=$(bwmon_vote_judge "$TRACE" "$dev" idle load offline-idle "$ref" "$top" "$llcc")
    # shellcheck disable=SC2086 # Eleven words.
    set -- $judged
    detail="idle median/max $3/$4, load median $6, ${FALL_SECONDS}s after the load with$targets offline min/median $8/$9 kBps"
    case "${1:-}" in
        ok) test_result_record PASS "$dev returned to its settled idle vote ${11} kBps with $key offline: $detail" ;;
        ambient) test_result_record PASS "$dev, an LLCC monitor, left its loaded vote with $key offline, to the ambient level of the other DDR masters: $detail" ;;
        top) test_result_record SKIP "$dev was at its top OPP ($top kBps) while idle, there is no rise to release: $detail" ;;
        no-rise) test_result_record SKIP "$dev did not raise its median vote under load before the hotplug, there is no high vote to release: $detail" ;;
        no-fall) test_result_record FAIL "$dev kept a vote above its settled idle vote ${11} kBps with $key offline and no load, $(bwmon_hold_detail "$TRACE" offline-idle "$dev"): $detail" ;;
        *) test_result_record FAIL "$dev votes were not sampled in every window, see $TRACE" ;;
    esac
done <"$DEVICES"

# Bring the cluster back and check that the monitors still respond.
if ! cpu_hotplug_cleanup_registered; then
    test_result_finish FAIL "$TESTNAME FAIL: CPUs$targets could not be brought back online"
fi
CPU_HOTPLUG_OFFLINED_CPUS=""
interconnect_vote_sample_window back-idle "$SUMMARY" "$ERE" 2 "$TRACE" || true
if memory_load_workers_start bandwidth "$((LOAD_SECONDS + 3))" "$workers" "$size_mib" "$OUT_DIR"; then
    sleep 1
    interconnect_vote_sample_window back-load "$SUMMARY" "$ERE" "$LOAD_SECONDS" "$TRACE" || true
    memory_load_workers_stop ||
        test_result_record FAIL "$MEMORY_LOAD_FAILED memory load worker(s) failed after the cluster came back, see $OUT_DIR/memory-load-*.log"
    log_info "Memory load after the cluster came back: $(memory_load_throughput 2>/dev/null || printf 'no bw_mem rate'); workers $(memory_load_worker_rates 2>/dev/null || printf 'unknown')"
fi
for phase in back-idle back-load; do
    interconnect_trace_log "$TRACE" "$phase" "$phase" || log_warn "No BWMON vote was sampled in the $phase window"
done
bwmon_irq_lines "$DEVICES" | while read -r line; do log_info "[BWMON-IRQ] end $line"; done
while read -r dev top _; do
    judged=$(bwmon_vote_judge "$TRACE" "$dev" back-idle back-load - - "$top")
    # shellcheck disable=SC2086 # Eleven words.
    set -- $judged
    case "${1:-}" in
        ok) test_result_record PASS "$dev raised its median vote under load again after $key came back: idle median/max $3/$4, load median $6 kBps" ;;
        top) test_result_record SKIP "$dev was at its top OPP after $key came back, its vote could not rise: idle median $3 kBps" ;;
        no-rise) test_result_record FAIL "$dev did not raise its median vote under load above its idle median after $key came back: idle median/max $3/$4, load median $6 kBps, top $top kBps" ;;
        *) test_result_record FAIL "$dev votes were not sampled after $key came back online" ;;
    esac
done <"$DEVICES"

missing=$(bwmon_drivers_bound "$DEVICES" | tr '\n' ' ')
[ -z "$missing" ] || test_result_record FAIL "BWMON device(s) lost their qcom-bwmon binding during the test: $missing"
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    interconnect_scan_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" || :
    cpu_hotplug_scan_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/hotplug-faults.log" || :
    if [ -s "$OUT_DIR/kernel-faults.log" ] || [ -s "$OUT_DIR/hotplug-faults.log" ]; then
        test_result_record FAIL "Kernel logged interconnect, qcom-bwmon or CPU hotplug errors during the test: $(cat "$OUT_DIR/kernel-faults.log" "$OUT_DIR/hotplug-faults.log" | head -n 2 | tr '\n' ' ')"
    else
        test_result_record PASS "Kernel log has no interconnect, qcom-bwmon or CPU hotplug errors during the test"
    fi
else
    log_warn "The kernel log is not readable, errors during the test were not checked"
fi

test_result_finish
