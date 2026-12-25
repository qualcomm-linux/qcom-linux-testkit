#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Run several vkmark wayland clients at the same time, also under CPU load.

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

TESTNAME="Vulkan_Vkmark_Concurrency"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"
OUT_DIR="$SCRIPT_DIR/results"
VKMARK_WORK_DIR="$OUT_DIR/work"

WINSYS_LIST="${WINSYS_LIST:-wayland,kms}"
SIZE="${SIZE:-1920x1080}"
SCENES="${SCENES:-$VKMARK_DEFAULT_SCENES}"
SCENE_DURATION="${SCENE_DURATION:-5}"
WAIT_SECS="${WAIT_SECS:-10}"
CLIENTS="${CLIENTS:-2}"
OVERLAP_PCT="${OVERLAP_PCT:-50}"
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
  --clients N           Overlapping wayland clients (default: $CLIENTS)
  --overlap-pct N       Min common window, percent of the shortest run (default: $OVERLAP_PCT)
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
        --clients) CLIENTS="${2:-}"; shift 2 ;;
        --overlap-pct) OVERLAP_PCT="${2:-}"; shift 2 ;;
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
case "$CLIENTS" in
    ''|*[!0-9]*|0*|1) test_result_finish FAIL "invalid CLIENTS '$CLIENTS', need an integer of at least 2" ;;
esac
case "$OVERLAP_PCT" in
    ''|*[!0-9]*|0*) test_result_finish FAIL "invalid OVERLAP_PCT '$OVERLAP_PCT', need 1-100" ;;
esac
[ "$OVERLAP_PCT" -le 100 ] || test_result_finish FAIL "invalid OVERLAP_PCT '$OVERLAP_PCT', need 1-100"
WINSYS_LIST="$(printf '%s' "$WINSYS_LIST" | tr ',' ' ')"
VKMARK_SCENES_REQ="$SCENES"
VKMARK_SCENE_DURATION="$SCENE_DURATION"
VKMARK_SIZE="$SIZE"
VKMARK_FULLSCREEN=0
export VKMARK_SCENES_REQ VKMARK_SCENE_DURATION VKMARK_SIZE VKMARK_FULLSCREEN
mkdir -p "$OUT_DIR" "$VKMARK_WORK_DIR" || test_result_finish FAIL "cannot create $OUT_DIR"

log_info "=== $TESTNAME: winsys='$WINSYS_LIST' size=$SIZE scenes='$SCENES' duration=${SCENE_DURATION}s ==="
log_info "clients=$CLIENTS (winsys is always wayland, --winsys is ignored)"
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

# Each client announces readiness, then waits for the runner's go file, so
# all clients leave the gate together. Timestamps are centiseconds of uptime.
vk_client() {
    vc_i="$1"
    vc_log="$VKMARK_WORK_DIR/client$vc_i.log"
    : >"$VKMARK_WORK_DIR/client$vc_i.ready"
    vc_w=0
    while [ ! -f "$VKMARK_WORK_DIR/go" ] && [ "$vc_w" -lt 600 ]; do
        sleep 0.1 2>/dev/null || sleep 1
        vc_w=$((vc_w + 1))
    done
    vkmark_now_cs >"$VKMARK_WORK_DIR/client$vc_i.start"
    vkmark_run_once wayland "$vc_log"
    vc_rc=$?
    vkmark_now_cs >"$VKMARK_WORK_DIR/client$vc_i.end"
    return "$vc_rc"
}

# vk_phase <name>: start CLIENTS gated vkmark clients and judge each.
vk_phase() {
    vp_name="$1"
    vp_i=1
    VK_PIDS=""
    rm -f "$VKMARK_WORK_DIR/go" "$VKMARK_WORK_DIR"/client*.ready "$VKMARK_WORK_DIR"/client*.start "$VKMARK_WORK_DIR"/client*.end
    while [ "$vp_i" -le "$CLIENTS" ]; do
        vk_client "$vp_i" &
        VK_PIDS="$VK_PIDS $!"
        vp_i=$((vp_i + 1))
    done
    log_info "$vp_name: started $CLIENTS clients, pids:$VK_PIDS"
    vp_w=0
    while [ "$vp_w" -lt 300 ]; do
        vp_r=0
        vp_i=1
        while [ "$vp_i" -le "$CLIENTS" ]; do
            [ -f "$VKMARK_WORK_DIR/client$vp_i.ready" ] && vp_r=$((vp_r + 1))
            vp_i=$((vp_i + 1))
        done
        [ "$vp_r" -eq "$CLIENTS" ] && break
        sleep 0.1 2>/dev/null || sleep 1
        vp_w=$((vp_w + 1))
    done
    log_info "$vp_name: $vp_r/$CLIENTS clients ready, releasing the start gate"
    : >"$VKMARK_WORK_DIR/go"
    vp_i=1
    vp_bad=0
    for vp_pid in $VK_PIDS; do
        wait "$vp_pid"
        vp_rc=$?
        vp_log="$VKMARK_WORK_DIR/client$vp_i.log"
        if ! vk_check_run "$vp_name client $vp_i" wayland "$vp_rc" "$vp_log" "$VKMARK_WORK_DIR/client$vp_i.tbl"; then
            vp_bad=1
        fi
        vp_i=$((vp_i + 1))
    done
    VK_PIDS=""
    vp_i=1
    while [ "$vp_i" -le "$CLIENTS" ]; do
        log_info "$vp_name client $vp_i: start=$(cat "$VKMARK_WORK_DIR/client$vp_i.start" 2>/dev/null)cs end=$(cat "$VKMARK_WORK_DIR/client$vp_i.end" 2>/dev/null)cs"
        vp_i=$((vp_i + 1))
    done
    if [ "$vp_bad" -eq 0 ]; then
        if [ "$vp_r" -ne "$CLIENTS" ]; then
            test_result_record FAIL "$vp_name: only $vp_r/$CLIENTS clients reached the start gate"
        elif vkmark_overlap_check "$CLIENTS" "$VKMARK_WORK_DIR" "$OVERLAP_PCT"; then
            test_result_record PASS "$vp_name: $CLIENTS clients rendered together for ${VKMARK_OVL_WINDOW}cs of a ${VKMARK_OVL_SHORTEST}cs shortest run (need ${OVERLAP_PCT}%)"
        else
            test_result_record FAIL "$vp_name: common window ${VKMARK_OVL_WINDOW}cs of a ${VKMARK_OVL_SHORTEST}cs shortest run is below ${OVERLAP_PCT}% or timestamps are invalid"
        fi
    fi
}

# Only the wayland winsys is shared: a kms client owns the DRM master, so
# overlap is not defined for it and is not tested.
vk_enter wayland || test_result_finish
mark="$(kernel_log_mark 2>/dev/null || true)"

vk_phase "wayland-clients"

# Mixed scenario: the same clients while every CPU is busy.
ncpu="$(nproc 2>/dev/null || echo 1)"
j=0
while [ "$j" -lt "$ncpu" ]; do
    ( while :; do :; done ) &
    VK_LOADS="$VK_LOADS $!"
    j=$((j + 1))
done
log_info "background CPU load: $ncpu busy loops"
vk_phase "wayland-clients-under-load"
for p in $VK_LOADS; do kill "$p" 2>/dev/null || true; done
for p in $VK_LOADS; do wait "$p" 2>/dev/null || true; done
VK_LOADS=""

if ! wayland_connection_ok >/dev/null 2>&1 && [ ! -S "$VKMARK_XDG_RUNTIME_DIR/$VKMARK_WAYLAND_DISPLAY" ]; then
    test_result_record FAIL "compositor socket $VKMARK_XDG_RUNTIME_DIR/$VKMARK_WAYLAND_DISPLAY gone after the clients"
else
    test_result_record PASS "compositor socket still present after the clients"
fi
[ -n "$mark" ] && vk_fault_check concurrency "$mark" wayland
test_result_finish
