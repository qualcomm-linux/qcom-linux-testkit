#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
# Validate glmark2-es2-wayland under Weston in one window variant: every scene
# reports FPS, the score is numeric, the renderer is the Qualcomm GPU driver.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TESTNAME="Weston_Glmark2_Functional_Validation"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"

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
    echo "$TESTNAME FAIL" >"$RES_FILE" 2>/dev/null || true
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
. "$TOOLS/lib_display.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_glmark2.sh"
if [ -r "$TOOLS/lib_pkg_provider.sh" ]; then
    # shellcheck disable=SC1090,SC1091
    . "$TOOLS/lib_pkg_provider.sh"
fi

LC_ALL=C
export LC_ALL
cd "$SCRIPT_DIR" || exit 1

VARIANT="${VARIANT:-default}"
SIZE="${SIZE:-1920x1080}"
DURATION="${DURATION:-5}"
SCENES="${SCENES:-auto}"
MIN_SCORE="${MIN_SCORE:-}"
GRAPHICS_MODE="${GRAPHICS_MODE:-default}"
WAIT_SECS="${WAIT_SECS:-10}"
ALLOW_RELAUNCH="${ALLOW_RELAUNCH:-0}"
GLMARK_TIMEOUT="${GLMARK_TIMEOUT:-auto}"
OUTDIR="$SCRIPT_DIR/results/$TESTNAME"

usage() {
    cat <<EOF_USAGE
Usage: $0 [options]
  --variant NAME     default, fullscreen, size, offscreen or offscreen-size
  --size WxH         surface size for the size variants (default 1920x1080)
  --duration SEC     per-scene duration (default 5)
  --scenes LIST      comma list of scenes or auto for the 16 default scenes
  --min-score N      optional lower bound for the glmark2 Score
  --timeout SEC      client deadline, or auto (scenes * duration + 60)
  --base | --overlay | --auto   graphics stack (default: by distro)
  --wait-secs N      Weston readiness wait (default 10)
  --allow-relaunch   allow managed Weston relaunch
  -h, --help
Result: ${TESTNAME}_<variant>.res (names: Default, Fullscreen, Size,
Offscreen, Offscreen_Size). Onscreen variants SKIP without a connected display.
EOF_USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

while [ "$#" -gt 0 ]; do
    case "$1" in
        --variant|--size|--duration|--scenes|--min-score|--timeout|--wait-secs)
            if [ "$#" -lt 2 ]; then
                usage
                test_result_finish FAIL "option $1 needs a value"
            fi
            case "$1" in
                --variant) VARIANT="$2" ;;
                --size) SIZE="$2" ;;
                --duration) DURATION="$2" ;;
                --scenes) SCENES="$2" ;;
                --min-score) MIN_SCORE="$2" ;;
                --timeout) GLMARK_TIMEOUT="$2" ;;
                --wait-secs) WAIT_SECS="$2" ;;
            esac
            shift 2
            ;;
        --base) GRAPHICS_MODE=base; shift ;;
        --overlay) GRAPHICS_MODE=overlay; shift ;;
        --auto) GRAPHICS_MODE=auto; shift ;;
        --allow-relaunch) ALLOW_RELAUNCH=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *)
            usage
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

case "$VARIANT" in
    default) RESULT_SUFFIX="Default" ;;
    fullscreen) RESULT_SUFFIX="Fullscreen" ;;
    size) RESULT_SUFFIX="Size" ;;
    offscreen) RESULT_SUFFIX="Offscreen" ;;
    offscreen-size) RESULT_SUFFIX="Offscreen_Size" ;;
    *) test_result_finish FAIL "unknown variant '$VARIANT'" ;;
esac
RESULT_NAME="${TESTNAME}_${RESULT_SUFFIX}"
RES_FILE="$SCRIPT_DIR/${RESULT_NAME}.res"
test_result_init "$RESULT_NAME" "$RES_FILE" || exit 1

case "$DURATION" in ''|*[!0-9]*|0) test_result_finish FAIL "--duration must be a positive integer, got '$DURATION'" ;; esac
case "$WAIT_SECS" in ''|*[!0-9]*|0) test_result_finish FAIL "--wait-secs must be a positive integer, got '$WAIT_SECS'" ;; esac
case "$SIZE" in [0-9]*x[0-9]*) ;; *) test_result_finish FAIL "--size must be WxH, got '$SIZE'" ;; esac
case "$MIN_SCORE" in ''|[0-9]*) ;; *) test_result_finish FAIL "--min-score must be a number, got '$MIN_SCORE'" ;; esac
case "$MIN_SCORE" in *[!0-9.]*) test_result_finish FAIL "--min-score must be a number, got '$MIN_SCORE'" ;; esac

[ "$SCENES" != auto ] || SCENES="$(display_glmark2_default_scenes)"
SCENE_COUNT="$(display_glmark2_scene_count "$SCENES")"
if [ "$GLMARK_TIMEOUT" = auto ]; then
    GLMARK_TIMEOUT=$((SCENE_COUNT * DURATION + 60))
fi
case "$GLMARK_TIMEOUT" in ''|*[!0-9]*|0) test_result_finish FAIL "--timeout must be auto or a positive integer, got '$GLMARK_TIMEOUT'" ;; esac

cleanup() {
    display_glmark2_hold_watch_stop
    managed_timeout_cancel_bounded 3
}
# shellcheck disable=SC2034 # Consumed by the shared result finalizer.
TEST_RESULT_CLEANUP=cleanup
# interrupt_run <exit-status>
# Restore owned state, then publish FAIL before preserving the signal status.
interrupt_run() {
    interrupt_status="$1"
    if ! cleanup; then
        test_result_record FAIL "client cleanup failed during interruption"
    fi
    (
        # shellcheck disable=SC2034 # Consumed by the shared result finalizer.
        TEST_RESULT_CLEANUP=""
        test_result_finish FAIL "$RESULT_NAME interrupted"
    )
    exit "$interrupt_status"
}
trap 'interrupt_run 129' HUP
trap 'interrupt_run 130' INT
trap 'interrupt_run 143' TERM

rm -rf "$OUTDIR"
mkdir -p "$OUTDIR" || test_result_finish FAIL "cannot create $OUTDIR"

WINDOW_ARGS="$(display_glmark2_variant_args "$VARIANT" "$SIZE")"
if display_glmark2_variant_onscreen "$VARIANT"; then ONSCREEN=1; else ONSCREEN=0; fi
SURFACE=""
case "$VARIANT" in size|offscreen-size) SURFACE="$SIZE" ;; esac

log_info "-------------------------------------------------------------------"
log_info "Starting $RESULT_NAME"
log_info "variant=$VARIANT window_args='${WINDOW_ARGS:-<none>}' onscreen=$ONSCREEN scenes=$SCENE_COUNT duration=${DURATION}s timeout=${GLMARK_TIMEOUT}s min_score=${MIN_SCORE:-<none>} mode=$GRAPHICS_MODE"

display_glmark2_setup "$TESTNAME" "$GRAPHICS_MODE" "$ONSCREEN" "$WAIT_SECS" "$ALLOW_RELAUNCH"
setup_rc=$?
case "$setup_rc" in
    0) ;;
    2) test_result_finish SKIP "$DISPLAY_GLMARK2_REASON" ;;
    *) test_result_finish FAIL "$DISPLAY_GLMARK2_REASON" ;;
esac
log_info "os=$DISPLAY_GLMARK2_OS_ID flavour=$DISPLAY_BUILD_FLAVOUR gpu_hold_device=${DISPLAY_GLMARK2_HOLD_DEVICE:-<not required>}"

# shellcheck disable=SC2046,SC2086 # Window and benchmark arguments hold no spaces inside a word.
display_glmark2_run_once "$VARIANT" "$OUTDIR" "$GLMARK_TIMEOUT" "$SCENE_COUNT" "$SURFACE" \
    $WINDOW_ARGS $(display_glmark2_bench_args "$DURATION" "$SCENES")
run_rc=$?
case "$run_rc" in
    0)
        test_result_record PASS "$VARIANT: $DISPLAY_GLMARK2_SCENES scenes with FPS, score=$DISPLAY_GLMARK2_SCORE, renderer='$DISPLAY_GLMARK2_RENDERER'"
        ;;
    3)
        test_result_finish SKIP "$DISPLAY_GLMARK2_REASON"
        ;;
    *)
        test_result_record FAIL "$DISPLAY_GLMARK2_REASON"
        ;;
esac

if [ "$run_rc" -eq 0 ] && [ -n "$MIN_SCORE" ]; then
    if awk -v s="$DISPLAY_GLMARK2_SCORE" -v m="$MIN_SCORE" 'BEGIN { exit !(s + 0 >= m + 0) }'; then
        test_result_record PASS "score $DISPLAY_GLMARK2_SCORE meets MIN_SCORE $MIN_SCORE"
    else
        test_result_record FAIL "score $DISPLAY_GLMARK2_SCORE is below MIN_SCORE $MIN_SCORE"
    fi
fi

test_result_finish
