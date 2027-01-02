#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure how long the kernel takes to take each hot-pluggable CPU offline
# and to bring it back online through cpuN/online, with warm-up cycles and
# several samples, and report median/min/max per CPU and per cluster.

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
# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"

TESTNAME="CPU_Hotplug_Latency_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

SAMPLES=5
WARMUP=1
SEL_CPUS=""
MAX_OFFLINE_MS=""
MAX_ONLINE_MS=""
TIMEOUT=1200
INCLUDE_BOOT_CPU=0

usage() {
    cat <<EOF
Usage: $0 [--samples N] [--warmup N] [--cpus LIST] [--include-boot-cpu 0|1] [--max-offline-ms X] [--max-online-ms X] [--timeout S] [--help]

  --samples N         Measured offline/online cycles per CPU, 3 to 50 (default $SAMPLES)
  --warmup N          Unmeasured cycles per CPU first, 0 to 10 (default $WARMUP)
  --cpus LIST         Hot-pluggable CPUs to measure, Linux CPU list, measured
                      as given, the boot CPU (CPU0) last when listed
                      (default: every online CPU with a writable cpuN/online
                      except the boot CPU)
  --include-boot-cpu B  1 adds the boot CPU to the default selection, measured
                      last (default $INCLUDE_BOOT_CPU)
  --max-offline-ms X  Fail a CPU whose median offline latency is above X ms
  --max-online-ms X   Fail a CPU whose median online latency is above X ms
  --timeout S         Bound for the whole run, 60 to 86400 (default $TIMEOUT)

Without limits the suite reports the KPIs and passes when every sample of
every selected CPU was measured.
EOF
}

# parse_args <args...>
# Parse the command line into the suite settings.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --samples|--warmup|--cpus|--include-boot-cpu|--max-offline-ms|--max-online-ms|--timeout)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --samples) SAMPLES=$2 ;;
                    --warmup) WARMUP=$2 ;;
                    --cpus) SEL_CPUS=$2 ;;
                    --include-boot-cpu) INCLUDE_BOOT_CPU=$2 ;;
                    --max-offline-ms) MAX_OFFLINE_MS=$2 ;;
                    --max-online-ms) MAX_ONLINE_MS=$2 ;;
                    --timeout) TIMEOUT=$2 ;;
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

# check_range <option> <value> <min> <max>
# FAIL the run when value is not a decimal within [min, max].
check_range() {
    case "$2" in
        ''|*[!0-9]*) test_result_finish FAIL "$1 must be a decimal number, got '$2'" ;;
    esac
    if [ "${#2}" -gt 6 ] || [ "$2" -lt "$3" ] || [ "$2" -gt "$4" ]; then
        test_result_finish FAIL "$1 must be between $3 and $4, got '$2'"
    fi
}

parse_args "$@"

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

check_range --samples "$SAMPLES" 3 50
check_range --warmup "$WARMUP" 0 10
check_range --timeout "$TIMEOUT" 60 86400
check_range --include-boot-cpu "$INCLUDE_BOOT_CPU" 0 1
for goal in "$MAX_OFFLINE_MS" "$MAX_ONLINE_MS"; do
    case "$goal" in
        '') ;;
        *[!0-9.]*|*.*.*|.*|*.) test_result_finish FAIL "--max-offline-ms and --max-online-ms take a positive number of ms, got '$goal'" ;;
    esac
done

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr cat sort taskset wc date sleep readlink; then
    test_result_finish SKIP "Image-provided utilities for CPU hotplug are unavailable (awk grep sed tr cat sort taskset wc date sleep readlink)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
WRITE_DIR="$OUT_DIR/writes"
mkdir -p "$WRITE_DIR" || test_result_finish FAIL "Cannot create $WRITE_DIR"
log_info "Evidence: $OUT_DIR"

[ "$(id -u)" -eq 0 ] || test_result_finish FAIL "CPU hotplug needs root to write /sys/devices/system/cpu/cpuN/online"
BASE_ONLINE=$(read_first_line /sys/devices/system/cpu/online)
kernel_cpu_list_valid "$BASE_ONLINE" ||
    test_result_finish FAIL "/sys/devices/system/cpu/online is unreadable or malformed ('$BASE_ONLINE')"
online_count=$(expand_cpu_list "$BASE_ONLINE" | kernel_count_lines)
[ "$online_count" -ge 2 ] ||
    test_result_finish SKIP "Only $online_count CPU is online ($BASE_ONLINE), the last online CPU cannot be taken offline"
CAPABLE=$(cpu_hotplug_capable_cpus | tr '\n' ' ')
if [ -z "$CAPABLE" ]; then
    hp_cfg=$(kernel_config_state CONFIG_HOTPLUG_CPU 2>/dev/null || printf 'unknown\n')
    if [ "$hp_cfg" = y ]; then
        test_result_finish FAIL "CONFIG_HOTPLUG_CPU=y but no online CPU of $BASE_ONLINE has a writable cpuN/online"
    fi
    test_result_finish SKIP "No online CPU has a writable cpuN/online (CONFIG_HOTPLUG_CPU=$hp_cfg), build the kernel with CONFIG_HOTPLUG_CPU=y"
fi
boot_note=""
if [ -n "$SEL_CPUS" ]; then
    kernel_cpu_list_valid "$SEL_CPUS" || test_result_finish FAIL "--cpus '$SEL_CPUS' is not a Linux CPU list"
    SELECTED=$(expand_cpu_list "$SEL_CPUS" | tr '\n' ' ')
    for hp_cpu in $SELECTED; do
        case " $CAPABLE " in
            *" $hp_cpu "*) ;;
            *) test_result_finish FAIL "--cpus selects CPU$hp_cpu, which is not an online hot-pluggable CPU (hot-pluggable: $CAPABLE)" ;;
        esac
    done
    case " $SELECTED " in
        *" 0 "*) ;;
        *) [ "$INCLUDE_BOOT_CPU" -eq 0 ] ||
            log_info "--include-boot-cpu 1 is ignored: --cpus '$SEL_CPUS' does not list the boot CPU0, only the listed CPUs are measured" ;;
    esac
else
    SELECTED=$CAPABLE
    # A boot CPU that does not come back online, or panics doing so, takes
    # the rest of the boot with it: measure it only when selected.
    # shellcheck disable=SC2086 # Split the CPU list.
    if [ "$INCLUDE_BOOT_CPU" -eq 0 ] && SELECTED=$(cpu_hotplug_without_boot_cpu $CAPABLE); then
        boot_note=", the boot CPU0 not measured (--include-boot-cpu 1)"
        log_info "The boot CPU0 is not measured, select it with --include-boot-cpu 1 (INCLUDE_BOOT_CPU) or --cpus"
        [ -n "$SELECTED" ] ||
            test_result_finish SKIP "Only the boot CPU0 is hot-pluggable ($CAPABLE), measure it with --include-boot-cpu 1 (INCLUDE_BOOT_CPU) or --cpus 0"
    fi
fi
# shellcheck disable=SC2086 # Split the CPU list.
SELECTED=$(cpu_hotplug_boot_cpu_last $SELECTED)
log_info "Hot-pluggable CPUs: $CAPABLE, measured in order: $SELECTED (boot CPU last when selected)"
if boot_off=$(cpu_hotplug_boot_cpu_offline_note "$BASE_ONLINE"); then
    log_warn "$boot_off"
fi

cpu_hotplug_reset_registry
# cleanup
# Bring every CPU this run offlined back online and retain a restore failure.
cleanup() {
    if ! cpu_hotplug_cleanup_registered; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "CPU hotplug latency KPI interrupted"' HUP INT TERM

# Provenance of the measurement.
PROV="$OUT_DIR/provenance.txt"
{
    printf 'kernel=%s\n' "$(uname -r)"
    printf 'version=%s\n' "$(cat /proc/version 2>/dev/null)"
    printf 'model=%s\n' "$(tr -d '\000' </proc/device-tree/model 2>/dev/null)"
    printf 'cmdline=%s\n' "$(cat /proc/cmdline 2>/dev/null)"
    printf 'online=%s hotpluggable=%s measured=%s\n' "$BASE_ONLINE" "$CAPABLE" "$SELECTED"
    printf 'cpuidle_driver=%s governor=%s\n' "$(read_first_line /sys/devices/system/cpu/cpuidle/current_driver)" \
        "$(read_first_line /sys/devices/system/cpu/cpuidle/current_governor_ro)"
    for hp_cpu in $SELECTED; do
        printf 'cpu%s %s freq: %s\n' "$hp_cpu" "$(cpu_cluster_key "$hp_cpu")" "$(cpufreq_cpu_policy_state "$hp_cpu" || printf 'none')"
    done
    printf 'workload=idle system, one CPU at a time, %s warm-up and %s measured cycles per CPU\n' "$WARMUP" "$SAMPLES"
} >"$PROV"
log_file_with_label PROVENANCE "$PROV"

# The clock and child shell overhead, measured on a regular file with the
# same timed write, is subtracted from every sample.
CAL_TARGET="$OUT_DIR/calibration-target"
if ! evid=$(file_create_error "$OUT_DIR/calibration.err"); then
    test_result_finish FAIL "Calibration not run: the evidence directory $OUT_DIR is not writable (${evid:-unknown error})"
fi
: >"$OUT_DIR/calibration-ns.txt"
c=1
while [ "$c" -le 7 ]; do
    cal_ns=$(cpu_hotplug_timed_write cal 1 "$WRITE_DIR/calibration" 6 "$CAL_TARGET" 2>"$OUT_DIR/calibration.err")
    case $? in
        0) ;;
        2) test_result_finish FAIL "Calibration write not made: $(head -n 1 "$OUT_DIR/calibration.err")" ;;
        *) test_result_finish SKIP "The image cannot time a write in nanoseconds: $(head -n 1 "$OUT_DIR/calibration.err"), coreutils date with %N is needed" ;;
    esac
    printf '%s\n' "$cal_ns" >>"$OUT_DIR/calibration-ns.txt"
    c=$((c + 1))
done
# shellcheck disable=SC2046 # Split "count min median max".
set -- $(numeric_min_median_max "$OUT_DIR/calibration-ns.txt")
OVERHEAD_NS=$(awk -v v="$3" 'BEGIN { printf "%.0f\n", v }')
log_info "Timing overhead (clock reads and shell, regular file write): median $(ns_delta_ms "$OVERHEAD_NS") ms, min $(awk -v v="$2" 'BEGIN { printf "%.3f", v / 1000000 }') ms, max $(awk -v v="$4" 'BEGIN { printf "%.3f", v / 1000000 }') ms, subtracted from every sample"

deadline=$(($(get_monotonic_seconds) + TIMEOUT))
# shellcheck disable=SC2034 # Bound consumed by the shared hotplug helpers.
CPU_HOTPLUG_DEADLINE=$deadline
mark=$(kernel_log_mark 2>/dev/null || printf '0\n')
SAMPLES_TSV="$OUT_DIR/samples.tsv"
printf 'cpu\tcluster\tpolicy\tsample\toffline_ms\tonline_ms\n' >"$SAMPLES_TSV"
first_fail=""
# The CPUs with all their samples, counted as they are recorded: the
# evidence files cannot tell after the filesystem went read-only.
measured=0
MEASURED_CPUS=""

# summarize <tsv-column> <awk-filter-column> <key>
# Print "count min median max" of one latency column for rows whose filter
# column equals key, from the samples table. Returns 1 when the column file
# cannot be written, so no other CPU's column is read instead.
summarize() {
    awk -F '\t' -v col="$1" -v fc="$2" -v key="$3" 'NR > 1 && $fc == key { print $col }' "$SAMPLES_TSV" >"$OUT_DIR/column.tmp" || return 1
    numeric_min_median_max "$OUT_DIR/column.tmp"
}

for hp_cpu in $SELECTED; do
    cluster=$(cpu_cluster_key "$hp_cpu")
    policy=$(readlink -f "/sys/devices/system/cpu/cpu$hp_cpu/cpufreq" 2>/dev/null || true)
    policy=${policy##*/}
    cpu_hotplug_record_offlined_cpu "$hp_cpu"
    s=$((1 - WARMUP))
    busy=0
    recorded=0
    while [ "$s" -le "$SAMPLES" ]; do
        if [ "$(get_monotonic_seconds)" -ge "$deadline" ]; then
            first_fail="run deadline of $TIMEOUT s reached at CPU$hp_cpu"
            break 2
        fi
        # The console log is the only evidence left when the boot CPU does
        # not come back or the kernel panics bringing it online.
        if [ "$hp_cpu" = 0 ]; then
            cycle=$s
            [ "$s" -ge 1 ] || cycle="warm-up $((s + WARMUP))/$WARMUP"
            log_info "Boot CPU0 cycle $cycle: offline request"
        fi
        # A redirect into an evidence directory that went read-only fails
        # before the write is made, which would read as a rejected request.
        if ! evid=$(file_create_error "$WRITE_DIR/cpu$hp_cpu-off.why"); then
            first_fail="CPU$hp_cpu offline request not made: the evidence directory $WRITE_DIR is not writable (${evid:-unknown error})"
            break 2
        fi
        if ! off_ns=$(cpu_hotplug_timed_write "$hp_cpu" 0 "$WRITE_DIR/cpu$hp_cpu-off" 6 2>"$WRITE_DIR/cpu$hp_cpu-off.why"); then
            if grep -qi 'resource busy' "$WRITE_DIR/cpu$hp_cpu-off.why" && [ "$busy" -lt 3 ]; then
                busy=$((busy + 1))
                sleep 1
                continue
            fi
            first_fail="CPU$hp_cpu offline request failed: $(head -n 1 "$WRITE_DIR/cpu$hp_cpu-off.why")"
            break 2
        fi
        busy=0
        if [ "$(cpu_hotplug_read_state "$hp_cpu")" != 0 ] || cpu_hotplug_in_online_mask "$hp_cpu"; then
            first_fail="CPU$hp_cpu is still online after its offline request returned"
            break 2
        fi
        [ "$hp_cpu" != 0 ] ||
            log_info "Boot CPU0 cycle $cycle: offline took $(ns_delta_ms "$off_ns" "$OVERHEAD_NS") ms, online request"
        if ! evid=$(file_create_error "$WRITE_DIR/cpu$hp_cpu-on.why"); then
            first_fail="CPU$hp_cpu online request not made: the evidence directory $WRITE_DIR is not writable (${evid:-unknown error})"
            break 2
        fi
        if ! on_ns=$(cpu_hotplug_timed_write "$hp_cpu" 1 "$WRITE_DIR/cpu$hp_cpu-on" 6 2>"$WRITE_DIR/cpu$hp_cpu-on.why"); then
            first_fail="CPU$hp_cpu online request failed: $(head -n 1 "$WRITE_DIR/cpu$hp_cpu-on.why")"
            break 2
        fi
        if [ "$(cpu_hotplug_read_state "$hp_cpu")" != 1 ] || ! cpu_hotplug_in_online_mask "$hp_cpu"; then
            first_fail="CPU$hp_cpu is not online after its online request returned"
            break 2
        fi
        if ! ran=$(cpu_run_pinned_probe "$hp_cpu"); then
            first_fail="A task pinned to CPU$hp_cpu ran on CPU${ran:-none} after online, scheduling did not resume on it"
            break 2
        fi
        # A realtime clock step during a write gives a negative interval,
        # which has no latency to record.
        off_ms=$(ns_delta_ms "$off_ns" "$OVERHEAD_NS" || true)
        on_ms=$(ns_delta_ms "$on_ns" "$OVERHEAD_NS" || true)
        if [ "$s" -ge 1 ]; then
            if [ -z "$off_ms" ] || [ -z "$on_ms" ]; then
                first_fail="CPU$hp_cpu sample $s has no valid latency (offline '$off_ns' ns, online '$on_ns' ns, the realtime clock may have stepped)"
                break 2
            fi
            if ! printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$hp_cpu" "$cluster" "${policy:-none}" "$s" \
                "$off_ms" "$on_ms" >>"$SAMPLES_TSV"; then
                first_fail="CPU$hp_cpu sample $s could not be recorded: $SAMPLES_TSV is not writable"
                break 2
            fi
            recorded=$((recorded + 1))
        fi
        [ "$hp_cpu" != 0 ] ||
            log_info "Boot CPU0 cycle $cycle: online took $on_ms ms, a pinned task ran on it"
        s=$((s + 1))
    done
    if [ "$recorded" -ge "$SAMPLES" ]; then
        measured=$((measured + 1))
        MEASURED_CPUS="${MEASURED_CPUS:+$MEASURED_CPUS }$hp_cpu"
    fi
    # Logged as soon as the CPU is done, so a later CPU that takes the
    # system down cannot lose it.
    if off=$(summarize 5 1 "$hp_cpu") && on=$(summarize 6 1 "$hp_cpu"); then
        # shellcheck disable=SC2086 # Split "count min median max".
        set -- $off $on
        log_info "[KPI-CPU] cpu$hp_cpu $cluster ${policy:-none}: offline median $3 ms (min $2, max $4), online median $7 ms (min $6, max $8), $1 samples"
    fi
done

SUMMARY="$OUT_DIR/cpu_hotplug_latency_kpi.tsv"
printf 'scope\tsamples\toffline_min_ms\toffline_median_ms\toffline_max_ms\tonline_min_ms\tonline_median_ms\tonline_max_ms\n' >"$SUMMARY"
goal_bad=""
unsummarized=""
for hp_cpu in $SELECTED; do
    if ! off=$(summarize 5 1 "$hp_cpu") || ! on=$(summarize 6 1 "$hp_cpu"); then
        case " $MEASURED_CPUS " in
            *" $hp_cpu "*) unsummarized="$unsummarized CPU$hp_cpu" ;;
        esac
        continue
    fi
    # shellcheck disable=SC2086 # Split "count min median max".
    set -- $off $on
    printf 'cpu%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$hp_cpu" "$1" "$2" "$3" "$4" "$6" "$7" "$8" >>"$SUMMARY"
    if [ -n "$MAX_OFFLINE_MS" ] && decimal_greater_than "$3" "$MAX_OFFLINE_MS"; then
        goal_bad="$goal_bad CPU$hp_cpu offline median $3 ms > $MAX_OFFLINE_MS;"
    fi
    if [ -n "$MAX_ONLINE_MS" ] && decimal_greater_than "$7" "$MAX_ONLINE_MS"; then
        goal_bad="$goal_bad CPU$hp_cpu online median $7 ms > $MAX_ONLINE_MS;"
    fi
done
# Clusters (topology/cluster_id), then CPUFreq policies, which split a
# DynamIQ cluster into its performance domains.
{
    awk -F '\t' 'NR > 1 { print 2, $2 }' "$SAMPLES_TSV" | sort -u
    awk -F '\t' 'NR > 1 && $3 != "none" { print 3, $3 }' "$SAMPLES_TSV" | sort -u
} >"$OUT_DIR/clusters.txt"
while read -r gcol cluster; do
    off=$(summarize 5 "$gcol" "$cluster") || continue
    on=$(summarize 6 "$gcol" "$cluster") || continue
    # shellcheck disable=SC2086 # Split "count min median max".
    set -- $off $on
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$cluster" "$1" "$2" "$3" "$4" "$6" "$7" "$8" >>"$SUMMARY"
done <"$OUT_DIR/clusters.txt"
rm -f "$OUT_DIR/column.tmp"
log_info "CPU hotplug latency in ms (median/min/max over $SAMPLES samples after $WARMUP warm-up, overhead subtracted):"
awk -F '\t' '{ printf "  %-12s %-7s %-16s %-16s %-16s %-16s %-16s %s\n", $1, $2, $3, $4, $5, $6, $7, $8 }' "$SUMMARY"
awk -F '\t' 'NR > 1 { printf "[KPI] %s offline_median_ms=%s offline_min_ms=%s offline_max_ms=%s online_median_ms=%s online_min_ms=%s online_max_ms=%s\n", $1, $4, $3, $5, $7, $6, $8 }' "$SUMMARY"
log_info "KPI table: $SUMMARY, samples: $SAMPLES_TSV"

sel_count=$(printf '%s\n' "$SELECTED" | wc -w | tr -d '[:space:]')
# Restore before the verdict, so it can say whether the boot CPU came back.
restore_ok=1
cpu_hotplug_cleanup_registered || restore_ok=0
# shellcheck disable=SC2086 # Split the CPU list.
boot_lost=$(cpu_hotplug_boot_cpu_lost $SELECTED || true)
if [ -n "$first_fail" ]; then
    test_result_record FAIL "$first_fail, $measured of $sel_count CPUs were measured (${MEASURED_CPUS:-none})${boot_lost:+, $boot_lost}"
elif [ "$measured" -ne "$sel_count" ]; then
    test_result_record FAIL "Only $measured of $sel_count CPUs have all $SAMPLES samples (${MEASURED_CPUS:-none}), see $SAMPLES_TSV"
else
    test_result_record PASS "Offline and online latency measured on CPUs $SELECTED ($measured), $SAMPLES samples each${boot_note:-}"
fi
if [ -n "$MAX_OFFLINE_MS$MAX_ONLINE_MS" ]; then
    if [ -n "$unsummarized" ]; then
        test_result_record FAIL "Hotplug latency limits not checked on$unsummarized: their samples could not be summarized into $OUT_DIR/column.tmp${goal_bad:+; above the limit:$goal_bad}"
    elif [ -n "$goal_bad" ]; then
        test_result_record FAIL "Hotplug latency above the limit:$goal_bad"
    else
        test_result_record PASS "Every measured CPU is within${MAX_OFFLINE_MS:+ --max-offline-ms $MAX_OFFLINE_MS}${MAX_ONLINE_MS:+ --max-online-ms $MAX_ONLINE_MS}"
    fi
elif [ -n "$unsummarized" ]; then
    log_warn "No KPI row for$unsummarized: their samples could not be summarized into $OUT_DIR/column.tmp, see $SAMPLES_TSV"
fi
if [ "$restore_ok" -eq 0 ]; then
    test_result_record FAIL "Not every CPU could be brought back online${boot_lost:+, $boot_lost}"
fi
final_online=$(read_first_line /sys/devices/system/cpu/online)
[ "$final_online" = "$BASE_ONLINE" ] ||
    test_result_record FAIL "Online CPUs are '$final_online' after the run, expected '$BASE_ONLINE'"
if kernel_log_since "$mark" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    if cpu_hotplug_scan_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-other-faults.log"; then
        log_file_with_label_escaped HOTPLUG-FAULT "$OUT_DIR/kernel-faults.log"
        test_result_record FAIL "The kernel logged hotplug faults during the measurement: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
    if [ -s "$OUT_DIR/kernel-other-faults.log" ]; then
        log_warn "The kernel logged $(wc -l <"$OUT_DIR/kernel-other-faults.log") fault lines whose stack is outside the hotplug and idle paths, not counted against hotplug: $(head -n 1 "$OUT_DIR/kernel-other-faults.log")"
        log_file_with_label_escaped KERNEL-OTHER "$OUT_DIR/kernel-other-faults.log" 10
    fi
fi

if [ "$restore_ok" -eq 0 ]; then
    # The failed restore makes shared finalization replace the verdict line,
    # keep the first failure, which names a lost boot CPU, in it instead.
    test_result_finish FAIL "$(test_result_default_message FAIL)"
fi
test_result_finish
