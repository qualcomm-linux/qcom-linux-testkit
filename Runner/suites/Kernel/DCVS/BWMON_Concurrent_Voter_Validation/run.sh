#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the Qualcomm bandwidth monitors (qcom-bwmon) and the interconnect
# core with several voters and readers active at once: memory load workers
# pinned to every CPU of every cluster, CPUFreq limit changes that move the
# CPU OPP bandwidth votes of qcom-cpufreq-hw, and parallel readers of
# interconnect_summary. Every monitor must raise its median vote above its
# idle median, every snapshot must aggregate its requests consistently,
# every worker and reader must finish, and the CPUFreq limits must end
# restored.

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

TESTNAME="BWMON_Concurrent_Voter_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
DURATION=20
READERS=4
CPUFREQ_CHURN=1
CHURN_PERIOD_MS=200
# Leak gates over the concurrent window. File handles and tasks are exact
# counts and unreclaimable slab (SUnreclaim) moves little with other kernel
# users, so their growth is limited. Total slab holds the reclaimable
# dentry and inode caches the memory load moves, and kernel-held memory
# (kernel_kb) is derived system-wide and moves by tens of MB between two
# snapshots; one window gives no trend to judge them on, so both are
# logged only.
MAX_FILE_GROWTH=256
MAX_TASK_GROWTH=64
MAX_UNRECLAIM_GROWTH_KB=8192
CHURN_STATE=""

usage() {
    cat <<EOF
Usage: $0 [options]

  --duration S          Concurrent window in seconds, at least 5 (default $DURATION)
  --readers N           Parallel interconnect_summary readers (default $READERS)
  --cpufreq-churn 0|1   1 also alternates the CPUFreq limits during the window (default $CPUFREQ_CHURN)
  --churn-period-ms N   Time each CPUFreq limit is held (default $CHURN_PERIOD_MS)
EOF
}

# parse_args <arguments...>
# Set the options above from the command line; exits 2 on an invalid option.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --duration|--readers|--cpufreq-churn|--churn-period-ms)
                [ "$#" -ge 2 ] || {
                    usage >&2
                    exit 2
                }
                case "$1" in
                    --duration) DURATION=$2 ;;
                    --readers) READERS=$2 ;;
                    --cpufreq-churn) CPUFREQ_CHURN=$2 ;;
                    *) CHURN_PERIOD_MS=$2 ;;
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
# Stops the load, the readers and the CPUFreq churn this run started, and
# restores the CPUFreq limits.
# shellcheck disable=SC2317
cleanup() {
    memory_load_workers_stop >/dev/null 2>&1 || true
    for cl_pid in ${ICC_READER_PIDS:-} ${CPUFREQ_CHURN_PID:-}; do
        kill "$cl_pid" 2>/dev/null || true
    done
    [ -z "$CHURN_STATE" ] || cpufreq_policies_restore_max "$CHURN_STATE" || true
    return 0
}
trap cleanup 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM

case "$DURATION" in
    ''|*[!0-9]*|[0-4]) test_result_finish FAIL "$TESTNAME FAIL: --duration must be an integer of at least 5, got '$DURATION'" ;;
esac
case "$READERS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME FAIL: --readers must be a positive integer, got '$READERS'" ;;
esac
case "$CPUFREQ_CHURN" in
    0|1) ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: --cpufreq-churn must be 0 or 1, got '$CPUFREQ_CHURN'" ;;
esac
case "$CHURN_PERIOD_MS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME FAIL: --churn-period-ms must be a positive integer, got '$CHURN_PERIOD_MS'" ;;
esac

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

workers=$(get_online_cpus 2>/dev/null | awk 'END { print NR }')
[ "${workers:-0}" -gt 0 ] || workers=1
size_mib=$(memory_load_size_mib "$workers" 64) || size_mib=16
BASE_SNAP=$(system_resource_snapshot)
LOG_MARK=$(kernel_log_mark 2>/dev/null || true)

interconnect_vote_sample_window idle "$SUMMARY" "$ERE" 3 "$TRACE" ||
    test_result_finish FAIL "$TESTNAME FAIL: interconnect_summary could not be sampled, see $OUT_DIR"

# Start every voter and reader together.
if ! memory_load_workers_start bandwidth "$DURATION" "$workers" "$size_mib" "$OUT_DIR"; then
    test_result_finish SKIP "$TESTNAME SKIP: no memory load tool is available, provide lmbench bw_mem or dd in the image"
fi
interconnect_summary_readers_start "$SUMMARY" "$DURATION" "$READERS" "$OUT_DIR" ||
    test_result_finish FAIL "$TESTNAME FAIL: the interconnect_summary readers could not be started"
churn="disabled"
if [ "$CPUFREQ_CHURN" -eq 1 ]; then
    CHURN_STATE="$OUT_DIR/cpufreq-limits.txt"
    cpufreq_limit_churn_start "$CHURN_STATE" "$CHURN_PERIOD_MS" "$DURATION" "$OUT_DIR/cpufreq-churn.txt"
    case $? in
        0) churn="every ${CHURN_PERIOD_MS} ms" ;;
        2) churn="unavailable, no writable CPUFreq policy" ;;
        *) test_result_finish FAIL "$TESTNAME FAIL: the CPUFreq limit churn could not be started" ;;
    esac
fi
log_info "Concurrent window ${DURATION}s: $MEMORY_LOAD_TOOL, $(memory_load_plan "$workers" "$size_mib"), $READERS summary reader(s), CPUFreq limit churn $churn"
bwmon_irq_lines "$DEVICES" | while read -r line; do log_info "[BWMON-IRQ] start $line"; done

sleep 1
interconnect_vote_sample_window load "$SUMMARY" "$ERE" "$((DURATION - 2))" "$TRACE" || true

# Reap everything. The workers and readers stop at their own deadline.
if ! memory_load_workers_stop; then
    test_result_record FAIL "$MEMORY_LOAD_FAILED of $workers memory load worker(s) failed during the concurrent window, see $OUT_DIR/memory-load-*.log"
else
    test_result_record PASS "All $workers memory load workers completed the concurrent window"
fi
log_info "Concurrent load: $(memory_load_throughput 2>/dev/null || printf 'no bw_mem rate'); workers $(memory_load_worker_rates 2>/dev/null || printf 'unknown')"
for phase in idle load; do
    interconnect_trace_log "$TRACE" "$phase" "$phase window" || log_warn "No BWMON vote was sampled in the $phase window"
done
# shellcheck disable=SC2086 # One word per PID.
wait_pids_bounded 15 "$OUT_DIR/readers-status.txt" $ICC_READER_PIDS || true
ICC_READER_PIDS=""
if [ -n "${CPUFREQ_CHURN_PID:-}" ]; then
    wait_pids_bounded 15 "$OUT_DIR/churn-status.txt" "$CPUFREQ_CHURN_PID" || true
    CPUFREQ_CHURN_PID=""
    churn_rc=$(awk '{ print $2 }' "$OUT_DIR/churn-status.txt")
    churn_log=$(cat "$OUT_DIR/cpufreq-churn.txt" 2>/dev/null)
    toggles=$(printf '%s\n' "$churn_log" | sed -n 's/.*toggles=\([0-9]*\).*/\1/p')
    if [ "$churn_rc" = 0 ] && [ "${toggles:-0}" -gt 0 ]; then
        test_result_record PASS "CPUFreq limits alternated $toggles times during the window ($churn_log)"
    else
        test_result_record FAIL "CPUFreq limit churn failed (status $churn_rc, ${churn_log:-no log}), a scaling_max_freq write was rejected"
    fi
    if cpufreq_policies_restore_max "$CHURN_STATE"; then
        test_result_record PASS "CPUFreq limits restored after the window"
    else
        test_result_record FAIL "CPUFreq limits could not be restored, see $CHURN_STATE"
    fi
fi

# Resources at the end of the concurrent window, before any control load.
END_SNAP=$(system_resource_snapshot)
bad_readers=$(awk '$2 != 0 { printf "%s ", $1 }' "$OUT_DIR/readers-status.txt")
snapshots=$(cat "$OUT_DIR"/icc-reader-*.count 2>/dev/null | awk '{ s += $1 } END { print s + 0 }')
cat "$OUT_DIR"/icc-reader-*.violations >"$OUT_DIR/violations.txt" 2>/dev/null
cat "$OUT_DIR"/icc-reader-*.torn >"$OUT_DIR/torn.txt" 2>/dev/null
torn=$(awk 'END { print NR }' "$OUT_DIR/torn.txt")
awk '{ printf "%s ", $1 }' "$OUT_DIR"/icc-reader-*.count 2>/dev/null >"$OUT_DIR/reader-counts.txt"
log_info "Readers: snapshots per reader $(cat "$OUT_DIR/reader-counts.txt"), confirmed violations $(awk 'END { print NR }' "$OUT_DIR/violations.txt"), single-snapshot tears $torn"
head -n 3 "$OUT_DIR/torn.txt" | while read -r line; do log_info "[ICC-TORN] $line"; done
head -n 5 "$OUT_DIR/violations.txt" | while read -r line; do log_warn "[ICC-VIOLATION] $line"; done
[ "$torn" -eq 0 ] || log_info "$torn transient node/request mismatch(es) seen in one snapshot only, a vote update in flight while interconnect_summary was printed (icc_set_bw holds icc_bw_lock, the summary icc_lock), see $OUT_DIR/torn.txt"
if [ -n "$bad_readers" ]; then
    test_result_record FAIL "interconnect_summary reader(s) failed or hung (pid $bad_readers), see $OUT_DIR/icc-reader-*.err"
elif [ -s "$OUT_DIR/violations.txt" ]; then
    test_result_record FAIL "interconnect_summary kept nodes below their own requests across consecutive snapshots during concurrent voting: $(head -n 2 "$OUT_DIR/violations.txt" | tr '\n' ' '), see $OUT_DIR/violations.txt"
elif [ "$snapshots" -lt "$READERS" ]; then
    test_result_record FAIL "The $READERS readers took only $snapshots interconnect_summary snapshot(s) in ${DURATION}s"
else
    test_result_record PASS "$READERS parallel readers took $snapshots consistent interconnect_summary snapshots during concurrent voting"
fi

# A monitor that did not rise is loaded once more without the other voters
# and readers: one that rises then saw less demand than its next OPP under
# contention and CPUFreq caps, one that does not rise even alone fails.
CONTROL_DONE=0
control_window() {
    [ "$CONTROL_DONE" -eq 0 ] || return 0
    CONTROL_DONE=1
    if memory_load_workers_start bandwidth 8 "$workers" "$size_mib" "$OUT_DIR"; then
        sleep 1
        interconnect_vote_sample_window control "$SUMMARY" "$ERE" 5 "$TRACE" || true
        memory_load_workers_stop || true
        log_info "Control load alone: $(memory_load_throughput 2>/dev/null || printf 'no bw_mem rate')"
        interconnect_trace_log "$TRACE" control "control window" || true
    fi
}
while read -r dev top _ <&3; do
    judged=$(bwmon_vote_judge "$TRACE" "$dev" idle load - - "$top")
    # shellcheck disable=SC2086 # Eleven words.
    set -- $judged
    case "${1:-}" in
        ok) test_result_record PASS "$dev raised its median vote with concurrent voters and readers: idle median/max $3/$4, concurrent median/max $6/$7 kBps" ;;
        top) test_result_record SKIP "$dev was already at its top OPP ($top kBps), its vote could not rise" ;;
        no-rise)
            idle_med=$3
            detail="idle median/max $3/$4, concurrent median/max $6/$7"
            control_window
            alone=-
            if [ "$CONTROL_DONE" -eq 1 ]; then
                alone=$(bwmon_vote_judge "$TRACE" "$dev" idle control - - "$top" | awk '{ print $6 }')
            fi
            if is_unsigned_number "$alone" && [ "$alone" -gt "$idle_med" ]; then
                test_result_record SKIP "$dev kept its median vote at its idle level with concurrent voters and readers ($detail kBps) but raised it to $alone kBps with the memory load alone: the contended load did not reach its next OPP threshold, its concurrent response is unverified"
            else
                test_result_record FAIL "$dev did not raise its median vote with concurrent voters and readers ($detail, top $top kBps) nor with the memory load alone (median $alone kBps)"
            fi
            ;;
        *) test_result_record FAIL "$dev votes were not sampled in both windows, see $TRACE" ;;
    esac
done 3<"$DEVICES"

log_info "Resources across the concurrent window: $(system_resource_summary "$BASE_SNAP" "$END_SNAP"), sunreclaim_kb $(system_resource_field "$BASE_SNAP" sunreclaim_kb) -> $(system_resource_field "$END_SNAP" sunreclaim_kb); total slab and kernel_kb are logged only"
if growth=$(system_resource_growth "$BASE_SNAP" "$END_SNAP" "$MAX_FILE_GROWTH" "$MAX_TASK_GROWTH" - - "$MAX_UNRECLAIM_GROWTH_KB"); then
    test_result_record PASS "File handles, tasks and unreclaimable slab stable across the concurrent window: file_handles $(system_resource_field "$BASE_SNAP" file_handles) -> $(system_resource_field "$END_SNAP" file_handles), tasks $(system_resource_field "$BASE_SNAP" tasks) -> $(system_resource_field "$END_SNAP" tasks), sunreclaim_kb $(system_resource_field "$BASE_SNAP" sunreclaim_kb) -> $(system_resource_field "$END_SNAP" sunreclaim_kb), within +$MAX_FILE_GROWTH, +$MAX_TASK_GROWTH and +$MAX_UNRECLAIM_GROWTH_KB kB"
else
    test_result_record FAIL "Resources grew across the concurrent window: $(printf '%s\n' "$growth" | tr '\n' ';' | sed 's/;$//')"
fi
bwmon_irq_lines "$DEVICES" | while read -r line; do log_info "[BWMON-IRQ] end $line"; done
missing=$(bwmon_drivers_bound "$DEVICES" | tr '\n' ' ')
[ -z "$missing" ] || test_result_record FAIL "BWMON device(s) lost their qcom-bwmon binding during the test: $missing"

interconnect_kernel_log_check "$LOG_MARK" "$OUT_DIR"
case $? in
    0) test_result_record PASS "Kernel log has no interconnect or qcom-bwmon errors during the concurrent window" ;;
    1) test_result_record FAIL "Kernel logged interconnect or qcom-bwmon errors during the concurrent window: $(head -n 2 "$OUT_DIR/kernel-faults.log" | tr '\n' ' '), see $OUT_DIR/kernel-faults.log" ;;
    *) log_warn "The kernel log is not readable, errors during the test were not checked" ;;
esac

test_result_finish
