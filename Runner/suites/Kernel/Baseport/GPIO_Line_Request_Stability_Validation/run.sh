#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# shellcheck disable=SC2086 # Line specs and optional flags are split on purpose.
# Validate GPIO character-device stability: repeat request, reconfigure
# (input, bias, active-low, edge detection, output at the resting level) and
# release cycles on safe lines of every gpiochip for ITERATIONS or DURATION,
# checking every iteration and the system resources across the run. Reports
# the first failing iteration.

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
. "$TOOLS/lib_gpio.sh"

TESTNAME="GPIO_Line_Request_Stability_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ITERATIONS=0
DURATION=180
CYCLES=5
LINES_PER_CHIP=4
DRIVE_OUTPUT=1
LINE_LIST=""
HEALTH_EVERY=10
MAX_FILE_GROWTH=256
MAX_SLAB_GROWTH_KB=16384
MAX_TASK_GROWTH=32

usage() {
    cat <<EOF
Usage: $0 [options]

  --iterations N        Iterations to run, 0 for no limit (default $ITERATIONS)
  --duration S          Seconds to run, 0 for no limit (default $DURATION).
                        The run stops at whichever limit comes first, at
                        least one must be set.
  --cycles N            Cycles per line in each iteration (default $CYCLES)
  --lines-per-chip N    Safe lines used per gpiochip (default $LINES_PER_CHIP)
  --drive-output 0|1    1 also requests the lines as outputs driving their
                        resting level (default $DRIVE_OUTPUT)
  --lines LIST          Use these lines, chip:offset[,chip:offset...],
                        instead of the automatic selection
  --health-every N      Check system resources every N iterations (default $HEALTH_EVERY)
  --max-file-growth N   Allowed growth of allocated file handles (default $MAX_FILE_GROWTH)
  --max-slab-growth-kb N
                        Allowed growth of unreclaimable slab (default $MAX_SLAB_GROWTH_KB)
  --max-task-growth N   Allowed growth of the task count (default $MAX_TASK_GROWTH)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--duration|--cycles|--lines-per-chip|--drive-output|--lines|--health-every|--max-file-growth|--max-slab-growth-kb|--max-task-growth)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --duration) DURATION=$2 ;;
                --cycles) CYCLES=$2 ;;
                --lines-per-chip) LINES_PER_CHIP=$2 ;;
                --drive-output) DRIVE_OUTPUT=$2 ;;
                --lines) LINE_LIST=$2 ;;
                --health-every) HEALTH_EVERY=$2 ;;
                --max-file-growth) MAX_FILE_GROWTH=$2 ;;
                --max-slab-growth-kb) MAX_SLAB_GROWTH_KB=$2 ;;
                --max-task-growth) MAX_TASK_GROWTH=$2 ;;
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
for spec in "iterations:$ITERATIONS:0" "duration:$DURATION:0" "cycles:$CYCLES:1" "lines-per-chip:$LINES_PER_CHIP:1" \
            "health-every:$HEALTH_EVERY:1" "max-file-growth:$MAX_FILE_GROWTH:0" \
            "max-slab-growth-kb:$MAX_SLAB_GROWTH_KB:0" "max-task-growth:$MAX_TASK_GROWTH:0"; do
    name=${spec%%:*}
    val=${spec#*:}
    min=${val#*:}
    val=${val%:*}
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "--$name must be a number, got '$val'" ;;
    esac
    [ "$val" -ge "$min" ] || test_result_finish FAIL "--$name must be at least $min, got $val"
done
case "$DRIVE_OUTPUT" in
    0|1) ;;
    *) test_result_finish FAIL "--drive-output must be 0 or 1, got '$DRIVE_OUTPUT'" ;;
esac
if [ "$ITERATIONS" -eq 0 ] && [ "$DURATION" -eq 0 ]; then
    test_result_finish FAIL "--iterations and --duration are both 0, set at least one limit"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr grep cat date cmp wc; then
    test_result_finish SKIP "Image-provided utilities for GPIO stability validation are unavailable (awk sed tr grep cat date cmp wc)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
gpio_cdev_select || test_result_finish SKIP "$GPIO_REASON"

LINES_FILE="$OUT_DIR/lines.txt"
TOUCHED=0

# cleanup
# Return every selected line to an input with the bias that held it, in case
# an iteration stopped while it held a line as an output.
cleanup() {
    [ "$TOUCHED" -eq 1 ] || return 0
    TOUCHED=0
    cl_failed=0
    while read -r cl_chip cl_off _cl_lvl cl_bias; do
        [ "$cl_bias" = - ] && cl_bias=""
        gpio_get "$cl_chip" "$cl_off" 0 "$cl_bias" >/dev/null 2>&1 || cl_failed=1
    done <"$LINES_FILE"
    if [ "$cl_failed" -ne 0 ]; then
        log_fail "A selected line could not be requested to restore it, see $OUT_DIR"
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "GPIO stability validation interrupted"' HUP INT TERM

gpio_chip_list >"$OUT_DIR/gpiochips.txt" || : >"$OUT_DIR/gpiochips.txt"
: >"$OUT_DIR/selection.log"
if [ -n "$LINE_LIST" ]; then
    gpio_safe_lines_from_list "$LINE_LIST" "$OUT_DIR/selection.log" >"$LINES_FILE" ||
        test_result_finish FAIL "$GPIO_REASON"
elif ! gpio_find_safe_lines "$LINES_PER_CHIP" "$OUT_DIR/gpiochips.txt" "$OUT_DIR/selection.log" >"$LINES_FILE"; then
    while IFS= read -r l; do log_info "$l"; done <"$OUT_DIR/selection.log"
    test_result_finish SKIP "No gpiochip has an unused GPIO-function input resting at its pull level with a free interrupt, see $OUT_DIR/selection.log"
fi
while IFS= read -r l; do log_info "[selection] $l"; done <"$OUT_DIR/selection.log"
SPECS=$(awk '{ printf "%s:%s:%s:%s ", $1, $2, $3, $4 }' "$LINES_FILE")
NLINES=$(wc -l <"$LINES_FILE" | tr -d ' ')
CHIPS=$(awk '{ print $1 }' "$LINES_FILE" | sort -u | tr '\n' ' ')
CHIPS=${CHIPS% }
gpio_debugfs_snapshot "$OUT_DIR/debugfs-before.txt" ||
    test_result_finish SKIP "gpiolib debugfs became unreadable after line selection"
gpio_lines_pin_states "$LINES_FILE" "$OUT_DIR/debugfs-before.txt" >"$OUT_DIR/pins-before.txt"
for chip in $CHIPS; do
    printf '%s %s\n' "$chip" "$(gpio_chip_driver "$chip" || printf 'unbound\n')"
done >"$OUT_DIR/drivers-before.txt"
DRIVE_FLAG=""
[ "$DRIVE_OUTPUT" -eq 1 ] && DRIVE_FLAG="--drive-output"
log_info "$NLINES lines on $CHIPS: $SPECS"
log_info "Limits: iterations=$ITERATIONS duration=${DURATION}s, $CYCLES cycles per line per iteration, drive-output=$DRIVE_OUTPUT"

BASE=$(system_resource_snapshot)
log_info "Resources at start: $BASE"
printf 'iteration\tresult\tcycle_ms\tfile_handles\tsunreclaim_kb\tmem_available_kb\ttasks\n' >"$OUT_DIR/iterations.tsv"
LOG_MARK=$(kernel_log_mark || printf '0\n')
TOUCHED=1
START=$(get_monotonic_seconds)
FIRST_FAIL=""
i=0
while :; do
    if [ "$ITERATIONS" -gt 0 ] && [ "$i" -ge "$ITERATIONS" ]; then
        break
    fi
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - START)) -ge "$DURATION" ]; then
        break
    fi
    i=$((i + 1))
    ilog="$OUT_DIR/iteration.log"
    gpio_cdev cycle $SPECS -n "$CYCLES" $DRIVE_FLAG >"$ilog" 2>&1
    rc=$?
    ms=$(awk '$1 == "start" { s = $2 } $1 == "end" { e = $2 } END { if (s && e) printf "%.1f", (e - s) / 1e6; else print "-" }' "$ilog")
    fds=$(awk '$1 == "fds" { print $2 " " $3 }' "$ilog")
    reason=""
    if [ "$rc" -ne 0 ] || ! grep -q "^cycle $CYCLES ok$" "$ilog"; then
        reason="cycle failed (exit $rc): $(grep -E 'FAIL|^gpio_cdev:|Error' "$ilog" | head -n 1)"
    elif [ "${fds% *}" != "${fds#* }" ]; then
        reason="the client left file descriptors open (before/after: $fds)"
    elif ! gpio_debugfs_snapshot "$OUT_DIR/debugfs-now.txt"; then
        reason="gpiolib debugfs became unreadable"
    else
        gpio_lines_pin_states "$LINES_FILE" "$OUT_DIR/debugfs-now.txt" >"$OUT_DIR/pins-now.txt"
        cmp -s "$OUT_DIR/pins-before.txt" "$OUT_DIR/pins-now.txt" ||
            reason="pin state changed: $(diff "$OUT_DIR/pins-before.txt" "$OUT_DIR/pins-now.txt" 2>/dev/null | grep '^[<>]' | tr '\n' ' ')"
    fi
    snap=""
    if [ -z "$reason" ] && [ $((i % HEALTH_EVERY)) -eq 0 ]; then
        snap=$(system_resource_snapshot)
        for chip in $CHIPS; do
            printf '%s %s\n' "$chip" "$(gpio_chip_driver "$chip" || printf 'unbound\n')"
        done >"$OUT_DIR/drivers-now.txt"
        cmp -s "$OUT_DIR/drivers-before.txt" "$OUT_DIR/drivers-now.txt" ||
            reason="a gpiochip or its driver binding changed: $(tr '\n' ' ' <"$OUT_DIR/drivers-now.txt")"
        files_now=$(system_resource_field "$snap" file_handles)
        files_base=$(system_resource_field "$BASE" file_handles)
        if [ -z "$reason" ] && [ "$files_base" -ge 0 ] && [ $((files_now - files_base)) -gt "$MAX_FILE_GROWTH" ]; then
            reason="allocated file handles grew from $files_base to $files_now, line requests may leak their files"
        fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "${reason:+FAIL}${reason:-ok}" "$ms" \
        "$(system_resource_field "$snap" file_handles)" "$(system_resource_field "$snap" sunreclaim_kb)" \
        "$(system_resource_field "$snap" mem_available_kb)" "$(system_resource_field "$snap" tasks)" >>"$OUT_DIR/iterations.tsv"
    if [ -n "$reason" ]; then
        FIRST_FAIL=$i
        cp "$ilog" "$OUT_DIR/iteration-$i-failed.log" 2>/dev/null || true
        test_result_record FAIL "First failing iteration $i of the GPIO request cycle: $reason, see $OUT_DIR/iteration-$i-failed.log"
        break
    fi
    [ $((i % HEALTH_EVERY)) -eq 0 ] && log_info "Iteration $i ok (${ms} ms for $((CYCLES * NLINES)) line cycles), $snap"
done
ELAPSED=$(($(get_monotonic_seconds) - START))
TOTAL_CYCLES=$((i * CYCLES * NLINES))
[ -n "$FIRST_FAIL" ] && TOTAL_CYCLES=$(((i - 1) * CYCLES * NLINES))

END_SNAP=$(system_resource_snapshot)
log_info "Resources at end: $END_SNAP"
for field in file_handles sunreclaim_kb slab_kb mem_available_kb tasks; do
    b=$(system_resource_field "$BASE" "$field")
    e=$(system_resource_field "$END_SNAP" "$field")
    printf '%s\t%s\t%s\t%s\n' "$field" "$b" "$e" "$((e - b))"
done >"$OUT_DIR/resources.tsv"
if [ -z "$FIRST_FAIL" ]; then
    if [ "$i" -eq 0 ]; then
        test_result_record FAIL "No iteration ran within the limits"
    else
        test_result_record PASS "$i iterations in ${ELAPSED}s, $TOTAL_CYCLES request/reconfigure/release cycles on $NLINES lines of $CHIPS: every read matched the resting level and every pin kept its direction, function and pull"
    fi
    fb=$(system_resource_field "$BASE" file_handles)
    fe=$(system_resource_field "$END_SNAP" file_handles)
    ub=$(system_resource_field "$BASE" sunreclaim_kb)
    ue=$(system_resource_field "$END_SNAP" sunreclaim_kb)
    tb=$(system_resource_field "$BASE" tasks)
    te=$(system_resource_field "$END_SNAP" tasks)
    health=""
    if [ "$fb" -ge 0 ] && [ $((fe - fb)) -gt "$MAX_FILE_GROWTH" ]; then
        health="$health allocated file handles $fb -> $fe (limit +$MAX_FILE_GROWTH);"
    fi
    if [ "$ub" -ge 0 ] && [ $((ue - ub)) -gt "$MAX_SLAB_GROWTH_KB" ]; then
        health="$health unreclaimable slab $ub -> $ue kB (limit +$MAX_SLAB_GROWTH_KB);"
    fi
    if [ "$tb" -ge 0 ] && [ $((te - tb)) -gt "$MAX_TASK_GROWTH" ]; then
        health="$health tasks $tb -> $te (limit +$MAX_TASK_GROWTH);"
    fi
    if [ -n "$health" ]; then
        test_result_record FAIL "Resources grew across the run:$health see $OUT_DIR/resources.tsv"
    else
        test_result_record PASS "Resources stable across the run: file handles $fb -> $fe, unreclaimable slab $ub -> $ue kB, tasks $tb -> $te, MemAvailable $(system_resource_field "$BASE" mem_available_kb) -> $(system_resource_field "$END_SNAP" mem_available_kb) kB"
    fi
fi

while read -r chip off _lvl _bias; do
    info=$(gpio_line_info "$chip" "$off" || printf 'unlisted\n')
    case "$info" in
        *used=0*) ;;
        *) test_result_record FAIL "$chip:$off is still reported in use after the run: $info" ;;
    esac
done <"$LINES_FILE"
for chip in $CHIPS; do
    printf '%s %s\n' "$chip" "$(gpio_chip_driver "$chip" || printf 'unbound\n')"
done >"$OUT_DIR/drivers-after.txt"
cmp -s "$OUT_DIR/drivers-before.txt" "$OUT_DIR/drivers-after.txt" ||
    test_result_record FAIL "A gpiochip or its driver binding changed during the run: $(tr '\n' ' ' <"$OUT_DIR/drivers-after.txt")"
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if gpio_scan_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log"; then
        test_result_record FAIL "Kernel logged GPIO, pin-controller, interrupt or fault messages during the run, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    else
        test_result_record PASS "Kernel log is free of GPIO, pin-controller, interrupt and fault messages during the run"
    fi
else
    log_warn "Kernel log is unavailable, messages during the run were not checked"
fi

test_result_finish
