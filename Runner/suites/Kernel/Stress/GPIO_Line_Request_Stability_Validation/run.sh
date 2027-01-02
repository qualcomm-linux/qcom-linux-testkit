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
DRIVE_OUTPUT=0
LINE_LIST=""
ALLOW_BOARD_LINES=0
HEALTH_EVERY=10
CLIENT_TIMEOUT=60
MAX_FILE_GROWTH=256
MAX_SLAB_GROWTH_KB=2048
MAX_UNRECLAIM_BYTES_PER_CYCLE=32
MIN_SLOPE_CYCLES=20000
MAX_KERNEL_GROWTH_KB=16384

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
                        resting level (default $DRIVE_OUTPUT). Output drive is
                        opt-in, only use it on lines verified safe to drive
  --lines LIST          Use these lines, chip:offset[,chip:offset...],
                        instead of the automatic selection
  --allow-board-lines 0|1
                        1 uses --lines entries that the board DT or a device
                        uses (default 0: such a selection is refused with a
                        SKIP). Unsafe: only use it when the connected device
                        tolerates the requests
  --health-every N      Check system resources every N iterations (default $HEALTH_EVERY)
  --client-timeout S    Deadline of one client iteration in seconds (default $CLIENT_TIMEOUT)

Health checks every --health-every iterations:
  --max-file-growth N   Allowed growth of allocated file handles,
                        /proc/sys/fs/file-nr, since the start (default $MAX_FILE_GROWTH)
Leak gate, over the second half of the run:
  --max-unreclaim-bytes-per-cycle N
                        Allowed least-squares slope of unreclaimable slab
                        (SUnreclaim) across the health snapshots of the second
                        half, in bytes per line cycle (default $MAX_UNRECLAIM_BYTES_PER_CYCLE)
  --min-slope-cycles N  Line cycles the second half needs for the slope to
                        be judged, otherwise it is reported as SKIP
                        (default $MIN_SLOPE_CYCLES)
  --max-slab-growth-kb N
                        Allowed SUnreclaim growth from half of the run to
                        2 s after the load stopped, in kB (default $MAX_SLAB_GROWTH_KB)
  --max-kernel-growth-kb N
                        Allowed growth of kernel_kb, the memory the kernel
                        holds for itself, over the same window, in kB
                        (default $MAX_KERNEL_GROWTH_KB)
Total slab, file handles and tasks over that window are logged only.
Deprecated:
  --max-task-growth N   Accepted and ignored with a warning
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--duration|--cycles|--lines-per-chip|--drive-output|--lines|--allow-board-lines|--health-every|--client-timeout|--max-file-growth|--max-unreclaim-bytes-per-cycle|--min-slope-cycles|--max-slab-growth-kb|--max-kernel-growth-kb)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --duration) DURATION=$2 ;;
                --cycles) CYCLES=$2 ;;
                --lines-per-chip) LINES_PER_CHIP=$2 ;;
                --drive-output) DRIVE_OUTPUT=$2 ;;
                --lines) LINE_LIST=$2 ;;
                --allow-board-lines) ALLOW_BOARD_LINES=$2 ;;
                --health-every) HEALTH_EVERY=$2 ;;
                --client-timeout) CLIENT_TIMEOUT=$2 ;;
                --max-file-growth) MAX_FILE_GROWTH=$2 ;;
                --max-unreclaim-bytes-per-cycle) MAX_UNRECLAIM_BYTES_PER_CYCLE=$2 ;;
                --min-slope-cycles) MIN_SLOPE_CYCLES=$2 ;;
                --max-slab-growth-kb) MAX_SLAB_GROWTH_KB=$2 ;;
                --max-kernel-growth-kb) MAX_KERNEL_GROWTH_KB=$2 ;;
            esac
            shift 2
            ;;
        --max-task-growth)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            log_warn "--max-task-growth $2 is ignored: the option is deprecated, the task count is logged only"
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

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

for spec in "iterations:$ITERATIONS:0" "duration:$DURATION:0" "cycles:$CYCLES:1" "lines-per-chip:$LINES_PER_CHIP:1" \
            "health-every:$HEALTH_EVERY:1" "client-timeout:$CLIENT_TIMEOUT:1" "max-file-growth:$MAX_FILE_GROWTH:0" \
            "max-unreclaim-bytes-per-cycle:$MAX_UNRECLAIM_BYTES_PER_CYCLE:0" "min-slope-cycles:$MIN_SLOPE_CYCLES:1" \
            "max-slab-growth-kb:$MAX_SLAB_GROWTH_KB:0" "max-kernel-growth-kb:$MAX_KERNEL_GROWTH_KB:0"; do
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
case "$ALLOW_BOARD_LINES" in
    0|1) ;;
    *) test_result_finish FAIL "--allow-board-lines must be 0 or 1, got '$ALLOW_BOARD_LINES'" ;;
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
CLIENT_HUNG=0
GPIO_CDEV_PID=""

# cleanup
# Return every selected line to an input with the bias that held it, in case
# an iteration stopped while it held a line as an output. After a client
# that did not finish, further requests may block the same way, so the lines
# are left as they are and the stuck client is reported.
cleanup() {
    [ "$TOUCHED" -eq 1 ] || return 0
    TOUCHED=0
    if [ "$CLIENT_HUNG" -eq 1 ]; then
        log_warn "Lines were not restored because the client did not finish${GPIO_CDEV_PID:+, pid $GPIO_CDEV_PID is still blocked}"
        return 0
    fi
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
    gpio_safe_lines_from_list "$LINE_LIST" "$OUT_DIR/selection.log" "$ALLOW_BOARD_LINES" >"$LINES_FILE"
    case $? in
        0) ;;
        2) test_result_finish SKIP "$GPIO_REASON; pass --allow-board-lines 1 to use it anyway, only when the connected device tolerates the requests" ;;
        *) test_result_finish FAIL "$GPIO_REASON" ;;
    esac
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
log_info "Limits: iterations=$ITERATIONS duration=${DURATION}s, $CYCLES cycles per line per iteration, drive-output=$DRIVE_OUTPUT, client deadline ${CLIENT_TIMEOUT}s"
if [ "$DRIVE_OUTPUT" -eq 0 ]; then
    test_result_record SKIP "Output requests at the resting level are not part of the cycles: output drive is opt-in, pass --drive-output 1 for lines verified safe to drive"
fi

BASE=$(system_resource_snapshot)
log_info "Resources at start: $BASE"
SERIES="$OUT_DIR/resources-series.txt"
printf '0 %s\n' "$BASE" >"$SERIES"
printf 'iteration\tresult\tcycle_ms\tfile_handles\tsunreclaim_kb\tmem_available_kb\ttasks\n' >"$OUT_DIR/iterations.tsv"
LOG_MARK=$(kernel_log_mark || printf '0\n')
TOUCHED=1
START=$(get_monotonic_seconds)
FIRST_FAIL=""
MID_SNAP=""
MID_I=0
i=0
while :; do
    elapsed=$(($(get_monotonic_seconds) - START))
    if [ "$ITERATIONS" -gt 0 ] && [ "$i" -ge "$ITERATIONS" ]; then
        break
    fi
    if [ "$DURATION" -gt 0 ] && [ "$elapsed" -ge "$DURATION" ]; then
        break
    fi
    # Reference of the leak gate, once half of the run is done: the growth
    # of the second half excludes one-time allocations of the first
    # iterations, while a per-request leak keeps growing.
    if [ -z "$MID_SNAP" ] && [ "$i" -gt 0 ] &&
       { { [ "$ITERATIONS" -gt 0 ] && [ $((i * 2)) -ge "$ITERATIONS" ]; } ||
         { [ "$DURATION" -gt 0 ] && [ $((elapsed * 2)) -ge "$DURATION" ]; }; }; then
        sleep 1
        MID_SNAP=$(system_resource_snapshot)
        MID_I=$i
        log_info "Leak gate reference after iteration $i ($((i * CYCLES * NLINES)) line cycles): $MID_SNAP"
    fi
    i=$((i + 1))
    ilog="$OUT_DIR/iteration.log"
    # shellcheck disable=SC2086 # Line specs and the optional flag are single words.
    gpio_cdev_bounded "$CLIENT_TIMEOUT" "$ilog" cycle $SPECS -n "$CYCLES" $DRIVE_FLAG
    rc=$?
    ms=$(awk '$1 == "start" { s = $2 } $1 == "end" { e = $2 } END { if (s && e) printf "%.1f", (e - s) / 1e6; else print "-" }' "$ilog")
    fds=$(awk '$1 == "fds" { print $2 " " $3 }' "$ilog")
    reason=""
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 125 ]; then
        CLIENT_HUNG=1
        reason="the client did not finish within ${CLIENT_TIMEOUT}s (exit $rc, a request, reconfiguration or release blocked): $(grep -E 'FAIL|^gpio_cdev:' "$ilog" | tail -n 1)"
    elif [ "$rc" -ne 0 ] || ! grep -q "^cycle $CYCLES ok$" "$ilog"; then
        reason="cycle failed (exit $rc): $(grep -E 'FAIL|^gpio_cdev:|Error' "$ilog" | head -n 1)"
    elif [ "${fds% *}" != "${fds#* }" ]; then
        reason="client self-check: the client's own descriptor count changed (before/after: $fds)"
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
        printf '%s %s\n' "$((i * CYCLES * NLINES))" "$snap" >>"$SERIES"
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

# Measured after the load stopped, past deferred frees of the last
# requests.
sleep 2
END_SNAP=$(system_resource_snapshot)
log_info "Resources at end, after the load stopped: $END_SNAP"
for field in file_handles sunreclaim_kb slab_kb kernel_kb mem_available_kb tasks; do
    b=$(system_resource_field "$BASE" "$field")
    m=$(system_resource_field "${MID_SNAP:-$BASE}" "$field")
    e=$(system_resource_field "$END_SNAP" "$field")
    printf '%s\t%s\t%s\t%s\t%s\n' "$field" "$b" "$m" "$e" "$((e - m))"
done >"$OUT_DIR/resources.tsv"
if [ -z "$FIRST_FAIL" ]; then
    if [ "$i" -eq 0 ]; then
        test_result_record FAIL "No iteration ran within the limits"
    else
        test_result_record PASS "$i iterations in ${ELAPSED}s, $TOTAL_CYCLES request/reconfigure/release cycles on $NLINES lines of $CHIPS: every read matched the resting level and every pin kept its direction, function and pull"
    fi
    # Kernel users other than the test move slab by several hundred kB
    # within a run, so a leak is judged as steady growth per line cycle
    # across the health snapshots of the second half (taken under the same
    # load), and the growth from half of the run to the end only against a
    # fixed allowance. Total slab, file handles and tasks are logged only.
    REF_SNAP=${MID_SNAP:-$BASE}
    MID_CYCLES=$((MID_I * CYCLES * NLINES))
    window="iterations $((MID_I + 1))-$i ($((TOTAL_CYCLES - MID_CYCLES)) line cycles)"
    log_info "Resources over $window, logged only: $(system_resource_summary "$REF_SNAP" "$END_SNAP"); whole run: $(system_resource_summary "$BASE" "$END_SNAP")"
    if growth=$(system_resource_growth "$REF_SNAP" "$END_SNAP" - - - "$MAX_KERNEL_GROWTH_KB" "$MAX_SLAB_GROWTH_KB"); then
        test_result_record PASS "Unreclaimable slab $(system_resource_field "$REF_SNAP" sunreclaim_kb) -> $(system_resource_field "$END_SNAP" sunreclaim_kb) kB and kernel memory $(system_resource_field "$REF_SNAP" kernel_kb) -> $(system_resource_field "$END_SNAP" kernel_kb) kB over $window, measured after the load stopped, within +$MAX_SLAB_GROWTH_KB and +$MAX_KERNEL_GROWTH_KB kB"
    else
        test_result_record FAIL "Resources grew over $window, measured after the load stopped: $(printf '%s\n' "$growth" | tr '\n' ';' | sed 's/;$//'), see $OUT_DIR/resources.tsv"
    fi
    awk -v m="$MID_CYCLES" '$1 >= m' "$SERIES" >"$OUT_DIR/resources-second-half.txt"
    if fit=$(system_resource_slope sunreclaim_kb "$OUT_DIR/resources-second-half.txt"); then
        bpc=${fit%% *}
        points=$(printf '%s\n' "$fit" | awk '{ print $2 }')
        span=${fit##* }
        fit_text="$bpc bytes per line cycle over $points health snapshots spanning $span line cycles"
        if [ "$span" -lt "$MIN_SLOPE_CYCLES" ] || [ "$points" -lt 5 ]; then
            unmet=""
            [ "$span" -lt "$MIN_SLOPE_CYCLES" ] &&
                unmet="the second half reached $span of the $MIN_SLOPE_CYCLES line cycles required (--min-slope-cycles), raise --duration, --cycles or --lines-per-chip for more line cycles"
            if [ "$points" -lt 5 ]; then
                [ -n "$unmet" ] && unmet="$unmet; "
                unmet="${unmet}it has $points of the 5 health snapshots required, raise --duration or lower --health-every"
            fi
            test_result_record SKIP "Unreclaimable slab slope of the second half ($fit_text) is not judged: $unmet"
        elif awk -v s="$bpc" -v l="$MAX_UNRECLAIM_BYTES_PER_CYCLE" 'BEGIN { exit !(s > l) }'; then
            test_result_record FAIL "Unreclaimable slab grew $fit_text in the second half, above $MAX_UNRECLAIM_BYTES_PER_CYCLE, line requests may leak, see $OUT_DIR/resources-second-half.txt"
        else
            test_result_record PASS "Unreclaimable slab slope of the second half: $fit_text, within $MAX_UNRECLAIM_BYTES_PER_CYCLE"
        fi
    else
        test_result_record SKIP "Unreclaimable slab slope of the second half is not judged: fewer than 3 readable health snapshots, lower --health-every"
    fi
fi

if [ "$CLIENT_HUNG" -eq 1 ]; then
    # Line info requests could block the same way, only the kernel log is
    # read before the result is published.
    gpio_log_hang_kernel_faults "$LOG_MARK" "$OUT_DIR" run || true
    test_result_finish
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
