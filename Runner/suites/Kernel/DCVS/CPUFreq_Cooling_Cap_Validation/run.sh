#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Check the CPUFreq cooling chain that thermal and LMh mitigation rely on,
# end to end, through each policy's cpufreq-cpuN cooling device:
# cur_state -> cpufreq_cooling freq QoS maximum -> scaling_max_freq -> the
# frequency the performance governor sets and the hardware reports -> the
# CPU interconnect votes of qcom-cpufreq-hw. Every state k caps the policy at
# the k-th table frequency from the top, a user scaling_max_freq write
# cannot lift the cap, state 0 gives the user limit back, and an invalid
# state is rejected with EINVAL and leaves the state unchanged
# (thermal_sysfs.c cur_state_store()). A policy with an active cpufreq
# cooling device is not changed. The user maximum is set to
# cpuinfo_max_freq once; the policy is saved with cpufreq_policy_save and
# restored with cpufreq_saved_policies_restore, so no cap present at the
# start is written back as a user limit.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_thermal.sh"

TESTNAME="CPUFreq_Cooling_Cap_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

POLICIES=""
MAX_STATES=0
SETTLE_MS=300
TIME_BUDGET=600
CDEVS=""
OUT_DIR=""

usage() {
    cat <<EOF
Usage: $0 [options]

  --policies LIST     CPUFreq policies to check, such as "policy0 policy4"
                      (default: every policy)
  --max-states N      Cooling states checked per device, spread from 1 to
                      max_state; 0 checks every state (default $MAX_STATES)
  --settle-ms N       Wait after each cur_state write, 50 to 5000 (default $SETTLE_MS)
  --time-budget S     Run time after which no further state is started,
                      60 to 3600 s (default $TIME_BUDGET)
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
            --policies|--max-states|--settle-ms|--time-budget)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL: $1 needs a value, see --help"
                case "$1" in
                    --policies) POLICIES=$2 ;;
                    --max-states) MAX_STATES=$2 ;;
                    --settle-ms) SETTLE_MS=$2 ;;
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
# Put every cooling device listed in CDEVS (one written by this run) back to
# state 0, then every saved policy the run changed through
# cpufreq_saved_policies_restore. Returns 1 when something could not be
# restored.
# shellcheck disable=SC2317
restore_policies() {
    [ -n "${OUT_DIR:-}" ] || return 0
    rp_rc=0
    if [ -s "${CDEVS:-}" ]; then
        while read -r rp_cdev; do
            [ -n "$rp_cdev" ] || continue
            if [ "$(cat "$rp_cdev/cur_state" 2>/dev/null)" != 0 ] && ! cpufreq_write "$rp_cdev/cur_state" 0; then
                log_warn "${rp_cdev##*/}: cur_state not restored to 0, it reads $(cat "$rp_cdev/cur_state" 2>/dev/null)"
                rp_rc=1
            fi
        done <"$CDEVS"
        : >"$CDEVS"
    fi
    cpufreq_saved_policies_restore "$OUT_DIR/policies" || rp_rc=1
    return "$rp_rc"
}

parse_args "$@"
is_decimal_in_range "$SETTLE_MS" 50 5000 || test_result_finish FAIL "$TESTNAME FAIL: --settle-ms must be 50 to 5000, got '$SETTLE_MS'"
is_decimal_in_range "$TIME_BUDGET" 60 3600 || test_result_finish FAIL "$TESTNAME FAIL: --time-budget must be 60 to 3600, got '$TIME_BUDGET'"
[ "$MAX_STATES" = 0 ] || is_decimal_in_range "$MAX_STATES" 1 1000 || test_result_finish FAIL "$TESTNAME FAIL: --max-states must be 0 to 1000, got '$MAX_STATES'"

# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=restore_policies
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted by a signal, restore attempted"' HUP INT TERM
START_S=$(get_monotonic_seconds)

log_info "-------------------- Starting $TESTNAME --------------------"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr cat; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities (awk grep sed sort tr cat) are missing from the image"
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "$TESTNAME SKIP: writing cooling device cur_state and the CPUFreq limits needs root (uid $(id -u))"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $PWD/results"
CDEVS="$OUT_DIR/cdevs-written.txt"
: >"$CDEVS"
mkdir -p "$OUT_DIR/policies" || test_result_finish FAIL "$TESTNAME FAIL: cannot create $OUT_DIR/policies"
log_info "Evidence: $OUT_DIR"
# Settle the wall clock once before the first measurement (RTC, then the
# kernel build time, then a running time sync); durations stay on the
# monotonic clock, since the wall clock can still step at NTP sync.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true
log_info "Settings: policies=${POLICIES:-all} max_states=$MAX_STATES settle_ms=$SETTLE_MS time_budget=${TIME_BUDGET}s"
settle=$(awk -v ms="$SETTLE_MS" 'BEGIN { printf "%.3f", ms / 1000 }')

select_rc=0
SELECTED=$(cpufreq_select_policies "$POLICIES") || select_rc=$?
case "$select_rc" in
    0) ;;
    4) test_result_finish SKIP "$TESTNAME SKIP: $SELECTED" ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: --policies or CPUFreq registration: $SELECTED" ;;
esac
SUMMARY=""
if icc_dir=$(interconnect_debugfs_dir); then
    SUMMARY="$icc_dir/interconnect_summary"
fi
ROOT=$(cpufreq_cpu_root)
mark=$(kernel_log_mark 2>/dev/null || printf '0\n')
longest=0

for pol in $SELECTED; do
    p="$ROOT/cpufreq/$pol"
    if ! cdevs=$(cpufreq_policy_cooling_devices "$p"); then
        # of_cpufreq_cooling_register() registers one only for a CPU whose
        # DT node has #cooling-cells.
        c0=$(cut -d ' ' -f 1 "$p/related_cpus" 2>/dev/null)
        dt="CPU${c0:-?} of_node has #cooling-cells, so check CONFIG_CPU_FREQ_THERMAL or whether the driver sets CPUFREQ_IS_COOLING_DEV"
        [ -e "/sys/devices/system/cpu/cpu$c0/of_node/#cooling-cells" ] || dt="the DT node of CPU${c0:-?} has no #cooling-cells, which of_cpufreq_cooling_register() requires"
        test_result_record SKIP "$pol has no cpufreq-cpuN cooling device for its CPUs [$(cat "$p/related_cpus" 2>/dev/null)]: $dt"
        continue
    fi
    cpu=$(cpufreq_policy_cpu "$p") || {
        test_result_record SKIP "$pol has no online CPU, its limits cannot be changed"
        continue
    }
    govs=$(cat "$p/scaling_available_governors" 2>/dev/null)
    case " $govs " in
        *" performance "*) gov=performance ;;
        *" userspace "*) gov=userspace ;;
        *) gov="" ;;
    esac
    driver=$(cat "$p/scaling_driver" 2>/dev/null)
    source=$(cpufreq_policy_cur_source "$p")
    opps=""
    node=$(readlink -f "$(cpufreq_cpu_root)/cpu$cpu/of_node" 2>/dev/null || true)
    if [ -n "$SUMMARY" ] && [ -n "$node" ] && dt_opp_table_peaks "$node" >"$OUT_DIR/opp-cpu$cpu.txt" 2>/dev/null &&
        interconnect_summary_consumer_rows "$SUMMARY" "cpu$cpu" >/dev/null 2>&1; then
        opps="$OUT_DIR/opp-cpu$cpu.txt"
    fi
    for cdev in $cdevs; do
        name=${cdev##*/}
        max_state=$(cat "$cdev/max_state" 2>/dev/null)
        cur0=$(cat "$cdev/cur_state" 2>/dev/null)
        log_info "[$pol] $name type=$(cat "$cdev/type" 2>/dev/null) cur_state=$cur0 max_state=$max_state driver=$driver CPU$cpu governor=$(cat "$p/scaling_governor" 2>/dev/null) limits=$(cat "$p/scaling_min_freq" 2>/dev/null)..$(cat "$p/scaling_max_freq" 2>/dev/null) table=[$(cat "$p/scaling_available_frequencies" 2>/dev/null)] boost=[$(cat "$p/scaling_boost_frequencies" 2>/dev/null)] frequency_source=[$source] bus_votes=${opps:+checked}"
        if ! is_decimal_in_range "$max_state" 1 1000; then
            test_result_record SKIP "$pol $name max_state reads '$max_state': a single frequency, there is no cap to apply"
            continue
        fi
        if [ "$cur0" != 0 ]; then
            test_result_record SKIP "$pol $name is already at cur_state $cur0 (thermal mitigation active, caps: $(cpufreq_policy_cap_evidence "$p")), not changed; check it on a cool board"
            continue
        fi
        # Another cpufreq cooling device of the policy caps it too, and
        # scaling_max_freq then reads its cap, not the user limit.
        if active=$(cpufreq_policy_cooling_active "$p"); then
            test_result_record SKIP "$pol $name: $active of the same policy is active (caps: $(cpufreq_policy_cap_evidence "$p")), the policy is not changed; check it on a cool board"
            continue
        fi
        if hot=$(thermal_cdev_passive_zones_hot "$cdev"); then
            test_result_record SKIP "$pol $name is bound to a thermal zone above its passive trip ($(printf '%s\n' "$hot" | head -n 1)), its governor would override the states written; check it on a cool board"
            continue
        fi
        saved="$OUT_DIR/policies/$pol"
        if ! state=$(cpufreq_policy_save "$p" "$saved"); then
            test_result_record FAIL "$pol could not be saved ($(cpu_policy_limit_evidence "$p")), it is not changed"
            continue
        fi
        orig_gov=$(kv_get "$state" governor)
        orig_min=$(kv_get "$state" min)
        orig_max=$(kv_get "$state" max)
        imax=$(cat "$p/cpuinfo_max_freq" 2>/dev/null)
        table_all="$(cat "$p/scaling_available_frequencies" 2>/dev/null) $(cat "$p/scaling_boost_frequencies" 2>/dev/null)"
        log_info "[$pol] saved: $state"
        printf '%s\n' "$cdev" >>"$CDEVS"
        # The user maximum goes to the top once, so every cap below is the
        # cooling device's; what it reads then is the cap of any other freq
        # QoS maximum (an SCMI firmware limit), the reference of each state.
        if ! cpufreq_policy_written "$saved" "" "$imax" ||
            ! sysfs_attr_write "$p/scaling_max_freq" "$imax" "$OUT_DIR/write.err"; then
            test_result_record FAIL "$pol rejected scaling_max_freq=$imax kHz, its cpuinfo_max_freq ($(cat "$OUT_DIR/write.err" 2>/dev/null)): $(cpu_policy_limit_evidence "$p")"
            restore_policies || test_result_record FAIL "$pol could not be restored after the rejected limit write"
            continue
        fi
        if note=$(cpufreq_policy_saved_max_check "$saved"); then
            log_warn "$note"
        fi
        base_max=$(sysfs_attr_wait_value "$p/scaling_max_freq" "$imax" 1000) || :
        if ! is_unsigned_number "$base_max"; then
            test_result_record FAIL "$pol scaling_max_freq reads '$base_max' after the user maximum was set to $imax kHz: $(cpu_policy_limit_evidence "$p")"
            restore_policies || test_result_record FAIL "$pol could not be restored"
            continue
        fi
        [ "$base_max" = "$imax" ] || log_warn "[$pol] scaling_max_freq reads $base_max kHz with the user maximum at $imax kHz and no cooling device active: another freq QoS cap holds the policy ($(cpufreq_policy_cap_evidence "$p")); the states are judged against it"
        if [ -n "$gov" ] && ! cpufreq_write "$p/scaling_governor" "$gov"; then
            test_result_record FAIL "$pol rejected the $gov governor it lists: $(cpu_policy_limit_evidence "$p")"
            restore_policies || test_result_record FAIL "$pol could not be restored after the rejected governor write"
            continue
        fi
        [ "$gov" != userspace ] || cpufreq_write "$p/scaling_setspeed" "$base_max" 2>/dev/null || :
        stats0=$(cat "$cdev/stats/total_trans" 2>/dev/null || true)
        states=$(awk -v m="$max_state" -v n="$MAX_STATES" 'BEGIN {
            if (n == 0 || n >= m) { for (k = 1; k <= m; k++) print k; exit }
            last = 0
            for (i = 1; i <= n; i++) { k = int(1 + (i - 1) * (m - 1) / (n - 1 > 0 ? n - 1 : 1) + 0.5); if (k != last) print k; last = k }
        }')
        rows="$OUT_DIR/$pol-$name.tsv"
        printf 'state\tcur_state\tcap\tscaling_max\tscaling_cur\thw_cur\tvote\tlift\n' >"$rows"
        bad_cap=""
        bad_freq=""
        bad_obs=""
        bad_req=""
        bad_vote=""
        bad_lift=""
        overridden=""
        written=0
        checked=0
        for k in $states; do
            t0=$(get_monotonic_seconds)
            if ! time_budget_fits "$START_S" "$TIME_BUDGET" "$longest" >/dev/null; then
                test_result_record FAIL "$pol $name: stopped before state $k, the --time-budget of $TIME_BUDGET s would be exceeded (longest state $longest s); raise --time-budget or set --max-states"
                break
            fi
            if ! sysfs_attr_write "$cdev/cur_state" "$k" "$OUT_DIR/write.err"; then
                bad_cap="${bad_cap:+$bad_cap; }cur_state=$k rejected ($(cat "$OUT_DIR/write.err"))"
                continue
            fi
            written=$((written + 1))
            sleep "$settle" 2>/dev/null || sleep 1
            rb=$(cat "$cdev/cur_state" 2>/dev/null)
            if [ "$rb" != "$k" ]; then
                overridden="${overridden:+$overridden; }state $k reads back $rb"
                continue
            fi
            checked=$((checked + 1))
            cap=$(cpufreq_policy_cooling_cap_khz "$p" || true)
            smax=$(cat "$p/scaling_max_freq" 2>/dev/null)
            scur=$(cat "$p/scaling_cur_freq" 2>/dev/null)
            hw=-
            case "$source" in
                "cpuinfo_cur_freq "*) hw=$(cat "$p/cpuinfo_cur_freq" 2>/dev/null) ;;
            esac
            # The cap is the k-th frequency from the top of the table with
            # its boost entries, or without them; another freq QoS cap
            # (base_max) can be lower.
            want=""
            for c in $cap; do
                [ "$c" -le "$base_max" ] || c=$base_max
                want="${want:+$want }$c"
            done
            case " $want " in
                *" $smax "*) ;;
                *) bad_cap="${bad_cap:+$bad_cap; }state $k: scaling_max_freq $smax kHz, cap ${want:-unknown} kHz" ;;
            esac
            # performance sets the highest table frequency at or below the cap.
            top_ok=$(printf '%s\n' "$table_all" | tr ' ' '\n' | awk -v m="$smax" '$1 ~ /^[0-9]+$/ && $1 <= m && $1 > b { b = $1 } END { print b + 0 }')
            if [ "$gov" = performance ] && [ "$scur" != "$top_ok" ]; then
                bad_freq="${bad_freq:+$bad_freq; }state $k: performance runs $scur kHz, the highest table frequency under scaling_max_freq $smax kHz is $top_ok kHz"
            elif is_unsigned_number "$scur" && is_unsigned_number "$smax" && [ "$scur" -gt "$smax" ]; then
                bad_freq="${bad_freq:+$bad_freq; }state $k: scaling_cur_freq $scur kHz above the cap $smax kHz"
            fi
            if is_unsigned_number "$hw" && is_unsigned_number "$smax" && [ "$hw" -gt "$smax" ]; then
                bad_freq="${bad_freq:+$bad_freq; }state $k: cpuinfo_cur_freq $hw kHz above the cap $smax kHz"
                [ -n "$bad_obs" ] || { bad_obs=$hw; bad_req=$scur; is_unsigned_number "$bad_req" || bad_req=$smax; }
            fi
            vote=-
            if [ -n "$opps" ]; then
                cat "$SUMMARY" >"$OUT_DIR/summary.txt" 2>/dev/null
                vrc=0
                vote=$(interconnect_cpu_opp_vote "$OUT_DIR/summary.txt" "$cpu" "$opps" "$smax") || vrc=$?
                case "$vrc" in
                    0) ;;
                    1) bad_vote="${bad_vote:+$bad_vote; }state $k at $smax kHz: cpu$cpu votes $vote" ;;
                    2) vote="$vote(not_an_opp)" ;;
                    *) bad_vote="${bad_vote:+$bad_vote; }state $k: cpu$cpu has no request in interconnect_summary" ;;
                esac
            fi
            # A user maximum above the cap must not lift it.
            lift=ok
            if sysfs_attr_write "$p/scaling_max_freq" "$imax" "$OUT_DIR/write.err"; then
                sleep 0.05 2>/dev/null || :
                lifted=$(cat "$p/scaling_max_freq" 2>/dev/null)
                [ "$lifted" = "$smax" ] || {
                    lift="lifted_to_$lifted"
                    bad_lift="${bad_lift:+$bad_lift; }state $k: writing $imax kHz moved scaling_max_freq from $smax to $lifted kHz"
                }
            else
                lift="rejected($(cat "$OUT_DIR/write.err"))"
                bad_lift="${bad_lift:+$bad_lift; }state $k: scaling_max_freq=$imax rejected ($(cat "$OUT_DIR/write.err"))"
            fi
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$k" "$rb" "${cap:--}" "$smax" "$scur" "$hw" "$vote" "$lift" >>"$rows"
            step=$(($(get_monotonic_seconds) - t0))
            [ "$step" -le "$longest" ] || longest=$step
        done
        log_file_with_label "$pol-$name" "$rows" 60

        # Invalid states are rejected and change nothing.
        state_now=$(cat "$cdev/cur_state" 2>/dev/null)
        neg_bad=""
        for v in "$((max_state + 1))" abc -1; do
            if sysfs_attr_write "$cdev/cur_state" "$v" "$OUT_DIR/write.err"; then
                neg_bad="${neg_bad:+$neg_bad; }cur_state=$v accepted"
                written=$((written + 1))
            elif [ "$(cat "$OUT_DIR/write.err")" != "Invalid argument" ]; then
                neg_bad="${neg_bad:+$neg_bad; }cur_state=$v failed with '$(cat "$OUT_DIR/write.err")', expected Invalid argument"
            fi
            now=$(cat "$cdev/cur_state" 2>/dev/null)
            [ "$now" = "$state_now" ] || neg_bad="${neg_bad:+$neg_bad; }cur_state=$v changed the state from $state_now to $now"
        done

        # State 0 hands the user limit back.
        back=""
        if sysfs_attr_write "$cdev/cur_state" 0 "$OUT_DIR/write.err"; then
            written=$((written + 1))
            sleep "$settle" 2>/dev/null || sleep 1
            rmax=$(cat "$p/scaling_max_freq" 2>/dev/null)
            [ "$rmax" = "$base_max" ] || back="scaling_max_freq reads $rmax kHz after state 0, $base_max kHz before the first state (caps: $(cpufreq_policy_cap_evidence "$p"))"
        else
            back="cur_state=0 rejected ($(cat "$OUT_DIR/write.err"))"
        fi
        stats1=$(cat "$cdev/stats/total_trans" 2>/dev/null || true)
        if ! restore_policies; then
            test_result_record FAIL "$pol could not be restored to $orig_gov $orig_min..$orig_max kHz: $(cpu_policy_limit_evidence "$p")"
        fi

        if [ "$checked" -eq 0 ]; then
            test_result_record SKIP "$pol $name: every state was overridden before it could be checked (${overridden:-no state written}), a thermal governor drives this device; check it on a cool board"
            continue
        fi
        [ -z "$overridden" ] || log_warn "[$pol] $name: not judged, changed by the thermal framework after the write: $overridden"
        if [ -n "$bad_cap" ]; then
            test_result_record FAIL "$pol $name: the cooling state does not set the expected scaling_max_freq: $bad_cap"
        else
            test_result_record PASS "$pol $name: each of $checked states caps scaling_max_freq at the k-th table frequency from the top"
        fi
        if [ -n "$bad_freq" ]; then
            test_result_record FAIL "$pol $name: the frequency does not follow the cap: $bad_freq$(cpufreq_known_defect_note "$p" "$bad_obs" "$bad_req")"
        elif [ -n "$gov" ]; then
            hw_note=""
            [ "$hw" = - ] || hw_note=", cpuinfo_cur_freq stays at or below it"
            test_result_record PASS "$pol $name: under $gov the frequency follows every cap$hw_note"
        fi
        if [ -n "$opps" ]; then
            if [ -n "$bad_vote" ]; then
                test_result_record FAIL "$pol $name: the CPU interconnect votes do not follow the capped OPP: $bad_vote"
            else
                test_result_record PASS "$pol $name: cpu$cpu votes the opp-peak-kBps of every capped OPP"
            fi
        fi
        if [ -n "$bad_lift" ]; then
            test_result_record FAIL "$pol $name: a user scaling_max_freq write interferes with the cap: $bad_lift"
        else
            test_result_record PASS "$pol $name: a user scaling_max_freq of $imax kHz does not lift any cap"
        fi
        if [ -n "$neg_bad" ]; then
            test_result_record FAIL "$pol $name: invalid cur_state writes are not rejected cleanly: $neg_bad"
        else
            test_result_record PASS "$pol $name: cur_state $((max_state + 1)), abc and -1 are rejected with EINVAL and leave state $state_now"
        fi
        if [ -n "$back" ]; then
            test_result_record FAIL "$pol $name: $back"
        else
            test_result_record PASS "$pol $name: state 0 gives scaling_max_freq back its $base_max kHz from before the first state"
        fi
        if is_unsigned_number "$stats0" && is_unsigned_number "$stats1"; then
            if [ "$((stats1 - stats0))" -lt "$written" ]; then
                test_result_record FAIL "$pol $name: stats/total_trans rose by $((stats1 - stats0)), but $written state changes were made"
            else
                log_info "[$pol] $name stats/total_trans $stats0 -> $stats1 for $written state changes"
            fi
        fi
    done
done

klog_rc=0
klog=$(cpufreq_kernel_log_errors "$mark" "$OUT_DIR") || klog_rc=$?
case "$klog_rc" in
    0) log_info "Kernel log: no cpufreq fault or driver error during the run" ;;
    1)
        log_file_with_label_escaped CPUFREQ-KERNEL "$OUT_DIR/kernel-cpufreq-errors.log" 40
        test_result_record FAIL "The kernel logged cpufreq errors during the run: $klog"
        ;;
    *) log_warn "Kernel log unreadable, the cpufreq kernel error check was not done" ;;
esac
test_result_finish
