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

TESTNAME="CPUFreq_Load_Ramp_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

POLICIES=""
GOVERNOR=""
ITERATIONS=5
UP_CEILING_MS=500
DOWN_CEILING_MS=2000
UP_TIMEOUT_MS=2000
DOWN_TIMEOUT_MS=4000
LOAD_MS=2000
IDLE_MS=500
POLL_US=1000
HEARTBEAT_MS=
FLOOR_MS=300
MIN_BUSY_PCT=90
MAX_RUNTIME=300

usage() {
    cat <<EOF
Usage: $0 [--policies "policyN ..."] [--governor G] [--iterations N]
          [--up-ceiling-ms N] [--down-ceiling-ms N] [--up-timeout-ms N]
          [--down-timeout-ms N] [--load-ms N] [--idle-ms N] [--poll-us N]
          [--heartbeat-ms N] [--floor-ms N] [--min-busy-pct N] [--max-runtime S]
          [--help]

  --policies LIST      CPUFreq policies to measure, space separated names such
                       as "policy0 policy4" (default: every policy)
  --governor G         Governor to measure, selected for the run and restored
                       after it (default: each policy's current governor)
  --iterations N       Load on/off cycles per policy, 1 to 20 (default $ITERATIONS)
  --up-ceiling-ms N    Fail a policy whose slowest ramp to the cap under load
                       is above N ms (default $UP_CEILING_MS)
  --down-ceiling-ms N  Fail a policy whose slowest return to the idle level
                       after the load stops is above N ms (default $DOWN_CEILING_MS)
  --up-timeout-ms N    Give up the ramp-up after N ms, at least --up-ceiling-ms
                       (default $UP_TIMEOUT_MS)
  --down-timeout-ms N  Give up the ramp-down after N ms, at least
                       --down-ceiling-ms (default $DOWN_TIMEOUT_MS)
  --load-ms N          Load duration per cycle, at least 500 ms; the load also
                       lasts until the ramp-up ends (default $LOAD_MS)
  --idle-ms N          Idle sampling before each cycle, 100 to 5000 ms (default $IDLE_MS)
  --poll-us N          Frequency sampling period, 200 to 10000 us (default $POLL_US)
  --heartbeat-ms N     Period of a light task woken on the load CPU during the
                       idle sampling and the ramp-down, so that the governor
                       re-evaluates a policy whose CPUs are otherwise fully
                       idle; 0 disables it, 1 to 100 (default: 2.5
                       scheduler ticks from CONFIG_HZ rounded up, 10 at
                       HZ=250, HZ=100 assumed when the kernel config is
                       unreadable; a period of one tick or less keeps the
                       load CPU's tick running, and schedutil then holds a
                       single-CPU policy at its last request)
  --floor-ms N         Before each cycle, with the heartbeat running, lower
                       scaling_max_freq to the lowest frequency, wait up to
                       N ms for the policy to follow, hold it for three
                       heartbeat periods (at least 20 ms) and restore it, so
                       the governor chooses the idle level itself instead of
                       keeping a cap left by an earlier user; needs the
                       heartbeat, skipped while a cpufreq cooling device of
                       the policy is active; 0 disables it, up to 2000
                       (default $FLOOR_MS)
  --min-busy-pct N     Fail a cycle whose load CPU was busy less than N % of
                       the load window in /proc/stat, or whose loop used less
                       than N % of a CPU (its utime+stime), 50 to 100
                       (default $MIN_BUSY_PCT)
  --max-runtime S      Bound for all measurements, 30 to 3600 s (default $MAX_RUNTIME)
EOF
}

# parse_args <args...>
# Parse the command line into the suite settings.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --policies|--governor|--iterations|--up-ceiling-ms|--down-ceiling-ms|--up-timeout-ms|--down-timeout-ms|--load-ms|--idle-ms|--poll-us|--heartbeat-ms|--floor-ms|--min-busy-pct|--max-runtime)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
                case "$1" in
                    --policies) POLICIES=$2 ;;
                    --governor) GOVERNOR=$2 ;;
                    --iterations) ITERATIONS=$2 ;;
                    --up-ceiling-ms) UP_CEILING_MS=$2 ;;
                    --down-ceiling-ms) DOWN_CEILING_MS=$2 ;;
                    --up-timeout-ms) UP_TIMEOUT_MS=$2 ;;
                    --down-timeout-ms) DOWN_TIMEOUT_MS=$2 ;;
                    --load-ms) LOAD_MS=$2 ;;
                    --idle-ms) IDLE_MS=$2 ;;
                    --poll-us) POLL_US=$2 ;;
                    --heartbeat-ms) HEARTBEAT_MS=$2 ;;
                    --floor-ms) FLOOR_MS=$2 ;;
                    --min-busy-pct) MIN_BUSY_PCT=$2 ;;
                    --max-runtime) MAX_RUNTIME=$2 ;;
                esac
                shift 2
                ;;
            --help|-h)
                usage
                exit 0
                ;;
            *)
                test_result_finish FAIL "Unsupported option: $1, see --help"
                ;;
        esac
    done
}

# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cpufreq_measurement_cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by a signal, governor and limit restore attempted"' HUP INT TERM

parse_args "$@"
# Settle the wall clock before the first log line and the evidence directory
# name (RTC, then the kernel build time, then a running time sync); durations
# stay on the monotonic clock, since the wall clock can still step at NTP sync.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true
is_decimal_in_range "$ITERATIONS" 1 20 || test_result_finish FAIL "--iterations must be 1 to 20, got '$ITERATIONS'"
is_decimal_in_range "$UP_CEILING_MS" 1 60000 || test_result_finish FAIL "--up-ceiling-ms must be 1 to 60000, got '$UP_CEILING_MS'"
is_decimal_in_range "$DOWN_CEILING_MS" 1 60000 || test_result_finish FAIL "--down-ceiling-ms must be 1 to 60000, got '$DOWN_CEILING_MS'"
is_decimal_in_range "$UP_TIMEOUT_MS" "$UP_CEILING_MS" 60000 ||
    test_result_finish FAIL "--up-timeout-ms must be --up-ceiling-ms ($UP_CEILING_MS) to 60000, got '$UP_TIMEOUT_MS'"
is_decimal_in_range "$DOWN_TIMEOUT_MS" "$DOWN_CEILING_MS" 60000 ||
    test_result_finish FAIL "--down-timeout-ms must be --down-ceiling-ms ($DOWN_CEILING_MS) to 60000, got '$DOWN_TIMEOUT_MS'"
is_decimal_in_range "$LOAD_MS" 500 60000 || test_result_finish FAIL "--load-ms must be 500 to 60000, got '$LOAD_MS'"
is_decimal_in_range "$IDLE_MS" 100 5000 || test_result_finish FAIL "--idle-ms must be 100 to 5000, got '$IDLE_MS'"
is_decimal_in_range "$POLL_US" 200 10000 || test_result_finish FAIL "--poll-us must be 200 to 10000, got '$POLL_US'"
[ -z "$HEARTBEAT_MS" ] || is_decimal_in_range "$HEARTBEAT_MS" 0 100 ||
    test_result_finish FAIL "--heartbeat-ms must be 0 to 100, got '$HEARTBEAT_MS'"
# The heartbeat must sleep longer than one scheduler tick. With its next
# wakeup within a tick, the idle governor keeps the load CPU's tick running,
# tick_nohz_idle_stop_tick() never counts an idle entry, and on a single-CPU
# policy schedutil's busy-CPU hold (sugov_hold_freq()) then keeps the last
# request, so the ramp-down would time the hold instead of the governor.
TICK_HZ=$(kernel_tick_hz) || TICK_HZ=""
tick_note="CONFIG_HZ=$TICK_HZ"
if [ -z "$TICK_HZ" ]; then
    TICK_HZ=100
    tick_note="CONFIG_HZ unreadable, HZ=100 assumed"
fi
if [ -z "$HEARTBEAT_MS" ]; then
    HEARTBEAT_MS=$(( (2500 + TICK_HZ - 1) / TICK_HZ ))
    [ "$HEARTBEAT_MS" -le 100 ] || HEARTBEAT_MS=100
    log_info "Heartbeat period: $HEARTBEAT_MS ms, 2.5 scheduler ticks rounded up ($tick_note)"
elif [ "$HEARTBEAT_MS" -gt 0 ] && [ $((HEARTBEAT_MS * TICK_HZ)) -le 1000 ]; then
    log_warn "--heartbeat-ms $HEARTBEAT_MS is at most one scheduler tick ($tick_note): the load CPU's tick keeps running, and on a single-CPU policy schedutil's busy-CPU hold (sugov_hold_freq()) can keep the request at the cap after the load stops"
fi
is_decimal_in_range "$FLOOR_MS" 0 2000 || test_result_finish FAIL "--floor-ms must be 0 to 2000, got '$FLOOR_MS'"
is_decimal_in_range "$MIN_BUSY_PCT" 50 100 || test_result_finish FAIL "--min-busy-pct must be 50 to 100, got '$MIN_BUSY_PCT'"
is_decimal_in_range "$MAX_RUNTIME" 30 3600 || test_result_finish FAIL "--max-runtime must be 30 to 3600, got '$MAX_RUNTIME'"
case "$GOVERNOR" in
    performance|powersave|userspace)
        test_result_finish FAIL "--governor $GOVERNOR does not follow the load, select a load-tracking governor such as schedutil or ondemand"
        ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr cat wc sleep; then
    test_result_finish SKIP "Image-provided utilities are unavailable (awk grep sed sort tr cat wc sleep)"
fi
command -v python3 >/dev/null 2>&1 ||
    test_result_finish SKIP "python3 is not available: the ramp timing starts the pinned load and samples the frequency in one process on CLOCK_MONOTONIC (image: python3), see Runner/utils/cpufreq_kpi_client.py"
# The governor takes the floor as its own choice only at a scheduler event
# of the policy's CPUs while the floor is held (the client holds it for three
# heartbeat periods): an idle policy without the heartbeat may have none, and
# a restore before one can leave it at the floor.
if [ "$FLOOR_MS" -gt 0 ] && [ "$HEARTBEAT_MS" -eq 0 ]; then
    log_warn "No floor drop with --heartbeat-ms 0 (--floor-ms $FLOOR_MS ignored): without scheduler events while the floor is held, the governor can keep its choice from before the floor and leave the policy at the floor after the restore"
    FLOOR_MS=0
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"
log_info "Settings: iterations=$ITERATIONS governor=${GOVERNOR:-current} up_ceiling_ms=$UP_CEILING_MS down_ceiling_ms=$DOWN_CEILING_MS up_timeout_ms=$UP_TIMEOUT_MS down_timeout_ms=$DOWN_TIMEOUT_MS load_ms=$LOAD_MS idle_ms=$IDLE_MS poll_us=$POLL_US heartbeat_ms=$HEARTBEAT_MS floor_ms=$FLOOR_MS min_busy_pct=$MIN_BUSY_PCT max_runtime_s=$MAX_RUNTIME"
ROOT=$(cpufreq_cpu_root)
log_info "kernel=$(uname -r) model=$(tr -d '\000' </proc/device-tree/model 2>/dev/null) cpu_root=$ROOT"

select_rc=0
SELECTED=$(cpufreq_select_policies "$POLICIES") || select_rc=$?
case "$select_rc" in
    0) ;;
    4) test_result_finish SKIP "$SELECTED" ;;
    *) test_result_finish FAIL "--policies or CPUFreq registration: $SELECTED" ;;
esac
ONLINE=$(cpufreq_online_cpus | tr '\n' ',')
ONLINE=${ONLINE%,}
log_info "Policies measured: $SELECTED, online CPUs: $ONLINE"
if [ -n "$GOVERNOR" ] && [ "$(id -u)" -ne 0 ]; then
    test_result_finish FAIL "--governor $GOVERNOR needs root to write scaling_governor (uid $(id -u))"
fi

mark=$(kernel_log_mark 2>/dev/null || printf '0\n')
deadline=$(($(get_monotonic_seconds) + MAX_RUNTIME))
SUMMARY="$OUT_DIR/load_ramp_kpi.tsv"
printf 'policy\tgovernor\tcap_khz\tidle_p90_median_khz\tcycles\tat_top\tcapped\tup_median_ms\tup_p90_ms\tup_max_ms\tdown_median_ms\tdown_p90_ms\tdown_max_ms\tbusy_min_pct\ttask_min_pct\n' >"$SUMMARY"
CLIENT="$TOOLS/cpufreq_kpi_client.py"
# Set by cpufreq_restore_policy_logged: what a restore left or failed.
cpufreq_restore_note=""
# A PASS needs at least half of the cycles judged, not one sample.
MIN_JUDGED=$(((ITERATIONS + 1) / 2))
DTSUMMARY_AREA=""

for policy_name in $SELECTED; do
    [ -z "$DTSUMMARY_AREA" ] || dt_summary_end_area
    dt_summary_begin_area "$OUT_DIR" "$policy_name"
    policy="$ROOT/cpufreq/$policy_name"
    pdir="$OUT_DIR/$policy_name"
    mkdir -p "$pdir" || test_result_finish FAIL "Cannot create $pdir"
    related=$(cat "$policy/related_cpus" 2>/dev/null)
    # Load CPU: the least busy online member, over a 1 s /proc/stat window.
    # An inactive policy rejects every scaling_* read (EBUSY), so it is
    # recognized first.
    members=$(printf '%s' "$related" | tr ' ' ',')
    online_members=$(cpu_list_common "$members" "$ONLINE" | tr '\n' ' ')
    if [ -z "$online_members" ]; then
        test_result_record SKIP "$policy_name has no online CPU (related_cpus [$related], online $ONLINE), nothing to load"
        continue
    fi
    governors=$(cat "$policy/scaling_available_governors" 2>/dev/null)
    current=$(cat "$policy/scaling_governor" 2>/dev/null)
    governor=${GOVERNOR:-$current}
    log_info "[$policy_name] driver=$(cat "$policy/scaling_driver" 2>/dev/null) related=[$related] governor=$current available=[$governors] cpuinfo=$(cat "$policy/cpuinfo_min_freq" 2>/dev/null)..$(cat "$policy/cpuinfo_max_freq" 2>/dev/null) scaling=$(cat "$policy/scaling_min_freq" 2>/dev/null)..$(cat "$policy/scaling_max_freq" 2>/dev/null)"
    log_info "[$policy_name] caps: $(cpufreq_policy_cap_evidence "$policy")"
    case " $governors " in
        *" $governor "*) ;;
        *)
            test_result_record FAIL "$policy_name: --governor $governor is not available (available: [$governors])"
            continue
            ;;
    esac
    case "$governor" in
        performance|powersave|userspace)
            test_result_record SKIP "$policy_name runs the $governor governor, which does not follow the load, so there is no ramp to measure; select one with --governor schedutil (YAML RAMP_GOVERNOR)"
            continue
            ;;
    esac

    # cpu_busy_percent prints "cpuN pct", -1 for a CPU without ticks in the window.
    if ! cpu_stat_snapshot "$pdir/stat.before" || ! sleep 1 ||
        ! cpu_stat_snapshot "$pdir/stat.after" ||
        ! busy=$(cpu_busy_percent "$pdir/stat.before" "$pdir/stat.after"); then
        test_result_record FAIL "$policy_name: /proc/stat is unreadable, the load CPU and its busy share cannot be measured"
        continue
    fi
    member_busy=$(printf '%s\n' "$busy" | sed 's/^cpu//' | awk -v m=" $online_members " '$2 >= 0 && index(m, " " $1 " ")' | sort -k2,2n -k1,1n)
    log_info "[$policy_name] busy % over 1 s before loading: $(printf '%s\n' "$member_busy" | awk '{ printf "cpu%s=%s ", $1, $2 }')"
    load_cpu=$(printf '%s\n' "$member_busy" | sed -n '1s/ .*//p')
    if [ -z "$load_cpu" ]; then
        # cpu_busy_percent prints -1 for a CPU with no ticks in the window:
        # every online member went offline during it.
        test_result_record SKIP "$policy_name: its online CPUs ($online_members) had no /proc/stat ticks over the 1 s window ($(printf '%s\n' "$busy" | tr '\n' ' ')), so they went offline during it (CPU hotplug); online now: $(cpufreq_online_cpus | tr '\n' ',')"
        continue
    fi
    # The poller runs outside the policy when possible, else on another member.
    poll_cpu=$(cpu_list_missing "$ONLINE" "$members" | head -n 1 || true)
    if [ -z "$poll_cpu" ]; then
        poll_cpu=$(printf '%s\n' "$member_busy" | awk -v l="$load_cpu" '$1 != l { print $1; exit }')
        [ -z "$poll_cpu" ] ||
            log_warn "[$policy_name] every online CPU is in this policy, the sampler runs on member cpu$poll_cpu every $POLL_US us and adds a little to the policy load"
    fi
    if [ -z "$poll_cpu" ]; then
        test_result_record SKIP "$policy_name: only cpu$load_cpu is online, the sampler cannot run beside the load"
        continue
    fi

    targets_rc=0
    freqs=$(cpufreq_policy_targets "$policy") || targets_rc=$?
    if [ "$targets_rc" -eq 1 ]; then
        test_result_record FAIL "$policy_name scaling_min_freq/scaling_max_freq unreadable or not positive kHz"
        continue
    fi
    if [ "$targets_rc" -eq 2 ]; then
        test_result_record SKIP "$policy_name allows a single frequency (${freqs:-none}) within its scaling limits, there is no ramp"
        continue
    fi
    # The table is passed whole: the client takes each cycle's cap, the
    # highest frequency within scaling_max_freq at that moment.
    table=$(cat "$policy/scaling_available_frequencies" 2>/dev/null || printf '%s\n' "$freqs")
    cap=$(printf '%s\n' "$freqs" | sed -n '$p')
    cpuinfo_max=$(cat "$policy/cpuinfo_max_freq" 2>/dev/null)
    if [ "$cap" != "$cpuinfo_max" ]; then
        log_info "[$policy_name] ramp target starts at the cap $cap kHz, below cpuinfo_max_freq $cpuinfo_max kHz: $(cpufreq_policy_cap_evidence "$policy")"
    fi
    hw_source=""
    source_line=$(cpufreq_policy_cur_source "$policy")
    [ "${source_line%% *}" != cpuinfo_cur_freq ] || hw_source=cpuinfo_cur_freq
    rate=$(cat "$policy/$governor/rate_limit_us" 2>/dev/null || cat "$ROOT/cpufreq/$governor/rate_limit_us" 2>/dev/null || echo n/a)
    log_info "[$policy_name] governor=$governor rate_limit_us=$rate load_cpu=$load_cpu poll_cpu=$poll_cpu cap_khz=$cap source=scaling_cur_freq hw_check=${hw_source:-none} (${source_line#* })"

    remaining=$((deadline - $(get_monotonic_seconds)))
    if [ "$remaining" -le 5 ]; then
        test_result_record FAIL "$policy_name not measured: --max-runtime $MAX_RUNTIME s was used up by the previous policies"
        continue
    fi
    policy_floor_ms=$FLOOR_MS
    floor_khz=""
    if [ "$governor" != "$current" ] || [ "$FLOOR_MS" -gt 0 ]; then
        if [ "$(id -u)" -ne 0 ]; then
            test_result_record FAIL "$policy_name: selecting governor $governor or lowering scaling_max_freq needs root (uid $(id -u)), or run with --floor-ms 0"
            continue
        fi
        if ! cpufreq_policy_snapshot "$policy" "$pdir" >"$pdir/original_state"; then
            test_result_record FAIL "$policy_name governor or limits unreadable, they cannot be restored after the run"
            continue
        fi
        snap_max=$(kv_get "$(cat "$pdir/original_state")" max)
        # The snapshot's scaling_max_freq is the value the floor drop writes
        # back. It includes an active cooling device's cap, which would
        # become the user limit, so the floor drop is left out then.
        if [ "$FLOOR_MS" -gt 0 ] && cooling=$(cpufreq_policy_cooling_active "$policy"); then
            policy_floor_ms=0
            log_warn "[$policy_name] no floor drop: $cooling hold(s) a freq QoS cap on the policy, so scaling_max_freq $snap_max kHz may not be the user limit, and writing it back would keep the cap"
        fi
        if [ "$policy_floor_ms" -gt 0 ]; then
            floor_khz=$(printf '%s\n' "$table" | tr ' ' '\n' | awk '$1 ~ /^[0-9]+$/' | sort -n | sed -n 1p)
            # The client leaves scaling_max_freq at the floor or at the
            # snapshot value it writes back; the restore overwrites nothing else.
            # shellcheck disable=SC2034 # Read by cpufreq_restore_policy_logged.
            cpufreq_written_max="$floor_khz $snap_max"
        fi
        if [ "$governor" != "$current" ] || [ "$policy_floor_ms" -gt 0 ]; then
            # shellcheck disable=SC2034 # Read by cpufreq_restore_policy_logged.
            cpufreq_changed=1
        fi
    fi
    if [ "$governor" != "$current" ]; then
        if ! cpufreq_write "$policy/scaling_governor" "$governor"; then
            test_result_record FAIL "$policy_name: writing scaling_governor=$governor was rejected or not read back (reads '$(cat "$policy/scaling_governor" 2>/dev/null)')"
            cpufreq_restore_policy_logged || [ "$?" -eq 3 ] || test_result_record FAIL "$policy_name restore failed: $cpufreq_restore_note"
            continue
        fi
        log_info "[$policy_name] governor $current -> $governor for the run"
    fi
    client_rc=0
    # The launch line is printed from the same argument list that runs.
    set -- python3 "$CLIENT" --log "$pdir/client.log" ramp --policy "$policy" \
        --load-cpu "$load_cpu" --poll-cpu "$poll_cpu" --source scaling_cur_freq \
        ${hw_source:+--hw-source "$hw_source"} --table "$(printf '%s\n' "$table" | tr '\n' ' ')" \
        --iterations "$ITERATIONS" --idle-ms "$IDLE_MS" --load-ms "$LOAD_MS" \
        --up-timeout-ms "$UP_TIMEOUT_MS" --down-timeout-ms "$DOWN_TIMEOUT_MS" --poll-us "$POLL_US" \
        --heartbeat-ms "$HEARTBEAT_MS" --floor-ms "$policy_floor_ms" ${floor_khz:+--floor-restore-khz "$snap_max"} \
        --cooling "$(cpufreq_policy_cooling_devices "$policy" | tr '\n' ' ')" --budget-s "$remaining"
    log_info "[$policy_name] run (bounded to $((remaining + 30)) s, stderr to $pdir/client.err): $(shell_quote_command "$@")"
    # Records go to --log: a stdout redirection here would also capture the
    # signal trap's verdict lines, which run inside this call.
    run_with_bounded_timeout "$((remaining + 30))" "$@" 2>"$pdir/client.err" || client_rc=$?
    caps_after=$(cpufreq_policy_cap_evidence "$policy")
    restore_rc=0
    cpufreq_restore_policy_logged || restore_rc=$?
    [ "$restore_rc" -ne 1 ] || test_result_record FAIL "$policy_name could not be restored: $cpufreq_restore_note"
    log_file_with_label "$policy_name" "$pdir/client.log"
    if [ "$client_rc" -ne 0 ]; then
        log_file_with_label "$policy_name-stderr" "$pdir/client.err"
        test_result_record FAIL "$policy_name ramp client exited $client_rc: $(head -n 1 "$pdir/client.err" 2>/dev/null)"
        continue
    fi
    # Another writer's scaling_max_freq is left in place, and the cycles
    # around it are not the governor's alone.
    foreign=$(sed -n 's/^RAMP i=\([0-9]*\) foreign_max=\([^ ]*\) floor_khz=\([^ ]*\).*/cycle \1: scaling_max_freq read \2 kHz instead of the \3 kHz floor this run wrote/p' "$pdir/client.log" | head -n 1)
    if [ -n "$foreign" ] || [ "$restore_rc" -eq 3 ]; then
        test_result_record SKIP "$policy_name: another writer changed scaling_max_freq during the run and it was left as it reads (${foreign:+$foreign; }${cpufreq_restore_note:-restore found no other change}), so the ramp is not the governor's alone; caps after: $caps_after"
        continue
    fi

    # Columns: 1 i, 2 at_top, 3 scaling_max, 4 up_khz (the cycle's cap),
    # 5 idle_p50, 6 idle_p90, 7 up_reached, 8 up_ms, 9 up_max, 10 hold_min,
    # 11 busy_pct, 12 load_cpu, 13 task_pct, 14 hw_khz, 15 cap_end,
    # 16 down_reached, 17 down_ms, 18 down_khz, 19 down_last, 20 error,
    # 21 req_end (the request when hw_khz was read), 22 idle_busy_max and
    # 23 idle_busy_cpu (the busiest policy CPU over the idle sampling).
    kv_lines_tsv "$pdir/client.log" RAMP i at_top scaling_max up_khz idle_p50 idle_p90 up_reached up_ms up_max hold_min busy_pct load_cpu task_pct hw_khz cap_end down_reached down_ms down_khz down_last error req_end idle_busy_max idle_busy_cpu >"$pdir/cycles.tsv"
    error=$(awk -F '\t' '$20 != "-" { print "cycle " $1 ": " $20; exit }' "$pdir/cycles.tsv")
    if [ -n "$error" ]; then
        test_result_record FAIL "$policy_name: $error, see $pdir/client.log; caps after: $caps_after"
        continue
    fi
    # A cap that fell during the load (thermal) moves the target: such a
    # cycle that reached the new cap is reported apart, not judged.
    : >"$pdir/capped.tsv"
    : >"$pdir/judged.tsv"
    awk -F '\t' -v capped="$pdir/capped.tsv" -v judged="$pdir/judged.tsv" '{
        if ($2 == "0" && $7 == "0" && $15 ~ /^[0-9]+$/ && $15 + 0 < $4 + 0 && $9 + 1000 > $15 + 0)
            print > capped
        else
            print > judged
    }' "$pdir/cycles.tsv"
    capped=$(wc -l <"$pdir/capped.tsv" | tr -d ' ')
    cycles=$(awk -F '\t' '$2 == "0"' "$pdir/judged.tsv" | wc -l | tr -d ' ')
    at_top=$(awk -F '\t' '$2 == "1"' "$pdir/cycles.tsv" | wc -l | tr -d ' ')
    if grep -q 'truncated=1' "$pdir/client.log"; then
        test_result_record FAIL "$policy_name: --max-runtime $MAX_RUNTIME s ended the run early ($(grep '^RAMP-END' "$pdir/client.log"))"
        continue
    fi
    if [ "$capped" -gt 0 ]; then
        log_warn "[$policy_name] the cap fell during the load in $capped cycle(s), which reached the lowered cap; not judged. Caps after: $caps_after"
        awk -F '\t' '{ print "cycle " $1 ": cap " $4 " kHz at the start, " $15 " kHz at the end of the load, reached " $9 " kHz" }' "$pdir/capped.tsv" >"$pdir/capped.txt"
        log_file_with_label "$policy_name-capped" "$pdir/capped.txt"
    fi
    # Floor drop outcome per cycle, for the SKIP and at-top reports.
    floor_line=""
    if [ "$policy_floor_ms" -gt 0 ]; then
        floor_line=$(awk '/^RAMP i=/ { if (/floor_reached=/) n++; if (/floor_reached=1/) r++; if (/floor_skipped=/) s++ } END { printf "the floor drop reached the lowest frequency in %d of %d cycles, %d skipped for an active cooling device", r, n, s }' "$pdir/client.log")
        log_info "[$policy_name] $floor_line"
    elif [ "$FLOOR_MS" -gt 0 ]; then
        floor_line="no floor drop, a cpufreq cooling device was active"
    fi
    # What holds an at-top cycle at the cap: the busiest policy CPU (the
    # poll CPU left out) over the idle sampling of those cycles.
    top_cause=""
    if [ "$at_top" -gt 0 ]; then
        sampler_note=""
        case ",$members," in
            *",$poll_cpu,"*) sampler_note=" (sampler cpu$poll_cpu not measured)" ;;
        esac
        top_busy=$(awk -F '\t' '$2 == "1" && $22 ~ /^[0-9.]+$/ && (c == "" || $22 + 0 > m + 0) { m = $22; c = $23 } END { if (c != "") print m, c }' "$pdir/cycles.tsv")
        if [ -z "$top_busy" ]; then
            top_cause="background load or thermal limits on cpus [$related], no idle busy share was read"
        elif decimal_greater_than 80 "${top_busy% *}"; then
            # schedutil requests 1.25 * util / capacity of the top frequency
            # (sugov_effective_cpu_perf), ondemand jumps to it above
            # up_threshold (80): a steady load below about 80% selects
            # neither. An at-top cycle needs only 10% of its samples at the
            # cap, so a burst of load can still hold it.
            top_cause="the busiest policy CPU${sampler_note}, cpu${top_busy#* }, averaged ${top_busy% *}% busy over the idle sampling; a steady load below about 80% does not make $governor select the cap, so a burst of load (the at-top check needs only 10% of the samples at the cap), a boost (iowait, uclamp.min, a runnable RT task), a cap lowered to the idle level, or a kernel utilization accounting defect that reads idle CPUs as busy holds it, for example a root cfs_rq whose h_nr_runnable exceeds h_nr_queued in /sys/kernel/debug/sched/debug"
        else
            top_cause="background load: the busiest policy CPU${sampler_note}, cpu${top_busy#* }, was ${top_busy% *}% busy over the idle sampling"
        fi
    fi
    # An idle policy held at its cap by a root cfs_rq that counts more
    # runnable than queued tasks is a kernel accounting defect, not a
    # missing ramp: schedutil reads its runnable_avg as load.
    leak=""
    leak_rc=2
    if [ "$at_top" -gt 0 ]; then
        sched_debug_cpu_util "$members" >"$pdir/sched-debug.txt" 2>/dev/null || true
        log_file_with_label "$policy_name-sched-debug" "$pdir/sched-debug.txt" 32
        leak_rc=0
        leak_out=$(sched_cfs_runnable_leak "$members") || leak_rc=$?
        leak=$(printf '%s\n' "$leak_out" | grep '^cpu')
        [ -z "$leak_out" ] || log_info "[$policy_name] root cfs_rq runnable leak check of cpus [$members]: $(printf '%s\n' "$leak_out" | sed -n '$p')"
        case "$leak_rc" in
            0) printf '%s\n' "$leak" >"$pdir/runnable-leak.txt"
               log_file_with_label "$policy_name-RUNNABLE-LEAK" "$pdir/runnable-leak.txt" 32 ;;
            1) log_info "[$policy_name] every root cfs_rq of cpus [$members] has h_nr_runnable <= h_nr_queued" ;;
            3) log_info "[$policy_name] sched/debug reports no h_nr_runnable/h_nr_queued for cpus [$members], the root cfs_rq accounting was not checked" ;;
            *) log_info "[$policy_name] sched/debug is not readable (/sys/kernel/debug/sched/debug or /proc/sched_debug), the root cfs_rq h_nr_runnable accounting was not checked" ;;
        esac
    fi
    if [ "$cycles" -eq 0 ] && [ "$leak_rc" -eq 0 ]; then
        test_result_record FAIL "$policy_name: $at_top of $ITERATIONS cycles started at the cap while idle because the kernel leaks root cfs_rq h_nr_runnable ($(printf '%s\n' "$leak" | head -n 1)), so schedutil reads idle CPUs as busy and no ramp can be measured; kernel $(uname -r); upstream 029fd68a2633 \"sched/fair: Fix h_nr_runnable leak in dequeue_hierarchy()\" fixes this leak"
        continue
    fi
    if [ "$cycles" -eq 0 ]; then
        idle_line=$(awk -F '\t' '{ print "idle p50 " $5 " kHz, p90 " $6 " kHz, cap " $4 " kHz"; exit }' "$pdir/cycles.tsv")
        heartbeat_note=""
        [ "$HEARTBEAT_MS" -eq 0 ] || heartbeat_note=", although a ${HEARTBEAT_MS} ms heartbeat on cpu$load_cpu gave the governor scheduler events while idle"
        [ -z "$floor_line" ] || heartbeat_note="$heartbeat_note; $floor_line"
        test_result_record SKIP "$policy_name: no cycle to judge, $at_top started at the cap while idle ($idle_line${top_cause:+; $top_cause}) and $capped saw the cap fall during the load, so there is no ramp to measure${heartbeat_note}; caps after: $caps_after"
        continue
    fi
    [ "$at_top" -eq 0 ] || log_warn "[$policy_name] $at_top of $ITERATIONS cycles started at the cap while idle and were not measured ($top_cause${floor_line:+; $floor_line})"
    if [ "$leak_rc" -eq 0 ]; then
        test_result_record FAIL "$policy_name: the kernel leaks root cfs_rq h_nr_runnable ($(printf '%s\n' "$leak" | head -n 1)), which held $at_top of $ITERATIONS idle cycles at the cap; kernel $(uname -r); upstream 029fd68a2633 \"sched/fair: Fix h_nr_runnable leak in dequeue_hierarchy()\" fixes this leak"
    fi

    # Load evidence: the loop consumed the load CPU for the window (its own
    # utime+stime) and the CPU was busy for the window (/proc/stat). The
    # loop does not start unless its affinity reads back as that CPU alone.
    bad_load=$(awk -F '\t' -v m="$MIN_BUSY_PCT" '$2 == "0" && ($11 + 0 < m + 0 || $13 !~ /^[0-9.]+$/ || $13 + 0 < m + 0) { print "cycle " $1 ": cpu" $12 " busy " $11 "%, the loop used " $13 "% of it"; exit }' "$pdir/judged.tsv")
    if [ -n "$bad_load" ]; then
        test_result_record FAIL "$policy_name load evidence below --min-busy-pct $MIN_BUSY_PCT ($bad_load), the ramp cannot be attributed to the load"
        continue
    fi
    flat=$(awk -F '\t' '$2 == "0" && $7 == "0" && $9 + 0 <= $6 + 0 { print "cycle " $1 ": max " $9 " kHz under load, idle p90 " $6 " kHz"; exit }' "$pdir/judged.tsv")
    if [ -n "$flat" ]; then
        test_result_record FAIL "$policy_name frequency never rose under a ${MIN_BUSY_PCT}%+ busy pinned load on cpu$load_cpu with $governor ($flat); caps after: $caps_after"
        continue
    fi
    short=$(awk -F '\t' '$2 == "0" && $7 == "0" { print "cycle " $1 ": rose to " $9 " kHz, not the cap " $4 " kHz (cap " $15 " kHz at the end)"; exit }' "$pdir/judged.tsv")
    if [ -n "$short" ]; then
        test_result_record FAIL "$policy_name did not reach its cap within --up-timeout-ms $UP_TIMEOUT_MS under load ($short); caps after: $caps_after"
        continue
    fi
    stuck_cycle=$(awk -F '\t' '$2 == "0" && $16 == "0" { print $1; exit }' "$pdir/judged.tsv")
    if [ -n "$stuck_cycle" ]; then
        stuck=$(awk -F '\t' -v c="$stuck_cycle" '$1 == c { print "cycle " $1 ": still " $19 " kHz, idle level " $18 " kHz"; exit }' "$pdir/judged.tsv")
        # Down-window evidence of that cycle: idle entries of the load CPU
        # that asked to stop its tick (schedutil's single-CPU hold keys on
        # them), its busy share, the heartbeat's switches and the hardware
        # frequency.
        stuck_ev=$(awk -v c="$stuck_cycle" '$1 == "RAMP" && $2 == "i=" c {
            n = split($0, f, " "); e = ""
            for (i = 1; i <= n; i++)
                if (f[i] ~ /^(down_idle_calls_d|down_idle_sleeps_d|down_tick_stopped|down_busy|hb_switches|down_hw_khz)=/)
                    e = e (e == "" ? "" : " ") f[i]
            print e; exit }' "$pdir/client.log")
        sched_debug_cpu_util "$members" >"$pdir/sched-debug.txt" 2>/dev/null || true
        log_file_with_label "$policy_name-sched-debug" "$pdir/sched-debug.txt" 32
        leak_rc=0
        leak_out=$(sched_cfs_runnable_leak "$members") || leak_rc=$?
        leak=$(printf '%s\n' "$leak_out" | grep '^cpu')
        [ -z "$leak_out" ] || log_info "[$policy_name] root cfs_rq runnable leak check of cpus [$members]: $(printf '%s\n' "$leak_out" | sed -n '$p')"
        case "$leak_rc" in
            0) printf '%s\n' "$leak" >"$pdir/runnable-leak.txt"
               log_file_with_label "$policy_name-RUNNABLE-LEAK" "$pdir/runnable-leak.txt" 32
               stuck_ev="$stuck_ev; the kernel leaks root cfs_rq h_nr_runnable ($(printf '%s\n' "$leak" | head -n 1)), upstream 029fd68a2633 fixes it" ;;
            1) stuck_ev="$stuck_ev; every root cfs_rq of cpus [$members] has h_nr_runnable <= h_nr_queued" ;;
            3) stuck_ev="$stuck_ev; sched/debug reports no h_nr_runnable, not checked" ;;
            *) stuck_ev="$stuck_ev; sched/debug is not readable, h_nr_runnable not checked" ;;
        esac
        hold_note="a down_idle_calls_d of 0 means cpu$load_cpu never went idle with a tick stop requested"
        # schedutil uses its single-CPU update, with the busy-CPU hold,
        # when the policy has one online CPU (policy_is_shared()).
        # shellcheck disable=SC2086 # Count the online members.
        set -- $online_members
        if [ "$#" -gt 1 ]; then
            hold_note="$hold_note; schedutil keeps no busy-CPU hold on a policy with several online CPUs [${online_members% }]"
        else
            hold_note="$hold_note, so schedutil's single-CPU hold (sugov_hold_freq()) kept its request"
        fi
        test_result_record FAIL "$policy_name did not fall back to its idle level within --down-timeout-ms $DOWN_TIMEOUT_MS after the load stopped ($stuck; load cpu$load_cpu down window: ${stuck_ev# }; heartbeat ${HEARTBEAT_MS} ms, $tick_note; $hold_note)"
        continue
    fi
    awk -F '\t' '$2 == "0" && $14 ~ /^[0-9]+$/ && $21 ~ /^[0-9]+$/ && $14 + 1000 < $21 + 0 { print "cycle " $1 ": hardware " $14 " kHz while " $21 " kHz was requested" }' "$pdir/judged.tsv" >"$pdir/hw_below_request.txt"
    if [ -s "$pdir/hw_below_request.txt" ]; then
        log_warn "[$policy_name] the hardware ran below the requested frequency under load (LMh throttling), the request still reached the cap:"
        log_file_with_label "$policy_name-hw" "$pdir/hw_below_request.txt"
    fi
    awk -F '\t' '$2 == "0" && $10 ~ /^[0-9]+$/ && $10 + 1000 < $9 + 0 { print "cycle " $1 ": requested frequency fell to " $10 " kHz under sustained load after reaching " $9 " kHz" }' "$pdir/judged.tsv" >"$pdir/hold_drop.txt"
    if [ -s "$pdir/hold_drop.txt" ]; then
        log_warn "[$policy_name] the request dropped while the load continued (thermal cap or governor), report only:"
        log_file_with_label "$policy_name-hold" "$pdir/hold_drop.txt"
    fi

    up=$(tsv_column_summary "$pdir/judged.tsv" 8 2=0)
    down=$(tsv_column_summary "$pdir/judged.tsv" 17 2=0)
    busy_min=$(tsv_column_summary "$pdir/judged.tsv" 11 2=0)
    task_min=$(tsv_column_summary "$pdir/judged.tsv" 13 2=0)
    idle_p90=$(tsv_column_summary "$pdir/judged.tsv" 6 2=0)
    caps_seen=$(awk -F '\t' '$2 == "0" { print $4 }' "$pdir/judged.tsv" | sort -n -u | tr '\n' ',')
    caps_seen=${caps_seen%,}
    # Fields: 1-5 up, 6-10 down, 11-15 busy, 16-20 task, 21-25 idle p90,
    # each "count min median max p90".
    # shellcheck disable=SC2086 # Split the five summaries.
    set -- $up $down $busy_min $task_min $idle_p90
    idle_khz=$(printf '%.0f' "${23}")
    idle_range="$(printf '%.0f' "${22}")..$(printf '%.0f' "${24}")"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$policy_name" "$governor" "$caps_seen" "$idle_khz" "$1" "$at_top" "$capped" "$3" "$5" "$4" "$8" "${10}" "$9" "${12}" "${17}" >>"$SUMMARY"
    log_info "[KPI] $policy_name governor=$governor cap_khz=$caps_seen idle_p90_median_khz=$idle_khz cycles=$1 at_top=$at_top capped=$capped up_median_ms=$3 up_p90_ms=$5 up_max_ms=$4 down_median_ms=$8 down_p90_ms=${10} down_max_ms=$9 busy_min_pct=${12} task_min_pct=${17}"
    ceiling_bad=""
    if decimal_greater_than "$4" "$UP_CEILING_MS"; then
        ceiling_bad=" ramp-up max $4 ms > --up-ceiling-ms $UP_CEILING_MS;"
    fi
    if decimal_greater_than "$9" "$DOWN_CEILING_MS"; then
        ceiling_bad="$ceiling_bad ramp-down max $9 ms > --down-ceiling-ms $DOWN_CEILING_MS;"
    fi
    if [ -n "$ceiling_bad" ]; then
        test_result_record FAIL "$policy_name load ramp too slow with $governor:$ceiling_bad (load cpu$load_cpu, cap $caps_seen kHz, from an idle p90 of $idle_range kHz)"
    elif [ "$1" -lt "$MIN_JUDGED" ]; then
        test_result_record SKIP "$policy_name: only $1 of $ITERATIONS cycles could be judged, at least $MIN_JUDGED are needed for a KPI; $at_top started at the cap while idle${top_cause:+ ($top_cause)}${floor_line:+ ($floor_line)} and $capped saw the cap fall during the load. The judged cycles ramped from an idle p90 of $idle_range kHz to $caps_seen kHz in median $3 ms (max $4 ms) and returned in median $8 ms (max $9 ms); caps after: $caps_after"
    else
        test_result_record PASS "$policy_name ($governor) ramped from an idle p90 of $idle_range kHz (median $idle_khz kHz) to its cap $caps_seen kHz in median $3 ms (max $4 ms) under a load that kept cpu$load_cpu at least ${12}% busy and used at least ${17}% of it, and returned to idle in median $8 ms (max $9 ms), $1 of $ITERATIONS cycles judged ($at_top at the cap while idle, $capped capped)"
    fi
done
[ -z "$DTSUMMARY_AREA" ] || dt_summary_end_area

log_info "Load ramp KPIs (ms; median, p90 nearest rank, over the judged cycles):"
awk -F '\t' '{ printf "  %-9s %-11s %-9s %-10s %-6s %-6s %-6s %-12s %-9s %-9s %-14s %-11s %-11s %-12s %s\n", $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15 }' "$SUMMARY"

klog_rc=0
klog=$(cpufreq_kernel_log_errors "$mark" "$OUT_DIR") || klog_rc=$?
cpufreq_kernel_log_scan_report "$mark" "$OUT_DIR" "$klog_rc"
case "$klog_rc" in
    0) ;;
    1) test_result_record FAIL "The kernel logged cpufreq errors during the run: $klog" ;;
    *) log_warn "Kernel log unreadable, the cpufreq kernel error check was not done" ;;
esac
test_result_finish_units "$OUT_DIR" policy
