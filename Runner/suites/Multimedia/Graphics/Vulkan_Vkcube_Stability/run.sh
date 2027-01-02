#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Vulkan_Vkcube_Stability: Repeated vkcube and vkcubepp launches on the hardware Vulkan device under Weston; every launch must render all frames and leave no process or /dev/kgsl-3d0 holder behind.

usage() {
    cat <<EOF2
Usage: ${0##*/} [options]

Repeated vkcube and vkcubepp launches on the hardware Vulkan device under Weston; every launch must render all frames and leave no process or /dev/kgsl-3d0 holder behind.

Options:
  --iterations N        Launches per client, default 5.
  --frames N       Frames per launch, default 300.
  --timeout SECS   Deadline per launch, default 120.
  --binaries LIST  Clients, default "vkcube vkcubepp".
  --binary PATH    vkcube pushed to the target (any name), used for the
                   vkcube client before APP_FALLBACK_DIR and PATH.
  --app-dir DIR    Directory the CI controller staged vkcube in
                   (APP_FALLBACK_DIR), used without --binary.
  --present MODE   fifo, mailbox, immediate or fifo_relaxed, default fifo.
  --wait-secs S    Weston readiness wait, default 10.
  -h, --help       Show this help and exit.
EOF2
}

VK_ITERATIONS="5"
VK_FRAMES="300"
VK_TIMEOUT="120"
VK_BINARIES="vkcube vkcubepp"
VK_PRESENT="fifo"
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
            --iterations|--frames|--timeout|--binaries|--binary|--app-dir|--present|--wait-secs)
                if [ "$#" -lt 2 ]; then
                    PARSE_ERROR="$1 requires a value"
                    return 1
                fi
                pa_opt="$1"
                pa_val="$2"
                shift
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
            --iterations) VK_ITERATIONS="$pa_val" ;;
            --frames) VK_FRAMES="$pa_val" ;;
            --timeout) VK_TIMEOUT="$pa_val" ;;
            --binaries) VK_BINARIES="$pa_val" ;;
            --binary) VK_BINARY="$pa_val" ;;
            --app-dir) VK_APP_DIR="$pa_val" ;;
            --present) VK_PRESENT="$pa_val" ;;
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

TESTNAME="Vulkan_Vkcube_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

if [ "$PARSE_RC" -ne 0 ]; then
    test_result_finish FAIL "$TESTNAME FAIL - $PARSE_ERROR"
fi
for vk_chk in "VK_ITERATIONS=$VK_ITERATIONS" "VK_FRAMES=$VK_FRAMES" "VK_TIMEOUT=$VK_TIMEOUT" "VK_WAIT_SECS=$VK_WAIT_SECS"; do
    case "${vk_chk#*=}" in
        ''|*[!0-9]*)
            test_result_finish FAIL "$TESTNAME FAIL - ${vk_chk%%=*} must be a non-negative integer, got '${vk_chk#*=}'"
            ;;
    esac
done
if [ "$VK_ITERATIONS" -lt 1 ] || [ "$VK_FRAMES" -lt 1 ] || [ "$VK_TIMEOUT" -lt 1 ]; then
    test_result_finish FAIL "$TESTNAME FAIL - iterations, frames and timeout must be positive"
fi
if ! VK_PRESENT_ENUM=$(vk_present_mode_enum "$VK_PRESENT"); then
    test_result_finish FAIL "$TESTNAME FAIL - --present must be fifo, mailbox, immediate or fifo_relaxed, got '$VK_PRESENT'"
fi

OUT_DIR="$PWD/results/$TESTNAME"
mkdir -p "$OUT_DIR" || exit 1
ENV_FILE="$OUT_DIR/client.env"
# on_signal CODE
# Kill the running client and publish FAIL for an interrupted run.
on_signal() {
    if [ -n "${VK_CLIENT_PID:-}" ]; then
        kill -KILL "$VK_CLIENT_PID" 2>/dev/null
    fi
    (
        # shellcheck disable=SC2034 # consumed by the shared result finalizer
        TEST_RESULT_CLEANUP=""
        test_result_finish FAIL "$TESTNAME interrupted"
    )
    exit "$1"
}
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
trap 'on_signal 129' HUP

log_info "Config: iterations=$VK_ITERATIONS frames=$VK_FRAMES timeout=${VK_TIMEOUT}s binaries='$VK_BINARIES' binary=${VK_BINARY:-none} app_dir=${VK_APP_DIR:-none} present=$VK_PRESENT"

vk_preflight "$OUT_DIR"
pre_rc=$?
if [ "$pre_rc" -eq 2 ]; then
    test_result_finish SKIP "$TESTNAME SKIP - vulkaninfo is not installed on the image"
elif [ "$pre_rc" -eq 3 ]; then
    log_info "vulkaninfo summary tail:"
    tail -n 25 "$OUT_DIR/vulkaninfo_summary.txt"
    test_result_finish FAIL "$TESTNAME FAIL - the GPU Vulkan stack the image ships does not enumerate a hardware device ($VK_ENUM_FAIL)"
elif [ "$pre_rc" -ne 0 ]; then
    tail -n 25 "$OUT_DIR/vulkaninfo_summary.txt"
    test_result_finish SKIP "$TESTNAME SKIP - no INTEGRATED_GPU Adreno/Turnip device in vulkaninfo (software rasterizers are not accepted)"
fi
log_info "Hardware device GPU$HW_IDX '$HW_NAME' apiVersion=$HW_API driverVersion=$HW_DRV"

vk_resolve_clients "$VK_BINARIES" "$VK_BINARY" "$VK_APP_DIR"
case "$?" in
    0) ;;
    2) test_result_finish FAIL "$TESTNAME FAIL - $VK_CLIENT_REASON" ;;
    *) test_result_finish SKIP "$TESTNAME SKIP - $VK_CLIENT_REASON" ;;
esac
BINS="$VK_CLIENT_NAMES"

if ! weston_prepare_runtime "$TESTNAME" "$VK_WAIT_SECS" client 0 || [ -z "${DISPLAY_WAYLAND_SOCKET:-}" ]; then
    test_result_finish SKIP "$TESTNAME SKIP - no usable Weston runtime for the Wayland WSI"
fi
if [ "${DISPLAY_RUNTIME_MODEL:-}" = "desktop-gnome-session" ]; then
    test_result_finish SKIP "$TESTNAME SKIP - GNOME desktop session needs a user-session client, unsupported here"
fi
printf 'XDG_RUNTIME_DIR=%s\nWAYLAND_DISPLAY=%s\n' \
    "$(dirname "$DISPLAY_WAYLAND_SOCKET")" "$(basename "$DISPLAY_WAYLAND_SOCKET")" >"$ENV_FILE"
log_info "Wayland socket: $DISPLAY_WAYLAND_SOCKET"

scan_dmesg_errors "$OUT_DIR/dmesg_base" 'kgsl|adreno|msm_drm|drm/msm|a6xx|a7xx|gpu' >/dev/null 2>&1
BASE_SNAP="$OUT_DIR/dmesg_base/dmesg_snapshot.log"

# vk_launch BIN TAG
# One bounded launch; sets LAUNCH_FAIL (empty on success) and LAUNCH_FPS.
vk_launch() {
    vl_log="$OUT_DIR/$2.log"
    vk_run_client "$vl_log" "$VK_TIMEOUT" "$ENV_FILE" -- "$(vk_client_path "$1")" --c "$VK_FRAMES" --wsi wayland \
        --gpu_number "$HW_IDX" --present_mode "$VK_PRESENT_ENUM"
    LAUNCH_FAIL=""
    LAUNCH_FPS100=$(vk_fps_x100 "$VK_FRAMES" "$VK_ELAPSED_CS")
    if [ "$VK_HIT_DEADLINE" -eq 1 ]; then
        LAUNCH_FAIL="timed out after ${VK_TIMEOUT}s"
    elif [ "$VK_RC" -ne 0 ]; then
        LAUNCH_FAIL="exit status $VK_RC"
    elif grep -q 'VK_ERROR_DEVICE_LOST' "$vl_log"; then
        LAUNCH_FAIL="VK_ERROR_DEVICE_LOST reported"
    elif grep -qi 'llvmpipe\|lavapipe' "$vl_log"; then
        LAUNCH_FAIL="software rasterizer named in client log"
    fi
    if [ -n "$LAUNCH_FAIL" ]; then
        log_info "---- tail of $vl_log ----"
        tail -n 30 "$vl_log"
        log_info "---- end ----"
    fi
}

BASE_HOLDERS=$(vk_kgsl_holders)
BASE_MEM=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)
BASE_PROCS=$(vk_proc_count)
log_info "Baseline: kgsl_holders=$BASE_HOLDERS MemAvailable=${BASE_MEM}kB processes=$BASE_PROCS"
printf 'iter\tbinary\trc\telapsed_s\tfps\tkgsl_holders_after\tmem_avail_kb\tresult\n' >"$OUT_DIR/iterations.tsv"
it=1
while [ "$it" -le "$VK_ITERATIONS" ]; do
    for bin in $BINS; do
        vk_launch "$bin" "iter${it}_$bin"
        holders=$(vk_kgsl_holders)
        mem=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)
        res=ok
        if [ -n "$LAUNCH_FAIL" ]; then
            res="$LAUNCH_FAIL"
        elif [ "$holders" -gt "$BASE_HOLDERS" ]; then
            res="kgsl-3d0 still held by $holders processes after exit (baseline $BASE_HOLDERS)"
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$it" "$bin" "$VK_RC" \
            "$(awk -v c="$VK_ELAPSED_CS" 'BEGIN { printf "%.2f", c / 100 }')" \
            "$(awk -v f="$LAUNCH_FPS100" 'BEGIN { printf "%.2f", f / 100 }')" "$holders" "$mem" "$res" >>"$OUT_DIR/iterations.tsv"
        log_info "iteration $it/$VK_ITERATIONS $bin: $res (fps $(awk -v f="$LAUNCH_FPS100" 'BEGIN { printf "%.2f", f / 100 }'), kgsl_holders=$holders, MemAvailable=${mem}kB)"
        if [ "$res" != ok ]; then
            test_result_record FAIL "iteration $it $bin: $res"
            break 2
        fi
    done
    it=$((it + 1))
done
if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_record PASS "$VK_ITERATIONS iterations of '$BINS' each rendered $VK_FRAMES frames with no leaked kgsl holders"
fi
END_PROCS=$(vk_proc_count)
END_MEM=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)
log_info "End: processes=$END_PROCS (baseline $BASE_PROCS) MemAvailable=${END_MEM}kB (baseline ${BASE_MEM}kB), reported for diagnosis, system-wide memory is not a verdict gate"
for vk_e in $VK_CLIENTS; do
    if pgrep -x "$(basename "${vk_e#*=}")" >/dev/null 2>&1; then
        test_result_record FAIL "cube client ${vk_e#*=} is still running after the last iteration"
    fi
done

scan_dmesg_errors "$OUT_DIR/dmesg_after" 'kgsl|adreno|msm_drm|drm/msm|a6xx|a7xx|gpu' >/dev/null 2>&1
kernel_fault_scan "$BASE_SNAP" "$OUT_DIR/dmesg_after/dmesg_snapshot.log" "$OUT_DIR/kernel_faults.log"
case "$?" in
    0)
        head -n 40 "$OUT_DIR/kernel_faults.log"
        test_result_record FAIL "kernel fault signatures logged during the run, see $OUT_DIR/kernel_faults.log"
        ;;
    1) test_result_record PASS "no kernel fault signatures logged during the run" ;;
    *) log_warn "kernel fault scan evidence unavailable, not used for the verdict" ;;
esac
test_result_finish
