#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
# Repeated glmark2-es2-drm runs on the msm KMS display with score spread and health checks.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TESTNAME="KMS_Glmark2_Stability"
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

Repeats both variants ITERATIONS times, requires every run to pass and the
score coefficient of variation per variant to stay within --max-cv.

Stability options:
  --iterations N       Runs per variant, default 3 (env ITERATIONS)
  --max-cv PERCENT     Allowed score CV, default 10 (env MAX_CV)
  --max-kernel-growth-kb N  Allowed growth of kernel-held memory over the run,
                       default 65536 (env MAX_KERNEL_GROWTH_KB)
  --max-slab-growth-kb N    Allowed Slab growth over the run, default 32768
                       (env MAX_SLAB_GROWTH_KB)
  --max-child-fd-growth N   Allowed growth of the peak glmark2 open fds and
                       threads over the first run of a variant, default 4
                       (env MAX_CHILD_GROWTH)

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
        --iterations)
            if [ "$#" -lt 2 ]; then
                usage
                test_result_finish FAIL "--iterations requires a value"
            fi
            ITERATIONS="$2"
            shift
            ;;
        --iterations=*)
            ITERATIONS=${1#*=}
            ;;
        --max-cv)
            if [ "$#" -lt 2 ]; then
                usage
                test_result_finish FAIL "--max-cv requires a value"
            fi
            MAX_CV="$2"
            shift
            ;;
        --max-cv=*)
            MAX_CV=${1#*=}
            ;;
        --max-kernel-growth-kb)
            if [ "$#" -lt 2 ]; then
                usage
                test_result_finish FAIL "--max-kernel-growth-kb requires a value"
            fi
            MAX_KERNEL_GROWTH_KB="$2"
            shift
            ;;
        --max-kernel-growth-kb=*)
            MAX_KERNEL_GROWTH_KB=${1#*=}
            ;;
        --max-slab-growth-kb)
            if [ "$#" -lt 2 ]; then
                usage
                test_result_finish FAIL "--max-slab-growth-kb requires a value"
            fi
            MAX_SLAB_GROWTH_KB="$2"
            shift
            ;;
        --max-slab-growth-kb=*)
            MAX_SLAB_GROWTH_KB=${1#*=}
            ;;
        --max-child-fd-growth)
            if [ "$#" -lt 2 ]; then
                usage
                test_result_finish FAIL "--max-child-fd-growth requires a value"
            fi
            MAX_CHILD_GROWTH="$2"
            shift
            ;;
        --max-child-fd-growth=*)
            MAX_CHILD_GROWTH=${1#*=}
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


ITERATIONS="${ITERATIONS:-3}"
MAX_CV="${MAX_CV:-10}"
if ! kmsg_is_uint "$ITERATIONS" || [ "$ITERATIONS" -eq 0 ]; then
    test_result_finish FAIL "--iterations must be a positive integer, got '$ITERATIONS'"
fi
MAX_KERNEL_GROWTH_KB="${MAX_KERNEL_GROWTH_KB:-65536}"
MAX_SLAB_GROWTH_KB="${MAX_SLAB_GROWTH_KB:-32768}"
MAX_CHILD_GROWTH="${MAX_CHILD_GROWTH:-4}"
for kv in "$MAX_KERNEL_GROWTH_KB" "$MAX_SLAB_GROWTH_KB" "$MAX_CHILD_GROWTH"; do
    if ! kmsg_is_uint "$kv"; then
        test_result_finish FAIL "growth limits must be non-negative integers, got '$kv'"
    fi
done
if ! kmsg_is_number "$MAX_CV"; then
    test_result_finish FAIL "--max-cv must be a number, got '$MAX_CV'"
fi

case " $KMSG_VARIANTS " in
    *" onscreen "*) kp_need_conn=1 ;;
    *) kp_need_conn=0 ;;
esac
OUTDIR="$PWD/results/$TESTNAME"
rm -rf "$OUTDIR"
log_info "-------------------------------------------------------------------"
log_info "---------------- Starting $TESTNAME testcase ----------------"
log_info "ITERATIONS=$ITERATIONS MAX_CV=${MAX_CV}%"

kmsg_prepare "$TESTNAME" "$OUTDIR" "$kp_need_conn"
kmsg_display_acquire

kproc_count() {
    find /proc -mindepth 1 -maxdepth 1 -name "[0-9]*" 2>/dev/null | wc -l
}

proc_start=$(kproc_count)
res_start=$(system_resource_snapshot)
log_info "baseline: system processes=$proc_start"
log_info "baseline resources: $res_start"
log_info "limits: kernel_kb +$MAX_KERNEL_GROWTH_KB slab_kb +$MAX_SLAB_GROWTH_KB file_handles +128 tasks +20 glmark2 peak fds/threads +$MAX_CHILD_GROWTH over the first run of a variant (MemAvailable is logged only: it moves with page cache)"
SCORES_DIR="$OUTDIR/scores"
mkdir -p "$SCORES_DIR"
first_fail=""

iter=1
drv_start=$(kmsg_card_driver "${KMSG_DRM_DEV##*/}" 2>/dev/null || true)
log_info "baseline DRM driver for ${KMSG_DRM_DEV}: ${drv_start:-none}"
while [ "$iter" -le "$ITERATIONS" ] && [ -z "$first_fail" ]; do
    for variant in $KMSG_VARIANTS; do
        log_info "=== iteration $iter/$ITERATIONS variant $variant ==="
        kmsg_exec "$variant" "${variant}_$iter"
        kmsg_note_mode "$variant"
        if [ -n "$KMSG_FAIL" ]; then
            first_fail="iteration $iter $variant: $KMSG_FAIL"
            break
        fi
        printf '%s\n' "$KMSG_SCORE" >>"$SCORES_DIR/$variant"
        log_info "iteration $iter $variant score=$KMSG_SCORE"
        if [ -n "$(pgrep -x "$KMSG_BIN_NAME" 2>/dev/null || true)" ]; then
            first_fail="iteration $iter $variant: $KMSG_BIN_NAME still running after exit"
            break
        fi
        proc_now=$(kproc_count)
        log_info "iteration $iter $variant health: processes=$proc_now (start $proc_start) glmark2 peak fds=${KMSG_PEAK_FDS:-n/a} threads=${KMSG_PEAK_THREADS:-n/a}"
        if [ "$proc_now" -gt $((proc_start + 20)) ]; then
            first_fail="iteration $iter $variant: process count grew from $proc_start to $proc_now (leaked children)"
            break
        fi
        if [ -n "$KMSG_PEAK_FDS" ]; then
            if [ ! -s "$OUTDIR/$variant.child" ]; then
                printf '%s %s\n' "$KMSG_PEAK_FDS" "$KMSG_PEAK_THREADS" >"$OUTDIR/$variant.child"
            else
                read -r cb_fd cb_th <"$OUTDIR/$variant.child"
                if [ "$KMSG_PEAK_FDS" -gt $((cb_fd + MAX_CHILD_GROWTH)) ] || [ "$KMSG_PEAK_THREADS" -gt $((cb_th + MAX_CHILD_GROWTH)) ]; then
                    first_fail="iteration $iter $variant: glmark2 peak fds $cb_fd -> $KMSG_PEAK_FDS or threads $cb_th -> $KMSG_PEAK_THREADS grew beyond +$MAX_CHILD_GROWTH"
                    break
                fi
            fi
        fi
        drv=$(kmsg_card_driver "${KMSG_DRM_DEV##*/}" 2>/dev/null || true)
        if [ "$drv" != "$drv_start" ]; then
            first_fail="iteration $iter $variant: ${KMSG_DRM_DEV} driver changed from '${drv_start:-none}' to '${drv:-none}'"
            break
        fi
    done
    iter=$((iter + 1))
done

res_end=$(system_resource_snapshot)
log_info "end resources: $res_end"
log_info "resource change: $(system_resource_summary "$res_start" "$res_end"), MemAvailable $(system_resource_field "$res_start" mem_available_kb) -> $(system_resource_field "$res_end" mem_available_kb) kB (logged only)"
if [ -z "$first_fail" ]; then
    grow=$(system_resource_growth "$res_start" "$res_end" 128 20 "$MAX_SLAB_GROWTH_KB" "$MAX_KERNEL_GROWTH_KB") || first_fail="resource growth over $ITERATIONS iterations: $(printf '%s' "$grow" | tr '\n' ';')"
fi

if [ -n "$first_fail" ]; then
    test_result_record FAIL "$first_fail"
else
    for variant in $KMSG_VARIANTS; do
        # shellcheck disable=SC2046
        st=$(kmsg_stats $(cat "$SCORES_DIR/$variant"))
        cv=$(kmsg_stat_field "$st" cv)
        log_info "$variant scores: $(tr '\n' ' ' <"$SCORES_DIR/$variant")| $st"
        if [ "$ITERATIONS" -lt 2 ]; then
            test_result_record SKIP "$variant: score CV not evaluated with ITERATIONS=$ITERATIONS, use at least 2"
        elif kmsg_float_gt "$cv" "$MAX_CV"; then
            test_result_record FAIL "$variant: score CV ${cv}% exceeds ${MAX_CV}% ($st)"
        else
            test_result_record PASS "$variant: $ITERATIONS runs, score CV ${cv}% within ${MAX_CV}%"
        fi
    done
fi

kmsg_record_mode_skips

if ! kmsg_display_release; then
    test_result_record FAIL "display runtime not restored: $KMSG_REL_MSG"
else
    test_result_record PASS "compositor restored and reachable (or was not running)"
fi

test_result_finish
