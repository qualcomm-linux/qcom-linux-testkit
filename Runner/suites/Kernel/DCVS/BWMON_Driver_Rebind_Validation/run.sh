#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the qcom-bwmon unbind and bind lifecycle of every Qualcomm
# bandwidth monitor, repeated CYCLES times: unbinding releases the monitor's
# interconnect request and its interrupt while the other monitors keep
# voting, a second unbind and a bind of an unknown device are rejected
# without changing state, and a rebound monitor votes an OPP of its table
# again at idle, raises its median vote under memory load and returns to its
# settled idle vote after the load. Disruptive: the memory bandwidth of an
# unbound monitor's path is left to the other voters.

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

TESTNAME="BWMON_Driver_Rebind_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CYCLES=3
SETTLE_SECONDS=3
LOAD_SECONDS=4
# Leak gates. File handles and tasks are exact counts and unreclaimable
# slab (SUnreclaim) moves little with other kernel users: their growth from
# the start to the end is limited. Total slab holds the reclaimable dentry
# and inode caches the memory load moves, so it is logged only.
# Kernel-held memory (kernel_kb), derived system-wide, moves by tens of MB
# between two snapshots, so it and SUnreclaim are sampled after every cycle
# and judged on their trend (system_resource_trend_growth), over all cycles
# and over the cycles of every monitor, so a leak in one monitor's bind
# path shows even when the other monitors hold: the trend fails only when
# both the median and the trimmed mean of the per-cycle increments, scaled
# over those cycles, exceed MAX_KERNEL_GROWTH_KB or MAX_UNRECLAIM_TREND_KB.
# A single low or high snapshot changes at most two increments, one up and
# one down, and raises neither statistic. MAX_UNRECLAIM_TREND_KB is above
# the +60 to +2336 kB SUnreclaim grew over 3 to 12 rebind cycles on healthy
# boards (iq-x7181-evk: 117236 -> 119572 kB over 12 cycles), so a steady
# 195 kB per cycle there stays within it; it catches about 500 kB kept by
# every one of 9 cycles, or 1.4 MB by every cycle of one monitor.
MAX_FILE_GROWTH=256
MAX_TASK_GROWTH=64
MAX_UNRECLAIM_GROWTH_KB=8192
MAX_UNRECLAIM_TREND_KB=4096
MAX_KERNEL_GROWTH_KB=16384
DRIVER_DIR=/sys/bus/platform/drivers/qcom-bwmon

usage() {
    cat <<EOF
Usage: $0 [options]

  --cycles N           Unbind and bind cycles per monitor (default $CYCLES)
  --settle-seconds N   Time a rebound monitor has to vote again (default $SETTLE_SECONDS)
  --load-seconds N     Memory load window after each bind (default $LOAD_SECONDS)
EOF
}

# parse_args <arguments...>
# Set the options above from the command line; exits 2 on an invalid option.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --cycles|--settle-seconds|--load-seconds)
                [ "$#" -ge 2 ] || {
                    usage >&2
                    exit 2
                }
                case "$1" in
                    --cycles) CYCLES=$2 ;;
                    --settle-seconds) SETTLE_SECONDS=$2 ;;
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

# rebind_all
# Binds every monitor of the device list that is not bound to qcom-bwmon.
# Returns 1 when one stays unbound.
# shellcheck disable=SC2317
rebind_all() {
    [ -s "${DEVICES:-}" ] || return 0
    bwmon_drivers_bound "$DEVICES" >"$OUT_DIR/unbound.txt" && return 0
    while read -r rb_dev; do
        printf '%s\n' "$rb_dev" >"$DRIVER_DIR/bind" 2>/dev/null || true
    done <"$OUT_DIR/unbound.txt"
    bwmon_drivers_bound "$DEVICES" >/dev/null
}

# cleanup
# Stops the memory load and rebinds any monitor this run left unbound.
# shellcheck disable=SC2317
cleanup() {
    memory_load_workers_stop >/dev/null 2>&1 || true
    if ! rebind_all; then
        test_result_record FAIL "Cleanup could not rebind $(tr '\n' ' ' <"$OUT_DIR/unbound.txt" 2>/dev/null)to qcom-bwmon through $DRIVER_DIR/bind"
        return 1
    fi
    return 0
}
# test_result_finalize runs the cleanup before it writes the result, so a
# monitor left unbound fails the test with its name.
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap '[ "${TEST_RESULT_CLEANUP_DONE:-0}" -eq 1 ] || cleanup' 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM

for value in "$CYCLES" "$SETTLE_SECONDS" "$LOAD_SECONDS"; do
    case "$value" in
        ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME FAIL: --cycles, --settle-seconds and --load-seconds must be positive integers, got '$value'" ;;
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
if [ ! -w "$DRIVER_DIR/unbind" ] || [ ! -w "$DRIVER_DIR/bind" ]; then
    test_result_finish SKIP "$TESTNAME SKIP: $DRIVER_DIR/bind and unbind are not writable, run as root with sysfs mounted read-write"
fi
if ! icc_dir=$(interconnect_debugfs_dir); then
    test_result_finish SKIP "$TESTNAME SKIP: /sys/kernel/debug/interconnect/interconnect_summary is not readable, mount debugfs on /sys/kernel/debug (CONFIG_DEBUG_FS, CONFIG_INTERCONNECT) to read the BWMON votes"
fi
SUMMARY="$icc_dir/interconnect_summary"
ALL_ERE=$(bwmon_consumer_ere "$DEVICES")
IDLE_MEDIANS="$OUT_DIR/idle-medians.txt"
: >"$IDLE_MEDIANS"

while read -r dev _ node; do
    bwmon_opp_peaks "$node" >"$OUT_DIR/opp-$dev.txt" 2>/dev/null || :
done <"$DEVICES"

workers=$(get_online_cpus 2>/dev/null | awk 'END { print NR }')
[ "${workers:-0}" -gt 0 ] || workers=1
size_mib=$(memory_load_size_mib "$workers" 64) || size_mib=16
log_info "Memory load per cycle: $(memory_load_plan "$workers" "$size_mib")"
bwmon_irq_lines "$DEVICES" | while read -r line; do log_info "[BWMON-IRQ] start $line"; done
BASE_SNAP=$(system_resource_snapshot)
# "<cycles done> <snapshot>" after every completed cycle, for the trend,
# and per monitor in resources-<device>.log from before its first cycle.
RESOURCES="$OUT_DIR/resources.log"
printf '0 %s\n' "$BASE_SNAP" >"$RESOURCES"
done_cycles=0
LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
fail_cycles=0

# Negative path: binding a device name that does not exist is rejected.
if printf '%s\n' "bwmon-no-such-device.0" >"$DRIVER_DIR/bind" 2>/dev/null; then
    test_result_record FAIL "Binding a nonexistent device through $DRIVER_DIR/bind was accepted"
else
    test_result_record PASS "Binding a nonexistent device through $DRIVER_DIR/bind is rejected"
fi

# The loop reads the device list on fd 3 and the awk below reads it again; nothing writes it.
# shellcheck disable=SC2094
while read -r dev top node <&3; do
    dev_ere=$(printf '%s\n' "$dev" | sed 's/\./\\./g')
    others=$(awk -v d="$dev" '$1 != d { gsub(/\./, "\\.", $1); printf "%s%s", s, $1; s = "|" }' "$DEVICES")
    lowest=$(head -n 1 "$OUT_DIR/opp-$dev.txt" 2>/dev/null)
    llcc=-
    ! bwmon_is_llcc "$node" || llcc=any
    TRACE="$OUT_DIR/votes-$dev.txt"
    : >"$TRACE"
    printf '0 %s\n' "$(system_resource_snapshot)" >"$OUT_DIR/resources-$dev.log"
    cycle=1
    while [ "$cycle" -le "$CYCLES" ]; do
        tag="$dev cycle $cycle/$CYCLES"
        reason=""
        if ! printf '%s\n' "$dev" >"$DRIVER_DIR/unbind" 2>"$OUT_DIR/unbind.err"; then
            reason="unbind was rejected: $(cat "$OUT_DIR/unbind.err")"
        elif [ -e "/sys/bus/platform/devices/$dev/driver" ]; then
            reason="the device is still bound after unbind"
        fi
        if [ -z "$reason" ]; then
            cat "$SUMMARY" >"$OUT_DIR/summary-unbound.txt" 2>/dev/null
            # Releasing the OPP table puts its interconnect path, which drops the request.
            if interconnect_summary_consumer_rows "$OUT_DIR/summary-unbound.txt" "$dev_ere" >"$OUT_DIR/left-rows.txt"; then
                reason="its interconnect request is still listed after unbind: $(head -n 1 "$OUT_DIR/left-rows.txt")"
            elif grep -E '^ *[0-9]+:' /proc/interrupts 2>/dev/null | grep -qF "$dev"; then
                reason="its interrupt is still registered after unbind: $(grep -F "$dev" /proc/interrupts | head -n 1 | tr -s ' ')"
            elif printf '%s\n' "$dev" >"$DRIVER_DIR/unbind" 2>/dev/null; then
                reason="a second unbind of the unbound device was accepted"
            elif [ -n "$others" ] && ! interconnect_summary_consumer_rows "$OUT_DIR/summary-unbound.txt" "$others" >/dev/null; then
                reason="the other monitors' requests disappeared while it was unbound"
            fi
        fi
        if [ -z "$reason" ]; then
            if ! printf '%s\n' "$dev" >"$DRIVER_DIR/bind" 2>"$OUT_DIR/bind.err"; then
                reason="bind was rejected: $(cat "$OUT_DIR/bind.err")"
            elif [ "$(readlink "/sys/bus/platform/devices/$dev/driver" 2>/dev/null | sed 's#.*/##')" != qcom-bwmon ]; then
                reason="the device is not bound to qcom-bwmon after bind"
            fi
        fi
        if [ -z "$reason" ]; then
            # bwmon_start() votes nothing; the first idle interrupt votes the lowest OPP.
            voted=""
            end=$(($(get_monotonic_seconds) + SETTLE_SECONDS))
            while [ "$(get_monotonic_seconds)" -le "$end" ]; do
                voted=$(interconnect_summary_consumer_peaks "$SUMMARY" "$dev_ere" 2>/dev/null | awk '{ print $2 }')
                [ -n "$voted" ] && [ "$voted" -gt 0 ] && break
                sleep 0.2 2>/dev/null || sleep 1
            done
            if [ -z "$voted" ]; then
                reason="the rebound monitor has no interconnect request after ${SETTLE_SECONDS}s"
            elif [ "$voted" -eq 0 ]; then
                reason="the rebound monitor still votes 0 kBps after ${SETTLE_SECONDS}s, it never voted an OPP"
            elif [ -s "$OUT_DIR/opp-$dev.txt" ] && ! grep -qx "$voted" "$OUT_DIR/opp-$dev.txt"; then
                reason="the rebound monitor votes $voted kBps, not an OPP of its table"
            fi
        fi
        if [ -z "$reason" ]; then
            # The idle and post-load windows are traced densely: the
            # post-load vote is judged against the idle medians, and
            # bwmon_hold_detail needs at least 10 samples over the last
            # second, half the window for --settle-seconds 1, to tell a held
            # vote from a fall.
            post_hold_ms=$(bwmon_hold_min_span_ms "$((SETTLE_SECONDS * 1000))")
            t0=$(get_clock_ns) || t0=0
            interconnect_vote_trace "idle$cycle" "$SUMMARY" "$dev_ere" "$t0" 2000 "$TRACE" || true
            if memory_load_workers_start bandwidth "$((LOAD_SECONDS + 3))" "$workers" "$size_mib" "$OUT_DIR"; then
                sleep 1
                interconnect_vote_sample_window "load$cycle" "$SUMMARY" "$dev_ere" "$LOAD_SECONDS" "$TRACE" || true
                memory_load_workers_stop || reason="$MEMORY_LOAD_FAILED memory load worker(s) failed"
                t0=$(get_clock_ns) || t0=0
                interconnect_vote_trace "post$cycle" "$SUMMARY" "$dev_ere" "$t0" "$((SETTLE_SECONDS * 1000))" "$TRACE" || true
                log_info "$tag load: $(memory_load_throughput 2>/dev/null || printf 'no bw_mem rate'), ${MEMORY_LOAD_LEFTOVER:-0} forked process(es) needed KILL"
                for phase in idle load post; do
                    interconnect_trace_log "$TRACE" "$phase$cycle" "$tag $phase" || log_warn "$tag: no $phase sample"
                done
                keyed_samples_stats "$TRACE" "idle$cycle" 2>/dev/null | awk -v d="$dev" '$1 == d { print $1, $4 }' >>"$IDLE_MEDIANS"
                # The settled idle vote: the highest idle median of this monitor's cycles.
                ref=$(bwmon_idle_reference "$IDLE_MEDIANS" "$dev" highest) || ref=-
                judged=$(bwmon_vote_judge "$TRACE" "$dev" "idle$cycle" "load$cycle" "post$cycle" "$ref" "$top" "$llcc")
                # shellcheck disable=SC2086 # Eleven words.
                set -- $judged
                load_med=${6:-}
                post_min=${8:-}
                if [ -z "$reason" ]; then
                    case "${1:-}" in
                        unsampled) reason="the rebound monitor's votes were not sampled in every window" ;;
                        no-rise) reason="the rebound monitor did not raise its median vote under load above the higher of its idle median and its settled idle vote (idle median/max $3/$4, settled ${11}, load median $6, top $top kBps)" ;;
                        no-fall) reason="the rebound monitor did not return to its settled idle vote ${11} kBps within ${SETTLE_SECONDS}s of the load: after the load min/median $8/$9 kBps from a loaded median of $6 kBps, $(bwmon_hold_detail "$TRACE" "post$cycle" "$dev" 10 "$post_hold_ms")" ;;
                        ambient) log_info "$tag: an LLCC monitor, its vote fell from the loaded median $6 to $9 kBps, above its settled idle vote ${11} kBps: the ambient traffic of the other DDR masters" ;;
                    esac
                fi
            else
                test_result_finish SKIP "$TESTNAME SKIP: no memory load tool is available, provide lmbench bw_mem or dd in the image"
            fi
        fi
        if [ -n "$reason" ]; then
            test_result_record FAIL "$tag: $reason"
            fail_cycles=$((fail_cycles + 1))
            rebind_all || test_result_finish FAIL "$TESTNAME FAIL: $dev could not be rebound after a failed cycle, $(tr '\n' ' ' <"$OUT_DIR/unbound.txt")"
            break
        fi
        log_info "[BWMON-REBIND] $tag: request released, interrupt freed, rebound with vote $voted kBps (lowest OPP ${lowest:-?}), load median ${load_med:-?} kBps, after the load min ${post_min:-?} kBps, settled idle ${ref:-?} kBps"
        done_cycles=$((done_cycles + 1))
        snap=$(system_resource_snapshot)
        printf '%s %s\n' "$done_cycles" "$snap" >>"$RESOURCES"
        printf '%s %s\n' "$cycle" "$snap" >>"$OUT_DIR/resources-$dev.log"
        cycle=$((cycle + 1))
    done
    [ "$cycle" -gt "$CYCLES" ] && test_result_record PASS "$dev passed $CYCLES unbind and bind cycles: request and interrupt released, second unbind rejected, OPP vote, load rise and return to the settled idle vote after each bind"
done 3<"$DEVICES"

END_SNAP=$(system_resource_snapshot)
log_info "Resources across the rebind cycles: $(system_resource_summary "$BASE_SNAP" "$END_SNAP"), sunreclaim_kb $(system_resource_field "$BASE_SNAP" sunreclaim_kb) -> $(system_resource_field "$END_SNAP" sunreclaim_kb); per cycle, cycle:kB, kernel_kb $(system_resource_series_field "$RESOURCES" kernel_kb), sunreclaim_kb $(system_resource_series_field "$RESOURCES" sunreclaim_kb)"
if growth=$(system_resource_growth "$BASE_SNAP" "$END_SNAP" "$MAX_FILE_GROWTH" "$MAX_TASK_GROWTH" - - "$MAX_UNRECLAIM_GROWTH_KB"); then
    test_result_record PASS "File handles, tasks and unreclaimable slab stable across the rebind cycles: file_handles $(system_resource_field "$BASE_SNAP" file_handles) -> $(system_resource_field "$END_SNAP" file_handles), tasks $(system_resource_field "$BASE_SNAP" tasks) -> $(system_resource_field "$END_SNAP" tasks), sunreclaim_kb $(system_resource_field "$BASE_SNAP" sunreclaim_kb) -> $(system_resource_field "$END_SNAP" sunreclaim_kb), within +$MAX_FILE_GROWTH, +$MAX_TASK_GROWTH and +$MAX_UNRECLAIM_GROWTH_KB kB"
else
    test_result_record FAIL "Resources grew across the rebind cycles: $(printf '%s\n' "$growth" | tr '\n' ';' | sed 's/;$//'), see $RESOURCES"
fi
# The trend over all cycles, then over the cycles of every monitor.
for counter in kernel_kb sunreclaim_kb; do
    limit=$MAX_KERNEL_GROWTH_KB
    label="Kernel-held memory"
    if [ "$counter" = sunreclaim_kb ]; then
        limit=$MAX_UNRECLAIM_TREND_KB
        label="Unreclaimable slab"
    fi
    trend=$(system_resource_trend_growth "$counter" "$RESOURCES" "$limit" cycle)
    case $? in
        0) test_result_record PASS "$label has no steady growth across the rebind cycles: $counter $trend, not both above +$limit kB" ;;
        1) test_result_record FAIL "$label grew steadily across the rebind cycles: $counter $trend, both above +$limit kB, cycle:kB $(system_resource_series_field "$RESOURCES" "$counter"): a bind or unbind may leak, see $RESOURCES" ;;
        *) test_result_record SKIP "$label growth across the rebind cycles is not judged: fewer than 2 increments with a readable $counter among the $((done_cycles + 1)) samples of $RESOURCES, raise --cycles" ;;
    esac
    within=""
    while read -r dev _; do
        series="$OUT_DIR/resources-$dev.log"
        trend=$(system_resource_trend_growth "$counter" "$series" "$limit" cycle)
        case $? in
            0) within="$within $dev" ;;
            1) test_result_record FAIL "$label grew steadily across the rebind cycles of $dev: $counter $trend, both above +$limit kB, cycle:kB $(system_resource_series_field "$series" "$counter"): its bind or unbind may leak, see $series" ;;
            *) log_info "$label growth across the rebind cycles of $dev is not judged: fewer than 2 increments with a readable $counter in $series" ;;
        esac
    done <"$DEVICES"
    [ -z "$within" ] || log_info "$label has no steady growth across the rebind cycles of:$within (not both statistics above +$limit kB)"
done
missing=$(bwmon_drivers_bound "$DEVICES" | tr '\n' ' ')
[ -z "$missing" ] || test_result_record FAIL "BWMON device(s) are not bound to qcom-bwmon at the end: $missing"
bwmon_irq_lines "$DEVICES" | while read -r line; do log_info "[BWMON-IRQ] end $line"; done
log_info "Monitors at the end: $(interconnect_summary_consumer_peaks "$SUMMARY" "$ALL_ERE" 2>/dev/null | tr '\n' ' ')"

interconnect_kernel_log_check "$LOG_MARK" "$OUT_DIR"
case $? in
    0) test_result_record PASS "Kernel log has no interconnect or qcom-bwmon errors during the rebind cycles" ;;
    1) test_result_record FAIL "Kernel logged interconnect or qcom-bwmon errors during the rebind cycles: $(head -n 2 "$OUT_DIR/kernel-faults.log" | tr '\n' ' '), see $OUT_DIR/kernel-faults.log" ;;
    *) log_warn "The kernel log is not readable, errors during the test were not checked" ;;
esac

test_result_finish
