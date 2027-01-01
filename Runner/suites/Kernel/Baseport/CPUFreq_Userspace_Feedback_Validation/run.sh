#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_performance.sh"

TESTNAME="CPUFreq_Userspace_Feedback_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

TEST_RUN_TIMEOUT="60"
TEST_RUN_EXERCISE="0"
TEST_RUN_SAMPLES="5"
TEST_RUN_TOLERANCE="5"
TEST_RUN_LOAD_SECONDS="0"
TEST_RUN_BUDGET="900"

# usage
# Show the suite options and safe defaults.
usage() {
    cat <<EOF
Usage: $0 [options]
Userspace-governor frequency requests across each policy's table with
reported-frequency feedback, thermal/LMh cap detection, a pinned-runtime KPI
and an optional schedutil load ramp.
  --timeout <value> (default: 60, bounds each settling and sampling window)
  --exercise <value> (default: 0)
  --samples <value> (default: 5)
  --tolerance-percent <value> (default: 5)
  --load-seconds <value> (default: 0)
  --budget <value> (default: 900, seconds for all frequency requests; a request starts only if it can end inside it)
  --help
EOF
}

# parse_args <arguments>...
# Reject malformed overrides before runtime discovery or state changes.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_record FAIL "Missing value for $1"
            test_result_finish
        fi
        case "$2" in
            --*)
                test_result_record FAIL "Missing value for $1 before option=$2"
                test_result_finish
                ;;
        esac
        case "$1" in
            --timeout)
                TEST_RUN_TIMEOUT="$2"
                ;;
            --exercise)
                TEST_RUN_EXERCISE="$2"
                ;;
            --samples)
                TEST_RUN_SAMPLES="$2"
                ;;
            --tolerance-percent)
                TEST_RUN_TOLERANCE="$2"
                ;;
            --load-seconds)
                TEST_RUN_LOAD_SECONDS="$2"
                ;;
            --budget)
                TEST_RUN_BUDGET="$2"
                ;;
            *)
                test_result_record FAIL "Unknown option: $1"
                test_result_finish
                ;;
        esac
        shift 2
    done
    if ! is_decimal_in_range "$TEST_RUN_TIMEOUT" 1 600; then
        test_result_record FAIL "Invalid value for --timeout: $TEST_RUN_TIMEOUT"
        test_result_finish
    fi
    if [ "$TEST_RUN_EXERCISE" != 0 ] && [ "$TEST_RUN_EXERCISE" != 1 ]; then
        test_result_record FAIL "Invalid value for --exercise: $TEST_RUN_EXERCISE"
        test_result_finish
    fi
    if ! is_decimal_in_range "$TEST_RUN_SAMPLES" 1 10; then
        test_result_record FAIL "Invalid value for --samples: $TEST_RUN_SAMPLES"
        test_result_finish
    fi
    if ! is_decimal_in_range "$TEST_RUN_TOLERANCE" 1 50; then
        test_result_record FAIL "Invalid value for --tolerance-percent: $TEST_RUN_TOLERANCE"
        test_result_finish
    fi
    if ! is_decimal_in_range "$TEST_RUN_BUDGET" 60 7200; then
        test_result_record FAIL "Invalid value for --budget: $TEST_RUN_BUDGET"
        test_result_finish
    fi
    if [ "$TEST_RUN_BUDGET" -le $((2 * TEST_RUN_TIMEOUT + 5)) ]; then
        test_result_record FAIL "--budget $TEST_RUN_BUDGET must exceed the longest frequency request, 2 x --timeout + 5 = $((2 * TEST_RUN_TIMEOUT + 5)) s"
        test_result_finish
    fi
    if [ "$TEST_RUN_LOAD_SECONDS" != 0 ] && ! is_decimal_in_range "$TEST_RUN_LOAD_SECONDS" 1 300; then
        test_result_record FAIL "Invalid value for --load-seconds: $TEST_RUN_LOAD_SECONDS"
        test_result_finish
    fi
}

# restore_policies
# TEST_RUN_CLEANUP callback: restore every policy cpu_set_frequency changed
# to its cpufreq_policy_snapshot through cpufreq_restore_policy_logged, which
# writes back only the limits this run wrote and leaves a cooling device's
# cap or another writer's limit in place, then retry the restores that
# failed (cpufreq_restore_retry_pending). The helpers keep one policy in
# globals, so each policy's snapshot is loaded from its evidence directory.
# shellcheck disable=SC2034 # The cpufreq_* globals are read by the helpers.
restore_policies() {
    restore_failed=0
    for restore_dir in "$TEST_RUN_DIR"/policies/*; do
        [ -f "$restore_dir/changed" ] || continue
        restore_state=$(cat "$restore_dir/original_state")
        cpufreq_policy=$(cat "$restore_dir/path")
        cpufreq_evidence_dir=$restore_dir
        cpufreq_governor=$(kv_get "$restore_state" governor)
        cpufreq_min=$(kv_get "$restore_state" min)
        cpufreq_max=$(kv_get "$restore_state" max)
        cpufreq_request=$(kv_get "$restore_state" setspeed)
        [ "$cpufreq_request" != none ] || cpufreq_request=""
        read -r cpufreq_written_min cpufreq_written_max <"$restore_dir/changed"
        cpufreq_limits_log=""
        cpufreq_changed=1
        cpufreq_restore_policy_logged || [ "$?" -eq 3 ] || restore_failed=1
        rm -f "$restore_dir/changed"
    done
    cpufreq_restore_retry_pending || restore_failed=1
    [ "$restore_failed" -eq 0 ]
}

parse_args "$@"
test_run_start

# ---------- Runtime validation ----------
count=0
if [ "$TEST_RUN_EXERCISE" != 1 ]; then
    test_result_record SKIP "Frequency changes require --exercise 1, policy limits will be restored"
    test_run_finish
fi
# Settle the wall clock once before the first step (RTC, then the kernel
# build time, then a running time sync), so package recovery over HTTPS and
# the log timestamps see a valid date; durations stay on the monotonic clock,
# since the wall clock can still step at NTP sync.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true
test_require_commands taskset awk sort tr || test_run_finish
# A request whose feedback never settles costs up to --timeout, twice when
# cpuinfo_cur_freq is also compared, so the frequency requests share one
# monotonic budget (time_budget_fits): a request starts only when the longest
# request still ends inside it, the requests left out are named in one FAIL,
# and the FAILs already recorded are kept.
budget_start=$(get_monotonic_seconds)
budget_step=$((2 * TEST_RUN_TIMEOUT + 5))
not_run=""
not_run_count=0
log_info "[BUDGET] frequency requests bounded to ${TEST_RUN_BUDGET}s on the monotonic clock (--budget), longest request ${budget_step}s (2 x --timeout=${TEST_RUN_TIMEOUT}s + 5)"
allowed=$(cpu_allowed_cpus)
if [ -z "$allowed" ]; then
    test_result_record SKIP "No runtime-online CPU is permitted by the process affinity/cpuset"
    test_run_finish
fi
mkdir -p "$TEST_RUN_DIR/policies" || test_run_finish FAIL "Cannot create $TEST_RUN_DIR/policies"
for policy in /sys/devices/system/cpu/cpufreq/policy*; do
    [ -d "$policy" ] || continue
    if [ ! -w "$policy/scaling_setspeed" ] ||
       ! grep -qw userspace "$policy/scaling_available_governors"; then
        test_result_record SKIP "${policy##*/} has no writable userspace-governor control"
        continue
    fi
    saved="$TEST_RUN_DIR/policies/${policy##*/}"
    mkdir -p "$saved" || test_run_finish FAIL "Cannot create $saved"
    printf '%s\n' "$policy" >"$saved/path"
    if ! cpufreq_policy_snapshot "$policy" "$saved" >"$saved/original_state"; then
        test_run_finish FAIL "Cannot save the limits and governor of ${policy##*/}"
    fi
    log_info "${policy##*/} original: $(cat "$saved/original_state")"
    # scaling_max_freq includes an active cooling device's cap, so the
    # snapshot is not the user limit then and writing it back would keep the
    # cap: the limits of that policy are not widened or written.
    if cooling=$(cpufreq_policy_cooling_active "$policy"); then
        printf '%s\n' "$cooling" >"$saved/cooling"
        log_warn "${policy##*/}: $cooling hold(s) a freq QoS cap (scaling_max_freq $(kv_get "$(cat "$saved/original_state")" max) kHz), so its limits are left as they are and only table frequencies inside them are requested"
    fi
    count=$((count + 1))
done
# shellcheck disable=SC2034 # Consumed by test_run_cleanup in functestlib.sh.
TEST_RUN_CLEANUP=restore_policies
if [ "$count" = 0 ]; then
    test_result_record SKIP "No runtime cpufreq policy exposes writable userspace controls and a frequency table"
    test_run_finish
fi
for saved in "$TEST_RUN_DIR"/policies/*; do
    [ -d "$saved" ] || continue
    policy=$(cat "$saved/path")
    name=${policy##*/}
    cpu=$(cpu_list_common "$(tr ' ' ',' <"$policy/affected_cpus")" "$(printf '%s\n' "$allowed" | tr '\n' ',')" | head -n 1)
    case "$cpu" in
        ''|*[!0-9]*)
            test_result_record SKIP "$name has no valid online affected CPU permitted by the process affinity"
            continue
            ;;
    esac
    if ! table=$(cpufreq_policy_spread_freqs "$policy" 64); then
        test_result_record SKIP "$name exposes no discrete frequency table"
        continue
    fi
    if [ -f "$saved/cooling" ]; then
        state=$(cat "$saved/original_state")
        limit_min=$(kv_get "$state" min)
        limit_max=$(kv_get "$state" max)
        outside=$(printf '%s\n' "$table" | awk -v lo="$limit_min" -v hi="$limit_max" '$1 < lo || $1 > hi' | tr '\n' ' ')
        table=$(printf '%s\n' "$table" | awk -v lo="$limit_min" -v hi="$limit_max" '$1 >= lo && $1 <= hi')
        if [ -n "$outside" ]; then
            test_result_record SKIP "$name request(s) ${outside}kHz are outside the limits $limit_min..$limit_max kHz, which are not widened while $(cat "$saved/cooling") is active"
        fi
        if [ -z "$table" ]; then
            continue
        fi
    fi
    lo=$(printf '%s\n' "$table" | head -n 1)
    hi=$(printf '%s\n' "$table" | tail -n 1)
    # Lower all other controllable policies, without a board/rail mapping.
    for peer in "$TEST_RUN_DIR"/policies/*; do
        if [ ! -d "$peer" ] || [ "$peer" = "$saved" ]; then
            continue
        fi
        peer=$(cat "$peer/path")
        if peer_lo=$(cpufreq_policy_spread_freqs "$peer" 64 | head -n 1) &&
            is_decimal_in_range "$peer_lo" 1 100000000 &&
            ! cpu_set_frequency "$peer" "$peer_lo"; then
            test_run_finish FAIL "Cannot lower peer policy=${peer##*/} to $peer_lo kHz before measuring $name"
        fi
    done
    lmh=$(cpufreq_policy_lmh_irq_name "$policy") || lmh=""
    # What cpuinfo_cur_freq measures: the LMh or firmware vote (hw_vote) or
    # the request read back (request_path).
    cur_source=$(cpufreq_policy_cur_source "$policy")
    log_info "$name cpu=$cpu table=$(printf '%s\n' "$table" | tr '\n' ' ')driver=$(cat "$policy/scaling_driver" 2>/dev/null) lmh=${lmh:-none}${lmh:+:$(interrupt_action_total "$lmh" 2>/dev/null)} cur_source=$cur_source"
    for requested in $table; do
        if ! budget_used=$(time_budget_fits "$budget_start" "$TEST_RUN_BUDGET" "$budget_step"); then
            not_run="${not_run:+$not_run }$name:$requested"
            not_run_count=$((not_run_count + 1))
            continue
        fi
        label="$name-$requested"
        if ! cpu_set_frequency "$policy" "$requested"; then
            test_result_record FAIL "$name rejected supported frequency=$requested kHz through scaling_setspeed"
            continue
        fi
        if holder=$(cpufreq_policy_request_held "$policy" "$requested"); then
            test_result_record SKIP "$name request=$requested kHz is held by $holder, no feedback verdict"
            continue
        fi
        if cpu_frequency_samples "$policy" "$cpu" "$requested" "$label" \
            "$TEST_RUN_SAMPLES" "$TEST_RUN_TOLERANCE" scaling_cur_freq; then
            # shellcheck disable=SC2034 # Read by the shared test_run_finish helper.
            TEST_RUN_VALIDATED=1
            test_result_record PASS "$name scaling_cur_freq within ${TEST_RUN_TOLERANCE}% of request=$requested kHz on $TEST_RUN_SAMPLES samples"
        elif holder=$(cpufreq_policy_request_held "$policy" "$requested"); then
            test_result_record SKIP "$name request=$requested kHz became held by $holder during sampling, no feedback verdict"
            continue
        else
            test_result_record FAIL "$name scaling_cur_freq does not follow request=$requested kHz, artifacts=$TEST_RUN_DIR/$label.log and $label-settling.log"
            continue
        fi
        case "$cur_source" in
            "cpuinfo_cur_freq request_path "*)
                ;;
            "cpuinfo_cur_freq hw_vote "*)
                # The hardware or firmware vote may sit below the request
                # while LMh or firmware limits hold it, so it is evidence.
                log_info "$name request=$requested kHz cpuinfo_cur_freq=$(cat "$policy/cpuinfo_cur_freq" 2>/dev/null) kHz is the ${cur_source##* } hardware vote${lmh:+, $lmh count=$(interrupt_action_total "$lmh" 2>/dev/null)}, evidence only"
                continue
                ;;
            *)
                log_info "$name cpuinfo_cur_freq is not usable (${cur_source##* }), hardware readback not compared"
                continue
                ;;
        esac
        if cpu_frequency_samples "$policy" "$cpu" "$requested" "$label-hw" \
            "$TEST_RUN_SAMPLES" "$TEST_RUN_TOLERANCE" cpuinfo_cur_freq; then
            test_result_record PASS "$name cpuinfo_cur_freq perf_state readback follows request=$requested kHz within ${TEST_RUN_TOLERANCE}%"
        else
            test_result_record FAIL "$name cpuinfo_cur_freq does not read back request=$requested kHz and no thermal, QoS or LMh cap holds it, artifacts=$TEST_RUN_DIR/$label-hw.log"
        fi
    done
    # Pinned-runtime ratio KPI, reported without a threshold until board data exists.
    iterations=100000
    high_ticks=0
    if cpu_set_frequency "$policy" "$hi"; then
        while :; do
            cpu_timed_loop "$cpu" "$iterations" "$name-runtime-high" || break
            high_ticks=$(cat "$TEST_RUN_DIR/$name-runtime-high.log")
            is_decimal_in_range "$high_ticks" 1 10000000 || high_ticks=0
            if [ "$high_ticks" -ge 50 ] || [ "$iterations" -ge 3200000 ]; then
                break
            fi
            iterations=$((iterations * 2))
        done
    fi
    if [ "${high_ticks:-0}" -lt 50 ]; then
        log_info "[KPI] $name runtime ratio not measured, the pinned workload timing has insufficient resolution"
    elif holder=$(cpufreq_policy_request_held "$policy" "$hi"); then
        log_info "[KPI] $name runtime ratio not measured, $hi kHz is held by $holder"
    elif cpu_set_frequency "$policy" "$lo" &&
         cpu_timed_loop "$cpu" "$iterations" "$name-runtime-low"; then
        low_ticks=$(cat "$TEST_RUN_DIR/$name-runtime-low.log")
        if deviation=$(cpu_runtime_ratio_deviation "$low_ticks" "$high_ticks" "$lo" "$hi"); then
            log_info "[KPI] $name pinned runtime low=${low_ticks}cs high=${high_ticks}cs frequency_ratio=$(awk -v a="$hi" -v b="$lo" 'BEGIN { printf "%.2f", a / b }') deviation=${deviation}% (reported, not judged)"
        else
            log_info "[KPI] $name runtime ratio not measured, low-frequency timing=${low_ticks:-none} is invalid"
        fi
    else
        test_result_record FAIL "$name low-frequency pinned workload could not run"
    fi
    if [ "$TEST_RUN_LOAD_SECONDS" -gt 0 ]; then
        # shellcheck disable=SC2016 # Child positional arguments expand in the bounded shell.
        if ! grep -qw schedutil "$policy/scaling_available_governors"; then
            test_result_record SKIP "$name load phase needs the schedutil governor, which the policy does not offer"
        elif ! command -v stress-ng >/dev/null 2>&1; then
            test_result_record SKIP "$name load phase needs the image's stress-ng"
        elif ! test_run_command "$name-load-governor" sh -c \
            'printf "schedutil\n" >"$1/scaling_governor"' sh "$policy"; then
            test_result_record FAIL "$name cannot select advertised schedutil governor"
        else
            log_info "[LOAD] command=taskset -c $cpu stress-ng --cpu 1 --timeout ${TEST_RUN_LOAD_SECONDS}s --metrics-brief, output=$TEST_RUN_DIR/$name-load.log"
            taskset -c "$cpu" stress-ng --cpu 1 --timeout "${TEST_RUN_LOAD_SECONDS}s" \
                --metrics-brief >"$TEST_RUN_DIR/$name-load.log" 2>&1 &
            TEST_RUN_LOAD_PIDS=$!
            sleep 1
            # shellcheck disable=SC2016 # Child positional arguments expand in the bounded shell.
            if kill -0 "$TEST_RUN_LOAD_PIDS" 2>/dev/null &&
               test_run_command --stdout-only "$name-load-feedback" sh -c '
                    sample=0
                    while [ "$sample" -lt "$2" ]; do
                        cat "$1" || exit 1
                        sleep 0.2
                        sample=$((sample + 1))
                    done
                ' sh "$policy/scaling_cur_freq" "$TEST_RUN_SAMPLES" &&
               cpu_frequency_log_scaled "$TEST_RUN_DIR/$name-load-feedback.log" "$lo" "$hi"; then
                test_result_record PASS "$name schedutil raised scaling_cur_freq above $lo kHz under pinned load"
            elif holder=$(cpufreq_policy_request_held "$policy" "$(printf '%s\n' "$table" | sed -n 2p)"); then
                test_result_record SKIP "$name schedutil load ramp is held by $holder"
            else
                test_result_record FAIL "$name schedutil load did not produce valid scaling feedback, artifact=$TEST_RUN_DIR/$name-load-feedback.log"
            fi
            # The workload is bounded, stop it before moving to another policy.
            if ! kill_process "$TEST_RUN_LOAD_PIDS"; then
                test_run_finish FAIL "$name load worker could not be stopped"
            fi
            TEST_RUN_LOAD_PIDS=""
        fi
    fi
done
if [ "$not_run_count" -gt 0 ]; then
    log_info "[BUDGET] requests not run: $not_run"
    test_result_record FAIL "The --budget of ${TEST_RUN_BUDGET}s left no room for another ${budget_step}s request after ${budget_used}s, $not_run_count frequency request(s) were not run, first: $(printf '%s\n' "$not_run" | cut -d' ' -f1-10); requests that waited out --timeout (FAIL or held SKIP above) cost up to --timeout each"
fi
test_run_finish
