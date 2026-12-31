#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Check what a CPUFreq policy keeps while all of its CPUs are offline, and
# what it gets back when they return. Taking the last CPU of a policy
# offline stops and exits its governor and leaves the policy inactive: its
# sysfs directory stays, and every attribute read or write answers EBUSY
# (cpufreq.c show()/store()). Bringing a CPU back restarts the governor that
# was set (last_governor) with the user scaling_min_freq/scaling_max_freq
# requests, which live in the policy and are not freed, keeps a per-policy
# boost setting while global boost is on, keeps the cpufreq_stats counters,
# and sets the frequency the governor asks for again; qcom-cpufreq-hw also
# keeps the CPU interconnect votes in step with that frequency. Policies
# that hold CPU0 are left alone: CPU0 is never taken offline.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_interconnect.sh"

TESTNAME="CPUFreq_Policy_Hotplug_Persistence_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

POLICIES=""
CYCLES=3
SETTLE_MS=500
WRITE_TIMEOUT=20
TIME_BUDGET=600
OUT_DIR=""
BOOST_ROOT=/sys/devices/system/cpu/cpufreq/boost

usage() {
    cat <<EOF
Usage: $0 [options]

  --policies "LIST"   Policies to check, e.g. "policy4 policy7" (default: every
                      policy whose CPUs can all go offline; CPU0 never does)
  --cycles N          Offline/online cycles per policy, 1 to 20 (default $CYCLES)
  --settle-ms N       Wait after bringing a policy back before reading it,
                      50 to 5000 (default $SETTLE_MS)
  --write-timeout S   A CPU online write taking longer fails, 2 to 120 (default $WRITE_TIMEOUT)
  --time-budget S     The cycles must fit in it, 60 to 3600 s (default $TIME_BUDGET)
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
            --policies|--cycles|--settle-ms|--write-timeout|--time-budget)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL: $1 needs a value, see --help"
                case "$1" in
                    --policies) POLICIES=$2 ;;
                    --cycles) CYCLES=$2 ;;
                    --settle-ms) SETTLE_MS=$2 ;;
                    --write-timeout) WRITE_TIMEOUT=$2 ;;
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
# Bring every CPU this run took offline back, then restore every saved
# policy the run changed (cpufreq_saved_policies_restore: limits only while
# they read a value this run left, the governor, the userspace request and
# the per-policy boost). Returns 1 when something could not be restored.
# shellcheck disable=SC2317
restore_policies() {
    rp_rc=0
    cpu_hotplug_cleanup_registered || rp_rc=1
    [ -n "${OUT_DIR:-}" ] || return "$rp_rc"
    cpufreq_saved_policies_restore "$OUT_DIR/policies" || rp_rc=1
    return "$rp_rc"
}

# set_cpus <0|1> <cpu-list> <evidence-prefix>
# cpu_hotplug_timed_write_list with --write-timeout: print the slowest
# write in ms, or the reason and return 1 when a write is refused, EBUSY
# included, or hangs.
set_cpus() {
    sc_rc=0
    sc_out=$(cpu_hotplug_timed_write_list "$1" "$2" "$3" "$WRITE_TIMEOUT") || sc_rc=$?
    case "$sc_rc" in
        0) printf '%s\n' "$sc_out" | sed -n 's/.* max_ms=\([0-9]*\).*/\1/p' ;;
        3)
            printf 'an offline write was refused with EBUSY (%s)\n' "$sc_out"
            return 1
            ;;
        *)
            printf '%s\n' "$(printf '%s\n' "$sc_out" | sed -n 's/.* failed=//p')"
            return 1
            ;;
    esac
}

parse_args "$@"
is_decimal_in_range "$CYCLES" 1 20 || test_result_finish FAIL "$TESTNAME FAIL: --cycles must be 1 to 20, got '$CYCLES'"
is_decimal_in_range "$SETTLE_MS" 50 5000 || test_result_finish FAIL "$TESTNAME FAIL: --settle-ms must be 50 to 5000, got '$SETTLE_MS'"
is_decimal_in_range "$WRITE_TIMEOUT" 2 120 || test_result_finish FAIL "$TESTNAME FAIL: --write-timeout must be 2 to 120, got '$WRITE_TIMEOUT'"
is_decimal_in_range "$TIME_BUDGET" 60 3600 || test_result_finish FAIL "$TESTNAME FAIL: --time-budget must be 60 to 3600, got '$TIME_BUDGET'"

# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=restore_policies
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted by a signal, restore attempted"' HUP INT TERM
START_S=$(get_monotonic_seconds)

log_info "-------------------- Starting $TESTNAME --------------------"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr cat date; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities (awk grep sed sort tr cat date) are missing from the image"
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "$TESTNAME SKIP: CPU hotplug and the CPUFreq writes need root (uid $(id -u))"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $PWD/results"
mkdir -p "$OUT_DIR/policies" || test_result_finish FAIL "$TESTNAME FAIL: cannot create $OUT_DIR/policies"
log_info "Evidence: $OUT_DIR"
# Settle the wall clock once before the first measurement (RTC, then the
# kernel build time, then a running time sync); durations stay on the
# monotonic clock, since the wall clock can still step at NTP sync.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true
log_info "Settings: policies=${POLICIES:-auto} cycles=$CYCLES settle_ms=$SETTLE_MS write_timeout=${WRITE_TIMEOUT}s time_budget=${TIME_BUDGET}s"
log_info "kernel=$(uname -r) model=$(tr -d '\000' 2>/dev/null </proc/device-tree/model) global_boost=$(cat "$BOOST_ROOT" 2>/dev/null || echo absent)"
settle=$(awk -v ms="$SETTLE_MS" 'BEGIN { printf "%.3f", ms / 1000 }')

select_rc=0
SELECTED=$(cpufreq_select_policies "$POLICIES") || select_rc=$?
case "$select_rc" in
    0) ;;
    4) test_result_finish SKIP "$TESTNAME SKIP: $SELECTED" ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: --policies or CPUFreq registration: $SELECTED" ;;
esac
ROOT=$(cpufreq_cpu_root)
SUMMARY=""
if icc_dir=$(interconnect_debugfs_dir); then
    SUMMARY="$icc_dir/interconnect_summary"
fi
INITIAL_ONLINE=$(get_online_cpus | tr '\n' ' ')
cpu_hotplug_reset_registry
mark=$(kernel_log_mark 2>/dev/null || printf '0\n')
checked=0
longest=60

for pol in $SELECTED; do
    p="$ROOT/cpufreq/$pol"
    hp_rc=0
    cpus=$(cpufreq_policy_hotplug_cpus "$p") || hp_rc=$?
    related_rc=0
    related=$(cat "$p/related_cpus" 2>&1) || related_rc=$?
    if [ "$hp_rc" -ne 0 ]; then
        msg="$pol [CPUs $related] cannot go wholly offline (it holds CPU0, which this test never takes offline, or a CPU without an online control), it never becomes inactive"
        if [ "$related_rc" -ne 0 ]; then
            # cpufreq's show() answers EBUSY for every attribute of an
            # inactive policy: all of its CPUs were already offline.
            msg="$pol is inactive at the start (related_cpus: ${related:-unreadable}): every CPU of it was offline before this run, which did not take them offline (online CPUs: $(get_online_cpus | tr '\n' ' ')); bring them online to check it"
        fi
        if [ -n "$POLICIES" ]; then
            test_result_record SKIP "$msg"
        else
            log_info "$msg"
        fi
        continue
    fi
    govs=$(cat "$p/scaling_available_governors" 2>/dev/null)
    saved="$OUT_DIR/policies/$pol"
    if ! state=$(cpufreq_policy_save "$p" "$saved"); then
        test_result_record FAIL "$pol could not be saved ($(cpu_policy_limit_evidence "$p")), it is not changed"
        continue
    fi
    orig_gov=$(kv_get "$state" governor)
    orig_min=$(kv_get "$state" min)
    orig_max=$(kv_get "$state" max)
    orig_boost=$(cat "$saved/boost" 2>/dev/null || printf -- '-\n')
    gov=performance
    [ "$orig_gov" != performance ] || gov=powersave
    case " $govs " in
        *" $gov "*) ;;
        *)
            test_result_record SKIP "$pol offers no $gov governor ([$govs]), the restarted governor cannot be told apart from $orig_gov"
            continue
            ;;
    esac
    if [ -f "$saved/cooling" ] && held=$(cat "$saved/cooling"); then
        test_result_record SKIP "$pol is capped by active cooling ($held), its limits and frequency after online would follow the thermal state; check it on a cool board"
        continue
    fi
    werr="$OUT_DIR/$pol-write.err"
    imax=$(cat "$p/cpuinfo_max_freq" 2>/dev/null)
    # The user maximum goes to the top first, which tells a firmware cap
    # from the user limit (cpufreq_policy_saved_max_check); the limits set
    # below then stay at or under such a cap.
    if ! cpufreq_policy_written "$saved" "" "$imax"; then
        test_result_record FAIL "$pol: cannot record its changes under $saved"
        continue
    fi
    if sysfs_attr_write "$p/scaling_max_freq" "$imax" "$werr" && note=$(cpufreq_policy_saved_max_check "$saved"); then
        log_warn "$note"
    fi
    cap=$(cat "$saved/max_cap" 2>/dev/null || true)
    table=$(tr ' ' '\n' <"$p/scaling_available_frequencies" 2>/dev/null | grep -E '^[0-9]+$' |
        awk -v c="$cap" 'c == "" || $1 + 0 <= c + 0' | sort -n | tr '\n' ' ')
    # A quarter and three quarters up the table: both differ from the
    # defaults, so a limit falling back to cpuinfo_min/max_freq shows.
    pick=$(awk -v t="$table" 'BEGIN {
        n = split(t, f, " ")
        if (n < 2) exit 1
        h = int(3 * n / 4) + 1
        if (h > n) h = n
        print f[int(n / 4) + 1], f[h]
    }') || {
        if [ -n "$cap" ]; then
            test_result_record SKIP "$pol: a firmware cap holds scaling_max_freq at $cap kHz, leaving [$table] of its table, too few to move the limits off their defaults (caps: $(cpufreq_policy_cap_evidence "$p"))"
        else
            test_result_record SKIP "$pol has one frequency ([$table]), the limits cannot be moved off their defaults"
        fi
        restore_policies || :
        continue
    }
    f_lo=${pick% *}
    f_hi=${pick#* }
    expect_cur=$f_hi
    [ "$gov" = performance ] || expect_cur=$f_lo
    set_boost=-
    global_boost=$(cat "$BOOST_ROOT" 2>/dev/null || echo 0)
    if [ "$orig_boost" != - ] && [ "$global_boost" = 1 ]; then
        set_boost=0
        [ "$orig_boost" = 1 ] || set_boost=1
    fi
    for c in $cpus; do
        cpu_hotplug_record_offlined_cpu "$c"
    done
    lmh=$(cpufreq_policy_lmh_irq_name "$p" || true)
    driver=$(cat "$p/scaling_driver" 2>/dev/null)
    log_info "[$pol] driver=$driver related=[$related] hotplug=[$cpus] original=$orig_gov $orig_min..$orig_max kHz boost=$orig_boost table=[$table]${cap:+ firmware_cap=$cap} set=$gov $f_lo..$f_hi kHz boost=$set_boost expected_cur=$expect_cur lmh=${lmh:-none}"

    # What this run may leave in the limits: the values set and the
    # inactive-policy write, added to the top recorded above.
    if ! cpufreq_policy_written "$saved" "$f_lo" "$f_hi $f_lo"; then
        test_result_record FAIL "$pol: cannot record its changes under $saved"
        restore_policies || :
        continue
    fi
    if ! cpufreq_set_limits "$p" "$f_lo" "$f_hi" || ! sysfs_attr_write "$p/scaling_governor" "$gov" "$werr"; then
        test_result_record FAIL "$pol: setting $gov $f_lo..$f_hi kHz on the online policy failed ($(cat "$werr" 2>/dev/null)): $(cpu_policy_limit_evidence "$p")"
        restore_policies || :
        continue
    fi
    if [ "$set_boost" != - ] && ! sysfs_attr_write "$p/boost" "$set_boost" "$werr"; then
        log_warn "[$pol] per-policy boost=$set_boost was rejected ($(cat "$werr")), boost persistence not checked"
        set_boost=-
    fi
    sleep "$settle"
    want="$gov $f_lo $f_hi"
    got="$(cat "$p/scaling_governor" 2>/dev/null) $(cat "$p/scaling_min_freq" 2>/dev/null) $(cat "$p/scaling_max_freq" 2>/dev/null)"
    if [ "$got" != "$want" ]; then
        test_result_record FAIL "$pol reads $got after writing $want on the online policy: $(cpu_policy_limit_evidence "$p")"
        restore_policies || :
        continue
    fi
    cpufreq_stats_snapshot "$p" "$OUT_DIR/$pol-stats-0.txt" >/dev/null 2>&1
    stats_rc=$?
    cpu0=$(cpufreq_policy_cpu "$p" 2>/dev/null || true)
    opps=""
    node=$(readlink -f "$ROOT/cpu$cpu0/of_node" 2>/dev/null || true)
    if [ "$driver" = qcom-cpufreq-hw ] && [ -n "$SUMMARY" ] && [ -n "$node" ] &&
        dt_opp_table_peaks "$node" >"$OUT_DIR/opp-$pol.txt" 2>/dev/null &&
        interconnect_summary_consumer_rows "$SUMMARY" "cpu$cpu0" >/dev/null 2>&1; then
        opps="$OUT_DIR/opp-$pol.txt"
    fi

    busy_bad=""
    persist_bad=""
    cur_bad=""
    stats_bad=""
    vote_bad=""
    hp_bad=""
    max_off=0
    max_on=0
    cycle=0
    held_note=""
    while [ "$cycle" -lt "$CYCLES" ]; do
        if ! used=$(time_budget_fits "$START_S" "$TIME_BUDGET" "$longest"); then
            test_result_record FAIL "$pol: budget cut after $cycle of $CYCLES cycles: ${used}s used, the next cycle may take ${longest}s and the --time-budget is ${TIME_BUDGET}s; raise --time-budget or lower --cycles"
            break
        fi
        cycle=$((cycle + 1))
        c_start=$(get_monotonic_seconds)
        if ! off_ms=$(set_cpus 0 "$cpus" "$OUT_DIR/$pol-c$cycle-off"); then
            hp_bad="$hp_bad cycle $cycle: $off_ms;"
            break
        fi
        [ "$off_ms" -le "$max_off" ] || max_off=$off_ms
        # While inactive: the directory stays and every attribute is EBUSY.
        if [ ! -d "$p" ]; then
            busy_bad="$busy_bad cycle $cycle: $p disappeared while its CPUs were offline;"
        else
            for a in scaling_governor scaling_min_freq scaling_max_freq scaling_cur_freq related_cpus stats/total_trans; do
                [ -e "$p/$a" ] || continue
                if v=$(sysfs_attr_read_error "$p/$a" "$werr"); then
                    busy_bad="$busy_bad cycle $cycle: $a read '$v' on the inactive policy;"
                elif [ "$(cat "$werr")" != "Device or resource busy" ]; then
                    busy_bad="$busy_bad cycle $cycle: $a read failed with '$(cat "$werr")', not EBUSY;"
                fi
            done
            for w in "scaling_governor $orig_gov" "scaling_max_freq $f_lo" "scaling_min_freq $f_lo"; do
                a=${w%% *}
                if sysfs_attr_write "$p/$a" "${w#* }" "$werr"; then
                    busy_bad="$busy_bad cycle $cycle: writing ${w#* } to $a on the inactive policy succeeded;"
                elif [ "$(cat "$werr")" != "Device or resource busy" ]; then
                    busy_bad="$busy_bad cycle $cycle: writing $a failed with '$(cat "$werr")', not EBUSY;"
                fi
            done
        fi
        if ! on_ms=$(set_cpus 1 "$cpus" "$OUT_DIR/$pol-c$cycle-on"); then
            hp_bad="$hp_bad cycle $cycle: $on_ms;"
            break
        fi
        [ "$on_ms" -le "$max_on" ] || max_on=$on_ms
        sleep "$settle"
        got_max=$(cat "$p/scaling_max_freq" 2>/dev/null)
        got="$(cat "$p/scaling_governor" 2>/dev/null) $(cat "$p/scaling_min_freq" 2>/dev/null) $got_max"
        if [ "$got" != "$want" ]; then
            # scaling_max_freq reads the lowest freq QoS maximum: a cooling
            # device or a firmware cap engaged during the cycles is not a
            # lost user limit.
            held=""
            if [ "${got% *}" = "$gov $f_lo" ] && is_unsigned_number "$got_max" && [ "$got_max" -lt "$f_hi" ]; then
                held=$(cpufreq_policy_cooling_active "$p" || cpufreq_policy_driver_cap_note "$p" || true)
            fi
            if [ -n "$held" ]; then
                log_warn "[$pol] cycle $cycle: scaling_max_freq reads $got_max kHz, set $f_hi kHz, held by $held (caps: $(cpufreq_policy_cap_evidence "$p")); not judged"
            else
                persist_bad="$persist_bad cycle $cycle: $got;"
            fi
        fi
        if [ "$set_boost" != - ]; then
            b=$(cat "$p/boost" 2>/dev/null)
            [ "$b" = "$set_boost" ] || persist_bad="$persist_bad cycle $cycle: boost=$b, set $set_boost;"
        fi
        cur=$(cat "$p/scaling_cur_freq" 2>/dev/null)
        if [ "$cur" != "$expect_cur" ]; then
            if h=$(cpufreq_policy_request_held "$p" "$expect_cur"); then
                held_note="cycle $cycle: $cur kHz held by $h"
            else
                cur_bad="$cur_bad cycle $cycle: $cur kHz;"
            fi
        fi
        if [ "$stats_rc" -eq 0 ]; then
            cpufreq_stats_snapshot "$p" "$OUT_DIR/$pol-stats-$cycle.txt" >/dev/null 2>&1 || :
            if ! sm=$(cpufreq_stats_monotonic "$OUT_DIR/$pol-stats-$((cycle - 1)).txt" "$OUT_DIR/$pol-stats-$cycle.txt"); then
                stats_bad="$stats_bad cycle $cycle: $sm;"
            fi
        fi
        if [ -n "$opps" ]; then
            cpu_now=$(cpufreq_policy_cpu "$p" 2>/dev/null || printf '%s\n' "$cpu0")
            cat "$SUMMARY" >"$OUT_DIR/$pol-c$cycle-summary.txt" 2>/dev/null || :
            vrc=0
            vote=$(interconnect_cpu_opp_vote "$OUT_DIR/$pol-c$cycle-summary.txt" "$cpu_now" "$opps" "$cur") || vrc=$?
            case "$vrc" in
                0) ;;
                1) vote_bad="$vote_bad cycle $cycle: cpu$cpu_now at $cur kHz $vote;" ;;
                2) log_info "[$pol] cycle $cycle: $cur kHz is not an OPP of $opps, votes not compared" ;;
                *) vote_bad="$vote_bad cycle $cycle: cpu$cpu_now has no request in interconnect_summary;" ;;
            esac
        fi
        c_used=$(($(get_monotonic_seconds) - c_start))
        log_info "[$pol] cycle $cycle/$CYCLES: offline ${off_ms} ms online ${on_ms} ms state=[$got] boost=$( [ -e "$p/boost" ] && cat "$p/boost" 2>/dev/null) cur=$cur kHz${lmh:+ $lmh=$(interrupt_action_total "$lmh" 2>/dev/null)} took ${c_used}s"
        [ $((c_used * 2 + 10)) -le "$longest" ] || longest=$((c_used * 2 + 10))
    done
    checked=$((checked + 1))
    [ -z "$held_note" ] || log_info "[$pol] frequency after online not judged once: $held_note"

    if [ -n "$hp_bad" ]; then
        test_result_record FAIL "$pol: a hotplug write failed:$hp_bad"
    fi
    if [ "$cycle" -eq 0 ]; then
        restore_policies || :
        continue
    fi
    if [ -n "$busy_bad" ]; then
        test_result_record FAIL "$pol: the inactive policy did not answer EBUSY (cpufreq.c show()/store()):$busy_bad"
    else
        test_result_record PASS "$pol: while CPUs [$cpus] were offline the policy directory stayed and every read and write of it answered EBUSY ($cycle cycles, offline <= ${max_off} ms, online <= ${max_on} ms)"
    fi
    if [ -n "$persist_bad" ]; then
        case "$driver" in
            scmi) note=" (scmi-cpufreq has no ->offline and runs ->exit/->init across the inactive period)" ;;
            *) note="" ;;
        esac
        test_result_record FAIL "$pol: after online the policy lost what was set ($want${set_boost:+ boost=$set_boost})$note:$persist_bad"
    else
        test_result_record PASS "$pol: after every online the policy restarted $gov with $f_lo..$f_hi kHz$( [ "$set_boost" = - ] || printf ' and boost=%s' "$set_boost")"
    fi
    if [ -n "$cur_bad" ]; then
        kd=$(cpufreq_known_defect_note "$p")
        test_result_record FAIL "$pol: after online the $gov governor did not set $expect_cur kHz, scaling_cur_freq reads$kd:$cur_bad"
    else
        test_result_record PASS "$pol: after every online scaling_cur_freq is the $gov target $expect_cur kHz"
    fi
    case "$stats_rc" in
        0)
            if [ -n "$stats_bad" ]; then
                test_result_record FAIL "$pol: cpufreq_stats fell across offline/online:$stats_bad"
            else
                test_result_record PASS "$pol: cpufreq_stats total_trans and time_in_state never fell across $cycle offline/online cycles"
            fi
            ;;
        2) log_info "[$pol] no cpufreq_stats (CONFIG_CPU_FREQ_STAT), the counter check does not apply" ;;
        *) log_warn "[$pol] cpufreq_stats unreadable before the cycles, the counter check was not run" ;;
    esac
    if [ -n "$opps" ]; then
        if [ -n "$vote_bad" ]; then
            test_result_record FAIL "$pol: after online the CPU interconnect votes do not match the OPP of the set frequency:$vote_bad"
        else
            test_result_record PASS "$pol: after every online the CPU interconnect votes match the OPP at $expect_cur kHz"
        fi
    fi
    restore_policies || test_result_record FAIL "$pol could not be restored to $orig_gov $orig_min..$orig_max kHz: $(cpu_policy_limit_evidence "$p")"
done

restore_policies || test_result_record FAIL "A CPU or policy of this run could not be restored"
now_online=$(get_online_cpus | tr '\n' ' ')
[ "$now_online" = "$INITIAL_ONLINE" ] || test_result_record FAIL "Online CPUs are [$now_online] after the run, they were [$INITIAL_ONLINE]"
# The kernel log judges what the cycles did; it is not a check on its own,
# so a run in which no policy was cycled stays SKIP (or FAIL).
klog_rc=0
klog=$(cpufreq_kernel_log_errors "$mark" "$OUT_DIR") || klog_rc=$?
case "$klog_rc" in
    0) log_info "Kernel log of the run: no cpufreq fault or driver error" ;;
    1)
        log_file_with_label_escaped KERNEL-CPUFREQ "$OUT_DIR/kernel-cpufreq-errors.log" 40
        test_result_record FAIL "The kernel logged cpufreq errors during the hotplug cycles: $klog"
        ;;
    *) log_warn "Kernel log unreadable, cpufreq kernel errors were not checked" ;;
esac
if [ "$checked" -gt 0 ] && kernel_log_since "$mark" "$OUT_DIR/kernel.log" 2>/dev/null; then
    hpf_rc=0
    cpu_hotplug_fault_report "$OUT_DIR/kernel.log" "$OUT_DIR" "the hotplug cycles" 'cpufreq|sugov_[a-z_]+|schedutil|qcom_cpufreq_hw_[a-z_]+|scmi_cpufreq_[a-z_]+|freq_qos_[a-z_]+' || hpf_rc=$?
    case "$hpf_rc" in
        0) test_result_record FAIL "The kernel logged faults of the hotplug or cpufreq paths during the cycles: $(cat "$OUT_DIR/hotplug-failures.log" "$OUT_DIR/hotplug-lockups.log" "$OUT_DIR/kernel-faults.log" 2>/dev/null | grep -m 1 -E 'failed|WARNING:|BUG:|Oops|Unable to handle|blocked for more than|lockup|LOCKUP|stall' | cut -c1-160)" ;;
        1) log_info "Kernel log of the cycles: no CPU bring-up or teardown failure and no fault attributed to the hotplug callbacks or cpufreq" ;;
        *) log_warn "Kernel log of the cycles unreadable, hotplug faults were not checked" ;;
    esac
fi
if [ "$checked" -eq 0 ]; then
    test_result_finish_skip_unless_failed "$TESTNAME SKIP: no selected CPUFreq policy was cycled (each holds CPU0 or a CPU without an online control, was already inactive at the start, is capped by cooling, or cannot move off its defaults; online CPUs $INITIAL_ONLINE), the inactive-policy path was not reached"
fi
log_info "Run time $(($(get_monotonic_seconds) - START_S)) s of the --time-budget $TIME_BUDGET s"
test_result_finish
