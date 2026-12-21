#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the voting decisions of every Qualcomm bandwidth monitor
# (qcom-bwmon) from its icc_bwmon:qcom_bwmon_update trace events over an
# idle, a memory load and a recovery window: each event's target, up and down
# thresholds must follow bwmon_intr_thread() for the measured bandwidth and
# the monitor's device-tree OPP table, and every monitor must report events.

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

TESTNAME="BWMON_Update_Trace_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
IDLE_SECONDS=2
LOAD_SECONDS=5

usage() {
    cat <<EOF
Usage: $0 [options]

  --idle-seconds N   Idle and recovery windows in seconds (default $IDLE_SECONDS)
  --load-seconds N   Memory load window in seconds (default $LOAD_SECONDS)
EOF
}

# parse_args <arguments...>
# Set the options above from the command line; exits 2 on an invalid option.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --idle-seconds|--load-seconds)
                [ "$#" -ge 2 ] || {
                    usage >&2
                    exit 2
                }
                case "$1" in
                    --idle-seconds) IDLE_SECONDS=$2 ;;
                    *) LOAD_SECONDS=$2 ;;
                esac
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
}

parse_args "$@"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# cleanup
# Stops the memory load and removes the private trace instance.
# shellcheck disable=SC2317
cleanup() {
    memory_load_workers_stop >/dev/null 2>&1 || true
    [ -z "${BWMON_TRACE_DIR:-}" ] || tracefs_instance_remove "$BWMON_TRACE_DIR" || true
    return 0
}
trap cleanup 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM

for value in "$IDLE_SECONDS" "$LOAD_SECONDS"; do
    case "$value" in
        ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME FAIL: --idle-seconds and --load-seconds must be positive integers, got '$value'" ;;
    esac
done

log_info "-------------------- Starting $TESTNAME --------------------"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort find readlink cat od tr mkdir rmdir; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities (awk grep sed sort find readlink cat od tr mkdir rmdir) are missing from the image"
fi
OUT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $SCRIPT_DIR/results"
log_info "Evidence: $OUT_DIR"

DEVICES="$OUT_DIR/bwmon_devices.txt"
problems=$(bwmon_bound_devices "$OUT_DIR/bwmon_nodes.txt" "$DEVICES")
case $? in
    2) test_result_finish SKIP "$TESTNAME SKIP: the runtime device tree has no enabled qcom CPU or LLCC bandwidth monitor node (qcom,*-cpu-bwmon, *-llcc-bwmon, msm8998-bwmon, sdm845-bwmon)" ;;
esac
if [ -n "$problems" ]; then
    test_result_record FAIL "$(printf '%s\n' "$problems" | awk 'END { print NR }') BWMON node(s) are not bound to qcom-bwmon: $(printf '%s\n' "$problems" | head -n 1)"
fi
[ -s "$DEVICES" ] || test_result_finish FAIL "$TESTNAME FAIL: no device is bound to qcom-bwmon although the device tree enables BWMON node(s)"

bwmon_trace_start "bwmon-update-$$"
case $? in
    0) ;;
    2) test_result_finish SKIP "$TESTNAME SKIP: the trace event icc_bwmon/qcom_bwmon_update does not exist, the kernel has no qcom-bwmon tracepoint (CONFIG_QCOM_ICC_BWMON with CONFIG_TRACING)" ;;
    *) test_result_finish SKIP "$TESTNAME SKIP: tracefs instances are unavailable (mount tracefs on /sys/kernel/tracing, CONFIG_TRACING), the qcom_bwmon_update events cannot be recorded" ;;
esac

LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
bwmon_irq_lines "$DEVICES" | while read -r line; do log_info "[BWMON-IRQ] start $line"; done
bwmon_trace_mark idle
sleep "$IDLE_SECONDS"
workers=$(get_online_cpus 2>/dev/null | awk 'END { print NR }')
[ "${workers:-0}" -gt 0 ] || workers=1
size_mib=$(memory_load_size_mib "$workers" 64) || size_mib=16
bwmon_trace_mark load
if ! memory_load_workers_start bandwidth "$LOAD_SECONDS" "$workers" "$size_mib" "$OUT_DIR"; then
    test_result_finish SKIP "$TESTNAME SKIP: no memory load tool is available, provide lmbench bw_mem or dd in the image"
fi
log_info "Memory load for ${LOAD_SECONDS}s: $MEMORY_LOAD_TOOL, $(memory_load_plan "$workers" "$size_mib")"
sleep "$LOAD_SECONDS"
bwmon_trace_mark recovery
if ! memory_load_workers_stop; then
    test_result_record FAIL "$MEMORY_LOAD_FAILED of $workers memory load worker(s) failed, so the load did not run as intended, see $OUT_DIR/memory-load-*.log"
fi
log_info "Memory load result: $(memory_load_throughput 2>/dev/null || printf 'no bw_mem rate'); workers $(memory_load_worker_rates 2>/dev/null || printf 'unknown')"
sleep "$IDLE_SECONDS"
bwmon_trace_stop "$OUT_DIR/trace.txt" ||
    test_result_finish FAIL "$TESTNAME FAIL: the qcom_bwmon_update trace could not be read"
overruns=$BWMON_TRACE_OVERRUNS
bwmon_irq_lines "$DEVICES" | while read -r line; do log_info "[BWMON-IRQ] end $line"; done
log_info "Recorded $(grep -c 'qcom_bwmon_update:' "$OUT_DIR/trace.txt") qcom_bwmon_update event(s), $overruns dropped by the ring buffer"
while read -r dev _; do
    bwmon_update_events_by_phase "$OUT_DIR/trace.txt" "$dev" | while read -r line; do
        log_info "[BWMON-MEAS] $dev $line (last=meas/up/down kBps)"
    done
done <"$DEVICES"

# Events of a device that is not a bound monitor point to a stale name.
unknown=$(grep -o 'qcom_bwmon_update: name=[^ ]*' "$OUT_DIR/trace.txt" | sed 's/.*name=//' | sort -u |
    awk 'FNR == NR { d[$1] = 1; next } !($1 in d)' "$DEVICES" - | tr '\n' ' ')
[ -z "$unknown" ] || test_result_record FAIL "qcom_bwmon_update events name devices that are not bound monitors: $unknown"

while read -r dev _ node; do
    if ! bwmon_opp_peaks "$node" >"$OUT_DIR/opp-$dev.txt" || [ ! -s "$OUT_DIR/opp-$dev.txt" ]; then
        test_result_record FAIL "$dev has no readable opp-peak-kBps in the OPP table of $node"
        continue
    fi
    result=$(bwmon_update_events_check "$OUT_DIR/trace.txt" "$dev" "$OUT_DIR/opp-$dev.txt")
    rc=$?
    printf '%s\n' "$result" >"$OUT_DIR/check-$dev.txt"
    summary=$(printf '%s\n' "$result" | head -n 1)
    case "$rc" in
        0)
            test_result_record PASS "$dev voting decisions follow its OPP table in all events ($summary)"
            ;;
        1)
            printf '%s\n' "$result" | sed -n '2,6p' | while read -r line; do log_warn "$dev $line"; done
            test_result_record FAIL "$dev made voting decisions its OPP table does not allow ($summary): $(printf '%s\n' "$result" | sed -n 2p), see $OUT_DIR/check-$dev.txt"
            ;;
        2)
            if [ "$overruns" -gt 0 ]; then
                test_result_record SKIP "$dev has no qcom_bwmon_update event, but the ring buffer dropped $overruns events, rerun with less load"
            else
                test_result_record FAIL "$dev reported no qcom_bwmon_update event over ${IDLE_SECONDS}s idle, ${LOAD_SECONDS}s load and ${IDLE_SECONDS}s recovery, its interrupt never fired, check its count in /proc/interrupts"
            fi
            ;;
        *)
            test_result_record FAIL "$dev events could not be checked, see $OUT_DIR/check-$dev.txt"
            ;;
    esac
done <"$DEVICES"

interconnect_kernel_log_check "$LOG_MARK" "$OUT_DIR"
case $? in
    0) test_result_record PASS "Kernel log has no interconnect or qcom-bwmon errors during the test" ;;
    1) test_result_record FAIL "Kernel logged interconnect or qcom-bwmon errors during the test: $(head -n 2 "$OUT_DIR/kernel-faults.log" | tr '\n' ' '), see $OUT_DIR/kernel-faults.log" ;;
    *) log_warn "The kernel log is not readable, errors during the test were not checked" ;;
esac

test_result_finish
