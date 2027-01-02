#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Race CPU hotplug of every CPUFreq policy's CPUs (CPU0 stays online)
# against governor switches, scaling_max_freq writes, schedutil
# rate_limit_us writes, cpufreq_stats resets and reads and attribute
# readers on the same policy, all started together and stopped at one
# deadline (cpufreq_concurrency_run in a hotplug run). A policy whose last
# CPU goes offline is inactive: the cpufreq core stops and exits its
# governor and answers its attributes with EBUSY, then restarts
# last_governor on the first online (cpufreq.c __cpufreq_offline() and
# cpufreq_online()). Every client must see only success, that EBUSY or the
# disappearance of the schedutil tunables; no write may hang; the kernel log
# must stay free of lockups and RCU stalls, and of faults and hung tasks
# attributed to the hotplug callbacks or cpufreq (cpu_hotplug_fault_report);
# and at the end every CPU is online, every policy has a valid governor, in-range
# limits and the state it had before, and its cpufreq_stats total_trans
# equals the sum of its trans_table. A policy inactive at the start is not
# compared, and a maximum held by an active cpufreq cooling device or a
# driver cap at the end, or a higher one once a cap held at the start has
# lifted, is logged as evidence, not failed.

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

TESTNAME="CPUFreq_Hotplug_Policy_Race_Stress"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

DURATION=60
LOADERS=""
DWELL_MS=100
WRITE_TIMEOUT=20
ROLES="hp gov gov lim rl st rd rd"
TIME_BUDGET=900

usage() {
    cat <<EOF
Usage: $0 [options]

  --duration S        Length of the race, 10 to 600 s (default $DURATION)
  --loaders N         Busy loops kept running, 0 to 64 (default: online CPUs, at most 4)
  --dwell-ms N        Time a policy's CPUs stay offline, then online, per
                      hotplug cycle, 10 to 5000 (default $DWELL_MS)
  --write-timeout S   A CPU online write taking longer fails, 2 to 120 (default $WRITE_TIMEOUT)
  --roles LIST        Clients per policy (default "$ROLES"): hp hotplug,
                      gov governor, lim scaling_max_freq, rl schedutil
                      rate_limit_us (selects schedutil when there is no
                      gov), st cpufreq_stats reset/read, rd readers
  --time-budget S     The race and its checks must fit in it, 60 to 3600 s
                      (default $TIME_BUDGET)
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
            --duration|--loaders|--dwell-ms|--write-timeout|--roles|--time-budget)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL: $1 needs a value, see --help"
                case "$1" in
                    --duration) DURATION=$2 ;;
                    --loaders) LOADERS=$2 ;;
                    --dwell-ms) DWELL_MS=$2 ;;
                    --write-timeout) WRITE_TIMEOUT=$2 ;;
                    --roles) ROLES=$2 ;;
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

# cleanup
# Bring back online every CPU the race may have left offline.
# shellcheck disable=SC2317
cleanup() {
    cpu_hotplug_cleanup_registered
}

parse_args "$@"
is_decimal_in_range "$DURATION" 10 600 || test_result_finish FAIL "$TESTNAME FAIL: --duration must be 10 to 600, got '$DURATION'"
is_decimal_in_range "$DWELL_MS" 10 5000 || test_result_finish FAIL "$TESTNAME FAIL: --dwell-ms must be 10 to 5000, got '$DWELL_MS'"
is_decimal_in_range "$WRITE_TIMEOUT" 2 120 || test_result_finish FAIL "$TESTNAME FAIL: --write-timeout must be 2 to 120, got '$WRITE_TIMEOUT'"
is_decimal_in_range "$TIME_BUDGET" 60 3600 || test_result_finish FAIL "$TESTNAME FAIL: --time-budget must be 60 to 3600, got '$TIME_BUDGET'"
[ -z "$LOADERS" ] || [ "$LOADERS" = 0 ] || is_decimal_in_range "$LOADERS" 1 64 || test_result_finish FAIL "$TESTNAME FAIL: --loaders must be 0 to 64, got '$LOADERS'"
for role in $ROLES; do
    case "$role" in
        hp|gov|lim|rl|st|rd) ;;
        *) test_result_finish FAIL "$TESTNAME FAIL: --roles has unknown client '$role', use hp gov lim rl st rd" ;;
    esac
done
[ $((DURATION + 90)) -lt "$TIME_BUDGET" ] || test_result_finish FAIL "$TESTNAME FAIL: --duration $DURATION s and about 90 s of checks do not fit the --time-budget of $TIME_BUDGET s; lower --duration or raise --time-budget"
case " $ROLES " in
    *" hp "*) ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: --roles must include hp, the hotplug client this test races the others against" ;;
esac

# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted by a signal, CPUs brought back online"' HUP INT TERM
START_S=$(get_monotonic_seconds)

log_info "-------------------- Starting $TESTNAME --------------------"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr cat date; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities (awk grep sed sort tr cat date) are missing from the image"
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "$TESTNAME SKIP: CPU hotplug and the CPUFreq writes need root (uid $(id -u))"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $PWD/results"
log_info "Evidence: $OUT_DIR"
# Settle the wall clock once before the first measurement (RTC, then the
# kernel build time, then a running time sync); durations stay on the
# monotonic clock, since the wall clock can still step at NTP sync.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true
if [ -z "$LOADERS" ]; then
    LOADERS=$(get_online_cpus | wc -l | tr -d ' ')
    [ "$LOADERS" -le 4 ] || LOADERS=4
fi
log_info "Settings: duration=${DURATION}s loaders=$LOADERS dwell_ms=$DWELL_MS write_timeout=${WRITE_TIMEOUT}s roles=[$ROLES] time_budget=${TIME_BUDGET}s"
log_info "kernel=$(uname -r) model=$(tr -d '\000' 2>/dev/null </proc/device-tree/model)"

select_rc=0
SELECTED=$(cpufreq_select_policies "") || select_rc=$?
case "$select_rc" in
    0) ;;
    4) test_result_finish SKIP "$TESTNAME SKIP: $SELECTED" ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: $SELECTED" ;;
esac
ROOT=$(cpufreq_cpu_root)
INITIAL_ONLINE=$(get_online_cpus | tr '\n' ' ')
note=$(cpu_hotplug_boot_cpu_offline_note "$(cat /sys/devices/system/cpu/online 2>/dev/null)") && log_warn "$note"
cpu_hotplug_reset_registry
whole=""
partial=""
for pol in $SELECTED; do
    p="$ROOT/cpufreq/$pol"
    hp_rc=0
    hp=$(cpufreq_policy_hotplug_cpus "$p") || hp_rc=$?
    lmh=$(cpufreq_policy_lmh_irq_name "$p" || true)
    # An inactive policy (no online CPU) answers EBUSY: "-" fields.
    if b_gov=$(cat "$p/scaling_governor" 2>/dev/null) && b_min=$(cat "$p/scaling_min_freq" 2>/dev/null) &&
        b_max=$(cat "$p/scaling_max_freq" 2>/dev/null); then
        printf '%s %s %s %s\n' "$pol" "$b_gov" "$b_min" "$b_max" >>"$OUT_DIR/before.txt"
    else
        printf '%s - - -\n' "$pol" >>"$OUT_DIR/before.txt"
        log_warn "[$pol] its attributes are unreadable before the race (an inactive policy answers EBUSY), its end state is not compared"
    fi
    case "$hp_rc" in
        0) whole="$whole $pol" ;;
        1) partial="$partial $pol" ;;
    esac
    for c in $hp; do
        cpu_hotplug_record_offlined_cpu "$c"
    done
    log_info "[$pol] driver=$(cat "$p/scaling_driver" 2>/dev/null) related=[$(cat "$p/related_cpus" 2>/dev/null)] hotplug=[${hp:-none}]$( [ "$hp_rc" -ne 0 ] || printf ' (whole policy, goes inactive)')$( [ "$hp_rc" -ne 1 ] || printf ' (CPU0 or a CPU without an online control stays)') governors=[$(cat "$p/scaling_available_governors" 2>/dev/null)] lmh=${lmh:-none}${lmh:+ count=$(interrupt_action_total "$lmh" 2>/dev/null)}"
done
if [ -z "$whole$partial" ]; then
    test_result_finish SKIP "$TESTNAME SKIP: no CPUFreq policy has a hot-pluggable CPU other than CPU0 (online CPUs ${INITIAL_ONLINE% }, writable cpuN/online: $(cpu_hotplug_capable_cpus 2>/dev/null | tr '\n' ' ')), there is nothing to race"
fi
[ -n "$whole" ] || log_warn "No policy can be taken wholly offline (it holds CPU0 or a CPU without an online control): the policies stay active, the inactive EBUSY window is not raced"

if ! time_budget_fits "$START_S" "$TIME_BUDGET" "$((DURATION + 90))" >/dev/null; then
    test_result_finish FAIL "$TESTNAME FAIL: --duration $DURATION s and about 90 s of checks do not fit the --time-budget of $TIME_BUDGET s; lower --duration or raise --time-budget"
fi
kmemleak=0
kmemleak_clear 2>/dev/null && kmemleak=1
mark=$(kernel_log_mark 2>/dev/null || printf '0\n')

# shellcheck disable=SC2034 # Read by cpufreq_concurrency_run.
CPUFREQ_CONC_ROLES=$ROLES
run_rc=0
cpufreq_concurrency_run "$OUT_DIR" "$DURATION" "$LOADERS" "$DWELL_MS" "$WRITE_TIMEOUT" >"$OUT_DIR/concurrency.log" 2>&1 || run_rc=$?
log_file_with_label CONCURRENCY "$OUT_DIR/concurrency.log" 200
case "$run_rc" in
    4) test_result_finish SKIP "$TESTNAME SKIP: no CPUFreq policy has two switchable governors besides userspace, the governor clients cannot run" ;;
esac

# 1. Overlap: every client ran inside one shared window, the hotplug
# clients cycled, and a wholly hot-pluggable policy went inactive.
if ov=$(cpufreq_concurrency_overlap "$OUT_DIR/concurrency.log"); then
    log_info "Overlap: $ov"
    ov_cs=$(printf '%s\n' "$ov" | sed -n 's/.*overlap_cs=\([0-9]*\).*/\1/p')
    hp_cycles=$(printf '%s\n' "$ov" | sed -n 's/.*hp_cycles=\([0-9]*\).*/\1/p')
    if [ "${ov_cs:-0}" -lt $((DURATION * 50)) ]; then
        test_result_record FAIL "The clients ran together for only ${ov_cs:-0} cs of the ${DURATION} s race ($ov), they did not overlap"
    elif [ "${hp_cycles:-0}" -eq 0 ]; then
        test_result_record FAIL "No hotplug write was made during the race ($ov)"
    else
        test_result_record PASS "All clients overlapped for $((ov_cs / 100)) s with $hp_cycles CPU online writes ($ov)"
    fi
    for pol in $whole; do
        pov=$(cpufreq_concurrency_overlap "$OUT_DIR/concurrency.log" "$pol" || true)
        inactive=$(printf '%s\n' "$pov" | sed -n 's/.*inactive=\([0-9]*\).*/\1/p')
        if [ "${inactive:-0}" -eq 0 ]; then
            test_result_record FAIL "$pol never went inactive although all its CPUs were taken offline in every cycle ($pov)"
        else
            log_info "[$pol] inactive $inactive times during the race ($pov)"
        fi
    done
else
    test_result_record FAIL "No client of the race reported a result, see $OUT_DIR/concurrency.log"
fi

# 2. Clients: only success, EBUSY of an inactive policy, or ENOENT/ENODEV
# of a schedutil tunable its governor exit removed (cpufreq_conc_worker).
failed=$(grep '^client=' "$OUT_DIR/concurrency.log" | grep -v ' rc=[05] ' | head -n 3 | sed 's/ start_cs=[^ ]* end_cs=[^ ]* max_hotplug_ms=[^ ]*//' | tr '\n' ';')
if [ -n "$failed" ]; then
    test_result_record FAIL "Clients failed during the race: ${failed%;}"
elif grep -q '^FAIL\|restore_rc=[1-9]' "$OUT_DIR/concurrency.log"; then
    test_result_record FAIL "The race ended with a failure: $(grep -m 1 '^FAIL\|restore_rc=[1-9]' "$OUT_DIR/concurrency.log")"
else
    totals=$(cpufreq_concurrency_overlap "$OUT_DIR/concurrency.log" || true)
    test_result_record PASS "Every write, read and hotplug request returned success, the EBUSY of an inactive policy or, for rate_limit_us, the ENOENT/ENODEV of a schedutil tunable removed by its governor's exit; none hung ($(grep -c '^client=' "$OUT_DIR/concurrency.log") clients, busy=$(kv_get "$totals" busy) removed=$(kv_get "$totals" removed) inactive=$(kv_get "$totals" inactive), $(grep -m 1 '^roles_not_exercised=' "$OUT_DIR/concurrency.log"))"
fi

# 3. End state: CPUs, governors, limits and stats.
cleanup || test_result_record FAIL "A CPU of the race could not be brought back online"
now_online=$(get_online_cpus | tr '\n' ' ')
[ "$now_online" = "$INITIAL_ONLINE" ] || test_result_record FAIL "Online CPUs are [$now_online] after the race, they were [$INITIAL_ONLINE]"
end_bad=""
stats_bad=""
stats_ok=""
while read -r pol gov0 min0 max0; do
    p="$ROOT/cpufreq/$pol"
    gov=$(cat "$p/scaling_governor" 2>/dev/null)
    min=$(cat "$p/scaling_min_freq" 2>/dev/null)
    max=$(cat "$p/scaling_max_freq" 2>/dev/null)
    if [ "$gov0" = - ]; then
        log_info "[$pol] inactive before the race, now '$gov' '$min'..'$max' kHz, its end state is not checked"
        continue
    fi
    if [ "$gov $min" != "$gov0 $min0" ]; then
        end_bad="$end_bad $pol is $gov $min..$max kHz, was $gov0 $min0..$max0 kHz;"
    elif [ "$max" != "$max0" ]; then
        # scaling_max_freq reads the lowest freq QoS maximum: a cooling
        # device engaged by the busy race, or a driver cap, is not the
        # restore's doing.
        # A cap held at the start (a cooling device at the save, or a
        # firmware cap found by cpufreq_policy_saved_max_check) can lift
        # during the race: the user limit then shows again.
        held=$(cpufreq_policy_cooling_active "$p" || cpufreq_policy_driver_cap_note "$p" || true)
        saved_max=$(kv_get "$(cat "$OUT_DIR/save/$pol/original_state" 2>/dev/null)" max)
        if [ -n "$held" ] && is_unsigned_number "$max" && is_unsigned_number "$max0" && [ "$max" -lt "$max0" ]; then
            log_warn "[$pol] scaling_max_freq reads $max kHz after the race, $max0 kHz before, held by $held (caps: $(cpufreq_policy_cap_evidence "$p")); not judged"
        elif is_unsigned_number "$max" && is_unsigned_number "$max0" && [ "$max" -gt "$max0" ] &&
            { [ -f "$OUT_DIR/save/$pol/cooling" ] || { [ "$saved_max" != "$max0" ] && [ "$saved_max" = "$max" ]; }; }; then
            log_warn "[$pol] scaling_max_freq reads $max kHz after the race, $max0 kHz before: the cap held at the start ($(cat "$OUT_DIR/save/$pol/cooling" 2>/dev/null || echo 'not a cooling device, see concurrency.log')) has lifted; not judged"
        else
            end_bad="$end_bad $pol is $gov $min..$max kHz, was $gov0 $min0..$max0 kHz;"
        fi
    fi
    case " $(cat "$p/scaling_available_governors" 2>/dev/null) " in
        *" $gov "*) ;;
        *) end_bad="$end_bad $pol governor '$gov' is not available;" ;;
    esac
    imin=$(cat "$p/cpuinfo_min_freq" 2>/dev/null)
    imax=$(cat "$p/cpuinfo_max_freq" 2>/dev/null)
    if ! is_unsigned_number "$min" || ! is_unsigned_number "$max" || [ "$min" -gt "$max" ] || [ "$min" -lt "$imin" ] || [ "$max" -gt "$imax" ]; then
        end_bad="$end_bad $pol limits $min..$max kHz outside $imin..$imax;"
    fi
    # total_trans and trans_table are separate reads; the snapshot reads
    # total_trans again after the table. A reading during which no
    # transition happened is judged exactly. When the governor kept moving
    # the frequency on every try, the sum must lie between the two reads.
    # Any reading outside them is an accounting defect.
    tries=0
    snap_rc=""
    tt_rc=""
    tt=""
    tt_moved=""
    while [ "$tries" -lt 5 ]; do
        tries=$((tries + 1))
        snap_rc=0
        cpufreq_stats_snapshot "$p" "$OUT_DIR/$pol-stats.txt" || snap_rc=$?
        [ "$snap_rc" -eq 0 ] || break
        tt_rc=0
        tt=$(cpufreq_stats_table_total "$OUT_DIR/$pol-stats.txt") || tt_rc=$?
        log_info "[$pol] cpufreq_stats reading $tries: $tt (rc=$tt_rc)"
        [ "$tt_rc" -eq 3 ] || break
        tt_moved="$tt"
        sleep 0.2 2>/dev/null || sleep 1
    done
    case "$snap_rc:$tt_rc" in
        2:*) log_info "[$pol] no cpufreq_stats (CONFIG_CPU_FREQ_STAT), the accounting check does not apply" ;;
        1:*) stats_bad="$stats_bad $pol stats/total_trans unreadable after the race;" ;;
        0:0) stats_ok="$stats_ok $pol($tt)" ;;
        0:3) stats_ok="$stats_ok $pol($tt_moved, within the transitions made during each of $tries readings)" ;;
        0:1) stats_bad="$stats_bad $pol $tt on reading $tries;" ;;
        *) log_info "[$pol] trans_table not readable ($tt), total_trans not cross-checked" ;;
    esac
done <"$OUT_DIR/before.txt"
if [ -n "$end_bad" ]; then
    test_result_record FAIL "Policy state after the race and restore:$end_bad"
else
    test_result_record PASS "All CPUs are online and every policy is back to its governor and limits"
fi
if [ -n "$stats_bad" ]; then
    test_result_record FAIL "cpufreq_stats accounting is inconsistent after the race (resets and transitions under hotplug):$stats_bad"
elif [ -n "$stats_ok" ]; then
    test_result_record PASS "cpufreq_stats total_trans equals the sum of trans_table:$stats_ok"
fi
for pol in $SELECTED; do
    lmh=$(cpufreq_policy_lmh_irq_name "$ROOT/cpufreq/$pol" || true)
    [ -z "$lmh" ] || log_info "[$pol] $lmh count after the race: $(interrupt_action_total "$lmh" 2>/dev/null). Not judged: the race does not heat the SoC into LMh throttling, which an offline of the cluster while throttled needs (qualcomm-linux/kernel#1792)"
done

# 4. Kernel log of the race.
if kernel_log_since "$mark" "$OUT_DIR/kernel.log" 2>/dev/null; then
    hpf_rc=0
    cpu_hotplug_fault_report "$OUT_DIR/kernel.log" "$OUT_DIR" "the race" 'cpufreq|sugov_[a-z_]+|schedutil|qcom_cpufreq_hw_[a-z_]+|scmi_cpufreq_[a-z_]+|freq_qos_[a-z_]+' || hpf_rc=$?
    klog_rc=0
    klog=$(cpufreq_kernel_log_errors "$mark" "$OUT_DIR") || klog_rc=$?
    [ "$klog_rc" -ne 1 ] || log_file_with_label_escaped CPUFREQ-KERNEL "$OUT_DIR/kernel-cpufreq-errors.log" 40
    if [ "$hpf_rc" -eq 0 ] || [ "$klog_rc" -eq 1 ]; then
        first=$(cat "$OUT_DIR/hotplug-failures.log" "$OUT_DIR/hotplug-lockups.log" "$OUT_DIR/kernel-faults.log" 2>/dev/null | grep -m 1 -E 'failed|WARNING:|BUG:|Oops|Unable to handle|blocked for more than|lockup|LOCKUP|stall' | cut -c1-160)
        test_result_record FAIL "The kernel logged faults of the hotplug or cpufreq paths during the race: ${first:-see $OUT_DIR/kernel-faults.log}${klog:+ $klog}"
    elif [ "$hpf_rc" -eq 2 ]; then
        log_warn "Kernel log of the race unreadable, its faults were not checked"
    else
        test_result_record PASS "Kernel log of the race has no CPU bring-up or teardown failure, lockup or RCU stall, and no fault or hung task attributed to the hotplug callbacks or cpufreq"
    fi
else
    log_warn "Kernel log unreadable, the race's kernel faults were not checked"
fi
if [ "$kmemleak" -eq 1 ]; then
    km_rc=0
    kmemleak_report "$OUT_DIR/kmemleak.log" 'cpufreq|sugov|schedutil|cpuhp|freq_qos|gov_attr|dbs_' || km_rc=$?
    case "$km_rc" in
        0)
            log_file_with_label_escaped KMEMLEAK "$OUT_DIR/kmemleak.log" 40
            test_result_record FAIL "kmemleak reports cpufreq objects leaked by the race, see $OUT_DIR/kmemleak.log"
            ;;
        1) log_info "kmemleak: no unreferenced cpufreq, governor or hotplug object" ;;
        *) log_warn "kmemleak scan failed, leaks were not checked" ;;
    esac
fi
log_info "Run time $(($(get_monotonic_seconds) - START_S)) s of the --time-budget $TIME_BUDGET s"
test_result_finish
