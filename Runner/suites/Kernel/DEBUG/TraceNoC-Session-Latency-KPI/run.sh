#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# KPI of a TraceNoC trace session: kernel time to start and stop one TPDM to
# TraceNoC route from sysfs. A session is four writes: enable_sink=1 on the
# sink, enable_source=1 on the TPDM (the kernel builds and enables the path
# through the TraceNoC), enable_source=0 and enable_sink=0. The writes and the
# state reads are shell builtins. Each sample times a batch of sessions between
# two clock reads, so the clock-read cost is spread over the batch, then times
# one more session write by write for an informational per-step breakdown.
# Validated on the debug build (distro=debug), like the other TraceNoC suites.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/coresight_common.sh"

TESTNAME="TraceNoC-Session-Latency-KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"

SAMPLES=10
WARMUP=1
BATCH=10
TPDM_SEL=""
MAX_CYCLE_US=""

usage() {
    cat <<EOF
Usage: $0 [options]

KPI: microseconds to start and stop one TPDM to TraceNoC trace
session from sysfs (sink enable, source enable, source disable, sink disable).

  --samples N         Measured samples (default $SAMPLES)
  --warmup N          Samples run first and not counted (default $WARMUP)
  --batch N           Sessions timed together in one sample (default $BATCH)
  --tpdm NAME         Route of this TPDM, by CoreSight device (tpdm23) or
                      device-tree node (tpdm@111a6000). Default: the first
                      route with a readable sink.
  --max-cycle-us US   Optional goal: FAIL when the median session (start and
                      stop) exceeds US microseconds
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples|--warmup|--batch|--tpdm|--max-cycle-us)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --samples) SAMPLES=$2 ;;
                --warmup) WARMUP=$2 ;;
                --batch) BATCH=$2 ;;
                --tpdm) TPDM_SEL=$2 ;;
                --max-cycle-us) MAX_CYCLE_US=$2 ;;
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
case "$SAMPLES" in ''|*[!0-9]*|0) test_result_finish FAIL "--samples must be a positive integer, got '$SAMPLES'" ;; esac
case "$WARMUP" in ''|*[!0-9]*) test_result_finish FAIL "--warmup must be a non-negative integer, got '$WARMUP'" ;; esac
case "$BATCH" in ''|*[!0-9]*|0) test_result_finish FAIL "--batch must be a positive integer, got '$BATCH'" ;; esac
[ "$BATCH" -le 100 ] || test_result_finish FAIL "--batch is limited to 100 sessions per sample, got $BATCH"
case "$MAX_CYCLE_US" in
    *[!0-9]*) test_result_finish FAIL "--max-cycle-us takes whole microseconds, got '$MAX_CYCLE_US'" ;;
esac
case "$TPDM_SEL" in
    *[!A-Za-z0-9@,._-]*) test_result_finish FAIL "--tpdm must be a CoreSight device or DT node name, got '$TPDM_SEL'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sort grep date; then
    test_result_finish SKIP "Image-provided utilities for the TraceNoC KPI are unavailable (awk sort grep date)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

TNOC_LOADED=0
SRC=""
SINK=""
SRC_ON=0
SINK_ON=0
TOUCHED=0
# Disable what this test enabled and, once it wrote the flags, read both back.
# Returns 1 when the source or the sink still reads enabled, so the shared
# finalization records that the test-owned state was not restored. A route
# found in use by other tracing is never written, so it is not read here.
cleanup() {
    cu_rc=0
    if [ "$SRC_ON" -eq 1 ]; then
        { printf '0\n' >"$CS_ROOT/$SRC/enable_source"; } 2>/dev/null ||
            log_warn "Could not disable $SRC on exit"
        SRC_ON=0
    fi
    if [ "$SINK_ON" -eq 1 ]; then
        { printf '0\n' >"$SINK/enable_sink"; } 2>/dev/null ||
            log_warn "Could not disable ${SINK##*/} on exit"
        SINK_ON=0
    fi
    if [ "$TOUCHED" -eq 1 ]; then
        TOUCHED=0
        for cu_flag in "$CS_ROOT/$SRC/enable_source" "$SINK/enable_sink"; do
            cu_val=unreadable
            [ -r "$cu_flag" ] && read -r cu_val <"$cu_flag"
            if [ "$cu_val" != 0 ]; then
                log_fail "$cu_flag reads $cu_val after cleanup, expected 0"
                cu_rc=1
            fi
        done
    fi
    if [ "$TNOC_LOADED" -eq 1 ]; then
        TNOC_LOADED=0
        modprobe -r coresight-tnoc >/dev/null 2>&1 ||
            log_warn "The coresight-tnoc module loaded by this test is still in use"
    fi
    return "$cu_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "TraceNoC session KPI interrupted, inspect $OUT_DIR"' HUP INT TERM

if ! dt_list_compatible_nodes '(^|[[:space:]])qcom,coresight-i?tnoc([[:space:]]|$)' regex >"$OUT_DIR/tnoc-dt-nodes.txt"; then
    test_result_finish SKIP "The runtime device tree has no enabled qcom,coresight-tnoc or qcom,coresight-itnoc node, this SoC has no TraceNoC"
fi
[ -d "$CS_ROOT" ] ||
    test_result_finish FAIL "TraceNoC DT nodes exist but $CS_ROOT is missing, CoreSight is not enabled in this kernel"
tnoc_devs=""
for dev in "$CS_ROOT"/traceNoc*; do
    [ -e "$dev" ] && tnoc_devs="$tnoc_devs ${dev##*/}"
done
if [ -z "$tnoc_devs" ] && modprobe coresight-tnoc >/dev/null 2>&1; then
    TNOC_LOADED=1
    for dev in "$CS_ROOT"/traceNoc*; do
        [ -e "$dev" ] && tnoc_devs="$tnoc_devs ${dev##*/}"
    done
fi
[ -n "$tnoc_devs" ] ||
    test_result_finish FAIL "The device tree has TraceNoC nodes ($(tr '\n' ' ' <"$OUT_DIR/tnoc-dt-nodes.txt")) but no TraceNoC CoreSight device is registered, see TraceNoC-TPDM-Trace-Capture"
coresight_tpdm_tnoc_routes "$CS_ROOT" "$tnoc_devs" >"$OUT_DIR/routes.txt"
[ -s "$OUT_DIR/routes.txt" ] ||
    test_result_finish SKIP "No TPDM with an integration_test control is connected to a TraceNoC input ($tnoc_devs), no route to time"
log_file_with_label "routes (tpdm tracenoc dt-node)" "$OUT_DIR/routes.txt" 40
if [ -n "$TPDM_SEL" ]; then
    awk -v want="$TPDM_SEL" '$1 == want || $3 == want' "$OUT_DIR/routes.txt" >"$OUT_DIR/selected.txt"
    [ -s "$OUT_DIR/selected.txt" ] ||
        test_result_finish FAIL "--tpdm $TPDM_SEL is not a TPDM feeding a TraceNoC, choose one of: $(awk '{ printf "%s(%s) ", $1, $3 }' "$OUT_DIR/routes.txt")"
else
    cp "$OUT_DIR/routes.txt" "$OUT_DIR/selected.txt"
fi
while read -r src tnoc _; do
    if sink=$(coresight_find_sink "$CS_ROOT/$tnoc" /dev ""); then
        SRC=$src
        TNOC=$tnoc
        SINK=$sink
        break
    fi
done <"$OUT_DIR/selected.txt"
[ -n "$SRC" ] || test_result_finish SKIP "No TPDM to TraceNoC route reaches a readable trace sink"
for flag in "$CS_ROOT/$SRC/enable_source" "$SINK/enable_sink"; do
    val=unreadable
    [ -r "$flag" ] && read -r val <"$flag"
    [ "$val" = 0 ] ||
        test_result_finish SKIP "The route $SRC -> $TNOC -> ${SINK##*/} is in use by other tracing ($flag=$val), leave existing sessions untouched"
done
[ "$(clock_ns_resolution)" = ns ] ||
    test_result_finish SKIP "get_clock_ns has no nanosecond source on this image (clock_ns_resolution=$(clock_ns_resolution)), a 10 ms clock cannot time a sysfs write"
# Set a sane clock and let time sync settle before the first sample. A step
# that still lands in a sample is caught against /proc/uptime and discarded.
ensure_reasonable_clock || log_warn "System clock still looks invalid; log timestamps may be wrong"
wait_for_time_sync || log_warn "System clock is not synchronized after the bounded wait; samples spanning a clock step are discarded"
log_info "Route $SRC -> $TNOC -> ${SINK##*/}; warmup=$WARMUP samples=$SAMPLES batch=$BATCH sessions/sample; goal: cycle=${MAX_CYCLE_US:-none}us; clock: get_clock_ns (ns), clock steps checked against /proc/uptime"

# Builtin write of one enable flag. The errno text is appended to write.err
# through descriptor 7, opened once, so a write opens no other file.
exec 7>"$OUT_DIR/write.err" || test_result_finish FAIL "Cannot create $OUT_DIR/write.err"
write_flag() {
    { printf '%s\n' "$2" >"$1"; } 2>&7
}
# The errno text of the last rejected write. The file stays empty until the
# first rejection, and every rejection ends the measurement, so its last line
# belongs to that rejection. BusyBox ash prints nothing for a failed builtin
# write, which is said instead of an empty reason.
write_err_text() {
    wet_line=$(tail -n 1 "$OUT_DIR/write.err" 2>/dev/null)
    printf '%s\n' "${wet_line:-(the shell gave no errno text)}"
}
# One session with builtin writes and reads. Sets SESSION_ERR and returns 1
# when a write is rejected or a flag does not read back as written.
session_cycle() {
    SESSION_ERR=""
    write_flag "$SINK/enable_sink" 1 || { SESSION_ERR="enable_sink=1 on ${SINK##*/} rejected: $(write_err_text)"; return 1; }
    SINK_ON=1
    write_flag "$CS_ROOT/$SRC/enable_source" 1 || { SESSION_ERR="enable_source=1 on $SRC (path through $TNOC to ${SINK##*/}) rejected: $(write_err_text)"; return 1; }
    SRC_ON=1
    read -r sc_src <"$CS_ROOT/$SRC/enable_source" || sc_src=unreadable
    write_flag "$CS_ROOT/$SRC/enable_source" 0 || { SESSION_ERR="enable_source=0 on $SRC rejected: $(write_err_text)"; return 1; }
    SRC_ON=0
    read -r sc_off <"$CS_ROOT/$SRC/enable_source" || sc_off=unreadable
    write_flag "$SINK/enable_sink" 0 || { SESSION_ERR="enable_sink=0 on ${SINK##*/} rejected: $(write_err_text)"; return 1; }
    SINK_ON=0
    read -r sc_sink <"$SINK/enable_sink" || sc_sink=unreadable
    if [ "$sc_src" != 1 ] || [ "$sc_off" != 0 ] || [ "$sc_sink" != 0 ]; then
        SESSION_ERR="$SRC enable_source read $sc_src while enabled (expected 1) and $sc_off after disable (expected 0), ${SINK##*/} enable_sink read $sc_sink after disable (expected 0)"
        return 1
    fi
    return 0
}

LOG_MARK=$(kernel_log_mark || printf '0\n')
TOUCHED=1
printf 'sample\tkind\tclock_ns\tbatch_ns\tsink_enable_ns\tsource_enable_ns\tsource_disable_ns\tsink_disable_ns\n' >"$OUT_DIR/samples.tsv"
TOTAL=$((SAMPLES + WARMUP))
LIMIT=$((TOTAL + 5))
i=1
n_kept=0
n_step=0
n_short=0
failed=0
while [ "$n_kept" -lt "$TOTAL" ]; do
    if [ "$i" -gt "$LIMIT" ]; then
        if [ "$n_short" -gt "$n_step" ]; then
            test_result_finish FAIL "More than 5 samples discarded ($n_short with a batch of $BATCH sessions shorter than one clock read, $n_step with a wall clock step): clock-read jitter exceeds the batch, raise --batch"
        fi
        test_result_finish FAIL "More than 5 samples discarded ($n_step with a wall clock step, $n_short with a batch shorter than one clock read), no stable timing possible"
    fi
    kind=sample
    [ "$n_kept" -ge "$WARMUP" ] || kind=warmup
    read -r up0 _ </proc/uptime
    c0=$(get_clock_ns)
    c1=$(get_clock_ns)
    b0=$(get_clock_ns)
    k=0
    while [ "$k" -lt "$BATCH" ]; do
        session_cycle || break
        k=$((k + 1))
    done
    b1=$(get_clock_ns)
    if [ -n "$SESSION_ERR" ]; then
        test_result_record FAIL "Sample $i, session $((k + 1)) of the batch: $SESSION_ERR"
        failed=1
        break
    fi
    # Breakdown: one more session, clock read around every write.
    bd_err=""
    SINK_ON=1
    t0=$(get_clock_ns)
    write_flag "$SINK/enable_sink" 1 || bd_err="enable_sink=1"
    t1=$(get_clock_ns)
    SRC_ON=1
    write_flag "$CS_ROOT/$SRC/enable_source" 1 || bd_err="$bd_err enable_source=1"
    t2=$(get_clock_ns)
    write_flag "$CS_ROOT/$SRC/enable_source" 0 || bd_err="$bd_err enable_source=0"
    t3=$(get_clock_ns)
    write_flag "$SINK/enable_sink" 0 || bd_err="$bd_err enable_sink=0"
    t4=$(get_clock_ns)
    read -r up1 _ </proc/uptime
    [ -n "$bd_err" ] || { SRC_ON=0; SINK_ON=0; }
    if [ -n "$bd_err" ]; then
        test_result_record FAIL "Sample $i, breakdown session: rejected write(s):$bd_err ($SRC, ${SINK##*/}): $(write_err_text)"
        failed=1
        break
    fi
    # A negative interval is a backward step of the wall clock.
    if [ "$c1" -lt "$c0" ] || [ "$b1" -lt "$b0" ] || [ "$t1" -lt "$t0" ] || [ "$t2" -lt "$t1" ] ||
       [ "$t3" -lt "$t2" ] || [ "$t4" -lt "$t3" ]; then
        log_warn "Sample $i discarded: an interval ran backwards (the wall clock stepped back)"
        n_step=$((n_step + 1))
        i=$((i + 1))
        continue
    fi
    # /proc/uptime has 10 ms steps, and up0 and up1 are read about one clock
    # read outside c0 and t4, so the two lengths differ by up to that much.
    # The tolerance adds 50 ms of scheduling margin; a time service slews
    # offsets that small and steps only larger ones, so a step still shows.
    tol_ns=$((50000000 + 2 * (c1 - c0)))
    if ! clock_ns_interval "$c0" "$t4" "$up0" "$up1" "$tol_ns" >/dev/null; then
        log_warn "Sample $i discarded: get_clock_ns and /proc/uptime disagree on its length by more than ${tol_ns}ns (the wall clock stepped)"
        n_step=$((n_step + 1))
        i=$((i + 1))
        continue
    fi
    # The clock-read cost is subtracted from the batch, so a batch shorter
    # than one clock read leaves nothing to measure: jitter, not a step.
    if [ $((b1 - b0)) -lt $((c1 - c0)) ]; then
        log_warn "Sample $i discarded: batch of $BATCH sessions ($((b1 - b0))ns) shorter than one clock read ($((c1 - c0))ns): clock-read jitter exceeds the batch, raise --batch"
        n_short=$((n_short + 1))
        i=$((i + 1))
        continue
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "$kind" "$((c1 - c0))" "$((b1 - b0))" \
        "$((t1 - t0))" "$((t2 - t1))" "$((t3 - t2))" "$((t4 - t3))" >>"$OUT_DIR/samples.tsv"
    n_kept=$((n_kept + 1))
    i=$((i + 1))
done

log_file_with_label "samples (ns; clock_ns is one clock read, batch_ns covers $BATCH sessions, the four step columns time one session)" "$OUT_DIR/samples.tsv" 200
if [ "$failed" -eq 0 ]; then
    # cycle = (batch - one clock read) / BATCH, never negative (checked in the
    # loop); each breakdown step = interval - one clock read, shown as 0 when
    # the clock-read jitter is larger than the step.
    awk -F '\t' -v d="$OUT_DIR" -v b="$BATCH" '
        function pos(v) { return v < 0 ? 0 : v }
        $2 == "sample" {
            o = $3
            printf "%.1f\n", ($4 - o) / b / 1000 >(d "/cycle_us.txt")
            printf "%.1f\n", o / 1000 >(d "/clock_us.txt")
            printf "%.1f\n", pos($5 - o) / 1000 >(d "/sink_enable_us.txt")
            printf "%.1f\n", pos($6 - o) / 1000 >(d "/source_enable_us.txt")
            printf "%.1f\n", pos($7 - o) / 1000 >(d "/source_disable_us.txt")
            printf "%.1f\n", pos($8 - o) / 1000 >(d "/sink_disable_us.txt")
        }' "$OUT_DIR/samples.tsv"
    if ! cycle=$(numeric_min_median_max "$OUT_DIR/cycle_us.txt"); then
        test_result_record FAIL "No valid sample was collected, see the samples above"
    else
        log_info "clock read cost us (count min median max): $(numeric_min_median_max "$OUT_DIR/clock_us.txt")"
        for step in sink_enable source_enable source_disable sink_disable; do
            log_info "step $step, one session per sample, us (count min median max, clock read removed; informational only, dominated by clock-read jitter): $(numeric_min_median_max "$OUT_DIR/${step}_us.txt")"
        done
        # shellcheck disable=SC2086 # Split the four fields of the summary.
        set -- $cycle
        test_result_record PASS "TraceNoC session (start and stop) $SRC -> $TNOC -> ${SINK##*/} over $1 samples of $BATCH sessions: median=${3}us min=${2}us max=${4}us"
        if [ -n "$MAX_CYCLE_US" ] &&
           [ "$(awk -v m="$3" -v g="$MAX_CYCLE_US" 'BEGIN { print (m > g) ? 1 : 0 }')" -eq 1 ]; then
            test_result_record FAIL "Median session ${3}us exceeds goal --max-cycle-us $MAX_CYCLE_US"
        fi
    fi
fi
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" ""; then
        log_file_with_label "kernel-fault" "$OUT_DIR/kernel-faults.log" 40
        test_result_record FAIL "Kernel logged CoreSight errors during the sessions: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    elif [ "$failed" -ne 0 ]; then
        log_file_with_label "kernel log during the sessions" "$OUT_DIR/kernel-during-test.log" 40
    fi
else
    log_warn "Kernel log is unavailable, driver messages were not checked"
fi
test_result_finish
