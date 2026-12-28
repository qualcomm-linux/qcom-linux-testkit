#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Repeat vkmark runs per window system and check score stability and resource health.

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

TESTNAME="Vulkan_Vkmark_Stability"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"
OUT_DIR="$SCRIPT_DIR/results"
VKMARK_WORK_DIR="$OUT_DIR/work"

WINSYS_LIST="${WINSYS_LIST:-wayland,kms}"
SIZE="${SIZE:-1920x1080}"
SCENES="${SCENES:-$VKMARK_DEFAULT_SCENES}"
SCENE_DURATION="${SCENE_DURATION:-5}"
WAIT_SECS="${WAIT_SECS:-10}"
ITERATIONS="${ITERATIONS:-3}"
CV_MAX="${CV_MAX:-10}"
FD_GROWTH_MAX="${FD_GROWTH_MAX:-8}"
THREAD_GROWTH_MAX="${THREAD_GROWTH_MAX:-8}"
RSS_GROWTH_KB="${RSS_GROWTH_KB:-51200}"
MEM_DROP_KB="${MEM_DROP_KB:-204800}"
SLAB_GROWTH_KB="${SLAB_GROWTH_KB:-51200}"
PROC_GROWTH_MAX="${PROC_GROWTH_MAX:-10}"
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
  --iterations N        Runs per winsys (default: $ITERATIONS)
  --cv-max PCT          Max score coefficient of variation (default: $CV_MAX)
  --fd-growth-max N  Leak bound after warm-up (default: $FD_GROWTH_MAX)
  --thread-growth-max N  Leak bound after warm-up (default: $THREAD_GROWTH_MAX)
  --rss-growth-kb N  Leak bound after warm-up (default: $RSS_GROWTH_KB)
  --mem-drop-kb N  Leak bound after warm-up (default: $MEM_DROP_KB)
  --slab-growth-kb N  Leak bound after warm-up (default: $SLAB_GROWTH_KB)
  --proc-growth-max N  Leak bound after warm-up (default: $PROC_GROWTH_MAX)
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
        --iterations) ITERATIONS="${2:-}"; shift 2 ;;
        --cv-max) CV_MAX="${2:-}"; shift 2 ;;
        --fd-growth-max) FD_GROWTH_MAX="${2:-}"; shift 2 ;;
        --thread-growth-max) THREAD_GROWTH_MAX="${2:-}"; shift 2 ;;
        --rss-growth-kb) RSS_GROWTH_KB="${2:-}"; shift 2 ;;
        --mem-drop-kb) MEM_DROP_KB="${2:-}"; shift 2 ;;
        --slab-growth-kb) SLAB_GROWTH_KB="${2:-}"; shift 2 ;;
        --proc-growth-max) PROC_GROWTH_MAX="${2:-}"; shift 2 ;;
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
case "$ITERATIONS" in
    ''|*[!0-9]*|0*) test_result_finish FAIL "invalid ITERATIONS '$ITERATIONS'" ;;
esac
case "$CV_MAX" in
    ''|*[!0-9.]*) test_result_finish FAIL "invalid CV_MAX '$CV_MAX'" ;;
esac
case "$FD_GROWTH_MAX" in
    ''|*[!0-9]*) test_result_finish FAIL "invalid FD_GROWTH_MAX '$FD_GROWTH_MAX'" ;;
esac
case "$THREAD_GROWTH_MAX" in
    ''|*[!0-9]*) test_result_finish FAIL "invalid THREAD_GROWTH_MAX '$THREAD_GROWTH_MAX'" ;;
esac
case "$RSS_GROWTH_KB" in
    ''|*[!0-9]*) test_result_finish FAIL "invalid RSS_GROWTH_KB '$RSS_GROWTH_KB'" ;;
esac
case "$MEM_DROP_KB" in
    ''|*[!0-9]*) test_result_finish FAIL "invalid MEM_DROP_KB '$MEM_DROP_KB'" ;;
esac
case "$SLAB_GROWTH_KB" in
    ''|*[!0-9]*) test_result_finish FAIL "invalid SLAB_GROWTH_KB '$SLAB_GROWTH_KB'" ;;
esac
case "$PROC_GROWTH_MAX" in
    ''|*[!0-9]*) test_result_finish FAIL "invalid PROC_GROWTH_MAX '$PROC_GROWTH_MAX'" ;;
esac
WINSYS_LIST="$(printf '%s' "$WINSYS_LIST" | tr ',' ' ')"
VKMARK_SCENES_REQ="$SCENES"
VKMARK_SCENE_DURATION="$SCENE_DURATION"
VKMARK_SIZE="$SIZE"
VKMARK_FULLSCREEN=0
export VKMARK_SCENES_REQ VKMARK_SCENE_DURATION VKMARK_SIZE VKMARK_FULLSCREEN
mkdir -p "$OUT_DIR" "$VKMARK_WORK_DIR" || test_result_finish FAIL "cannot create $OUT_DIR"

log_info "=== $TESTNAME: winsys='$WINSYS_LIST' size=$SIZE scenes='$SCENES' duration=${SCENE_DURATION}s ==="
log_info "iterations=$ITERATIONS cv_max=${CV_MAX}%"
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
for ws in $WINSYS_LIST; do
    case "$ws" in
        wayland|kms) ;;
        *) test_result_record FAIL "unsupported winsys '$ws' in the list, use wayland or kms"; continue ;;
    esac
    vk_enter "$ws" || continue
    ran_any=1
    mark="$(kernel_log_mark 2>/dev/null || true)"
    scores="$VKMARK_WORK_DIR/$ws-scores.txt"
    : >"$scores"
    h_base=0
    ws_ok=1
    it=1
    while [ "$it" -le "$ITERATIONS" ]; do
        log="$VKMARK_WORK_DIR/$ws-iter$it.log"
        vkmark_run_once "$ws" "$log"
        rc=$?
        vk_check_run "$ws iteration $it/$ITERATIONS" "$ws" "$rc" "$log" "$VKMARK_WORK_DIR/$ws-iter$it.tbl"
        chk=$?
        if [ "$chk" -ne 0 ]; then
            ws_ok=0
            [ "$chk" -eq 1 ] && log_info "first failing iteration for $ws: $it"
            break
        fi
        printf '%s\n' "$VKMARK_SCORE" >>"$scores"
        vkmark_health_sample
        log_info "$ws iteration $it health: compositor pid=${VKMARK_H_PID:-none} fds=$VKMARK_H_OPENFDS threads=$VKMARK_H_THR rss=${VKMARK_H_RSS}kB MemAvailable=${VKMARK_H_MEM}kB Slab=${VKMARK_H_SLAB}kB procs=$VKMARK_H_NPROC"
        if [ "$h_base" -eq 0 ]; then
            h_base=1
            b_pid="$VKMARK_H_PID"; b_fd="$VKMARK_H_OPENFDS"; b_thr="$VKMARK_H_THR"; b_rss="$VKMARK_H_RSS"
            b_mem="$VKMARK_H_MEM"; b_slab="$VKMARK_H_SLAB"; b_np="$VKMARK_H_NPROC"
        fi
        left="$(ps -eo comm 2>/dev/null | awk '$1 == "vkmark" { n++ } END { print n + 0 }')"
        if [ "$left" -ne 0 ]; then
            test_result_record FAIL "$ws iteration $it: $left vkmark process(es) left behind"
            ws_ok=0
            break
        fi
        if ! "$VKMARK_BIN" --list-devices 2>&1 | grep -qi "$VKMARK_DEVICE_UUID"; then
            test_result_record FAIL "$ws iteration $it: device uuid $VKMARK_DEVICE_UUID no longer listed"
            ws_ok=0
            break
        fi
        it=$((it + 1))
    done
    if [ "$ws_ok" -eq 1 ]; then
        # Baseline is the sample after iteration 1 (warm-up: caches, first
        # compositor allocations); only growth after it counts as a leak.
        vkmark_health_sample
        log_info "$ws health baseline(it1) -> final(it$ITERATIONS): fds $b_fd->$VKMARK_H_OPENFDS threads $b_thr->$VKMARK_H_THR rss ${b_rss}->${VKMARK_H_RSS}kB MemAvailable ${b_mem}->${VKMARK_H_MEM}kB Slab ${b_slab}->${VKMARK_H_SLAB}kB procs $b_np->$VKMARK_H_NPROC"
        if [ "$ITERATIONS" -lt 2 ]; then
            test_result_record SKIP "$ws: resource trend needs ITERATIONS >= 2"
        elif [ "$ws" = wayland ] && { [ -z "$b_pid" ] || [ "$b_pid" != "$VKMARK_H_PID" ]; }; then
            test_result_record FAIL "$ws: compositor pid changed or vanished (${b_pid:-none} -> ${VKMARK_H_PID:-none}) during the run"
        else
            h_bad=""
            if [ -n "$VKMARK_H_PID" ]; then
                vkmark_growth_exceeds "$b_fd" "$VKMARK_H_OPENFDS" "$FD_GROWTH_MAX" && h_bad="$h_bad compositor-fds($b_fd->$VKMARK_H_OPENFDS,max+$FD_GROWTH_MAX)"
                vkmark_growth_exceeds "$b_thr" "$VKMARK_H_THR" "$THREAD_GROWTH_MAX" && h_bad="$h_bad compositor-threads($b_thr->$VKMARK_H_THR,max+$THREAD_GROWTH_MAX)"
                vkmark_growth_exceeds "$b_rss" "$VKMARK_H_RSS" "$RSS_GROWTH_KB" && h_bad="$h_bad compositor-rss(${b_rss}->${VKMARK_H_RSS}kB,max+${RSS_GROWTH_KB})"
            fi
            vkmark_growth_exceeds "$VKMARK_H_MEM" "$b_mem" "$MEM_DROP_KB" && h_bad="$h_bad MemAvailable(${b_mem}->${VKMARK_H_MEM}kB,max-${MEM_DROP_KB})"
            vkmark_growth_exceeds "$b_slab" "$VKMARK_H_SLAB" "$SLAB_GROWTH_KB" && h_bad="$h_bad Slab(${b_slab}->${VKMARK_H_SLAB}kB,max+${SLAB_GROWTH_KB})"
            vkmark_growth_exceeds "$b_np" "$VKMARK_H_NPROC" "$PROC_GROWTH_MAX" && h_bad="$h_bad process-count($b_np->$VKMARK_H_NPROC,max+$PROC_GROWTH_MAX)"
            if [ -n "$h_bad" ]; then
                test_result_record FAIL "$ws: resource growth over $ITERATIONS iterations:$h_bad"
            else
                test_result_record PASS "$ws: compositor fds/threads/RSS, MemAvailable, Slab and process count within bounds"
            fi
        fi
        if vkmark_series_stats "$scores"; then
            log_info "$ws score series: n=$VKMARK_N min=$VKMARK_MIN max=$VKMARK_MAX median=$VKMARK_MEDIAN mean=$VKMARK_MEAN cv=${VKMARK_CV}% limit=${CV_MAX}%"
            if vkmark_float_gt "$VKMARK_CV" "$CV_MAX"; then
                test_result_record FAIL "$ws: score CV ${VKMARK_CV}% exceeds ${CV_MAX}% (min=$VKMARK_MIN max=$VKMARK_MAX n=$VKMARK_N)"
            else
                test_result_record PASS "$ws: score CV ${VKMARK_CV}% within ${CV_MAX}% over $VKMARK_N runs"
            fi
        else
            test_result_record FAIL "$ws: no score collected to compute the CV"
        fi
    fi
    [ -n "$mark" ] && vk_fault_check stability "$mark" "$ws"
    vkmark_session_end || test_result_record FAIL "$ws: window-system restoration failed"
done

if [ "$ran_any" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "no on-screen winsys could run: ${TEST_RESULT_FIRST_SKIP:-see log}"
fi
test_result_finish
