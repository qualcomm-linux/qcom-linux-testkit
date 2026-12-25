#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
# Run off-screen glmark2-es2-wayland alongside weston-simple-egl on one Weston.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TESTNAME="Weston_Glmark2_Concurrency"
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

SIZE="${SIZE:-1920x1080}"
DURATION="${DURATION:-5}"
SCENES="${SCENES:-build,texture,shading,bump,effect2d,pulsar}"
MIN_OVERLAP_PCT="${MIN_OVERLAP_PCT:-90}"
GRAPHICS_MODE="${GRAPHICS_MODE:-default}"
WAIT_SECS="${WAIT_SECS:-10}"
ALLOW_RELAUNCH="${ALLOW_RELAUNCH:-0}"
OUTDIR="$SCRIPT_DIR/results/$TESTNAME"

usage() {
    cat <<EOF_USAGE
Usage: $0 [options]
  --duration SEC     per-scene glmark2 duration (default 5)
  --scenes LIST      comma list of scenes (default: 6 scenes)
  --min-overlap PCT  share of the glmark2 run that must overlap the
                     weston-simple-egl run (default 90)
  --base | --overlay | --auto   graphics stack (default: by distro)
  --wait-secs N      Weston readiness wait (default 10)
  --allow-relaunch   allow managed Weston relaunch
  -h, --help
glmark2 runs off-screen while weston-simple-egl presents on the same Weston.
EOF_USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

while [ "$#" -gt 0 ]; do
    case "$1" in
        --duration|--scenes|--min-overlap|--wait-secs)
            if [ "$#" -lt 2 ]; then
                usage
                test_result_finish FAIL "option $1 needs a value"
            fi
            case "$1" in
                --duration) DURATION="$2" ;;
                --scenes) SCENES="$2" ;;
                --min-overlap) MIN_OVERLAP_PCT="$2" ;;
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

case "$DURATION" in ''|*[!0-9]*|0) test_result_finish FAIL "--duration must be a positive integer, got '$DURATION'" ;; esac
case "$WAIT_SECS" in ''|*[!0-9]*|0) test_result_finish FAIL "--wait-secs must be a positive integer, got '$WAIT_SECS'" ;; esac
case "$MIN_OVERLAP_PCT" in ''|*[!0-9]*) test_result_finish FAIL "--min-overlap must be a percentage, got '$MIN_OVERLAP_PCT'" ;; esac
[ "$MIN_OVERLAP_PCT" -le 100 ] || test_result_finish FAIL "--min-overlap must be at most 100, got '$MIN_OVERLAP_PCT'"

SCENE_COUNT="$(display_glmark2_scene_count "$SCENES")"
GLMARK_TIMEOUT=$((SCENE_COUNT * DURATION + 30))
EGL_TIMEOUT=$((SCENE_COUNT * DURATION + 45))
EGL_PID=""

# cleanup: stop the glmark2 poller and the managed client, then reap the
# weston-simple-egl launcher this runner started.
cleanup() {
    display_glmark2_hold_watch_stop
    managed_timeout_cancel_bounded 3
    if [ -n "$EGL_PID" ]; then
        if command -v pkill >/dev/null 2>&1; then
            pkill -P "$EGL_PID" 2>/dev/null || true
        fi
        kill "$EGL_PID" 2>/dev/null || true
        wait "$EGL_PID" 2>/dev/null || true
        EGL_PID=""
    fi
    return 0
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
        test_result_finish FAIL "$TESTNAME interrupted"
    )
    exit "$interrupt_status"
}
trap 'interrupt_run 129' HUP
trap 'interrupt_run 130' INT
trap 'interrupt_run 143' TERM

rm -rf "$OUTDIR"
mkdir -p "$OUTDIR" || test_result_finish FAIL "cannot create $OUTDIR"

log_info "-------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "scenes=$SCENE_COUNT duration=${DURATION}s glmark2_timeout=${GLMARK_TIMEOUT}s egl_timeout=${EGL_TIMEOUT}s min_overlap=${MIN_OVERLAP_PCT}% mode=$GRAPHICS_MODE"

# weston-simple-egl presents on the display, so a connected output is required.
display_glmark2_setup "$TESTNAME" "$GRAPHICS_MODE" 1 "$WAIT_SECS" "$ALLOW_RELAUNCH"
setup_rc=$?
case "$setup_rc" in
    0) ;;
    2) test_result_finish SKIP "$DISPLAY_GLMARK2_REASON" ;;
    *) test_result_finish FAIL "$DISPLAY_GLMARK2_REASON" ;;
esac
log_info "os=$DISPLAY_GLMARK2_OS_ID flavour=$DISPLAY_BUILD_FLAVOUR gpu_hold_device=${DISPLAY_GLMARK2_HOLD_DEVICE:-<not required>}"

if ! command -v weston-simple-egl >/dev/null 2>&1 &&
   command -v pkg_ensure_command >/dev/null 2>&1; then
    pkg_ensure_command weston-simple-egl >/dev/null 2>&1 || true
    hash -r 2>/dev/null || true
fi
if ! command -v weston-simple-egl >/dev/null 2>&1; then
    test_result_finish SKIP "weston-simple-egl is not installed and package recovery did not provide it"
fi

EGL_ARGS=""
if weston-simple-egl -h 2>&1 | grep -Eq '(^|[[:space:]])-b([[:space:]]|$)'; then
    EGL_ARGS="-b"
fi
# weston-simple-egl prints FPS lines through stdio. Redirected to a file they
# stay in a block buffer that the deadline SIGTERM discards, so force line
# buffering.
EGL_CMD="weston-simple-egl"
EGL_FPS_OBSERVABLE=1
if command -v stdbuf >/dev/null 2>&1; then
    EGL_CMD="stdbuf -oL -eL weston-simple-egl"
else
    EGL_FPS_OBSERVABLE=0
    log_warn "stdbuf is unavailable, weston-simple-egl FPS lines may be lost at the deadline"
fi
EGL_LOG="$OUTDIR/weston-simple-egl.log"
EGL_STATE="$OUTDIR/weston-simple-egl.state"
: >"$EGL_STATE"

# The launcher subshell keeps its own managed-timeout state. The client is
# continuous, so reaching the deadline is its normal end.
(
    start="$(get_monotonic_seconds)"
    # shellcheck disable=SC2086 # EGL_CMD and EGL_ARGS are plain words.
    display_glmark2_exec "$EGL_LOG" "$EGL_TIMEOUT" $EGL_CMD $EGL_ARGS
    launch=$?
    end="$(get_monotonic_seconds)"
    printf 'start=%s end=%s rc=%s expired=%s launch=%s\n' "$start" "$end" \
        "${DISPLAY_GLMARK2_RC:-?}" "${DISPLAY_GLMARK2_EXPIRED:-?}" "$launch" >"$EGL_STATE"
) &
EGL_PID=$!
log_info "weston-simple-egl started (pid $EGL_PID, args '${EGL_ARGS:-<none>}', ${EGL_TIMEOUT}s), glmark2 follows in 3s"
sleep 3

gl_start="$(get_monotonic_seconds)"
# shellcheck disable=SC2046,SC2086 # Benchmark arguments hold no spaces inside a word.
display_glmark2_run_once concurrent "$OUTDIR" "$GLMARK_TIMEOUT" "$SCENE_COUNT" "" \
    --off-screen $(display_glmark2_bench_args "$DURATION" "$SCENES")
gl_rc=$?
gl_end="$(get_monotonic_seconds)"
gl_reason="$DISPLAY_GLMARK2_REASON"
gl_score="$DISPLAY_GLMARK2_SCORE"

wait "$EGL_PID" 2>/dev/null || true
EGL_PID=""

log_info "weston-simple-egl state: $(cat "$EGL_STATE")"
egl_start="$(sed -n 's/.*start=\([0-9]*\).*/\1/p' "$EGL_STATE")"
egl_end="$(sed -n 's/.*end=\([0-9]*\).*/\1/p' "$EGL_STATE")"
egl_expired="$(sed -n 's/.*expired=\([0-9?]*\).*/\1/p' "$EGL_STATE")"
egl_rc="$(sed -n 's/.* rc=\([0-9?]*\).*/\1/p' "$EGL_STATE")"

case "$gl_rc" in
    0) test_result_record PASS "glmark2 off-screen under load: score=$gl_score, $DISPLAY_GLMARK2_SCENES scenes with FPS" ;;
    3) test_result_finish SKIP "$gl_reason" ;;
    *) test_result_record FAIL "glmark2 beside weston-simple-egl: $gl_reason" ;;
esac

if [ -z "$egl_start" ] || [ -z "$egl_end" ]; then
    test_result_record FAIL "weston-simple-egl launcher left no timing state: '$(cat "$EGL_STATE")'"
else
    if [ "$egl_expired" = 1 ]; then
        test_result_record PASS "weston-simple-egl ran to its ${EGL_TIMEOUT}s deadline"
    else
        test_result_record FAIL "weston-simple-egl ended before its deadline: rc=$egl_rc expired=$egl_expired"
        log_info "weston-simple-egl output tail:"
        tail -n 20 "$EGL_LOG" 2>/dev/null | while IFS= read -r line; do
            log_info "  $line"
        done
    fi

    if display_parse_fps_log "$EGL_LOG" &&
       [ "${DISPLAY_FPS_COUNT:-0}" -ge 1 ] &&
       awk -v a="$DISPLAY_FPS_AVG" 'BEGIN { exit !(a + 0 > 0) }'; then
        test_result_record PASS "weston-simple-egl reported FPS while glmark2 ran: samples=$DISPLAY_FPS_COUNT avg=$DISPLAY_FPS_AVG min=$DISPLAY_FPS_MIN max=$DISPLAY_FPS_MAX"
    elif [ "$EGL_FPS_OBSERVABLE" -eq 0 ] && [ "${DISPLAY_FPS_COUNT:-0}" -eq 0 ]; then
        test_result_record SKIP "stdbuf missing, weston-simple-egl FPS unobservable (block-buffered output lost at the deadline): samples=${DISPLAY_FPS_COUNT:-0}"
    else
        test_result_record FAIL "weston-simple-egl reported no positive FPS: samples=${DISPLAY_FPS_COUNT:-0} avg=${DISPLAY_FPS_AVG:--}"
        tail -n 20 "$EGL_LOG" 2>/dev/null | while IFS= read -r line; do
            log_info "  $line"
        done
    fi

    gl_len=$((gl_end - gl_start))
    pct="$(display_glmark2_overlap_pct "$gl_start" "$gl_end" "$egl_start" "$egl_end")"
    ov_len=$((gl_len * pct / 100))
    log_info "overlap: glmark2 ${gl_start}-${gl_end}s (${gl_len}s), weston-simple-egl ${egl_start}-${egl_end}s, intersection ~${ov_len}s = ${pct}% of the glmark2 run"
    if [ "$pct" -ge "$MIN_OVERLAP_PCT" ]; then
        test_result_record PASS "clients overlapped for ${pct}% of the glmark2 run (goal ${MIN_OVERLAP_PCT}%)"
    else
        test_result_record FAIL "clients overlapped for only ${pct}% of the glmark2 run (goal ${MIN_OVERLAP_PCT}%)"
    fi
fi

test_result_finish
