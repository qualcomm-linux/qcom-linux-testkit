#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure how fast the DDR bandwidth vote and the DDR frequency follow a
# memory-bandwidth load: the time from load start until the interconnect DDR
# vote and the ddr_stats residency rise above their idle level, and from load
# stop until the vote is back at idle. Goals apply only when given.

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
. "$TOOLS/lib_ddr_stats.sh"

TESTNAME="DDR_Freq_Response_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

SAMPLES=5
WARMUP=1
IDLE_SECONDS=3
LOAD_SECONDS=5
SETTLE_SECONDS=10
POLL_MS=20
WORKERS=auto
MAX_VOTE_RISE_MS=""
MAX_DDR_RISE_MS=""
MAX_VOTE_FALL_MS=""
REQUIRE_RESPONSE=0
CPUFREQ_FLOOR=auto
REQUIRED=0
BASELINE=governor
FLOOR_STATE=""

# usage
# Print the supported options.
usage() {
    cat <<EOF2
Usage: $0 [options]

  --samples N             Measured load cycles, 3 to 50 (default $SAMPLES).
  --warmup N              Discarded load cycles before them, 0 to 5 (default $WARMUP).
  --idle-seconds S        Idle window that sets the idle level, 1 to 60 (default $IDLE_SECONDS).
  --load-seconds S        Load window per cycle, 2 to 60 (default $LOAD_SECONDS).
  --settle-seconds S      Longest wait for the vote to return to idle, 1 to 120
                          (default $SETTLE_SECONDS).
  --poll-ms N             Polling period in milliseconds, 10 to 1000 (default $POLL_MS).
  --workers N|auto        Memory bandwidth workers, auto uses the online CPU count
                          (default $WORKERS).
  --max-vote-rise-ms N    Optional goal for the median vote rise time.
  --max-ddr-rise-ms N     Optional goal for the median DDR frequency rise time.
  --max-vote-fall-ms N    Optional goal for the median vote fall time.
  --require-response 0|1  1 FAILs when neither the vote nor the DDR frequency rose
                          under load in any cycle (default $REQUIRE_RESPONSE).
  --cpufreq-floor auto|0  auto repeats the cycles with every CPUFreq policy capped
                          at its lowest frequency during the idle windows when
                          nothing rose and a CPU holds the highest DDR vote; the
                          cap is lifted when each load starts. 0 never caps
                          (default $CPUFREQ_FLOOR).
  --required 0|1          1 reports FAIL instead of SKIP when the target has no
                          DDR statistics interface (default $REQUIRED).
EOF2
}

# parse_args <arguments...>
# Parse the command line into the option variables, FAIL on invalid input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --samples|--warmup|--idle-seconds|--load-seconds|--settle-seconds|--poll-ms|--workers|--max-vote-rise-ms|--max-ddr-rise-ms|--max-vote-fall-ms|--require-response|--cpufreq-floor|--required)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --samples) SAMPLES=$2 ;;
                    --warmup) WARMUP=$2 ;;
                    --idle-seconds) IDLE_SECONDS=$2 ;;
                    --load-seconds) LOAD_SECONDS=$2 ;;
                    --settle-seconds) SETTLE_SECONDS=$2 ;;
                    --poll-ms) POLL_MS=$2 ;;
                    --workers) WORKERS=$2 ;;
                    --max-vote-rise-ms) MAX_VOTE_RISE_MS=$2 ;;
                    --max-ddr-rise-ms) MAX_DDR_RISE_MS=$2 ;;
                    --max-vote-fall-ms) MAX_VOTE_FALL_MS=$2 ;;
                    --require-response) REQUIRE_RESPONSE=$2 ;;
                    --cpufreq-floor) CPUFREQ_FLOOR=$2 ;;
                    --required) REQUIRED=$2 ;;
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

parse_args "$@"
case "$CPUFREQ_FLOOR" in
    auto|0) ;;
    *) test_result_finish FAIL "--cpufreq-floor must be auto or 0, got '$CPUFREQ_FLOOR'" ;;
esac
[ "$WORKERS" = auto ] && WORKERS=$(online_cpu_count)
for spec in "samples:$SAMPLES:3:50" "warmup:$WARMUP:0:5" "idle-seconds:$IDLE_SECONDS:1:60" \
            "load-seconds:$LOAD_SECONDS:2:60" "settle-seconds:$SETTLE_SECONDS:1:120" \
            "poll-ms:$POLL_MS:10:1000" "workers:$WORKERS:1:64" "require-response:$REQUIRE_RESPONSE:0:1" \
            "required:$REQUIRED:0:1" "max-vote-rise-ms:${MAX_VOTE_RISE_MS:-0}:0:999999" \
            "max-ddr-rise-ms:${MAX_DDR_RISE_MS:-0}:0:999999" "max-vote-fall-ms:${MAX_VOTE_FALL_MS:-0}:0:999999"; do
    name=${spec%%:*}
    rest=${spec#*:}
    val=${rest%%:*}
    rest=${rest#*:}
    min=${rest%%:*}
    max=${rest#*:}
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "--$name must be a number from $min to $max, got '$val'" ;;
    esac
    { [ "$val" -ge "$min" ] && [ "$val" -le "$max" ]; } ||
        test_result_finish FAIL "--$name must be from $min to $max, got $val"
done
POLL_S=$(awk -v m="$POLL_MS" 'BEGIN { printf "%.3f", m / 1000 }')

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr cat cut grep sleep dd head sort; then
    test_result_finish SKIP "Image-provided utilities for the DDR frequency response KPI are unavailable"
fi
[ -r /proc/uptime ] || test_result_finish SKIP "/proc/uptime is unreadable, so response times cannot be timed in milliseconds"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

# cleanup
# Stop load workers, lift any CPUFreq cap, then undo the debugfs mount or
# qcom_stats module load done by this test.
cleanup() {
    cleanup_rc=0
    ddr_stats_load_stop
    if [ -n "$FLOOR_STATE" ] && ! cpufreq_policies_restore_max "$FLOOR_STATE"; then
        log_fail "Could not restore the CPUFreq scaling_max_freq limits recorded in $FLOOR_STATE"
        cleanup_rc=1
    fi
    if ! ddr_stats_release; then
        log_fail "Could not undo the debugfs mount or qcom_stats module load done by this test"
        cleanup_rc=1
    fi
    [ "$cleanup_rc" -eq 0 ] || printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "DDR frequency response KPI interrupted"' HUP INT TERM

# vote_level
# Print "<avg-sum> <peak-max>" of the current interconnect DDR vote.
vote_level() {
    ddr_stats_icc_ddr_votes "$OUT_DIR/votes.txt" && ddr_stats_icc_vote_level "$OUT_DIR/votes.txt"
}

LOG_MARK=$(kernel_log_mark || printf '0\n')
ddr_stats_locate "$OUT_DIR"
case $? in
    0) ;;
    2)
        [ "$REQUIRED" -eq 1 ] && test_result_finish FAIL "$DDR_STATS_REASON"
        test_result_finish SKIP "$DDR_STATS_REASON"
        ;;
    *)
        test_result_finish FAIL "$DDR_STATS_REASON"
        ;;
esac
log_info "DDR stats interface: $DDR_STATS_FILE, freqsync=$DDR_STATS_FREQSYNC"

ICC_OK=0
if vote_level >/dev/null; then
    ICC_OK=1
    log_info "Interconnect DDR vote nodes: $(cut -d' ' -f1 "$OUT_DIR/votes.txt" | tr '\n' ' ')"
else
    log_info "Vote response not measured: ${DDR_STATS_ICC_REASON:-the interconnect summary lists no ebi vote}"
fi
# DDR frequency rise detection: with freqsync every read is current, so the
# rise is residency at a frequency above the idle one. Without it the
# always-on processor publishes residency when DDR changes frequency, so the
# first publication after the load starts times the change, and the next one
# (after the load stops) must add residency above the frequency DDR left for
# the change to count as a rise.
DDR_MODE=none
ddr_stats_parse "$DDR_STATS_FILE" "$OUT_DIR/probe.txt" "$OUT_DIR/malformed.txt" ||
    test_result_finish FAIL "$DDR_STATS_REASON"
if ! awk '$1 == "freq" { found = 1 } END { exit !found }' "$OUT_DIR/probe.txt"; then
    log_info "DDR frequency response not measured: ddr_stats has no DDR frequency entry"
elif [ "$DDR_STATS_FREQSYNC" -eq 1 ]; then
    DDR_MODE=freqsync
else
    DDR_MODE=publication
    log_info "DDR frequency rise is timed by the first residency publication after the load starts: without qcom,qmp freqsync ddr_stats is published only on a frequency change; $DDR_STATS_QMP_HINT"
fi
DDR_OK=0
[ "$DDR_MODE" = none ] || DDR_OK=1
if [ "$ICC_OK" -eq 0 ] && [ "$DDR_OK" -eq 0 ]; then
    test_result_finish SKIP "Neither the interconnect DDR vote (${DDR_STATS_ICC_REASON:-no ebi node}) nor ddr_stats frequency residency is available, so the DDR response cannot be timed"
fi

# run_cycles
# Run WARMUP + SAMPLES idle and load cycles on the current BASELINE, appending
# to cycles.tsv and writing the measured samples of each metric.
run_cycles() {
    : >"$OUT_DIR/vote_rise_ms.txt"
    : >"$OUT_DIR/ddr_rise_ms.txt"
    : >"$OUT_DIR/vote_fall_ms.txt"
    CYCLES=$((WARMUP + SAMPLES))
    c=1
    while [ "$c" -le "$CYCLES" ]; do
        kind=measured
        [ "$c" -le "$WARMUP" ] && kind=warmup
        # Idle level: the highest vote seen over the idle window and, with
        # freqsync, the DDR frequency with the most residency in it.
        ceil_avg=0
        ceil_peak=0
        if [ "$BASELINE" = cpufreq-floor ]; then
            cpufreq_policies_cap_min "$FLOOR_STATE" ||
                test_result_finish FAIL "Cannot cap the CPUFreq policies before idle window $c"
            sleep 1
        fi
        if [ "$DDR_OK" -eq 1 ]; then
            ddr_stats_parse "$DDR_STATS_FILE" "$OUT_DIR/idle-start.txt" "$OUT_DIR/malformed.txt" ||
                test_result_finish FAIL "$DDR_STATS_REASON"
        fi
        t_end=$(($(get_monotonic_ms) + IDLE_SECONDS * 1000))
        while [ "$(get_monotonic_ms)" -lt "$t_end" ]; do
            if [ "$ICC_OK" -eq 1 ] && lvl=$(vote_level); then
                a=${lvl% *}
                p=${lvl#* }
                [ "$a" -gt "$ceil_avg" ] && ceil_avg=$a
                [ "$p" -gt "$ceil_peak" ] && ceil_peak=$p
            fi
            sleep "$POLL_S" 2>/dev/null || sleep 1
        done
        idle_mhz=""
        load_mhz=""
        ref_total=0
        if [ "$DDR_OK" -eq 1 ]; then
            ddr_stats_parse "$DDR_STATS_FILE" "$OUT_DIR/load-start.txt" "$OUT_DIR/malformed.txt" ||
                test_result_finish FAIL "$DDR_STATS_REASON"
            ddr_stats_compare "$OUT_DIR/idle-start.txt" "$OUT_DIR/load-start.txt" "$OUT_DIR/idle-delta.txt" ||
                test_result_finish FAIL "DDR stats went backwards in idle window $c: $DDR_STATS_REASON"
            [ "$DDR_MODE" = freqsync ] && idle_mhz=$(ddr_stats_dominant_mhz "$OUT_DIR/idle-delta.txt")
            ref_total=$(ddr_stats_freq_total "$OUT_DIR/load-start.txt")
        fi

        vote_rise=none
        ddr_rise=none
        ddr_candidate=""
        [ "$ICC_OK" -eq 1 ] || vote_rise=n/a
        [ "$DDR_OK" -eq 1 ] || ddr_rise=n/a
        max_a=0
        max_p=0
        polls=0
        if [ "$BASELINE" = cpufreq-floor ]; then
            cpufreq_policies_restore_max "$FLOOR_STATE" ||
                test_result_finish FAIL "Cannot lift the CPUFreq cap before load window $c"
        fi
        t0=$(get_monotonic_ms)
        ddr_stats_load_start "$LOAD_SECONDS" "$WORKERS" "$OUT_DIR"
        t_end=$((t0 + LOAD_SECONDS * 1000))
        while [ "$(get_monotonic_ms)" -lt "$t_end" ]; do
            polls=$((polls + 1))
            if [ "$ICC_OK" -eq 1 ] && lvl=$(vote_level); then
                now=$(get_monotonic_ms)
                a=${lvl% *}
                p=${lvl#* }
                [ "$a" -gt "$max_a" ] && max_a=$a
                [ "$p" -gt "$max_p" ] && max_p=$p
                if [ "$vote_rise" = none ] && { [ "$a" -gt "$ceil_avg" ] || [ "$p" -gt "$ceil_peak" ]; }; then
                    vote_rise=$((now - t0))
                fi
            fi
            if [ "$ddr_rise" = none ] && [ -z "$ddr_candidate" ] &&
               { [ "$DDR_MODE" = publication ] || [ -n "$idle_mhz" ]; }; then
                ddr_stats_parse "$DDR_STATS_FILE" "$OUT_DIR/load-cur.txt" "$OUT_DIR/malformed.txt" ||
                    test_result_finish FAIL "$DDR_STATS_REASON"
                now=$(get_monotonic_ms)
                ddr_stats_compare "$OUT_DIR/load-start.txt" "$OUT_DIR/load-cur.txt" "$OUT_DIR/load-delta.txt" ||
                    test_result_finish FAIL "DDR stats went backwards in load window $c: $DDR_STATS_REASON"
                if [ "$DDR_MODE" = freqsync ]; then
                    [ "$(ddr_stats_ticks_above "$OUT_DIR/load-delta.txt" "$idle_mhz")" -gt 0 ] && ddr_rise=$((now - t0))
                elif [ "$(ddr_stats_freq_total "$OUT_DIR/load-cur.txt")" -gt "$ref_total" ]; then
                    # The publication adds the residency of the frequency DDR left.
                    ddr_candidate=$((now - t0))
                    idle_mhz=$(ddr_stats_dominant_mhz "$OUT_DIR/load-delta.txt")
                    cp "$OUT_DIR/load-cur.txt" "$OUT_DIR/first-publication.txt" ||
                        test_result_finish FAIL "Cannot write $OUT_DIR/first-publication.txt"
                fi
            fi
            sleep "$POLL_S" 2>/dev/null || sleep 1
        done
        ddr_stats_load_wait ||
            test_result_finish FAIL "A memory bandwidth worker failed in cycle $c, see $OUT_DIR/load-worker-*.log"
        t1=$(get_monotonic_ms)
        if [ "$DDR_MODE" = freqsync ]; then
            ddr_stats_parse "$DDR_STATS_FILE" "$OUT_DIR/load-end.txt" "$OUT_DIR/malformed.txt" ||
                test_result_finish FAIL "$DDR_STATS_REASON"
            ddr_stats_compare "$OUT_DIR/load-start.txt" "$OUT_DIR/load-end.txt" "$OUT_DIR/load-delta.txt" ||
                test_result_finish FAIL "DDR stats went backwards in load window $c: $DDR_STATS_REASON"
            load_mhz=$(ddr_stats_dominant_mhz "$OUT_DIR/load-delta.txt")
        fi

        # After the load: wait for the vote to return to idle and, without
        # freqsync, for the publication that shows the frequency DDR ran at.
        vote_fall=n/a
        [ "$ICC_OK" -eq 1 ] && vote_fall=none
        fall_pending=0
        case "$vote_rise" in
            none|n/a) ;;
            *) fall_pending=1 ;;
        esac
        pub_pending=0
        load_above=0
        if [ -n "$ddr_candidate" ]; then
            pub_pending=1
            pub_ref=$(ddr_stats_freq_total "$OUT_DIR/first-publication.txt")
        fi
        t_end=$((t1 + SETTLE_SECONDS * 1000))
        while [ $((fall_pending + pub_pending)) -gt 0 ] && [ "$(get_monotonic_ms)" -lt "$t_end" ]; do
            if [ "$fall_pending" -eq 1 ] && lvl=$(vote_level); then
                now=$(get_monotonic_ms)
                if [ "${lvl% *}" -le "$ceil_avg" ] && [ "${lvl#* }" -le "$ceil_peak" ]; then
                    vote_fall=$((now - t1))
                    fall_pending=0
                fi
            fi
            if [ "$pub_pending" -eq 1 ]; then
                ddr_stats_parse "$DDR_STATS_FILE" "$OUT_DIR/settle-cur.txt" "$OUT_DIR/malformed.txt" ||
                    test_result_finish FAIL "$DDR_STATS_REASON"
                if [ "$(ddr_stats_freq_total "$OUT_DIR/settle-cur.txt")" -gt "$pub_ref" ]; then
                    ddr_stats_compare "$OUT_DIR/first-publication.txt" "$OUT_DIR/settle-cur.txt" "$OUT_DIR/run-delta.txt" ||
                        test_result_finish FAIL "DDR stats went backwards after load window $c: $DDR_STATS_REASON"
                    load_mhz=$(ddr_stats_dominant_mhz "$OUT_DIR/run-delta.txt")
                    load_above=$(ddr_stats_ticks_above "$OUT_DIR/run-delta.txt" "${idle_mhz:-0}")
                    pub_pending=0
                fi
            fi
            sleep "$POLL_S" 2>/dev/null || sleep 1
        done
        if [ -n "$ddr_candidate" ] && [ -n "$idle_mhz" ] && [ "${load_above:-0}" -gt 0 ]; then
            ddr_rise=$ddr_candidate
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$c" "$kind" "$ceil_avg" "$ceil_peak" "$max_a" "$max_p" \
            "${idle_mhz:-none}" "${load_mhz:-none}" "$vote_rise" "$ddr_rise" "$vote_fall" "$polls" "$BASELINE" >>"$OUT_DIR/cycles.tsv"
        log_info "Cycle $c ($kind, $BASELINE baseline): idle vote avg/peak $ceil_avg/$ceil_peak kBps, load max $max_a/$max_p kBps, DDR ${idle_mhz:-n/a} -> ${load_mhz:-n/a} MHz, vote rise ${vote_rise} ms, DDR rise ${ddr_rise} ms${ddr_candidate:+ (first publication ${ddr_candidate} ms)}, vote fall ${vote_fall} ms"
        if [ "$kind" = measured ]; then
            printf '%s\n' "$vote_rise" >>"$OUT_DIR/vote_rise_ms.txt"
            printf '%s\n' "$ddr_rise" >>"$OUT_DIR/ddr_rise_ms.txt"
            printf '%s\n' "$vote_fall" >>"$OUT_DIR/vote_fall_ms.txt"
        fi
        c=$((c + 1))
    done
}

printf 'cycle\tkind\tidle_avg_kbps\tidle_peak_kbps\tload_avg_kbps\tload_peak_kbps\tidle_ddr_mhz\tload_ddr_mhz\tvote_rise_ms\tddr_rise_ms\tvote_fall_ms\tpolls\tbaseline\n' >"$OUT_DIR/cycles.tsv"
run_cycles

# summarize_kpi
# Write kpi.tsv from the metric samples of the last run_cycles and set
# measured and the MED_* medians.
summarize_kpi() {
    printf 'metric\tunit\tresponded\tmedian\tmin\tmax\n' >"$OUT_DIR/kpi.tsv"
    measured=""
    MED_vote_rise_ms=""
    MED_ddr_rise_ms=""
    MED_vote_fall_ms=""
    for metric in vote_rise_ms ddr_rise_ms vote_fall_ms; do
        case "$metric" in
            ddr_rise_ms) [ "$DDR_OK" -eq 1 ] || continue ;;
            *) [ "$ICC_OK" -eq 1 ] || continue ;;
        esac
        if summary=$(numeric_sample_summary "$OUT_DIR/$metric.txt"); then
            # shellcheck disable=SC2086 # Four numeric words.
            set -- $summary
            printf '%s\tms\t%s/%s\t%s\t%s\t%s\n' "$metric" "$1" "$SAMPLES" "$2" "$3" "$4" >>"$OUT_DIR/kpi.tsv"
            log_info "[kpi] $metric: median $2 ms, min $3 ms, max $4 ms over $1 of $SAMPLES cycles"
            [ "$1" -lt "$SAMPLES" ] && log_warn "$metric: $((SAMPLES - $1)) of $SAMPLES cycles saw no change within the window, see $OUT_DIR/cycles.tsv"
            measured="$measured $metric=$2ms($1/$SAMPLES)"
            case "$metric" in
                vote_rise_ms) MED_vote_rise_ms=$2 ;;
                ddr_rise_ms) MED_ddr_rise_ms=$2 ;;
                vote_fall_ms) MED_vote_fall_ms=$2 ;;
            esac
        else
            printf '%s\tms\t0/%s\t-\t-\t-\n' "$metric" "$SAMPLES" >>"$OUT_DIR/kpi.tsv"
            log_warn "$metric: no change within the window in any of $SAMPLES cycles, see $OUT_DIR/cycles.tsv"
        fi
    done
    log_file_with_label cycles "$OUT_DIR/cycles.tsv" 60
    while IFS= read -r line; do
        log_info "[kpi.tsv] $line"
    done <"$OUT_DIR/kpi.tsv"
}

summarize_kpi

# The DDR vote of CPUs follows their OPP. A policy left at a high OPP keeps its
# vote at the top level while idle, so the load cannot raise it. Capping the
# policies at their lowest frequency during the idle windows gives the idle
# level a CPU at rest votes for; the cap is lifted as each load starts, so the
# rise is still driven by the load through the CPUFreq governor.
if [ -z "$measured" ] && [ "$ICC_OK" -eq 1 ] && [ "$CPUFREQ_FLOOR" = auto ] &&
   ddr_stats_icc_ddr_consumers "$OUT_DIR/icc-ddr-consumers-governor.txt" &&
   awk 'NR == 1 { exit !($2 ~ /^cpu[0-9]+$/) }' "$OUT_DIR/icc-ddr-consumers-governor.txt"; then
    for pol in "${CPUFREQ_SYS_CPU_ROOT:-/sys/devices/system/cpu}"/cpufreq/policy[0-9]*; do
        [ -d "$pol" ] || continue
        log_info "[cpufreq] ${pol##*/} cpus $(read_first_line "$pol/related_cpus") governor $(read_first_line "$pol/scaling_governor") cur $(read_first_line "$pol/scaling_cur_freq") kHz, range $(read_first_line "$pol/cpuinfo_min_freq")-$(read_first_line "$pol/cpuinfo_max_freq") kHz"
    done
    FLOOR_STATE="$OUT_DIR/cpufreq-max.txt"
    cpufreq_policies_cap_min "$FLOOR_STATE"
    cap_rc=$?
    cpufreq_policies_restore_max "$FLOOR_STATE" ||
        test_result_finish FAIL "Cannot restore the CPUFreq limits recorded in $FLOOR_STATE"
    if [ "$cap_rc" -eq 0 ]; then
        log_info "Nothing rose on the governor baseline and $(awk 'NR == 1 { printf "%s holds the highest DDR peak vote, %s kBps", $2, $4 }' "$OUT_DIR/icc-ddr-consumers-governor.txt"): repeating the cycles with the CPUFreq policies capped at their lowest frequency in each idle window"
        BASELINE=cpufreq-floor
        cp "$OUT_DIR/cycles.tsv" "$OUT_DIR/cycles-governor.tsv" 2>/dev/null || true
        run_cycles
        summarize_kpi
    else
        log_info "CPUFreq policies cannot be capped (rc $cap_rc), the governor baseline stands"
    fi
fi

{
    printf 'kernel\t%s\n' "$(uname -r)"
    printf 'machine\t%s\n' "$(tr -d '\0' 2>/dev/null </proc/device-tree/model || printf 'unknown')"
    printf 'image\t%s\n' "$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d '"')"
    printf 'cpu0_governor\t%s\n' "$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || printf 'unknown')"
    printf 'ddr_stats\t%s, DDR rise mode %s\n' "$DDR_STATS_FILE" "$DDR_MODE"
    printf 'ebi_nodes\t%s\n' "$( [ "$ICC_OK" -eq 1 ] && cut -d' ' -f1 "$OUT_DIR/votes.txt" | tr '\n' ' ')"
    printf 'baseline\t%s\n' "$BASELINE"
    printf 'workload\t%s warm-up and %s measured cycles of %ss idle and %ss load with %s dd workers, polled every %s ms\n' \
        "$WARMUP" "$SAMPLES" "$IDLE_SECONDS" "$LOAD_SECONDS" "$WORKERS" "$POLL_MS"
} >"$OUT_DIR/provenance.tsv"
while IFS="$(printf '\t')" read -r k v; do
    log_info "[provenance] $k: $v"
done <"$OUT_DIR/provenance.tsv"

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log" &&
   ddr_stats_kernel_errors "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log"; then
    log_file_with_label kernel-fault "$OUT_DIR/kernel-faults.log" 60
    test_result_record FAIL "Kernel logged qcom_stats or AOSS QMP errors during the KPI, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
fi
if [ -z "$measured" ]; then
    verdict=SKIP
    [ "$REQUIRE_RESPONSE" -eq 1 ] && verdict=FAIL
    evidence=$(awk -F '\t' -v icc="$ICC_OK" '
        $2 == "measured" {
            if (icc == 1)
                last = sprintf("idle vote avg/peak %s/%s kBps, load max %s/%s kBps, DDR %s -> %s MHz", $3, $4, $5, $6, $7, $8)
            else
                last = sprintf("no interconnect ebi vote, DDR %s -> %s MHz", $7, $8)
        }
        END {
            print last
        }' "$OUT_DIR/cycles.tsv")
    holder=""
    if [ "$ICC_OK" -eq 1 ] && ddr_stats_icc_ddr_consumers "$OUT_DIR/icc-ddr-consumers.txt"; then
        holder=$(awk 'NR == 1 { printf "; the highest DDR peak vote, %s kBps, is held by %s on %s", $4, $2, $1 }' "$OUT_DIR/icc-ddr-consumers.txt")
        top_peak=$(awk 'NR == 1 { print $4 }' "$OUT_DIR/icc-ddr-consumers.txt")
        if [ "${ceil_peak:-0}" -gt "${top_peak:-0}" ]; then
            unsynced=$(ddr_stats_icc_unsynced_providers) || unsynced=""
            holder="$holder; the ebi peak of $ceil_peak kBps is above every consumer vote, so the interconnect provider still holds its boot-time bandwidth${unsynced:+ (state_synced=0: $unsynced)} and sync_state has not run"
        fi
        while IFS= read -r line; do
            log_info "[ebi consumer] $line"
        done <"$OUT_DIR/icc-ddr-consumers.txt"
    fi
    test_result_finish "$verdict" "Neither the interconnect DDR vote nor the DDR frequency rose above the idle level within ${LOAD_SECONDS}s of memory load in any of $SAMPLES cycles, so DDR is pinned or already at the voted level and no response time was measured (baseline $BASELINE; last cycle: $evidence$holder), see $OUT_DIR/cycles.tsv"
fi
test_result_record PASS "DDR response to memory load measured on the $BASELINE baseline:$measured"
for goal in "vote_rise_ms:$MAX_VOTE_RISE_MS:$MED_vote_rise_ms" "ddr_rise_ms:$MAX_DDR_RISE_MS:$MED_ddr_rise_ms" \
            "vote_fall_ms:$MAX_VOTE_FALL_MS:$MED_vote_fall_ms"; do
    metric=${goal%%:*}
    rest=${goal#*:}
    limit=${rest%%:*}
    med=${rest#*:}
    [ -n "$limit" ] || continue
    if [ -z "$med" ]; then
        test_result_record FAIL "$metric goal $limit ms set but no cycle measured it"
    elif awk -v m="$med" -v l="$limit" 'BEGIN { exit !(m > l) }'; then
        test_result_record FAIL "Median $metric $med ms exceeds the goal of $limit ms"
    else
        test_result_record PASS "Median $metric $med ms meets the goal of $limit ms"
    fi
done

test_result_finish
