#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Validate Vulkan rendering on the hardware GPU with vkcube, headless and on
# a Wayland window.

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
if [ -r "$TOOLS/lib_pkg_provider.sh" ]; then
    # shellcheck disable=SC1090,SC1091
    . "$TOOLS/lib_pkg_provider.sh"
fi

TESTNAME="Vulkan_Vkcube_Validation"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"
OUT_DIR="$SCRIPT_DIR/results"

VKCUBE_BIN_PATH="${VKCUBE_BIN_PATH:-}"
APP_FALLBACK_DIR="${APP_FALLBACK_DIR:-}"
FRAMES="${FRAMES:-3000}"
RUN_TIMEOUT="${RUN_TIMEOUT:-120}"
WAIT_SECS="${WAIT_SECS:-10}"

VKCUBE_SW_DEVICE_REGEX='llvmpipe|lavapipe|swiftshader|softpipe|software'

usage() {
    cat <<EOF_USAGE
Usage: $0 [OPTIONS]
  --bin-path FILE     vkcube binary to run (default: --app-dir, then PATH)
  --app-dir DIR       Directory holding a staged vkcube, for example the
                      LAVA test-binaries overlay
  --frames N          Frames to present in the Wayland run (default: $FRAMES)
  --timeout N         Seconds allowed for each vkcube run (default: $RUN_TIMEOUT)
  --wait-secs N       Weston readiness timeout (default: $WAIT_SECS)
  -h, --help          Show this help
The same settings can be given as VKCUBE_BIN_PATH, APP_FALLBACK_DIR, FRAMES,
RUN_TIMEOUT and WAIT_SECS environment variables.
EOF_USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted by signal"' HUP INT TERM

while [ $# -gt 0 ]; do
    case "$1" in
        --bin-path) VKCUBE_BIN_PATH="${2:-}"; shift 2 ;;
        --app-dir) APP_FALLBACK_DIR="${2:-}"; shift 2 ;;
        --frames) FRAMES="${2:-}"; shift 2 ;;
        --timeout) RUN_TIMEOUT="${2:-}"; shift 2 ;;
        --wait-secs) WAIT_SECS="${2:-}"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "help requested, nothing was run" ;;
        *)
            usage
            test_result_finish FAIL "unknown or incomplete option: $1"
            ;;
    esac
done

for vc_opt in "FRAMES=$FRAMES" "RUN_TIMEOUT=$RUN_TIMEOUT" "WAIT_SECS=$WAIT_SECS"; do
    case "${vc_opt#*=}" in
        ''|*[!0-9]*|0*) test_result_finish FAIL "invalid ${vc_opt%%=*} '${vc_opt#*=}', need a positive integer" ;;
    esac
done

mkdir -p "$OUT_DIR" || test_result_finish FAIL "cannot create $OUT_DIR"

# vkcube_resolve_binary
# Set VKCUBE_BIN from --bin-path, then the staged directory, then PATH.
# Returns 0 found, 1 explicit path unusable, 2 not found.
vkcube_resolve_binary() {
    VKCUBE_BIN=""
    if [ -n "$VKCUBE_BIN_PATH" ]; then
        vrb_candidate="$VKCUBE_BIN_PATH"
    elif [ -n "$APP_FALLBACK_DIR" ] && [ -f "$APP_FALLBACK_DIR/vkcube" ]; then
        vrb_candidate="$APP_FALLBACK_DIR/vkcube"
    else
        vrb_candidate="$(command -v vkcube 2>/dev/null || true)"
        [ -n "$vrb_candidate" ] || return 2
    fi
    [ -f "$vrb_candidate" ] || return 1
    # A file overlay lands without the execute bit.
    if [ ! -x "$vrb_candidate" ]; then
        chmod u+x "$vrb_candidate" 2>/dev/null || return 1
    fi
    VKCUBE_BIN="$vrb_candidate"
    return 0
}

# vkcube_frames <log>
# Print the frame count from the last "Rendered N frames" line.
vkcube_frames() {
    sed -n 's/^Rendered \([0-9][0-9]*\) frames.*/\1/p' "$1" | tail -n 1
}

# vkcube_device <log>
# Print the Vulkan device name vkcube selected.
vkcube_device() {
    sed -n 's/^vendor id [0-9a-fA-F]*, device name //p' "$1" | head -n 1
}

# vkcube_check_run <label> <rc> <log> <min-frames> <mode>
# Record PASS or FAIL for one finished vkcube run.
vkcube_check_run() {
    vcr_label="$1"
    vcr_rc="$2"
    vcr_log="$3"
    vcr_min="$4"
    vcr_mode="$5"
    vcr_frames="$(vkcube_frames "$vcr_log")"
    vcr_device="$(vkcube_device "$vcr_log")"

    vcr_reason=""
    if [ "$vcr_rc" -eq 124 ]; then
        vcr_reason="vkcube did not finish within ${RUN_TIMEOUT}s"
    elif [ "$vcr_rc" -ne 0 ]; then
        vcr_reason="vkcube exited rc=$vcr_rc"
    elif ! grep -q "^vkcube: display mode $vcr_mode," "$vcr_log"; then
        vcr_reason="vkcube did not run in $vcr_mode mode"
    elif ! printf '%s\n' "$vcr_device" | grep -qi 'adreno'; then
        vcr_reason="device '${vcr_device:-unknown}' is not the Adreno GPU"
    elif [ -z "$vcr_frames" ] || [ "$vcr_frames" -lt "$vcr_min" ]; then
        vcr_reason="rendered ${vcr_frames:-no} frames, expected $vcr_min"
    elif ! grep -q '^vkcube: PASS$' "$vcr_log"; then
        vcr_reason="no 'vkcube: PASS' result line"
    fi

    if [ -n "$vcr_reason" ]; then
        log_file_with_label "$vcr_log" "$vcr_label vkcube output" 2>/dev/null || sed -n '1,80p' "$vcr_log"
        test_result_record FAIL "$vcr_label: $vcr_reason"
        return 1
    fi
    test_result_record PASS "$vcr_label: $(sed -n 's/^\(Rendered .*\)$/\1/p' "$vcr_log" | tail -n 1), device '$vcr_device'"
    return 0
}

log_info "=== $TESTNAME: frames=$FRAMES timeout=${RUN_TIMEOUT}s ==="

vkcube_resolve_binary
case "$?" in
    0) ;;
    1) test_result_finish FAIL "vkcube binary '${VKCUBE_BIN_PATH:-$APP_FALLBACK_DIR/vkcube}' is missing or cannot be made executable" ;;
    *) test_result_finish SKIP "vkcube not found in --bin-path, --app-dir (${APP_FALLBACK_DIR:-unset}) or PATH" ;;
esac
log_info "Using vkcube: $VKCUBE_BIN"

# The suite needs the -c frame count and the PASS/FAIL result line. Asking for
# -c without a value prints the usage and exits before any Vulkan setup.
probe_log="$OUT_DIR/probe.log"
run_with_timeout 10 "$VKCUBE_BIN" -c >"$probe_log" 2>&1
if ! grep -q -- '-c <count>' "$probe_log"; then
    sed -n '1,20p' "$probe_log"
    test_result_finish FAIL "$VKCUBE_BIN has no -c <count> option, use the vkcube build that prints 'Rendered N frames' and a PASS/FAIL line"
fi

if [ -e /dev/kgsl-3d0 ]; then
    log_info "GPU stack: KGSL (/dev/kgsl-3d0)"
else
    log_info "GPU stack: DRM msm/freedreno"
fi

mark="$(kernel_log_mark 2>/dev/null || true)"

# 1. Headless: one frame rendered off screen and written to a PNG.
head_log="$OUT_DIR/headless.log"
head_png="$OUT_DIR/cube.png"
rm -f "$head_png"
log_info "run: $VKCUBE_BIN -n -o $head_png"
run_with_timeout "$RUN_TIMEOUT" "$VKCUBE_BIN" -n -o "$head_png" >"$head_log" 2>&1
head_rc=$?
head_device="$(vkcube_device "$head_log")"
if printf '%s\n' "$head_device" | grep -qiE "$VKCUBE_SW_DEVICE_REGEX"; then
    test_result_finish SKIP "only a software Vulkan device is available ($head_device)"
fi
if vkcube_check_run "headless" "$head_rc" "$head_log" 1 headless; then
    if [ -s "$head_png" ]; then
        test_result_record PASS "headless image: $head_png written"
    else
        test_result_record FAIL "headless image: $head_png is missing or empty"
    fi
fi

# 2. Wayland: FRAMES frames presented to a Weston window.
if ! display_log_snapshot_and_require_connector "$TESTNAME" 200; then
    test_result_record SKIP "wayland: no connected DRM display"
else
    vc_os="unknown"
    if command -v pkg_detect_os_id >/dev/null 2>&1; then
        vc_os="$(pkg_detect_os_id 2>/dev/null || true)"
    fi
    display_detect_build_flavour
    vc_ready=1
    case "$vc_os" in
        debian|ubuntu|centos|rhel|fedora)
            weston_prepare_runtime "$TESTNAME" "$WAIT_SECS" client 0 || vc_ready=0
            ;;
        *)
            display_prepare_image_weston_runtime "$TESTNAME" "$WAIT_SECS" "$DISPLAY_BUILD_FLAVOUR" || vc_ready=0
            ;;
    esac
    if [ "$vc_ready" -eq 0 ] || [ -z "${DISPLAY_WAYLAND_SOCKET:-}" ] || [ ! -S "$DISPLAY_WAYLAND_SOCKET" ]; then
        test_result_record FAIL "wayland: no usable Weston socket (${DISPLAY_WAYLAND_SOCKET:-none})"
    else
        wl_log="$OUT_DIR/wayland.log"
        log_info "run: $VKCUBE_BIN -m wayland -c $FRAMES on $DISPLAY_WAYLAND_SOCKET"
        (
            WAYLAND_DISPLAY="$(basename "$DISPLAY_WAYLAND_SOCKET")"
            XDG_RUNTIME_DIR="$(dirname "$DISPLAY_WAYLAND_SOCKET")"
            export WAYLAND_DISPLAY XDG_RUNTIME_DIR
            run_with_timeout "$RUN_TIMEOUT" "$VKCUBE_BIN" -m wayland -c "$FRAMES" >"$wl_log" 2>&1
        )
        wl_rc=$?
        vkcube_check_run "wayland" "$wl_rc" "$wl_log" "$FRAMES" wayland
    fi
fi

# 3. Kernel faults across both runs.
if [ -n "$mark" ]; then
    kl_win="$OUT_DIR/kernel.log"
    kernel_log_window_faults "$mark" "$kl_win" 'msm_gpu|adreno|a[2-8]xx_|msm_gem|msm_ringbuffer|freedreno|kgsl|msm_dpu|dpu_kms|msm_drm'
    case "$?" in
        0)
            sed -n '1,60p' "$kl_win.faults" | while IFS= read -r kl_line; do
                log_info "[fault] $kl_line"
            done
            test_result_record FAIL "kernel log: GPU/display fault during the runs, see $kl_win.faults"
            ;;
        1) test_result_record PASS "kernel log: no GPU/display fault during the runs" ;;
        *) test_result_record SKIP "kernel log unreadable, fault check not possible" ;;
    esac
else
    test_result_record SKIP "kernel log unreadable, fault check not possible"
fi

test_result_finish
