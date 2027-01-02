#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Check that the dynamic CPUFreq governor (schedutil by default) follows the
# load, from each policy's frequency residency (stats/time_in_state, else
# sampled scaling_cur_freq) over four windows run on every policy at once:
#   idle        nothing loaded: less than --high-max-pct of the window at or
#               above --band-pct of the effective maximum
#   light       one CPU per policy busy 10 to 20 ms then 180 ms asleep: the
#               same limit
#   full        every online CPU busy: at least --full-min-pct of the window
#               in that top band
#   control     the performance governor: the same measurement must see the
#               top band for at least --high-max-pct, or the residency
#               evidence is blind and the other verdicts mean nothing
# Governors are restored on exit.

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
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_performance.sh"

TESTNAME="CPUFreq_Governor_Load_Residency_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

GOVERNOR=schedutil
POLICIES=""
IDLE_S=120
LIGHT_S=120
FULL_S=30
CONTROL_S=10
SETTLE_S=10
BAND_PCT=90
HIGH_MAX_PCT=50
FULL_MIN_PCT=50

usage() {
    cat <<EOF
Usage: $0 [--governor G] [--policies "policy0 policy4"] [--idle-seconds S]
          [--light-seconds S] [--full-seconds S] [--control-seconds S]
          [--settle-seconds S] [--band-pct N] [--high-max-pct N]
          [--full-min-pct N] [--help]

  --governor G         Dynamic governor to judge (default $GOVERNOR)
  --policies LIST      Space separated policy names (default: every policy)
  --idle-seconds S     Idle window, 10 to 3600 (default $IDLE_S)
  --light-seconds S    Light-load window, 0 skips it, up to 3600 (default $LIGHT_S)
  --full-seconds S     Full-load window, 0 skips it, up to 3600 (default $FULL_S)
  --control-seconds S  Performance-governor control window, 0 skips it, up
                       to 600 (default $CONTROL_S)
  --settle-seconds S   Wait after the governor switch and between windows,
                       0 to 300 (default $SETTLE_S)
  --band-pct N         Top band: OPPs at or above N% of the effective maximum,
                       50 to 100 (default $BAND_PCT)
  --high-max-pct N     Idle and light windows fail at N% or more of the time
                       in the top band, 1 to 100 (default $HIGH_MAX_PCT)
  --full-min-pct N     The full window fails below N% in the top band, 1 to
                       100 (default $FULL_MIN_PCT)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --governor|--policies|--idle-seconds|--light-seconds|--full-seconds|--control-seconds|--settle-seconds|--band-pct|--high-max-pct|--full-min-pct)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --governor) GOVERNOR=$2 ;;
                --policies) POLICIES=$2 ;;
                --idle-seconds) IDLE_S=$2 ;;
                --light-seconds) LIGHT_S=$2 ;;
                --full-seconds) FULL_S=$2 ;;
                --control-seconds) CONTROL_S=$2 ;;
                --settle-seconds) SETTLE_S=$2 ;;
                --band-pct) BAND_PCT=$2 ;;
                --high-max-pct) HIGH_MAX_PCT=$2 ;;
                --full-min-pct) FULL_MIN_PCT=$2 ;;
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
case "$GOVERNOR" in
    ''|*[!a-z0-9_]*) test_result_finish FAIL "--governor must be a governor name, got '$GOVERNOR'" ;;
    performance|powersave|userspace) test_result_finish FAIL "--governor $GOVERNOR is static, name a governor that follows the load" ;;
esac
is_decimal_in_range "$IDLE_S" 10 3600 || test_result_finish FAIL "--idle-seconds must be 10 to 3600, got '$IDLE_S'"
is_decimal_in_range "$LIGHT_S" 0 3600 || test_result_finish FAIL "--light-seconds must be 0 to 3600, got '$LIGHT_S'"
is_decimal_in_range "$FULL_S" 0 3600 || test_result_finish FAIL "--full-seconds must be 0 to 3600, got '$FULL_S'"
is_decimal_in_range "$CONTROL_S" 0 600 || test_result_finish FAIL "--control-seconds must be 0 to 600, got '$CONTROL_S'"
is_decimal_in_range "$SETTLE_S" 0 300 || test_result_finish FAIL "--settle-seconds must be 0 to 300, got '$SETTLE_S'"
is_decimal_in_range "$BAND_PCT" 50 100 || test_result_finish FAIL "--band-pct must be 50 to 100, got '$BAND_PCT'"
is_decimal_in_range "$HIGH_MAX_PCT" 1 100 || test_result_finish FAIL "--high-max-pct must be 1 to 100, got '$HIGH_MAX_PCT'"
is_decimal_in_range "$FULL_MIN_PCT" 1 100 || test_result_finish FAIL "--full-min-pct must be 1 to 100, got '$FULL_MIN_PCT'"

# Before the first console line: the windows are timed by the kernel's
# residency counters and get_monotonic_seconds, the wall clock only keeps the
# log timestamps comparable with the lab's.
ensure_reasonable_clock || log_warn "The system clock could not be set to a plausible date"
wait_for_time_sync 20 ||
    log_warn "System clock not synchronized, console timestamps follow this board's clock: $(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null)"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr cat wc sleep kill; then
    test_result_finish SKIP "Image-provided utilities are unavailable (awk grep sed sort tr cat wc sleep kill)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
[ "$(id -u)" -eq 0 ] || test_result_finish FAIL "Switching CPUFreq governors needs root"

sel_rc=0
SELECTED=$(cpufreq_select_policies "$POLICIES") || sel_rc=$?
case "$sel_rc" in
    0) ;;
    4) test_result_finish SKIP "$SELECTED" ;;
    *) test_result_finish FAIL "$SELECTED" ;;
esac
ROOT=$(cpufreq_cpu_root)

# Sub-second sleeps for the light load: BusyBox may lack fractions.
NAP=""
if sleep 0.01 2>/dev/null; then
    NAP="sleep 0.18"
elif command -v usleep >/dev/null 2>&1; then
    NAP="usleep 180000"
fi
HAVE_TASKSET=0
command -v taskset >/dev/null 2>&1 && HAVE_TASKSET=1

# Policies to judge: an online CPU, and GOVERNOR available or a dynamic
# governor already selected.
JUDGED=""
NO_CPU=""
SAVED="$OUT_DIR/saved-governors.txt"
: >"$SAVED"
for pol in $SELECTED; do
    p="$ROOT/cpufreq/$pol"
    aff=$(read_first_line "$p/affected_cpus")
    if [ -z "$aff" ]; then
        log_info "$pol: no online CPU (related $(read_first_line "$p/related_cpus")), not judged"
        NO_CPU="$NO_CPU $pol(related $(read_first_line "$p/related_cpus"))"
        continue
    fi
    gov=$(read_first_line "$p/scaling_governor")
    avail=$(read_first_line "$p/scaling_available_governors")
    stats=sampled
    [ -r "$p/stats/time_in_state" ] && stats=time_in_state
    log_info "$pol: cpus $aff, driver $(read_first_line "$p/scaling_driver"), governor $gov (available: $avail), cpuinfo $(read_first_line "$p/cpuinfo_min_freq")..$(read_first_line "$p/cpuinfo_max_freq") kHz, scaling max $(read_first_line "$p/scaling_max_freq") kHz, residency from $stats"
    case " $avail " in
        *" $GOVERNOR "*) ;;
        *)
            case "$gov" in
                performance|powersave|userspace)
                    test_result_record SKIP "$pol: $GOVERNOR is not built (available: $avail) and $gov is static, no governor that follows the load to judge"
                    continue
                    ;;
            esac
            log_warn "$pol: $GOVERNOR is not available, judging its current governor $gov"
            ;;
    esac
    speed=""
    [ "$gov" != userspace ] || speed=$(read_first_line "$p/scaling_setspeed")
    printf '%s %s %s\n' "$pol" "$gov" "$speed" >>"$SAVED"
    JUDGED="$JUDGED $pol"
done
JUDGED=${JUDGED# }
if [ -z "$JUDGED" ]; then
    [ -z "$NO_CPU" ] || test_result_record SKIP "No online CPU in the selected policies:$NO_CPU"
    test_result_finish
fi

LOAD_PIDS=""
# stop_load
# Stop and reap every load task.
stop_load() {
    for sl_pid in $LOAD_PIDS; do
        kill "$sl_pid" 2>/dev/null || true
    done
    for sl_pid in $LOAD_PIDS; do
        wait "$sl_pid" 2>/dev/null || true
    done
    LOAD_PIDS=""
}

# restore_governors
# Put back every saved governor (and a userspace request). Returns 1 when
# one could not be restored.
restore_governors() {
    rg_rc=0
    RESTORE_BAD=""
    while read -r rg_pol rg_gov rg_speed; do
        [ -n "$rg_pol" ] || continue
        rg_p="$ROOT/cpufreq/$rg_pol"
        if [ "$(read_first_line "$rg_p/scaling_governor")" != "$rg_gov" ]; then
            log_info "Command: echo $rg_gov > $rg_p/scaling_governor"
            printf '%s\n' "$rg_gov" >"$rg_p/scaling_governor" 2>/dev/null || true
            log_info "$rg_pol: scaling_governor reads $(read_first_line "$rg_p/scaling_governor")"
        fi
        if [ "$rg_gov" = userspace ] && [ -n "$rg_speed" ]; then
            log_info "Command: echo $rg_speed > $rg_p/scaling_setspeed"
            printf '%s\n' "$rg_speed" >"$rg_p/scaling_setspeed" 2>/dev/null || true
            log_info "$rg_pol: scaling_setspeed reads $(read_first_line "$rg_p/scaling_setspeed")"
        fi
        if [ "$(read_first_line "$rg_p/scaling_governor")" != "$rg_gov" ]; then
            log_fail "$rg_pol: governor could not be restored to $rg_gov"
            RESTORE_BAD="$RESTORE_BAD $rg_pol(wanted $rg_gov, reads $(read_first_line "$rg_p/scaling_governor"))"
            rg_rc=1
        fi
    done <"$SAVED"
    return "$rg_rc"
}

# cleanup
# Stop the load and restore the governors.
cleanup() {
    stop_load
    if ! restore_governors; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "CPUFreq residency run interrupted by a signal"' HUP INT TERM

# set_governor <policy> <governor>
# Select <governor> on <policy>. Returns 1 when the write is rejected or
# does not read back.
set_governor() {
    sg_p="$ROOT/cpufreq/$1"
    [ "$(read_first_line "$sg_p/scaling_governor")" = "$2" ] && return 0
    log_info "Command: echo $2 > $sg_p/scaling_governor"
    sg_rc=0
    printf '%s\n' "$2" >"$sg_p/scaling_governor" 2>"$OUT_DIR/governor-write.err" || sg_rc=1
    sg_now=$(read_first_line "$sg_p/scaling_governor")
    log_info "$1: scaling_governor reads $sg_now"
    [ "$sg_rc" -eq 0 ] && [ "$sg_now" = "$2" ]
}

MARK=$(kernel_log_mark 2>/dev/null || printf '0\n')

for pol in $JUDGED; do
    case " $(read_first_line "$ROOT/cpufreq/$pol/scaling_available_governors") " in
        *" $GOVERNOR "*)
            set_governor "$pol" "$GOVERNOR" ||
                test_result_finish FAIL "$pol: selecting $GOVERNOR was rejected: $(head -n 1 "$OUT_DIR/governor-write.err" 2>/dev/null)"
            ;;
    esac
done
log_info "Governors: $(for pol in $JUDGED; do printf '%s=%s ' "$pol" "$(read_first_line "$ROOT/cpufreq/$pol/scaling_governor")"; done)"

# effective_max <policy>
# Print the lower of cpuinfo_max_freq and scaling_max_freq, in kHz: a
# frequency QoS (thermal cooling, a firmware limit) holds scaling_max_freq
# lower, and a policy stuck at that cap is stuck all the same.
effective_max() {
    em_top=$(read_first_line "$ROOT/cpufreq/$1/cpuinfo_max_freq")
    em_max=$(read_first_line "$ROOT/cpufreq/$1/scaling_max_freq")
    if is_unsigned_number "$em_max" && [ "$em_max" -lt "$em_top" ]; then
        printf '%s\n' "$em_max"
    else
        printf '%s\n' "$em_top"
    fi
}

# The light-load loop run by "sh -c": $1 is the nap command, $2 the
# /proc/uptime second at which it stops, so it ends even when the caller is
# killed before its cleanup can stop it.
# shellcheck disable=SC2016 # The loop variables belong to the child shell.
LIGHT_LOOP='while read -r u _ </proc/uptime && [ "${u%.*}" -lt "$2" ]; do e=$((${u%.*}${u#*.} + 2)); while read -r u _ </proc/uptime && [ "${u%.*}${u#*.}" -lt "$e" ]; do :; done; $1; done'

# start_light_load <seconds>
# One duty-cycled loop on the first CPU of every judged policy for <seconds>
# plus a margin: spin until /proc/uptime advances two ticks (10 to 20 ms),
# then sleep 180 ms.
start_light_load() {
    read -r sll_up _ </proc/uptime || return 1
    sll_end=$((${sll_up%.*} + $1 + 30))
    for sll_pol in $JUDGED; do
        sll_cpu=$(read_first_line "$ROOT/cpufreq/$sll_pol/affected_cpus")
        sll_cpu=${sll_cpu%% *}
        log_info "Command: taskset -c $sll_cpu sh -c '$LIGHT_LOOP' sh '$NAP' $sll_end"
        taskset -c "$sll_cpu" sh -c "$LIGHT_LOOP" sh "$NAP" "$sll_end" >/dev/null 2>&1 &
        LOAD_PIDS="$LOAD_PIDS $!"
        printf '%s cpu%s %s\n' "$sll_pol" "$sll_cpu" "$!" >>"$OUT_DIR/load-light.txt"
    done
}

# start_full_load <seconds>
# One busy loop per online CPU for <seconds> plus a margin, pinned to it
# (pinned_busy_loop_start prints the command), or unpinned without taskset,
# spread by the scheduler.
start_full_load() {
    for sfl_cpu in $(cpufreq_online_cpus); do
        if [ "$HAVE_TASKSET" -eq 1 ]; then
            pinned_busy_loop_start "$sfl_cpu" "$(($1 + 30))" || return 1
            sfl_pid=$PINNED_BUSY_LOOP_PID
            sfl_on="cpu$sfl_cpu"
        else
            read -r sfl_up _ </proc/uptime || return 1
            sfl_end=$((${sfl_up%.*} + $1 + 30))
            log_info "Command: sh -c '$BUSY_LOOP_UNTIL_UPTIME' sh $sfl_end"
            sh -c "$BUSY_LOOP_UNTIL_UPTIME" sh "$sfl_end" >/dev/null 2>&1 &
            sfl_pid=$!
            sfl_on=unpinned
        fi
        LOAD_PIDS="$LOAD_PIDS $sfl_pid"
        printf 'loop%s %s %s\n' "$sfl_cpu" "$sfl_on" "$sfl_pid" >>"$OUT_DIR/load-full.txt"
    done
}

# load_cpu_ticks <table>
# Print "<label> <cpu> <pid> <utime+stime>" for every task of <table>.
load_cpu_ticks() {
    while read -r lct_l lct_c lct_p; do
        printf '%s %s %s %s\n' "$lct_l" "$lct_c" "$lct_p" "$(awk '{ print $14 + $15 }' "/proc/$lct_p/stat" 2>/dev/null)"
    done <"$1"
}

# sampler <policy> <file> <seconds>
# Without cpufreq stats: scaling_cur_freq every 0.5 s (1 s without
# fractional sleep) as "kHz 1" lines.
sampler() {
    sp_p="$ROOT/cpufreq/$1"
    sp_end=$(($(get_monotonic_seconds) + $3))
    : >"$2"
    while [ "$(get_monotonic_seconds)" -lt "$sp_end" ]; do
        printf '%s 1\n' "$(read_first_line "$sp_p/scaling_cur_freq")" >>"$2"
        sleep 0.5 2>/dev/null || sleep 1
    done
}

# window_rq <policy> <label>
# Print the run-queue state schedutil reads (root cfs_rq of sched/debug) for
# the CPUs of <policy>, and set W_LEAK to the CPUs that show a runnable
# accounting leak (empty when none, or when sched/debug is not readable).
window_rq() {
    W_LEAK=""
    wr_cpus=$(read_first_line "$ROOT/cpufreq/$1/affected_cpus" | tr ' ' ',')
    if sched_debug_cpu_util "$wr_cpus" >"$OUT_DIR/$1-$2.rq" 2>/dev/null && [ -s "$OUT_DIR/$1-$2.rq" ]; then
        log_file_with_label "$1-$2-runqueue" "$OUT_DIR/$1-$2.rq" 20
        W_LEAK=$(sched_debug_runnable_leak "$OUT_DIR/$1-$2.rq")
        [ -z "$W_LEAK" ] || log_info "$1 $2: root cfs h_nr_runnable > h_nr_queued with nr_running 0 on $W_LEAK"
    else
        log_info "$1 $2: sched/debug is not readable (debugfs or CONFIG_SCHED_DEBUG), run-queue state not recorded"
    fi
}

# window_busy <policy> <window>
# Print the busy share of every CPU of <policy> over <window> (the
# cpu_busy_percent lines of the window's /proc/stat snapshots) and set
# W_BUSY to "cpuN X% ..." and W_BUSY_TOP to "its busiest CPU cpuN at X%
# busy", or both to a "not measured" note when the snapshots could not be
# taken. W_BUSY_MAX is the busiest share as an integer percent, -1 when not
# measured.
window_busy() {
    W_BUSY="not measured (no per-CPU /proc/stat counters)"
    W_BUSY_TOP="the CPU load not measured (no per-CPU /proc/stat counters)"
    W_BUSY_MAX=-1
    [ -s "$OUT_DIR/$2.stat.busy" ] || return 0
    wb_cpus=$(read_first_line "$ROOT/cpufreq/$1/affected_cpus")
    awk -v cpus=" $wb_cpus " '
        { c = substr($1, 4); if (index(cpus, " " c " ")) printf "%s %s\n", $1, ($2 < 0 ? "offline" : $2 "%") }
    ' "$OUT_DIR/$2.stat.busy" >"$OUT_DIR/$1-$2.busy"
    [ -s "$OUT_DIR/$1-$2.busy" ] || return 0
    log_file_with_label "$1-$2-busy" "$OUT_DIR/$1-$2.busy" 40
    W_BUSY=$(awk '{ printf "%s%s %s", (NR > 1 ? " " : ""), $1, $2 }' "$OUT_DIR/$1-$2.busy")
    W_BUSY_TOP=$(awk '$2 != "offline" { v = $2 + 0; if (!seen || v > m) { m = v; top = $1 " at " $2; seen = 1 } }
        END { if (seen) print "its busiest CPU " top " busy"; else print "no CPU of the policy online over the whole window" }' "$OUT_DIR/$1-$2.busy")
    W_BUSY_MAX=$(awk '$2 != "offline" { v = int($2 + 0); if (v > m) m = v; seen = 1 } END { print (seen ? m + 0 : -1) }' "$OUT_DIR/$1-$2.busy")
}

VERDICTS="$OUT_DIR/residency.tsv"
printf 'window\tpolicy\tgovernor\tband_khz\teff_max_khz\tvisited\tmean_mhz\ttop_pct\tlimit\tverdict\n' >"$VERDICTS"

# window <name> <seconds> <rule> <limit-pct>
# Snapshot the residency of every judged policy, wait <seconds>, snapshot
# again and judge each one: rule "below" fails at <limit-pct>% or more in
# the top band, rule "atleast" fails below it. Records one verdict per
# policy.
window() {
    w_name=$1
    w_s=$2
    w_rule=$3
    w_lim=$4
    w_samplers=""
    for w_pol in $JUDGED; do
        w_p="$ROOT/cpufreq/$w_pol"
        printf '%s\n' "$(effective_max "$w_pol")" >"$OUT_DIR/$w_pol-$w_name.max0"
        if [ -r "$w_p/stats/time_in_state" ]; then
            log_info "Command: cat $w_p/stats/time_in_state > $OUT_DIR/$w_pol-$w_name.before"
            cat "$w_p/stats/time_in_state" >"$OUT_DIR/$w_pol-$w_name.before" 2>/dev/null
        else
            log_info "$w_pol: no stats/time_in_state, sampling $w_p/scaling_cur_freq into $OUT_DIR/$w_pol-$w_name.after"
            : >"$OUT_DIR/$w_pol-$w_name.before"
            sampler "$w_pol" "$OUT_DIR/$w_pol-$w_name.after" "$w_s" &
            w_samplers="$w_samplers $!"
        fi
        window_rq "$w_pol" "$w_name-start"
    done
    # The CPU load over the window, so an idle or light verdict names the
    # load it was judged against, whatever its source.
    w_stat="$OUT_DIR/$w_name.stat"
    rm -f "$w_stat.busy"
    log_info "Command: grep '^cpu[0-9]' /proc/stat > $w_stat.before"
    cpu_stat_snapshot "$w_stat.before" ||
        log_warn "$w_name window: /proc/stat has no per-CPU counters, the CPU load of the window is not measured"
    log_info "Window $w_name: $w_s s"
    sleep "$w_s"
    if [ -s "$w_stat.before" ]; then
        log_info "Command: grep '^cpu[0-9]' /proc/stat > $w_stat.after"
        if cpu_stat_snapshot "$w_stat.after"; then
            cpu_busy_percent "$w_stat.before" "$w_stat.after" >"$w_stat.busy" 2>/dev/null || rm -f "$w_stat.busy"
        fi
    fi
    for w_pid in $w_samplers; do
        wait "$w_pid" 2>/dev/null || true
    done
    for w_pol in $JUDGED; do
        w_p="$ROOT/cpufreq/$w_pol"
        if [ -r "$w_p/stats/time_in_state" ]; then
            log_info "Command: cat $w_p/stats/time_in_state > $OUT_DIR/$w_pol-$w_name.after"
            cat "$w_p/stats/time_in_state" >"$OUT_DIR/$w_pol-$w_name.after" 2>/dev/null
        fi
        window_rq "$w_pol" "$w_name-end"
        window_busy "$w_pol" "$w_name"
        w_max0=$(cat "$OUT_DIR/$w_pol-$w_name.max0")
        w_max1=$(effective_max "$w_pol")
        w_top=$w_max0
        [ "$w_max1" -ge "$w_top" ] || w_top=$w_max1
        w_band=$((w_top * BAND_PCT / 100))
        w_gov=$(read_first_line "$w_p/scaling_governor")
        w_min=$(read_first_line "$w_p/cpuinfo_min_freq")
        [ "$w_max0" = "$w_max1" ] || log_warn "$w_pol: the effective maximum moved from $w_max0 to $w_max1 kHz during the $w_name window, judged against $w_top"
        if [ "$w_top" -lt "$(read_first_line "$w_p/cpuinfo_max_freq")" ]; then
            log_info "$w_pol: scaling_max_freq holds $w_top kHz below cpuinfo_max_freq ($(cpufreq_policy_cooling_active "$w_p" 2>/dev/null || printf 'no active cpufreq cooling device'))"
        fi
        awk 'FNR == 1 { file++ } file == 1 { b[$1] += $2; next } { a[$1] += $2 }
            END { for (f in a) if (a[f] - b[f] > 0) print f, a[f] - b[f] }' \
            "$OUT_DIR/$w_pol-$w_name.before" "$OUT_DIR/$w_pol-$w_name.after" 2>/dev/null |
            sort -n >"$OUT_DIR/$w_pol-$w_name.delta"
        # An empty "before" file is skipped by awk's FNR, so a sampled
        # window has only the "after" file: count it as the window.
        if [ ! -s "$OUT_DIR/$w_pol-$w_name.before" ]; then
            awk '{ a[$1] += $2 } END { for (f in a) print f, a[f] }' "$OUT_DIR/$w_pol-$w_name.after" | sort -n >"$OUT_DIR/$w_pol-$w_name.delta"
        fi
        # shellcheck disable=SC2046 # Four numbers, one per word.
        set -- $(awk -v band="$w_band" '
            $1 ~ /^[0-9]+$/ { t += $2; n++; w += $1 / 1000 * $2; if ($1 >= band) h += $2 }
            END { if (t > 0) printf "%d %d %d %d\n", t, n, w / t, h * 100 / t; else print "0 0 0 0" }' \
            "$OUT_DIR/$w_pol-$w_name.delta")
        w_total=$1
        w_visited=$2
        w_mean=$3
        w_pct=$4
        log_file_with_label "$w_pol-$w_name-residency(kHz ticks)" "$OUT_DIR/$w_pol-$w_name.delta" 40
        if [ "$w_total" -eq 0 ]; then
            printf '%s\t%s\t%s\t%s\t%s\t0\t0\t-\t%s\tFAIL\n' "$w_name" "$w_pol" "$w_gov" "$w_band" "$w_top" "$w_lim" >>"$VERDICTS"
            test_result_record FAIL "$w_pol $w_name: no residency was recorded over $w_s s (time_in_state did not advance, or no sample read a frequency)"
            continue
        fi
        if [ "$w_band" -le "$w_min" ]; then
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\tnot-judged\n' "$w_name" "$w_pol" "$w_gov" "$w_band" "$w_top" "$w_visited" "$w_mean" "$w_pct" "$w_lim" >>"$VERDICTS"
            test_result_record SKIP "$w_pol $w_name: the top band ($w_band kHz, $BAND_PCT% of $w_top kHz) starts at or below cpuinfo_min_freq $w_min kHz, every OPP of this policy is in it"
            continue
        fi
        w_detail="$w_visited OPPs visited, mean $w_mean MHz, $w_pct% of the window at or above $w_band kHz ($BAND_PCT% of the effective maximum $w_top kHz) under $w_gov, CPUs busy over the window: $W_BUSY"
        w_ok=1
        case "$w_rule" in
            below) [ "$w_pct" -lt "$w_lim" ] || w_ok=0 ;;
            atleast) [ "$w_pct" -ge "$w_lim" ] || w_ok=0 ;;
        esac
        if [ "$w_ok" -eq 1 ]; then
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\tPASS\n' "$w_name" "$w_pol" "$w_gov" "$w_band" "$w_top" "$w_visited" "$w_mean" "$w_pct" "$w_lim" >>"$VERDICTS"
            test_result_record PASS "$w_pol $w_name: $w_detail, $([ "$w_rule" = below ] && printf 'below' || printf 'at least') the $w_lim% limit"
        else
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\tFAIL\n' "$w_name" "$w_pol" "$w_gov" "$w_band" "$w_top" "$w_visited" "$w_mean" "$w_pct" "$w_lim" >>"$VERDICTS"
            case "$w_name" in
                control) w_why="the residency evidence does not show a policy held at its top by the performance governor (limit at least $w_lim%), so the other windows cannot be trusted" ;;
                full) w_why="the governor does not raise the frequency with every CPU busy (limit at least $w_lim%)" ;;
                *)
                    # schedutil requests util * 1.25 of the maximum
                    # (map_util_perf), so a CPU busy at 4/5 of the band or
                    # more is expected in the top band: then the window was
                    # not idle or light, it stays a FAIL but says so.
                    if [ "$W_BUSY_MAX" -ge $((BAND_PCT * 4 / 5)) ]; then
                        w_why="the $w_name window was not $w_name: $W_BUSY_TOP from outside the test, a share the top band follows under the schedutil 1.25 headroom (limit below $w_lim% of the window in the top band)"
                    else
                        w_why="the governor holds the top band with $W_BUSY_TOP (limit below $w_lim% of the window in the top band)"
                    fi
                    # The leak is the kernel's, the FAIL stays: name it so the
                    # console shows why schedutil saw the CPUs as busy.
                    [ -z "$W_LEAK" ] || w_why="$w_why; runnable accounting leak in the kernel scheduler at the window end: $W_LEAK"
                    ;;
            esac
            test_result_record FAIL "$w_pol $w_name: $w_detail, $w_why"
        fi
    done
}

# load_evidence <table> <seconds> <min-pct> <label>
# Every load task of <table> is alive and got at least <min-pct>% of one
# CPU over the window, else FAIL: a load that did not run proves nothing.
load_evidence() {
    le_hz=$(getconf CLK_TCK 2>/dev/null || printf '100\n')
    is_unsigned_number "$le_hz" && [ "$le_hz" -gt 0 ] || le_hz=100
    le_bad=""
    while read -r le_l le_c le_p le_t0; do
        le_t1=$(awk '{ print $14 + $15 }' "/proc/$le_p/stat" 2>/dev/null)
        if ! kill -0 "$le_p" 2>/dev/null || ! is_unsigned_number "$le_t1" || ! is_unsigned_number "$le_t0"; then
            le_bad="$le_bad $le_l(task $le_p exited)"
        else
            log_info "[$4-load-share] $le_l $le_c task $le_p ran $((le_t1 - le_t0)) of $(($2 * le_hz)) ticks ($(((le_t1 - le_t0) * 100 / ($2 * le_hz)))% of a CPU)"
            if [ $(((le_t1 - le_t0) * 100)) -lt $(($2 * le_hz * $3)) ]; then
                le_bad="$le_bad $le_l($le_c ran $((le_t1 - le_t0)) of $(($2 * le_hz)) ticks)"
            fi
        fi
    done <"$1"
    if [ -n "$le_bad" ]; then
        test_result_record FAIL "The $4 load did not run as required (at least $3% of a CPU each):$le_bad"
        return 1
    fi
    log_info "The $4 load ran on its CPUs (each at least $3% of a CPU over $2 s)"
    return 0
}

# The load windows that ran; without one, no load-following check ran.
LOAD_RAN=""
LOAD_MISSING=""
[ "$SETTLE_S" -eq 0 ] || sleep "$SETTLE_S"
window idle "$IDLE_S" below "$HIGH_MAX_PCT"

if [ "$LIGHT_S" -gt 0 ]; then
    if [ "$HAVE_TASKSET" -eq 0 ] || [ -z "$NAP" ]; then
        test_result_record SKIP "Light window: the image has no taskset or no sub-second sleep/usleep to pin and duty-cycle the load"
        LOAD_MISSING="$LOAD_MISSING light(needs taskset and a sub-second sleep or usleep)"
    else
        : >"$OUT_DIR/load-light.txt"
        if ! start_light_load "$LIGHT_S"; then
            test_result_record FAIL "Light window: /proc/uptime could not be read to set the end of the light load"
        else
            LOAD_RAN="$LOAD_RAN light"
            sleep 1
            load_cpu_ticks "$OUT_DIR/load-light.txt" >"$OUT_DIR/load-light-t0.txt"
            log_file_with_label light-load "$OUT_DIR/load-light.txt"
            window light "$LIGHT_S" below "$HIGH_MAX_PCT"
            # A 10-20 ms burst every ~190 ms is 5-10% of a CPU; 2% proves it ran.
            load_evidence "$OUT_DIR/load-light-t0.txt" "$LIGHT_S" 2 light || true
        fi
        stop_load
        [ "$SETTLE_S" -eq 0 ] || sleep "$SETTLE_S"
    fi
fi

if [ "$FULL_S" -gt 0 ]; then
    [ "$HAVE_TASKSET" -eq 1 ] ||
        log_warn "Full window: the image has no taskset, one unpinned busy loop per online CPU is spread by the scheduler"
    : >"$OUT_DIR/load-full.txt"
    if ! start_full_load "$FULL_S"; then
        test_result_record FAIL "Full window: a busy loop could not be started (see the Command lines above)"
        stop_load
    else
        LOAD_RAN="$LOAD_RAN full"
        sleep 1
        load_cpu_ticks "$OUT_DIR/load-full.txt" >"$OUT_DIR/load-full-t0.txt"
        window full "$FULL_S" atleast "$FULL_MIN_PCT"
        load_evidence "$OUT_DIR/load-full-t0.txt" "$FULL_S" 50 full || true
        stop_load
        [ "$SETTLE_S" -eq 0 ] || sleep "$SETTLE_S"
    fi
fi

if [ "$CONTROL_S" -gt 0 ]; then
    ctl=""
    for pol in $JUDGED; do
        case " $(read_first_line "$ROOT/cpufreq/$pol/scaling_available_governors") " in
            *" performance "*)
                if set_governor "$pol" performance; then
                    ctl="$ctl $pol"
                else
                    test_result_record FAIL "$pol: selecting performance for the control window was rejected: $(head -n 1 "$OUT_DIR/governor-write.err" 2>/dev/null)"
                fi
                ;;
            *) log_info "$pol: no performance governor, no control window" ;;
        esac
    done
    if [ -n "$ctl" ]; then
        judged_all=$JUDGED
        JUDGED=${ctl# }
        # The control window must be judged "high": the same evidence that
        # passed the idle window has to see a policy held at the top.
        window control "$CONTROL_S" atleast "$HIGH_MAX_PCT"
        JUDGED=$judged_all
    fi
fi

log_file_with_label RESIDENCY "$VERDICTS"
stop_load
if restore_governors; then
    test_result_record PASS "Governors restored: $(for pol in $JUDGED; do printf '%s=%s ' "$pol" "$(read_first_line "$ROOT/cpufreq/$pol/scaling_governor")"; done)"
else
    test_result_record FAIL "A governor could not be restored:$RESTORE_BAD"
fi
klog_rc=0
# cpufreq_kernel_log_errors prints its scan report (or why the log could not
# be read) to stderr, ahead of the verdict below.
klog_first=$(cpufreq_kernel_log_errors "$MARK" "$OUT_DIR") || klog_rc=$?
case "$klog_rc" in
    0) log_info "No cpufreq fault in the kernel log of the run" ;;
    1)
        log_file_with_label_escaped cpufreq-kernel "$OUT_DIR/kernel-cpufreq-errors.log" 20
        test_result_record FAIL "The kernel logged cpufreq faults during the run: $klog_first"
        ;;
    *) log_warn "The kernel log of the run could not be read ($(kernel_log_unreadable_reason "$OUT_DIR/kernel-during-test.log")), cpufreq faults during the run are not checked" ;;
esac
if [ -z "$LOAD_RAN" ]; then
    # Idle, control and restore PASSes do not show that the governor follows
    # the load: that check did not run.
    test_result_finish_skip_unless_failed "No load window ran (light ${LIGHT_S} s, full ${FULL_S} s):${LOAD_MISSING:- both disabled by the options}, the governor was not checked under load"
fi
test_result_finish
