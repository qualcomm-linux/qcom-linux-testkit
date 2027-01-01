#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat the CoreSight source x sink matrix (see CoreSight-Source-Sink-Matrix)
# ITERATIONS times or for DURATION seconds and assert on every iteration that
# each pair still works, the test shell holds no more file descriptors, the
# CoreSight devices are still registered and the kernel logged no CoreSight
# error; kernel memory and unreclaimable slab are judged by trend afterwards.
# The --max-seconds guard starts no iteration that could end past the budget,
# so the verdict is published inside the LAVA test timeout.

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
. "$TOOLS/coresight_matrix.sh"

TESTNAME="CoreSight-Source-Sink-Matrix-Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="${CS_ROOT:-/sys/bus/coresight/devices}"
DEV_ROOT="${DEV_ROOT:-/dev}"

ITERATIONS=20
DURATION=0
MAX_SECONDS=900
MAX_GROWTH_KB=0
INCLUDE_TPDM=0
SOURCES=""
SINKS=""
WORKLOAD=10000
STM_MESSAGES=64
DECODE_BYTES=262144

usage() {
    cat <<EOF2
Usage: $0 [options]

  --iterations N     Repeat the whole matrix N times (default $ITERATIONS); ignored
                     when --duration is set
  --duration SECS    Keep repeating until the iteration that ends past SECS
                     seconds (default $DURATION, 0 = run --iterations times)
  --max-seconds SECS Start no iteration that could end past SECS seconds of run
                     time, judged by the longest iteration so far; the verdict
                     covers the iterations that ran and needs at least 2
                     (default $MAX_SECONDS, 0 = no budget)
  --max-growth-kb N  Steady growth of kernel memory or unreclaimable slab over the
                     run that fails the test, kB (default $MAX_GROWTH_KB, 0 = report
                     the trend only, no board data exists to derive a goal)
  --include-tpdm 0|1 Also test TPDM sources (default $INCLUDE_TPDM). Off by
                     default: TPDM route scans reset some SoCs.
  --sources LIST     Space or comma separated source names to test (default
                     every CPU trace source, STM and, opt-in, TPDM)
  --sinks LIST       Space or comma separated sink names to test (default
                     every reachable sink with a character device)
  --workload N       Loop iterations of the pinned CPU workload (default $WORKLOAD)
  --stm-messages N   32-byte messages written to an STM (default $STM_MESSAGES)
  --decode-bytes N   Decode only the first N bytes of each capture, in whole
                     formatter frames (default $DECODE_BYTES, 0 = whole capture).
                     An unwrapped capture starts with the source's first
                     packets, so its trace ID and sync packet are in that window
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--duration|--max-seconds|--max-growth-kb|--include-tpdm|--sources|--sinks|--workload|--stm-messages|--decode-bytes)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --duration) DURATION=$2 ;;
                --max-seconds) MAX_SECONDS=$2 ;;
                --max-growth-kb) MAX_GROWTH_KB=$2 ;;
                --include-tpdm) INCLUDE_TPDM=$2 ;;
                --sources) SOURCES=$2 ;;
                --sinks) SINKS=$2 ;;
                --workload) WORKLOAD=$2 ;;
                --stm-messages) STM_MESSAGES=$2 ;;
                --decode-bytes) DECODE_BYTES=$2 ;;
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
for spec in "iterations:$ITERATIONS" "workload:$WORKLOAD" "stm-messages:$STM_MESSAGES"; do
    case "${spec#*:}" in
        ''|*[!0-9]*|0) test_result_finish FAIL "--${spec%%:*} must be a positive number, got '${spec#*:}'" ;;
    esac
done
for spec in "duration:$DURATION" "max-growth-kb:$MAX_GROWTH_KB" "decode-bytes:$DECODE_BYTES" "max-seconds:$MAX_SECONDS"; do
    case "${spec#*:}" in
        ''|*[!0-9]*) test_result_finish FAIL "--${spec%%:*} must be an unsigned number, got '${spec#*:}'" ;;
    esac
done
if [ "$DURATION" -eq 0 ] && [ "$ITERATIONS" -lt 2 ]; then
    test_result_finish FAIL "--iterations must be at least 2 for a stability run, got $ITERATIONS"
fi
if [ "$DURATION" -gt 0 ] && [ "$MAX_SECONDS" -gt 0 ] && [ "$DURATION" -gt "$MAX_SECONDS" ]; then
    test_result_finish FAIL "--duration $DURATION exceeds --max-seconds $MAX_SECONDS, the run would stop on the time budget first; raise --max-seconds or lower --duration"
fi
case "$INCLUDE_TPDM" in
    0|1) ;;
    *) test_result_finish FAIL "--include-tpdm must be 0 or 1, got '$INCLUDE_TPDM'" ;;
esac
SOURCES=$(printf '%s\n' "$SOURCES" | tr ',' ' ')
SINKS=$(printf '%s\n' "$SINKS" | tr ',' ' ')
case "$SOURCES$SINKS" in
    *[!A-Za-z0-9_.\ -]*) test_result_finish FAIL "--sources and --sinks must be CoreSight device names, got '$SOURCES' '$SINKS'" ;;
esac

RUN_START=$(get_monotonic_seconds)
log_info "-------------------Starting $TESTNAME Testcase----------------------------"
log_info "Selection: iterations=$ITERATIONS duration=$DURATION max_seconds=$MAX_SECONDS max_growth_kb=$MAX_GROWTH_KB include_tpdm=$INCLUDE_TPDM sources='${SOURCES:-all}' sinks='${SINKS:-all}' workload=$WORKLOAD stm_messages=$STM_MESSAGES decode_bytes=$DECODE_BYTES"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat taskset wc sort tail tr; then
    test_result_finish SKIP "Image-provided utilities for the source x sink matrix are unavailable (awk od cat taskset wc sort tail tr)"
fi
if [ ! -d "$CS_ROOT" ]; then
    reason=$(coresight_bus_absent_reason)
    case $? in
        1) test_result_finish FAIL "$reason" ;;
        *) test_result_finish SKIP "$reason" ;;
    esac
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "Enabling CoreSight sources and sinks needs root"
# Seed the clock before the first step, so console and kernel-log times line
# up with the job timeline; every duration stays on the monotonic clock.
ensure_reasonable_clock || log_warn "The system clock could not be set to a plausible time, console timestamps may be wrong"
wait_for_time_sync || log_warn "The system clock is not synchronized, a later time step can move console timestamps"
log_info "Clock: $(date -u '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null || echo unreadable)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
STM_STATE="$OUT_DIR/stm-state.txt"
: >"$STM_STATE" || test_result_finish FAIL "Cannot write $STM_STATE"

cleanup() {
    cleanup_rc=0
    if ! coresight_stm_release "$STM_STATE"; then
        log_warn "The STP policy or module set up for the STM could not be fully removed, see $STM_STATE"
    fi
    coresight_ctcu_release
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "CoreSight source x sink matrix interrupted, inspect $OUT_DIR"' HUP INT TERM

LOG_MARK=$(kernel_log_mark || printf '0\n')

# Not in a command substitution: CORESIGHT_CTCU_LOADED must reach cleanup.
coresight_ctcu_prepare "$CS_ROOT" >"$OUT_DIR/ctcu.txt"
log_info "$(cat "$OUT_DIR/ctcu.txt")"

busy=$(csm_busy_components "$CS_ROOT") ||
    test_result_finish SKIP "CoreSight components are already active ($(printf '%s' "$busy" | tr '\n' ' ')), existing tracing is left untouched; disable them or write 1 to /sys/bus/coresight/reset_source_sink before rerunning"

log_info "Topology (source, kind, CPU and the sinks it reaches):"
csm_build_matrix "$CS_ROOT" "$DEV_ROOT" "$INCLUDE_TPDM" "$SOURCES" "$SINKS" "$OUT_DIR/pairs.txt"
case $? in
    0) ;;
    4)
        if [ -z "$(csm_enumerate "$CS_ROOT" "$INCLUDE_TPDM" "$DEV_ROOT")" ]; then
            test_result_finish SKIP "No CPU trace source, STM or selected TPDM source is registered under $CS_ROOT"
        fi
        if [ -n "$SOURCES$SINKS" ]; then
            test_result_finish FAIL "--sources '$SOURCES' --sinks '$SINKS' select no source x sink pair, available sources: $(csm_enumerate "$CS_ROOT" "$INCLUDE_TPDM" "$DEV_ROOT" | cut -d'|' -f1 | tr '\n' ' ')"
        fi
        test_result_finish SKIP "No trace source reaches a sink with a readable character device under $DEV_ROOT"
        ;;
    *) test_result_finish FAIL "Cannot build the source x sink matrix in $OUT_DIR" ;;
esac
if ! unmatched=$(csm_unmatched_names "$OUT_DIR/pairs.txt" 1 "$SOURCES"); then
    test_result_finish FAIL "--sources names that select no pair: $(printf '%s' "$unmatched" | tr '\n' ' ')(available sources: $(csm_enumerate "$CS_ROOT" "$INCLUDE_TPDM" "$DEV_ROOT" | cut -d'|' -f1 | tr '\n' ' '))"
fi
if ! unmatched=$(csm_unmatched_names "$OUT_DIR/pairs.txt" 4 "$SINKS"); then
    test_result_finish FAIL "--sinks names that no selected source reaches: $(printf '%s' "$unmatched" | tr '\n' ' ')(reachable sinks: $(cut -d'|' -f4 "$OUT_DIR/pairs.txt" | sort -u | tr '\n' ' '))"
fi
npairs=$(wc -l <"$OUT_DIR/pairs.txt" | tr -d ' ')
log_info "Matrix: $npairs source x sink pairs, $ITERATIONS iteration(s)"

if awk -F'|' '$2 == "stm" { f = 1 } END { exit !f }' "$OUT_DIR/pairs.txt"; then
    stm_name=$(awk -F'|' '$2 == "stm" { print $1; exit }' "$OUT_DIR/pairs.txt")
    coresight_stm_prepare "$stm_name" "$STM_STATE" 2>"$OUT_DIR/stm-prepare.err"
    case $? in
        0) log_info "STM $stm_name accepts writes through $DEV_ROOT/$stm_name" ;;
        4)
            test_result_record SKIP "STM pairs not run, STM cannot be written: $(cat "$OUT_DIR/stm-prepare.err")"
            awk -F'|' '$2 != "stm"' "$OUT_DIR/pairs.txt" >"$OUT_DIR/pairs.tmp" && mv "$OUT_DIR/pairs.tmp" "$OUT_DIR/pairs.txt"
            ;;
        *) test_result_finish FAIL "STM $stm_name cannot be written: $(cat "$OUT_DIR/stm-prepare.err")" ;;
    esac
fi
[ -s "$OUT_DIR/pairs.txt" ] || test_result_finish_skip_unless_failed "Only STM pairs were selected and the STM cannot be written"

device_list() {
    for dl_dev in "$CS_ROOT"/*; do
        [ -e "$dl_dev" ] && printf '%s ' "${dl_dev##*/}"
    done
    return 0
}
SERIES="$OUT_DIR/resource-series.txt"
: >"$SERIES" || test_result_finish FAIL "Cannot write $SERIES"
devices0=$(device_list)
fd0=""
start=$(get_monotonic_seconds)
iter=1
done_iters=0
iter_fault_seen=0
first_fail=""
if [ "$DURATION" -gt 0 ]; then
    log_info "Sustained run: repeating for $DURATION s, --iterations $ITERATIONS is not a cap"
    iter_label="duration $DURATION s"
else
    iter_label="$ITERATIONS"
fi
stop_reason="iterations"
iter_max_s=0
while [ "$DURATION" -gt 0 ] || [ "$iter" -le "$ITERATIONS" ]; do
    if [ "$iter" -gt 1 ] && [ "$MAX_SECONDS" -gt 0 ] &&
       ! used_s=$(time_budget_fits "$RUN_START" "$MAX_SECONDS" "$iter_max_s"); then
        log_info "Time budget: $used_s s of --max-seconds $MAX_SECONDS s are used and the longest iteration took $iter_max_s s, iteration $iter is not started"
        stop_reason="time budget"
        break
    fi
    log_info "=== Iteration $iter of $iter_label ==="
    iter_start=$(get_monotonic_seconds)
    iter_mark=$(kernel_log_mark || printf '0\n')
    csm_run_iteration "$iter" "$OUT_DIR/pairs.txt" "$CS_ROOT" "$DEV_ROOT" "$OUT_DIR" "$WORKLOAD" "$STM_MESSAGES" "$DECODE_BYTES"
    done_iters=$iter
    [ "$CSM_ITER_FAILS" -eq 0 ] || first_fail=${first_fail:-$iter}
    # Only failing pairs keep their capture after the first iteration, so
    # repeated multi-megabyte ETR reads cannot fill the filesystem under CWD.
    if [ "$iter" -gt 1 ]; then
        for pair_dir in "$OUT_DIR/iter$iter"/*; do
            [ -e "$pair_dir/reason.txt" ] || rm -f "$pair_dir/trace.bin"
        done
    fi
    # The first iteration is the warm-up that opens every lazily created fd.
    fd_now=$(shell_fd_count)
    # shell_fd_list runs in a command substitution, so the listing of the
    # test shell is not changed by a redirection of its own output.
    if [ -z "$fd0" ]; then
        fd0=$fd_now
        fds0=$(shell_fd_list)
        printf '%s\n' "$fds0" >"$OUT_DIR/fds-after-iter1.txt"
    fi
    if [ "$fd_now" != "$fd0" ]; then
        fds_now=$(shell_fd_list)
        printf '%s\n' "$fds_now" >"$OUT_DIR/fds-iter$iter.txt"
        fd_more=$(shell_fd_added "$OUT_DIR/fds-after-iter1.txt" "$OUT_DIR/fds-iter$iter.txt")
        fd_less=$(shell_fd_added "$OUT_DIR/fds-iter$iter.txt" "$OUT_DIR/fds-after-iter1.txt")
        test_result_record FAIL "iteration $iter: the test shell holds $fd_now file descriptors, $fd0 after the first iteration; targets held more often than after iteration 1: ${fd_more:-none}; held less often: ${fd_less:-none}; listings in $OUT_DIR/fds-after-iter1.txt and $OUT_DIR/fds-iter$iter.txt"
    fi
    devices_now=$(device_list)
    if [ "$devices_now" != "$devices0" ]; then
        test_result_record FAIL "iteration $iter: the CoreSight device list changed (before: $devices0 now: $devices_now)"
    fi
    if kernel_log_since "$iter_mark" "$OUT_DIR/kernel-iter$iter.log" &&
       coresight_kernel_faults "$OUT_DIR/kernel-iter$iter.log" "$OUT_DIR/kernel-iter$iter-faults.log" "$OUT_DIR/kernel-iter$iter-known-issues.log"; then
        iter_fault_seen=1
        test_result_record FAIL "iteration $iter: kernel logged CoreSight errors, see $OUT_DIR/kernel-iter$iter-faults.log: $(head -n 1 "$OUT_DIR/kernel-iter$iter-faults.log")"
    fi
    snap=$(system_resource_snapshot)
    printf '%s %s\n' "$iter" "$snap" >>"$SERIES"
    iter_s=$(($(get_monotonic_seconds) - iter_start))
    [ "$iter_s" -le "$iter_max_s" ] || iter_max_s=$iter_s
    log_info "Iteration $iter: failed_pairs=$CSM_ITER_FAILS fds=$fd_now took=${iter_s}s elapsed=$(($(get_monotonic_seconds) - start))s $snap"
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - start)) -ge "$DURATION" ]; then
        log_info "Duration $DURATION s reached after $iter iteration(s)"
        stop_reason="duration"
        break
    fi
    iter=$((iter + 1))
done
log_info "Ran $done_iters iteration(s) of $npairs pair(s) in $(($(get_monotonic_seconds) - start)) s (longest iteration ${iter_max_s} s), first iteration with a failed pair: ${first_fail:-none}, stop reason: $stop_reason"
if [ "$done_iters" -lt 2 ]; then
    if [ "$stop_reason" = "time budget" ]; then
        test_result_record FAIL "Only $done_iters iteration of the matrix fits in --max-seconds $MAX_SECONDS s (it took $iter_max_s s), so no repetition was checked; raise --max-seconds, or narrow --sources, --sinks or --decode-bytes"
    else
        test_result_record FAIL "Only $done_iters iteration of the matrix ran before the stop ($stop_reason, it took $iter_max_s s), so no repetition was checked; raise --duration above two iterations, or narrow --sources, --sinks or --decode-bytes"
    fi
fi
if [ "$DURATION" -eq 0 ] && [ "$done_iters" -lt "$ITERATIONS" ]; then
    log_warn "Ran $done_iters of the $ITERATIONS requested iterations before the --max-seconds $MAX_SECONDS s budget; the verdict covers those $done_iters iterations"
fi
log_info "Verdict scope: $done_iters iteration(s) x $npairs pair(s), requested ${iter_label}, stop reason: $stop_reason"

# Memory is judged by the trend over the iterations, never by two endpoint
# values.
for counter in kernel_kb sunreclaim_kb; do
    growth=$(system_resource_trend_growth "$counter" "$SERIES" "$MAX_GROWTH_KB" iteration)
    grc=$?
    if [ "$MAX_GROWTH_KB" -eq 0 ] && [ "$grc" -le 1 ]; then
        log_info "$counter trend (report only, no --max-growth-kb goal): $growth"
        continue
    fi
    case "$grc" in
        0) log_info "$counter: no steady growth above $MAX_GROWTH_KB kB: $growth" ;;
        1) test_result_record FAIL "$counter grows steadily over the run, above $MAX_GROWTH_KB kB: $growth, see $SERIES" ;;
        *) log_warn "$counter trend not judged (status $grc, fewer than 2 readable samples or unreadable counter), see $SERIES" ;;
    esac
done

log_info "Matrix results over $(wc -l <"$OUT_DIR/matrix.txt" 2>/dev/null || echo 0) pair run(s), full table in $OUT_DIR/matrix.txt:"
csm_print_matrix_summary "$OUT_DIR/matrix.txt"

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        if [ "$iter_fault_seen" -eq 1 ]; then
            log_warn "Kernel CoreSight errors during the matrix were already recorded as FAIL by the per-iteration scans, see $OUT_DIR/kernel-faults.log"
        else
            test_result_record FAIL "Kernel logged CoreSight errors during the matrix, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
        fi
        log_file_with_label "kernel-fault" "$OUT_DIR/kernel-faults.log" 40
    fi
else
    log_warn "Kernel log is unavailable, trace driver messages during the test were not checked"
fi

busy=$(csm_busy_components "$CS_ROOT") ||
    test_result_record FAIL "The matrix left CoreSight components enabled: $(printf '%s' "$busy" | tr '\n' ' ')"

if [ "${TEST_RESULT_PASS_COUNT:-0}" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No source x sink pair ran, every pair was skipped"
fi
test_result_finish
