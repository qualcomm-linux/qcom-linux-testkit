#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Check that CPU DCVS state comes back unchanged from system suspend.
# Every CPUFreq policy is pinned at a mid-table frequency, then the board
# suspends to RAM and an RTC alarm wakes it, in each mem_sleep variant it
# offers (s2idle, deep), for a number of cycles. cpufreq_suspend() stops
# every governor and deep suspend also takes the non-boot CPUs offline;
# on resume the governors restart from what the core holds, and a driver
# ->get() that reads another frequency moves policy->cur, and with it the
# userspace request (cpufreq_start_governor(), cpufreq_verify_current_freq()).
# After every cycle each policy must have its governor, limits, request,
# boost setting and frequency back, the cpufreq_stats counters must not
# fall, qcom-cpufreq-hw must vote the bus for that frequency again, the
# suspend must count as a success, and the kernel log must hold no
# cpufreq driver error and no fault attributed to cpufreq or the CPU
# hotplug callbacks. Every policy is saved with cpufreq_policy_save and
# restored with cpufreq_saved_policies_restore. The board suspends: run it
# on a dedicated board.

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
. "$TOOLS/lib_system.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_suspend.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_performance.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_interconnect.sh"

TESTNAME="DCVS_Suspend_Resume_Restore_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

CYCLES=3
SLEEP_S=10
MODES=auto
RTC=auto
TIME_BUDGET=900
OUT_DIR=""
ORIG_MEM_SLEEP=""
BOOST_ROOT=/sys/devices/system/cpu/cpufreq/boost

usage() {
    cat <<EOF
Usage: $0 [options]

  --cycles N          Suspend/resume cycles per variant, 1 to 10 (default $CYCLES)
  --sleep S           Time suspended before the RTC alarm, 5 to 120 s (default $SLEEP_S)
  --modes LIST        mem_sleep variants, "s2idle", "deep" or both (default
                      auto: each of them that /sys/power/mem_sleep offers)
  --rtc DEV           RTC whose alarm wakes the board, e.g. /dev/rtc0 (default
                      auto: the hctosys or sole usable RTC, else the first
                      one with a wakealarm)
  --time-budget S     The cycles must fit in it, 120 to 3600 s (default $TIME_BUDGET)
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
            --cycles|--sleep|--modes|--rtc|--time-budget)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL: $1 needs a value, see --help"
                case "$1" in
                    --cycles) CYCLES=$2 ;;
                    --sleep) SLEEP_S=$2 ;;
                    --modes) MODES=$2 ;;
                    --rtc) RTC=$2 ;;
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

# restore_state
# Stop any bounded suspend command, put mem_sleep back, then restore every
# saved policy the run changed (cpufreq_saved_policies_restore: limits only
# while they read a value this run left, the governor, the userspace
# request and the per-policy boost). Returns 1 when something could not be
# restored.
# shellcheck disable=SC2317
restore_state() {
    rs_rc=0
    bounded_timeout_cancel 2>/dev/null || :
    if [ -n "$ORIG_MEM_SLEEP" ] && [ "$(suspend_selected_mem_sleep 2>/dev/null)" != "$ORIG_MEM_SLEEP" ]; then
        { printf '%s\n' "$ORIG_MEM_SLEEP" >/sys/power/mem_sleep; } 2>/dev/null || rs_rc=1
    fi
    [ -n "$OUT_DIR" ] || return "$rs_rc"
    cpufreq_saved_policies_restore "$OUT_DIR/policies" || rs_rc=1
    return "$rs_rc"
}

parse_args "$@"
is_decimal_in_range "$CYCLES" 1 10 || test_result_finish FAIL "$TESTNAME FAIL: --cycles must be 1 to 10, got '$CYCLES'"
is_decimal_in_range "$SLEEP_S" 5 120 || test_result_finish FAIL "$TESTNAME FAIL: --sleep must be 5 to 120, got '$SLEEP_S'"
is_decimal_in_range "$TIME_BUDGET" 120 3600 || test_result_finish FAIL "$TESTNAME FAIL: --time-budget must be 120 to 3600, got '$TIME_BUDGET'"
if [ "$MODES" != auto ]; then
    for m in $MODES; do
        case "$m" in
            s2idle|deep) ;;
            *) test_result_finish FAIL "$TESTNAME FAIL: --modes takes s2idle and deep, got '$m'" ;;
        esac
    done
fi

# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=restore_state
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted by a signal, restore attempted"' HUP INT TERM
START_S=$(get_monotonic_seconds)

log_info "-------------------- Starting $TESTNAME --------------------"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr cat; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities (awk grep sed sort tr cat) are missing from the image"
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "$TESTNAME SKIP: suspending the board and the CPUFreq writes need root (uid $(id -u))"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $PWD/results"
mkdir -p "$OUT_DIR/policies" || test_result_finish FAIL "$TESTNAME FAIL: cannot create $OUT_DIR/policies"
log_info "Evidence: $OUT_DIR"
# Settle the wall clock once before the first measurement (RTC, then the
# kernel build time, then a running time sync); durations stay on the
# monotonic clock, since the wall clock can still step at NTP sync.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true
log_info "Settings: cycles=$CYCLES sleep=${SLEEP_S}s modes=$MODES rtc=$RTC time_budget=${TIME_BUDGET}s"
log_info "kernel=$(uname -r) model=$(tr -d '\000' 2>/dev/null </proc/device-tree/model) state=[$(cat /sys/power/state 2>/dev/null)] mem_sleep=[$(cat /sys/power/mem_sleep 2>/dev/null)] global_boost=$(cat "$BOOST_ROOT" 2>/dev/null || echo absent)"

# Suspend prerequisites.
case " $(cat /sys/power/state 2>/dev/null) " in
    *" mem "*) ;;
    *) test_result_finish SKIP "$TESTNAME SKIP: /sys/power/state offers no mem state ([$(cat /sys/power/state 2>/dev/null)]), the image cannot suspend to RAM" ;;
esac
if level=$(suspend_pm_test_active); then
    test_result_finish SKIP "$TESTNAME SKIP: /sys/power/pm_test selects '$level', a write to /sys/power/state would back out before suspending"
fi
# A cycle is judged from the suspend_stats counters, else from its kernel
# log (suspend_rtc_wake_cycle_checked).
if suspend_read_counter success >/dev/null; then
    log_info "Suspend completion evidence: suspend_stats counters (success=$(suspend_read_counter success), $(suspend_fail_counters 2>/dev/null))"
else
    log_warn "Suspend completion evidence: the kernel log of each cycle, no suspend_stats counter is readable (/sys/power/suspend_stats or /sys/kernel/debug/suspend_stats)"
fi
ORIG_MEM_SLEEP=$(suspend_selected_mem_sleep 2>/dev/null || true)
MODES=$(suspend_mem_sleep_variants "$MODES") ||
    test_result_finish SKIP "$TESTNAME SKIP: --modes asks for $MODES, /sys/power/mem_sleep offers [$(cat /sys/power/mem_sleep 2>/dev/null)]"
rtc_capture_inventory "$OUT_DIR/rtc-inventory.txt" >/dev/null 2>&1 || :
rtc_rc=0
rtc_name=$(suspend_rtc_alarm_select "$RTC") || rtc_rc=$?
case "$rtc_rc" in
    0) ;;
    1) test_result_finish FAIL "$TESTNAME FAIL: --rtc $RTC is not an RTC character device" ;;
    *) test_result_finish SKIP "$TESTNAME SKIP: no RTC with an alarm (/sys/class/rtc/*/wakealarm) to wake the board, RTCs: [$(for r in /sys/class/rtc/rtc*; do [ -e "$r" ] && printf '%s ' "${r##*/}"; done)]" ;;
esac
log_info "Suspend: modes=[$MODES] rtc=$rtc_name ($(cat "/sys/class/rtc/$rtc_name/name" 2>/dev/null)) tool=$(command -v rtcwake >/dev/null 2>&1 && echo rtcwake || echo wakealarm+/sys/power/state)"
mode_count=$(printf '%s\n' "$MODES" | wc -w | tr -d ' ')
need=$((mode_count * CYCLES * (SLEEP_S + 40) + 30))
if ! time_budget_fits "$START_S" "$TIME_BUDGET" "$need" >/dev/null; then
    test_result_finish FAIL "$TESTNAME FAIL: $mode_count variant(s) x $CYCLES cycles of about $((SLEEP_S + 40)) s do not fit the --time-budget of $TIME_BUDGET s; lower --cycles or --sleep"
fi

select_rc=0
SELECTED=$(cpufreq_select_policies "") || select_rc=$?
case "$select_rc" in
    0) ;;
    4) test_result_finish SKIP "$TESTNAME SKIP: $SELECTED" ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: $SELECTED" ;;
esac
ROOT=$(cpufreq_cpu_root)
SUMMARY=""
if icc_dir=$(interconnect_debugfs_dir); then
    SUMMARY="$icc_dir/interconnect_summary"
fi

# Pin every policy at a mid-table frequency.
pinned=""
for pol in $SELECTED; do
    p="$ROOT/cpufreq/$pol"
    saved="$OUT_DIR/policies/$pol"
    if ! state=$(cpufreq_policy_save "$p" "$saved"); then
        test_result_record FAIL "$pol could not be saved ($(cpu_policy_limit_evidence "$p")), it is not pinned"
        continue
    fi
    log_info "[$pol] saved: $state"
    if [ -f "$saved/cooling" ]; then
        log_warn "[$pol] capped by active cooling ($(cat "$saved/cooling")), not pinned or checked; check it on a cool board"
        continue
    fi
    govs=$(cat "$p/scaling_available_governors" 2>/dev/null)
    imin=$(cat "$p/cpuinfo_min_freq" 2>/dev/null)
    imax=$(cat "$p/cpuinfo_max_freq" 2>/dev/null)
    werr="$OUT_DIR/$pol-write.err"
    case " $govs " in
        *" userspace "* | *" performance "*) ;;
        *)
            log_warn "[$pol] offers neither userspace nor performance ([$govs]), not pinned or checked"
            continue
            ;;
    esac
    cpufreq_policy_written "$saved" "$imin" "$imax" ||
        test_result_finish FAIL "$TESTNAME FAIL: cannot record the changes of $pol under $saved"
    # The user maximum goes to the top first, so a saved maximum that
    # another freq QoS cap held (an SCMI firmware limit) is not restored as
    # the user limit; the pin then stays at or under that cap.
    if sysfs_attr_write "$p/scaling_max_freq" "$imax" "$werr" && note=$(cpufreq_policy_saved_max_check "$saved"); then
        log_warn "$note"
    fi
    cap=$(cat "$saved/max_cap" 2>/dev/null || true)
    table=$(tr ' ' '\n' <"$p/scaling_available_frequencies" 2>/dev/null | grep -E '^[0-9]+$' |
        awk -v c="$cap" 'c == "" || $1 + 0 <= c + 0' | sort -n | tr '\n' ' ')
    f_mid=$(awk -v t="$table" 'BEGIN { n = split(t, f, " "); if (n > 0) print f[int(n / 2) + 1] }')
    if [ -z "$f_mid" ] && [ -n "$cap" ]; then
        test_result_record SKIP "$pol: a firmware cap holds scaling_max_freq at $cap kHz, below every frequency of its table, so it cannot be pinned (caps: $(cpufreq_policy_cap_evidence "$p"))"
        continue
    elif [ -z "$f_mid" ]; then
        log_warn "[$pol] no scaling_available_frequencies, not pinned or checked"
        continue
    fi
    cpufreq_policy_written "$saved" "" "$f_mid" ||
        test_result_finish FAIL "$TESTNAME FAIL: cannot record the changes of $pol under $saved"
    case " $govs " in
        *" userspace "*)
            how=userspace
            cpufreq_set_limits "$p" "$imin" "$imax" &&
                sysfs_attr_write "$p/scaling_governor" userspace "$werr" &&
                sysfs_attr_write "$p/scaling_setspeed" "$f_mid" "$werr"
            ;;
        *" performance "*)
            how=performance
            sysfs_attr_write "$p/scaling_governor" performance "$werr" &&
                cpufreq_set_limits "$p" "$imin" "$f_mid"
            ;;
        *)
            log_warn "[$pol] offers neither userspace nor performance ([$govs]), not pinned or checked"
            continue
            ;;
    esac
    pin_rc=$?
    sleep 0.3 2>/dev/null || sleep 1
    if [ "$pin_rc" -ne 0 ] || [ "$(cat "$p/scaling_cur_freq" 2>/dev/null)" != "$f_mid" ]; then
        kd=$(cpufreq_known_defect_note "$p")
        werr_text=$(cat "$werr" 2>/dev/null)
        test_result_record FAIL "$pol: pinning $f_mid kHz through $how before any suspend failed${werr_text:+ (write error: $werr_text)}, scaling_cur_freq reads $(cat "$p/scaling_cur_freq" 2>/dev/null)$kd: $(cpu_policy_limit_evidence "$p")"
        continue
    fi
    cpufreq_policy_state "$p" >"$OUT_DIR/$pol-before.txt"
    cpufreq_stats_snapshot "$p" "$OUT_DIR/$pol-stats-0.txt" >/dev/null 2>&1 || rm -f "$OUT_DIR/$pol-stats-0.txt"
    cpu=$(cpufreq_policy_cpu "$p" 2>/dev/null || true)
    node=$(readlink -f "$ROOT/cpu$cpu/of_node" 2>/dev/null || true)
    if [ "$(cat "$p/scaling_driver" 2>/dev/null)" = qcom-cpufreq-hw ] && [ -n "$SUMMARY" ] && [ -n "$node" ] &&
        dt_opp_table_peaks "$node" >"$OUT_DIR/opp-$pol.txt" 2>/dev/null &&
        interconnect_summary_consumer_rows "$SUMMARY" "cpu$cpu" >/dev/null 2>&1; then
        printf '%s\n' "$cpu" >"$OUT_DIR/$pol-votecpu.txt"
    fi
    pinned="$pinned $pol"
    log_info "[$pol] driver=$(cat "$p/scaling_driver" 2>/dev/null) related=[$(cat "$p/related_cpus" 2>/dev/null)] pinned $f_mid kHz through $how${cap:+ under the firmware cap of $cap kHz}: $(cat "$OUT_DIR/$pol-before.txt") bus_votes=$( [ -s "$OUT_DIR/$pol-votecpu.txt" ] && echo "cpu$cpu" || echo not_checked)"
done
[ -n "$pinned" ] || test_result_finish_skip_unless_failed "$TESTNAME SKIP: no CPUFreq policy could be pinned (cooling active or no userspace/performance governor), there is no DCVS state to carry through suspend"

for d in /sys/class/devfreq/*; do
    [ -r "$d/cur_freq" ] || continue
    printf '%s governor=%s cur=%s\n' "${d##*/}" "$(cat "$d/governor" 2>/dev/null)" "$(cat "$d/cur_freq" 2>/dev/null)" >>"$OUT_DIR/devfreq-before.txt"
done
[ ! -s "$OUT_DIR/devfreq-before.txt" ] || log_file_with_label DEVFREQ-BEFORE "$OUT_DIR/devfreq-before.txt" 40

# Cycles.
total=0
cycles_ok=0
suspend_failed=0
for mode in $MODES; do
    if [ "$mode" != default ] && [ "$(suspend_selected_mem_sleep 2>/dev/null)" != "$mode" ]; then
        if ! { printf '%s\n' "$mode" >/sys/power/mem_sleep; } 2>"$OUT_DIR/mem_sleep.err"; then
            test_result_record FAIL "Selecting mem_sleep $mode failed ($(cat "$OUT_DIR/mem_sleep.err")) although it is offered"
            continue
        fi
    fi
    cycle=0
    while [ "$cycle" -lt "$CYCLES" ]; do
        if ! used=$(time_budget_fits "$START_S" "$TIME_BUDGET" "$((SLEEP_S + 40))"); then
            test_result_record FAIL "Budget cut: ${used}s used, the next $mode cycle may not end within the --time-budget of $TIME_BUDGET s; $total cycles were run"
            break 2
        fi
        cycle=$((cycle + 1))
        total=$((total + 1))
        tag="$mode-$cycle"
        log_info "[$tag] suspending for ${SLEEP_S}s (mem_sleep $(suspend_selected_mem_sleep 2>/dev/null), rtc $rtc_name)"
        cycle_rc=0
        suspend_rtc_wake_cycle_checked "$rtc_name" "$SLEEP_S" "$OUT_DIR/$tag" || cycle_rc=$?
        log_info "[$tag] returned after ${SUSPEND_CYCLE_SECONDS}s $SUSPEND_CYCLE_NOTE"
        log_file_with_label "$tag-SUSPEND" "$OUT_DIR/$tag-suspend.log" 10
        if [ "$cycle_rc" -eq 2 ]; then
            log_file_with_label_escaped "$tag-PM" "$OUT_DIR/$tag-pm.log" 20
            test_result_record FAIL "[$tag] the suspend call returned 0 but nothing shows the cycle completed: $SUSPEND_CYCLE_NOTE; the kernel log of the cycle was unreadable or rotated and no suspend_stats counter is readable, keep the kernel log readable or provide /sys/power/suspend_stats"
            suspend_failed=1
            break 2
        fi
        if [ "$cycle_rc" -ne 0 ]; then
            log_file_with_label_escaped "$tag-PM" "$OUT_DIR/$tag-pm.log" 20
            test_result_record FAIL "[$tag] the suspend cycle did not complete: $SUSPEND_CYCLE_NOTE, see $OUT_DIR/$tag-suspend.log"
            suspend_failed=1
            break 2
        fi
        cycles_ok=$((cycles_ok + 1))
        entry=$SUSPEND_CYCLE_ENTRY
        if [ "$mode" != default ] && [ "$entry" != unlogged ] && [ "$entry" != "$mode" ]; then
            test_result_record FAIL "[$tag] mem_sleep selects $mode but the kernel logged 'PM: suspend entry ($entry)'"
        fi
        sleep 1
        for pol in $pinned; do
            p="$ROOT/cpufreq/$pol"
            now=$(cpufreq_policy_state "$p")
            before=$(cat "$OUT_DIR/$pol-before.txt")
            if [ "$now" != "$before" ]; then
                kd=$(cpufreq_known_defect_note "$p")
                [ "$(cat "$p/scaling_driver" 2>/dev/null)" != qcom-cpufreq-hw ] || kd=" (qcom-cpufreq-hw ->get() after resume)"
                printf '%s %s\n' "$tag" "$now" >>"$OUT_DIR/$pol-lost.txt"
                log_warn "[$tag][$pol] before [$before] after [$now]$kd"
            fi
            if [ -s "$OUT_DIR/$pol-stats-0.txt" ]; then
                cpufreq_stats_snapshot "$p" "$OUT_DIR/$pol-stats-$total.txt" >/dev/null 2>&1 || :
                if ! sm=$(cpufreq_stats_monotonic "$OUT_DIR/$pol-stats-$((total - 1)).txt" "$OUT_DIR/$pol-stats-$total.txt"); then
                    printf '%s %s\n' "$tag" "$sm" >>"$OUT_DIR/$pol-stats-bad.txt"
                fi
            fi
            if [ -s "$OUT_DIR/$pol-votecpu.txt" ]; then
                vcpu=$(cat "$OUT_DIR/$pol-votecpu.txt")
                cat "$SUMMARY" >"$OUT_DIR/$tag-summary.txt" 2>/dev/null || :
                cur=$(cat "$p/scaling_cur_freq" 2>/dev/null)
                vrc=0
                vote=$(interconnect_cpu_opp_vote "$OUT_DIR/$tag-summary.txt" "$vcpu" "$OUT_DIR/opp-$pol.txt" "$cur") || vrc=$?
                case "$vrc" in
                    0) ;;
                    1) printf '%s cpu%s at %s kHz %s\n' "$tag" "$vcpu" "$cur" "$vote" >>"$OUT_DIR/$pol-vote-bad.txt" ;;
                    2) log_info "[$tag][$pol] $cur kHz is not an OPP of its table, votes not compared" ;;
                    *) printf '%s cpu%s has no request in interconnect_summary\n' "$tag" "$vcpu" >>"$OUT_DIR/$pol-vote-bad.txt" ;;
                esac
            fi
        done
        klog_rc=0
        mkdir -p "$OUT_DIR/$tag"
        klog=$(cpufreq_kernel_log_errors "$SUSPEND_CYCLE_MARK" "$OUT_DIR/$tag" 2>/dev/null) || klog_rc=$?
        # Only cpufreq and the CPU hotplug callbacks (deep suspend takes
        # the non-boot CPUs offline) attribute a fault; a resume fault of
        # another driver is logged as another fault, not counted.
        hp=""
        if [ -s "$OUT_DIR/$tag-kernel.log" ] &&
            cpu_hotplug_fault_report "$OUT_DIR/$tag-kernel.log" "$OUT_DIR/$tag" "suspend cycle $tag" 'cpufreq|sugov_[a-z_]+|schedutil|qcom_cpufreq_hw_[a-z_]+|scmi_cpufreq_[a-z_]+|freq_qos_[a-z_]+'; then
            hp=$(cat "$OUT_DIR/$tag/hotplug-failures.log" "$OUT_DIR/$tag/hotplug-lockups.log" "$OUT_DIR/$tag/kernel-faults.log" 2>/dev/null | grep -m 1 -E 'failed|WARNING:|BUG:|Oops|Unable to handle|blocked for more than|lockup|LOCKUP|stall' | cut -c1-160)
            hp=${hp:-see $OUT_DIR/$tag/kernel-faults.log}
        fi
        if [ "$klog_rc" -eq 1 ] || [ -n "$hp" ]; then
            log_file_with_label_escaped "$tag-KERNEL" "$OUT_DIR/$tag/kernel-cpufreq-errors.log" 20
            printf '%s %s %s\n' "$tag" "$klog" "$hp" >>"$OUT_DIR/kernel-bad.txt"
        fi
    done
done

if [ "$cycles_ok" -gt 0 ]; then
    for pol in $pinned; do
        if [ -s "$OUT_DIR/$pol-lost.txt" ]; then
            log_file_with_label "$pol-LOST" "$OUT_DIR/$pol-lost.txt" 20
            test_result_record FAIL "$pol did not come back from suspend with [$(cat "$OUT_DIR/$pol-before.txt")]: $(head -n 1 "$OUT_DIR/$pol-lost.txt") ($(wc -l <"$OUT_DIR/$pol-lost.txt" | tr -d ' ') of $cycles_ok cycles)"
        else
            test_result_record PASS "$pol came back from the $cycles_ok completed suspend cycles with [$(cat "$OUT_DIR/$pol-before.txt")]"
        fi
        if [ -s "$OUT_DIR/$pol-stats-bad.txt" ]; then
            test_result_record FAIL "$pol cpufreq_stats fell across suspend: $(head -n 1 "$OUT_DIR/$pol-stats-bad.txt")"
        fi
        if [ -s "$OUT_DIR/$pol-votecpu.txt" ]; then
            if [ -s "$OUT_DIR/$pol-vote-bad.txt" ]; then
                test_result_record FAIL "$pol CPU interconnect votes do not match its frequency after resume: $(head -n 1 "$OUT_DIR/$pol-vote-bad.txt")"
            else
                test_result_record PASS "$pol CPU interconnect votes match the OPP of its frequency after every resume"
            fi
        fi
    done
    if [ -s "$OUT_DIR/kernel-bad.txt" ]; then
        test_result_record FAIL "The kernel logged cpufreq or CPU hotplug faults across suspend: $(head -n 1 "$OUT_DIR/kernel-bad.txt")"
    elif [ "$suspend_failed" -eq 0 ]; then
        test_result_record PASS "All $cycles_ok suspend cycles ([$MODES]) completed and counted as a success, with no cpufreq or CPU hotplug fault in the kernel log"
    else
        log_info "No cpufreq or CPU hotplug fault in the kernel log of the $cycles_ok cycles that completed"
    fi
    for d in /sys/class/devfreq/*; do
        [ -r "$d/cur_freq" ] || continue
        printf '%s governor=%s cur=%s\n' "${d##*/}" "$(cat "$d/governor" 2>/dev/null)" "$(cat "$d/cur_freq" 2>/dev/null)" >>"$OUT_DIR/devfreq-after.txt"
    done
    [ ! -s "$OUT_DIR/devfreq-after.txt" ] || log_file_with_label DEVFREQ-AFTER "$OUT_DIR/devfreq-after.txt" 40
fi
restore_state || test_result_record FAIL "A policy or mem_sleep could not be restored after the cycles"
log_info "Run time $(($(get_monotonic_seconds) - START_S)) s of the --time-budget $TIME_BUDGET s"
test_result_finish
