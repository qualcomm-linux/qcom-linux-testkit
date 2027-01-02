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

TESTNAME="OpenCV_Module_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
MODRES_FILE="$SCRIPT_DIR/${TESTNAME}_modules.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
: >"$MODRES_FILE" 2>/dev/null || true
trap 'ocv_kill_tree $$; test_result_finish FAIL "interrupted"' HUP INT TERM

BIN_LIST="flann img_hash rapid saliency videostab phase_unwrapping"
MAX_SECS=840
SAMPLES=3
WARMUP=1
GOAL_SECS=""
BUILD_DIR="."
CWD="."
TESTDATA_PATH=""
DATA_MODULES="$OCV_DEFAULT_DATA_MODULES"
FILTER="$OCV_DEFAULT_FILTER"
TIMEOUT_SECS=600
REPEAT=""
SHUFFLE=0
SEED=""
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
  --timeout <sec>       per-run bound (default 600)
  --max-secs <N>        stop measuring when the budget is spent (default 840, CI budget)
  --samples <N>         measured runs per module (default 3, after warm-up)
  --warmup <N>          discarded warm-up runs per module (default 1)
  --goal-secs <N>       optional: FAIL when a module median wall time exceeds N seconds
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
            --samples|--max-secs|--warmup|--goal-secs|--bin-list|--build-dir|--cwd|--testdata|--data-modules|--filter|--timeout|--repeat|--seed|--args|--log-dir|--highgui-gui)
                if [ "$#" -lt 2 ]; then
                    test_result_finish FAIL "Missing value for $1"
                fi
                case "$1" in
                    --samples) SAMPLES="$2" ;;
                    --max-secs) MAX_SECS="$2" ;;
                    --warmup) WARMUP="$2" ;;
                    --goal-secs) GOAL_SECS="$2" ;;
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
if ! is_unsigned_number "$SAMPLES" || [ "$SAMPLES" -eq 0 ]; then
    test_result_finish FAIL "--samples must be a positive integer, got '$SAMPLES'"
fi
if ! is_unsigned_number "$WARMUP"; then
    test_result_finish FAIL "--warmup must be an unsigned integer, got '$WARMUP'"
fi
if [ -n "$GOAL_SECS" ] && { ! is_unsigned_number "$GOAL_SECS" || [ "$GOAL_SECS" -eq 0 ]; }; then
    test_result_finish FAIL "--goal-secs must be a positive integer, got '$GOAL_SECS'"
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
log_info "OpenCV module KPI (gtest accuracy workload, wall time, 10 ms resolution): samples=$SAMPLES warmup=$WARMUP goal-secs=${GOAL_SECS:-none} build-dir=$BUILD_DIR cwd=$CWD filter='$FILTER' timeout=${TIMEOUT_SECS}s repeat=${REPEAT:-1} shuffle=$SHUFFLE seed=${SEED:-none}"
log_info "OPENCV_TEST_DATA_PATH=${DATA_DIR:-<unset>} data-modules='$DATA_MODULES'"
log_info "Modules: $(printf '%s' "$MODULES" | tr '\n' ' ')"

CSV="$LOG_DIR/${TESTNAME}.csv"
printf 'module,tests,samples,min_s,median_s,max_s,tests_per_s_median\n' >"$CSV"
N_PASS=0; N_FAIL=0; N_SKIP=0
T_START="$(ocv_now)"
for mod in $MODULES; do
    SAMPLE_FILE="$LOG_DIR/$mod.samples"
    : >"$SAMPLE_FILE"
    mstatus=PASS
    mreason=""
    mtests=0
    n=0
    total=$((WARMUP + SAMPLES))
    mnote=""
    short=0
    last_secs=0
    while [ "$n" -lt "$total" ]; do
        elapsed="$(awk -v a="$T_START" -v b="$(ocv_now)" 'BEGIN {printf "%d", b - a}')"
        EFF_TO="$(ocv_budget_timeout "$TIMEOUT_SECS" "$MAX_SECS" "$T_START")"
        if [ "$EFF_TO" -le 0 ] || { [ "$n" -gt 0 ] && [ $((elapsed + ${last_secs%.*} + 1)) -gt "$MAX_SECS" ]; }; then
            # A module the budget left unmeasured, or measured with fewer
            # samples than --samples, is an incomplete KPI: FAIL, never SKIP.
            if [ "$n" -eq 0 ]; then
                mstatus=FAIL
                mreason="time budget ${MAX_SECS}s used up: only $((MAX_SECS - elapsed))s left after ${elapsed}s, module not measured"
            elif [ "$n" -gt "$WARMUP" ]; then
                short=1
                mnote="; time budget ${MAX_SECS}s reached: only $((n - WARMUP)) of $SAMPLES samples taken, KPI incomplete (raise --max-secs or lower --samples)"
                log_warn "[$mod] time budget: elapsed=${elapsed}s last run=${last_secs}s max=${MAX_SECS}s: stopping after $((n - WARMUP)) of $SAMPLES samples"
            else
                mstatus=FAIL
                mreason="time budget ${MAX_SECS}s reached after ${elapsed}s before any measured sample (warm-up only)"
            fi
            break
        fi
        n=$((n + 1))
        ocv_run_module "$mod" "$BUILD_DIR" "$CWD" "$EFF_TO" "$FILTER" "$REPEAT" "$SHUFFLE" "$SEED" "$LOG_DIR" "$DATA_DIR" "$DATA_MODULES" "$EXTRA_ARGS"
        if [ "$OCV_STATUS" != PASS ]; then
            mstatus="$OCV_STATUS"
            mreason="run $n: $OCV_REASON"
            break
        fi
        if [ "$mtests" -ne 0 ] && [ "$mtests" -ne "$OCV_TESTS" ]; then
            mstatus=FAIL
            mreason="run $n executed $OCV_TESTS tests, earlier runs $mtests: invalid measurement"
            break
        fi
        mtests="$OCV_TESTS"
        last_secs="$OCV_SECS"
        if [ "$n" -le "$WARMUP" ]; then
            log_info "[$mod] warm-up run $n: ${OCV_SECS}s (discarded)"
        else
            log_info "[$mod] sample $((n - WARMUP)): ${OCV_SECS}s tests=$OCV_TESTS"
            printf '%s\n' "$OCV_SECS" >>"$SAMPLE_FILE"
        fi
    done
    if [ "$mstatus" = PASS ]; then
        sorted="$(sort -n "$SAMPLE_FILE")"
        cnt="$(printf '%s\n' "$sorted" | wc -l | tr -d ' ')"
        smin="$(printf '%s\n' "$sorted" | head -n 1)"
        smax="$(printf '%s\n' "$sorted" | tail -n 1)"
        smed="$(printf '%s\n' "$sorted" | awk -v c="$cnt" '{a[NR]=$1} END {if (c % 2) print a[(c+1)/2]; else print (a[c/2] + a[c/2+1]) / 2}')"
        tps="$(awk -v t="$mtests" -v s="$smed" 'BEGIN {if (s > 0) printf "%.1f", t / s; else print "n/a"}')"
        printf '%s,%s,%s,%s,%s,%s,%s\n' "$mod" "$mtests" "$cnt" "$smin" "$smed" "$smax" "$tps" >>"$CSV"
        mreason="tests=$mtests samples=$cnt wall s min/median/max=$smin/$smed/$smax tests/s=$tps$mnote"
        if [ "$short" -eq 1 ]; then
            mstatus=FAIL
        fi
        if [ -n "$GOAL_SECS" ] && awk -v m="$smed" -v g="$GOAL_SECS" 'BEGIN {exit !(m > g)}'; then
            mstatus=FAIL
            mreason="$mreason; median ${smed}s exceeds goal ${GOAL_SECS}s"
        fi
    fi
    printf 'OpenCV_%s %s\n' "$mod" "$mstatus" >>"$MODRES_FILE"
    case "$mstatus" in
        PASS) N_PASS=$((N_PASS + 1)) ;;
        FAIL) N_FAIL=$((N_FAIL + 1)) ;;
        *) N_SKIP=$((N_SKIP + 1)) ;;
    esac
    test_result_record "$mstatus" "OpenCV_$mod: $mreason"
done

echo "========= OpenCV module KPI (gtest accuracy workload, wall time) ========="
cat "$CSV"
for sf in "$LOG_DIR"/*.samples; do
    [ -f "$sf" ] || continue
    echo "samples $(basename "$sf" .samples) (s): $(tr '\n' ' ' <"$sf")"
done
echo "Totals: PASS=$N_PASS FAIL=$N_FAIL SKIP=$N_SKIP"

if [ "$N_FAIL" -gt 0 ]; then
    test_result_finish FAIL "$N_FAIL OpenCV module KPI measurements failed (first: ${TEST_RESULT_FIRST_FAIL:-unknown})"
fi
if [ "$N_PASS" -ge 1 ]; then
    test_result_finish PASS "OpenCV KPI measured for $N_PASS modules, results in $CSV"
fi
test_result_finish SKIP "No OpenCV module measured: ${TEST_RESULT_FIRST_SKIP:-no module selected}"
