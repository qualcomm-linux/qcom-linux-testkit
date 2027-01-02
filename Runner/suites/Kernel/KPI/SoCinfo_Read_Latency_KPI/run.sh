#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure socinfo attribute read latency: for every soc device attribute and
# top-level debugfs qcom_socinfo entry, time batches of open/read/close
# through the shell read builtin (no fork per read), subtract the clock
# overhead and report the per-read median, minimum and maximum in
# microseconds, with a regular-file control and an optional median goal.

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

TESTNAME="SoCinfo_Read_Latency_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

SAMPLES=15
BATCH=1000
MAX_MEDIAN_US=""

usage() {
    cat <<EOF
Usage: $0 [--samples N] [--batch N] [--max-median-us US] [--help]

  --samples        Timed batches per attribute after one warm-up batch,
                   5 to 200 (default $SAMPLES).
  --batch          Reads per batch, 10 to 100000 (default $BATCH). At least
                   10000 is used when the clock has only 10 ms resolution.
                   Each batch runs in one awk process, whose start-up time
                   is measured and subtracted.
  --max-median-us  Optional goal: every attribute's median read latency must
                   not exceed this many microseconds.
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --samples|--batch|--max-median-us)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --samples) SAMPLES=$2 ;;
                    --batch) BATCH=$2 ;;
                    --max-median-us) MAX_MEDIAN_US=$2 ;;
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

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

if ! is_unsigned_number "$SAMPLES" || [ "$SAMPLES" -lt 5 ] || [ "$SAMPLES" -gt 200 ]; then
    test_result_finish FAIL "--samples must be an integer from 5 to 200, got '$SAMPLES'"
fi
if ! is_unsigned_number "$BATCH" || [ "$BATCH" -lt 10 ] || [ "$BATCH" -gt 100000 ]; then
    test_result_finish FAIL "--batch must be an integer from 10 to 100000, got '$BATCH'"
fi
if [ -n "$MAX_MEDIAN_US" ] && ! printf '%s\n' "$MAX_MEDIAN_US" | grep -Eq '^[0-9]+(\.[0-9]+)?$'; then
    test_result_finish FAIL "--max-median-us must be a positive number of microseconds, got '$MAX_MEDIAN_US'"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr cat cut head readlink sort wc date; then
    test_result_finish SKIP "Image-provided utilities for socinfo read latency measurement are unavailable (awk grep sed tr cat cut head readlink sort wc date)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

# cleanup
# Unload the socinfo module only when this test loaded it.
cleanup() {
    if [ "${SOCINFO_MODULE_LOADED:-0}" -eq 1 ]; then
        SOCINFO_MODULE_LOADED=0
        modprobe -r socinfo >/dev/null 2>&1 || log_warn "The socinfo module loaded by this test could not be unloaded"
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "socinfo read latency measurement interrupted"' HUP INT TERM

socinfo_require_driver
case $? in
    0) ;;
    2) test_result_finish SKIP "$SOCINFO_REASON" ;;
    *) test_result_finish FAIL "$SOCINFO_REASON" ;;
esac
SOC_DIR=$(socinfo_find_soc_device /sys/bus/soc/devices) ||
    test_result_finish FAIL "socinfo is bound but no soc device reports family Snapdragon under /sys/bus/soc/devices"
SOCDBG=""
dbg_root=$(socinfra_debugfs_root 2>/dev/null || true)
if [ -n "$dbg_root" ] && [ -d "$dbg_root/qcom_socinfo" ]; then
    SOCDBG="$dbg_root/qcom_socinfo"
else
    log_warn "debugfs qcom_socinfo is unavailable (mount debugfs at /sys/kernel/debug), only the soc device attributes are measured"
fi

# Top-level attributes only: the image version entries read the SMEM table
# the same way for every image, so they add time without new paths.
LIST="$OUT_DIR/attributes.list"
socinfo_attribute_files "$SOC_DIR" "$SOCDBG" | awk -v d="$SOCDBG/" '
    d != "/" && substr($0, 1, length(d)) == d && substr($0, length(d) + 1) ~ /\// { next }
    { print }
' >"$LIST"
N_ATTR=$(grep -c . "$LIST" || true)
[ "$N_ATTR" -gt 0 ] || test_result_finish FAIL "No readable attribute under $SOC_DIR"

RESOLUTION=$(clock_ns_resolution)
# A batch must span many 10 ms ticks to give a per-read figure on the
# /proc/uptime fallback clock.
if [ "$RESOLUTION" = cs ] && [ "$BATCH" -lt 10000 ]; then
    log_info "date has no nanosecond output, the clock falls back to /proc/uptime (10 ms), using batches of 10000 reads"
    BATCH=10000
fi
CONTROL="$OUT_DIR/control.value"
printf '0x00000000\n' >"$CONTROL"

# Provenance
KREL=$(uname -r 2>/dev/null || printf unknown)
GOV=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || printf unknown)
FREQ=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq 2>/dev/null || printf unknown)
log_info "Kernel $KREL, machine $(cat "$SOC_DIR/machine" 2>/dev/null), soc_id $(cat "$SOC_DIR/soc_id" 2>/dev/null), cpu0 governor $GOV at $FREQ kHz"
log_info "Workload: $N_ATTR attributes, 1 warm-up and $SAMPLES timed batches of $BATCH open/read/close each, clock resolution $RESOLUTION"
log_info "Each read is one open(), a buffered read() of the whole value and close() in one awk process per batch, so it takes the kernel sysfs or debugfs show path once per read. The regular-file control takes the page-cache path the same way"

# Clock and awk start-up overhead of one batch with no reads, subtracted
# from every sample.
k=0
: >"$OUT_DIR/clock-overhead.ns"
while [ "$k" -lt "$SAMPLES" ]; do
    file_read_batch_ns "$CONTROL" 0 || test_result_finish FAIL "The clock cannot be read through date or /proc/uptime"
    printf '%s\n' "$FILE_READ_BATCH_NS" >>"$OUT_DIR/clock-overhead.ns"
    k=$((k + 1))
done
OVERHEAD_NS=$(values_summary_stats <"$OUT_DIR/clock-overhead.ns" | awk '{ printf "%.0f\n", $3 }')
log_info "Clock and awk start-up overhead per batch: median ${OVERHEAD_NS} ns"

KPI="$OUT_DIR/kpi.tsv"
printf 'attribute\tsamples\tmin_us\tmedian_us\tmax_us\n' >"$KPI"
printf 'control:%s\n' "$CONTROL" >"$OUT_DIR/measure.list"
cat "$LIST" >>"$OUT_DIR/measure.list"
bad_values=""
over_goal=""
measured=0
while IFS= read -r entry; do
    case "$entry" in
        control:*)
            file=${entry#control:}
            name="control(regular file)"
            ;;
        *)
            file=$entry
            case "$file" in
                "$SOC_DIR"/*) name="soc/${file#"$SOC_DIR"/}" ;;
                *) name="debugfs/${file#"$SOCDBG"/}" ;;
            esac
            ;;
    esac
    ref=$(head -n 1 "$file" 2>/dev/null) || ref="<read-error>"
    file_read_batch_ns "$file" "$BATCH" || test_result_finish FAIL "The clock cannot be read through date or /proc/uptime"
    : >"$OUT_DIR/samples.us"
    mismatches=0
    k=0
    while [ "$k" -lt "$SAMPLES" ]; do
        file_read_batch_ns "$file" "$BATCH" "$ref" || test_result_finish FAIL "The clock cannot be read through date or /proc/uptime"
        mismatches=$((mismatches + ${FILE_READ_MISMATCHES:-$BATCH}))
        awk -v t="$FILE_READ_BATCH_NS" -v o="$OVERHEAD_NS" -v n="$BATCH" 'BEGIN { printf "%.3f\n", (t - o) / n / 1000 }' >>"$OUT_DIR/samples.us"
        k=$((k + 1))
    done
    if [ "$mismatches" -ne 0 ]; then
        bad_values="$bad_values $name($mismatches of $((SAMPLES * BATCH)) reads differed from '$ref', last read '$FILE_READ_LAST_VALUE')"
        continue
    fi
    stats=$(values_summary_stats <"$OUT_DIR/samples.us") || {
        bad_values="$bad_values $name(no samples)"
        continue
    }
    # shellcheck disable=SC2086 # count min median max
    set -- $stats
    printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$1" "$2" "$3" "$4" >>"$KPI"
    case "$entry" in
        control:*) ;;
        *)
            measured=$((measured + 1))
            if [ -n "$MAX_MEDIAN_US" ] && awk -v m="$3" -v g="$MAX_MEDIAN_US" 'BEGIN { exit !(m > g) }'; then
                over_goal="$over_goal $name(${3}us)"
            fi
            ;;
    esac
done <"$OUT_DIR/measure.list"

# Report every attribute against the regular-file control: the difference is
# the cost of the sysfs or debugfs show path over a page-cache read.
CTRL_STATS=$(awk -F '\t' '$1 == "control(regular file)" { print $3, $4, $5; exit }' "$KPI")
CTRL_MIN=${CTRL_STATS%% *}
CTRL_MAX=${CTRL_STATS##* }
CTRL_MEDIAN=${CTRL_STATS#* }
CTRL_MEDIAN=${CTRL_MEDIAN%% *}
if [ -z "$CTRL_STATS" ]; then
    test_result_finish FAIL "The regular-file control $CONTROL could not be measured, see $OUT_DIR"
fi
awk -F '\t' -v OFS='\t' -v cm="$CTRL_MEDIAN" -v cx="$CTRL_MAX" '
    NR == 1 { print $0, "over_control_us", "vs_control"; next }
    $1 == "control(regular file)" { print $0, "0.000", "control"; next }
    { print $0, sprintf("%.3f", $4 - cm), ($4 <= cx ? "within-control-spread" : "slower") }
' "$KPI" >"$KPI.tmp" && mv "$KPI.tmp" "$KPI"

log_info "socinfo read latency per open/read/close (microseconds), over_control_us is the median less the control median:"
awk -F '\t' '{ printf "  %-36s %8s %10s %10s %10s %16s %s\n", $1, $2, $3, $4, $5, $6, $7 }' "$KPI" | while IFS= read -r row; do
    log_info "$row"
done
log_info "KPI table: $KPI"
within=$(awk -F '\t' '$7 == "within-control-spread" { printf " %s", $1 }' "$KPI")
if [ -n "$within" ]; then
    log_info "Median within the control's ${CTRL_MIN} to ${CTRL_MAX} us range, not distinguishable from a page-cache read:$within"
fi

# A control at or below zero means the subtracted overhead swamps the batch,
# so no per-read figure is meaningful.
# On the 10 ms fallback clock that is a resolution limit, reported as SKIP.
if ! awk -v m="$CTRL_MEDIAN" 'BEGIN { exit !(m > 0) }'; then
    if [ "$RESOLUTION" = cs ]; then
        test_result_record SKIP "The regular-file control measured ${CTRL_MEDIAN} us per read on the 10 ms /proc/uptime clock (date has no %N), the latency figures cannot be resolved, raise --batch or provide a date with nanoseconds"
    else
        test_result_record FAIL "The regular-file control measured ${CTRL_MEDIAN} us per read after subtracting the ${OVERHEAD_NS} ns batch overhead, the batch is too short to time a read, raise --batch"
    fi
fi
if [ -n "$bad_values" ]; then
    test_result_record FAIL "These attributes did not return their reference value during timing, so their latency is not of a successful read:$bad_values"
fi
if [ "$measured" -eq "$N_ATTR" ]; then
    over_range=$(awk -F '\t' 'NR > 1 && $7 != "control" { if (n++ == 0 || $6 < lo) lo = $6; if (n == 1 || $6 > hi) hi = $6 } END { if (n) printf "%s to %s", lo, hi }' "$KPI")
    test_result_record PASS "All $N_ATTR socinfo attributes read back their reference value in every timed read ($SAMPLES samples of $BATCH reads each), median over the regular-file control ${over_range} us, KPI in $KPI"
else
    test_result_record FAIL "Read latency was measured for $measured of $N_ATTR socinfo attributes"
fi
if [ -n "$MAX_MEDIAN_US" ]; then
    if [ -z "$over_goal" ]; then
        test_result_record PASS "Every attribute's median read latency is within the ${MAX_MEDIAN_US} us goal"
    else
        test_result_record FAIL "Median read latency above the ${MAX_MEDIAN_US} us goal:$over_goal"
    fi
fi

test_result_finish
