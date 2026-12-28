#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
# Measure the glmark2-es2-wayland score and per-scene FPS and frame time under Weston.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TESTNAME="Weston_Glmark2_Score_KPI"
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

VARIANT="${VARIANT:-offscreen}"
SIZE="${SIZE:-1920x1080}"
SAMPLES="${SAMPLES:-3}"
WARMUP="${WARMUP:-1}"
DURATION="${DURATION:-5}"
SCENES="${SCENES:-auto}"
MIN_SCORE="${MIN_SCORE:-}"
MIN_SCENE_FPS="${MIN_SCENE_FPS:-}"
GRAPHICS_MODE="${GRAPHICS_MODE:-default}"
WAIT_SECS="${WAIT_SECS:-10}"
ALLOW_RELAUNCH="${ALLOW_RELAUNCH:-0}"
GLMARK_TIMEOUT="${GLMARK_TIMEOUT:-auto}"
OUTDIR="$SCRIPT_DIR/results/$TESTNAME"
TAB="$(printf '\t')"

usage() {
    cat <<EOF_USAGE
Usage: $0 [options]
  --samples N        measured full runs (default 3)
  --warmup N         discarded warm-up runs (default 1)
  --duration SEC     per-scene duration (default 5)
  --scenes LIST      comma list of scenes or auto for the 16 default scenes
  --variant NAME     offscreen (default, not limited by display refresh),
                     default, fullscreen, size or offscreen-size
  --size WxH         surface size for the size variants
  --min-score N      optional goal for the median glmark2 Score
  --min-scene-fps N  optional goal for the median FPS of every scene
  --timeout SEC      per-run deadline, or auto (scenes * duration + 60)
  --base | --overlay | --auto   graphics stack (default: by distro)
  --wait-secs N      Weston readiness wait (default 10)
  --allow-relaunch   allow managed Weston relaunch
  -h, --help
Results: results/$TESTNAME/kpi.tsv (metric, unit, samples, median, min, max).
EOF_USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples|--warmup|--duration|--scenes|--variant|--size|--min-score|--min-scene-fps|--timeout|--wait-secs)
            if [ "$#" -lt 2 ]; then
                usage
                test_result_finish FAIL "option $1 needs a value"
            fi
            case "$1" in
                --samples) SAMPLES="$2" ;;
                --warmup) WARMUP="$2" ;;
                --duration) DURATION="$2" ;;
                --scenes) SCENES="$2" ;;
                --variant) VARIANT="$2" ;;
                --size) SIZE="$2" ;;
                --min-score) MIN_SCORE="$2" ;;
                --min-scene-fps) MIN_SCENE_FPS="$2" ;;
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

case "$SAMPLES" in ''|*[!0-9]*|0) test_result_finish FAIL "--samples must be a positive integer, got '$SAMPLES'" ;; esac
case "$WARMUP" in ''|*[!0-9]*) test_result_finish FAIL "--warmup must be an integer, got '$WARMUP'" ;; esac
case "$DURATION" in ''|*[!0-9]*|0) test_result_finish FAIL "--duration must be a positive integer, got '$DURATION'" ;; esac
case "$WAIT_SECS" in ''|*[!0-9]*|0) test_result_finish FAIL "--wait-secs must be a positive integer, got '$WAIT_SECS'" ;; esac
case "$SIZE" in [0-9]*x[0-9]*) ;; *) test_result_finish FAIL "--size must be WxH, got '$SIZE'" ;; esac
for goal in "$MIN_SCORE" "$MIN_SCENE_FPS"; do
    case "$goal" in
        '') ;;
        *[!0-9.]*|.*|*.|*.*.*) test_result_finish FAIL "goals must be numbers, got '$goal'" ;;
    esac
done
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
log_info "variant=$VARIANT samples=$SAMPLES warmup=$WARMUP scenes=$SCENE_COUNT duration=${DURATION}s timeout=${GLMARK_TIMEOUT}s min_score=${MIN_SCORE:-<none>} min_scene_fps=${MIN_SCENE_FPS:-<none>} mode=$GRAPHICS_MODE"

display_glmark2_setup "$TESTNAME" "$GRAPHICS_MODE" "$ONSCREEN" "$WAIT_SECS" "$ALLOW_RELAUNCH"
setup_rc=$?
case "$setup_rc" in
    0) ;;
    2) test_result_finish SKIP "$DISPLAY_GLMARK2_REASON" ;;
    *) test_result_finish FAIL "$DISPLAY_GLMARK2_REASON" ;;
esac
log_info "os=$DISPLAY_GLMARK2_OS_ID flavour=$DISPLAY_BUILD_FLAVOUR gpu_hold_device=${DISPLAY_GLMARK2_HOLD_DEVICE:-<not required>}"

VALUES="$OUTDIR/values.tsv"
: >"$VALUES"
total=$((WARMUP + SAMPLES))
n=1
while [ "$n" -le "$total" ]; do
    if [ "$n" -le "$WARMUP" ]; then
        label="warmup$n"
    else
        label="sample$((n - WARMUP))"
    fi
    # shellcheck disable=SC2046,SC2086 # Window and benchmark arguments hold no spaces inside a word.
    display_glmark2_run_once "$label" "$OUTDIR" "$GLMARK_TIMEOUT" "$SCENE_COUNT" "$SURFACE" \
        $WINDOW_ARGS $(display_glmark2_bench_args "$DURATION" "$SCENES")
    run_rc=$?
    case "$run_rc" in
        0) ;;
        3) test_result_finish SKIP "$DISPLAY_GLMARK2_REASON" ;;
        *)
            test_result_record FAIL "$label invalid, no KPI reported: $DISPLAY_GLMARK2_REASON"
            test_result_finish
            ;;
    esac
    if [ "$n" -le "$WARMUP" ]; then
        log_info "$label discarded: score=$DISPLAY_GLMARK2_SCORE"
    else
        printf 'score\t%s\n' "$DISPLAY_GLMARK2_SCORE" >>"$VALUES"
        awk -F '\t' '{ printf "fps %s\t%s\n", $1, $2; printf "frametime %s\t%s\n", $1, $3 }' \
            "$OUTDIR/$label.log.scenes.tsv" >>"$VALUES"
        log_info "$label: score=$DISPLAY_GLMARK2_SCORE scenes=$DISPLAY_GLMARK2_SCENES"
    fi
    n=$((n + 1))
done

KPI_TSV="$OUTDIR/kpi.tsv"
printf 'metric\tunit\tsamples\tmedian\tmin\tmax\tworkload\n' >"$KPI_TSV"
workload="glmark2-es2-wayland $VARIANT ${SCENE_COUNT}scenes ${DURATION}s flavour=$DISPLAY_BUILD_FLAVOUR"
display_glmark2_stats "$VALUES" | while IFS="$TAB" read -r key cnt med lo hi; do
    case "$key" in
        score) unit="points" ;;
        "fps "*) unit="fps" ;;
        *) unit="ms" ;;
    esac
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$key" "$unit" "$cnt" "$med" "$lo" "$hi" "$workload"
done >>"$KPI_TSV"

log_info "KPI results table ($KPI_TSV), workload: $workload"
while IFS= read -r row; do
    log_info "  $row"
done <"$KPI_TSV"

rows="$(grep -c . "$KPI_TSV" || true)"
if [ "${rows:-0}" -lt 2 ]; then
    test_result_finish FAIL "no KPI rows were produced"
fi

score_med="$(awk -F '\t' '$1 == "score" { print $4 }' "$KPI_TSV")"
test_result_record PASS "score median=$score_med over $SAMPLES sample(s) after $WARMUP warm-up run(s); $((rows - 1)) metric rows in $KPI_TSV"

if [ -n "$MIN_SCORE" ]; then
    if awk -v s="$score_med" -v g="$MIN_SCORE" 'BEGIN { exit !(s + 0 >= g + 0) }'; then
        test_result_record PASS "median score $score_med meets goal $MIN_SCORE"
    else
        test_result_record FAIL "median score $score_med is below goal $MIN_SCORE points"
    fi
fi
if [ -n "$MIN_SCENE_FPS" ]; then
    slow="$(awk -F '\t' -v g="$MIN_SCENE_FPS" '$1 ~ /^fps / && $4 + 0 < g + 0 { printf "%s=%s ", $1, $4 }' "$KPI_TSV")"
    if [ -z "$slow" ]; then
        test_result_record PASS "every scene median FPS meets goal $MIN_SCENE_FPS"
    else
        test_result_record FAIL "scene median FPS below goal $MIN_SCENE_FPS: $slow"
    fi
fi

test_result_finish
