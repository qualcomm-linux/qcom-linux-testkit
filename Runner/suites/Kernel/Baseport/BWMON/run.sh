#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Robustly find and source init_env
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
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

# Only source if not already loaded (idempotent)
if [ -z "$__INIT_ENV_LOADED" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
fi
# Always source functestlib.sh, using $TOOLS exported by init_env
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"

# Under a memory bandwidth load on every CPU, each Qualcomm bandwidth monitor
# (qcom-bwmon, drivers/soc/qcom/icc-bwmon.c) must raise the interconnect vote
# of its own path. The driver votes the opp-peak-kBps of the OPP its measured
# traffic selects, so the vote is read from the request rows of that BWMON
# device in interconnect_summary, over an idle window and over the load
# window. The load median must exceed the idle range (keyed_samples_rise), or
# sit at the top OPP while the idle median is below it. A monitor whose idle
# median is already at its top OPP cannot rise, which is reported as a
# skipped check, not a failure.

TESTNAME="BWMON"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
LOAD_SECONDS=10
BASELINE_SAMPLES=15
BWMON_COMPATIBLE='(^|[[:space:]])qcom,([[:alnum:]_-]+-(cpu|llcc)-bwmon|msm8998-bwmon|sdm845-bwmon)([[:space:]]|$)'

usage() {
    printf '%s\n' "Usage: $0 [--load-seconds N]" \
        "  --load-seconds N  memory load and vote sampling window in seconds, at least 3, default $LOAD_SECONDS"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --load-seconds)
            [ "$#" -ge 2 ] || {
                usage >&2
                exit 2
            }
            LOAD_SECONDS=$2
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            log_error "Unknown argument: $1"
            usage >&2
            exit 2
            ;;
    esac
done

# cleanup
# Stops the memory load workers this run started.
# shellcheck disable=SC2317
cleanup() {
    memory_load_workers_stop >/dev/null 2>&1 || true
    return 0
}

# sample_votes <phase>
# Appends "<phase> <device> <peak-kBps>" for each monitor from one
# interconnect_summary snapshot, keeping the snapshot in the evidence.
# shellcheck disable=SC2317
sample_votes() {
    printf '=== %s\n' "$1" >>"$summary_log"
    cat "$icc_dir/interconnect_summary" >>"$summary_log" 2>/dev/null || return 1
    interconnect_summary_consumer_peaks "$icc_dir/interconnect_summary" "$consumers" |
        awk -v phase="$1" '{ print phase, $1, $2 }' >>"$samples_file"
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap cleanup 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM

log_info "-----------------------------------------------------------------------------------------"
log_info "-------------------Starting $TESTNAME Testcase----------------------------"

case "$LOAD_SECONDS" in
    ''|*[!0-9]*|[0-2])
        test_result_finish FAIL "$TESTNAME FAIL: --load-seconds must be an integer of at least 3, got '$LOAD_SECONDS'"
        ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort find od tr readlink dirname; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities (awk grep sed sort find od tr readlink dirname) are missing from the image"
fi
# lmbench bw_mem is the preferred load, dd the fallback.
CHECK_DEPS_NO_EXIT=1 check_dependencies bw_mem >/dev/null 2>&1 || true

OUT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $SCRIPT_DIR/results"
log_info "Evidence: $OUT_DIR"

nodes_file="$OUT_DIR/bwmon_nodes.txt"
devices_file="$OUT_DIR/bwmon_devices.txt"
samples_file="$OUT_DIR/bwmon_samples.txt"
summary_log="$OUT_DIR/interconnect_summary.log"
: >"$devices_file"
: >"$samples_file"
: >"$summary_log"

# A fixed-string scan is fast, the expression then keeps the exact compatibles.
dt_list_compatible_nodes bwmon fixed 2>/dev/null |
    while IFS= read -r node_dir; do
        dt_property_text "$node_dir" compatible 2>/dev/null | grep -Eq "$BWMON_COMPATIBLE" &&
            printf '%s\n' "$node_dir"
    done >"$nodes_file"
if [ ! -s "$nodes_file" ]; then
    test_result_finish SKIP "$TESTNAME SKIP: the runtime device tree has no enabled qcom CPU or LLCC bandwidth monitor node (qcom,*-cpu-bwmon, *-llcc-bwmon, msm8998-bwmon, sdm845-bwmon), so there is no BWMON to validate"
fi

if ! icc_dir=$(interconnect_debugfs_dir); then
    test_result_finish SKIP "$TESTNAME SKIP: /sys/kernel/debug/interconnect/interconnect_summary is not readable, mount debugfs on /sys/kernel/debug (CONFIG_DEBUG_FS, CONFIG_INTERCONNECT) to read the BWMON votes"
fi

# A bound monitor's device name is the consumer of its interconnect request,
# and its OPP table holds the highest vote it can make.
while IFS= read -r node_dir; do
    [ -n "$node_dir" ] || continue
    compatible=$(dt_property_text "$node_dir" compatible 2>/dev/null || printf '%s\n' unknown)
    if ! device_dir=$(find_platform_device_for_dt_node "$node_dir"); then
        test_result_record FAIL "BWMON node $node_dir ($compatible) has no platform device, check CONFIG_QCOM_ICC_BWMON and the node's reg and interrupts"
        continue
    fi
    device=${device_dir##*/}
    driver=$(platform_device_driver_name "$device_dir" 2>/dev/null || true)
    if [ "$driver" != qcom-bwmon ]; then
        test_result_record FAIL "BWMON device $device ($compatible) is bound to '${driver:-no driver}' instead of qcom-bwmon, check dmesg for its probe error"
        continue
    fi
    top=-
    if peaks=$(dt_opp_table_peaks "$node_dir"); then
        top=$(printf '%s\n' "$peaks" | awk '$2 + 0 > max + 0 { max = $2 } END { print max + 0 }')
    fi
    log_info "[BWMON] device=$device compatible=$compatible top_opp_peak_kBps=$top"
    printf '%s %s\n' "$device" "$top" >>"$devices_file"
done <"$nodes_file"

[ -s "$devices_file" ] ||
    test_result_finish FAIL "$TESTNAME FAIL: no device is bound to qcom-bwmon although the device tree enables $(awk 'END { print NR }' "$nodes_file") BWMON node(s)"

consumers=$(awk '{ gsub(/\./, "\\.", $1); printf "%s%s", sep, $1; sep = "|" }' "$devices_file")

log_mark=$(kernel_log_mark 2>/dev/null || true)

sample_index=0
while [ "$sample_index" -lt "$BASELINE_SAMPLES" ]; do
    sample_votes baseline || true
    sleep 1
    sample_index=$((sample_index + 1))
done

workers=$(get_online_cpus 2>/dev/null | awk 'END { print NR }')
[ "${workers:-0}" -gt 0 ] || workers=1
size_mib=$(memory_load_size_mib "$workers" 64) || size_mib=16
if ! memory_load_workers_start bandwidth "$LOAD_SECONDS" "$workers" "$size_mib" "$OUT_DIR"; then
    test_result_finish SKIP "$TESTNAME SKIP: no memory load tool is available, provide lmbench bw_mem or dd in the image"
fi
log_info "Memory load: $workers worker(s) of $MEMORY_LOAD_TOOL on ${size_mib} MiB buffers for ${LOAD_SECONDS}s"

# The first second lets the monitors cross their thresholds.
sleep 1
sample_index=1
while [ "$sample_index" -lt "$LOAD_SECONDS" ]; do
    sample_votes load || true
    sleep 1
    sample_index=$((sample_index + 1))
done

if ! memory_load_workers_stop; then
    test_result_record FAIL "$MEMORY_LOAD_FAILED of $workers memory load worker(s) failed, so the load did not run as intended: $(tail -q -n 1 "$OUT_DIR"/memory-load-*.log 2>/dev/null | sort -u | head -n 2 | tr '\n' ' ')"
fi

while read -r device top; do
    if ! rise=$(keyed_samples_rise "$samples_file" baseline load "$device" "$top"); then
        if grep -Fq " $device " "$samples_file"; then
            test_result_record FAIL "$device votes were not sampled in both windows, see $samples_file and $summary_log"
        else
            test_result_record FAIL "$device has no request row in interconnect_summary, its interconnect path is not attached, check its interconnects and operating-points-v2 DT properties and dmesg"
        fi
        continue
    fi
    log_info "[BWMON] $device idle votes kBps: $(keyed_samples_series "$samples_file" baseline "$device")"
    log_info "[BWMON] $device load votes kBps: $(keyed_samples_series "$samples_file" load "$device")"
    # shellcheck disable=SC2086 # One word per field of the verdict line.
    set -- $rise
    detail="idle median/p90/max $3/$4/$5 kBps over $2 samples, load median/max $7/$8 kBps over $6 samples, top OPP $top kBps, $workers worker(s) of $MEMORY_LOAD_TOOL"
    case "$1" in
        raised)
            test_result_record PASS "$device raised its interconnect vote under load: $detail"
            ;;
        at-top)
            test_result_record SKIP "$device was already at its top OPP while idle, so its vote could not rise: $detail"
            ;;
        *)
            test_result_record FAIL "$device did not raise its median vote under load above its idle range: $detail; check that its interrupt count grows in /proc/interrupts and dmesg for qcom-bwmon errors"
            ;;
    esac
done <"$devices_file"

if [ -n "$log_mark" ] && kernel_log_since "$log_mark" "$OUT_DIR/kernel_log.txt" 2>/dev/null; then
    if grep -E 'qcom-bwmon [^ ]+: ' "$OUT_DIR/kernel_log.txt" | grep -Ei 'fail|error|timed out|timeout' >"$OUT_DIR/bwmon_kernel_errors.txt"; then
        test_result_record FAIL "qcom-bwmon logged errors during the test: $(head -n 2 "$OUT_DIR/bwmon_kernel_errors.txt" | tr '\n' ' ')"
    fi
else
    log_info "The kernel log is not readable, qcom-bwmon errors during the test were not checked"
fi

test_result_finish
