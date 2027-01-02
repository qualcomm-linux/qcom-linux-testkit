#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure SCM call latency per call type from the qcom_scm tracepoints: the
# time from the first scm_smc_request of a call to its scm_smc_done, for the
# calls a download_mode write makes and the QSEECOM calls of an EFI variable
# read, as median, minimum and maximum. Goals apply only when given.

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

TESTNAME="QCOM_SCM_Call_Latency_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

SAMPLES=50
WARMUP=5
MAX_MEDIAN_US=""
DLOAD_ORIG=""

# usage
# Print the supported options.
usage() {
    cat <<USAGE
Usage: $0 [options]

  --samples N        Measured operations per path, 10 to 1000 (default $SAMPLES).
  --warmup N         Untraced operations before them, 0 to 100 (default $WARMUP).
  --max-median-us N  Optional goal: FAIL a call type whose median latency is
                     above N microseconds (default: not enforced).

The operations are download_mode writes of the current value, which never
change the download mode, and EFI variable reads where uefisecapp serves
efivarfs. Needs root.
USAGE
}

# parse_args <arguments...>
# Parse the command line into the option variables, FAIL on invalid input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --samples|--warmup|--max-median-us)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --samples) SAMPLES=$2 ;;
                    --warmup) WARMUP=$2 ;;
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

# cleanup
# Remove the trace instance and put download_mode back if it changed.
cleanup() {
    if ! qcom_scm_trace_teardown "$DLOAD_ORIG"; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}

parse_args "$@"
for spec in "samples:$SAMPLES:10:1000" "warmup:$WARMUP:0:100" "max-median-us:${MAX_MEDIAN_US:-0}:0:100000000"; do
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

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed cat mkdir rmdir head sort tr; then
    test_result_finish SKIP "Image-provided utilities for the SCM call latency KPI are unavailable (awk grep sed cat mkdir rmdir head sort tr)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
# Settle the wall clock once before the first measurement (RTC, then the
# kernel build time, then a running time sync); durations stay on the
# monotonic clock, since the wall clock can still step at NTP sync.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "SCM call latency KPI interrupted"' HUP INT TERM

# Room for every call of the measured operations in one per-CPU buffer.
qcom_scm_trace_setup "testkit-scm-kpi-$$" 4096
case $? in
    0) ;;
    2) test_result_finish SKIP "$QCOM_SCM_REASON" ;;
    *) test_result_finish FAIL "$QCOM_SCM_REASON" ;;
esac
DLOAD_ORIG=$(cat "$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null)
EXPECTED=$(qcom_scm_download_mode_calls "$QCOM_SCM_NODE" | tr '\n' ' ')
efivar_sel=0
EFIVAR=$(qcom_uefisecapp_efivar 2>/dev/null) || efivar_sel=$?
[ "$efivar_sel" -eq 2 ] && log_info "qcom_qseecom_uefisecapp is bound but efivarfs lists no variable, the QSEECOM path is not measured"

{
    printf 'kernel\t%s\n' "$(uname -r)"
    printf 'machine\t%s\n' "$(tr -d '\0' 2>/dev/null </proc/device-tree/model || printf 'unknown')"
    printf 'image\t%s\n' "$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d '"')"
    printf 'cpu0_governor\t%s\n' "$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || printf 'unknown')"
    printf 'trace_clock\t%s\n' "${QCOM_SCM_TRACE_CLOCK:-unknown}"
    printf 'workload\t%s untraced then %s traced sequential download_mode writes of %s (calls %s)%s, one process\n' \
        "$WARMUP" "$SAMPLES" "$DLOAD_ORIG" "$EXPECTED$([ -e "$QCOM_SCM_NODE/qcom,dload-mode" ] || printf '+01:10 when offered ')" "${EFIVAR:+ and as many reads of $EFIVAR}"
} >"$OUT_DIR/provenance.tsv"
while IFS="$(printf '\t')" read -r k v; do
    log_info "[provenance] $k: $v"
done <"$OUT_DIR/provenance.tsv"
[ "$QCOM_SCM_TRACE_CLOCK" = mono ] ||
    log_warn "The mono trace clock is not available (using '${QCOM_SCM_TRACE_CLOCK:-unknown}'), a call that migrates between CPUs can be timed with per-CPU clock skew"
log_info "Latency is the trace timestamp difference between the first scm_smc_request and the scm_smc_done of each call, including tracepoint overhead but not the wait for the qcom_scm call lock"

: >"$OUT_DIR/ops.log"
# The operations, as commands that can be run again by hand.
log_info "[CMD] warm-up, $WARMUP times: $(qcom_scm_download_mode_rewrite_cmd)${EFIVAR:+; cat $EFIVAR > /dev/null}"
log_info "[CMD] echo > $QCOM_SCM_TRACE_INSTANCE/trace; echo 1 > $QCOM_SCM_TRACE_INSTANCE/tracing_on"
log_info "[CMD] $SAMPLES times: $(qcom_scm_download_mode_rewrite_cmd)"
[ -z "$EFIVAR" ] || log_info "[CMD] $SAMPLES times: cat $EFIVAR > /dev/null"
log_info "[CMD] echo 0 > $QCOM_SCM_TRACE_INSTANCE/tracing_on; cat $QCOM_SCM_TRACE_INSTANCE/trace"
LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
n=0
while [ "$n" -lt "$WARMUP" ]; do
    qcom_scm_download_mode_rewrite >/dev/null || echo "warm-up write $n failed with rc $?" >>"$OUT_DIR/ops.log"
    [ -z "$EFIVAR" ] || cat "$EFIVAR" >/dev/null 2>&1 || echo "warm-up read $n of $EFIVAR failed" >>"$OUT_DIR/ops.log"
    n=$((n + 1))
done
: >"$QCOM_SCM_TRACE_INSTANCE/trace"
printf '1\n' >"$QCOM_SCM_TRACE_INSTANCE/tracing_on"
n=0
while [ "$n" -lt "$SAMPLES" ]; do
    qcom_scm_download_mode_rewrite >/dev/null || echo "write $n failed with rc $?" >>"$OUT_DIR/ops.log"
    n=$((n + 1))
done
n=0
while [ -n "$EFIVAR" ] && [ "$n" -lt "$SAMPLES" ]; do
    cat "$EFIVAR" >/dev/null 2>&1 || echo "read $n of $EFIVAR failed" >>"$OUT_DIR/ops.log"
    n=$((n + 1))
done
printf '0\n' >"$QCOM_SCM_TRACE_INSTANCE/tracing_on"
cat "$QCOM_SCM_TRACE_INSTANCE/trace" >"$OUT_DIR/trace.txt" 2>/dev/null || true
overruns=$(tracefs_instance_overruns "$QCOM_SCM_TRACE_INSTANCE" 2>/dev/null || printf '0\n')
qcom_scm_trace_calls "$OUT_DIR/trace.txt" >"$OUT_DIR/calls.txt"
qcom_scm_trace_latencies "$OUT_DIR/trace.txt" >"$OUT_DIR/latencies.txt"
log_info "[TRACE] $(grep -c . "$OUT_DIR/trace.txt") trace lines, $(grep -c '^CALL ' "$OUT_DIR/calls.txt") completed calls, overruns=${overruns:-0}"
log_file_with_label ops "$OUT_DIR/ops.log" 20
qcom_scm_call_counts "$OUT_DIR/calls.txt" >"$OUT_DIR/call-counts.txt"
log_file_with_label call-counts "$OUT_DIR/call-counts.txt" 40
grep -v '^CALL ' "$OUT_DIR/calls.txt" >"$OUT_DIR/calls-other.txt"
log_file_with_label calls-other "$OUT_DIR/calls-other.txt" 20
# The calls this test makes: SIP (owner 2) download mode calls and, with an EFI
# variable, every QSEECOM (owner 48) call. Other kernel users trace into the
# same window (a remoteproc stop or restart makes PAS calls); their calls are
# logged, not judged.
OWN_KEYS=$(qcom_scm_download_mode_keys "$QCOM_SCM_NODE" "${EFIVAR:+qseecom}")
# shellcheck disable=SC2086 # OWN_KEYS is a list of keys.
qcom_scm_calls_filter match "$OUT_DIR/calls.txt" $OWN_KEYS >"$OUT_DIR/calls-own.txt"
# shellcheck disable=SC2086 # OWN_KEYS is a list of keys.
qcom_scm_calls_filter other "$OUT_DIR/calls.txt" $OWN_KEYS >"$OUT_DIR/calls-foreign.txt"
log_info "Calls judged: $OWN_KEYS; $(grep -c . "$OUT_DIR/calls-foreign.txt") call record(s) of other SCM users in the window are logged only"
log_file_with_label calls-foreign "$OUT_DIR/calls-foreign.txt" 20
awk '$1 == "CALL" && ($6 != 0 || $7 != "0")' "$OUT_DIR/calls.txt" >"$OUT_DIR/calls-failed.txt"
log_file_with_label calls-failed "$OUT_DIR/calls-failed.txt" 20
# The 20 slowest calls: owner svc:cmd latency-us cpu.
sort -k3,3nr "$OUT_DIR/latencies.txt" 2>/dev/null | head -n 20 >"$OUT_DIR/latencies-slowest.txt"
log_file_with_label slowest-calls "$OUT_DIR/latencies-slowest.txt" 20

# Kernel log of the measurement: a fault block in the SCM call path
# invalidates it; counted qcom_scm error lines are printed and judged by
# QCOM_SCM_Call_Stability_Validation, because a kernel that cannot apply the
# download mode still makes and completes the calls timed here.
KLOG_PROBLEM=""
if [ -z "$LOG_MARK" ]; then
    KLOG_PROBLEM="No kernel log window could be started (kernel_log_mark: dmesg missing or unreadable), so faults during the measurement were not checked"
elif ! kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    KLOG_PROBLEM="The kernel log of the measurement could not be read (kernel_log_since after mark $LOG_MARK), so faults were not checked"
elif ! qcom_scm_kernel_log_scan "$OUT_DIR/kernel-during-test.log" "$OUT_DIR" "${KERNEL_LOG_SINCE_STATUS:-unknown}, after mark $LOG_MARK" "the SCM call path"; then
    KLOG_PROBLEM="The kernel log of the measurement could not be scanned ($OUT_DIR/kernel-during-test.log unreadable)"
else
    log_info "[kernel-scan] verdict use: faults_counted fails this KPI; the $QCOM_SCM_KLOG_ERRORS counted qcom_scm error line(s) are reported only (QCOM_SCM_Call_Stability_Validation fails on them)"
    [ "$QCOM_SCM_KLOG_FAULTS" -eq 0 ] ||
        KLOG_PROBLEM="The kernel faulted in the SCM call path during the measurement ($QCOM_SCM_KLOG_FAULTS fault header line(s)), first: $QCOM_SCM_KLOG_FIRST_FAULT (KERNEL-FAULT lines above)"
    tail -n 20 "$OUT_DIR/kernel-during-test.log" >"$OUT_DIR/kernel-tail.log" 2>/dev/null || true
    log_file_with_label_escaped kernel-tail "$OUT_DIR/kernel-tail.log" 20
fi

if [ -s "$OUT_DIR/ops.log" ]; then
    test_result_finish FAIL "SCM-backed operations failed: $(head -n 1 "$OUT_DIR/ops.log") (ops lines above)"
fi
if [ "${overruns:-0}" -gt 0 ]; then
    test_result_finish FAIL "The trace instance dropped $overruns events, so the latency record is incomplete; lower --samples"
fi
[ -z "$KLOG_PROBLEM" ] || test_result_finish FAIL "$KLOG_PROBLEM"
if grep -q '^PENDING ' "$OUT_DIR/calls-own.txt"; then
    test_result_finish FAIL "$(grep -c '^PENDING ' "$OUT_DIR/calls-own.txt") SCM call(s) of this test never completed, first: $(grep -m 1 '^PENDING ' "$OUT_DIR/calls-own.txt") (calls-other lines above)"
fi
# The traced ret is the kernel's call result before the firmware result is
# applied (scm_smc_done is traced before qcom_scm_remap_error() of a0), so a
# call the firmware rejected shows ret 0 and a nonzero status; judge both,
# and time only calls that succeeded.
bad=$(awk '$1 == "CALL" && ($6 != 0 || $7 != "0") { print $4 "/" $5 " ret " $6 " status " $7; exit }' "$OUT_DIR/calls-own.txt")
[ -z "$bad" ] || test_result_finish FAIL "An SCM call of this test failed during the measurement, first: $bad (calls-failed lines above)"

printf 'owner\tcall\tunit\tsamples\tmedian\tmin\tmax\n' >"$OUT_DIR/kpi.tsv"
kinds=$(awk '{ print $1 "/" $2 }' "$OUT_DIR/latencies.txt" | sort -u | tr '\n' ' ')
for kind in $kinds; do
    owner=${kind%/*}
    call=${kind#*/}
    awk -v o="$owner" -v c="$call" '$1 == o && $2 == c { print $3 }' "$OUT_DIR/latencies.txt" >"$OUT_DIR/lat-$owner-${call%:*}-${call#*:}.txt"
    summary=$(numeric_sample_summary "$OUT_DIR/lat-$owner-${call%:*}-${call#*:}.txt") || continue
    # shellcheck disable=SC2086 # Four numeric words.
    set -- $summary
    printf '%s\t%s\tus\t%s\t%s\t%s\t%s\n' "$owner" "$call" "$1" "$2" "$3" "$4" >>"$OUT_DIR/kpi.tsv"
    log_info "[latency-us $owner/$call] $(head -n 100 "$OUT_DIR/lat-$owner-${call%:*}-${call#*:}.txt" | tr '\n' ' ')$([ "$1" -gt 100 ] && printf '... (%s samples, first 100 shown)' "$1")"
done
while IFS= read -r line; do
    log_info "[kpi.tsv] $line"
done <"$OUT_DIR/kpi.tsv"

measured=""
for fnid in $EXPECTED; do
    row=$(awk -v c="$fnid" '$1 == 2 && $2 == c { print; exit }' "$OUT_DIR/kpi.tsv")
    cnt=$(printf '%s\n' "$row" | awk '{ print $4 + 0 }')
    if [ "$cnt" -lt "$SAMPLES" ]; then
        test_result_record FAIL "Only $cnt latencies of SCM call $fnid were measured for $SAMPLES download_mode writes ($(grep " $fnid " "$OUT_DIR/call-counts.txt" | tr '\n' ' ')completed calls in the trace, call-counts lines above)"
    else
        measured="$measured $fnid median $(printf '%s\n' "$row" | awk '{ print $5 }') us;"
    fi
done
if [ -n "$EFIVAR" ]; then
    qn=$(awk '$1 == 48' "$OUT_DIR/latencies.txt" | grep -c .)
    if [ "$qn" -lt "$SAMPLES" ]; then
        test_result_record FAIL "Only $qn QSEECOM SCM call latencies were measured for $SAMPLES EFI variable reads ($(awk '$1 == 48' "$OUT_DIR/call-counts.txt" | tr '\n' ' ')call-counts lines above)"
    else
        measured="$measured QSEECOM $(awk '$1 == 48 { printf "%s%s median %s us", sep, $2, $5; sep = ", " }' "$OUT_DIR/kpi.tsv");"
    fi
fi
[ -z "$measured" ] || test_result_record PASS "SCM call latency over $SAMPLES operations per path:${measured%;}"

if [ -n "$MAX_MEDIAN_US" ]; then
    while IFS="$(printf '\t')" read -r owner call _unit cnt med _min _max; do
        [ "$owner" = owner ] && continue
        case " $OWN_KEYS " in
            *" $owner/$call "* | *" $owner/any "*) ;;
            *) continue ;;
        esac
        if awk -v m="$med" -v l="$MAX_MEDIAN_US" 'BEGIN { exit !(m > l) }'; then
            test_result_record FAIL "Median latency of SCM call $owner/$call is $med us, above the goal of $MAX_MEDIAN_US us ($cnt samples)"
        fi
    done <"$OUT_DIR/kpi.tsv"
fi
if [ "$(cat "$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null)" != "$DLOAD_ORIG" ]; then
    test_result_record FAIL "download_mode changed from '$DLOAD_ORIG' to '$(cat "$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null)' although every write used its own value"
fi

test_result_finish
