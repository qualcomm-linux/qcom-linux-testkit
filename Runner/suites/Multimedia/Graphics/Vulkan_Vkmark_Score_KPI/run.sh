#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Measure the vkmark score and per-scene FPS per window system.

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
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_display.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_vkmark.sh"
if [ -r "$TOOLS/lib_pkg_provider.sh" ]; then
    # shellcheck disable=SC1090,SC1091
    . "$TOOLS/lib_pkg_provider.sh"
fi

TESTNAME="Vulkan_Vkmark_Score_KPI"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"
OUT_DIR="$SCRIPT_DIR/results"
VKMARK_WORK_DIR="$OUT_DIR/work"

WINSYS_LIST="${WINSYS_LIST:-wayland,kms}"
SIZE="${SIZE:-1920x1080}"
SCENES="${SCENES:-$VKMARK_DEFAULT_SCENES}"
SCENE_DURATION="${SCENE_DURATION:-5}"
WAIT_SECS="${WAIT_SECS:-10}"
WARMUP="${WARMUP:-1}"
SAMPLES="${SAMPLES:-5}"
MIN_SCORE="${MIN_SCORE:-}"
MIN_SCENE_FPS="${MIN_SCENE_FPS:-}"
VK_PIDS=""
VK_LOADS=""

usage() {
    cat <<EOF_USAGE
Usage: $0 [OPTIONS]
  --winsys LIST         Comma list of wayland,kms (default: $WINSYS_LIST)
  --size WxH            Window size (default: $SIZE)
  --scenes "A B ..."    vkmark scenes (default: $SCENES)
  --scene-duration N    Seconds per scene (default: $SCENE_DURATION)
  --wait-secs N         Weston readiness timeout (default: $WAIT_SECS)
  --warmup N            Discarded runs per winsys (default: $WARMUP)
  --samples N           Measured runs per winsys (default: $SAMPLES)
  --min-score N         Optional goal for the median score (default: none)
  --min-scene-fps N     Optional goal for every scene median FPS (default: none)
  -h, --help            Show this help
The same names can be given as environment variables in upper case.
EOF_USAGE
}

vk_cleanup() {
    for vk_p in $VK_PIDS $VK_LOADS; do
        kill "$vk_p" 2>/dev/null || true
    done
    for vk_p in $VK_PIDS $VK_LOADS; do
        wait "$vk_p" 2>/dev/null || true
    done
    VK_PIDS=""
    VK_LOADS=""
    vkmark_session_end
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
TEST_RESULT_CLEANUP=vk_cleanup
export TEST_RESULT_CLEANUP
trap 'test_result_finish FAIL "interrupted by signal"' HUP INT TERM

while [ $# -gt 0 ]; do
    case "$1" in
        --winsys) WINSYS_LIST="${2:-}"; shift 2 ;;
        --size) SIZE="${2:-}"; shift 2 ;;
        --scenes) SCENES="${2:-}"; shift 2 ;;
        --scene-duration) SCENE_DURATION="${2:-}"; shift 2 ;;
        --wait-secs) WAIT_SECS="${2:-}"; shift 2 ;;
        --warmup) WARMUP="${2:-}"; shift 2 ;;
        --samples) SAMPLES="${2:-}"; shift 2 ;;
        --min-score) MIN_SCORE="${2:-}"; shift 2 ;;
        --min-scene-fps) MIN_SCENE_FPS="${2:-}"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "help requested, nothing was run" ;;
        *)
            usage
            test_result_finish FAIL "unknown or incomplete option: $1"
            ;;
    esac
done

case "$SCENE_DURATION" in
    ''|*[!0-9]*|0*) test_result_finish FAIL "invalid scene duration '$SCENE_DURATION', need a positive integer" ;;
esac
case "$WARMUP" in
    ''|*[!0-9]*) test_result_finish FAIL "invalid WARMUP '$WARMUP'" ;;
esac
case "$SAMPLES" in
    ''|*[!0-9]*|0*) test_result_finish FAIL "invalid SAMPLES '$SAMPLES'" ;;
esac
for g in "$MIN_SCORE" "$MIN_SCENE_FPS"; do
    case "$g" in
        *[!0-9.]*) test_result_finish FAIL "invalid goal '$g', need a number" ;;
    esac
done
WINSYS_LIST="$(printf '%s' "$WINSYS_LIST" | tr ',' ' ')"
VKMARK_SCENES_REQ="$SCENES"
VKMARK_SCENE_DURATION="$SCENE_DURATION"
VKMARK_SIZE="$SIZE"
VKMARK_FULLSCREEN=0
export VKMARK_SCENES_REQ VKMARK_SCENE_DURATION VKMARK_SIZE VKMARK_FULLSCREEN
mkdir -p "$OUT_DIR" "$VKMARK_WORK_DIR" || test_result_finish FAIL "cannot create $OUT_DIR"

log_info "=== $TESTNAME: winsys='$WINSYS_LIST' size=$SIZE scenes='$SCENES' duration=${SCENE_DURATION}s ==="
log_info "warmup=$WARMUP samples=$SAMPLES min_score=${MIN_SCORE:-none} min_scene_fps=${MIN_SCENE_FPS:-none}"
vkmark_preflight
pre_rc=$?
case "$pre_rc" in
    0) ;;
    10|11|12) test_result_finish SKIP "$VKMARK_REASON" ;;
    *) test_result_finish FAIL "$VKMARK_REASON" ;;
esac

# vk_enter <winsys>: begin a session, record SKIP/FAIL and return 1 on failure.
vk_enter() {
    vkmark_session_begin "$1" "$TESTNAME" "$WAIT_SECS"
    ve_rc=$?
    case "$ve_rc" in
        0) return 0 ;;
        20) test_result_record SKIP "$1: $VKMARK_REASON" ;;
        *) test_result_record FAIL "$1: $VKMARK_REASON" ;;
    esac
    vkmark_session_end || true
    return 1
}

# vk_check_run <label> <winsys> <rc> <log> <table>: verify one finished run.
# Returns 0 pass, 1 fail (recorded), 2 winsys provider missing (SKIP recorded).
vk_check_run() {
    vc_label="$1"
    vc_ws="$2"
    vc_rc="$3"
    vc_log="$4"
    vc_table="$5"
    if vc_line="$(vkmark_winsys_missing "$vc_log")"; then
        test_result_record SKIP "$vc_label: vkmark window system '$vc_ws' is not usable: $vc_line"
        return 2
    fi
    if [ "$vc_rc" -ne 0 ]; then
        log_file_with_label "$vc_log" "$vc_label vkmark output (rc=$vc_rc)" 2>/dev/null || sed -n '1,60p' "$vc_log"
        test_result_record FAIL "$vc_label: vkmark exited rc=$vc_rc (124 means timeout)"
        return 1
    fi
    if ! vkmark_verify_log "$vc_log" "$vc_table" "$VKMARK_SCENES_REQ" "$VKMARK_DEVICE_UUID"; then
        sed -n '1,60p' "$vc_log"
        test_result_record FAIL "$vc_label: $VKMARK_REASON"
        return 1
    fi
    test_result_record PASS "$vc_label: score=$VKMARK_SCORE scenes=$VKMARK_SCENES_OK/$VKMARK_SCENES device='$VKMARK_RUN_NAME'"
    return 0
}

# vk_fault_check <label> <mark> <winsys>: record the kernel-fault verdict.
vk_fault_check() {
    vfc_win="$VKMARK_WORK_DIR/kernel-$3-$1.log"
    vkmark_fault_scan "$2" "$vfc_win" "$OUT_DIR"
    vfc_rc=$?
    case "$vfc_rc" in
        0) test_result_record PASS "$1: no attributed GPU/display kernel fault in the run window" ;;
        1) test_result_record FAIL "$1: GPU/display kernel fault during the run, blocks above" ;;
        *) test_result_record SKIP "$1: kernel log unreadable, fault check not possible" ;;
    esac
}

ran_any=0
CSV="$OUT_DIR/vkmark_kpi.csv"
printf 'winsys,metric,unit,n,min,median,max,cv_pct\n' >"$CSV"
for ws in $WINSYS_LIST; do
    case "$ws" in
        wayland|kms) ;;
        *) test_result_record FAIL "unsupported winsys '$ws' in the list, use wayland or kms"; continue ;;
    esac
    vk_enter "$ws" || continue
    ran_any=1
    mark="$(kernel_log_mark 2>/dev/null || true)"
    sdir="$VKMARK_WORK_DIR/$ws-kpi"
    rm -rf "$sdir"
    mkdir -p "$sdir"
    : >"$sdir/score"
    for sc in $SCENES; do : >"$sdir/fps-$sc"; done
    total=$((WARMUP + SAMPLES))
    i=1
    ws_ok=1
    while [ "$i" -le "$total" ]; do
        log="$sdir/run$i.log"
        vkmark_run_once "$ws" "$log"
        rc=$?
        if [ "$i" -le "$WARMUP" ]; then
            label="$ws warm-up $i/$WARMUP"
        else
            label="$ws sample $((i - WARMUP))/$SAMPLES"
        fi
        vk_check_run "$label" "$ws" "$rc" "$log" "$sdir/run$i.tbl"
        chk=$?
        if [ "$chk" -ne 0 ]; then
            ws_ok=0
            break
        fi
        if [ "$i" -gt "$WARMUP" ]; then
            printf '%s\n' "$VKMARK_SCORE" >>"$sdir/score"
            for sc in $SCENES; do
                awk -v s="$sc" '$1 == s { print $2; exit }' "$sdir/run$i.tbl" >>"$sdir/fps-$sc"
            done
        fi
        i=$((i + 1))
    done
    if [ "$ws_ok" -eq 1 ]; then
        log_info "KPI table for $ws (build: $(uname -r), device '$VKMARK_DEVICE_NAME', ${SIZE}, ${SCENE_DURATION}s/scene, warm-up=$WARMUP, samples=$SAMPLES)"
        log_info "metric            unit  n   min      median   max      cv%"
        for metric in score $SCENES; do
            if [ "$metric" = score ]; then
                f="$sdir/score"; unit=points; name=score
            else
                f="$sdir/fps-$metric"; unit=fps; name="$metric"
            fi
            if vkmark_series_stats "$f"; then
                log_info "$(printf '%-17s %-5s %-3s %-8s %-8s %-8s %s' "$name" "$unit" "$VKMARK_N" "$VKMARK_MIN" "$VKMARK_MEDIAN" "$VKMARK_MAX" "$VKMARK_CV")"
                printf '%s,%s,%s,%s,%s,%s,%s,%s\n' "$ws" "$name" "$unit" "$VKMARK_N" "$VKMARK_MIN" "$VKMARK_MEDIAN" "$VKMARK_MAX" "$VKMARK_CV" >>"$CSV"
                if [ "$metric" = score ]; then
                    score_median="$VKMARK_MEDIAN"
                    if [ -n "$MIN_SCORE" ] && ! vkmark_float_gt "$VKMARK_MEDIAN" "$(awk -v m="$MIN_SCORE" 'BEGIN { print m - 0.0001 }')"; then
                        test_result_record FAIL "$ws: median score $VKMARK_MEDIAN below MIN_SCORE=$MIN_SCORE (min=$VKMARK_MIN max=$VKMARK_MAX n=$VKMARK_N)"
                    fi
                elif [ -n "$MIN_SCENE_FPS" ] && ! vkmark_float_gt "$VKMARK_MEDIAN" "$(awk -v m="$MIN_SCENE_FPS" 'BEGIN { print m - 0.0001 }')"; then
                    test_result_record FAIL "$ws: scene $metric median ${VKMARK_MEDIAN} fps below MIN_SCENE_FPS=$MIN_SCENE_FPS"
                fi
            else
                test_result_record FAIL "$ws: no valid samples for metric $name"
                ws_ok=0
            fi
        done
        if [ "$ws_ok" -eq 1 ]; then
            test_result_record PASS "$ws: KPI measured, median score=${score_median:-?} over $SAMPLES samples, table in $CSV"
        fi
    fi
    [ -n "$mark" ] && vk_fault_check kpi "$mark" "$ws"
    vkmark_session_end || test_result_record FAIL "$ws: window-system restoration failed"
done

if [ "$ran_any" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "no on-screen winsys could run: ${TEST_RESULT_FIRST_SKIP:-see log}"
fi
log_info "KPI results table: $CSV"
test_result_finish
