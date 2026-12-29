#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# KPI: time from a userspace-governor frequency request (scaling_setspeed) to
# the matching opp-peak-kBps showing up in interconnect_summary, per CPUFreq
# policy, qcom_cpufreq_hw_target_index() -> qcom_cpufreq_set_bw().
# Workload: userspace governor toggling between the policy minimum and maximum.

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

TESTNAME="CPUFreq_Governor_Bus_Vote_Latency_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
SAMPLES=7
WARMUP=2
TIMEOUT_MS=2000
GOAL_MS=""
PARSE_ERR=""
STATE=""

usage() {
    cat <<EOF2
Usage: $0 [--samples N] [--warmup N] [--timeout-ms N] [--goal-ms N]

  --samples N      Measured transitions per direction (default $SAMPLES)
  --warmup N       Unmeasured transitions first (default $WARMUP)
  --timeout-ms N   Longest wait for a vote to appear (default $TIMEOUT_MS)
  --goal-ms N      Optional median latency goal, FAIL above it (default none)
EOF2
}

# parse_args <arguments...>
# An invalid option sets PARSE_ERR, reported as FAIL once the result exists.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --samples|--warmup|--timeout-ms|--goal-ms)
                if [ "$#" -lt 2 ]; then
                    PARSE_ERR="option $1 needs a value"
                    return 0
                fi
                case "$1" in
                    --samples) SAMPLES=$2 ;;
                    --warmup) WARMUP=$2 ;;
                    --timeout-ms) TIMEOUT_MS=$2 ;;
                    *) GOAL_MS=$2 ;;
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

# shellcheck disable=SC2317
cleanup() {
    if [ -s "${STATE:-}" ]; then
        while read -r c_p c_gov c_min c_max c_spd; do
            cpufreq_write "$c_p/scaling_governor" "$c_gov" 2>/dev/null || log_warn "$c_p: governor $c_gov not restored"
            cpufreq_set_limits "$c_p" "$c_min" "$c_max" 2>/dev/null || log_warn "$c_p: limits $c_min/$c_max not restored"
            if [ "$c_gov" = userspace ] && [ "$c_spd" != - ]; then
                printf '%s\n' "$c_spd" >"$c_p/scaling_setspeed" 2>/dev/null || log_warn "$c_p: setspeed $c_spd not restored"
            fi
        done <"$STATE"
    fi
    return 0
}
trap cleanup 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM
if [ -n "$PARSE_ERR" ]; then
    usage >&2
    test_result_finish FAIL "$TESTNAME FAIL: $PARSE_ERR"
fi
for v in "$SAMPLES" "$WARMUP" "$TIMEOUT_MS" ${GOAL_MS:+"$GOAL_MS"}; do
    case "$v" in
        ''|*[!0-9]*) test_result_finish FAIL "$TESTNAME FAIL: numeric options must be integers, got '$v'" ;;
    esac
done
[ "$SAMPLES" -ge 1 ] || test_result_finish FAIL "$TESTNAME FAIL: --samples must be at least 1"

OUT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory"
STATE="$OUT_DIR/state.txt"
: >"$STATE"
log_info "-------------------- Starting $TESTNAME (samples $SAMPLES, warm-up $WARMUP, timeout ${TIMEOUT_MS} ms) --------------------"
if ! icc_dir=$(interconnect_debugfs_dir); then
    test_result_finish SKIP "$TESTNAME SKIP: /sys/kernel/debug/interconnect/interconnect_summary is not readable, mount debugfs (CONFIG_DEBUG_FS, CONFIG_INTERCONNECT)"
fi
SUMMARY="$icc_dir/interconnect_summary"

# now_ms
# Monotonic milliseconds from /proc/uptime (10 ms resolution).
now_ms() {
    awk '{ printf "%d\n", $1 * 1000 }' /proc/uptime
}

# vote_of <cpu>
# Print the sorted distinct peak votes of cpu<N>, empty when none.
vote_of() {
    interconnect_summary_consumer_rows "$SUMMARY" "cpu$1" 2>/dev/null | awk '{ print $4 }' | sort -n -u | tr '\n' ' '
}

# peaks_at <cpu> <kHz>
peaks_at() {
    awk -v hz="$(($2 * 1000))" '$1 == hz { for (i = 2; i <= NF; i++) print $i }' "$OUT_DIR/opp-cpu$1.txt" | sort -n -u | tr '\n' ' '
}

# transit <policy> <cpu> <kHz> <expected-votes>
# Request <kHz> through scaling_setspeed and print the milliseconds until the
# cluster vote equals <expected-votes>; returns 1 on timeout or rejection.
transit() {
    tr_start=$(now_ms)
    printf '%s\n' "$3" >"$1/scaling_setspeed" 2>/dev/null || return 1
    while :; do
        tr_v=$(vote_of "$2")
        if [ "$tr_v" = "$4" ]; then
            echo "$(($(now_ms) - tr_start))"
            return 0
        fi
        [ "$(($(now_ms) - tr_start))" -lt "$TIMEOUT_MS" ] || return 1
    done
}

# stats <file>
# Print "min median max" of the numbers in <file>.
stats() {
    sort -n "$1" | awk '{ v[NR] = $1 } END { print v[1], v[int((NR + 1) / 2)], v[NR] }'
}

ran=0
printf 'policy direction n min_ms median_ms max_ms\n' >"$OUT_DIR/kpi.tbl"
for p in /sys/devices/system/cpu/cpufreq/policy[0-9]*; do
    [ -d "$p" ] || continue
    cpu=${p##*policy}
    pol=${p##*/}
    node=$(readlink -f "/sys/devices/system/cpu/cpu$cpu/of_node" 2>/dev/null || true)
    if [ -z "$node" ] || ! dt_opp_table_peaks "$node" >"$OUT_DIR/opp-cpu$cpu.txt" 2>/dev/null; then
        log_info "[KPI] $pol: no opp-peak-kBps table, the bwmon vote is traffic driven and has no request-to-vote latency"
        continue
    fi
    if ! vote_of "$cpu" | grep -q '[0-9]'; then
        test_result_record FAIL "$pol: OPP table carries opp-peak-kBps but cpu$cpu has no request in interconnect_summary"
        continue
    fi
    case " $(read_first_line "$p/scaling_available_governors") " in
        *" userspace "*) ;;
        *)
            test_result_record SKIP "$pol: userspace governor is not available ($(read_first_line "$p/scaling_available_governors"))"
            continue
            ;;
    esac
    gov=$(read_first_line "$p/scaling_governor")
    spd=-
    [ "$gov" != userspace ] || spd=$(read_first_line "$p/scaling_setspeed")
    lo=$(read_first_line "$p/scaling_min_freq")
    hi=$(read_first_line "$p/scaling_max_freq")
    printf '%s %s %s %s %s\n' "$p" "$gov" "$lo" "$hi" "${spd:--}" >>"$STATE"
    exp_lo=$(peaks_at "$cpu" "$lo")
    exp_hi=$(peaks_at "$cpu" "$hi")
    if [ -z "$exp_lo" ] || [ -z "$exp_hi" ] || [ "$exp_lo" = "$exp_hi" ]; then
        test_result_record SKIP "$pol: min $lo kHz (${exp_lo:-no OPP}) and max $hi kHz (${exp_hi:-no OPP}) do not give two distinct OPP peaks, a transition cannot be timed"
        continue
    fi
    if ! cpufreq_write "$p/scaling_governor" userspace 2>/dev/null; then
        test_result_record FAIL "$pol: userspace governor could not be selected"
        continue
    fi
    : >"$OUT_DIR/$pol-up.txt"
    : >"$OUT_DIR/$pol-down.txt"
    bad=""
    n=0
    while [ "$n" -lt "$((WARMUP + SAMPLES))" ]; do
        if ! up=$(transit "$p" "$cpu" "$lo" "$exp_lo"); then
            bad="down transition $n to $lo kHz did not show $exp_lo within ${TIMEOUT_MS} ms (vote $(vote_of "$cpu"))"
            break
        fi
        if ! dn=$(transit "$p" "$cpu" "$hi" "$exp_hi"); then
            bad="up transition $n to $hi kHz did not show $exp_hi within ${TIMEOUT_MS} ms (vote $(vote_of "$cpu"))"
            break
        fi
        if [ "$n" -ge "$WARMUP" ]; then
            echo "$up" >>"$OUT_DIR/$pol-down.txt"
            echo "$dn" >>"$OUT_DIR/$pol-up.txt"
        fi
        n=$((n + 1))
    done
    if [ -n "$bad" ]; then
        test_result_record FAIL "$pol: $bad"
        continue
    fi
    read -r up_min up_med up_max <<EOS
$(stats "$OUT_DIR/$pol-up.txt")
EOS
    printf '%s up %s %s %s %s\n' "$pol" "$SAMPLES" "$up_min" "$up_med" "$up_max" >>"$OUT_DIR/kpi.tbl"
    read -r dn_min dn_med dn_max <<EOS
$(stats "$OUT_DIR/$pol-down.txt")
EOS
    printf '%s down %s %s %s %s\n' "$pol" "$SAMPLES" "$dn_min" "$dn_med" "$dn_max" >>"$OUT_DIR/kpi.tbl"
    ran=$((ran + 1))
    if [ -n "$GOAL_MS" ] && { [ "$up_med" -gt "$GOAL_MS" ] || [ "$dn_med" -gt "$GOAL_MS" ]; }; then
        test_result_record FAIL "$pol median request-to-vote latency up ${up_med} ms, down ${dn_med} ms exceeds goal ${GOAL_MS} ms"
    else
        test_result_record PASS "$pol request-to-vote latency measured, median up ${up_med} ms, down ${dn_med} ms"
    fi
done
log_info "KPI table ($OUT_DIR/kpi.tbl), workload: userspace min<->max toggle, clock resolution 10 ms, polling tool cost included:"
cat "$OUT_DIR/kpi.tbl"
[ "$ran" -gt 0 ] || test_result_finish SKIP "$TESTNAME SKIP: no policy with an opp-peak-kBps table and two distinct OPP peaks was measured (see the [KPI] lines above)"
test_result_finish
