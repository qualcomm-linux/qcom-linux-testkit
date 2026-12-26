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
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
MODRES_FILE="$SCRIPT_DIR/${TESTNAME}_modules.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
: >"$MODRES_FILE" 2>/dev/null || true
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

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
  --max-secs <N>        stop starting modules after N seconds, remaining ones SKIP "time budget" (default 840, CI budget)
  --min-pass <N>        FAIL when fewer than N modules PASS (default: at least 1 executed)
  --repeat <N>  --shuffle [0|1]  --seed <N>  --args "<extra gtest args>"
  --log-dir <dir>       per-module logs (default ./results/$TESTNAME)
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
            --bin-list|--build-dir|--cwd|--testdata|--data-modules|--filter|--timeout|--repeat|--seed|--min-pass|--max-secs|--args|--log-dir)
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
if [ -z "$DATA_MODULES" ]; then DATA_MODULES="$OCV_DEFAULT_DATA_MODULES"; fi
MODULES="$(ocv_normalize_modules "$BIN_LIST")" || test_result_finish FAIL "Invalid --bin-list: $BIN_LIST"
if [ -z "$MODULES" ]; then
    test_result_finish FAIL "--bin-list selects no module"
fi
mkdir -p "$LOG_DIR" || test_result_finish FAIL "Cannot create log dir $LOG_DIR"

DATA_DIR="$(ocv_find_testdata "$TESTDATA_PATH")"
log_info "OpenCV accuracy matrix: build-dir=$BUILD_DIR cwd=$CWD filter='$FILTER' timeout=${TIMEOUT_SECS}s repeat=${REPEAT:-1} shuffle=$SHUFFLE seed=${SEED:-none}"
log_info "OPENCV_TEST_DATA_PATH=${DATA_DIR:-<unset>} data-modules='$DATA_MODULES'"
log_info "Modules: $(printf '%s' "$MODULES" | tr '\n' ' ')"

N_PASS=0; N_FAIL=0; N_SKIP=0
TABLE="$LOG_DIR/${TESTNAME}.table"
printf '%-22s %-5s %6s %6s %6s %6s  %s\n' MODULE RES TESTS PASSED SKIPPD SECS REASON >"$TABLE"
T_START="$(ocv_now)"
BUDGET_HIT=0
for mod in $MODULES; do
    ELAPSED="$(awk -v a="$T_START" -v b="$(ocv_now)" 'BEGIN {printf "%d", b - a}')"
    if [ "$ELAPSED" -ge "$MAX_SECS" ]; then
        if [ "$BUDGET_HIT" -eq 0 ]; then
            log_warn "time budget: elapsed=${ELAPSED}s max=${MAX_SECS}s: remaining modules are skipped"
            BUDGET_HIT=1
        fi
        OCV_REASON="time budget ${MAX_SECS}s reached after ${ELAPSED}s, module not run"
        printf 'OpenCV_%s SKIP\n' "$mod" >>"$MODRES_FILE"
        printf '%-22s %-5s %6s %6s %6s %6s  %s\n' "$mod" SKIP 0 0 0 0 "$OCV_REASON" >>"$TABLE"
        N_SKIP=$((N_SKIP + 1))
        test_result_record SKIP "OpenCV_$mod: $OCV_REASON"
        continue
    fi
    ocv_run_module "$mod" "$BUILD_DIR" "$CWD" "$TIMEOUT_SECS" "$FILTER" "$REPEAT" "$SHUFFLE" "$SEED" "$LOG_DIR" "$DATA_DIR" "$DATA_MODULES" "$EXTRA_ARGS"
    printf 'OpenCV_%s %s\n' "$mod" "$OCV_STATUS" >>"$MODRES_FILE"
    printf '%-22s %-5s %6s %6s %6s %6s  %s\n' "$mod" "$OCV_STATUS" "$OCV_TESTS" "$OCV_PASSED" "$OCV_SKIPPED" "$OCV_SECS" "$OCV_REASON" >>"$TABLE"
    case "$OCV_STATUS" in
        PASS) N_PASS=$((N_PASS + 1)) ;;
        FAIL) N_FAIL=$((N_FAIL + 1)) ;;
        *) N_SKIP=$((N_SKIP + 1)) ;;
    esac
    test_result_record "$OCV_STATUS" "OpenCV_$mod: $OCV_REASON"
done

echo "========= OpenCV module accuracy summary ========="
cat "$TABLE"
echo "Totals: PASS=$N_PASS FAIL=$N_FAIL SKIP=$N_SKIP"
N_REQ=$((N_PASS + N_FAIL + N_SKIP))
echo "Coverage: executed $((N_PASS + N_FAIL)) of $N_REQ requested modules (skipped $N_SKIP)"
if [ "$N_SKIP" -gt 0 ]; then
    log_warn "$N_SKIP of $N_REQ requested OpenCV modules were skipped (first: ${TEST_RESULT_FIRST_SKIP:-see table})"
fi
if [ -n "$MIN_PASS" ] && [ "$N_FAIL" -eq 0 ] && [ "$N_PASS" -lt "$MIN_PASS" ]; then
    test_result_finish FAIL "Only $N_PASS OpenCV modules passed, --min-pass requires $MIN_PASS (first skip: ${TEST_RESULT_FIRST_SKIP:-none})"
fi

if [ "$N_FAIL" -gt 0 ]; then
    test_result_finish FAIL "$N_FAIL of $((N_PASS + N_FAIL + N_SKIP)) OpenCV modules failed (first: ${TEST_RESULT_FIRST_FAIL:-unknown})"
fi
if [ "$N_PASS" -ge 1 ]; then
    test_result_finish PASS "OpenCV accuracy: $N_PASS of $N_REQ requested modules passed, $N_SKIP skipped"
fi
test_result_finish SKIP "No OpenCV module executed: ${TEST_RESULT_FIRST_SKIP:-no module selected}"
