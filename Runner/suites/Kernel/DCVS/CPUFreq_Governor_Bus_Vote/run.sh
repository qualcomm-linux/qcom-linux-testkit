#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate that every online CPU cluster keeps a non-zero interconnect vote
# under each CPUFreq governor and that the vote follows the governor.
#
# Deciding code (qcom-cpufreq-hw): qcom_cpufreq_hw_target_index() calls
# qcom_cpufreq_set_bw() -> dev_pm_opp_set_opp(), which votes the
# opp-peak-kBps of the OPP. qcom_cpufreq_hw_fast_switch() (used by schedutil)
# does not vote, so a schedutil vote is the last one cast by a target_index
# governor and is only required to be non-zero and the peak of one OPP.
# performance and userspace pin the frequency through target_index, so their
# vote must be the peak of the pinned OPP. A CPU OPP table without
# opp-peak-kBps votes only through qcom-bwmon (bwmon_intr_thread ->
# dev_pm_opp_set_opp), which acts on measured traffic: a pinned memory load
# runs on the cluster and a non-zero vote of a CPU (non-LLCC) monitor is
# required.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_performance.sh"

TESTNAME="CPUFreq_Governor_Bus_Vote"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
GOVERNORS="performance userspace schedutil"
SETTLE_MS=300
LOAD_MS=1500
STATE=""
LOAD_PID=""
PARSE_ERR=""

usage() {
    cat <<EOF2
Usage: $0 [options]

  --governors LIST  Governors to apply per policy, space separated; userspace
                    runs at the policy maximum and minimum
                    (default "$GOVERNORS")
  --settle-ms N     Wait after each change before reading the votes (default $SETTLE_MS)
  --load-ms N       Memory load time on bwmon-only clusters before reading (default $LOAD_MS)
EOF2
}

# parse_args <arguments...>
# Set the options above from the command line. An invalid option sets
# PARSE_ERR, reported as FAIL once the result file exists.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --governors|--settle-ms|--load-ms)
                if [ "$#" -lt 2 ]; then
                    PARSE_ERR="option $1 needs a value"
                    return 0
                fi
                case "$1" in
                    --governors) GOVERNORS=$2 ;;
                    --settle-ms) SETTLE_MS=$2 ;;
                    *) LOAD_MS=$2 ;;
                esac
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                PARSE_ERR="unknown argument: $1"
                return 0
                ;;
        esac
    done
}

parse_args "$@"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
if [ -n "$PARSE_ERR" ]; then
    usage >&2
    test_result_finish FAIL "$TESTNAME FAIL: $PARSE_ERR"
fi

# stop_load
# Stop the background memory load, if one runs.
stop_load() {
    if [ -n "${LOAD_PID:-}" ]; then
        kill "$LOAD_PID" 2>/dev/null || true
        wait "$LOAD_PID" 2>/dev/null || true
        LOAD_PID=""
    fi
}

# restore_state
# Write back governor, limits and userspace request of every policy listed in
# STATE as "<policy> <governor> <min> <max> <setspeed>". Returns 1 when a
# setting was not restored; "not found" counts as clean.
# shellcheck disable=SC2317
restore_state() {
    [ -s "${STATE:-}" ] || return 0
    rs_rc=0
    while read -r rs_p rs_gov rs_min rs_max rs_spd; do
        [ -d "$rs_p" ] || continue
        cpufreq_write "$rs_p/scaling_governor" "$rs_gov" 2>/dev/null || rs_rc=1
        cpufreq_set_limits "$rs_p" "$rs_min" "$rs_max" 2>/dev/null || rs_rc=1
        if [ "$rs_gov" = userspace ] && [ "$rs_spd" != - ]; then
            printf '%s\n' "$rs_spd" >"$rs_p/scaling_setspeed" 2>/dev/null || rs_rc=1
        fi
        if [ "$rs_rc" -ne 0 ]; then
            log_warn "${rs_p##*/}: not restored to $rs_gov $rs_min/$rs_max kHz, it reads $(read_first_line "$rs_p/scaling_governor") $(read_first_line "$rs_p/scaling_min_freq")/$(read_first_line "$rs_p/scaling_max_freq") kHz"
        fi
    done <"$STATE"
    return "$rs_rc"
}

# shellcheck disable=SC2317
cleanup() {
    stop_load
    restore_state || true
    return 0
}
trap cleanup 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM

case "$SETTLE_MS" in
    ''|*[!0-9]*) test_result_finish FAIL "$TESTNAME FAIL: --settle-ms must be an integer, got '$SETTLE_MS'" ;;
esac
case "$LOAD_MS" in
    ''|*[!0-9]*) test_result_finish FAIL "$TESTNAME FAIL: --load-ms must be an integer, got '$LOAD_MS'" ;;
esac
for g in $GOVERNORS; do
    case "$g" in
        performance|userspace|schedutil|powersave|ondemand|conservative) ;;
        *) test_result_finish FAIL "$TESTNAME FAIL: --governors holds unknown governor '$g'" ;;
    esac
done
[ -n "$GOVERNORS" ] || test_result_finish FAIL "$TESTNAME FAIL: --governors is empty"

log_info "-------------------- Starting $TESTNAME --------------------"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort readlink cat tr dd; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities (awk grep sed sort readlink cat tr dd) are missing from the image"
fi
OUT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $SCRIPT_DIR/results"
log_info "Evidence: $OUT_DIR"
STATE="$OUT_DIR/state.txt"
: >"$STATE"

if ! icc_dir=$(interconnect_debugfs_dir); then
    test_result_finish SKIP "$TESTNAME SKIP: /sys/kernel/debug/interconnect/interconnect_summary is not readable, mount debugfs on /sys/kernel/debug (CONFIG_DEBUG_FS, CONFIG_INTERCONNECT)"
fi
SUMMARY="$icc_dir/interconnect_summary"
settle=$(awk -v ms="$SETTLE_MS" 'BEGIN { printf "%.3f", ms / 1000 }')
load_s=$(awk -v ms="$LOAD_MS" 'BEGIN { printf "%.3f", ms / 1000 }')

# CPU bandwidth monitors that can vote for a cluster (LLCC monitors count the
# traffic of every master).
BW_ERE=""
bwmon_bound_devices "$OUT_DIR/bwmon-nodes.txt" "$OUT_DIR/bwmon-all.txt" >"$OUT_DIR/bwmon-problems.txt" || :
[ ! -s "$OUT_DIR/bwmon-problems.txt" ] || log_warn "bwmon nodes not bound to qcom-bwmon: $(tr '\n' ';' <"$OUT_DIR/bwmon-problems.txt")"
: >"$OUT_DIR/bwmon-cpu.txt"
while read -r bd_dev bd_top bd_node; do
    [ -n "$bd_dev" ] || continue
    if bwmon_is_llcc "$bd_node"; then
        log_info "[BWMON] $bd_dev is an LLCC monitor, not a CPU monitor"
    else
        printf '%s %s %s\n' "$bd_dev" "$bd_top" "$bd_node" >>"$OUT_DIR/bwmon-cpu.txt"
        log_info "[BWMON] $bd_dev is a CPU monitor (top OPP peak $bd_top kBps)"
    fi
done <"$OUT_DIR/bwmon-all.txt"
[ ! -s "$OUT_DIR/bwmon-cpu.txt" ] || BW_ERE=$(bwmon_consumer_ere "$OUT_DIR/bwmon-cpu.txt")

# Classify every policy: "<policy> <cpu> opp" when its CPU OPP table carries
# opp-peak-kBps and cpu<N> has requests, "<policy> <cpu> bwmon" otherwise.
: >"$OUT_DIR/policies.txt"
for p in /sys/devices/system/cpu/cpufreq/policy[0-9]*; do
    [ -d "$p" ] || continue
    cpu=${p##*policy}
    node=$(readlink -f "/sys/devices/system/cpu/cpu$cpu/of_node" 2>/dev/null || true)
    if [ -n "$node" ] && dt_opp_table_peaks "$node" >"$OUT_DIR/opp-cpu$cpu.txt" 2>/dev/null; then
        if interconnect_summary_consumer_rows "$SUMMARY" "cpu$cpu" >/dev/null; then
            kind=opp
        else
            test_result_record FAIL "${p##*/} (CPU$cpu): the OPP table carries opp-peak-kBps but cpu$cpu has no request in interconnect_summary, its interconnect paths were not attached"
            continue
        fi
    elif [ -n "$BW_ERE" ]; then
        kind=bwmon
    else
        log_info "[VOTE] ${p##*/} (CPU$cpu): no opp-peak-kBps in its OPP table and no CPU qcom-bwmon bound, nothing votes for this cluster"
        continue
    fi
    if [ ! -w "$p/scaling_governor" ] || [ ! -w "$p/scaling_max_freq" ]; then
        test_result_record SKIP "${p##*/}: scaling_governor or scaling_max_freq is not writable"
        continue
    fi
    printf '%s %s %s\n' "$p" "$cpu" "$kind" >>"$OUT_DIR/policies.txt"
    spd=-
    [ "$(read_first_line "$p/scaling_governor")" != userspace ] || spd=$(read_first_line "$p/scaling_setspeed")
    printf '%s %s %s %s %s\n' "$p" "$(read_first_line "$p/scaling_governor")" "$(read_first_line "$p/scaling_min_freq")" "$(read_first_line "$p/scaling_max_freq")" "${spd:--}" >>"$STATE"
    log_info "[VOTE] ${p##*/} (CPU$cpu, CPUs $(read_first_line "$p/related_cpus")): votes through $kind, governor $(read_first_line "$p/scaling_governor"), available: $(read_first_line "$p/scaling_available_governors")"
done
if [ ! -s "$OUT_DIR/policies.txt" ]; then
    test_result_finish SKIP "$TESTNAME SKIP: no CPUFreq policy has a CPU opp-peak-kBps OPP table with cpu<N> requests or a bound CPU qcom-bwmon, there is no CPU-side vote provider (interconnect_summary: $SUMMARY)"
fi

# start_load <cpu-list>
# Start a memory-streaming dd pinned to the cluster, when taskset exists.
start_load() {
    if command -v taskset >/dev/null 2>&1; then
        taskset -c "$1" dd if=/dev/zero of=/dev/null bs=4M count=1000000 2>/dev/null &
    else
        dd if=/dev/zero of=/dev/null bs=4M count=1000000 2>/dev/null &
    fi
    LOAD_PID=$!
}

# read_votes <policy> <cpu> <kind> <tag>
# Snapshot interconnect_summary and print the sorted distinct non-header peak
# values of the cluster's requests, "none" when no request exists. For a
# bwmon cluster a memory load runs on the cluster while it is read.
read_votes() {
    rv_snap="$OUT_DIR/summary-${1##*/}-$4.txt"
    if [ "$3" = bwmon ]; then
        start_load "$(read_first_line "$1/related_cpus" | tr ' ' ',')"
        sleep "$load_s" 2>/dev/null || sleep 1
        cat "$SUMMARY" >"$rv_snap" 2>/dev/null
        stop_load
        rv_re=$BW_ERE
    else
        sleep "$settle" 2>/dev/null || sleep 1
        cat "$SUMMARY" >"$rv_snap" 2>/dev/null
        rv_re="cpu$2"
    fi
    rv_out=$(interconnect_summary_consumer_rows "$rv_snap" "$rv_re" | awk '{ print $4 }' | sort -n -u | tr '\n' ' ')
    printf '%s\n' "${rv_out:-none}"
}

# opp_peaks_at <cpu> <kHz>
# Print the sorted peak cells of the device-tree OPP at that frequency.
opp_peaks_at() {
    awk -v hz="$(($2 * 1000))" '$1 == hz { for (i = 2; i <= NF; i++) print $i }' "$OUT_DIR/opp-cpu$1.txt" | sort -n -u | tr '\n' ' '
}

# top_of <votes>
# Highest number of a vote list, 0 for none.
top_of() {
    printf '%s\n' "$1" | awk '{ m = 0; for (i = 1; i <= NF; i++) if ($i + 0 > m) m = $i + 0; print m }'
}

LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
printf 'policy governor step freq_khz votes_kBps expected verdict\n' >"$OUT_DIR/votes.tbl"
while read -r p cpu kind; do
    pol=${p##*/}
    avail=$(read_first_line "$p/scaling_available_governors")
    orig_min=$(read_first_line "$p/scaling_min_freq")
    orig_max=$(read_first_line "$p/scaling_max_freq")
    bad=""
    nonzero=0
    steps=0
    # schedutil goes last: its fast switch casts no vote, it keeps the last one.
    for g in $GOVERNORS; do
        case " $avail " in
            *" $g "*) ;;
            *)
                log_info "[VOTE] $pol: governor $g is not in scaling_available_governors ($avail), not exercised"
                continue
                ;;
        esac
        if [ "$g" = userspace ]; then
            steps_list="max min"
        else
            steps_list="-"
        fi
        for step in $steps_list; do
            cpufreq_set_limits "$p" "$orig_min" "$orig_max" 2>/dev/null || :
            if ! cpufreq_write "$p/scaling_governor" "$g" 2>/dev/null; then
                bad="${bad:+$bad; }$g could not be selected (governor reads $(read_first_line "$p/scaling_governor"))"
                continue
            fi
            case "$step" in
                max) want_khz=$(read_first_line "$p/scaling_max_freq") ;;
                min) want_khz=$(read_first_line "$p/scaling_min_freq") ;;
                *) want_khz="" ;;
            esac
            if [ -n "$want_khz" ]; then
                if ! printf '%s\n' "$want_khz" >"$p/scaling_setspeed" 2>/dev/null; then
                    bad="${bad:+$bad; }userspace@$step: scaling_setspeed rejected $want_khz kHz"
                    continue
                fi
            fi
            votes=$(read_votes "$p" "$cpu" "$kind" "$g-$step")
            cur=$(read_first_line "$p/scaling_cur_freq")
            tag="$g${step:+@$step}"
            [ "$step" != - ] || tag=$g
            exp="any non-zero"
            verdict=ok
            steps=$((steps + 1))
            if [ "$votes" = none ] || [ "$(top_of "$votes")" -eq 0 ]; then
                verdict=FAIL
                bad="${bad:+$bad; }$tag: no non-zero vote (${votes})"
            else
                nonzero=$((nonzero + 1))
                if [ "$kind" = opp ]; then
                    if [ -n "$want_khz" ] || [ "$g" = performance ]; then
                        f=${want_khz:-$(read_first_line "$p/scaling_max_freq")}
                        exp=$(opp_peaks_at "$cpu" "$f")
                        if [ -z "$exp" ]; then
                            log_warn "$pol: $f kHz is not an OPP of the CPU$cpu table, the peak cannot be judged"
                            verdict=unjudged
                        elif [ "$(printf '%s\n' "$votes" | tr -s ' ' | sed 's/ $//')" != "$(printf '%s\n' "$exp" | sed 's/ $//')" ]; then
                            verdict=FAIL
                            bad="${bad:+$bad; }$tag at $f kHz votes $votes, its OPP peak is $exp"
                        fi
                    else
                        exp="peak of one OPP"
                        # The last target_index vote stays under fast switch.
                        known=$(awk '{ for (i = 2; i <= NF; i++) print $i }' "$OUT_DIR/opp-cpu$cpu.txt" | sort -n -u | tr '\n' ' ')
                        for v in $votes; do
                            case " $known " in
                                *" $v "*) ;;
                                *)
                                    verdict=FAIL
                                    bad="${bad:+$bad; }$tag votes $v kBps, which is no OPP peak ($known)"
                                    ;;
                            esac
                        done
                    fi
                fi
            fi
            printf '%s %s %s %s %s %s %s\n' "$pol" "$g" "$step" "${cur:-?}" "$votes" "$exp" "$verdict" >>"$OUT_DIR/votes.tbl"
            log_info "[VOTE] $pol $tag runs ${cur:-?} kHz ($kind): votes kBps $votes, expected $exp -> $verdict"
        done
    done
    cpufreq_write "$p/scaling_governor" "$(awk -v p="$p" '$1 == p { print $2 }' "$STATE")" 2>/dev/null || :
    if [ "$steps" -eq 0 ]; then
        test_result_record SKIP "$pol: none of the governors ($GOVERNORS) is available ($avail)"
    elif [ -n "$bad" ]; then
        test_result_record FAIL "$pol ($kind) interconnect vote wrong: $bad"
    elif [ "$kind" = bwmon ] && [ "$nonzero" -eq 0 ]; then
        test_result_record FAIL "$pol has no non-zero CPU qcom-bwmon vote under any governor"
    else
        if [ "$kind" = bwmon ]; then
            test_result_record PASS "$pol (bwmon) shows a non-zero CPU bwmon vote under $nonzero of $steps governor steps (traffic driven, governor tracking is not asserted)"
        else
            test_result_record PASS "$pol ($kind) holds the expected vote under $steps governor steps and it follows the governor"
        fi
    fi
done <"$OUT_DIR/policies.txt"

log_info "Vote table ($OUT_DIR/votes.tbl):"
cat "$OUT_DIR/votes.tbl"

stop_load
if restore_state; then
    : >"$STATE"
    test_result_record PASS "Governors, limits and userspace requests restored"
else
    test_result_record FAIL "Original governors or limits could not be restored, see $STATE"
fi

interconnect_kernel_log_check "$LOG_MARK" "$OUT_DIR"
case $? in
    0) test_result_record PASS "Kernel log has no interconnect or CPUFreq bandwidth errors during the test" ;;
    1) test_result_record FAIL "Kernel logged interconnect errors during the test: $(head -n 2 "$OUT_DIR/kernel-faults.log" | tr '\n' ' '), see $OUT_DIR/kernel-faults.log" ;;
    *) log_warn "The kernel log is not readable, errors during the test were not checked" ;;
esac

test_result_finish
