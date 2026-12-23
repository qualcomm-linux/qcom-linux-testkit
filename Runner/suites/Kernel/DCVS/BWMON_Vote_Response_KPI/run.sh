#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure how fast every Qualcomm bandwidth monitor (qcom-bwmon) moves its
# interconnect vote: the rise time from the start of a memory load on every
# CPU until the vote exceeds the idle maximum of that cycle (or reaches the
# load median when that is not above it), and the fall time from the stop
# request until it is back at its settled idle vote, the level most idle
# windows of the run sit at, over CYCLES cycles. The votes are polled from
# interconnect_summary as fast as the shell allows, so each time includes one
# poll period, which is reported with the time the load tool takes to stop.
# Optional goals turn a slow median into FAIL.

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

TESTNAME="BWMON_Vote_Response_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CYCLES=10
IDLE_MS=2000
RISE_MS=3000
FALL_MS=3000
MAX_RISE_MS=""
MAX_FALL_MS=""

usage() {
    cat <<EOF
Usage: $0 [options]

  --cycles N         Load cycles to measure (default $CYCLES)
  --idle-ms N        Idle trace before each load, sets the rise threshold (default $IDLE_MS)
  --rise-ms N        Trace window after the load starts (default $RISE_MS)
  --fall-ms N        Trace window after the load has stopped (default $FALL_MS)
  --max-rise-ms N    Optional goal for the median rise time of every monitor
  --max-fall-ms N    Optional goal for the median fall time of every monitor
EOF
}

# parse_args <arguments...>
# Set the options above from the command line; exits 2 on an invalid option.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --cycles|--idle-ms|--rise-ms|--fall-ms|--max-rise-ms|--max-fall-ms)
                [ "$#" -ge 2 ] || {
                    usage >&2
                    exit 2
                }
                case "$1" in
                    --cycles) CYCLES=$2 ;;
                    --idle-ms) IDLE_MS=$2 ;;
                    --rise-ms) RISE_MS=$2 ;;
                    --fall-ms) FALL_MS=$2 ;;
                    --max-rise-ms) MAX_RISE_MS=$2 ;;
                    *) MAX_FALL_MS=$2 ;;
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
# Stops the memory load workers and removes the trace instance this run started.
# shellcheck disable=SC2317
cleanup() {
    memory_load_workers_stop >/dev/null 2>&1 || true
    [ -z "${BWMON_TRACE_DIR:-}" ] || tracefs_instance_remove "$BWMON_TRACE_DIR" || true
    return 0
}
trap cleanup 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM

for value in "$CYCLES" "$IDLE_MS" "$RISE_MS" "$FALL_MS"; do
    case "$value" in
        ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME FAIL: --cycles, --idle-ms, --rise-ms and --fall-ms must be positive integers, got '$value'" ;;
    esac
done
for value in "$MAX_RISE_MS" "$MAX_FALL_MS"; do
    case "$value" in
        *[!0-9]*) test_result_finish FAIL "$TESTNAME FAIL: --max-rise-ms and --max-fall-ms must be integers, got '$value'" ;;
    esac
done

log_info "-------------------- Starting $TESTNAME --------------------"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort find readlink cat od tr date; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities (awk grep sed sort find readlink cat od tr date) are missing from the image"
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
TRACE="$OUT_DIR/trace.txt"
KPI="$OUT_DIR/kpi.tsv"
: >"$TRACE"
printf 'cycle\tdevice\tidle_median_kBps\tidle_max_kBps\tfall_target_kBps\tload_last_kBps\ttop_kBps\trise_ms\tfall_ms\tverdict\tsettled\trise_target_kBps\n' >"$KPI"

workers=$(get_online_cpus 2>/dev/null | awk 'END { print NR }')
[ "${workers:-0}" -gt 0 ] || workers=1
size_mib=$(memory_load_size_mib "$workers" 64) || size_mib=16
load_seconds=$(((RISE_MS + 999) / 1000 + 5))
# A held vote spans 1 s of the trailing window, or half of a shorter window.
rise_hold_ms=$(bwmon_hold_min_span_ms "$RISE_MS")
fall_hold_ms=$(bwmon_hold_min_span_ms "$FALL_MS")
idle_hold_ms=$(bwmon_hold_min_span_ms "$IDLE_MS")
resolution=$(clock_ns_resolution)
log_info "Workload: $(memory_load_plan "$workers" "$size_mib"), clock resolution $resolution, kernel $(uname -r)"
[ "$resolution" = ns ] || log_warn "date +%s%N is unavailable, the times are limited to the 10 ms resolution of /proc/uptime"
while read -r dev top node; do
    log_info "[BWMON] $dev top OPP $top kBps, OPPs $(bwmon_opp_peaks "$node" 2>/dev/null | tr '\n' ' ')"
done <"$DEVICES"
bwmon_irq_lines "$DEVICES" | while read -r line; do log_info "[BWMON-IRQ] start $line"; done
# The measured bandwidth behind every vote, when the tracepoint exists.
bwmon_trace_start "bwmon-kpi-$$"
case $? in
    0) log_info "Recording icc_bwmon:qcom_bwmon_update in $BWMON_TRACE_DIR for the measured bandwidth per phase" ;;
    2) log_info "The kernel has no icc_bwmon:qcom_bwmon_update event, the measured bandwidth is not logged" ;;
    *) log_info "tracefs instances are unavailable, the measured bandwidth is not logged" ;;
esac
LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
cat "$SUMMARY" >"$OUT_DIR/summary-start.txt" 2>/dev/null

cycle=1
while [ "$cycle" -le "$CYCLES" ]; do
    bwmon_trace_mark "idle$cycle"
    t0=$(get_clock_ns) || test_result_finish FAIL "$TESTNAME FAIL: no clock is readable for the timing"
    interconnect_vote_trace "idle$cycle" "$SUMMARY" "$ERE" "$t0" "$IDLE_MS" "$TRACE" ||
        test_result_finish FAIL "$TESTNAME FAIL: interconnect_summary could not be traced in cycle $cycle"
    psi_before=$(memory_pressure_stall_us 2>/dev/null || true)
    bwmon_trace_mark "rise$cycle"
    t0=$(get_clock_ns)
    if ! memory_load_workers_start bandwidth "$load_seconds" "$workers" "$size_mib" "$OUT_DIR"; then
        test_result_finish SKIP "$TESTNAME SKIP: no memory load tool is available, provide lmbench bw_mem or dd in the image"
    fi
    [ "$cycle" -gt 1 ] || log_info "Memory load tool: $MEMORY_LOAD_TOOL"
    interconnect_vote_trace "rise$cycle" "$SUMMARY" "$ERE" "$t0" "$RISE_MS" "$TRACE" || true

    bwmon_trace_mark "fall$cycle"
    t1=$(get_clock_ns)
    memory_load_workers_stop ||
        test_result_record FAIL "Cycle $cycle: $MEMORY_LOAD_FAILED memory load worker(s) failed, see $OUT_DIR/memory-load-*.log"
    stop_ms=$(($(get_clock_ns) / 1000000 - t1 / 1000000))
    psi_after=$(memory_pressure_stall_us 2>/dev/null || true)
    load_rate=$(memory_load_throughput 2>/dev/null) || load_rate="no bw_mem rate"
    stall="unknown"
    if [ -n "$psi_before" ] && [ -n "$psi_after" ]; then
        stall=$(printf '%s %s\n' "$psi_before" "$psi_after" | awk '{ printf "some %d ms full %d ms", ($3 - $1) / 1000, ($4 - $2) / 1000 }')
    fi
    printf '%s\n' "$stop_ms" >>"$OUT_DIR/stop-ms.txt"
    # Times count from the stop request, but the window lasts FALL_MS after
    # the workers are reaped: a monitor cannot fall while the load still runs,
    # and a stop that takes most of FALL_MS would leave too few samples to
    # tell a held vote from a fall that happened during the stop.
    interconnect_vote_trace "fall$cycle" "$SUMMARY" "$ERE" "$t1" "$((stop_ms + FALL_MS))" "$TRACE" || true

    log_info "Cycle $cycle/$CYCLES load: $load_rate; workers $(memory_load_worker_rates 2>/dev/null || printf 'unknown'); stop ${stop_ms} ms with ${MEMORY_LOAD_LEFTOVER:-0} forked process(es) needing KILL; memory stall during the load $stall"
    interconnect_trace_log "$TRACE" "idle$cycle" "cycle $cycle idle" || log_warn "Cycle $cycle: no idle sample"
    interconnect_trace_log "$TRACE" "rise$cycle" "cycle $cycle load" || log_warn "Cycle $cycle: no load sample"
    interconnect_trace_log "$TRACE" "fall$cycle" "cycle $cycle after stop" || log_warn "Cycle $cycle: no sample after the stop"

    cycle=$((cycle + 1))
done

# The settled idle vote of a monitor is the level most of its idle windows
# sit at (bwmon_idle_reference majority), so a vote held into a minority of
# the idle windows cannot define it. An idle window above it started from a
# held vote: its cycle still counts for the verdict, but its rise and fall
# times are left out of the statistics. A vote that never reaches the settled
# idle vote after the stop is a missed fall: a held vote (kernel#1732) when
# it did not change for at least the last second and 10 samples of the
# window, also after a partial fall, else a late fall. An LLCC monitor
# counts every DDR master, so after the load its vote returns to an ambient level that differs
# between idle windows; for LLCC monitors only, a missed fall is checked again
# against the highest idle median of the windows that followed a fall or in
# which the vote kept following that traffic: no unchanged run of 10 samples
# over 1 s (half a shorter --idle-ms), so a vote held from before
# (kernel#1732) cannot widen the band. A vote held unchanged to the end of
# the window stays a missed fall within the band when it is above the
# highest idle median of the windows after a fall.
while read -r dev top node; do
    : >"$OUT_DIR/idle-medians-$dev.txt"
    c=1
    while [ "$c" -le "$CYCLES" ]; do
        keyed_samples_stats "$TRACE" "idle$c" 2>/dev/null | awk -v d="$dev" '$1 == d { print $1, $4 }' >>"$OUT_DIR/idle-medians-$dev.txt"
        c=$((c + 1))
    done
    ref=$(bwmon_idle_reference "$OUT_DIR/idle-medians-$dev.txt" "$dev" majority) || ref=-
    : >"$OUT_DIR/judged-$dev.txt"
    c=1
    while [ "$c" -le "$CYCLES" ]; do
        printf '%s %s\n' "$c" "$(bwmon_vote_judge "$TRACE" "$dev" "idle$c" "rise$c" "fall$c" "$ref" "$top" -)" >>"$OUT_DIR/judged-$dev.txt"
        c=$((c + 1))
    done
    band=""
    if bwmon_is_llcc "$node"; then
        # Fields: cycle, verdict, idle min/median; one "<cycle> <median>
        # <why>" line for every idle window the band may come from.
        : >"$OUT_DIR/ambient-$dev.txt"
        prev=""
        while read -r c verdict _ imed _; do
            why=""
            if [ "$prev" = ok ]; then
                why="after a fall"
            elif run=$(keyed_samples_longest_run "$TRACE" "idle$c" "$dev"); then
                run_n=${run%% *}
                run_ms=$(printf '%s\n' "$run" | awk '{ print $2 }')
                if [ "$run_n" -lt 10 ] || [ "$run_ms" -lt "$idle_hold_ms" ]; then
                    why="following traffic, longest unchanged run ${run_ms} ms"
                fi
            fi
            prev=$verdict
            if [ -z "$why" ] || ! is_unsigned_number "$imed"; then
                continue
            fi
            printf '%s %s %s\n' "$c" "$imed" "$why" >>"$OUT_DIR/ambient-$dev.txt"
        done <"$OUT_DIR/judged-$dev.txt"
        band=$(awk '$2 + 0 > m + 0 { m = $2 } END { print m + 0 }' "$OUT_DIR/ambient-$dev.txt")
        [ "$band" -gt "$ref" ] 2>/dev/null || band=$ref
        # The part of the band an earlier fall reached: an after-stop vote
        # held unchanged at or below it is that ambient level, not a hold.
        fall_band=$(awk '$3 == "after" && $2 + 0 > m + 0 { m = $2 } END { print m + 0 }' "$OUT_DIR/ambient-$dev.txt")
        [ "$fall_band" -gt "$ref" ] 2>/dev/null || fall_band=$ref
        log_info "$dev is an LLCC monitor: settled idle vote $ref kBps, ambient band up to $band kBps (up to $fall_band kBps from the windows after a fall), the highest idle median of the windows after a fall or whose vote kept following traffic ($(awk '{ c = $1; m = $2; $1 = $2 = ""; sub(/^ +/, ""); printf "c%s %s %s; ", c, m, $0 }' "$OUT_DIR/ambient-$dev.txt"))"
        # A vote held unchanged to the end of the window above the levels
        # an earlier fall reached stays a missed fall within the band too:
        # only an idle window that kept following traffic put the band
        # there. A vote held at or below the level an earlier fall reached
        # is that steady ambient level.
        awk '{ print $1 }' "$OUT_DIR/judged-$dev.txt" | while read -r c; do
            if grep -q "^$c no-fall " "$OUT_DIR/judged-$dev.txt"; then
                line=$(bwmon_vote_judge "$TRACE" "$dev" "idle$c" "rise$c" "fall$c" "$ref" "$top" "$band")
                fall_last=$(interconnect_trace_last "$TRACE" "fall$c" 2>/dev/null | awk -v d="$dev" '$1 == d { print $2 }')
                if [ "${line%% *}" = ambient ] && { ! is_unsigned_number "$fall_last" || [ "$fall_last" -gt "$fall_band" ]; } && bwmon_hold_detail "$TRACE" "fall$c" "$dev" 10 "$fall_hold_ms" >/dev/null; then
                    grep "^$c " "$OUT_DIR/judged-$dev.txt"
                else
                    printf '%s %s\n' "$c" "$line"
                fi
            else
                grep "^$c " "$OUT_DIR/judged-$dev.txt"
            fi
        done >"$OUT_DIR/judged-$dev.tmp" && mv "$OUT_DIR/judged-$dev.tmp" "$OUT_DIR/judged-$dev.txt"
    fi
    log_info "$dev settled idle vote: $ref kBps, the lower median of its idle medians ($(awk '{ printf "%s ", $2 }' "$OUT_DIR/idle-medians-$dev.txt")kBps)"
    # One "<class> <cycle> <detail>" line per missed rise or held fall, for
    # the result line.
    : >"$OUT_DIR/missed-$dev.txt"
    # Fields: cycle, verdict, idle min/median/max, load min/median/max, after-stop min/median/max, ref.
    while read -r c verdict _ imed imax _ lmed _ amin amed _ _; do
        target=$ref
        [ "$verdict" != ambient ] || target=$band
        # An LLCC idle window is settled within its ambient band.
        settled=yes
        settle_max=${band:-$ref}
        if is_unsigned_number "$imed" && is_unsigned_number "$settle_max" && [ "$imed" -gt "$settle_max" ]; then
            settled=no
        fi
        load_last=$(interconnect_trace_last "$TRACE" "rise$c" 2>/dev/null | awk -v d="$dev" '$1 == d { print $2 }')
        # A missed fall is a held vote when the vote did not change for at
        # least the last second (half a --fall-ms below 2 s) and 10 samples
        # of the window; one that was still changing at the end, or too few
        # samples, is a late fall. A late fall is right-censored at its
        # window: ">stop_ms + FALL_MS".
        hold=""
        if [ "$verdict" = no-fall ]; then
            hold=$(bwmon_hold_detail "$TRACE" "fall$c" "$dev" 10 "$fall_hold_ms") || verdict=late
        fi
        # The rise edge: above the idle maximum, or at the load median when a
        # saturated load cannot exceed an idle maximum at the same OPP.
        rise_at=-
        if is_unsigned_number "$imax"; then
            rise_at=$((imax + 1))
            ! is_unsigned_number "$lmed" || [ "$lmed" -ge "$rise_at" ] || rise_at=$lmed
        fi
        rise=-
        fall=-
        case "$verdict" in
            top)
                rise=sat
                fall=sat
                ;;
            ok|ambient|no-fall|late)
                rise=$(keyed_samples_first_crossing "$TRACE" "rise$c" "$dev" ge "$rise_at") || rise=-
                case "$verdict" in
                    no-fall) ;;
                    late)
                        window=$(sed -n "${c}p" "$OUT_DIR/stop-ms.txt" 2>/dev/null)
                        is_unsigned_number "$window" || window=0
                        fall=">$((window + FALL_MS))"
                        ;;
                    *) fall=$(keyed_samples_first_crossing "$TRACE" "fall$c" "$dev" le "$target") || fall=- ;;
                esac
                ;;
        esac
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$c" "$dev" "$imed" "$imax" "$target" "${load_last:--}" "$top" "$rise" "$fall" "$verdict" "$settled" "$rise_at" >>"$KPI"
        from=""
        [ "$settled" = yes ] || from=" from an unsettled idle vote $imed kBps, above $settle_max kBps and held from before"
        # A missed rise: the load median did not exceed the reference, or no
        # sample reached the rise edge; say how the vote behaved under load.
        miss=""
        if [ "$verdict" = no-rise ]; then
            miss=$(bwmon_hold_detail "$TRACE" "rise$c" "$dev" 10 "$rise_hold_ms" "the load did not raise it") || :
            [ -n "$miss" ] || miss="no load sample"
            miss="load median $lmed kBps, $miss"
        elif [ "$rise" = - ] && [ "$verdict" != unsampled ] && [ "$verdict" != top ]; then
            miss="no sample reached the rise edge $rise_at kBps, load median $lmed kBps"
        fi
        [ -z "$miss" ] || printf 'no-rise %s c%s%s: %s\n' "$c" "$c" "$from" "$miss" >>"$OUT_DIR/missed-$dev.txt"
        if [ "$verdict" = no-fall ]; then
            held=$(interconnect_trace_last "$TRACE" "fall$c" 2>/dev/null | awk -v d="$dev" '$1 == d { print $2 }')
            printf 'no-fall %s c%s at %s kBps%s\n' "$c" "$c" "${held:-?}" "$from" >>"$OUT_DIR/missed-$dev.txt"
        fi
        case "$verdict" in
            no-rise) log_warn "Cycle $c: $dev did not raise its median vote above the higher of its idle median $imed kBps and its settled idle vote $ref kBps within ${RISE_MS} ms of the load start${from}: $miss" ;;
            no-fall) log_warn "Cycle $c: $dev did not reach its settled idle vote $ref kBps within ${FALL_MS} ms after the workers were reaped: after-stop min/median $amin/$amed kBps, last loaded vote ${load_last:-?} kBps, $hold" ;;
            late) log_warn "Cycle $c: $dev did not reach its settled idle vote $ref kBps within ${FALL_MS} ms after the workers were reaped, a late fall ($fall ms): after-stop min/median $amin/$amed kBps, last loaded vote ${load_last:-?} kBps, $hold" ;;
            ambient) log_info "Cycle $c: $dev, an LLCC monitor, fell to its ambient band $band kBps or less $fall ms after the stop request, above its settled idle vote $ref kBps (after-stop min/median $amin/$amed kBps)" ;;
            unsampled) log_warn "Cycle $c: $dev was not sampled in every window" ;;
        esac
        [ "$settled" = yes ] ||
            log_info "Cycle $c: $dev idle window median $imed kBps is above its settled idle vote ${settle_max} kBps, the vote was still held from before: the cycle counts for the verdict, its rise and fall times are not in the statistics"
    done <"$OUT_DIR/judged-$dev.txt"
done <"$DEVICES"
c=1
while [ "$c" -le "$CYCLES" ]; do
    log_info "Cycle $c/$CYCLES edges (ms from load start / stop request): $(awk -v c="$c" -F '\t' '$1 == c { printf "%s rise %s fall %s %s%s; ", $2, $8, $9, $10, ($11 == "no") ? " unsettled" : "" }' "$KPI")"
    c=$((c + 1))
done

if [ -n "${BWMON_TRACE_DIR:-}" ]; then
    if bwmon_trace_stop "$OUT_DIR/bwmon-trace.txt"; then
        log_info "qcom_bwmon_update events: $(grep -c 'qcom_bwmon_update:' "$OUT_DIR/bwmon-trace.txt"), dropped by the ring buffer: $BWMON_TRACE_OVERRUNS"
        while read -r dev _; do
            bwmon_update_events_by_phase "$OUT_DIR/bwmon-trace.txt" "$dev" >"$OUT_DIR/events-$dev.txt" || continue
            c=1
            while [ "$c" -le "$CYCLES" ]; do
                meas=""
                for phase in idle rise fall; do
                    text=$(bwmon_update_events_phase_text "$OUT_DIR/events-$dev.txt" "$phase$c") || continue
                    case "$phase" in
                        rise) phase=load ;;
                        fall) phase=after-stop ;;
                    esac
                    meas="$meas$phase: $text; "
                done
                log_info "[BWMON-MEAS] $dev cycle $c measured: $meas"
                c=$((c + 1))
            done
            # The driver's own edges from the trace clock: the first event that
            # set a target at or above the cycle's rise edge after the load
            # start, and at or below the settled idle vote after the stop request.
            edges=""
            c=1
            while [ "$c" -le "$CYCLES" ]; do
                rt=$(awk -F '\t' -v c="$c" -v d="$dev" '$1 == c && $2 == d { print $12 }' "$KPI")
                ft=$(awk -F '\t' -v c="$c" -v d="$dev" '$1 == c && $2 == d { print $5 }' "$KPI")
                kr=-
                kf=-
                if is_unsigned_number "$rt" && [ "$rt" -gt 0 ]; then
                    kr=$(bwmon_update_first_target "$OUT_DIR/bwmon-trace.txt" "$dev" "rise$c" gt "$((rt - 1))") || kr=-
                fi
                if is_unsigned_number "$ft"; then
                    kf=$(bwmon_update_first_target "$OUT_DIR/bwmon-trace.txt" "$dev" "fall$c" le "$ft") || kf=-
                fi
                edges="${edges}c$c $kr/$kf; "
                c=$((c + 1))
            done
            log_info "[BWMON-EDGE] $dev driver target rise/fall ms from the trace (load start / stop request, - none): $edges"
        done <"$DEVICES"
    fi
fi
bwmon_irq_lines "$DEVICES" | while read -r line; do log_info "[BWMON-IRQ] end $line"; done

c=1
while [ "$c" -le "$CYCLES" ]; do
    interconnect_trace_poll_period_ms "$TRACE" "rise$c" || :
    c=$((c + 1))
done >"$OUT_DIR/poll-periods.txt"
period=$(numeric_min_median_max "$OUT_DIR/poll-periods.txt" | awk '{ print $3 }')
log_info "Median poll period under load: ${period:-unknown} ms, the time resolution of the rise and fall times"
stop_stats=$(numeric_min_median_max "$OUT_DIR/stop-ms.txt" 2>/dev/null | awk '{ print $2 "/" $3 "/" $4 }')
log_info "Load stop request to workers reaped: ${stop_stats:-unknown} ms (min/median/max), part of every fall time"

log_info "Device | settled cycles | rise ms min/median/max | fall ms min/median/max (>W: a late fall, above its window W) | top OPP kBps"
while read -r dev top _; do
    # Times from the cycles that started from the settled idle vote only.
    awk -F '\t' -v d="$dev" '$2 == d && $11 == "yes" && $8 ~ /^[0-9.]+$/ { print $8 }' "$KPI" >"$OUT_DIR/rise-$dev.txt"
    # Late falls count as censored values above their window.
    awk -F '\t' -v d="$dev" '$2 == d && $11 == "yes" && $9 ~ /^>?[0-9.]+$/ { print $9 }' "$KPI" >"$OUT_DIR/fall-$dev.txt"
    sat=$(awk -F '\t' -v d="$dev" '$2 == d && $10 == "top" { n++ } END { print n + 0 }' "$KPI")
    no_rise=$(awk -F '\t' -v d="$dev" '$2 == d && ($10 == "no-rise" || $8 == "-") && $10 != "unsampled" && $10 != "top" { n++ } END { print n + 0 }' "$KPI")
    no_fall=$(awk -F '\t' -v d="$dev" '$2 == d && $10 == "no-fall" { n++ } END { print n + 0 }' "$KPI")
    late=$(awk -F '\t' -v d="$dev" '$2 == d && $10 == "late" { n++ } END { print n + 0 }' "$KPI")
    unsampled=$(awk -F '\t' -v d="$dev" '$2 == d && $10 == "unsampled" { n++ } END { print n + 0 }' "$KPI")
    unsettled=$(awk -F '\t' -v d="$dev" '$2 == d && $11 == "no" { n++ } END { print n + 0 }' "$KPI")
    rise_stats=$(numeric_min_median_max "$OUT_DIR/rise-$dev.txt" || true)
    fall_stats=$(numeric_min_median_max_censored "$OUT_DIR/fall-$dev.txt" || true)
    # shellcheck disable=SC2086 # Four numeric words.
    set -- ${rise_stats:-0 - - -}
    rise_n=$1
    rise_med=$3
    rise_text="$2/$3/$4"
    # shellcheck disable=SC2086 # Four numeric words.
    set -- ${fall_stats:-0 - - -}
    fall_n=$1
    fall_med=$3
    fall_text="$2/$3/$4"
    log_info "$dev | $rise_n | $rise_text | $fall_text | $top"
    [ "$unsettled" -eq 0 ] ||
        log_info "$dev started $unsettled of $CYCLES cycles from a vote held above its settled idle vote, their times are not in the statistics"
    if [ "$sat" -eq "$CYCLES" ]; then
        test_result_record SKIP "$dev was at its top OPP ($top kBps) while idle in every cycle, its vote cannot rise to be timed"
        continue
    fi
    # Every failure class goes into one result line. A missed rise and a held
    # vote are functional faults in any cycle, settled or not. A late fall is
    # a fall time above its window: more than 10% late cycles (2 of the
    # default 10) puts the 90th percentile fall time beyond the window, a
    # FAIL; a single late cycle of 10 is a logged outlier, e.g. a stop that
    # left only one sample to see the fall.
    failure=""
    [ "$unsampled" -eq 0 ] ||
        failure="was not sampled in every window of $unsampled of $CYCLES cycles, see $TRACE"
    if [ "$no_rise" -gt 0 ]; then
        # The driver updates behind each missed rise, when the tracepoint was recorded.
        cycles_text=$(awk '$1 == "no-rise" { $1 = ""; print }' "$OUT_DIR/missed-$dev.txt" | while read -r c text; do
            updates=""
            if events=$(bwmon_update_events_phase_text "$OUT_DIR/events-$dev.txt" "rise$c"); then
                updates="; qcom_bwmon_update in ${RISE_MS} ms of load: $events"
            fi
            printf '%s%s; ' "$text" "$updates"
        done)
        dev_ref=$(bwmon_idle_reference "$OUT_DIR/idle-medians-$dev.txt" "$dev" majority) || dev_ref=-
        failure="${failure:+$failure; }did not raise its median vote above the higher of its idle median and its settled idle vote $dev_ref kBps within ${RISE_MS} ms of the load start in $no_rise of $CYCLES cycles (${cycles_text%; })"
    fi
    if [ "$no_fall" -gt 0 ]; then
        held_text=$(awk '$1 == "no-fall" { $1 = ""; $2 = ""; sub(/^ +/, ""); printf "%s%s", s, $0; s = ", " }' "$OUT_DIR/missed-$dev.txt")
        failure="${failure:+$failure; }held its vote above its settled idle vote $(awk -F '\t' -v d="$dev" '$2 == d && $10 == "no-fall" { print $5; exit }' "$KPI") kBps unchanged to the end of its window after the load stopped in $no_fall of $CYCLES cycles ($held_text), the zero-traffic hold of kernel#1732"
    fi
    if [ $((late * 10)) -gt "$CYCLES" ]; then
        failure="${failure:+$failure; }did not return to its settled idle vote within ${FALL_MS} ms after the workers were reaped in $late of $CYCLES cycles, more than the 10% the fall-time 90th percentile allows; the vote was still changing or too sparsely sampled, not a held vote"
    fi
    if [ -n "$failure" ]; then
        test_result_record FAIL "$dev $failure, see $KPI"
        continue
    fi
    [ "$late" -eq 0 ] ||
        log_warn "$dev fell late in $late of $CYCLES cycles (above its settled idle vote ${FALL_MS} ms after the workers were reaped, not a held vote): an outlier within the 10% the 90th percentile allows, counted in the fall statistics as above its window"
    if [ "$rise_n" -eq 0 ]; then
        test_result_record FAIL "$dev has no timed cycle that started from its settled idle vote, see $KPI"
        continue
    fi
    if [ "$fall_n" -eq 0 ]; then
        test_result_record FAIL "$dev has no fall time from a cycle that started from its settled idle vote, see $KPI"
        continue
    fi
    verdict=PASS
    goal=""
    if [ -n "$MAX_RISE_MS" ] && awk -v m="$rise_med" -v g="$MAX_RISE_MS" 'BEGIN { exit !(m !~ /^[0-9.]+$/ || m + 0 > g + 0) }'; then
        verdict=FAIL
        goal=", median rise above the ${MAX_RISE_MS} ms goal"
    fi
    # A median that is censored or missing is not within a goal.
    if [ -n "$MAX_FALL_MS" ] && awk -v m="$fall_med" -v g="$MAX_FALL_MS" 'BEGIN { exit !(m !~ /^[0-9.]+$/ || m + 0 > g + 0) }'; then
        verdict=FAIL
        goal="$goal, median fall $fall_med ms above the ${MAX_FALL_MS} ms goal"
    fi
    [ "$late" -eq 0 ] || goal="$goal, $late late fall(s)"
    test_result_record "$verdict" "$dev vote response over $rise_n cycle(s): rise $rise_text ms, fall $fall_text ms (min/median/max), poll period ${period:-?} ms$goal"
done <"$DEVICES"

interconnect_kernel_log_check "$LOG_MARK" "$OUT_DIR"
case $? in
    0) test_result_record PASS "Kernel log has no interconnect or qcom-bwmon errors during the measurement" ;;
    1) test_result_record FAIL "Kernel logged interconnect or qcom-bwmon errors during the measurement: $(head -n 2 "$OUT_DIR/kernel-faults.log" | tr '\n' ' '), see $OUT_DIR/kernel-faults.log" ;;
    *) log_warn "The kernel log is not readable, errors during the measurement were not checked" ;;
esac

test_result_finish
