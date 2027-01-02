#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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
. "$TOOLS/lib_opencv.sh"

TESTNAME="OpenCV_Module_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
MODRES_FILE="$SCRIPT_DIR/${TESTNAME}_modules.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
: >"$MODRES_FILE" 2>/dev/null || true
trap 'ocv_kill_tree $$; test_result_finish FAIL "interrupted"' HUP INT TERM

BIN_LIST="flann img_hash rapid saliency videostab phase_unwrapping"
ITERATIONS=3
MAX_SECS=840
BUILD_DIR="."
CWD="."
TESTDATA_PATH=""
DATA_MODULES="$OCV_DEFAULT_DATA_MODULES"
FILTER="$OCV_DEFAULT_FILTER"
TIMEOUT_SECS=900
REPEAT=2
SHUFFLE=1
SEED=12345
EXTRA_ARGS=""
LOG_DIR="${LOG_DIR:-$PWD/results/$TESTNAME}"
HIGHGUI_GUI="$OCV_HIGHGUI_GUI"

print_usage() {
    cat <<USAGE
Usage: $0 [options]
  --bin-list "<mods>"   modules (core or opencv_test_core), default: flann img_hash rapid saliency videostab phase_unwrapping
  --build-dir <dir>     where opencv_test_* live (also searched: <dir>/bin, PATH)
  --cwd <dir>           working directory of the binaries (default .)
  --testdata <dir>      OPENCV_TEST_DATA_PATH (default: env, then well-known dirs)
  --data-modules "<m>"  modules that need opencv_extra data (SKIP when data is missing)
  --filter <pattern>    gtest filter (default "$OCV_DEFAULT_FILTER", skips network GOTURN)
  --timeout <sec>       per-run bound (default 900)
  --max-secs <N>        whole-run budget: each run gets min(--timeout, remaining); an iteration cut short is not counted (default 840, CI budget)
  --iterations <N>      full passes over the module list (default 3)
  --repeat <N>  --shuffle [0|1]  --seed <N>  --args "<extra gtest args>"
  --log-dir <dir>       per-module logs (default ./results/$TESTNAME)
  --highgui-gui <m>     auto|1|0: run Highgui_GUI.* with a display (auto), always (1) or never (0) (default auto)
Result: $TESTNAME.res (suite) and ${TESTNAME}_modules.res (OpenCV_<module> lines)
USAGE
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -h|--help)
                print_usage
                exit 0
                ;;
            --shuffle)
                SHUFFLE=1
                shift
                case "${1:-}" in
                    0|1)
                        SHUFFLE="$1"
                        shift
                        ;;
                esac
                ;;
            --iterations|--max-secs|--bin-list|--build-dir|--cwd|--testdata|--data-modules|--filter|--timeout|--repeat|--seed|--args|--log-dir|--highgui-gui)
                if [ "$#" -lt 2 ]; then
                    test_result_finish FAIL "Missing value for $1"
                fi
                case "$1" in
                    --iterations) ITERATIONS="$2" ;;
                    --max-secs) MAX_SECS="$2" ;;
                    --bin-list) BIN_LIST="$2" ;;
                    --build-dir) BUILD_DIR="$2" ;;
                    --cwd) CWD="$2" ;;
                    --testdata) TESTDATA_PATH="$2" ;;
                    --data-modules) DATA_MODULES="$2" ;;
                    --filter) FILTER="$2" ;;
                    --timeout) TIMEOUT_SECS="$2" ;;
                    --repeat) REPEAT="$2" ;;
                    --seed) SEED="$2" ;;
                    --args) EXTRA_ARGS="$2" ;;
                    --log-dir) LOG_DIR="$2" ;;
                    --highgui-gui) HIGHGUI_GUI="$2" ;;
                esac
                shift 2
                ;;
            *)
                test_result_finish FAIL "Unknown option: $1"
                ;;
        esac
    done
}
parse_args "$@"
case "$HIGHGUI_GUI" in
    ""|auto) OCV_HIGHGUI_GUI=auto ;;
    0|1) OCV_HIGHGUI_GUI="$HIGHGUI_GUI" ;;
    *) test_result_finish FAIL "Invalid --highgui-gui: $HIGHGUI_GUI (expected auto, 1 or 0)" ;;
esac

if ! is_unsigned_number "$TIMEOUT_SECS" || [ "$TIMEOUT_SECS" -eq 0 ]; then
    test_result_finish FAIL "--timeout must be a positive integer, got '$TIMEOUT_SECS'"
fi
if [ -n "$REPEAT" ] && { ! is_unsigned_number "$REPEAT" || [ "$REPEAT" -eq 0 ]; }; then
    test_result_finish FAIL "--repeat must be a positive integer, got '$REPEAT'"
fi
if ! is_unsigned_number "$MAX_SECS" || [ "$MAX_SECS" -eq 0 ]; then
    test_result_finish FAIL "--max-secs must be a positive integer, got '$MAX_SECS'"
fi
if ! is_unsigned_number "$ITERATIONS" || [ "$ITERATIONS" -eq 0 ]; then
    test_result_finish FAIL "--iterations must be a positive integer, got '$ITERATIONS'"
fi
if [ -n "$SEED" ] && ! is_unsigned_number "$SEED"; then
    test_result_finish FAIL "--seed must be an unsigned integer, got '$SEED'"
fi
if [ -z "$DATA_MODULES" ]; then DATA_MODULES="$OCV_DEFAULT_DATA_MODULES"; fi
MODULES="$(ocv_normalize_modules "$BIN_LIST")" || test_result_finish FAIL "Invalid --bin-list: $BIN_LIST"
if [ -z "$MODULES" ]; then
    test_result_finish FAIL "--bin-list selects no module"
fi
mkdir -p "$LOG_DIR" || test_result_finish FAIL "Cannot create log dir $LOG_DIR"
# Seed the wall clock before the first module run so the console timestamps
# can be correlated; durations stay on the monotonic clock (ocv_now).
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

DATA_DIR="$(ocv_find_testdata "$TESTDATA_PATH")"
if [ -n "$TESTDATA_PATH" ] && [ -z "$DATA_DIR" ]; then
    # An explicit data dir that is missing is a setup error, not missing coverage.
    test_result_finish FAIL "--testdata $TESTDATA_PATH is not a directory"
fi
log_info "OpenCV accuracy matrix: build-dir=$BUILD_DIR cwd=$CWD filter='$FILTER' timeout=${TIMEOUT_SECS}s repeat=${REPEAT:-1} shuffle=$SHUFFLE seed=${SEED:-none}"
log_info "OPENCV_TEST_DATA_PATH=${DATA_DIR:-<unset>} data-modules='$DATA_MODULES'"
log_info "Modules: $(printf '%s' "$MODULES" | tr '\n' ' ')"

count_opencv_procs() {
    pgrep opencv_test_ 2>/dev/null | wc -l | tr -d ' '
}
MEM_START="$(meminfo_kb MemAvailable || true)"
PROCS_START="$(count_opencv_procs)"
BASE="$LOG_DIR/baseline.tsv"
: >"$BASE"
TABLE="$LOG_DIR/${TESTNAME}.table"
printf '%-5s %-22s %-5s %6s %6s %6s  %s\n' ITER MODULE RES TESTS PASSED SECS REASON >"$TABLE"
EXECUTED=0
DONE_ITERS=0
LONGEST_IT=0
T_START="$(ocv_now)"
it=1
while [ "$it" -le "$ITERATIONS" ]; do
    IT_T0="$(ocv_now)"
    ELAPSED="$(awk -v a="$T_START" -v b="$IT_T0" 'BEGIN {printf "%d", b - a}')"
    if [ "$it" -gt 1 ] && [ $((ELAPSED + LONGEST_IT)) -gt "$MAX_SECS" ]; then
        log_warn "time budget: elapsed=${ELAPSED}s longest iteration=${LONGEST_IT}s max=${MAX_SECS}s: stopping after $DONE_ITERS of $ITERATIONS iterations"
        break
    fi
    ITER_DONE=1
    for mod in $MODULES; do
        EFF_TO="$(ocv_budget_timeout "$TIMEOUT_SECS" "$MAX_SECS" "$T_START")"
        if [ "$EFF_TO" -le 0 ]; then
            log_warn "time budget: under 5 s of --max-secs $MAX_SECS left before iteration $it OpenCV_$mod: stopping"
            # A run the budget left out is missing coverage from the run
            # configuration: FAIL, never SKIP.
            printf '%-5s %-22s %-5s %6s %6s %6s  %s\n' "$it" "$mod" FAIL 0 0 0 "time budget ${MAX_SECS}s exhausted, not run" >>"$TABLE"
            test_result_record FAIL "iteration $it OpenCV_$mod: time budget ${MAX_SECS}s exhausted, not run"
            ITER_DONE=0
            break
        fi
        ocv_run_module "$mod" "$BUILD_DIR" "$CWD" "$EFF_TO" "$FILTER" "$REPEAT" "$SHUFFLE" "$SEED" "$LOG_DIR" "$DATA_DIR" "$DATA_MODULES" "$EXTRA_ARGS"
        printf '%-5s %-22s %-5s %6s %6s %6s  %s\n' "$it" "$mod" "$OCV_STATUS" "$OCV_TESTS" "$OCV_PASSED" "$OCV_SECS" "$OCV_REASON" >>"$TABLE"
        case "$OCV_STATUS" in
            FAIL)
                test_result_record FAIL "iteration $it OpenCV_$mod: $OCV_REASON"
                ;;
            SKIP)
                if [ "$it" -eq 1 ]; then
                    test_result_record SKIP "OpenCV_$mod: $OCV_REASON"
                elif [ -n "$(awk -v m="$mod" '$1 == m {print $1; exit}' "$BASE")" ]; then
                    log_fail "iteration $it OpenCV_$mod: SKIP after PASS in an earlier iteration: $OCV_REASON"
                    test_result_record FAIL "iteration $it OpenCV_$mod: lost function, SKIP after PASS in an earlier iteration: $OCV_REASON"
                else
                    log_warn "iteration $it OpenCV_$mod: SKIP: $OCV_REASON"
                fi
                ;;
            PASS)
                EXECUTED=$((EXECUTED + 1))
                base="$(awk -v m="$mod" '$1 == m {print $2 " " $3}' "$BASE")"
                if [ -z "$base" ]; then
                    printf '%s %s %s\n' "$mod" "$OCV_TESTS" "$OCV_PASSED" >>"$BASE"
                    test_result_record PASS "iteration $it OpenCV_$mod: $OCV_REASON in ${OCV_SECS}s (baseline: $OCV_TESTS tests)"
                elif [ "$base" != "$OCV_TESTS $OCV_PASSED" ]; then
                    test_result_record FAIL "iteration $it OpenCV_$mod: tests/passed '$OCV_TESTS $OCV_PASSED' differ from iteration 1 '$base' with fixed seed $SEED"
                else
                    test_result_record PASS "iteration $it OpenCV_$mod: $OCV_REASON in ${OCV_SECS}s"
                fi
                ;;
        esac
    done
    if [ "$ITER_DONE" -eq 0 ]; then
        log_warn "iteration $it incomplete: --max-secs budget exhausted, stopping after $DONE_ITERS complete iterations"
        break
    fi
    IT_SECS="$(awk -v a="$IT_T0" -v b="$(ocv_now)" 'BEGIN {printf "%d", b - a + 0.99}')"
    if [ "$IT_SECS" -gt "$LONGEST_IT" ]; then LONGEST_IT="$IT_SECS"; fi
    DONE_ITERS=$it
    log_info "iteration $it done in ${IT_SECS}s (elapsed $((ELAPSED + IT_SECS))s of ${MAX_SECS}s budget)"
    it=$((it + 1))
done

MEM_END="$(meminfo_kb MemAvailable || true)"
PROCS_END="$(count_opencv_procs)"
echo "========= OpenCV module stability summary ========="
cat "$TABLE"
log_info "MemAvailable start=${MEM_START:-?} kB end=${MEM_END:-?} kB (reported only, system-wide)"
log_info "opencv_test_* processes start=${PROCS_START:-0} end=${PROCS_END:-0}"
for mod in $MODULES; do
    mres="$(awk -v m="$mod" '$2 == m && $3 == "FAIL" {f=1} $2 == m && $3 == "PASS" {p=1} END {if (f) print "FAIL"; else if (p) print "PASS"; else print "SKIP"}' "$TABLE")"
    printf 'OpenCV_%s %s\n' "$mod" "$mres" >>"$MODRES_FILE"
done
if [ "${PROCS_END:-0}" -gt "${PROCS_START:-0}" ]; then
    test_result_record FAIL "leaked opencv_test_* processes after the run: start=$PROCS_START end=$PROCS_END"
fi
if [ "$DONE_ITERS" -lt "$ITERATIONS" ]; then
    log_fail "time budget allowed only $DONE_ITERS of $ITERATIONS iterations (max-secs=$MAX_SECS, longest=${LONGEST_IT}s): raise --max-secs or lower --iterations"
    test_result_record FAIL "only $DONE_ITERS of $ITERATIONS iterations completed within --max-secs $MAX_SECS"
fi
if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
    test_result_finish FAIL "OpenCV stability failed (first: ${TEST_RESULT_FIRST_FAIL:-unknown})"
fi
if [ "$EXECUTED" -lt 1 ]; then
    test_result_finish SKIP "No OpenCV module executed: ${TEST_RESULT_FIRST_SKIP:-no module ran}"
fi
test_result_finish PASS "OpenCV stability: $EXECUTED module runs over $DONE_ITERS of $ITERATIONS iterations (repeat=$REPEAT shuffle seed=$SEED)"
