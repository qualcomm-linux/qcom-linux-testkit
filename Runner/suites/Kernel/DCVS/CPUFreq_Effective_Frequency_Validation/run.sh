#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Check that every CPUFreq frequency requested through the userspace
# governor is the one the CPUs run, not only the one sysfs accepted. Per
# policy, frequencies spread over its non-boost table are requested with
# the other policies held at their lowest frequency (one shared rail or L3
# then follows the policy under test), and the policy's CPU stays busy:
# - cpuinfo_cur_freq, the driver's ->get() (the qcom-cpufreq-hw LUT or LMh
#   vote, the SCMI PERF_LEVEL_GET answer), must report the request within
#   one table level on every sample and never leave
#   cpuinfo_min_freq..cpuinfo_max_freq;
# - the speed of a pinned loop (iterations per tick of a doubled run minus
#   a single run, so the fixed cost of a timed run cancels; the iteration
#   count scales with the requested frequency, so every run takes about
#   --work-ms) must follow the frequency ratio to the highest unthrottled
#   request within --tolerance-percent, which does not trust any frequency
#   the kernel reports.
# A request held below its value by a cpufreq cooling device or a firmware
# limit, or one during which the qcom-cpufreq-hw LMh interrupt fired, is
# not judged. The loop runs on the last allowed CPU of the policy, away
# from CPU0's interrupts and the shell. Every policy is saved with
# cpufreq_policy_save and restored with cpufreq_saved_policies_restore; a
# policy with an active cpufreq cooling device at the save keeps its limits
# and is only asked for table frequencies inside them.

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
. "$TOOLS/lib_performance.sh"

TESTNAME="CPUFreq_Effective_Frequency_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

POLICIES=""
OPPS=8
SAMPLES=3
WORK_MS=800
TOLERANCE=10
TEST_RUN_TIMEOUT=10
TIME_BUDGET=900

usage() {
    cat <<EOF
Usage: $0 [options]

  --policies LIST          CPUFreq policies to check, such as "policy0 policy4"
                           (default: every policy)
  --opps N                 Frequencies per policy, spread over the non-boost
                           table, 2 to 32 (default $OPPS)
  --samples N              cpuinfo_cur_freq readings and loop runs per
                           frequency, 1 to 10 (default $SAMPLES)
  --work-ms N              Loop run time at the highest frequency, 100 to 5000
                           (default $WORK_MS); each sample also runs the loop
                           twice as long, and the difference is the loop time
  --tolerance-percent N    Allowed deviation of the loop speed from the
                           frequency ratio, 1 to 50 (default $TOLERANCE)
  --timeout S              Bound for each frequency request and its readback,
                           2 to 120 s (default $TEST_RUN_TIMEOUT); a loop run
                           gets at least the time it needs at the lowest
                           frequency checked
  --time-budget S          Run time after which no further frequency is
                           started, 60 to 3600 s (default $TIME_BUDGET)
EOF
}

# parse_args <arguments...>
# Set the options above; a malformed option is a FAIL.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            --policies|--opps|--samples|--work-ms|--tolerance-percent|--timeout|--time-budget)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL: $1 needs a value, see --help"
                case "$1" in
                    --policies) POLICIES=$2 ;;
                    --opps) OPPS=$2 ;;
                    --samples) SAMPLES=$2 ;;
                    --work-ms) WORK_MS=$2 ;;
                    --tolerance-percent) TOLERANCE=$2 ;;
                    --timeout) TEST_RUN_TIMEOUT=$2 ;;
                    *) TIME_BUDGET=$2 ;;
                esac
                shift 2
                ;;
            *)
                test_result_finish FAIL "$TESTNAME FAIL: unknown option $1, see --help"
                ;;
        esac
    done
}

# restore_policies
# TEST_RUN_CLEANUP callback: restore every saved policy that the run
# changed (cpufreq_saved_policies_restore).
restore_policies() {
    cpufreq_saved_policies_restore "$TEST_RUN_DIR/policies"
}

# set_frequency <policy> <kHz>
# cpu_set_frequency, then, on the first request of a policy whose limits
# were widened, cpufreq_policy_saved_max_check: a saved maximum that another
# freq QoS cap held (an SCMI firmware limit) is not restored as the user
# limit.
set_frequency() {
    sf_saved="$TEST_RUN_DIR/policies/${1##*/}"
    cpu_set_frequency "$1" "$2" || return 1
    [ ! -f "$sf_saved/cooling" ] && [ ! -f "$sf_saved/max-checked" ] || return 0
    : >"$sf_saved/max-checked"
    sf_note=$(cpufreq_policy_saved_max_check "$sf_saved") && log_warn "$sf_note"
    return 0
}

parse_args "$@"
is_decimal_in_range "$OPPS" 2 32 || test_result_finish FAIL "$TESTNAME FAIL: --opps must be 2 to 32, got '$OPPS'"
is_decimal_in_range "$SAMPLES" 1 10 || test_result_finish FAIL "$TESTNAME FAIL: --samples must be 1 to 10, got '$SAMPLES'"
is_decimal_in_range "$WORK_MS" 100 5000 || test_result_finish FAIL "$TESTNAME FAIL: --work-ms must be 100 to 5000, got '$WORK_MS'"
is_decimal_in_range "$TOLERANCE" 1 50 || test_result_finish FAIL "$TESTNAME FAIL: --tolerance-percent must be 1 to 50, got '$TOLERANCE'"
is_decimal_in_range "$TEST_RUN_TIMEOUT" 2 120 || test_result_finish FAIL "$TESTNAME FAIL: --timeout must be 2 to 120, got '$TEST_RUN_TIMEOUT'"
is_decimal_in_range "$TIME_BUDGET" 60 3600 || test_result_finish FAIL "$TESTNAME FAIL: --time-budget must be 60 to 3600, got '$TIME_BUDGET'"

START_S=$(get_monotonic_seconds)
test_run_start
log_info "Settings: policies=${POLICIES:-all} opps=$OPPS samples=$SAMPLES work_ms=$WORK_MS tolerance=${TOLERANCE}% timeout=${TEST_RUN_TIMEOUT}s time_budget=${TIME_BUDGET}s"
log_info "kernel=$(uname -r) model=$(tr -d '\000' 2>/dev/null </proc/device-tree/model)"

if [ "$(id -u)" -ne 0 ]; then
    test_result_record SKIP "Requesting frequencies needs root to write scaling_governor and scaling_setspeed (uid $(id -u)), run it as root"
    test_run_finish
fi
test_require_commands taskset awk sort || test_run_finish
# Settle the wall clock once before the first measurement (RTC, then the
# kernel build time, then a running time sync); durations stay on the
# monotonic clock, since the wall clock can still step at NTP sync.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true
select_rc=0
SELECTED=$(cpufreq_select_policies "$POLICIES") || select_rc=$?
case "$select_rc" in
    0) ;;
    4) test_run_finish SKIP "$SELECTED" ;;
    *) test_run_finish FAIL "--policies or CPUFreq registration: $SELECTED" ;;
esac
allowed=$(cpu_allowed_cpus)
[ -n "$allowed" ] || test_run_finish SKIP "No online CPU is permitted by this process's affinity (Cpus_allowed_list), no loop can be pinned"
log_info "Online CPUs allowed: $(printf '%s\n' "$allowed" | tr '\n' ' ')"

ROOT=$(cpufreq_cpu_root)
mkdir -p "$TEST_RUN_DIR/policies" || test_run_finish FAIL "Cannot create $TEST_RUN_DIR/policies"
# Every policy with the userspace governor is saved, also the ones not
# checked: they are held at their lowest frequency while another one is.
for p in "$ROOT"/cpufreq/policy[0-9]*; do
    [ -d "$p" ] || continue
    if ! grep -qw userspace "$p/scaling_available_governors" 2>/dev/null || [ ! -w "$p/scaling_setspeed" ]; then
        case " $SELECTED " in
            *" ${p##*/} "*) test_result_record SKIP "${p##*/} offers no userspace governor ([$(cat "$p/scaling_available_governors" 2>/dev/null)], CONFIG_CPU_FREQ_GOV_USERSPACE), no frequency can be requested" ;;
        esac
        continue
    fi
    saved="$TEST_RUN_DIR/policies/${p##*/}"
    state=$(cpufreq_policy_save "$p" "$saved") ||
        test_run_finish FAIL "${p##*/} could not be saved ($(cpu_policy_limit_evidence "$p")), it could not be restored after the run"
    log_info "[${p##*/}] saved: $state"
    # scaling_max_freq reads an active cooling device's cap, not the user
    # limit, so cpu_set_frequency leaves the limits of that policy alone.
    if [ -f "$saved/cooling" ]; then
        log_warn "${p##*/}: $(cat "$saved/cooling") hold(s) a freq QoS cap (scaling_max_freq $(kv_get "$state" max) kHz), so its limits are left as they are and only table frequencies inside them are requested"
    fi
done
# shellcheck disable=SC2034 # Consumed by test_run_cleanup.
TEST_RUN_CLEANUP=restore_policies

mark=$(kernel_log_mark 2>/dev/null || printf '0\n')
longest=0
policy_longest=0
for pol in $SELECTED; do
    saved="$TEST_RUN_DIR/policies/$pol"
    [ -d "$saved" ] || continue
    p="$ROOT/cpufreq/$pol"
    # The estimate is the longest policy checked so far.
    if ! time_budget_fits "$START_S" "$TIME_BUDGET" "$policy_longest" >/dev/null; then
        test_result_record FAIL "$pol not checked: the --time-budget of $TIME_BUDGET s would be exceeded ($(time_budget_fits "$START_S" "$TIME_BUDGET" 0) s used, the longest policy so far took $policy_longest s); raise --time-budget or lower --opps"
        continue
    fi
    pol_t0=$(get_monotonic_seconds)
    # The last allowed CPU of the policy: CPU0 takes most interrupts and
    # runs the shell and this runner's forks.
    cpu=$(awk -v allowed="$(printf '%s\n' "$allowed" | tr '\n' ' ')" '
        BEGIN { n = split(allowed, list, " "); for (i = 1; i <= n; i++) ok[list[i]] = 1 }
        { for (i = 1; i <= NF; i++) if ($i in ok) last = $i }
        END { if (last != "") print last }' "$p/affected_cpus" 2>/dev/null)
    if [ -z "$cpu" ]; then
        test_result_record SKIP "$pol has no online CPU this process may run on (affected_cpus [$(cat "$p/affected_cpus" 2>/dev/null)]), no loop can be pinned"
        continue
    fi
    table=$(cat "$p/scaling_available_frequencies" 2>/dev/null)
    boost=$(cat "$p/scaling_boost_frequencies" 2>/dev/null || true)
    # Boost frequencies are left out: they depend on the boost switch and
    # on how many CPUs are busy.
    printf '%s\n' "$boost" | tr ' ' '\n' >"$TEST_RUN_DIR/$pol-boost.txt"
    freqs=$(cpufreq_policy_spread_freqs "$p" "$OPPS" | grep -vxF -f "$TEST_RUN_DIR/$pol-boost.txt" | sort -rn | tr '\n' ' ')
    if [ -f "$saved/cooling" ]; then
        state=$(cat "$saved/original_state")
        lo_lim=$(kv_get "$state" min)
        hi_lim=$(kv_get "$state" max)
        inside=$(printf '%s\n' "$freqs" | tr ' ' '\n' | awk -v lo="$lo_lim" -v hi="$hi_lim" '$1 >= lo && $1 <= hi' | tr '\n' ' ')
        log_info "[$pol] limits $lo_lim..$hi_lim kHz are kept while $(cat "$saved/cooling") is active: checking [$inside] of [$freqs]"
        freqs=$inside
    fi
    if [ "$(printf '%s\n' "$freqs" | wc -w | tr -d ' ')" -lt 2 ]; then
        test_result_record SKIP "$pol lists fewer than two non-boost frequencies (scaling_available_frequencies [$table]), no request can move it"
        continue
    fi
    imin=$(cat "$p/cpuinfo_min_freq" 2>/dev/null)
    imax=$(cat "$p/cpuinfo_max_freq" 2>/dev/null)
    source=$(cpufreq_policy_cur_source "$p")
    lmh=$(cpufreq_policy_lmh_irq_name "$p" || true)
    driver=$(cat "$p/scaling_driver" 2>/dev/null)
    log_info "[$pol] driver=$driver measurement CPU$cpu (last allowed of affected_cpus) related=[$(cat "$p/related_cpus" 2>/dev/null)] cpuinfo=$imin..$imax table=[$table] boost=[${boost}] checked=[$freqs] current_frequency_source=[$source] lmh_irq=${lmh:-none}"
    # What the readback reflects: hw_vote is the hardware or firmware
    # frequency, request_path the request read back (qcom-cpufreq-hw
    # without LMh returns the LUT entry it was asked for).
    case "$source" in
        "cpuinfo_cur_freq hw_vote "*)
            hw_readback=1
            readback_class="cpuinfo_cur_freq, measured by ${source##* }"
            ;;
        "cpuinfo_cur_freq "*)
            hw_readback=1
            readback_class="cpuinfo_cur_freq, the request read back (${source##* }), not a measurement"
            log_warn "[$pol] cpuinfo_cur_freq reads the requested LUT entry back ($source): the loop speed is the evidence that the frequency was applied"
            ;;
        *)
            hw_readback=0
            readback_class=""
            log_warn "[$pol] cpuinfo_cur_freq is not usable ($source): the readback only shows the request, the loop speed is the only proof the frequency was applied"
            ;;
    esac
    attr=scaling_cur_freq
    [ "$hw_readback" -eq 0 ] || attr=cpuinfo_cur_freq

    # The other policies run at their lowest frequency.
    for peer in "$TEST_RUN_DIR"/policies/*; do
        [ "$peer" != "$saved" ] || continue
        peer_p=$(cat "$peer/path")
        peer_lo=$(tr ' ' '\n' <"$peer_p/scaling_available_frequencies" | awk '/^[0-9]+$/ && $1 > 0' | sort -n | head -n 1)
        [ -n "$peer_lo" ] || continue
        set_frequency "$peer_p" "$peer_lo" ||
            test_result_record FAIL "${peer_p##*/} could not be held at its lowest frequency $peer_lo kHz while $pol is checked: $(cpu_policy_limit_evidence "$peer_p")"
    done

    # Loop iterations that run about --work-ms at the highest frequency.
    top=${freqs%% *}
    iterations=20000
    if set_frequency "$p" "$top"; then
        sleep 1
        while :; do
            cpu_timed_loop "$cpu" "$iterations" "$pol-calibrate" >/dev/null 2>&1 || break
            ticks=$(cat "$TEST_RUN_DIR/$pol-calibrate.log" 2>/dev/null)
            is_decimal_in_range "$ticks" 1 100000 || ticks=0
            if [ "$ticks" -ge "$((WORK_MS / 20))" ] || [ "$iterations" -ge 100000000 ]; then
                break
            fi
            iterations=$((iterations * 2))
        done
        is_decimal_in_range "${ticks:-0}" 1 100000 && iterations=$((iterations * (WORK_MS / 10) / ticks))
    fi
    # Each frequency f runs iterations*f/top iterations, about --work-ms
    # when the request is applied. The bound is twice the time the full
    # count would take at the lowest frequency (and at least --timeout),
    # so a request that runs slower than asked still ends with a time.
    low=$(printf '%s\n' "${freqs% }" | tr ' ' '\n' | tail -n 1)
    loop_timeout=$(awk -v w="$WORK_MS" -v t="$top" -v l="$low" -v m="$TEST_RUN_TIMEOUT" 'BEGIN {
        s = int(w * t / l / 1000 * 2) + 2
        print (s > m) ? s : m
    }')
    request_timeout=$TEST_RUN_TIMEOUT
    log_info "[$pol] loop of $iterations iterations at $top kHz (about $WORK_MS ms), scaled by f/$top kHz at each frequency f, each run bounded to ${loop_timeout}s (at least --timeout)"

    rows="$TEST_RUN_DIR/$pol-opps.tsv"
    # ticks is the run time of the doubled loop minus that of the single
    # loop, so the fixed cost of a timed run (process start, the closing
    # /proc/uptime read) cancels out; run_n, run_2n and fixed show it.
    # iters is the iteration count of the single loop at that frequency.
    printf 'freq\tticks\tthrottle\treadback\tvalues\tavg\trun_n\trun_2n\tfixed\titers\n' >"$rows"
    out_of_range=""
    oor_obs=""
    oor_req=""
    for f in $freqs; do
        t0=$(get_monotonic_seconds)
        if ! time_budget_fits "$START_S" "$TIME_BUDGET" "$longest" >/dev/null; then
            test_result_record FAIL "$pol: stopped before $f kHz, the --time-budget of $TIME_BUDGET s would be exceeded (longest frequency step $longest s); raise --time-budget or lower --opps"
            break
        fi
        irq0=""
        [ -z "$lmh" ] || irq0=$(interrupt_action_total "$lmh" 2>/dev/null)
        if ! set_frequency "$p" "$f"; then
            test_result_record FAIL "$pol rejected the table frequency $f kHz through the userspace governor: $(cpu_policy_limit_evidence "$p")"
            continue
        fi
        tol=$(cpufreq_level_tolerance_pct "$f" "$table")
        readback=ok
        cpu_frequency_samples "$p" "$cpu" "$f" "$pol-f$f" "$SAMPLES" "$tol" "$attr" >/dev/null 2>&1 || readback=bad
        { sed -n 's/.* observed=\([^ ]*\) .*/\1/p' "$TEST_RUN_DIR/$pol-f$f-settling.log"; cat "$TEST_RUN_DIR/$pol-f$f.log"; } >"$TEST_RUN_DIR/$pol-f$f-readings.txt" 2>/dev/null
        values=$(sort -n -u "$TEST_RUN_DIR/$pol-f$f-readings.txt" | tr '\n' ',')
        values=${values%,}
        if [ "$hw_readback" -eq 1 ]; then
            bad_value=$(awk -v lo="$imin" -v hi="$imax" '$1 ~ /^[0-9]+$/ && ($1 < lo || $1 > hi) { print; exit }' "$TEST_RUN_DIR/$pol-f$f-readings.txt")
            if [ -n "$bad_value" ]; then
                out_of_range="${out_of_range:+$out_of_range; }requested $f kHz, read $bad_value kHz"
                [ -n "$oor_obs" ] || { oor_obs=$bad_value; oor_req=$f; }
            fi
        fi
        # cpuinfo_avg_freq: the arm64 activity monitors' average frequency
        # of the CPU, read while it is busy.
        avg=-
        if [ -r "$p/cpuinfo_avg_freq" ] && pinned_busy_loop_start "$cpu" 5; then
            # shellcheck disable=SC2034 # Stopped by test_run_cleanup on an early exit.
            TEST_RUN_LOAD_PIDS=$PINNED_BUSY_LOOP_PID
            sleep 0.3 2>/dev/null || sleep 1
            : >"$TEST_RUN_DIR/$pol-f$f-avg.txt"
            s=1
            while [ "$s" -le "$SAMPLES" ]; do
                cat "$p/cpuinfo_avg_freq" >>"$TEST_RUN_DIR/$pol-f$f-avg.txt" 2>/dev/null
                sleep 0.1 2>/dev/null || sleep 1
                s=$((s + 1))
            done
            kill "$PINNED_BUSY_LOOP_PID" 2>/dev/null
            wait "$PINNED_BUSY_LOOP_PID" 2>/dev/null
            # shellcheck disable=SC2034 # Read by test_run_cleanup.
            TEST_RUN_LOAD_PIDS=""
            avg=$(numeric_min_median_max "$TEST_RUN_DIR/$pol-f$f-avg.txt" 2>/dev/null | awk 'NF == 4 { printf "%d\n", $3 }')
            avg=${avg:--}
        fi
        # Alternate single and doubled loop runs, keep the best of each.
        n_f=$(awk -v n="$iterations" -v f="$f" -v t="$top" 'BEGIN { v = int(n * f / t + 0.5); print (v < 1) ? 1 : v }')
        best=""
        best2=""
        s=1
        while [ "$s" -le "$SAMPLES" ]; do
            TEST_RUN_TIMEOUT=$loop_timeout
            if cpu_timed_loop "$cpu" "$n_f" "$pol-w$f-$s" >/dev/null 2>&1; then
                t=$(cat "$TEST_RUN_DIR/$pol-w$f-$s.log" 2>/dev/null)
                if is_decimal_in_range "$t" 1 100000 && { [ -z "$best" ] || [ "$t" -lt "$best" ]; }; then
                    best=$t
                fi
            fi
            TEST_RUN_TIMEOUT=$((loop_timeout * 2))
            if cpu_timed_loop "$cpu" "$((n_f * 2))" "$pol-w2x$f-$s" >/dev/null 2>&1; then
                t=$(cat "$TEST_RUN_DIR/$pol-w2x$f-$s.log" 2>/dev/null)
                if is_decimal_in_range "$t" 1 100000 && { [ -z "$best2" ] || [ "$t" -lt "$best2" ]; }; then
                    best2=$t
                fi
            fi
            s=$((s + 1))
        done
        TEST_RUN_TIMEOUT=$request_timeout
        loop="-"
        fixed="-"
        if [ -n "$best" ] && [ -n "$best2" ] && [ "$best2" -gt "$best" ]; then
            loop=$((best2 - best))
            fixed=$((best - loop))
        fi
        thr=""
        if [ -n "$lmh" ]; then
            irq1=$(interrupt_action_total "$lmh" 2>/dev/null)
            [ "${irq1:-0}" = "${irq0:-0}" ] || thr="lmh_irq+$((${irq1:-0} - ${irq0:-0}))"
        fi
        if held=$(cpufreq_policy_request_held "$p" "$f"); then
            thr="${thr:+$thr }$held"
        fi
        throttle=${thr:--}
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$f" "$loop" "$throttle" "$readback" "${values:--}" "$avg" "${best:--}" "${best2:--}" "$fixed" "$n_f" >>"$rows"
        log_info "[$pol] $f kHz: readback=$readback (within ${tol}%) $attr readings [$values] cpuinfo_avg_freq=$avg loop=$loop cs for $n_f iterations (runs ${best:-none} and ${best2:-none} cs, fixed cost $fixed cs) throttle=$throttle"
        step=$(($(get_monotonic_seconds) - t0))
        [ "$step" -le "$longest" ] || longest=$step
    done
    pol_s=$(($(get_monotonic_seconds) - pol_t0))
    [ "$pol_s" -le "$policy_longest" ] || policy_longest=$pol_s
    log_info "[$pol] checked in $pol_s s"
    log_file_with_label "$pol-OPPS" "$rows" 40

    if [ -n "$out_of_range" ]; then
        test_result_record FAIL "$pol cpuinfo_cur_freq left cpuinfo_min_freq..cpuinfo_max_freq ($imin..$imax kHz): $out_of_range$(cpufreq_known_defect_note "$p" "$oor_obs" "$oor_req")"
    elif [ "$hw_readback" -eq 1 ]; then
        test_result_record PASS "$pol cpuinfo_cur_freq stayed within $imin..$imax kHz on every reading"
    fi
    judged=$(awk -F '\t' 'NR > 1 && $3 == "-"' "$rows" | wc -l | tr -d ' ')
    if [ "$judged" -eq 0 ]; then
        test_result_record SKIP "$pol: thermal or firmware limits (another owner) held every request below its value or throttled it ($(awk -F '\t' 'NR > 1 { printf "%s:%s; ", $1, $3 }' "$rows")); cool the board or check its thermal limits"
        continue
    fi
    # shellcheck disable=SC2034 # Read by test_run_finish.
    TEST_RUN_VALIDATED=1
    not_applied=$(awk -F '\t' 'NR > 1 && $3 == "-" && $4 != "ok" { printf "%s kHz read [%s]; ", $1, $5 }' "$rows")
    # The known defect matching the first request not followed, by its
    # highest reading; the loop speed and average checks share its cause.
    known=""
    if [ -n "$not_applied" ]; then
        na=$(awk -F '\t' 'NR > 1 && $3 == "-" && $4 != "ok" { n = split($5, v, ","); m = ""; for (i = 1; i <= n; i++) if (v[i] ~ /^[0-9]+$/ && (m == "" || v[i] + 0 > m + 0)) m = v[i]; print $1, m; exit }' "$rows")
        known=$(cpufreq_known_defect_note "$p" "${na#* }" "${na% *}")
    fi
    if [ -z "$not_applied" ]; then
        if [ "$hw_readback" -eq 1 ]; then
            test_result_record PASS "$pol: every unthrottled request ($judged) is reported by $readback_class within one table level on all $SAMPLES readings"
        fi
    else
        test_result_record FAIL "$pol: the frequency read back does not follow the request within one table level: ${not_applied%; }$known"
    fi
    avg_off=$(awk -F '\t' -v tol="$TOLERANCE" 'NR > 1 && $3 == "-" && $6 ~ /^[0-9]+$/ {
        d = ($6 - $1) * 100 / $1
        if (d > tol || d < -tol) printf "%s kHz averaged %s kHz (%+.1f%%); ", $1, $6, d
    }' "$rows")
    if [ -n "$avg_off" ]; then
        test_result_record FAIL "$pol: the activity monitor average frequency (cpuinfo_avg_freq) of the busy CPU$cpu is not the request within ${TOLERANCE}%: ${avg_off%; }$known"
    elif awk -F '\t' 'NR > 1 && $3 == "-" && $6 ~ /^[0-9]+$/ { found = 1 } END { exit !found }' "$rows"; then
        test_result_record PASS "$pol: cpuinfo_avg_freq of the busy CPU$cpu is every unthrottled request within ${TOLERANCE}%"
    fi
    ref=$(awk -F '\t' 'NR > 1 && $3 == "-" && $2 ~ /^[0-9]+$/ { print $1, $2; exit }' "$rows")
    # The reference's iteration count: every run time is scaled to it.
    ref_n=$(awk -F '\t' 'NR > 1 && $3 == "-" && $2 ~ /^[0-9]+$/ { print $10; exit }' "$rows")
    if [ -z "$ref" ] || [ "$(awk -F '\t' 'NR > 1 && $3 == "-" && $2 ~ /^[0-9]+$/' "$rows" | wc -l)" -lt 2 ]; then
        test_result_record FAIL "$pol: the pinned loop did not complete, single and doubled, at two unthrottled frequencies, its speed cannot be compared (run_n and run_2n columns of $pol-OPPS above)"
        continue
    fi
    if [ "${ref#* }" -lt 20 ]; then
        test_result_record FAIL "$pol: the loop ran only ${ref#* } cs at ${ref% *} kHz, too short for the 10 ms /proc/uptime resolution, so its speed was not measured; raise --work-ms"
        continue
    fi
    devs=""
    off=""
    while IFS="$(printf '\t')" read -r f t thr _ _ _ _ _ _ n_f; do
        if [ "$f" = freq ] || [ "$thr" != "-" ] || ! is_decimal_in_range "$t" 1 100000 || ! is_decimal_in_range "$n_f" 1 1000000000; then
            continue
        fi
        # Run time at f for the reference's iteration count: ticks scale
        # with ref/f.
        t=$(awk -v t="$t" -v n="$ref_n" -v m="$n_f" 'BEGIN { if (n <= 0 || m <= 0) exit 1; printf "%.2f\n", t * n / m }') || continue
        d=$(cpu_runtime_ratio_deviation "$t" "${ref#* }" "$f" "${ref% *}") || continue
        devs="$devs $f:$d%"
        awk -v d="$d" -v tol="$TOLERANCE" 'BEGIN { exit !(d > tol) }' && off="$off $f kHz ${d}%;"
    done <"$rows"
    log_info "[$pol] loop run-time ratio deviation from the frequency ratio to ${ref% *} kHz:$devs"
    if [ -n "$off" ]; then
        test_result_record FAIL "$pol: the loop speed does not follow the requested frequency within ${TOLERANCE}% of the ratio to ${ref% *} kHz:${off%;}, the hardware runs another frequency than the one requested$known"
    else
        test_result_record PASS "$pol: the loop speed follows every unthrottled requested frequency within ${TOLERANCE}% ($devs )"
    fi
done

klog_rc=0
klog=$(cpufreq_kernel_log_errors "$mark" "$TEST_RUN_DIR") || klog_rc=$?
case "$klog_rc" in
    0) log_info "Kernel log: no cpufreq fault or driver error during the run" ;;
    1)
        log_file_with_label_escaped CPUFREQ-KERNEL "$TEST_RUN_DIR/kernel-cpufreq-errors.log" 40
        test_result_record FAIL "The kernel logged cpufreq errors during the run: $klog"
        ;;
    *) log_warn "Kernel log unreadable, the cpufreq kernel error check was not done" ;;
esac
test_run_finish
