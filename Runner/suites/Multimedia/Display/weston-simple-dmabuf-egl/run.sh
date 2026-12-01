#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Validate weston-simple-dmabuf-egl through an existing usable Weston runtime.
#
# weston-simple-dmabuf-egl is an EGL/GLES client that allocates its render
# buffers through GBM and shares them with the compositor over the Wayland
# linux-dmabuf protocol (zero-copy DMA-BUF import), rather than through EGL's
# wl_egl_window/EGLSurface path (weston-simple-egl) or CPU shared-memory
# buffers (weston-simple-damage/weston-flower). It validates that the
# compositor's DMA-BUF import and linux-dmabuf protocol paths function
# correctly end to end with real GPU-backed buffers.
#
# Graphics-mode policy:
# - --auto is the default and preserves the currently active graphics stack.
# - --base validates that the active runtime is the MSM/freedreno base stack.
# - --overlay validates that the active runtime is the KGSL/Adreno overlay stack.
# - This runner does not install/remove graphics packages, modify boot artifacts,
#   or restart Weston merely to change graphics mode.
#
# The existing Weston runtime is discovered and reused. PASS/FAIL/SKIP is
# written to the result file and testcase outcome paths exit 0 for LAVA.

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
    echo "[ERROR] Could not find init_env, starting at $SCRIPT_DIR" >&2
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

TESTNAME="weston-simple-dmabuf-egl"

DURATION="${DURATION:-30s}"
STOP_GRACE="${STOP_GRACE:-3s}"
WAIT_SECS="${WAIT_SECS:-10}"
ALLOW_RELAUNCH="${ALLOW_RELAUNCH:-0}"
VALIDATE_WAYLAND_PROTO="${VALIDATE_WAYLAND_PROTO:-1}"
VALIDATE_SCREENSHOT="${VALIDATE_SCREENSHOT:-0}"
REQUESTED_GRAPHICS_MODE="${REQUESTED_GRAPHICS_MODE:-auto}"

OS_ID="unknown"
DESKTOP_OS=0
APP_PID=""

# Track whether this invocation started a private Weston runtime so cleanup
# can stop it and restore the display manager. These are set after
# weston_prepare_runtime / display_prepare_desktop_weston_runtime returns.
_INVOCATION_OWNS_RUNTIME=0
_INVOCATION_WESTON_PID=""
_INVOCATION_DM_STATE_FILE=""
_INVOCATION_TRANSIENT_UNIT=""

# Initialize the result file at the suite's absolute path before argument
# parsing so that any early exit from an invalid option or missing argument
# writes FAIL rather than leaving a stale result from a previous run.
# Using SCRIPT_DIR (absolute) rather than a relative path ensures the correct
# file is targeted regardless of the caller's working directory.
if command -v test_result_init >/dev/null 2>&1; then
    test_result_init "$TESTNAME" "${SCRIPT_DIR}/${TESTNAME}.res" 2>/dev/null || \
        rm -f "${SCRIPT_DIR}/${TESTNAME}.res" 2>/dev/null || true
else
    rm -f "${SCRIPT_DIR}/${TESTNAME}.res" 2>/dev/null || true
fi

while [ "$#" -gt 0 ]; do
    case "$1" in
        --base|--no-overlay)
            REQUESTED_GRAPHICS_MODE="base"
            ;;

        --overlay|--qcom-overlay|--enable-overlay)
            REQUESTED_GRAPHICS_MODE="overlay"
            ;;

        --auto)
            REQUESTED_GRAPHICS_MODE="auto"
            ;;

        --wait-secs)
            shift

            if [ "$#" -eq 0 ]; then
                log_fail "--wait-secs requires an argument"
                test_result_finish FAIL "$TESTNAME FAIL - --wait-secs requires an argument"
            fi

            WAIT_SECS="$1"
            ;;

        --wait-secs=*)
            WAIT_SECS=${1#*=}
            ;;

        --allow-relaunch)
            ALLOW_RELAUNCH=1
            ;;

        --no-allow-relaunch)
            ALLOW_RELAUNCH=0
            ;;

        --validate-wayland-proto)
            VALIDATE_WAYLAND_PROTO=1
            ;;

        --no-validate-wayland-proto)
            VALIDATE_WAYLAND_PROTO=0
            ;;

        --validate-screenshot)
            VALIDATE_SCREENSHOT=1
            ;;

        --no-validate-screenshot)
            VALIDATE_SCREENSHOT=0
            ;;

        -h|--help)
            cat <<EOF_USAGE
Usage: $0 [OPTIONS]

Graphics options:
  --auto                    Reuse and validate the active graphics stack, default
  --base                    Require the active MSM/freedreno base stack
  --overlay                 Require the active KGSL/Adreno overlay stack

Runtime options:
  --wait-secs N             Weston readiness timeout, default: 10
  --allow-relaunch          Allow recovery of an existing managed Weston runtime
  --no-allow-relaunch       Do not allow managed Weston recovery, default

Validation options:
  --validate-wayland-proto  Require Wayland protocol evidence, default
  --no-validate-wayland-proto
  --validate-screenshot     Enable screenshot-delta validation
  --no-validate-screenshot  Disable screenshot-delta validation, default

Other options:
  -h, --help                Show this help

Environment:
  DURATION                  Client runtime, default: 30s
  STOP_GRACE                Client termination grace, default: 3s
  REQUESTED_GRAPHICS_MODE   auto, base, or overlay
EOF_USAGE
            exit 0
            ;;

        *)
            log_fail "Unknown option: $1"
            test_result_finish FAIL "$TESTNAME FAIL - unknown option: $1"
            ;;
    esac

    shift
done

case "$REQUESTED_GRAPHICS_MODE" in
    auto|base|overlay)
        ;;
    *)
        log_fail "Unsupported graphics mode: $REQUESTED_GRAPHICS_MODE"
        test_result_finish FAIL "$TESTNAME FAIL - unsupported graphics mode: $REQUESTED_GRAPHICS_MODE"
        ;;
esac

case "$WAIT_SECS" in
    ''|*[!0-9]*)
        log_fail "WAIT_SECS must be a positive integer: $WAIT_SECS"
        test_result_finish FAIL "$TESTNAME FAIL - invalid WAIT_SECS: $WAIT_SECS"
        ;;
esac

if [ "$WAIT_SECS" -le 0 ]; then
    log_fail "WAIT_SECS must be greater than zero: $WAIT_SECS"
    test_result_finish FAIL "$TESTNAME FAIL - invalid WAIT_SECS: $WAIT_SECS"
fi

case "$ALLOW_RELAUNCH" in
    0|1)
        ;;
    *)
        log_fail "ALLOW_RELAUNCH must be 0 or 1: $ALLOW_RELAUNCH"
        test_result_finish FAIL "$TESTNAME FAIL - invalid ALLOW_RELAUNCH: $ALLOW_RELAUNCH"
        ;;
esac

case "$VALIDATE_WAYLAND_PROTO" in
    0|1)
        ;;
    *)
        log_fail "VALIDATE_WAYLAND_PROTO must be 0 or 1: $VALIDATE_WAYLAND_PROTO"
        test_result_finish FAIL "$TESTNAME FAIL - invalid VALIDATE_WAYLAND_PROTO: $VALIDATE_WAYLAND_PROTO"
        ;;
esac

case "$VALIDATE_SCREENSHOT" in
    0|1)
        ;;
    *)
        log_fail "VALIDATE_SCREENSHOT must be 0 or 1: $VALIDATE_SCREENSHOT"
        test_result_finish FAIL "$TESTNAME FAIL - invalid VALIDATE_SCREENSHOT: $VALIDATE_SCREENSHOT"
        ;;
esac

test_path="$(find_test_case_by_name "$TESTNAME" 2>/dev/null || true)"

if [ -z "$test_path" ] || [ ! -d "$test_path" ]; then
    log_fail "$TESTNAME FAIL - test directory not found"
    echo "$TESTNAME FAIL" >"./${TESTNAME}.res"
    exit 1
fi

cd "$test_path" || exit 1

RES_FILE="./${TESTNAME}.res"
RUN_LOG="./${TESTNAME}_run.log"
ts="$(date +%Y%m%d-%H%M%S 2>/dev/null || printf '%s' 0)"
STDOUT_LOG="./${TESTNAME}_stdout_${ts}.log"

# Re-initialize now that we are in the correct test directory. This clears any
# result written by an early validation exit above and resets the counters.
if command -v test_result_init >/dev/null 2>&1; then
    test_result_init "$TESTNAME" "$RES_FILE" 2>/dev/null || : >"$RES_FILE"
else
    : >"$RES_FILE"
fi
: >"$RUN_LOG"
: >"$STDOUT_LOG"

# cleanup_client stops the background client process and then chains the
# init_env stdout/FIFO capture cleanup (_runner_stdout_cleanup) so its pipe
# and tee process are drained before the shell exits.
#
# bounded_timeout_cancel from functestlib.sh handles the KILL escalation and
# returns non-zero when the child survives, retaining the PID so callers can
# detect and report the failure without discarding ownership.
# shellcheck disable=SC2317
cleanup_client()
{
    cc_status="${1:-$?}"

    # Stop the test client first.
    if [ -n "${APP_PID:-}" ] && kill -0 "$APP_PID" 2>/dev/null; then
        kill -TERM "$APP_PID" 2>/dev/null || true
        if command -v bounded_timeout_cancel >/dev/null 2>&1; then
            BOUNDED_TIMEOUT_PID="$APP_PID" bounded_timeout_cancel
            _cc_stop_rc=$?
        else
            _cc_stop_rc=0
            sg=0
            while [ "$sg" -lt 3 ] && kill -0 "$APP_PID" 2>/dev/null; do
                sleep 1; sg=$((sg + 1))
            done
            if kill -0 "$APP_PID" 2>/dev/null; then
                kill -KILL "$APP_PID" 2>/dev/null || true
                sg=0
                while [ "$sg" -lt 3 ] && kill -0 "$APP_PID" 2>/dev/null; do
                    sleep 1; sg=$((sg + 1))
                done
                kill -0 "$APP_PID" 2>/dev/null && _cc_stop_rc=1
            fi
        fi
        if [ "$_cc_stop_rc" -ne 0 ]; then
            # Child survived SIGKILL: retain APP_PID (do not reap).
            log_warn "$TESTNAME cleanup: client PID $APP_PID did not terminate after SIGKILL"
        else
            if ! kill -0 "$APP_PID" 2>/dev/null; then
                wait "$APP_PID" 2>/dev/null || true
            fi
            APP_PID=""
        fi
    else
        APP_PID=""
    fi

    # Stop any private Weston runtime that this invocation started, and
    # restore the display manager if it was stopped for DRM ownership.
    # Preexisting runtimes (those not started by this invocation) are
    # left untouched.
    if [ "${_INVOCATION_OWNS_RUNTIME:-0}" = "1" ]; then
        # Stop transient systemd unit if used.
        if [ -n "${_INVOCATION_TRANSIENT_UNIT:-}" ]; then
            if command -v display_stop_transient_weston_runtime >/dev/null 2>&1; then
                display_stop_transient_weston_runtime 1 || true
            elif command -v systemctl >/dev/null 2>&1; then
                systemctl stop "$_INVOCATION_TRANSIENT_UNIT" >/dev/null 2>&1 || true
            fi
        fi

        # Stop direct-launch Weston PID if used.
        if [ -n "${_INVOCATION_WESTON_PID:-}" ] &&
           kill -0 "$_INVOCATION_WESTON_PID" 2>/dev/null; then
            kill -TERM "$_INVOCATION_WESTON_PID" 2>/dev/null || true
            if command -v bounded_timeout_cancel >/dev/null 2>&1; then
                BOUNDED_TIMEOUT_PID="$_INVOCATION_WESTON_PID" bounded_timeout_cancel || true
            else
                _rw=0
                while [ "$_rw" -lt 5 ] && kill -0 "$_INVOCATION_WESTON_PID" 2>/dev/null; do
                    sleep 1; _rw=$((_rw + 1))
                done
                if kill -0 "$_INVOCATION_WESTON_PID" 2>/dev/null; then
                    kill -KILL "$_INVOCATION_WESTON_PID" 2>/dev/null || true
                fi
            fi
            wait "$_INVOCATION_WESTON_PID" 2>/dev/null || true
            _INVOCATION_WESTON_PID=""
        fi

        # Restore the display manager using the state file recorded by
        # display_stop_service_for_drm / display_prepare_desktop_weston_runtime.
        if [ -n "${_INVOCATION_DM_STATE_FILE:-}" ] &&
           [ -s "$_INVOCATION_DM_STATE_FILE" ]; then
            if command -v display_restore_service_from_state >/dev/null 2>&1; then
                display_restore_service_from_state "$_INVOCATION_DM_STATE_FILE" || true
            fi
        fi

        _INVOCATION_OWNS_RUNTIME=0
    fi

    # Chain the init_env stdout capture cleanup when it is active so the tee
    # pipe and FIFO are drained before the process exits.  _runner_stdout_cleanup
    # clears the traps and calls exit, so this must be the last statement.
    if [ "${__RUN_STDOUT_ACTIVE:-0}" = "1" ] &&
       command -v _runner_stdout_cleanup >/dev/null 2>&1; then
        _runner_stdout_cleanup "$cc_status"
    else
        exit "$cc_status"
    fi
}

# Replace the init_env signal traps with our own so cleanup_client runs first.
# cleanup_client chains _runner_stdout_cleanup at the end to preserve the
# stdout capture teardown installed by init_env.
trap 'cleanup_client "$?"' EXIT
trap 'cleanup_client 129' HUP
trap 'cleanup_client 130' INT
trap 'cleanup_client 143' TERM

if command -v pkg_detect_os_id >/dev/null 2>&1; then
    OS_ID="$(pkg_detect_os_id 2>/dev/null || true)"
elif [ -r /etc/os-release ]; then
    OS_ID="$(
        sed -n 's/^ID=//p' /etc/os-release |
            head -n 1 |
            tr -d '"' |
            tr '[:upper:]' '[:lower:]'
    )"
fi

[ -n "$OS_ID" ] || OS_ID="unknown"

case "$OS_ID" in
    debian|ubuntu|centos|rhel|fedora)
        DESKTOP_OS=1
        ;;
esac

log_info "Weston log directory, $SCRIPT_DIR"
log_info "--------------------------------------------------------------------------"
log_info "------------------- Starting ${TESTNAME} Testcase --------------------------"
log_info "Detected OS, $OS_ID"
log_info "Config, REQUESTED_GRAPHICS_MODE=${REQUESTED_GRAPHICS_MODE} DURATION=${DURATION} WAIT_SECS=${WAIT_SECS} ALLOW_RELAUNCH=${ALLOW_RELAUNCH} VALIDATE_WAYLAND_PROTO=${VALIDATE_WAYLAND_PROTO} VALIDATE_SCREENSHOT=${VALIDATE_SCREENSHOT}"

if command -v detect_platform >/dev/null 2>&1; then
    detect_platform
fi

for required_helper in \
    display_detect_build_flavour \
    display_log_snapshot_and_require_connector; do
    if ! command -v "$required_helper" >/dev/null 2>&1; then
        log_fail "$TESTNAME FAIL - required helper is unavailable: $required_helper"
        echo "$TESTNAME FAIL" >"$RES_FILE"
        exit 0
    fi
done

# Check that required Weston client binaries are present. These runners do not
# install packages: CHECK_DEPS_RECOVER=0 enforces check-only mode so that
# absent dependencies produce SKIP rather than triggering package installation.
# This does not affect the recovery behavior of other suites.
_wdep_save_cdr="${CHECK_DEPS_RECOVER-__unset__}"
_wdep_save_cdne="${CHECK_DEPS_NO_EXIT-__unset__}"
CHECK_DEPS_RECOVER=0
CHECK_DEPS_NO_EXIT=1
export CHECK_DEPS_RECOVER CHECK_DEPS_NO_EXIT

_wdep_list="$TESTNAME"
case "$OS_ID" in
    debian|ubuntu|centos|rhel|fedora)
        _wdep_list="$_wdep_list weston"
        ;;
esac

if ! check_dependencies "$_wdep_list"; then
    log_skip "$TESTNAME SKIP - required Weston client dependencies are unavailable"
    echo "$TESTNAME SKIP" >"$RES_FILE"
    case "$_wdep_save_cdr" in
        __unset__) unset CHECK_DEPS_RECOVER ;;
        *) CHECK_DEPS_RECOVER="$_wdep_save_cdr"; export CHECK_DEPS_RECOVER ;;
    esac
    case "$_wdep_save_cdne" in
        __unset__) unset CHECK_DEPS_NO_EXIT ;;
        *) CHECK_DEPS_NO_EXIT="$_wdep_save_cdne"; export CHECK_DEPS_NO_EXIT ;;
    esac
    exit 0
fi

case "$_wdep_save_cdr" in
    __unset__) unset CHECK_DEPS_RECOVER ;;
    *) CHECK_DEPS_RECOVER="$_wdep_save_cdr"; export CHECK_DEPS_RECOVER ;;
esac
case "$_wdep_save_cdne" in
    __unset__) unset CHECK_DEPS_NO_EXIT ;;
    *) CHECK_DEPS_NO_EXIT="$_wdep_save_cdne"; export CHECK_DEPS_NO_EXIT ;;
esac

display_detect_build_flavour

case "${DISPLAY_BUILD_FLAVOUR:-base}" in
    overlay)
        DISPLAY_BUILD_FLAVOUR="overlay"
        log_info "Detected graphics flavor, overlay"
        log_info "Adreno EGL vendor JSON, ${DISPLAY_EGL_VENDOR_JSON:-<not-found>}"
        ;;

    *)
        DISPLAY_BUILD_FLAVOUR="base"
        DISPLAY_EGL_VENDOR_JSON=""
        log_info "Detected graphics flavor, base"
        ;;
esac

case "$REQUESTED_GRAPHICS_MODE" in
    base)
        if [ "$DISPLAY_BUILD_FLAVOUR" != "base" ]; then
            log_skip "$TESTNAME SKIP - base mode requested but the active graphics stack is overlay"
            log_info "Switch the platform to base and restart Weston before rerunning this client"
            echo "$TESTNAME SKIP" >"$RES_FILE"
            exit 0
        fi
        ;;

    overlay)
        if [ "$DISPLAY_BUILD_FLAVOUR" != "overlay" ]; then
            log_skip "$TESTNAME SKIP - overlay mode requested but the active graphics stack is base"
            log_info "Switch the platform to overlay and restart Weston before rerunning this client"
            echo "$TESTNAME SKIP" >"$RES_FILE"
            exit 0
        fi
        ;;

    auto)
        log_info "Graphics mode auto, reusing active stack=$DISPLAY_BUILD_FLAVOUR"
        ;;
esac

# Select the client-side EGL vendor to match the already active stack when the
# shared helper is available. weston-simple-dmabuf-egl allocates buffers via
# GBM and shares them through linux-dmabuf, so it requires a working GBM/EGL
# vendor to render, unlike the SHM-based clients in this suite.
if [ "$DESKTOP_OS" -eq 1 ] &&
   command -v display_select_egl_vendor >/dev/null 2>&1; then
    if [ "$DISPLAY_BUILD_FLAVOUR" = "overlay" ]; then
        if ! display_select_egl_vendor adreno; then
            log_fail "$TESTNAME FAIL - failed to select the detected Adreno EGL vendor"
            echo "$TESTNAME FAIL" >"$RES_FILE"
            exit 0
        fi
    else
        if ! display_select_egl_vendor mesa; then
            log_skip "$TESTNAME SKIP - detected base stack has no usable Mesa EGL vendor"
            echo "$TESTNAME SKIP" >"$RES_FILE"
            exit 0
        fi
    fi
elif [ "$DISPLAY_BUILD_FLAVOUR" = "overlay" ] &&
     [ -n "${DISPLAY_EGL_VENDOR_JSON:-}" ]; then
    __EGL_VENDOR_LIBRARY_FILENAMES="$DISPLAY_EGL_VENDOR_JSON"
    export __EGL_VENDOR_LIBRARY_FILENAMES
fi

if [ -n "${__EGL_VENDOR_LIBRARY_FILENAMES:-}" ]; then
    log_info "EGL vendor JSON, $__EGL_VENDOR_LIBRARY_FILENAMES"
else
    log_info "EGL vendor JSON, native discovery"
fi

if ! display_log_snapshot_and_require_connector "$TESTNAME" 120; then
    echo "$TESTNAME SKIP" >"$RES_FILE"
    exit 0
fi

# weston-simple-dmabuf-egl allocates its render buffers through GBM against a
# DRM render node. Without a usable GBM backend (for example a missing
# msm_gbm.so on the overlay stack), the client cannot create buffers and the
# compositor's linux-dmabuf path cannot be exercised meaningfully.
if command -v display_find_msm_gbm_backend >/dev/null 2>&1; then
    if [ "$DISPLAY_BUILD_FLAVOUR" = "overlay" ]; then
        if ! display_find_msm_gbm_backend >/dev/null 2>&1; then
            log_skip "$TESTNAME SKIP - no Qualcomm MSM GBM backend found for the overlay stack"
            echo "$TESTNAME SKIP" >"$RES_FILE"
            exit 0
        fi
    fi
else
    log_warn "display_find_msm_gbm_backend helper is unavailable, continuing without GBM backend gating"
fi

if [ "$DESKTOP_OS" -eq 1 ]; then
    if ! command -v weston_prepare_runtime >/dev/null 2>&1; then
        log_fail "$TESTNAME FAIL - weston_prepare_runtime helper is unavailable"
        echo "$TESTNAME FAIL" >"$RES_FILE"
        exit 0
    fi

    if ! weston_prepare_runtime \
        "$TESTNAME" \
        "$WAIT_SECS" \
        client \
        "$ALLOW_RELAUNCH"; then
        log_fail "$TESTNAME FAIL - no usable existing Weston runtime is available"
        echo "$TESTNAME FAIL" >"$RES_FILE"
        exit 0
    fi

    # Track whether the runtime preparation started a private Weston so
    # cleanup_client can stop it and restore the display manager.
    if [ "${DISPLAY_RUNTIME_OWNER:-}" = "qcom-testkit-transient" ] &&
       [ -n "${DISPLAY_TRANSIENT_WESTON_UNIT:-}" ]; then
        _INVOCATION_OWNS_RUNTIME=1
        _INVOCATION_TRANSIENT_UNIT="$DISPLAY_TRANSIENT_WESTON_UNIT"
        log_info "Tracking transient Weston runtime for cleanup: unit=$_INVOCATION_TRANSIENT_UNIT"
    elif [ -n "${DISPLAY_DESKTOP_WESTON_PID:-}" ]; then
        _INVOCATION_OWNS_RUNTIME=1
        _INVOCATION_WESTON_PID="$DISPLAY_DESKTOP_WESTON_PID"
        _INVOCATION_DM_STATE_FILE="${DISPLAY_DESKTOP_WESTON_RUNTIME_DIR:-/run/qcom-weston-manual}/display-manager.state"
        log_info "Tracking direct-launch Weston runtime for cleanup: pid=$_INVOCATION_WESTON_PID dm_state=$_INVOCATION_DM_STATE_FILE"
    fi
else
    if ! command -v display_prepare_image_weston_runtime >/dev/null 2>&1; then
        log_fail "$TESTNAME FAIL - display_prepare_image_weston_runtime helper is unavailable"
        echo "$TESTNAME FAIL" >"$RES_FILE"
        exit 0
    fi

    if ! display_prepare_image_weston_runtime \
        "$TESTNAME" \
        "$WAIT_SECS" \
        "$DISPLAY_BUILD_FLAVOUR"; then
        # If the image-provided runtime is not available, attempt to start
        # Weston through the shared restore helper as a last resort. This
        # covers targets where Weston is not auto-started at boot but the
        # binary and socket infrastructure are present.
        _weston_recovered=0
        if command -v weston_restore_runtime >/dev/null 2>&1; then
            log_info "Image-provided Weston runtime not found, attempting weston_restore_runtime"
            if weston_restore_runtime "$WAIT_SECS"; then
                _weston_recovered=1
            fi
        fi

        if [ "$_weston_recovered" -eq 0 ] &&
           command -v weston >/dev/null 2>&1; then
            # Direct start: launch Weston in the background with current-mode
            # and adopt its socket.
            log_info "Attempting direct Weston start for image build"
            _weston_xdg="${XDG_RUNTIME_DIR:-/run/user/0}"
            mkdir -p "$_weston_xdg" 2>/dev/null || true
            XDG_RUNTIME_DIR="$_weston_xdg" \
                weston --continue-without-input --idle-time=0 &
            _weston_bg_pid=$!

            if command -v weston_wait_ready >/dev/null 2>&1; then
                if weston_wait_ready "$WAIT_SECS"; then
                    _weston_recovered=1
                fi
            else
                # Simple wait for socket to appear
                _ws=0
                while [ "$_ws" -lt "$WAIT_SECS" ]; do
                    if command -v discover_wayland_socket_anywhere >/dev/null 2>&1; then
                        _sock="$(discover_wayland_socket_anywhere 2>/dev/null | head -n 1 || true)"
                        if [ -n "$_sock" ]; then
                            _weston_recovered=1
                            break
                        fi
                    fi
                    sleep 1
                    _ws=$((_ws + 1))
                done
            fi

            if [ "$_weston_recovered" -eq 1 ]; then
                _INVOCATION_OWNS_RUNTIME=1
                _INVOCATION_WESTON_PID="$_weston_bg_pid"
                log_info "Tracking directly-started Weston for cleanup: pid=$_weston_bg_pid"
            else
                kill -TERM "$_weston_bg_pid" 2>/dev/null || true
                wait "$_weston_bg_pid" 2>/dev/null || true
            fi
        fi

        if [ "$_weston_recovered" -eq 1 ]; then
            # Re-discover and adopt the Wayland socket
            if command -v discover_wayland_socket_anywhere >/dev/null 2>&1; then
                _sock="$(discover_wayland_socket_anywhere 2>/dev/null | head -n 1 || true)"
                if [ -n "$_sock" ] &&
                   command -v adopt_wayland_env_from_socket >/dev/null 2>&1; then
                    adopt_wayland_env_from_socket "$_sock" || true
                fi
            fi
            log_info "Weston runtime recovered after image-provided path failed"
        else
            log_fail "$TESTNAME FAIL - no usable Weston runtime; Weston is not running and could not be started"
            echo "$TESTNAME FAIL" >"$RES_FILE"
            exit 0
        fi
    fi
fi

# weston-simple-dmabuf-egl requires a real GPU/GLES renderer to allocate and
# render into GBM-backed DMA-BUFs. A CPU/software llvmpipe-style fallback
# would still run but would not validate the hardware DMA-BUF import path, so
# SKIP rather than report a misleading PASS.
#
# display_is_cpu_renderer alone is insufficient: it returns nonzero for both
# hardware and missing probe evidence, while the shared classifier labels
# unknown renderer strings as GPU. Use display_print_eglinfo_pipeline to
# probe the client's actual EGL/GL renderer on the GBM device, then require
# known renderer evidence and distinguish unknown from hardware.
_dmabuf_renderer_checked=0
if command -v display_print_eglinfo_pipeline >/dev/null 2>&1; then
    # Probe the GBM platform that this client uses for buffer allocation.
    # Fall back to the auto probe order if GBM does not initialize.
    if display_print_eglinfo_pipeline gbm ||
       display_print_eglinfo_pipeline auto; then
        _dmabuf_renderer_checked=1

        # Require that eglinfo actually returned a known renderer string.
        # EGLI_LAST_GL_RENDERER="unknown" means the probe ran but could not
        # identify the renderer — treat this as insufficient evidence rather
        # than assuming GPU.
        case "${EGLI_LAST_GL_RENDERER:-unknown}" in
            unknown|""|"(unknown)")
                log_skip "$TESTNAME SKIP - eglinfo probe did not return a known GL renderer on the GBM/DRM device; cannot confirm hardware DMA-BUF path"
                echo "$TESTNAME SKIP" >"$RES_FILE"
                exit 0
                ;;
        esac

        # Now check the classified pipeline kind.
        case "${EGLI_LAST_PIPE_KIND:-}" in
            "CPU (software)")
                log_skip "$TESTNAME SKIP - CPU/software renderer detected (${EGLI_LAST_GL_RENDERER}); the hardware DMA-BUF import path cannot be validated"
                echo "$TESTNAME SKIP" >"$RES_FILE"
                exit 0
                ;;
            "GPU (hardware)")
                log_info "EGL renderer confirmed as hardware GPU: ${EGLI_LAST_GL_RENDERER}"
                ;;
            *)
                log_skip "$TESTNAME SKIP - unable to classify the EGL renderer pipeline (${EGLI_LAST_PIPE_KIND:-empty}); cannot confirm hardware DMA-BUF path"
                echo "$TESTNAME SKIP" >"$RES_FILE"
                exit 0
                ;;
        esac
    else
        log_warn "display_print_eglinfo_pipeline did not initialize on any platform; continuing without renderer gating"
    fi
fi

if [ "$_dmabuf_renderer_checked" -eq 0 ]; then
    # Fallback: try the simpler display_is_cpu_renderer if the full pipeline
    # probe was not available or did not run.
    if command -v display_is_cpu_renderer >/dev/null 2>&1; then
        if display_is_cpu_renderer wayland; then
            log_skip "$TESTNAME SKIP - CPU or software renderer detected on the Wayland EGL path"
            echo "$TESTNAME SKIP" >"$RES_FILE"
            exit 0
        fi
        log_warn "display_is_cpu_renderer returned nonzero (not CPU), but renderer identity was not confirmed; proceeding with caution"
    else
        log_warn "No EGL renderer probe helper is available; continuing without renderer gating"
    fi
fi

BIN="$(command -v "$TESTNAME" 2>/dev/null || true)"

if [ -z "$BIN" ]; then
    log_skip "$TESTNAME SKIP - required client binary is unavailable"
    echo "$TESTNAME SKIP" >"$RES_FILE"
    exit 0
fi

log_info "Using client, $BIN"
log_info "Wayland socket, ${DISPLAY_WAYLAND_SOCKET:-<unknown>}"
log_info "XDG_RUNTIME_DIR, ${XDG_RUNTIME_DIR:-<unset>}"
log_info "WAYLAND_DISPLAY, ${WAYLAND_DISPLAY:-<unset>}"

shot_begin_rc=2

if [ "$VALIDATE_SCREENSHOT" -ne 0 ]; then
    if command -v display_screenshot_delta_begin >/dev/null 2>&1; then
        display_screenshot_delta_begin "$TESTNAME" "$SCRIPT_DIR"
        shot_begin_rc=$?

        case "$shot_begin_rc" in
            0)
                log_info "Screenshot before client launch was captured"
                ;;
            2)
                log_warn "Screenshot tool is unavailable, skipping screenshot-delta validation"
                ;;
            *)
                log_warn "Could not capture the initial screenshot, skipping screenshot-delta validation"
                ;;
        esac
    else
        log_warn "Screenshot-delta helper is unavailable"
    fi
fi

if [ "$VALIDATE_WAYLAND_PROTO" -ne 0 ]; then
    WAYLAND_DEBUG=1
    export WAYLAND_DEBUG
fi

duration_secs="$(
    printf '%s\n' "$DURATION" |
        sed -n 's/^\([0-9][0-9]*\)s$/\1/p'
)"
case "$duration_secs" in
    ''|0)
        log_fail "$TESTNAME FAIL - DURATION must be a positive integer followed by s: $DURATION"
        echo "$TESTNAME FAIL" >"$RES_FILE"
        exit 0
        ;;
esac

log_info "Launching $TESTNAME for $DURATION"

start_ts="$(date +%s)"
rc=0
# Track whether the launcher initiated the client stop. rc=143 alone cannot
# establish that the test controlled the stop: the child can receive SIGTERM
# from an external source and exit with the same status. Only the launcher
# branch below sets this flag.
launcher_stopped=0

# Start the client in the background so we can capture the "after" screenshot
# while it is still rendering, then wait the full configured duration.
if command -v stdbuf >/dev/null 2>&1; then
    stdbuf -oL -eL "$BIN" >>"$RUN_LOG" 2>&1 &
else
    "$BIN" >>"$RUN_LOG" 2>&1 &
fi
APP_PID=$!

# Phase 1: wait for rendering evidence before the mid-run screenshot.
# Use half the configured duration, bounded to [3, duration-1] seconds.
render_wait=$((duration_secs / 2))
[ "$render_wait" -lt 3 ] && render_wait=3
[ "$render_wait" -ge "$duration_secs" ] && render_wait=$((duration_secs - 1))

phase1_elapsed=0
while [ "$phase1_elapsed" -lt "$render_wait" ]; do
    if ! kill -0 "$APP_PID" 2>/dev/null; then
        break
    fi
    sleep 1
    phase1_elapsed=$((phase1_elapsed + 1))
done

# Capture the "after" screenshot while the client is still alive.
# This avoids a false negative caused by the client window disappearing before
# the second capture on an otherwise static desktop.
shot_end_rc=2
if [ "$VALIDATE_SCREENSHOT" -ne 0 ] && [ "$shot_begin_rc" -eq 0 ]; then
    if kill -0 "$APP_PID" 2>/dev/null; then
        if command -v display_screenshot_delta_end >/dev/null 2>&1; then
            display_screenshot_delta_end "$TESTNAME"
            shot_end_rc=$?
        else
            log_warn "display_screenshot_delta_end helper is unavailable"
        fi
    else
        log_warn "Client exited before the mid-run screenshot could be captured"
    fi
fi

# Phase 2: wait the remaining portion of the configured duration.
remaining=$((duration_secs - phase1_elapsed))
phase2_elapsed=0
while [ "$phase2_elapsed" -lt "$remaining" ]; do
    if ! kill -0 "$APP_PID" 2>/dev/null; then
        break
    fi
    sleep 1
    phase2_elapsed=$((phase2_elapsed + 1))
done

# Stop the client. Set launcher_stopped=1 only when our launcher sends
# SIGTERM and bounded_timeout_cancel confirms the child has stopped.
# If the child survives SIGKILL, launcher_stopped is cleared, the testcase
# is marked failed, and APP_PID is retained so the EXIT trap can reattempt.
if kill -0 "$APP_PID" 2>/dev/null; then
    launcher_stopped=1
    kill -TERM "$APP_PID" 2>/dev/null || true
    if command -v bounded_timeout_cancel >/dev/null 2>&1; then
        BOUNDED_TIMEOUT_PID="$APP_PID" bounded_timeout_cancel
        _stop_rc=$?
    else
        _stop_rc=0
        sg=0
        while [ "$sg" -lt 3 ] && kill -0 "$APP_PID" 2>/dev/null; do
            sleep 1; sg=$((sg + 1))
        done
        if kill -0 "$APP_PID" 2>/dev/null; then
            kill -KILL "$APP_PID" 2>/dev/null || true
            sg=0
            while [ "$sg" -lt 3 ] && kill -0 "$APP_PID" 2>/dev/null; do
                sleep 1; sg=$((sg + 1))
            done
            kill -0 "$APP_PID" 2>/dev/null && _stop_rc=1
        fi
    fi
    if [ "$_stop_rc" -ne 0 ]; then
        # Child survived SIGKILL: ownership is retained until the EXIT trap
        # reattempts. Mark the testcase failed and clear the launcher flag.
        log_fail "$TESTNAME client did not terminate after SIGKILL; PID $APP_PID may be in D state"
        launcher_stopped=0
        rc=1
    else
        rc=143
        if ! kill -0 "$APP_PID" 2>/dev/null; then
            wait "$APP_PID" 2>/dev/null || true
        fi
        APP_PID=""
    fi
else
    wait "$APP_PID" 2>/dev/null
    rc=$?
    APP_PID=""
fi

unset WAYLAND_DEBUG

end_ts="$(date +%s)"
elapsed=$((end_ts - start_ts))

log_info "Client finished, rc=$rc elapsed=${elapsed}s"

# Copy decisive client output to the separate stdout log, escaping LAVA
# delimiters so they are not misinterpreted by the CI harness.
if [ -s "$RUN_LOG" ]; then
    sed 's/<LAVA_/\&lt;LAVA_/g' "$RUN_LOG" | tail -n 400 >"$STDOUT_LOG" 2>/dev/null || true
fi

final="PASS"

# Base the completion verdict on launcher_stopped, not on the child's exit
# status. rc=143 alone cannot prove the launcher stopped the client: the child
# may receive an external SIGTERM and exit with that status even when the test
# did not initiate the stop.
if [ "$launcher_stopped" -eq 1 ]; then
    # Launcher-initiated stop after the configured duration: the only
    # unambiguous proof that the client ran the full requested window.
    log_info "Client ran the configured duration and was stopped by the launcher, elapsed=${elapsed}s"
elif [ "$rc" -eq 0 ]; then
    # Client exits only on a Wayland disconnect or similar event; it does not
    # loop for a bounded count of frames, so a clean exit before the duration
    # elapses indicates an early termination.
    if [ "$elapsed" -lt $((duration_secs - 2)) ]; then
        log_fail "$TESTNAME exited with rc=0 after ${elapsed}s (expected ~${duration_secs}s); likely a Wayland disconnect"
        final="FAIL"
    fi
elif [ "$rc" -eq 143 ]; then
    # rc=143 without launcher_stopped: SIGTERM came from an external source,
    # not from this test framework.
    log_fail "$TESTNAME received SIGTERM (rc=143) not initiated by the test launcher"
    final="FAIL"
elif [ "$rc" -eq 137 ]; then
    # SIGKILL not sent by this test framework.
    log_fail "$TESTNAME received SIGKILL (rc=137); not initiated by the test"
    final="FAIL"
else
    log_fail "$TESTNAME exited unexpectedly, rc=$rc elapsed=${elapsed}s"
    final="FAIL"
fi

if [ "$elapsed" -le 1 ]; then
    log_fail "$TESTNAME exited too quickly, elapsed=${elapsed}s"
    final="FAIL"
fi

if [ "$VALIDATE_WAYLAND_PROTO" -ne 0 ]; then
    if command -v display_wayland_proto_validate >/dev/null 2>&1; then
        if display_wayland_proto_validate "$RUN_LOG"; then
            log_pass "Wayland protocol validation passed (surface creation and commit)"
        else
            log_fail "Wayland protocol validation failed (no surface creation or commit)"
            final="FAIL"
        fi
    else
        log_warn "display_wayland_proto_validate helper is unavailable"
    fi

    # Gate on the DMA-BUF buffer-sharing path that distinguishes this client
    # from weston-simple-egl. The native client commits an empty surface before
    # allocating or importing its buffers, so a stall after that initial commit
    # would satisfy the generic create_surface+commit check above. Require
    # explicit evidence of successful DMA-BUF creation, buffer attachment, and
    # frame progress from the captured WAYLAND_DEBUG protocol log.
    dmabuf_created=0
    dmabuf_attached=0
    dmabuf_frame_progress=0

    # 1. DMA-BUF buffer creation: the client must have called create_params
    #    and then create/create_immed on the linux-dmabuf protocol.
    if grep -Eq 'zwp_linux_buffer_params_v1[@#][0-9]+\.(create|create_immed)\(' "$RUN_LOG" 2>/dev/null; then
        dmabuf_created=1
        log_pass "DMA-BUF buffer creation detected (zwp_linux_buffer_params_v1.create)"
    elif grep -Eq 'zwp_linux_dmabuf_v1[@#][0-9]+\.create_params\(' "$RUN_LOG" 2>/dev/null; then
        # create_params was called but create/create_immed was not seen;
        # the buffer allocation may have stalled.
        log_warn "DMA-BUF create_params was called but no subsequent create/create_immed was found"
    fi

    # 2. Buffer attachment: after DMA-BUF creation, the client must attach
    #    the resulting wl_buffer to its surface. Look for wl_surface.attach
    #    with a non-null buffer reference (wl_buffer@N or wl_buffer#N).
    if [ "$dmabuf_created" -eq 1 ]; then
        if grep -Eq 'wl_surface[@#][0-9]+\.attach\(.*wl_buffer[@#][0-9]+' "$RUN_LOG" 2>/dev/null; then
            dmabuf_attached=1
            log_pass "DMA-BUF buffer attachment detected (wl_surface.attach with wl_buffer)"
        fi
    fi

    # 3. Frame progress: at least one wl_surface.frame callback must have
    #    received a .done event, proving the compositor processed the
    #    DMA-BUF-backed surface and advanced rendering. Use the shared
    #    damage validator when available; fall back to direct grep.
    if [ "$dmabuf_attached" -eq 1 ]; then
        if command -v display_wayland_damage_validate >/dev/null 2>&1; then
            if display_wayland_damage_validate "$RUN_LOG"; then
                dmabuf_frame_progress=1
                log_pass "DMA-BUF frame progress detected (wl_surface.frame callback completed)"
            fi
        else
            # Fallback: check for wl_callback.done after wl_surface.frame
            if grep -Eq 'wl_callback[@#][0-9]+\.done\(' "$RUN_LOG" 2>/dev/null &&
               grep -Eq 'wl_surface[@#][0-9]+\.frame\(' "$RUN_LOG" 2>/dev/null; then
                dmabuf_frame_progress=1
                log_pass "DMA-BUF frame progress detected (frame callback and done event)"
            fi
        fi
    fi

    # Gate the final result on the full DMA-BUF pipeline.
    if [ "$dmabuf_created" -eq 0 ]; then
        log_fail "DMA-BUF buffer creation was not detected in WAYLAND_DEBUG output; the linux-dmabuf path was not exercised"
        final="FAIL"
    elif [ "$dmabuf_attached" -eq 0 ]; then
        log_fail "DMA-BUF buffer was created but never attached to a surface; the client may have stalled after buffer allocation"
        final="FAIL"
    elif [ "$dmabuf_frame_progress" -eq 0 ]; then
        log_fail "DMA-BUF buffer was attached but no frame progress was detected; the compositor may not have processed the buffer"
        final="FAIL"
    fi
fi

# Screenshot result evaluation. The capture was taken mid-run above while the
# client window was still visible. Only evaluate when both captures completed.
if [ "$VALIDATE_SCREENSHOT" -ne 0 ] && [ "$shot_begin_rc" -eq 0 ]; then
    case "$shot_end_rc" in
        0)
            log_pass "Screenshot delta validation passed"
            ;;
        1)
            log_fail "Screenshot delta validation found no visible change"
            final="FAIL"
            ;;
        *)
            log_warn "Screenshot delta validation could not be completed"
            ;;
    esac
fi

# Display saved diagnostics before recording the final result, using the
# shared labeled log helper which keeps the raw client log separate from
# init_env stdout capture and escapes LAVA delimiters.
if [ "$final" != "PASS" ]; then
    if command -v log_file_with_label >/dev/null 2>&1; then
        log_file_with_label "CLIENT-OUTPUT" "$STDOUT_LOG" 200
    fi
fi

# Use the shared result finalizer from functestlib.sh so that a failed
# result-file write is detected rather than silently printing PASS.
if command -v test_result_finalize >/dev/null 2>&1; then
    test_result_finalize "$final" "$TESTNAME $final"
else
    echo "$TESTNAME $final" >"$RES_FILE"
    case "$final" in
        PASS) log_pass "$TESTNAME : PASS" ;;
        SKIP) log_skip "$TESTNAME : SKIP" ;;
        *)    log_fail "$TESTNAME : FAIL" ;;
    esac
fi

exit 0
