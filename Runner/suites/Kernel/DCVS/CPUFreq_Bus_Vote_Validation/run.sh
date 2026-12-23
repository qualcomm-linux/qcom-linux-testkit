#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the CPU-to-memory bandwidth votes that qcom-cpufreq-hw casts with
# every CPU frequency change on SoCs whose CPU OPP tables carry
# opp-peak-kBps (qcom_cpufreq_set_bw() -> dev_pm_opp_set_opp() ->
# icc_set_bw()). Every CPUFreq policy is pinned in turn to frequencies spread
# over its table through scaling_min_freq and scaling_max_freq, the user ABI
# of CPU DVFS, and the interconnect requests of the policy CPU must carry the
# peaks of exactly the OPP it runs at, rise with the frequency, and follow
# the restored limits at the end.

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

TESTNAME="CPUFreq_Bus_Vote_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
STEPS=4
SETTLE_MS=300
LIMITS=""

usage() {
    cat <<EOF2
Usage: $0 [options]

  --steps N       Frequencies per policy, spread from the lowest to the highest (default $STEPS)
  --settle-ms N   Wait after each frequency change before reading the votes (default $SETTLE_MS)
EOF2
}

# parse_args <arguments...>
# Set the options above from the command line; exits 2 on an invalid option.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --steps|--settle-ms)
                [ "$#" -ge 2 ] || {
                    usage >&2
                    exit 2
                }
                case "$1" in
                    --steps) STEPS=$2 ;;
                    *) SETTLE_MS=$2 ;;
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

# restore_limits
# Write back the scaling_min_freq and scaling_max_freq of every policy this
# run changed, as recorded in LIMITS, with cpufreq_set_limits, which orders the
# writes and checks the read-back. Returns 1 when a limit was not restored.
# shellcheck disable=SC2317
restore_limits() {
    [ -s "${LIMITS:-}" ] || return 0
    rl_rc=0
    while read -r rl_p rl_min rl_max; do
        [ -n "$rl_p" ] || continue
        if ! cpufreq_set_limits "$rl_p" "$rl_min" "$rl_max" 2>/dev/null; then
            log_warn "${rl_p##*/}: limits not restored to $rl_min/$rl_max kHz, they read $(read_first_line "$rl_p/scaling_min_freq")/$(read_first_line "$rl_p/scaling_max_freq") kHz"
            rl_rc=1
        fi
    done <"$LIMITS"
    return "$rl_rc"
}

# cleanup
# Restores the CPUFreq limits this run changed.
# shellcheck disable=SC2317
cleanup() {
    restore_limits || true
    return 0
}
trap cleanup 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM

case "$STEPS" in
    ''|*[!0-9]*|0|1) test_result_finish FAIL "$TESTNAME FAIL: --steps must be an integer of at least 2, got '$STEPS'" ;;
esac
case "$SETTLE_MS" in
    ''|*[!0-9]*) test_result_finish FAIL "$TESTNAME FAIL: --settle-ms must be an integer, got '$SETTLE_MS'" ;;
esac

log_info "-------------------- Starting $TESTNAME --------------------"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort readlink cat od tr; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities (awk grep sed sort readlink cat od tr) are missing from the image"
fi
OUT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $SCRIPT_DIR/results"
log_info "Evidence: $OUT_DIR"
LIMITS="$OUT_DIR/limits.txt"
: >"$LIMITS"

if ! icc_dir=$(interconnect_debugfs_dir); then
    test_result_finish SKIP "$TESTNAME SKIP: /sys/kernel/debug/interconnect/interconnect_summary is not readable, mount debugfs on /sys/kernel/debug (CONFIG_DEBUG_FS, CONFIG_INTERCONNECT) to read the CPU votes"
fi
SUMMARY="$icc_dir/interconnect_summary"
settle=$(awk -v ms="$SETTLE_MS" 'BEGIN { printf "%.3f", ms / 1000 }')

# Policies whose CPU votes bandwidth: an OPP table with opp-peak-kBps and
# requests of that CPU device in interconnect_summary.
: >"$OUT_DIR/policies.txt"
for p in /sys/devices/system/cpu/cpufreq/policy[0-9]*; do
    [ -d "$p" ] || continue
    cpu=${p##*policy}
    driver=$(read_first_line "$p/scaling_driver")
    node=$(readlink -f "/sys/devices/system/cpu/cpu$cpu/of_node" 2>/dev/null || true)
    if [ -z "$node" ] || ! dt_opp_table_peaks "$node" >"$OUT_DIR/opp-cpu$cpu.txt" 2>/dev/null; then
        log_info "[CPU-BW] ${p##*/} (CPU$cpu, $driver): its OPP table has no opp-peak-kBps, it casts no bandwidth vote"
        continue
    fi
    if ! interconnect_summary_consumer_rows "$SUMMARY" "cpu$cpu" >"$OUT_DIR/rows-cpu$cpu.txt"; then
        test_result_record FAIL "${p##*/} (CPU$cpu, $driver): the OPP table carries opp-peak-kBps but cpu$cpu has no request in interconnect_summary, its interconnect paths were not attached (dev_pm_opp_of_find_icc_paths)"
        continue
    fi
    if [ ! -w "$p/scaling_max_freq" ] || [ ! -w "$p/scaling_min_freq" ]; then
        test_result_record SKIP "${p##*/}: scaling_min_freq or scaling_max_freq is not writable, the frequency cannot be pinned"
        continue
    fi
    printf '%s %s %s\n' "$p" "$(read_first_line "$p/scaling_min_freq")" "$(read_first_line "$p/scaling_max_freq")" >>"$LIMITS"
    printf '%s %s\n' "$p" "$cpu" >>"$OUT_DIR/policies.txt"
    log_info "[CPU-BW] ${p##*/} (CPU$cpu, $driver, CPUs $(read_first_line "$p/related_cpus")): $(awk 'END { print NR }' "$OUT_DIR/opp-cpu$cpu.txt") OPPs with $(awk '{ print NF - 1; exit }' "$OUT_DIR/opp-cpu$cpu.txt") path peak(s), requests on nodes $(awk '{ printf "%s ", $2 }' "$OUT_DIR/rows-cpu$cpu.txt")"
done
[ -s "$OUT_DIR/policies.txt" ] ||
    test_result_finish SKIP "$TESTNAME SKIP: no CPU OPP table carries opp-peak-kBps, CPU DVFS casts no bandwidth vote on this SoC (its CPU-to-memory bandwidth is voted by qcom-bwmon)"

LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
while read -r p cpu; do
    pol=${p##*/}
    freqs=$(cpufreq_policy_spread_freqs "$p" "$STEPS" | tr '\n' ' ')
    [ -n "$freqs" ] || {
        test_result_record FAIL "$pol lists no scaling_available_frequencies"
        continue
    }
    bad=""
    checked=0
    prev_max=0
    rising=1
    for req in $freqs; do
        # The policy may clamp a write (a boost frequency with boost off, an
        # LMh or thermal limit). cpufreq_set_limits stops at the clamped
        # limit, so pin both limits once more at the frequency the maximum
        # read back and judge that frequency.
        cpufreq_set_limits "$p" "$req" "$req" 2>/dev/null || :
        f=$(read_first_line "$p/scaling_max_freq")
        if [ -n "$f" ] && [ "$f" != "$req" ]; then
            cpufreq_set_limits "$p" "$f" "$f" 2>/dev/null || :
            f=$(read_first_line "$p/scaling_max_freq")
        fi
        pmin=$(read_first_line "$p/scaling_min_freq")
        if [ -z "$f" ] || [ "$pmin" != "$f" ]; then
            bad="${bad:+$bad; }$req kHz could not be pinned, scaling_min_freq/scaling_max_freq read back ${pmin:-?}/${f:-?} kHz"
            continue
        fi
        [ "$f" = "$req" ] || log_info "[CPU-BW] $pol: $req kHz requested, the policy clamped it to $f kHz, pinned and judged at $f kHz"
        sleep "$settle" 2>/dev/null || sleep 1
        cur=$(read_first_line "$p/scaling_cur_freq")
        cat "$SUMMARY" >"$OUT_DIR/summary-$pol-$f.txt" 2>/dev/null
        got=$(interconnect_summary_consumer_rows "$OUT_DIR/summary-$pol-$f.txt" "cpu$cpu" | awk '{ print $4 }' | sort -n -u | tr '\n' ' ')
        # qcom_cpufreq_set_bw() votes the OPP of the requested frequency; the
        # hardware may run lower under an LMh limit, which is logged.
        want=$(awk -v hz="$((f * 1000))" '$1 == hz { for (i = 2; i <= NF; i++) print $i }' "$OUT_DIR/opp-cpu$cpu.txt" | sort -n -u | tr '\n' ' ')
        log_info "[CPU-BW] $pol pinned $f kHz, runs $cur kHz: cpu$cpu votes peak kBps $(interconnect_summary_consumer_rows "$OUT_DIR/summary-$pol-$f.txt" "cpu$cpu" | awk '{ printf "%s=%s ", $2, $4 }')expected ${want:-none}"
        if [ -z "$want" ]; then
            log_warn "$pol: $f kHz is not an OPP of the CPU$cpu device-tree table, that step cannot be judged"
            continue
        fi
        checked=$((checked + 1))
        if [ "$got" != "$want" ]; then
            bad="${bad:+$bad; }pinned at $f kHz (running $cur kHz) cpu$cpu votes peaks ${got:-none}, its OPP has $want"
        fi
        top=$(printf '%s\n' "$got" | awk '{ print $NF + 0 }')
        [ "$top" -ge "$prev_max" ] || rising=0
        prev_max=$top
    done
    if [ "$checked" -eq 0 ]; then
        test_result_record SKIP "$pol: none of the pinned frequencies ($freqs kHz) is an OPP of the CPU$cpu device-tree table"
    elif [ -n "$bad" ]; then
        test_result_record FAIL "$pol bandwidth votes do not follow its CPU OPPs: $bad"
    elif [ "$rising" -eq 0 ]; then
        test_result_record FAIL "$pol highest CPU bandwidth vote fell while its frequency rose over $freqs kHz"
    else
        test_result_record PASS "$pol casts exactly the opp-peak-kBps of its OPP at $checked frequencies ($freqs kHz), rising with the frequency"
    fi
done <"$OUT_DIR/policies.txt"

# The restored limits hand the policy back to its governor, whose votes are
# still OPP peaks.
if restore_limits; then
    sleep "$settle" 2>/dev/null || sleep 1
    off=""
    while read -r p cpu; do
        cur=$(read_first_line "$p/scaling_cur_freq")
        got=$(interconnect_summary_consumer_rows "$SUMMARY" "cpu$cpu" | awk '{ print $4 }' | sort -n -u | tr '\n' ' ')
        # The governor's last request is not readable, so the votes must be the
        # peaks of one OPP of the table.
        match=$(while read -r hz peaks; do
            # shellcheck disable=SC2086 # One peak cell per word.
            [ "$(printf '%s\n' $peaks | sort -n -u | tr '\n' ' ')" = "$got" ] && printf '%s ' "$((hz / 1000))"
        done <"$OUT_DIR/opp-cpu$cpu.txt")
        log_info "[CPU-BW] ${p##*/} restored, runs $cur kHz: cpu$cpu votes peak kBps ${got:-none}, the peaks of the OPP(s) ${match:-none} kHz"
        [ -n "$match" ] || off="$off ${p##*/}"
    done <"$OUT_DIR/policies.txt"
    if [ -n "$off" ]; then
        test_result_record FAIL "After the limits were restored the votes of$off are not the peaks of any OPP of their table"
    else
        test_result_record PASS "CPUFreq limits restored and the governor's CPU bandwidth votes are OPP peaks"
    fi
else
    test_result_record FAIL "The original CPUFreq limits could not be restored, see $LIMITS"
fi
: >"$LIMITS"

interconnect_kernel_log_check "$LOG_MARK" "$OUT_DIR"
case $? in
    0) test_result_record PASS "Kernel log has no interconnect or CPUFreq bandwidth errors during the test" ;;
    1) test_result_record FAIL "Kernel logged interconnect errors during the test: $(head -n 2 "$OUT_DIR/kernel-faults.log" | tr '\n' ' '), see $OUT_DIR/kernel-faults.log" ;;
    *) log_warn "The kernel log is not readable, errors during the test were not checked" ;;
esac

test_result_finish
