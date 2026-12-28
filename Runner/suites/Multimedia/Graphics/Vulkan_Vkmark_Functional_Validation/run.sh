#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Validate vkmark on hardware Vulkan with the wayland and kms window systems.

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

TESTNAME="Vulkan_Vkmark_Functional_Validation"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"
OUT_DIR="$SCRIPT_DIR/results"
VKMARK_WORK_DIR="$OUT_DIR/work"

WINSYS_LIST="${WINSYS_LIST:-wayland,kms}"
SIZE="${SIZE:-1920x1080}"
SCENES="${SCENES:-$VKMARK_DEFAULT_SCENES}"
SCENE_DURATION="${SCENE_DURATION:-5}"
WAIT_SECS="${WAIT_SECS:-10}"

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

WINSYS_LIST="$(printf '%s' "$WINSYS_LIST" | tr ',' ' ')"
VKMARK_SCENES_REQ="$SCENES"
VKMARK_SCENE_DURATION="$SCENE_DURATION"
VKMARK_SIZE="$SIZE"
VKMARK_FULLSCREEN=0
export VKMARK_SCENES_REQ VKMARK_SCENE_DURATION VKMARK_SIZE VKMARK_FULLSCREEN
mkdir -p "$OUT_DIR" "$VKMARK_WORK_DIR" || test_result_finish FAIL "cannot create $OUT_DIR"

log_info "=== $TESTNAME: winsys='$WINSYS_LIST' size=$SIZE scenes='$SCENES' duration=${SCENE_DURATION}s ==="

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
# F1 hardware device selection
test_result_record PASS "device selection: hardware device '$VKMARK_DEVICE_NAME' uuid=$VKMARK_DEVICE_UUID"

# F2 scene inventory
"$VKMARK_BIN" --list-scenes >"$VKMARK_WORK_DIR/list-scenes.log" 2>&1
sed -n '1,40p' "$VKMARK_WORK_DIR/list-scenes.log" | while IFS= read -r l; do log_info "[list-scenes] $l"; done
missing=""
for sc in $SCENES; do
    if ! grep -qE "\[Scene\][[:space:]]+${sc}[[:space:]]*$" "$VKMARK_WORK_DIR/list-scenes.log"; then
        missing="$missing $sc"
    fi
done
if [ -n "$missing" ]; then
    test_result_record FAIL "scene inventory: --list-scenes does not list:$missing"
else
    test_result_record PASS "scene inventory: --list-scenes lists every requested scene ($SCENES)"
fi

# F3 negative: unknown window system must not produce a score
run_log="$VKMARK_WORK_DIR/bad-winsys.log"
VKMARK_DEVICE_UUID_SAVE="$VKMARK_DEVICE_UUID"
run_with_timeout 60 "$VKMARK_BIN" --winsys no_such_winsys -b vertex:duration=1 >"$run_log" 2>&1
bad_rc=$?
sed -n '1,10p' "$run_log" | while IFS= read -r l; do log_info "[bad-winsys] $l"; done
if grep -q 'vkmark Score' "$run_log"; then
    test_result_record FAIL "negative winsys: vkmark produced a score for an unknown window system"
elif [ "$bad_rc" -eq 124 ]; then
    test_result_record FAIL "negative winsys: vkmark hung (timeout) on an unknown window system"
else
    test_result_record PASS "negative winsys: unknown window system rejected (rc=$bad_rc, no score)"
fi

for ws in $WINSYS_LIST; do
    case "$ws" in
        wayland|kms) ;;
        *) test_result_record FAIL "unsupported winsys '$ws' in the list, use wayland or kms"; continue ;;
    esac
    vk_enter "$ws" || continue
    ran_any=1
    mark="$(kernel_log_mark 2>/dev/null || true)"

    # F4 explicit size
    VKMARK_FULLSCREEN=0
    log="$VKMARK_WORK_DIR/$ws-size.log"
    vkmark_run_once "$ws" "$log"
    rc=$?
    vk_check_run "$ws size $SIZE" "$ws" "$rc" "$log" "$VKMARK_WORK_DIR/$ws-size.tbl"
    chk=$?

    if [ "$chk" -eq 0 ]; then
        # F5 fullscreen
        VKMARK_FULLSCREEN=1
        log="$VKMARK_WORK_DIR/$ws-full.log"
        vkmark_run_once "$ws" "$log"
        rc=$?
        vk_check_run "$ws fullscreen" "$ws" "$rc" "$log" "$VKMARK_WORK_DIR/$ws-full.tbl"
        VKMARK_FULLSCREEN=0
        export VKMARK_FULLSCREEN

        # F6 negative: a device uuid that does not exist must be refused
        log="$VKMARK_WORK_DIR/$ws-baduuid.log"
        VKMARK_DEVICE_UUID=00000000000000000000000000000000
        VKMARK_SCENES_REQ=vertex
        vkmark_run_once "$ws" "$log"
        rc=$?
        VKMARK_DEVICE_UUID="$VKMARK_DEVICE_UUID_SAVE"
        VKMARK_SCENES_REQ="$SCENES"
        sed -n '1,10p' "$log" | while IFS= read -r l; do log_info "[$ws bad-uuid] $l"; done
        if grep -q 'vkmark Score' "$log"; then
            test_result_record FAIL "$ws bad uuid: vkmark ran on a non-existent device uuid"
        elif [ "$rc" -eq 124 ]; then
            test_result_record FAIL "$ws bad uuid: vkmark hung instead of reporting the missing device"
        else
            test_result_record PASS "$ws bad uuid: refused (rc=$rc, no score)"
        fi
    fi

    # F7 kernel faults across the winsys runs
    [ -n "$mark" ] && vk_fault_check functional "$mark" "$ws"
    vkmark_session_end || test_result_record FAIL "$ws: window-system restoration failed"
done

if [ "$ran_any" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "no on-screen winsys could run: ${TEST_RESULT_FIRST_SKIP:-see log}"
fi
test_result_finish
