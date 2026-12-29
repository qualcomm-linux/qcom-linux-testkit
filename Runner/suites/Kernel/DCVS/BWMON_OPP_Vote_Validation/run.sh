#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the interconnect votes of every Qualcomm bandwidth monitor
# (qcom-bwmon, drivers/soc/qcom/icc-bwmon.c) against independent sources over
# an idle, a memory load and a recovery window: every vote is an
# opp-peak-kBps of the monitor's device-tree OPP table, never 0, the same on
# every node of its path, and the votes only change when the monitor
# interrupts fire.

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

TESTNAME="BWMON_OPP_Vote_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
IDLE_SECONDS=3
LOAD_SECONDS=6

usage() {
    cat <<EOF
Usage: $0 [options]

  --idle-seconds N   Idle and recovery sampling windows in seconds (default $IDLE_SECONDS)
  --load-seconds N   Memory load sampling window in seconds, at least 2 (default $LOAD_SECONDS)
EOF
}

# parse_args <arguments...>
# Set the options above from the command line; exits 2 on an invalid option.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --idle-seconds|--load-seconds)
                [ "$#" -ge 2 ] || {
                    usage >&2
                    exit 2
                }
                case "$1" in
                    --idle-seconds) IDLE_SECONDS=$2 ;;
                    *) LOAD_SECONDS=$2 ;;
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

case "$IDLE_SECONDS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME FAIL: --idle-seconds must be a positive integer, got '$IDLE_SECONDS'" ;;
esac
case "$LOAD_SECONDS" in
    ''|*[!0-9]*|[01]) test_result_finish FAIL "$TESTNAME FAIL: --load-seconds must be an integer of at least 2, got '$LOAD_SECONDS'" ;;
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
    printf '%s\n' "$problems" | while read -r node reason; do
        log_fail "BWMON node $node $reason"
    done
    test_result_record FAIL "$(printf '%s\n' "$problems" | awk 'END { print NR }') BWMON node(s) are not bound to qcom-bwmon: $(printf '%s\n' "$problems" | head -n 1)"
fi
[ -s "$DEVICES" ] || test_result_finish FAIL "$TESTNAME FAIL: no device is bound to qcom-bwmon although the device tree enables $(awk 'END { print NR }' "$OUT_DIR/bwmon_nodes.txt") BWMON node(s)"

if ! icc_dir=$(interconnect_debugfs_dir); then
    test_result_finish SKIP "$TESTNAME SKIP: /sys/kernel/debug/interconnect/interconnect_summary is not readable, mount debugfs on /sys/kernel/debug (CONFIG_DEBUG_FS, CONFIG_INTERCONNECT) to read the BWMON votes"
fi
SUMMARY="$icc_dir/interconnect_summary"
ERE=$(bwmon_consumer_ere "$DEVICES")
TRACE="$OUT_DIR/votes.txt"
: >"$TRACE"

# The OPP table of each monitor, from the device tree, is the independent
# source of the votes it may make.
while read -r dev top node; do
    if bwmon_opp_peaks "$node" >"$OUT_DIR/opp-$dev.txt" && [ -s "$OUT_DIR/opp-$dev.txt" ]; then
        log_info "[BWMON] device=$dev node=$node opp_peaks_kBps=$(tr '\n' ' ' <"$OUT_DIR/opp-$dev.txt")"
    else
        test_result_record FAIL "$dev has no readable opp-peak-kBps in the OPP table of $node, although qcom-bwmon needs one to probe"
    fi
done <"$DEVICES"

LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
IRQ_BEFORE=$(bwmon_irq_total "$DEVICES")
bwmon_irq_lines "$DEVICES" | while read -r line; do log_info "[BWMON-IRQ] start $line"; done
ICC_TRACE_KEEP_RAW=1
export ICC_TRACE_KEEP_RAW

interconnect_vote_sample_window idle "$SUMMARY" "$ERE" "$IDLE_SECONDS" "$TRACE.idle" ||
    test_result_finish FAIL "$TESTNAME FAIL: interconnect_summary could not be sampled during the idle window, see $OUT_DIR"

workers=$(get_online_cpus 2>/dev/null | awk 'END { print NR }')
[ "${workers:-0}" -gt 0 ] || workers=1
size_mib=$(memory_load_size_mib "$workers" 64) || size_mib=16
if ! memory_load_workers_start bandwidth "$((LOAD_SECONDS + 5))" "$workers" "$size_mib" "$OUT_DIR"; then
    test_result_finish SKIP "$TESTNAME SKIP: no memory load tool is available, provide lmbench bw_mem or dd in the image"
fi
log_info "Memory load: $MEMORY_LOAD_TOOL, $(memory_load_plan "$workers" "$size_mib")"
interconnect_vote_sample_window load "$SUMMARY" "$ERE" "$LOAD_SECONDS" "$TRACE.load" ||
    test_result_record FAIL "interconnect_summary could not be sampled during the load window"
if ! memory_load_workers_stop; then
    test_result_record FAIL "$MEMORY_LOAD_FAILED of $workers memory load worker(s) failed, so the load did not run as intended, see $OUT_DIR/memory-load-*.log"
fi
log_info "Memory load result: $(memory_load_throughput 2>/dev/null || printf 'no bw_mem rate'); workers $(memory_load_worker_rates 2>/dev/null || printf 'unknown')"
interconnect_vote_sample_window post "$SUMMARY" "$ERE" "$IDLE_SECONDS" "$TRACE.post" ||
    test_result_record FAIL "interconnect_summary could not be sampled during the recovery window"
IRQ_AFTER=$(bwmon_irq_total "$DEVICES")
cat "$TRACE.idle" "$TRACE.load" "$TRACE.post" >"$TRACE" 2>/dev/null
cat "$TRACE.idle.raw" "$TRACE.load.raw" "$TRACE.post.raw" >"$OUT_DIR/summaries.txt" 2>/dev/null
rm -f "$TRACE.idle.raw" "$TRACE.load.raw" "$TRACE.post.raw"
log_info "Sampled $ICC_TRACE_POLLS interconnect_summary snapshots, BWMON interrupts $IRQ_BEFORE -> $IRQ_AFTER"
bwmon_irq_lines "$DEVICES" | while read -r line; do log_info "[BWMON-IRQ] end $line"; done
for phase in idle load post; do
    interconnect_trace_log "$TRACE" "$phase" "$phase window" || log_warn "No BWMON vote was sampled in the $phase window"
done

# Every vote is one of the monitor's OPP bandwidths, and never 0 once the
# driver has started: its first interrupt votes at least the lowest OPP.
changes_total=0
while read -r dev top node; do
    samples=$(awk -v d="$dev" '$2 == d { n++ } END { print n + 0 }' "$TRACE")
    if [ "$samples" -eq 0 ]; then
        test_result_record FAIL "$dev has no request row in interconnect_summary, its interconnect path is not attached, check its interconnects and operating-points-v2 DT properties"
        continue
    fi
    [ -s "$OUT_DIR/opp-$dev.txt" ] || continue
    bad=$(awk -v d="$dev" 'FNR == NR { ok[$1] = 1; next } $2 == d && !($3 in ok) { print $1 ":" $3 }' \
        "$OUT_DIR/opp-$dev.txt" "$TRACE" | sort -u | head -n 5 | tr '\n' ' ')
    lowest=$(head -n 1 "$OUT_DIR/opp-$dev.txt")
    if [ -n "$bad" ]; then
        test_result_record FAIL "$dev voted bandwidths outside its OPP table (phase:kBps $bad), the votes must be opp-peak-kBps values of $node: $(tr '\n' ' ' <"$OUT_DIR/opp-$dev.txt")"
    else
        test_result_record PASS "$dev made only OPP-table votes in $samples samples, lowest OPP $lowest kBps, top $top kBps"
    fi
    changes=$(awk -v d="$dev" '$2 == d { if (seen && $3 != last) n++; last = $3; seen = 1 } END { print n + 0 }' "$TRACE")
    changes_total=$((changes_total + changes))
    log_info "[BWMON] $dev vote changes seen: $changes"
done <"$DEVICES"

# One path request carries the same vote on every node of the path.
if split=$(interconnect_summary_consumer_split_votes "$OUT_DIR/summaries.txt" "$ERE"); then
    printf '%s\n' "$split" >"$OUT_DIR/split-votes.txt"
    test_result_record FAIL "A BWMON request carried different votes on the nodes of its path in consecutive snapshots: $(head -n 2 "$OUT_DIR/split-votes.txt" | tr '\n' ' '), see $OUT_DIR/split-votes.txt"
else
    test_result_record PASS "Every BWMON request carried one vote on all nodes of its path in every pair of consecutive snapshots"
fi

# Each vote change comes from the monitor interrupt thread, so the sampled
# changes, a lower bound, cannot exceed the interrupts counted meanwhile.
irq_delta=$((IRQ_AFTER - IRQ_BEFORE))
if [ "$IRQ_AFTER" -eq 0 ] && [ "$IRQ_BEFORE" -eq 0 ]; then
    test_result_record FAIL "No /proc/interrupts line names a bound BWMON device ($(awk '{ print $1 }' "$DEVICES" | tr '\n' ' ')), the monitor interrupts are not registered"
elif [ "$changes_total" -gt "$irq_delta" ]; then
    test_result_record FAIL "$changes_total BWMON vote changes were seen but the monitor interrupts only grew by $irq_delta, votes changed without a monitor interrupt"
elif [ "$changes_total" -gt 0 ]; then
    test_result_record PASS "$changes_total sampled BWMON vote changes against $irq_delta monitor interrupts"
else
    log_info "No BWMON vote change was sampled, the interrupt cross-check has nothing to compare"
fi

missing=$(bwmon_drivers_bound "$DEVICES" | tr '\n' ' ')
[ -z "$missing" ] || test_result_record FAIL "BWMON device(s) lost their qcom-bwmon binding during the test: $missing"

interconnect_kernel_log_check "$LOG_MARK" "$OUT_DIR"
case $? in
    0) test_result_record PASS "Kernel log has no interconnect or qcom-bwmon errors during the test" ;;
    1) test_result_record FAIL "Kernel logged interconnect or qcom-bwmon errors during the test: $(head -n 2 "$OUT_DIR/kernel-faults.log" | tr '\n' ' '), see $OUT_DIR/kernel-faults.log" ;;
    *) log_warn "The kernel log is not readable, errors during the test were not checked" ;;
esac

test_result_finish
