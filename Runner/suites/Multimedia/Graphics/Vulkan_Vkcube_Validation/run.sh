#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Vulkan_Vkcube_Validation: vkcube (C) and vkcubepp (C++) on the hardware
# Vulkan device, over the Wayland and VK_KHR_display WSIs.

usage() {
    cat <<EOF2
Usage: ${0##*/} [options]

Render a bounded number of frames with vkcube and vkcubepp on the Adreno or
Turnip Vulkan device, under Weston and on VK_KHR_display.

Options:
  --frames N          Frames per run (--c N), default 1000.
  --timeout SECONDS   Deadline per run, default 120.
  --binaries LIST     Space separated clients, default "vkcube vkcubepp".
  --binary PATH       vkcube pushed to the target (any name), used for the
                      vkcube client before APP_FALLBACK_DIR and PATH.
  --app-dir DIR       Directory the CI controller staged vkcube in
                      (APP_FALLBACK_DIR), used without --binary.
  --wsi LIST          Space separated WSIs: wayland display, default both.
  --fps-floor-pct P   Minimum fifo frame rate as percent of the connector
                      refresh, default 90.
  --startup-allow S   Seconds of process start-up excluded from the frame
                      rate budget, default 2.
  --validate MODE     auto, 1 or 0: run vkcube --validate, default auto
                      (only when VK_LAYER_KHRONOS_validation is installed).
  --wait-secs S       Weston readiness wait, default 10.
  -h, --help          Show this help and exit.
EOF2
}

VK_FRAMES="1000"
VK_TIMEOUT="120"
VK_BINARIES="vkcube vkcubepp"
VK_WSI_LIST="wayland display"
VK_FPS_FLOOR_PCT="90"
VK_STARTUP_ALLOW="2"
VK_VALIDATE="auto"
VK_WAIT_SECS="10"
VK_BINARY=""
VK_APP_DIR=""
SHOW_HELP=0
PARSE_ERROR=""

# parse_args ARG...
# Fill the VK_* globals; set PARSE_ERROR and return 1 for a bad option.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --frames|--timeout|--binaries|--binary|--app-dir|--wsi|--fps-floor-pct|--startup-allow|--validate|--wait-secs)
                if [ "$#" -lt 2 ]; then
                    PARSE_ERROR="$1 requires a value"
                    return 1
                fi
                pa_opt="$1"
                pa_val="$2"
                shift
                ;;
            --frames=*|--timeout=*|--binaries=*|--binary=*|--app-dir=*|--wsi=*|--fps-floor-pct=*|--startup-allow=*|--validate=*|--wait-secs=*)
                pa_opt="${1%%=*}"
                pa_val="${1#*=}"
                ;;
            -h|--help)
                SHOW_HELP=1
                shift
                continue
                ;;
            *)
                PARSE_ERROR="unknown argument: $1"
                return 1
                ;;
        esac
        case "$pa_opt" in
            --frames) VK_FRAMES="$pa_val" ;;
            --timeout) VK_TIMEOUT="$pa_val" ;;
            --binaries) VK_BINARIES="$pa_val" ;;
            --binary) VK_BINARY="$pa_val" ;;
            --app-dir) VK_APP_DIR="$pa_val" ;;
            --wsi) VK_WSI_LIST="$pa_val" ;;
            --fps-floor-pct) VK_FPS_FLOOR_PCT="$pa_val" ;;
            --startup-allow) VK_STARTUP_ALLOW="$pa_val" ;;
            --validate) VK_VALIDATE="$pa_val" ;;
            --wait-secs) VK_WAIT_SECS="$pa_val" ;;
        esac
        shift
    done
    return 0
}

parse_args "$@"
PARSE_RC=$?
if [ "$SHOW_HELP" -eq 1 ]; then
    usage
    exit 0
fi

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
# shellcheck disable=SC1091
. "$TOOLS/lib_vulkan.sh"

TESTNAME="Vulkan_Vkcube_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

if [ "$PARSE_RC" -ne 0 ]; then
    log_fail "$TESTNAME FAIL - $PARSE_ERROR"
    test_result_finish FAIL "$TESTNAME FAIL - $PARSE_ERROR"
fi

for vk_chk in "VK_FRAMES=$VK_FRAMES" "VK_TIMEOUT=$VK_TIMEOUT" \
    "VK_FPS_FLOOR_PCT=$VK_FPS_FLOOR_PCT" "VK_STARTUP_ALLOW=$VK_STARTUP_ALLOW" \
    "VK_WAIT_SECS=$VK_WAIT_SECS"; do
    case "${vk_chk#*=}" in
        ''|*[!0-9]*)
            log_fail "$TESTNAME FAIL - ${vk_chk%%=*} must be a non-negative integer, got '${vk_chk#*=}'"
            test_result_finish FAIL "$TESTNAME FAIL - ${vk_chk%%=*} must be a non-negative integer, got '${vk_chk#*=}'"
            ;;
    esac
done
if [ "$VK_FRAMES" -lt 1 ] || [ "$VK_TIMEOUT" -lt 1 ]; then
    test_result_finish FAIL "$TESTNAME FAIL - frames and timeout must be positive"
fi
case "$VK_VALIDATE" in
    auto|0|1) ;;
    *) test_result_finish FAIL "$TESTNAME FAIL - --validate must be auto, 1 or 0, got '$VK_VALIDATE'" ;;
esac
for vk_w in $VK_WSI_LIST; do
    case "$vk_w" in
        wayland|display) ;;
        *) test_result_finish FAIL "$TESTNAME FAIL - unsupported WSI '$vk_w', use wayland or display" ;;
    esac
done

OUT_DIR="$PWD/results/$TESTNAME"
mkdir -p "$OUT_DIR" || exit 1
WESTON_RESTORE_LOG="$OUT_DIR/weston_restore.log"
weston_stopped_by_test=0
ENV_FILE="$OUT_DIR/client.env"
CLIENT_RUNS=0
RUN_TABLE="$OUT_DIR/runs.tsv"
printf 'binary\twsi\tpresent\trc\ttimed_out\telapsed_s\tfps\tfloor_fps\tverdict\n' >"$RUN_TABLE"

# restore_weston
# Restart the compositor only when this test stopped it.
restore_weston() {
    if [ "$weston_stopped_by_test" -eq 1 ]; then
        if weston_restore_runtime 15 "$WESTON_RESTORE_LOG" >>"$OUT_DIR/weston_restore.out" 2>&1; then
            weston_stopped_by_test=0
            log_info "Weston restored after the display WSI runs"
        else
            log_error "Weston restore failed, see $OUT_DIR/weston_restore.out"
            return 1
        fi
    fi
    return 0
}

# on_exit
# Cleanup for every exit path.
on_exit() {
    restore_weston || true
}

# on_signal CODE
# Publish FAIL for an interrupted run after restoring the compositor.
on_signal() {
    if [ -n "${VK_CLIENT_PID:-}" ]; then
        kill -KILL "$VK_CLIENT_PID" 2>/dev/null
    fi
    restore_weston || true
    (
        # shellcheck disable=SC2034 # consumed by the shared result finalizer
        TEST_RESULT_CLEANUP=""
        test_result_finish FAIL "$TESTNAME interrupted"
    )
    exit "$1"
}

trap on_exit EXIT
trap 'on_signal 129' HUP
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

log_info "Config: frames=$VK_FRAMES timeout=${VK_TIMEOUT}s binaries='$VK_BINARIES' binary=${VK_BINARY:-none} app_dir=${VK_APP_DIR:-none} wsi='$VK_WSI_LIST' fps_floor=${VK_FPS_FLOOR_PCT}% startup_allow=${VK_STARTUP_ALLOW}s validate=$VK_VALIDATE"

# ---- Preflight: vulkaninfo and a hardware device ----
if ! command -v vulkaninfo >/dev/null 2>&1; then
    test_result_finish SKIP "$TESTNAME SKIP - vulkaninfo is not installed on the image"
fi

SUMMARY="$OUT_DIR/vulkaninfo_summary.txt"
vulkaninfo --summary >"$SUMMARY" 2>&1
SUMMARY_RC=$?
log_info "vulkaninfo --summary rc=$SUMMARY_RC ($(wc -l <"$SUMMARY" | tr -d ' ') lines)"
DEVICES=$(vk_summary_devices "$SUMMARY")
log_info "Vulkan physical devices (index|type|name|apiVersion|driverVersion):"
printf '%s\n' "$DEVICES" | while IFS= read -r vk_line; do
    [ -n "$vk_line" ] && log_info "  $vk_line"
done
if ENUM_FAIL=$(vk_enum_failed "$SUMMARY" "$SUMMARY_RC" "$DEVICES"); then
    log_info "vulkaninfo summary tail:"
    tail -n 25 "$SUMMARY"
    test_result_finish FAIL "$TESTNAME FAIL - vulkaninfo --summary failed before listing a physical device although the GPU is present ($ENUM_FAIL)"
fi
if HW_MISS=$(vk_hw_missing "$DEVICES"); then
    log_info "vulkaninfo summary tail:"
    tail -n 25 "$SUMMARY"
    test_result_finish FAIL "$TESTNAME FAIL - the image installs a hardware Vulkan ICD but vulkaninfo lists no Adreno/Turnip device ($HW_MISS)"
fi
if ! HW_DEV=$(vk_pick_hardware_device "$DEVICES"); then
    log_info "vulkaninfo summary tail:"
    tail -n 25 "$SUMMARY"
    test_result_finish SKIP "$TESTNAME SKIP - no INTEGRATED_GPU Adreno/Turnip device in vulkaninfo (software rasterizers are not accepted)"
fi
HW_IDX=${HW_DEV%%|*}
HW_REST=${HW_DEV#*|}
HW_NAME=$(printf '%s' "$HW_DEV" | cut -d'|' -f3)
HW_API=$(printf '%s' "$HW_DEV" | cut -d'|' -f4)
HW_DRV=$(printf '%s' "$HW_DEV" | cut -d'|' -f5)
test_result_record PASS "Hardware Vulkan device GPU$HW_IDX '$HW_NAME' apiVersion=$HW_API driverVersion=$HW_DRV ($HW_REST)"

if [ -z "${DISPLAY_BUILD_FLAVOUR:-}" ]; then
    display_detect_build_flavour
fi
log_info "Graphics build flavour: ${DISPLAY_BUILD_FLAVOUR:-unknown}"
KGSL_EXPECT=0
if [ "${DISPLAY_BUILD_FLAVOUR:-}" = "overlay" ] && [ -e /dev/kgsl-3d0 ]; then
    KGSL_EXPECT=1
fi

HAVE_VALIDATION=0
if vulkaninfo 2>/dev/null | grep -q 'VK_LAYER_KHRONOS_validation'; then
    HAVE_VALIDATION=1
fi
log_info "Validation layer installed: $HAVE_VALIDATION"

vk_resolve_clients "$VK_BINARIES" "$VK_BINARY" "$VK_APP_DIR"
case "$?" in
    0) ;;
    2) test_result_finish FAIL "$TESTNAME FAIL - $VK_CLIENT_REASON" ;;
    *) test_result_finish SKIP "$TESTNAME SKIP - $VK_CLIENT_REASON" ;;
esac
AVAILABLE_BINS="$VK_CLIENT_NAMES"

# Refresh rate of the connector, detected once while the compositor is up.
REFRESH_HZ=""
DISPLAY_FPS_BACKEND="${DISPLAY_FPS_BACKEND:-auto}"
FPS_EXPECT_MODE=detected
export FPS_EXPECT_MODE
CONNECTED=$(display_connected_summary 2>/dev/null || true)
log_info "Connected connectors: ${CONNECTED:-none}"
if [ -n "$CONNECTED" ] && [ "$CONNECTED" != "none" ]; then
    if display_resolve_fps_policy >/dev/null 2>&1 && [ "${DISPLAY_FPS_MODE:-}" = "detected" ]; then
        REFRESH_HZ="$DISPLAY_FPS_DETECTED_HZ"
    fi
fi
log_info "Detected refresh: ${REFRESH_HZ:-unknown}Hz"

# kernel evidence baseline
scan_dmesg_errors "$OUT_DIR/dmesg_base" 'kgsl|adreno|msm_drm|drm/msm|a6xx|a7xx|gpu' >/dev/null 2>&1
BASE_SNAP="$OUT_DIR/dmesg_base/dmesg_snapshot.log"

# vk_one BIN WSI PRESENT_NAME PRESENT_ENUM VALIDATE
# Run one client configuration and record its verdict.
vk_one() {
    v1_bin="$1"
    v1_wsi="$2"
    v1_pm="$3"
    v1_pe="$4"
    v1_val="$5"
    v1_tag="${v1_bin}_${v1_wsi}_${v1_pm}"
    [ "$v1_val" = 1 ] && v1_tag="${v1_tag}_validate"
    v1_log="$OUT_DIR/$v1_tag.log"
    set -- "$(vk_client_path "$v1_bin")" --c "$VK_FRAMES" --wsi "$v1_wsi" --gpu_number "$HW_IDX" --present_mode "$v1_pe"
    if [ "$v1_val" = 1 ]; then
        set -- "$@" --validate
    fi
    log_info "RUN $v1_tag: $*"
    vk_run_client "$v1_log" "$VK_TIMEOUT" "$ENV_FILE" -- "$@"
    CLIENT_RUNS=$((CLIENT_RUNS + 1))
    v1_fps100=$(vk_fps_x100 "$VK_FRAMES" "$VK_ELAPSED_CS")
    v1_elapsed=$(awk -v c="$VK_ELAPSED_CS" 'BEGIN { printf "%.2f", c / 100 }')
    v1_fps=$(awk -v f="$v1_fps100" 'BEGIN { printf "%.2f", f / 100 }')
    v1_floor="-"
    v1_pct="-"
    if [ -n "$REFRESH_HZ" ]; then
        v1_pct=$(awk -v x="$v1_fps" -v r="$REFRESH_HZ" 'BEGIN { if (r > 0) printf "%.1f", x * 100 / r; else print "-" }')
    fi
    v1_fail=""

    if [ "$VK_HIT_DEADLINE" -eq 1 ]; then
        v1_fail="timed out after ${VK_TIMEOUT}s before rendering $VK_FRAMES frames"
    elif [ "$VK_RC" -ne 0 ]; then
        v1_fail="exit status $VK_RC (expected 0 after $VK_FRAMES frames)"
    fi
    if [ -z "$v1_fail" ] && grep -q 'VK_ERROR_DEVICE_LOST' "$v1_log"; then
        v1_fail="VK_ERROR_DEVICE_LOST reported"
    fi
    if [ -z "$v1_fail" ] && [ "$v1_val" = 1 ] && grep -q 'VUID-' "$v1_log"; then
        v1_fail="validation layer reported VUID errors: $(grep -m1 'VUID-' "$v1_log")"
    fi
    if [ -z "$v1_fail" ] && grep -qi 'llvmpipe\|lavapipe' "$v1_log"; then
        v1_fail="client log names a software rasterizer: $(grep -i -m1 'llvmpipe\|lavapipe' "$v1_log")"
    fi
    if [ -z "$v1_fail" ] && [ "$KGSL_EXPECT" -eq 1 ] && [ "$VK_KGSL_SEEN" -eq 0 ] &&
       [ "$VK_FD_SAMPLES" -ge 3 ]; then
        v1_fail="overlay build: /dev/kgsl-3d0 was never held by the client in $VK_FD_SAMPLES fd samples"
    fi
    if [ -z "$v1_fail" ] && [ "$KGSL_EXPECT" -eq 1 ] && [ "$VK_KGSL_SEEN" -eq 0 ] &&
       [ "$VK_FD_SAMPLES" -lt 3 ]; then
        log_warn "$v1_tag: only $VK_FD_SAMPLES fd samples (need 3 at 1 s), /dev/kgsl-3d0 holder check not evaluated"
    fi
    if [ -z "$v1_fail" ] && [ "$v1_pm" = fifo ] && [ "$v1_val" = 1 ]; then
        log_info "$v1_tag: fps floor not evaluated (validation layer overhead); VUID, exit status and deadline checks apply"
    elif [ -z "$v1_fail" ] && [ "$v1_pm" = fifo ]; then
        if [ -n "$REFRESH_HZ" ]; then
            # budget = frames / (pct% * refresh) + start-up allowance
            v1_floor=$(awk -v r="$REFRESH_HZ" -v p="$VK_FPS_FLOOR_PCT" -v f="$VK_FRAMES" \
                -v a="$VK_STARTUP_ALLOW" 'BEGIN { printf "%.2f", f / ((f / (r * p / 100.0)) + a) }')
            if ! awk -v x="$v1_fps" -v y="$v1_floor" 'BEGIN { exit !(x + 0 >= y + 0) }'; then
                v1_fail="fifo frame rate ${v1_fps} fps is below the floor ${v1_floor} fps (${VK_FPS_FLOOR_PCT}% of ${REFRESH_HZ}Hz, ${VK_STARTUP_ALLOW}s start-up allowance)"
            fi
        else
            log_warn "$v1_tag: connector refresh unknown, fifo frame-rate floor not evaluated"
        fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$v1_bin" "$v1_wsi" "$v1_pm" "$VK_RC" \
        "$VK_HIT_DEADLINE" "$v1_elapsed" "$v1_fps" "$v1_floor" "${v1_fail:-ok}" >>"$RUN_TABLE"
    log_info "RESULT $v1_tag rc=$VK_RC timed_out=$VK_HIT_DEADLINE elapsed=${v1_elapsed}s fps=$v1_fps floor=$v1_floor refresh_pct=$v1_pct kgsl_held=$VK_KGSL_SEEN samples=$VK_FD_SAMPLES"
    if [ -n "$v1_fail" ]; then
        log_info "---- tail of $v1_log (last 30 lines) ----"
        tail -n 30 "$v1_log"
        log_info "---- end ----"
        test_result_record FAIL "$v1_tag: $v1_fail"
    else
        test_result_record PASS "$v1_tag: rendered $VK_FRAMES frames in ${v1_elapsed}s at ${v1_fps} fps"
    fi
}

# vk_wsi_runs WSI
# Run every client on one WSI in each present mode vulkaninfo lists for the
# surface (fifo is always run, it is the one mode the spec requires), then the
# validation run.
vk_wsi_runs() {
    vw_wsi="$1"
    vw_info="$OUT_DIR/vulkaninfo_full_$vw_wsi.txt"
    vk_env_run "$ENV_FILE" -- vulkaninfo >"$vw_info" 2>&1
    vw_modes=$(vk_surface_present_modes "$vw_info" "$HW_IDX" 2>"$OUT_DIR/present_modes_other_$vw_wsi.txt")
    if [ -s "$OUT_DIR/present_modes_other_$vw_wsi.txt" ]; then
        log_info "WSI $vw_wsi: $(tr '\n' ' ' <"$OUT_DIR/present_modes_other_$vw_wsi.txt")"
    fi
    if ! printf '%s\n' "$vw_modes" | grep -qx fifo; then
        log_warn "WSI $vw_wsi: vulkaninfo lists no FIFO present mode for the surface (listed: ${vw_modes:-none}), running fifo anyway as the spec requires it"
        vw_modes=$(printf 'fifo\n%s\n' "$vw_modes" | grep -v '^$')
    fi
    log_info "WSI $vw_wsi: present modes listed for GPU$HW_IDX, to run: $(printf '%s' "$vw_modes" | tr '\n' ' ')"
    for vw_bin in $AVAILABLE_BINS; do
        for vw_pm in $vw_modes; do
            vk_one "$vw_bin" "$vw_wsi" "$vw_pm" "$(vk_present_mode_enum "$vw_pm")" 0
        done
    done
    vw_do_val=0
    case "$VK_VALIDATE" in
        1) vw_do_val=1 ;;
        auto) vw_do_val=$HAVE_VALIDATION ;;
    esac
    if [ "$vw_do_val" -eq 1 ]; then
        for vw_bin in $AVAILABLE_BINS; do
            if [ "$vw_bin" = vkcube ]; then
                vk_one "$vw_bin" "$vw_wsi" fifo 2 1
            fi
        done
    else
        log_info "WSI $vw_wsi: validation run skipped (validation layer installed=$HAVE_VALIDATION, mode=$VK_VALIDATE)"
    fi
}

WSI_RAN=0
for vk_w in $VK_WSI_LIST; do
    case "$vk_w" in
    wayland)
        if ! weston_prepare_runtime "$TESTNAME" "$VK_WAIT_SECS" client 0; then
            test_result_record SKIP "wayland WSI: no usable Weston runtime"
            continue
        fi
        if [ -z "${DISPLAY_WAYLAND_SOCKET:-}" ]; then
            test_result_record SKIP "wayland WSI: weston_prepare_runtime exported no socket"
            continue
        fi
        if [ "${DISPLAY_RUNTIME_MODEL:-}" = "desktop-gnome-session" ]; then
            test_result_record SKIP "wayland WSI: GNOME desktop session needs a user session client, unsupported here"
            continue
        fi
        printf 'XDG_RUNTIME_DIR=%s\nWAYLAND_DISPLAY=%s\n' \
            "$(dirname "$DISPLAY_WAYLAND_SOCKET")" "$(basename "$DISPLAY_WAYLAND_SOCKET")" >"$ENV_FILE"
        log_info "Wayland socket: $DISPLAY_WAYLAND_SOCKET"
        WSI_RAN=$((WSI_RAN + 1))
        vk_wsi_runs wayland
        ;;
    display)
        if [ -z "$CONNECTED" ] || [ "$CONNECTED" = none ]; then
            test_result_record SKIP "display WSI: display_connected_summary found no connected connector"
            continue
        fi
        if ! vulkaninfo 2>/dev/null | grep -q 'VK_KHR_display'; then
            test_result_record SKIP "display WSI: VK_KHR_display is not an instance extension of this Vulkan driver"
            continue
        fi
        if weston_has_running_process; then
            log_info "Stopping Weston so the client can own the display"
            if weston_stop >/dev/null 2>&1; then
                weston_stopped_by_test=1
            else
                weston_stopped_by_test=1
                log_warn "weston_stop returned non-zero, restoring at exit anyway"
            fi
        fi
        : >"$ENV_FILE"
        WSI_RAN=$((WSI_RAN + 1))
        vk_wsi_runs display
        if ! restore_weston; then
            test_result_record FAIL "Weston did not come back after the display WSI runs"
        fi
        ;;
    esac
done

# ---- kernel evidence ----
scan_dmesg_errors "$OUT_DIR/dmesg_after" 'kgsl|adreno|msm_drm|drm/msm|a6xx|a7xx|gpu' >/dev/null 2>&1
log_info "Kernel log access: ${DMESG_ACCESS_STATUS:-unknown}"
kernel_fault_scan "$BASE_SNAP" "$OUT_DIR/dmesg_after/dmesg_snapshot.log" "$OUT_DIR/kernel_faults.log"
kf_rc=$?
case "$kf_rc" in
    0)
        log_info "Kernel fault block:"
        head -n 40 "$OUT_DIR/kernel_faults.log"
        test_result_record FAIL "kernel fault signatures logged during the client runs, see $OUT_DIR/kernel_faults.log"
        ;;
    1) test_result_record PASS "no kernel fault signatures logged during $CLIENT_RUNS client runs" ;;
    *) log_warn "kernel fault scan evidence unavailable (rc=$kf_rc), not used for the verdict" ;;
esac

log_info "Run table (results/$TESTNAME/runs.tsv):"
cat "$RUN_TABLE"

if [ "$CLIENT_RUNS" -eq 0 ]; then
    test_result_finish_skip_unless_failed "$TESTNAME SKIP - no WSI variant could run (wayland: no Weston, display: no connector or VK_KHR_display)"
fi
test_result_finish
