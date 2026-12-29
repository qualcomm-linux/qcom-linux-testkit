#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
# Repeat full glmark2-es2-wayland runs under Weston and check score spread and health.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TESTNAME="Weston_Glmark2_Stability"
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
ITERATIONS="${ITERATIONS:-3}"
DURATION="${DURATION:-5}"
SCENES="${SCENES:-auto}"
MAX_CV="${MAX_CV:-10}"
GRAPHICS_MODE="${GRAPHICS_MODE:-default}"
WAIT_SECS="${WAIT_SECS:-10}"
ALLOW_RELAUNCH="${ALLOW_RELAUNCH:-0}"
GLMARK_TIMEOUT="${GLMARK_TIMEOUT:-auto}"
OUTDIR="$SCRIPT_DIR/results/$TESTNAME"

usage() {
    cat <<EOF_USAGE
Usage: $0 [options]
  --iterations N     full glmark2 runs, at least 2 (default 3)
  --duration SEC     per-scene duration (default 5)
  --scenes LIST      comma list of scenes or auto for the 16 default scenes
  --max-cv PCT       largest allowed score coefficient of variation (default 10)
  --variant NAME     default, fullscreen, size, offscreen or offscreen-size
  --size WxH         surface size for the size variants
  --timeout SEC      per-run deadline, or auto (scenes * duration + 60)
  --base | --overlay | --auto   graphics stack (default: by distro)
  --wait-secs N      Weston readiness wait (default 10)
  --allow-relaunch   allow managed Weston relaunch
  -h, --help
EOF_USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--duration|--scenes|--max-cv|--variant|--size|--timeout|--wait-secs)
            if [ "$#" -lt 2 ]; then
                usage
                test_result_finish FAIL "option $1 needs a value"
            fi
            case "$1" in
                --iterations) ITERATIONS="$2" ;;
                --duration) DURATION="$2" ;;
                --scenes) SCENES="$2" ;;
                --max-cv) MAX_CV="$2" ;;
                --variant) VARIANT="$2" ;;
                --size) SIZE="$2" ;;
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

case "$ITERATIONS" in ''|*[!0-9]*) test_result_finish FAIL "--iterations must be an integer, got '$ITERATIONS'" ;; esac
[ "$ITERATIONS" -ge 2 ] || test_result_finish FAIL "--iterations must be at least 2 to judge the score spread, got '$ITERATIONS'"
case "$DURATION" in ''|*[!0-9]*|0) test_result_finish FAIL "--duration must be a positive integer, got '$DURATION'" ;; esac
case "$WAIT_SECS" in ''|*[!0-9]*|0) test_result_finish FAIL "--wait-secs must be a positive integer, got '$WAIT_SECS'" ;; esac
case "$MAX_CV" in ''|*[!0-9.]*|.*|*.|*.*.*) test_result_finish FAIL "--max-cv must be a number, got '$MAX_CV'" ;; esac
case "$SIZE" in [0-9]*x[0-9]*) ;; *) test_result_finish FAIL "--size must be WxH, got '$SIZE'" ;; esac
if ! WINDOW_ARGS="$(display_glmark2_variant_args "$VARIANT" "$SIZE")"; then
    test_result_finish FAIL "unknown variant '$VARIANT'"
fi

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
        test_result_finish FAIL "$TESTNAME interrupted"
    )
    exit "$interrupt_status"
}
trap 'interrupt_run 129' HUP
trap 'interrupt_run 130' INT
trap 'interrupt_run 143' TERM

rm -rf "$OUTDIR"
mkdir -p "$OUTDIR" || test_result_finish FAIL "cannot create $OUTDIR"

if display_glmark2_variant_onscreen "$VARIANT"; then ONSCREEN=1; else ONSCREEN=0; fi
SURFACE=""
case "$VARIANT" in size|offscreen-size) SURFACE="$SIZE" ;; esac

log_info "-------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "variant=$VARIANT iterations=$ITERATIONS scenes=$SCENE_COUNT duration=${DURATION}s timeout=${GLMARK_TIMEOUT}s max_cv=${MAX_CV}% mode=$GRAPHICS_MODE"

display_glmark2_setup "$TESTNAME" "$GRAPHICS_MODE" "$ONSCREEN" "$WAIT_SECS" "$ALLOW_RELAUNCH"
setup_rc=$?
case "$setup_rc" in
    0) ;;
    2) test_result_finish SKIP "$DISPLAY_GLMARK2_REASON" ;;
    *) test_result_finish FAIL "$DISPLAY_GLMARK2_REASON" ;;
esac
log_info "os=$DISPLAY_GLMARK2_OS_ID flavour=$DISPLAY_BUILD_FLAVOUR gpu_hold_device=${DISPLAY_GLMARK2_HOLD_DEVICE:-<not required>}"

# count_glmark2: print the number of live glmark2 processes.
count_glmark2() {
    cg_n=0
    for cg_dir in /proc/[0-9]*; do
        [ -r "$cg_dir/comm" ] || continue
        read -r cg_comm <"$cg_dir/comm" 2>/dev/null || continue
        case "$cg_comm" in glmark2*) cg_n=$((cg_n + 1)) ;; esac
    done
    printf '%s\n' "$cg_n"
}

# runner_fds: print the number of descriptors the runner holds.
runner_fds() {
    find "/proc/$$/fd" -mindepth 1 -maxdepth 1 2>/dev/null | grep -c . || true
}

# mem_available_kb: print MemAvailable in kB, or 0.
mem_available_kb() {
    awk '/^MemAvailable:/ { print $2; found = 1 } END { if (!found) print 0 }' /proc/meminfo 2>/dev/null
}

SUMMARY="$OUTDIR/iterations.tsv"
printf 'iteration\tscore\tscenes\tmem_available_kb\trunner_fds\n' >"$SUMMARY"
SCORES=""
fds_start="$(runner_fds)"
iter=1
while [ "$iter" -le "$ITERATIONS" ]; do
    # shellcheck disable=SC2046,SC2086 # Window and benchmark arguments hold no spaces inside a word.
    display_glmark2_run_once "iter$iter" "$OUTDIR" "$GLMARK_TIMEOUT" "$SCENE_COUNT" "$SURFACE" \
        $WINDOW_ARGS $(display_glmark2_bench_args "$DURATION" "$SCENES")
    run_rc=$?
    case "$run_rc" in
        0) ;;
        3) test_result_finish SKIP "$DISPLAY_GLMARK2_REASON" ;;
        *)
            test_result_record FAIL "iteration $iter of $ITERATIONS failed first: $DISPLAY_GLMARK2_REASON"
            break
            ;;
    esac
    left="$(count_glmark2)"
    fds_now="$(runner_fds)"
    mem_now="$(mem_available_kb)"
    printf '%s\t%s\t%s\t%s\t%s\n' "$iter" "$DISPLAY_GLMARK2_SCORE" "$DISPLAY_GLMARK2_SCENES" "$mem_now" "$fds_now" >>"$SUMMARY"
    log_info "iteration $iter/$ITERATIONS: score=$DISPLAY_GLMARK2_SCORE scenes=$DISPLAY_GLMARK2_SCENES MemAvailable=${mem_now}kB runner_fds=$fds_now (start $fds_start) leftover_glmark2=$left"
    if [ "$left" -ne 0 ]; then
        test_result_record FAIL "iteration $iter: $left glmark2 process(es) still alive after the run exited"
        break
    fi
    if [ "$fds_now" -gt "$fds_start" ]; then
        test_result_record FAIL "iteration $iter: runner descriptors grew from $fds_start to $fds_now"
        break
    fi
    if ! wayland_connection_ok; then
        test_result_record FAIL "iteration $iter: the Wayland compositor no longer accepts clients"
        break
    fi
    SCORES="$SCORES $DISPLAY_GLMARK2_SCORE"
    iter=$((iter + 1))
done

log_info "iteration table (iteration score scenes MemAvailable_kB runner_fds):"
while IFS= read -r row; do
    log_info "  $row"
done <"$SUMMARY"

if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    # shellcheck disable=SC2086 # Scores are numeric tokens.
    cv="$(display_glmark2_cv $SCORES)" || cv=""
    if [ -z "$cv" ]; then
        test_result_record FAIL "score spread could not be computed from scores:$SCORES"
    elif awk -v c="$cv" -v m="$MAX_CV" 'BEGIN { exit !(c + 0 <= m + 0) }'; then
        test_result_record PASS "$ITERATIONS runs valid, score CV ${cv}% <= ${MAX_CV}% (scores:$SCORES)"
    else
        test_result_record FAIL "score CV ${cv}% exceeds ${MAX_CV}% (scores:$SCORES)"
    fi
fi

test_result_finish
