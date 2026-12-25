#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate each TMC-ETR of a two-ETR system one at a time: enable_sink
# toggles with readback, a buffer_size write with readback, and a single CPU
# trace source routed into that ETR must deliver its own trace ID with an
# alignment synchronization packet. The capture uses the full buffer_size and
# its oldest and newest --decode-bytes are decoded, which bounds the run time. Concurrent
# use is covered by CoreSight-Dual-ETR-Concurrency.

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
. "$TOOLS/coresight_common.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_coresight_dual_etr.sh"

TESTNAME="CoreSight-Dual-ETR-Sink-Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="${CS_ROOT:-/sys/bus/coresight/devices}"
DEV_ROOT="${DEV_ROOT:-/dev}"
ITERATIONS=20
BUFFER_SIZE=0x1000000
DECODE_BYTES=0x100000
TIME_BUDGET=840

usage() {
    cat <<EOT
Usage: $0 [options]

  --iterations N       enable_sink 1/0 cycles per ETR (default $ITERATIONS)
  --buffer-size BYTES  buffer_size written to each ETR and used for its
                       capture, restored afterwards (default $BUFFER_SIZE)
  --decode-bytes BYTES decode only the oldest and the newest BYTES of each
                       capture, a multiple of 16, 0 for the whole capture
                       (default $DECODE_BYTES)
  --time-budget S      do not start an ETR that could end past S seconds
                       of run time, so the verdict is always published
                       (default $TIME_BUDGET)
EOT
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--buffer-size|--decode-bytes|--time-budget)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --buffer-size) BUFFER_SIZE=$2 ;;
                --decode-bytes) DECODE_BYTES=$2 ;;
                --time-budget) TIME_BUDGET=$2 ;;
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
START_S=$(get_monotonic_seconds)
for spec in "iterations:$ITERATIONS" "time-budget:$TIME_BUDGET"; do
    case "${spec#*:}" in
        ''|*[!0-9]*|0) test_result_finish FAIL "--${spec%%:*} must be a positive number, got '${spec#*:}'" ;;
    esac
done
for spec in "buffer-size:$BUFFER_SIZE" "decode-bytes:$DECODE_BYTES"; do
    val=${spec#*:}
    case "$val" in
        0x*|0X*)
            case "${val#0[xX]}" in
                ''|*[!0-9a-fA-F]*) test_result_finish FAIL "--${spec%%:*} must be a decimal or 0x hex byte count, got '$val'" ;;
            esac
            ;;
        ''|*[!0-9]*) test_result_finish FAIL "--${spec%%:*} must be a decimal or 0x hex byte count, got '$val'" ;;
    esac
done
DECODE_BYTES=$((DECODE_BYTES))
[ $((DECODE_BYTES % 16)) -eq 0 ] ||
    test_result_finish FAIL "--decode-bytes $DECODE_BYTES must be a multiple of the 16-byte formatter frame"
PAGE_SIZE=$(getconf PAGESIZE 2>/dev/null || printf '4096\n')
if [ $((BUFFER_SIZE)) -le 0 ] || [ $((BUFFER_SIZE % PAGE_SIZE)) -ne 0 ]; then
    test_result_finish FAIL "--buffer-size $BUFFER_SIZE must be a positive multiple of the $PAGE_SIZE-byte page size"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat readlink taskset wc sort cut; then
    test_result_finish SKIP "Image-provided utilities for CoreSight validation are unavailable (awk od cat readlink taskset wc sort cut)"
fi
if [ ! -d "$CS_ROOT" ]; then
    reason=$(coresight_bus_absent_reason)
    case $? in
        1) test_result_finish FAIL "$reason" ;;
        *) test_result_finish SKIP "$reason" ;;
    esac
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "Enabling CoreSight sources needs root"
# Seed the wall clock once, before the evidence directory is named, so the
# console and evidence timestamps are usable (LAVA boards boot at 1970 or at
# the build date); durations stay monotonic.
ensure_reasonable_clock ||
    log_warn "System clock still looks invalid after seeding from the RTC and the kernel build time: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
wait_for_time_sync ||
    log_info "Clock not synchronized within the wait (no time source, or still syncing), wall-clock timestamps may still step"
log_info "Clock: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
# Log every CoreSight sysfs write with its status and readback (coresight_write).
# shellcheck disable=SC2034 # Read by coresight_write in coresight_common.sh.
CORESIGHT_WRITE_LOG=1

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Selection: iterations=$ITERATIONS buffer-size=$BUFFER_SIZE decode-bytes=$DECODE_BYTES time-budget=${TIME_BUDGET}s"
ETR_RESTORE="$OUT_DIR/etr-restore.txt"
: >"$ETR_RESTORE" || test_result_finish FAIL "Cannot write $ETR_RESTORE"
CURRENT_SINK=""

cleanup() {
    cleanup_rc=0
    if [ -n "$CURRENT_SINK" ] && [ "$(cat "$CS_ROOT/$CURRENT_SINK/enable_sink" 2>/dev/null)" = 1 ]; then
        printf '0\n' >"$CS_ROOT/$CURRENT_SINK/enable_sink" 2>/dev/null || {
            log_fail "Could not disable sink $CURRENT_SINK"
            cleanup_rc=1
        }
    fi
    if ! coresight_etr_restore_buffers "$ETR_RESTORE"; then
        log_fail "Could not restore the ETR buffer settings recorded in $ETR_RESTORE"
        cleanup_rc=1
    fi
    if [ "${CORESIGHT_CTCU_LOADED:-0}" = 1 ]; then
        coresight_ctcu_release
    fi
    if [ "$cleanup_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Dual-ETR sink validation interrupted, inspect $OUT_DIR"' HUP INT TERM

LOG_MARK=$(kernel_log_mark || printf '0\n')
ETRS=$(dual_etr_list "$CS_ROOT" "$DEV_ROOT" | tr '\n' ' ')
# shellcheck disable=SC2086 # Space-separated names.
set -- $ETRS
if [ "$#" -lt 2 ]; then
    all=$(for d in "$CS_ROOT"/*; do [ -r "$d/enable_sink" ] && printf '%s ' "${d##*/}"; done)
    test_result_finish SKIP "Fewer than two TMC-ETRs with a character device (ETRs: ${ETRS:-none}; all sinks: ${all:-none}), two ETRs are needed"
fi
log_info "ETRs found: $ETRS"
# The TMC control unit filters the trace IDs each ETR accepts, without it an
# ETR capture holds no source data.
coresight_ctcu_prepare "$CS_ROOT" >"$OUT_DIR/ctcu.txt"
log_info "$(cat "$OUT_DIR/ctcu.txt")"
coresight_cpu_sources "$CS_ROOT" >"$OUT_DIR/cpu-sources.txt"
CPUS=$(awk '{ printf "%s ", $1 }' "$OUT_DIR/cpu-sources.txt")
coresight_idle_hold_all "$OUT_DIR/cpuidle-restore.txt"
[ "$?" -ne 1 ] || test_result_finish FAIL "Could not hold every online CPU out of power-down idle"

# The longest ETR so far, so an ETR that could overrun the budget is not started.
ETR_MAX_S=0
for etr in $ETRS; do
    etr_t0=$(get_monotonic_seconds)
    if ! used=$(time_budget_fits "$START_S" "$TIME_BUDGET" "$ETR_MAX_S"); then
        test_result_record FAIL "$etr was not validated: $used s of the --time-budget $TIME_BUDGET s are used and the longest ETR so far took $ETR_MAX_S s; raise --time-budget or lower --decode-bytes"
        continue
    fi
    CURRENT_SINK=$etr
    sink="$CS_ROOT/$etr"
    # Sequential enable_sink toggling with readback.
    log_info "run: $ITERATIONS x { echo 1 >$sink/enable_sink; cat $sink/enable_sink; echo 0 >$sink/enable_sink; cat $sink/enable_sink; }"
    i=0
    bad=""
    while [ "$i" -lt "$ITERATIONS" ] && [ -z "$bad" ]; do
        i=$((i + 1))
        for v in 1 0; do
            printf '%s\n' "$v" >"$sink/enable_sink" 2>/dev/null || bad="iteration $i: write $v rejected"
            [ -z "$bad" ] || break
            rb=$(cat "$sink/enable_sink" 2>/dev/null)
            [ "$rb" = "$v" ] || bad="iteration $i: wrote $v, read back '${rb:-unreadable}'"
            [ -z "$bad" ] || break
        done
    done
    if [ -z "$bad" ]; then
        test_result_record PASS "$etr enable_sink toggled $ITERATIONS times with correct readbacks"
    else
        test_result_record FAIL "$etr enable_sink readback failed at $bad"
    fi
    # buffer_size write with readback.
    if coresight_etr_set_buffer "$sink" "$BUFFER_SIZE" "$ETR_RESTORE"; then
        test_result_record PASS "$etr accepted buffer_size=$BUFFER_SIZE, reads $(cat "$sink/buffer_size" 2>/dev/null)"
    else
        test_result_record FAIL "$etr rejected buffer_size=$BUFFER_SIZE or the readback differs ($(cat "$sink/buffer_size" 2>/dev/null))"
    fi
    # One CPU source into this ETR.
    cap="$OUT_DIR/capture-$etr"
    mkdir -p "$cap" || test_result_finish FAIL "Cannot create $cap"
    coresight_capture "$CS_ROOT" "$DEV_ROOT" "$cap" "$CPUS" "$sink" >"$cap/capture.log" 2>&1
    rc=$?
    cat "$cap/capture.log"
    case "$rc" in
        0)
            got=$(wc -c <"$cap/trace.bin" | tr -d ' ')
            buf=$(coresight_sink_capacity "$sink") || buf=0
            full=no
            [ "$got" -ne "$buf" ] || full=yes
            log_info "[$etr] read $got bytes from its $buf-byte buffer (whole buffer read: $full)"
            if [ "$buf" -gt 0 ] && [ "$got" -gt "$buf" ]; then
                test_result_record FAIL "$etr returned $got bytes, more than its $buf-byte buffer_size, see $cap"
            elif msg=$(coresight_source_stream_check "$cap" "$DECODE_BYTES"); then
                log_info "[$etr] oldest window trace IDs (id bytes async): $(tr '\n' ';' <"$cap/trace-ids.txt" 2>/dev/null)"
                tail_msg=""
                tail_ok=1
                if [ "$DECODE_BYTES" -gt 0 ] && [ "$got" -gt "$DECODE_BYTES" ]; then
                    # The newest data, at the far end of a large buffer, must be the source's too.
                    coresight_frame_tail_summary "$cap/trace.bin" "$DECODE_BYTES" >"$cap/trace-ids-newest.txt"
                    log_info "[$etr] newest $DECODE_BYTES bytes trace IDs (id bytes async): $(tr '\n' ';' <"$cap/trace-ids-newest.txt")"
                    id=$(($(cat "$cap/traceid.txt")))
                    tail_line=$(awk -v id="$id" '$1 == id' "$cap/trace-ids-newest.txt")
                    tail_bytes=$(printf '%s\n' "$tail_line" | awk '{ print $2 + 0 }')
                    tail_async=$(printf '%s\n' "$tail_line" | awk '{ print $3 + 0 }')
                    tail_msg="; newest $DECODE_BYTES bytes: $tail_bytes bytes for the trace ID with async=$tail_async"
                    [ "$tail_bytes" -gt 0 ] && [ "$tail_async" -eq 1 ] || tail_ok=0
                fi
                if [ "$tail_ok" -eq 1 ]; then
                    test_result_record PASS "$etr carried a single CPU source into its $buf-byte buffer ($got bytes read, whole buffer: $full): $msg$tail_msg"
                else
                    test_result_record FAIL "$etr lost its CPU source's trace at the newest end of the $got-byte read (IDs: $(tr '\n' ';' <"$cap/trace-ids-newest.txt")): oldest window $msg$tail_msg, see $cap"
                fi
            else
                log_info "[$etr] oldest window trace IDs (id bytes async): $(tr '\n' ';' <"$cap/trace-ids.txt" 2>/dev/null)"
                test_result_record FAIL "$etr returned no usable trace from its CPU source ($got bytes read, buffer $buf bytes): $msg, see $cap"
            fi
            ;;
        4) test_result_record SKIP "$etr capture did not run: $(coresight_log_reason "$cap/capture.log")" ;;
        *) test_result_record FAIL "$etr capture failed: $(coresight_log_reason "$cap/capture.log"), see $cap" ;;
    esac
    CURRENT_SINK=""
    etr_s=$(($(get_monotonic_seconds) - etr_t0))
    [ "$etr_s" -le "$ETR_MAX_S" ] || ETR_MAX_S=$etr_s
    log_info "$etr took $etr_s s, $(($(get_monotonic_seconds) - START_S)) s of the $TIME_BUDGET s budget used"
done

coresight_idle_release_all "$OUT_DIR/cpuidle-restore.txt" ||
    test_result_record FAIL "Could not restore the cpuidle states"
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        test_result_record FAIL "CoreSight kernel fault during the run: $CORESIGHT_FAULT_FIRST ($(wc -l <"$OUT_DIR/kernel-faults.log" | tr -d ' ') counted lines, listed above as [kernel-scan] counted)"
    fi
else
    log_warn "Kernel log is unavailable, trace driver messages were not checked"
fi

test_result_finish
