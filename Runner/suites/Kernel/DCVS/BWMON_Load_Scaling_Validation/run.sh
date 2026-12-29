#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Check that every Qualcomm bandwidth monitor (qcom-bwmon) votes in step with
# the memory traffic it sees: a memory load is applied to one CPU cluster at a
# time with a growing number of workers (one, half and all of the cluster's
# CPUs, from the runtime topology), then to all CPUs. Every monitor must
# raise its vote for at least one of these loads. While the offered load
# grows (more workers on a cluster, or a cluster's full step to the all-CPU
# step) a monitor must not drop its vote by more than one OPP. A drop that
# stays within one OPP of the vote the driver computes from the bandwidth it
# measured itself (icc_bwmon:qcom_bwmon_update), which fell while the
# workers' rate fell too (or at the all-CPU step, or no bw_mem rate was
# recorded), is logged and left unverified (SKIP), as only an independent
# traffic reference decides it. A measurement that fell while the workers'
# rate held is an undercount and fails.
# The step table, which also shows which cluster each monitor tracks, and the
# measured bandwidth are printed to the console.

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

TESTNAME="BWMON_Load_Scaling_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
STEP_SECONDS=4
REST_SECONDS=3

usage() {
    cat <<EOF2
Usage: $0 [options]

  --step-seconds N   Load time of every step, the first second is not judged (default $STEP_SECONDS)
  --rest-seconds N   Idle time after every step (default $REST_SECONDS)
EOF2
}

# parse_args <arguments...>
# Set the options above from the command line; exits 2 on an invalid option.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --step-seconds|--rest-seconds)
                [ "$#" -ge 2 ] || {
                    usage >&2
                    exit 2
                }
                case "$1" in
                    --step-seconds) STEP_SECONDS=$2 ;;
                    *) REST_SECONDS=$2 ;;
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

case "$STEP_SECONDS" in
    ''|*[!0-9]*|0|1) test_result_finish FAIL "$TESTNAME FAIL: --step-seconds must be an integer of at least 2, got '$STEP_SECONDS'" ;;
esac
case "$REST_SECONDS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME FAIL: --rest-seconds must be a positive integer, got '$REST_SECONDS'" ;;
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
STEPS="$OUT_DIR/steps.tsv"
: >"$TRACE"
while read -r dev top node; do
    bwmon_opp_peaks "$node" >"$OUT_DIR/opp-$dev.txt" 2>/dev/null || :
    log_info "[BWMON] $dev top OPP $top kBps, OPPs $(tr '\n' ' ' <"$OUT_DIR/opp-$dev.txt")"
done <"$DEVICES"

# The CPU clusters of the runtime topology, CPU numbers in ascending order.
online=$(get_online_cpus 2>/dev/null | sort -n | tr '\n' ' ')
[ -n "$online" ] || test_result_finish FAIL "$TESTNAME FAIL: no online CPU is listed in /sys/devices/system/cpu/online"
for cpu in $online; do
    printf '%s %s\n' "$(cpu_cluster_key "$cpu")" "$cpu"
done | awk '
    { if (!($1 in cpus)) order[++n] = $1; cpus[$1] = cpus[$1] (cpus[$1] == "" ? "" : ",") $2 }
    END { for (i = 1; i <= n; i++) print order[i], cpus[order[i]] }
' >"$OUT_DIR/clusters.txt"
log_info "CPU clusters: $(awk '{ printf "%s=CPUs %s; ", $1, $2 }' "$OUT_DIR/clusters.txt")"

# Steps: one worker, half and all CPUs of each cluster, then all online CPUs.
: >"$OUT_DIR/plan.txt"
while read -r key cpus; do
    n=$(printf '%s\n' "$cpus" | awk -F, '{ print NF }')
    for k in $(printf '1\n%s\n%s\n' "$(((n + 1) / 2))" "$n" | sort -un); do
        printf '%s %s %s\n' "$key" "$k" "$(printf '%s\n' "$cpus" | cut -d, -f"1-$k")" >>"$OUT_DIR/plan.txt"
    done
done <"$OUT_DIR/clusters.txt"
all_cpus=$(printf '%s\n' "$online" | awk '{ $1 = $1; gsub(/ /, ","); print }')
all_n=$(printf '%s\n' "$online" | awk '{ print NF }')
[ "$(awk 'END { print NR }' "$OUT_DIR/clusters.txt")" -le 1 ] || printf 'all %s %s\n' "$all_n" "$all_cpus" >>"$OUT_DIR/plan.txt"
steps_n=$(awk 'END { print NR }' "$OUT_DIR/plan.txt")
size_mib=$(memory_load_size_mib "$all_n" 64) || size_mib=16
log_info "Plan: $steps_n step(s) of ${STEP_SECONDS}s load and ${REST_SECONDS}s rest, $(memory_load_plan "$all_n" "$size_mib")"
LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
bwmon_irq_lines "$DEVICES" | while read -r line; do log_info "[BWMON-IRQ] start $line"; done
bwmon_trace_start "bwmon-scaling-$$"
case $? in
    0) log_info "Recording icc_bwmon:qcom_bwmon_update for the bandwidth every monitor measured per step" ;;
    2) log_info "The kernel has no icc_bwmon:qcom_bwmon_update event, the measured bandwidth is not logged" ;;
    *) log_info "tracefs instances are unavailable, the measured bandwidth is not logged" ;;
esac

bwmon_trace_mark idle
interconnect_vote_sample_window idle "$SUMMARY" "$ERE" 3 "$TRACE" ||
    test_result_finish FAIL "$TESTNAME FAIL: interconnect_summary could not be sampled, see $OUT_DIR"
interconnect_trace_log "$TRACE" idle "idle" || true
keyed_samples_stats "$TRACE" idle >"$OUT_DIR/idle-stats.txt" || : >"$OUT_DIR/idle-stats.txt"

printf 'step\tcluster\tworkers\tcpus\taggregate_MBps\tdevice\tvote_median_kBps\tvote_max_kBps\tvote_min_kBps\trest_median_kBps\trest_max_kBps\n' >"$STEPS"
step=0
while read -r key k cpus <&3; do
    step=$((step + 1))
    bwmon_trace_mark "s$step"
    if ! memory_load_workers_start bandwidth "$((STEP_SECONDS + 3))" "$k" "$size_mib" "$OUT_DIR" "$cpus"; then
        test_result_finish SKIP "$TESTNAME SKIP: no memory load tool is available, provide lmbench bw_mem or dd in the image"
    fi
    [ "$step" -gt 1 ] || log_info "Memory load tool: $MEMORY_LOAD_TOOL"
    # The first second is the ramp: tool start, buffer allocation, first vote.
    sleep 1
    # j<step>: the judged part of the step, e<step>: the workers stopping.
    bwmon_trace_mark "j$step"
    interconnect_vote_sample_window "s$step" "$SUMMARY" "$ERE" "$((STEP_SECONDS - 1))" "$TRACE" || true
    bwmon_trace_mark "e$step"
    memory_load_workers_stop ||
        test_result_record FAIL "Step $step ($key, CPUs $cpus): $MEMORY_LOAD_FAILED memory load worker(s) failed, see $OUT_DIR/memory-load-*.log"
    rate=$(memory_load_throughput 2>/dev/null) || rate=""
    agg=$(printf '%s\n' "$rate" | sed -n 's/.*aggregate_MBps=\([0-9]*\).*/\1/p')
    bwmon_trace_mark "r$step"
    interconnect_vote_sample_window "r$step" "$SUMMARY" "$ERE" "$REST_SECONDS" "$TRACE" || true
    keyed_samples_stats "$TRACE" "r$step" >"$OUT_DIR/rest-stats.txt" 2>/dev/null || : >"$OUT_DIR/rest-stats.txt"
    keyed_samples_stats "$TRACE" "s$step" | while read -r dev _ vmin vmed vmax; do
        rmed=$(awk -v d="$dev" '$1 == d { print $4 }' "$OUT_DIR/rest-stats.txt")
        rmax=$(awk -v d="$dev" '$1 == d { print $5 }' "$OUT_DIR/rest-stats.txt")
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$step" "$key" "$k" "$cpus" "${agg:--}" "$dev" "$vmed" "$vmax" "$vmin" "${rmed:--}" "${rmax:--}"
    done >>"$STEPS"
    log_info "Step $step/$steps_n: $key, $k worker(s) on CPUs $cpus, load ${rate:-no bw_mem rate}; votes median/max kBps: $(awk -F '\t' -v s="$step" '$1 == s { printf "%s %s/%s; ", $6, $7, $8 }' "$STEPS")"
    interconnect_trace_log "$TRACE" "s$step" "step $step load" 8 || true
    interconnect_trace_log "$TRACE" "r$step" "step $step rest" 6 || true
done 3<"$OUT_DIR/plan.txt"

if [ -n "${BWMON_TRACE_DIR:-}" ] && bwmon_trace_stop "$OUT_DIR/bwmon-trace.txt"; then
    log_info "qcom_bwmon_update events: $(grep -c 'qcom_bwmon_update:' "$OUT_DIR/bwmon-trace.txt"), dropped by the ring buffer: $BWMON_TRACE_OVERRUNS"
    while read -r dev _; do
        bwmon_update_events_by_phase "$OUT_DIR/bwmon-trace.txt" "$dev" >"$OUT_DIR/events-$dev.txt" || continue
        log_info "[BWMON-MEAS] $dev measured kBps per step, s ramp and j judged part (events min/median/max, last=meas/up/down): $(awk '$1 ~ /^[sj][0-9]+$/ { printf "%s %s %s %s; ", $1, $2, $3, $4 }' "$OUT_DIR/events-$dev.txt")"
    done <"$DEVICES"
fi
bwmon_irq_lines "$DEVICES" | while read -r line; do log_info "[BWMON-IRQ] end $line"; done

# The step table: one column per step, the median vote of every monitor.
log_info "Step | $(awk '{ printf "%s x%s | ", $1, $2 }' "$OUT_DIR/plan.txt")"
log_info "load MB/s | $(awk -F '\t' 'NR > 1 && !($1 in s) { s[$1] = 1; printf "%s | ", $5 }' "$STEPS")"
while read -r dev top node; do
    log_info "$dev | $(awk -F '\t' -v d="$dev" 'NR > 1 && $6 == d { printf "%s | ", $7 }' "$STEPS")"
done <"$DEVICES"

# Shared by the follow and order checks: the OPP index of a vote (opp[]
# holds the no OPPs of the monitor) and, for an LLCC monitor (llcc=1), the
# ambient vote around step st, the higher median of the rest window before
# it (the idle window, imed, for the first step) and the one after it
# (rmed[]), "" when neither was recorded. An LLCC monitor counts the DDR
# traffic of every master, which sets its vote between the steps. A CPU
# monitor has no ambient vote (""): it counts its own cluster's traffic, and
# one that holds a high vote after a step (the zero-traffic hold of
# qualcomm-linux/kernel#1732) would otherwise exclude its own steps and hide
# a later drop.
AMBIENT_AWK='
function idx(v,    i, j) {
    j = 0
    for (i = 1; i <= no; i++) if (opp[i] <= v + 0) j = i
    return j
}
function ambient(st,    a, b) {
    if (!llcc) return ""
    a = (st + 0 == 1) ? imed : rmed[st - 1]
    b = rmed[st]
    if (a !~ /^[0-9]+$/) a = ""
    if (b !~ /^[0-9]+$/) b = ""
    return (b != "" && (a == "" || b + 0 > a + 0)) ? b : a
}
'
order_judged=0
while read -r dev top node; do
    is_llcc=0
    ! bwmon_is_llcc "$node" || is_llcc=1
    idle_med=$(awk -v d="$dev" '$1 == d { print $4 }' "$OUT_DIR/idle-stats.txt")
    idle_max=$(awk -v d="$dev" '$1 == d { print $5 }' "$OUT_DIR/idle-stats.txt")
    if [ -z "$idle_med" ]; then
        test_result_record FAIL "$dev has no request row in interconnect_summary while idle, its votes cannot be followed"
        continue
    fi
    if [ "$top" != - ] && [ "$idle_med" -ge "$top" ]; then
        test_result_record SKIP "$dev sat at its top OPP ($top kBps) while idle, its response to the load steps cannot be judged"
        continue
    fi
    # Steps whose median vote is above the idle maximum, i.e. traffic it
    # tracks. The idle window comes before any load, so its maximum holds no
    # load tail. A median at the top OPP counts when the idle median is below
    # it, as a saturating load cannot exceed the top OPP. A single sample
    # above idle (another master's transient) is evidence, not a response.
    # When the ambient vote of an LLCC monitor around a step (see above) is
    # above the idle maximum, the other masters' traffic sets that level
    # between the steps; a step median within one OPP of it is no response
    # to that step's load (iq-9075 9091000.pmu under cluster1 load, LAVA job
    # 742236), the step is logged and not counted. At an ambient vote at
    # or below the idle maximum the idle rule above decides, as in the
    # order check, which needs two OPPs above the idle maximum.
    follow=$(awk -F '\t' -v llcc="$is_llcc" -v d="$dev" -v imed="$idle_med" -v im="$idle_max" -v t="$top" -v of="$OUT_DIR/opp-$dev.txt" "$AMBIENT_AWK"'
        FILENAME == of { opp[++no] = $1 + 0; next }
        FNR > 1 && $6 == d {
            rmed[$1] = $10
            if (!($7 + 0 > im + 0 || (t != "-" && $7 + 0 >= t + 0 && imed + 0 < t + 0))) next
            amb = ambient($1)
            if (amb != "" && amb + 0 > im + 0 && (no ? idx($7) <= idx(amb) + 1 : $7 + 0 <= amb + 0)) printf "ambient %s %s/%s\n", $2 "x" $3, $7, amb
            else printf "followed %s\n", $2 "x" $3
        }
    ' "$OUT_DIR/opp-$dev.txt" "$STEPS")
    tracked=$(printf '%s\n' "$follow" | sed -n 's/^followed //p' | tr '\n' ' ')
    at_ambient=$(printf '%s\n' "$follow" | sed -n 's/^ambient //p' | tr '\n' ' ')
    peak=$(awk -F '\t' -v d="$dev" 'NR > 1 && $6 == d && $8 + 0 > p + 0 { p = $8 } END { print p + 0 }' "$STEPS")
    [ -z "$at_ambient" ] ||
        log_info "[BWMON-FOLLOW] $dev did not follow $at_ambient(step median/ambient kBps) above its ambient votes, the rest-window median around the step"
    if [ -z "$tracked" ]; then
        if [ -n "$at_ambient" ]; then
            test_result_record FAIL "$dev, an LLCC monitor, raised its median vote above its idle maximum $idle_max kBps only to within one OPP of its ambient votes, the rest-window median around the step, in $at_ambient(step median/ambient kBps; idle median $idle_med, highest sample $peak kBps, top $top kBps), it does not follow the CPU memory load above the DDR traffic the other masters set between the steps, see $STEPS"
        else
            test_result_record FAIL "$dev did not raise its median vote above its idle maximum $idle_max kBps for any load step (idle median $idle_med, highest sample $peak kBps, top $top kBps), it does not follow the memory traffic of any CPU cluster, see $STEPS"
        fi
        continue
    fi
    test_result_record PASS "$dev followed the load of $tracked(idle median/max $idle_med/$idle_max kBps, peak $peak kBps)"
    events="$OUT_DIR/events-$dev.txt"
    [ -r "$events" ] || events=/dev/null
    # The offered load grows within a cluster from every smaller step, and
    # from a cluster's full step to the all-CPU step. A pair is judged from
    # a median vote at least two OPPs above the idle maximum, a level the
    # monitor tracked, not a transient one OPP above idle, and, for an LLCC
    # monitor, more than one OPP above the ambient vote around the smaller
    # step (see above). A vote under the load at the level the other
    # masters' traffic sets between the steps is no response to that load
    # (iq-9075 9091000.pmu barely sees cluster1 traffic, LAVA job 742236);
    # such a pair is logged and not judged. A drop of more
    # than one OPP is checked against the driver's own math: its vote is
    # the lowest OPP at or above the bandwidth it measured, and it leaves
    # that OPP only after windows below the next lower one, so a vote that
    # follows a measurement between two OPPs alternates between them. When
    # the measurement changes from window to window (an update event in
    # most 4 ms windows), the vote of either step moves over more than one
    # OPP between the polls, and the median of those few polls is no order
    # evidence: such a pair is judged by the larger step's highest vote,
    # which must reach, within one OPP, the vote its median measurement
    # selects and stay within one OPP of the smaller step's highest vote.
    # A drop is a "drop" (FAIL) when the larger step's vote (its maximum
    # for such an unsteady pair, else its median) is more than one OPP
    # below the vote its own measured bandwidth selects, when an unsteady
    # pair's highest vote fell by more than one OPP, or, for a steady and
    # an unsteady pair alike, when the measured bandwidth of either step
    # was not recorded, did not fall, or fell while the workers' bw_mem
    # rate held (within 10%) between two steps of one cluster: the monitor
    # measured less while the workers moved as much, it undercounted the
    # traffic (a known instance is qualcomm-linux/kernel#1749, intermittent:
    # glymur 100e400.pmu in LAVA job 741097, kaanapali 310b7400.pmu with
    # unsteady votes in job 741691). The measured value of a step is its
    # j<step> event median; a step without an event after the ramp held its
    # vote, which proves only the thresholds of its last ramp event
    # (s<step> last=meas/up/down): at least down_kbps for the smaller step,
    # at most up_kbps - 1 for the larger one. Any other drop follows
    # the monitor's measurement and is "unverified": that measurement is
    # the driver's input, so the vote logic is consistent, and the
    # workers' rate fell with it (or the pair ends at the all-CPU
    # step, whose rate is not comparable, or no bw_mem rate was recorded,
    # as with the dd fallback). As that rate follows the bus
    # frequency the vote selects, whether the traffic fell needs a
    # reference the driver does not provide. Such a pair is logged with its
    # evidence and is an order SKIP.
    pairs=$(awk -F '\t' -v llcc="$is_llcc" -v d="$dev" -v imed="$idle_med" -v im="$idle_max" -v of="$OUT_DIR/opp-$dev.txt" -v ef="$events" "$AMBIENT_AWK"'
        FILENAME == of { opp[++no] = $1 + 0; next }
        FILENAME == ef {
            # "<phase> events=<n> meas_kBps=<min>/<median>/<max> last=<meas>/<up>/<down>"
            split($0, e, " ")
            st = substr(e[1], 2)
            if (e[1] ~ /^j[0-9]+$/ && e[3] ~ /^meas_kBps=/) {
                split(substr(e[3], 11), f, "/")
                jm[st] = f[2]
            } else if (e[1] ~ /^s[0-9]+$/ && e[4] ~ /^last=/) {
                split(substr(e[4], 6), f, "/")
                sl[st] = f[1]
                su[st] = f[2]
                sd[st] = f[3]
            }
            next
        }
        function idxc(v,    i) {
            for (i = 1; i <= no; i++) if (opp[i] >= v + 0) return i
            return no + 1
        }
        # The measured bandwidth of step st, or the bound a held vote proves:
        # its lower bound for the smaller step of a pair, its upper bound
        # for the larger one.
        function meas(st, larger) {
            if (st in jm) return jm[st]
            if (larger && (st in su) && su[st] ~ /^[0-9]+$/ && su[st] + 0 > 0) return (su[st] - 1) " (held, below up)"
            if (!larger && (st in sd) && sd[st] ~ /^[0-9]+$/) return sd[st] " (held, at least down, ramp " sl[st] ")"
            return "-"
        }
        # A step whose polled vote moved over more than one OPP.
        function unsteady(st) {
            return (st in vmin) && vmin[st] ~ /^[0-9]+$/ && idx(vmax[st]) - idx(vmin[st]) > 1
        }
        function judge(fs, fl, fm, ts, tl, tm,    what, mf, mt, rate, moved, amb) {
            if (idx(fm) < idx(im) + 2) return
            amb = ambient(fs)
            if (amb != "" && idx(fm) <= idx(amb) + 1) {
                printf "ambient %s %s kBps -> %s %s kBps, rest-window median %s kBps around the smaller step\n", fl, fm, tl, tm, amb
                return
            }
            mf = meas(fs, 0)
            mt = meas(ts, 1)
            moved = ""
            if (unsteady(fs) || unsteady(ts)) moved = ", unsteady votes " vmin[fs] "-" vmax[fs] " -> " vmin[ts] "-" vmax[ts] " kBps"
            held = (tl !~ /^all / && agg[fs] ~ /^[0-9]+$/ && agg[ts] ~ /^[0-9]+$/ && agg[ts] * 10 >= agg[fs] * 9)
            if (idx(tm) >= idx(fm) - 1) what = "checked"
            else if (moved != "" && mt != "-" && mf != "-" && mt + 0 < mf + 0 && !held && idx(vmax[ts]) >= idxc(mt + 0) - 1 && idx(vmax[ts]) >= idx(vmax[fs]) - 1) what = "unverified"
            else if (mt != "-" && mf != "-" && idx(tm) >= idxc(mt + 0) - 1 && mt + 0 < mf + 0 && !held && (moved == "" || idx(vmax[ts]) >= idx(vmax[fs]) - 1)) what = "unverified"
            else what = "drop"
            rate = ""
            if (agg[fs] ~ /^[0-9]+$/ && agg[ts] ~ /^[0-9]+$/) {
                rate = ", workers " agg[fs] " -> " agg[ts] " MB/s"
                if (held && mf != "-" && mt + 0 < mf + 0) rate = rate " (held while the measurement fell" (what == "drop" ? ", the monitor undercounted the traffic)" : ")")
            }
            printf "%s %s %s kBps measured %s -> %s %s kBps measured %s, driver vote for it %s kBps%s%s\n", what, fl, fm, mf, tl, tm, mt, (mt != "-" && idxc(mt + 0) <= no) ? opp[idxc(mt + 0)] : "-", moved, rate
        }
        FILENAME != of && FILENAME != ef && FNR > 1 && $6 == d {
            agg[$1] = $5
            vmax[$1] = $8
            vmin[$1] = $9
            rmed[$1] = $10
            if ($2 == "all") {
                for (c in full) judge(fullst[c], c " x" full[c], fullmed[c], $1, "all x" $3, $7)
                next
            }
            for (i = 1; i <= ns[$2]; i++) judge(sst[$2, i], $2 " x" sw[$2, i], sm[$2, i], $1, "x" $3, $7)
            ns[$2]++
            sw[$2, ns[$2]] = $3
            sm[$2, ns[$2]] = $7
            sst[$2, ns[$2]] = $1
            full[$2] = $3
            fullmed[$2] = $7
            fullst[$2] = $1
        }
    ' "$OUT_DIR/opp-$dev.txt" "$events" "$STEPS")
    drop=$(printf '%s\n' "$pairs" | sed -n 's/^drop //p')
    checked=$(printf '%s\n' "$pairs" | grep -c '^checked ')
    unverified=$(printf '%s\n' "$pairs" | grep -c '^unverified ')
    ambient=$(printf '%s\n' "$pairs" | grep -c '^ambient ')
    printf '%s\n' "$pairs" | sed -n 's/^ambient //p' | while IFS= read -r line; do
        log_info "[BWMON-ORDER] $dev pair not judged, the monitor did not follow the smaller step's load above its ambient votes: $line"
    done
    if [ "$unverified" -gt 0 ]; then
        printf '%s\n' "$pairs" | sed -n 's/^unverified //p' | while IFS= read -r line; do
            log_info "[BWMON-ORDER] $dev unverified drop: $line"
        done
        test_result_record SKIP "$dev vote order unverified in $unverified step pair(s): the vote dropped by more than one OPP while the offered load grew, but followed the vote the driver computes from the bandwidth it measured itself, within one OPP (with its highest vote, which also stayed within one OPP of the smaller step's, for a vote that changed from window to window), while that measurement fell and the workers' rate fell with it (or the pair ends at the all-CPU step, or no bw_mem rate was recorded) (first: $(printf '%s\n' "$pairs" | sed -n 's/^unverified //p' | head -n 1)); whether the traffic fell needs a reference independent of the driver, see $events"
    fi
    if [ -n "$drop" ]; then
        test_result_record FAIL "$dev lowered its vote by more than one OPP while the offered load grew, more than one OPP below the vote the driver computes from the bandwidth it measured itself (its highest vote for unsteady votes), with a highest unsteady vote more than one OPP below the smaller step's, without that measurement falling or being recorded, or with the monitor measuring less while the workers' rate held, it undercounted the traffic: $(printf '%s\n' "$drop" | head -n 2 | tr '\n' ';') see $STEPS and $events"
        order_judged=$((order_judged + 1))
        continue
    fi
    if [ "$checked" -eq 0 ]; then
        why=""
        [ "$is_llcc" -eq 0 ] || why=" and more than one OPP above the rest-window median around that step ($ambient pair(s) at the ambient votes)"
        [ "$unverified" -gt 0 ] ||
            test_result_record SKIP "$dev vote order not judged: no step pair of growing offered load starts from a median vote at least two OPPs above its idle maximum $idle_max kBps$why, so whether a larger memory load lowers its vote is unverified"
        continue
    fi
    order_judged=$((order_judged + 1))
    more=""
    [ "$unverified" -eq 0 ] || more=", $unverified more pair(s) unverified"
    [ "$ambient" -eq 0 ] || more="$more, $ambient pair(s) not judged at the ambient votes"
    test_result_record PASS "$dev kept its vote within one OPP in $checked step pair(s) of growing offered load$more"
done <"$DEVICES"

missing=$(bwmon_drivers_bound "$DEVICES" | tr '\n' ' ')
[ -z "$missing" ] || test_result_record FAIL "BWMON device(s) lost their qcom-bwmon binding during the test: $missing"
interconnect_kernel_log_check "$LOG_MARK" "$OUT_DIR"
case $? in
    0) test_result_record PASS "Kernel log has no interconnect or qcom-bwmon errors during the load steps" ;;
    1) test_result_record FAIL "Kernel logged interconnect or qcom-bwmon errors during the load steps: $(head -n 2 "$OUT_DIR/kernel-faults.log" | tr '\n' ' '), see $OUT_DIR/kernel-faults.log" ;;
    *) log_warn "The kernel log is not readable, errors during the load steps were not checked" ;;
esac

if [ "$order_judged" -eq 0 ] && [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    test_result_finish SKIP "$TESTNAME SKIP: no monitor had a step pair of growing offered load from a vote it tracks, the vote order under a growing load is unverified"
fi
test_result_finish
