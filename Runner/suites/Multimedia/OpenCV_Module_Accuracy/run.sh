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

TESTNAME="OpenCV_Module_Accuracy"
# --res-suffix names the result files and the suite testcase of one definition, so the
# split definitions (imgproc, core shards) publish distinct results. It is read before
# test_result_init, which needs the final name.
RES_SUFFIX=""
ocv_prev=""
for ocv_a in "$@"; do
    if [ "$ocv_prev" = "--res-suffix" ]; then
        RES_SUFFIX="$ocv_a"
    fi
    ocv_prev="$ocv_a"
done
case "$RES_SUFFIX" in
    *[!A-Za-z0-9_]*)
        echo "[ERROR] --res-suffix must match [A-Za-z0-9_]*, got '$RES_SUFFIX'" >&2
        exit 1
        ;;
esac
TESTNAME="$TESTNAME${RES_SUFFIX:+_$RES_SUFFIX}"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
MODRES_FILE="$SCRIPT_DIR/${TESTNAME}_modules.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
: >"$MODRES_FILE" 2>/dev/null || true
trap 'ocv_kill_tree $$; test_result_finish FAIL "interrupted"' HUP INT TERM

SHARD=""
BIN_LIST="$OCV_DEFAULT_MODULES"
BUILD_DIR="."
CWD="."
TESTDATA_PATH=""
DATA_MODULES="$OCV_DEFAULT_DATA_MODULES"
FILTER="$OCV_DEFAULT_FILTER"
TIMEOUT_SECS=600
REPEAT=""
SHUFFLE=0
SEED=""
MIN_PASS=""
MAX_SECS=840
EXTRA_ARGS=""
LOG_DIR="${LOG_DIR:-$PWD/results/$TESTNAME}"
HIGHGUI_GUI="$OCV_HIGHGUI_GUI"

print_usage() {
    cat <<USAGE
Usage: $0 [options]
  --bin-list "<mods>"   modules (core or opencv_test_core), default: all 35 accuracy modules
  --build-dir <dir>     where opencv_test_* live (also searched: <dir>/bin, PATH)
  --cwd <dir>           working directory of the binaries (default .)
  --testdata <dir>      OPENCV_TEST_DATA_PATH (default: env, then well-known dirs)
  --data-modules "<m>"  modules that need opencv_extra data (SKIP when data is missing)
  --filter <pattern>    gtest filter (default "$OCV_DEFAULT_FILTER", skips network GOTURN)
  --timeout <sec>       per-module bound (default 600)
  --max-secs <N>        whole-run budget: each module gets min(--timeout, remaining); a module cut by
                        the budget or not started for lack of it is a FAIL (default 840, CI budget)
  --shard K/N           run shard K of N of every module (gtest sharding); testcases are
                        OpenCV_<module>_shard<K>of<N> (default: no sharding)
  --res-suffix <name>   result files and suite testcase ${TESTNAME}_<name> (default: none)
  --min-pass <N>        FAIL when fewer than N modules PASS (default: at least 1 executed)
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
            --bin-list|--build-dir|--cwd|--testdata|--data-modules|--filter|--timeout|--repeat|--seed|--min-pass|--max-secs|--args|--log-dir|--highgui-gui|--shard|--res-suffix)
                if [ "$#" -lt 2 ]; then
                    test_result_finish FAIL "Missing value for $1"
                fi
                case "$1" in
                    --bin-list) BIN_LIST="$2" ;;
                    --build-dir) BUILD_DIR="$2" ;;
                    --cwd) CWD="$2" ;;
                    --testdata) TESTDATA_PATH="$2" ;;
                    --data-modules) DATA_MODULES="$2" ;;
                    --filter) FILTER="$2" ;;
                    --timeout) TIMEOUT_SECS="$2" ;;
                    --repeat) REPEAT="$2" ;;
                    --seed) SEED="$2" ;;
                    --min-pass) MIN_PASS="$2" ;;
                    --max-secs) MAX_SECS="$2" ;;
                    --args) EXTRA_ARGS="$2" ;;
                    --log-dir) LOG_DIR="$2" ;;
                    --highgui-gui) HIGHGUI_GUI="$2" ;;
                    --shard) SHARD="$2" ;;
                    --res-suffix) ;;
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
if [ -n "$MIN_PASS" ] && ! is_unsigned_number "$MIN_PASS"; then
    test_result_finish FAIL "--min-pass must be an unsigned integer, got '$MIN_PASS'"
fi
if ! is_unsigned_number "$MAX_SECS" || [ "$MAX_SECS" -eq 0 ]; then
    test_result_finish FAIL "--max-secs must be a positive integer, got '$MAX_SECS'"
fi
if [ -n "$SEED" ] && ! is_unsigned_number "$SEED"; then
    test_result_finish FAIL "--seed must be an unsigned integer, got '$SEED'"
fi
if [ -n "$SHARD" ] && ! ocv_parse_shard "$SHARD"; then
    test_result_finish FAIL "--shard must be K/N with 1 <= K <= N, got '$SHARD'"
fi
# shellcheck disable=SC2034 # read by ocv_run_module (lib_opencv.sh)
OCV_SHARD="$SHARD"
CASE_SUFFIX=""
if [ -n "$SHARD" ]; then
    # shellcheck disable=SC2153 # set by ocv_parse_shard (lib_opencv.sh)
    CASE_SUFFIX="_shard${OCV_SHARD_K}of${OCV_SHARD_N}"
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
log_info "OpenCV accuracy matrix: build-dir=$BUILD_DIR cwd=$CWD filter='$FILTER' timeout=${TIMEOUT_SECS}s max-secs=${MAX_SECS}s shard=${SHARD:-none} repeat=${REPEAT:-1} shuffle=$SHUFFLE seed=${SEED:-none}"
log_info "OPENCV_TEST_DATA_PATH=${DATA_DIR:-<unset>} data-modules='$DATA_MODULES'"
log_info "Modules: $(printf '%s' "$MODULES" | tr '\n' ' ')"

N_PASS=0; N_FAIL=0; N_SKIP=0
TABLE="$LOG_DIR/${TESTNAME}.table"
printf '%-22s %-5s %6s %6s %6s %6s  %s\n' MODULE RES TESTS PASSED SKIPPD SECS REASON >"$TABLE"
T_START="$(ocv_now)"
BUDGET_HIT=0
NOT_RUN=""
for mod in $MODULES; do
    CASE="OpenCV_$mod$CASE_SUFFIX"
    ELAPSED="$(awk -v a="$T_START" -v b="$(ocv_now)" 'BEGIN {printf "%d", b - a}')"
    EFF_TO="$(ocv_budget_timeout "$TIMEOUT_SECS" "$MAX_SECS" "$T_START")"
    if [ "$EFF_TO" -le 0 ]; then
        if [ "$BUDGET_HIT" -eq 0 ]; then
            log_warn "time budget: elapsed=${ELAPSED}s max=${MAX_SECS}s: remaining modules are not run and FAIL"
            BUDGET_HIT=1
        fi
        # A module the budget left unrun is missing coverage caused by the run
        # configuration, never a SKIP: raise --max-secs or split the module list.
        OCV_REASON="time budget ${MAX_SECS}s used up: only $((MAX_SECS - ELAPSED))s left after ${ELAPSED}s (under 5 s), module not run"
        printf '%s FAIL\n' "$CASE" >>"$MODRES_FILE"
        printf '%-22s %-5s %6s %6s %6s %6s  %s\n' "$mod" FAIL 0 0 0 0 "$OCV_REASON" >>"$TABLE"
        N_FAIL=$((N_FAIL + 1))
        NOT_RUN="$NOT_RUN $mod"
        test_result_record FAIL "$CASE: $OCV_REASON"
        continue
    fi
    # Capped only when the budget takes more than the 5 s granularity of
    # ocv_budget_timeout off --timeout: with --timeout equal to --max-secs
    # the first module keeps its full timeout.
    CAPPED=0
    if [ $((EFF_TO + 5)) -lt "$TIMEOUT_SECS" ]; then
        CAPPED=1
        log_info "[$mod] per-run timeout capped to ${EFF_TO}s by the --max-secs budget (elapsed ${ELAPSED}s of ${MAX_SECS}s)"
    fi
    ocv_run_module "$mod" "$BUILD_DIR" "$CWD" "$EFF_TO" "$FILTER" "$REPEAT" "$SHUFFLE" "$SEED" "$LOG_DIR" "$DATA_DIR" "$DATA_MODULES" "$EXTRA_ARGS"
    # A run cut by the capped timeout is incomplete: it stays the timeout FAIL,
    # and the reason names the budget that capped it.
    case "$OCV_REASON" in
        "timeout after "*)
            if [ "$CAPPED" -eq 1 ]; then
                OCV_REASON="$OCV_REASON; capped by the --max-secs ${MAX_SECS}s budget (--timeout ${TIMEOUT_SECS}s), module incomplete"
                NOT_RUN="$NOT_RUN $mod"
            fi
            ;;
    esac
    case "$OCV_STATUS" in
        SKIP) NOT_RUN="$NOT_RUN $mod" ;;
    esac
    printf '%s %s\n' "$CASE" "$OCV_STATUS" >>"$MODRES_FILE"
    printf '%-22s %-5s %6s %6s %6s %6s  %s\n' "$mod" "$OCV_STATUS" "$OCV_TESTS" "$OCV_PASSED" "$OCV_SKIPPED" "$OCV_SECS" "$OCV_REASON" >>"$TABLE"
    case "$OCV_STATUS" in
        PASS) N_PASS=$((N_PASS + 1)) ;;
        FAIL) N_FAIL=$((N_FAIL + 1)) ;;
        *) N_SKIP=$((N_SKIP + 1)) ;;
    esac
    test_result_record "$OCV_STATUS" "$CASE: $OCV_REASON"
done

echo "========= OpenCV module accuracy summary ========="
cat "$TABLE"
echo "Totals: PASS=$N_PASS FAIL=$N_FAIL SKIP=$N_SKIP"
N_REQ=$((N_PASS + N_FAIL + N_SKIP))
echo "Coverage: executed $((N_PASS + N_FAIL)) of $N_REQ requested modules (skipped $N_SKIP)"
if [ "$N_SKIP" -gt 0 ]; then
    log_warn "$N_SKIP of $N_REQ requested OpenCV modules were skipped (first: ${TEST_RESULT_FIRST_SKIP:-see table})"
    log_warn "modules not run or cut short:${NOT_RUN:- see table}"
fi
if [ -n "$MIN_PASS" ] && [ "$N_FAIL" -eq 0 ] && [ "$N_PASS" -lt "$MIN_PASS" ]; then
    test_result_finish FAIL "Only $N_PASS OpenCV modules passed, --min-pass requires $MIN_PASS (first skip: ${TEST_RESULT_FIRST_SKIP:-none})"
fi

if [ "$N_FAIL" -gt 0 ]; then
    test_result_finish FAIL "$N_FAIL of $((N_PASS + N_FAIL + N_SKIP)) OpenCV modules failed (first: ${TEST_RESULT_FIRST_FAIL:-unknown})"
fi
if [ "$N_PASS" -ge 1 ]; then
    test_result_finish PASS "OpenCV accuracy: $N_PASS of $N_REQ requested modules passed, $N_SKIP skipped (not run:${NOT_RUN:- none})"
fi
test_result_finish SKIP "No OpenCV module executed: ${TEST_RESULT_FIRST_SKIP:-no module selected}"
