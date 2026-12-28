#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
# glmark2-es2-drm score and per-scene FPS KPI on the msm KMS display.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TESTNAME="KMS_Glmark2_KPI"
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
if [ -r "$TOOLS/lib_pkg_provider.sh" ]; then
    # shellcheck disable=SC1090,SC1091
    . "$TOOLS/lib_pkg_provider.sh"
fi
if [ -r "$TOOLS/lib_module_reload.sh" ]; then
    # shellcheck disable=SC1090,SC1091
    . "$TOOLS/lib_module_reload.sh"
fi
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_kms_glmark2.sh"

LC_ALL=C
export LC_ALL

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
TEST_RESULT_CLEANUP=kmsg_cleanup
export TEST_RESULT_CLEANUP
trap kmsg_on_signal HUP INT TERM

usage() {
    cat <<EOF2
Usage: ${0##*/} [options]

Runs one warm-up pass then SAMPLES measured passes per variant and reports
min/median/max score and per-scene FPS (table in results/). Goals are optional.

KPI options:
  --samples N          Measured passes per variant, default 3 (env SAMPLES)
  --goal-score N       Fail when a variant median score is below N (env GOAL_SCORE)
  --goal-fps N         Fail when any scene median FPS is below N (env GOAL_FPS)

Common options:
  --duration SECONDS   Per-scene duration, default 5
  --scenes LIST        Comma-separated glmark2 scenes, default build,texture,shading,bump
  --timeout SECONDS    Per-run deadline, default auto (duration x scenes + 60)
  --binary NAME        glmark2 binary, default glmark2-es2-drm
  --variants LIST      onscreen, offscreen or both (comma separated), default both
  -h, --help           Show this help
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --samples)
            if [ "$#" -lt 2 ]; then
                usage
                test_result_finish FAIL "--samples requires a value"
            fi
            SAMPLES="$2"
            shift
            ;;
        --samples=*)
            SAMPLES=${1#*=}
            ;;
        --goal-score)
            if [ "$#" -lt 2 ]; then
                usage
                test_result_finish FAIL "--goal-score requires a value"
            fi
            GOAL_SCORE="$2"
            shift
            ;;
        --goal-score=*)
            GOAL_SCORE=${1#*=}
            ;;
        --goal-fps)
            if [ "$#" -lt 2 ]; then
                usage
                test_result_finish FAIL "--goal-fps requires a value"
            fi
            GOAL_FPS="$2"
            shift
            ;;
        --goal-fps=*)
            GOAL_FPS=${1#*=}
            ;;
        *)
            kmsg_parse_opt "$@"
            kp_rc=$?
            if [ "$kp_rc" -eq 1 ]; then
                usage
                test_result_finish FAIL "unknown option: $1"
            elif [ "$kp_rc" -eq 2 ]; then
                usage
                test_result_finish FAIL "$KMSG_OPT_ERR"
            fi
            shift "$KMSG_OPT_SHIFT"
            continue
            ;;
    esac
    shift
done

if ! kmsg_validate_config; then
    test_result_finish FAIL "invalid configuration: $KMSG_CFG_ERR"
fi


SAMPLES="${SAMPLES:-3}"
GOAL_SCORE="${GOAL_SCORE:-}"
GOAL_FPS="${GOAL_FPS:-}"
if ! kmsg_is_uint "$SAMPLES" || [ "$SAMPLES" -eq 0 ]; then
    test_result_finish FAIL "--samples must be a positive integer, got '$SAMPLES'"
fi
if [ -n "$GOAL_SCORE" ] && ! kmsg_is_number "$GOAL_SCORE"; then
    test_result_finish FAIL "--goal-score must be a number, got '$GOAL_SCORE'"
fi
if [ -n "$GOAL_FPS" ] && ! kmsg_is_number "$GOAL_FPS"; then
    test_result_finish FAIL "--goal-fps must be a number, got '$GOAL_FPS'"
fi

case " $KMSG_VARIANTS " in
    *" onscreen "*) kp_need_conn=1 ;;
    *) kp_need_conn=0 ;;
esac
OUTDIR="$PWD/results/$TESTNAME"
rm -rf "$OUTDIR"
log_info "-------------------------------------------------------------------"
log_info "---------------- Starting $TESTNAME testcase ----------------"
log_info "SAMPLES=$SAMPLES warm-up=1 goal_score=${GOAL_SCORE:-none} goal_fps=${GOAL_FPS:-none}"
log_info "Workload: scenes=$KMSG_BENCH_LIST (glmark2 score is unitless, FPS in frames/s)"

kmsg_prepare "$TESTNAME" "$OUTDIR" "$kp_need_conn"
kmsg_display_acquire
KPI_TSV="$OUTDIR/kpi.tsv"
: >"$KPI_TSV"
printf 'variant\tmetric\tstats\n' >>"$KPI_TSV"

for variant in $KMSG_VARIANTS; do
    log_info "=== variant: $variant warm-up ==="
    kmsg_exec "$variant" "${variant}_warmup"
    kmsg_note_mode "$variant"
    if [ -n "$KMSG_FAIL" ]; then
        test_result_record FAIL "$variant warm-up: $KMSG_FAIL"
        continue
    fi
    : >"$OUTDIR/$variant.scores"
    : >"$OUTDIR/$variant.scenes"
    s=1
    bad=""
    while [ "$s" -le "$SAMPLES" ]; do
        log_info "=== variant: $variant sample $s/$SAMPLES ==="
        kmsg_exec "$variant" "${variant}_$s"
        kmsg_note_mode "$variant"
        if [ -n "$KMSG_FAIL" ]; then
            bad="sample $s: $KMSG_FAIL"
            break
        fi
        printf '%s\n' "$KMSG_SCORE" >>"$OUTDIR/$variant.scores"
        cat "$KMSG_SCENES_FILE" >>"$OUTDIR/$variant.scenes"
        s=$((s + 1))
    done
    if [ -n "$bad" ]; then
        test_result_record FAIL "$variant measurement invalid, $bad"
        continue
    fi
    # shellcheck disable=SC2046
    st=$(kmsg_stats $(cat "$OUTDIR/$variant.scores"))
    log_info "KPI $variant score (unitless): $st"
    printf '%s\tscore\t%s\n' "$variant" "$st" >>"$KPI_TSV"
    log_info "KPI $variant per-scene FPS (frames/s):"
    kmsg_scene_table "$OUTDIR/$variant.scenes" "$OUTDIR/$variant.fps.tsv"
    med=$(kmsg_stat_field "$st" median)
    verdict_msg="$variant: median score $med (min $(kmsg_stat_field "$st" min), max $(kmsg_stat_field "$st" max)) over $SAMPLES samples"
    goal_fail=""
    if [ -n "$GOAL_SCORE" ] && kmsg_float_gt "$GOAL_SCORE" "$med"; then
        goal_fail="median score $med below goal $GOAL_SCORE"
    fi
    if [ -n "$GOAL_FPS" ]; then
        low=$(awk -F'\t' -v g="$GOAL_FPS" '{ m = $2; sub(/^.*median=/, "", m); sub(/ .*$/, "", m); if (m + 0 < g + 0) printf "%s(%s) ", $1, m }' "$OUTDIR/$variant.fps.tsv")
        [ -z "$low" ] || goal_fail="$goal_fail scene median FPS below goal $GOAL_FPS: $low"
    fi
    if [ -n "$goal_fail" ]; then
        test_result_record FAIL "$verdict_msg; $goal_fail"
    else
        test_result_record PASS "$verdict_msg"
    fi
done
log_info "KPI table: $KPI_TSV"
cat "$KPI_TSV"

kmsg_record_mode_skips

if ! kmsg_display_release; then
    test_result_record FAIL "display runtime not restored: $KMSG_REL_MSG"
else
    test_result_record PASS "compositor restored and reachable (or was not running)"
fi

test_result_finish
