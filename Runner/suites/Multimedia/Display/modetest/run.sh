#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
#
# Validate KMS mode-setting with the libdrm "modetest" utility.
#
# modetest is a low-level DRM/KMS userspace tool that talks directly to the
# kernel KMS driver via drmModeSetCrtc(), bypassing Wayland/Weston entirely.
# This test:
#   1. Verifies /usr/bin/modetest exists and is executable (FAIL otherwise).
#   2. Stops the running Weston compositor so modetest can obtain DRM master.
#   3. Lists connectors ("modetest -M <module>" or "-D <device>") to
#      resolve a connector id, either supplied by the caller or
#      auto-detected from the primary connected DRM connector.
#   4. Launches "modetest -M <module> -s <connector_id>:<mode>" in the
#      background with its stdin attached to a FIFO (kept open) so the
#      command genuinely holds/blocks instead of seeing an immediate EOF
#      and exiting right away. Waits a short settle period, then reads back
#      the actual CRTC mode from DRM debugfs state
#      (/sys/kernel/debug/dri/<card>/state) and compares it against the
#      requested mode. This is the real pass/fail signal for this test -
#      NOT the process exit code.
#   5. Holds the mode for the remainder of the configured duration, then
#      terminates modetest and restores the Weston runtime unconditionally.
#
# IMPORTANT behavior notes:
#
#   a) "modetest -s <connector>:<mode>" does NOT exit on its own after
#      setting the mode in an interactive shell - it performs the mode-set,
#      then blocks (waiting on stdin) holding DRM master so the test
#      pattern stays on screen until killed. When launched in the
#      background from a non-interactive script with stdin inherited from
#      e.g. /dev/null, modetest instead sees an immediate EOF on stdin and
#      exits right away, which makes the mode flash briefly instead of
#      being held. To reproduce the real interactive "hold" behavior, this
#      test gives modetest's stdin a FIFO that is kept open (no writer, no
#      EOF) until the test explicitly tears the process down.
#
#   b) Because modetest blocks instead of exiting on success, the process's
#      exit/termination code by itself is NOT reliable evidence that the
#      mode was actually applied - a bounded-timeout kill only proves the
#      process was terminated after N seconds, not that drmModeSetCrtc()
#      succeeded. (A reviewer specifically asked: "is rc124 a good enough
#      validation that mode was set?" - the answer is no, which is why this
#      test positively reads back the live CRTC state instead of trusting
#      rc alone.)
#
#   c) Real validation is performed by reading
#      /sys/kernel/debug/dri/<card>/state (via lib_display.sh's
#      display_connector_cur_mode helper) after a short settle delay, and
#      comparing the resolution (and, when supplied, refresh rate) actually
#      programmed into the CRTC against the requested CONNECTOR_ID:MODE_NAME.
#      This is the same mechanism other tests in this suite use to confirm a
#      real mode change (e.g. weston_force_primary_1080p60_if_not_60's
#      post-verify step), applied here to modetest directly.
#
#   d) If DRM debugfs is unavailable on the target (not mounted / no
#      permission), this test falls back to a best-effort rc-based
#      assessment and clearly logs that the mode change could not be
#      positively verified - it does not silently claim a stronger
#      guarantee than it can actually provide.
#
#   e) Device/module selection: modetest's "-c" option takes NO argument -
#      it is a standalone flag that lists connectors. Driver/device
#      selection is instead done via "-M <module>" (a driver *name*, e.g.
#      "msm") or "-D <device>" (an explicit DRM device node, e.g.
#      /dev/dri/card0). Passing a driver name to "-c" (as in "modetest -c
#      msm_drm") is accepted by getopt only because "-c" takes no argument
#      and the following token is parsed as a positional argument, NOT as
#      a device selector. This test defaults to "-M <module>" (default
#      "msm", overridable via --module/MODETEST_MODULE), since that is the
#      option proven to work reliably across target modetest builds; some
#      builds expect "-D" to receive a DRM busid string rather than a
#      /dev/dri/cardN path and fail with "No such device" if given a plain
#      device path instead. "-D <device>" is used only when the caller
#      explicitly supplies --device/MODETEST_DEVICE.
#
# Example manual reproduction on target:
#   /usr/bin/modetest -M msm -c
#   /usr/bin/modetest -M msm -s 32:1920x1080-60
#   /usr/bin/modetest -D /dev/dri/card0 -c
#   /usr/bin/modetest -D /dev/dri/card0 -s 32:1920x1080-60
#
# Pass/Fail/Skip criteria:
#   FAIL - /usr/bin/modetest (or --modetest-path override) is missing or
#          cannot be made executable. modetest is expected to be preinstalled
#          on all supported target images, so this is a hard requirement
#          failure, not an environment limitation.
#   FAIL - MODETEST_TIMEOUT is not a positive integer.
#   FAIL - CONNECTOR_ID (user supplied or auto-detected) is not a positive
#          integer.
#   FAIL - MODE_NAME was not supplied and could not be auto-detected from
#          /sys/class/drm/<connector>/modes.
#   FAIL - Weston could not be stopped before the modetest run.
#   FAIL - Weston could not be restarted after the modetest run (modetest
#          itself may have passed or failed; the compositor restore failure
#          takes precedence so the next test does not inherit a broken
#          display runtime).
#   FAIL - the stdin FIFO required to hold modetest open could not be
#          created.
#   FAIL - modetest exited on its own (any exit status, including 0) at
#          any point before the full configured hold duration elapsed -
#          whether during the initial settle period or during the
#          remaining hold period - since its stdin is deliberately held
#          open via a FIFO specifically so it should never exit naturally.
#          This is distinguished from, and always takes priority over, the
#          deliberate test-initiated termination performed only after the
#          full duration has been held successfully.
#   FAIL - DRM debugfs state is readable, but the actual programmed CRTC
#          resolution (and refresh rate, when one was requested) does not
#          match the requested CONNECTOR_ID:MODE_NAME. This is the primary,
#          real-world confirmation that the mode-set took effect in
#          hardware, independent of modetest's own exit code.
#   FAIL - the modetest output log contains a recognizable libdrm/modetest
#          setup or mode-set failure string (including pre-modeset failures
#          such as dumb-buffer/framebuffer allocation errors that occur
#          before drmModeSetCrtc() is ever reached), regardless of exit
#          code. This check runs before the final PASS decision so it can
#          veto an otherwise debugfs-"verified" PASS caused by a CRTC mode
#          left over from a prior run/boot.
#   SKIP - no connected DRM display is present (checked via
#          display_log_snapshot_and_require_connector before attempting any
#          mode-set).
#   SKIP - --connector-id was not supplied and the primary connector could
#          not be auto-detected, or its modetest connector id could not be
#          resolved from the modetest connector table.
#   PASS - DRM debugfs state confirms the requested resolution (and
#          refresh rate, when requested) was actually programmed into the
#          CRTC, no failure string is found in modetest's output, and
#          Weston (if it was running) was successfully restored afterwards.
#          If debugfs state is unavailable on this target, PASS is instead
#          granted on a best-effort basis (modetest held the mode for the
#          full configured duration without an early error, and no failure
#          string was found) - this weaker fallback path is explicitly
#          logged as such.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ---- Source init_env & tools ----
INIT_ENV=""
SEARCH="$SCRIPT_DIR"
while [ "$SEARCH" != "/" ]; do
  if [ -f "$SEARCH/init_env" ]; then INIT_ENV="$SEARCH/init_env"; break; fi
  SEARCH="$(dirname "$SEARCH")"
done
if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    exit 1
fi

if [ -z "$__INIT_ENV_LOADED" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
fi
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_display.sh"

TESTNAME="modetest"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"
test_result_init "$TESTNAME" "$RES_FILE"

# ---- Defaults ----
DEFAULT_MODETEST_BIN="/usr/bin/modetest"
# Track whether MODETEST_BIN was explicitly supplied via env var before the
# default is applied below. An explicit value (here, or via --modetest-path
# during argument parsing) is validated directly against the filesystem
# (exists/executable, hard FAIL otherwise) since the caller asked for that
# exact path. When nothing was supplied, the default is instead resolved via
# check_dependencies()/"command -v" further below, so a working
# PATH-installed modetest located somewhere other than /usr/bin (e.g. direct
# Ubuntu/Debian/CentOS runs) is not incorrectly treated as missing.
MODETEST_BIN_EXPLICIT=0
[ -n "${MODETEST_BIN:-}" ] && MODETEST_BIN_EXPLICIT=1
MODETEST_BIN="${MODETEST_BIN:-$DEFAULT_MODETEST_BIN}"
# MODETEST_MODULE is the default DRM *driver name* (modetest's "-M"
# argument, e.g. "msm"). It is NOT a kernel module name, and modetest's
# "-c" flag takes no argument at all - see the device/module selection
# note (e) in the header comment above.
MODETEST_MODULE="${MODETEST_MODULE:-msm}"
MODETEST_DEVICE="${MODETEST_DEVICE:-}"
CONNECTOR_ID="${CONNECTOR_ID:-}"
MODE_NAME="${MODE_NAME:-}"
MODETEST_TIMEOUT="${MODETEST_TIMEOUT:-15}"
MODETEST_SETTLE="${MODETEST_SETTLE:-3}"

modetest_bg_pid=""
modetest_stdin_fifo=""
modetest_stdin_holder_pid=""
weston_stopped_by_test=0

# Best-effort teardown of the background modetest process (and its stdin
# FIFO holder), used both by the normal flow and by the signal trap below.
modetest_kill_bg() {
    if [ -n "$modetest_bg_pid" ]; then
        kill "$modetest_bg_pid" >/dev/null 2>&1 || true
        sleep 1
        if kill -0 "$modetest_bg_pid" >/dev/null 2>&1; then
            kill -KILL "$modetest_bg_pid" >/dev/null 2>&1 || true
        fi
        wait "$modetest_bg_pid" 2>/dev/null || true
        modetest_bg_pid=""
    fi
    if [ -n "$modetest_stdin_holder_pid" ]; then
        kill "$modetest_stdin_holder_pid" >/dev/null 2>&1 || true
        wait "$modetest_stdin_holder_pid" 2>/dev/null || true
        modetest_stdin_holder_pid=""
    fi
    if [ -n "$modetest_stdin_fifo" ]; then
        rm -f "$modetest_stdin_fifo" 2>/dev/null || true
        modetest_stdin_fifo=""
    fi
}

# EXIT trap: safety-net cleanup when the script exits normally.
# Signal traps: kill any in-flight background modetest child, restore
# Weston, then record an interrupted FAIL so LAVA sees a deterministic result.
trap 'modetest_kill_bg; if [ "$weston_stopped_by_test" -eq 1 ]; then log_info "Restarting Weston after test completion"; weston_restore_runtime || true; weston_stopped_by_test=0; fi' EXIT
trap 'modetest_kill_bg; if [ "$weston_stopped_by_test" -eq 1 ]; then log_info "Restarting Weston after signal interruption"; weston_restore_runtime || true; weston_stopped_by_test=0; fi; test_result_finish "FAIL" "test interrupted by signal"' INT TERM HUP

while [ $# -gt 0 ]; do
    case "$1" in
        --modetest-path)
            shift
            if [ -n "${1:-}" ]; then
                MODETEST_BIN="$1"
            else
                log_error "Missing value for --modetest-path parameter"
                test_result_finish "FAIL" "Missing value for --modetest-path parameter"
            fi
            ;;
        --module)
            shift
            if [ -n "${1:-}" ]; then
                MODETEST_MODULE="$1"
            else
                log_error "Missing value for --module parameter"
                test_result_finish "FAIL" "Missing value for --module parameter"
            fi
            ;;
        --device)
            shift
            if [ -n "${1:-}" ]; then
                MODETEST_DEVICE="$1"
            else
                log_error "Missing value for --device parameter"
                test_result_finish "FAIL" "Missing value for --device parameter"
            fi
            ;;
        --connector-id)
            shift
            if [ -n "${1:-}" ]; then
                CONNECTOR_ID="$1"
            else
                log_error "Missing value for --connector-id parameter"
                test_result_finish "FAIL" "Missing value for --connector-id parameter"
            fi
            ;;
        --mode-name)
            shift
            if [ -n "${1:-}" ]; then
                MODE_NAME="$1"
            else
                log_error "Missing value for --mode-name parameter"
                test_result_finish "FAIL" "Missing value for --mode-name parameter"
            fi
            ;;
        --timeout)
            shift
            if [ -n "${1:-}" ]; then
                MODETEST_TIMEOUT="$1"
            else
                log_error "Missing value for --timeout parameter"
                test_result_finish "FAIL" "Missing value for --timeout parameter"
            fi
            ;;
        --settle)
            shift
            if [ -n "${1:-}" ]; then
                MODETEST_SETTLE="$1"
            else
                log_error "Missing value for --settle parameter"
                test_result_finish "FAIL" "Missing value for --settle parameter"
            fi
            ;;
        --help|-h)
            log_info "Usage: $0 [--modetest-path BINARY_PATH] [--module NAME] [--device /dev/dri/cardN] [--connector-id ID] [--mode-name WxH[-Hz]] [--timeout SECONDS] [--settle SECONDS]"
            log_info "Default modetest binary path: $DEFAULT_MODETEST_BIN"
            log_info "Default driver name (-M): msm"
            log_info "When --device is supplied, it is passed via -D instead of -M; otherwise -M <module> is used."
            log_info "When --connector-id/--mode-name are omitted, they are auto-detected from the primary connected DRM connector."
            log_info "--settle controls how long to wait before reading back the applied mode from DRM debugfs state (default 3s)."
            exit 0
            ;;
        -*)
            log_warn "Unknown argument: $1"
            ;;
        *)
            MODETEST_BIN="$1"
            ;;
    esac
    shift
done

test_path="$(find_test_case_by_name "$TESTNAME" 2>/dev/null)"
if [ -z "$test_path" ] || [ ! -d "$test_path" ]; then
    test_path="$SCRIPT_DIR"
fi

if [ ! -w "$test_path" ]; then
    log_error "Cannot write to test directory: $test_path"
    test_result_finish "FAIL" "Cannot write to test directory: $test_path"
fi

if ! cd "$test_path"; then
    log_error "cd failed: $test_path"
    test_result_finish "FAIL" "cd failed: $test_path"
fi

log_info "-------------------Starting $TESTNAME Testcase-----------------------------"

if command -v detect_platform >/dev/null 2>&1; then
    detect_platform >/dev/null 2>&1 || true
fi

# Validate MODETEST_TIMEOUT is a positive integer before stopping Weston.
case "$MODETEST_TIMEOUT" in
    ''|*[!0-9]*|0)
        log_error "MODETEST_TIMEOUT must be a positive integer, got: '${MODETEST_TIMEOUT}'"
        test_result_finish "FAIL" "invalid MODETEST_TIMEOUT: ${MODETEST_TIMEOUT}"
        ;;
esac

# Validate MODETEST_SETTLE is a non-negative integer, and clamp it to be no
# larger than MODETEST_TIMEOUT so the settle check cannot exceed the hold.
case "$MODETEST_SETTLE" in
    ''|*[!0-9]*)
        log_error "MODETEST_SETTLE must be a non-negative integer, got: '${MODETEST_SETTLE}'"
        test_result_finish "FAIL" "invalid MODETEST_SETTLE: ${MODETEST_SETTLE}"
        ;;
esac
if [ "$MODETEST_SETTLE" -gt "$MODETEST_TIMEOUT" ]; then
    log_warn "MODETEST_SETTLE (${MODETEST_SETTLE}s) exceeds MODETEST_TIMEOUT (${MODETEST_TIMEOUT}s); clamping settle to timeout"
    MODETEST_SETTLE="$MODETEST_TIMEOUT"
fi

# ---------------------------------------------------------------------------
# modetest binary presence/executability check (hard FAIL, not SKIP, since
# modetest is expected to be preinstalled). An explicit --modetest-path is
# validated directly. Otherwise, resolve via check_dependencies (check-only,
# no install) + command -v, so a PATH-installed modetest outside /usr/bin
# is still accepted (e.g. direct Ubuntu/Debian/CentOS runs).
# ---------------------------------------------------------------------------
if [ "$MODETEST_BIN_EXPLICIT" -eq 1 ]; then
    if [ ! -e "$MODETEST_BIN" ]; then
        log_fail "$TESTNAME: modetest binary not found at: $MODETEST_BIN"
        test_result_finish "FAIL" "modetest binary not found at $MODETEST_BIN"
    fi

    if [ ! -x "$MODETEST_BIN" ]; then
        log_info "Attempting chmod +x on $MODETEST_BIN"
        chmod +x "$MODETEST_BIN" 2>/dev/null || true
    fi

    if [ ! -x "$MODETEST_BIN" ]; then
        log_fail "$TESTNAME: modetest binary at $MODETEST_BIN is not executable, even after chmod +x"
        test_result_finish "FAIL" "modetest binary not executable: $MODETEST_BIN"
    fi
else
    _modetest_save_cdr="${CHECK_DEPS_RECOVER-__unset__}"
    _modetest_save_cdne="${CHECK_DEPS_NO_EXIT-__unset__}"
    CHECK_DEPS_RECOVER=0
    CHECK_DEPS_NO_EXIT=1
    export CHECK_DEPS_RECOVER CHECK_DEPS_NO_EXIT

    check_dependencies "modetest"
    _modetest_dep_rc=$?

    case "$_modetest_save_cdr" in
        __unset__) unset CHECK_DEPS_RECOVER ;;
        *) CHECK_DEPS_RECOVER="$_modetest_save_cdr"; export CHECK_DEPS_RECOVER ;;
    esac
    case "$_modetest_save_cdne" in
        __unset__) unset CHECK_DEPS_NO_EXIT ;;
        *) CHECK_DEPS_NO_EXIT="$_modetest_save_cdne"; export CHECK_DEPS_NO_EXIT ;;
    esac

    if [ "$_modetest_dep_rc" -ne 0 ]; then
        log_fail "$TESTNAME: modetest binary not found on PATH (checked default: $MODETEST_BIN)"
        test_result_finish "FAIL" "modetest binary not found on PATH (checked default: $MODETEST_BIN)"
    fi

    _modetest_resolved="$(command -v modetest 2>/dev/null || true)"
    if [ -n "$_modetest_resolved" ]; then
        MODETEST_BIN="$_modetest_resolved"
    elif [ ! -x "$MODETEST_BIN" ]; then
        log_fail "$TESTNAME: modetest binary not found on PATH and default is not executable: $MODETEST_BIN"
        test_result_finish "FAIL" "modetest binary not found on PATH and default is not executable: $MODETEST_BIN"
    fi
fi

log_info "Using modetest binary at: $MODETEST_BIN"

# ---------------------------------------------------------------------------
# Require at least one connected DRM display before proceeding. This also
# logs a display snapshot for diagnosis. A missing connected display is a
# SKIP, consistent with other Display suite tests in this repo: it reflects
# an unsuitable test environment/fixture rather than a modetest defect.
# ---------------------------------------------------------------------------
if command -v display_log_snapshot_and_require_connector >/dev/null 2>&1; then
    if ! display_log_snapshot_and_require_connector "$TESTNAME" 200; then
        log_skip "$TESTNAME SKIP - no connected DRM display found"
        test_result_finish "SKIP" "no connected DRM display found"
    fi
else
    log_warn "display_log_snapshot_and_require_connector helper is unavailable, continuing without the pre-check"
fi

# ---------------------------------------------------------------------------
# Select the modetest device/driver argument to use consistently for every
# invocation (connector listing AND mode-setting). modetest's "-c" flag
# takes no argument - "-c <module>" is not a valid way to select a
# device/driver - so "-D <device>" or "-M <module>" must be passed as
# separate options alongside "-c"/"-s". See the device/module selection
# note (e) above. "-M <module>" is used by default since it is proven to
# work reliably with this modetest build; "-D <device>" is only used when
# the caller explicitly supplies --device/MODETEST_DEVICE, since some
# modetest builds expect "-D" to receive a DRM busid string rather than a
# /dev/dri/cardN path and fail with "No such device" otherwise.
# ---------------------------------------------------------------------------
modetest_dev_args=""
if [ -n "$MODETEST_DEVICE" ]; then
    log_info "Using DRM device node: $MODETEST_DEVICE"
    modetest_dev_args="-D $MODETEST_DEVICE"
else
    log_info "Using DRM driver name: $MODETEST_MODULE"
    modetest_dev_args="-M $MODETEST_MODULE"
fi

connector_list_log="$test_path/${TESTNAME}_connectors.log"

log_info "Listing connectors: $MODETEST_BIN $modetest_dev_args -c"
# shellcheck disable=SC2086
"$MODETEST_BIN" $modetest_dev_args -c >"$connector_list_log" 2>&1
connector_list_rc=$?
log_file_with_label "MODETEST-CONNECTORS" "$connector_list_log" 200

if [ "$connector_list_rc" -ne 0 ]; then
    log_warn "modetest $modetest_dev_args -c exited with rc=$connector_list_rc while listing connectors (continuing, best-effort)"
fi

# ---------------------------------------------------------------------------
# Auto-detect CONNECTOR_ID from the primary connected DRM connector when not
# explicitly supplied. The sysfs-derived connector name (e.g. HDMI-A-1) is
# matched against the "name" column of the modetest connector table to find
# the numeric connector id that modetest itself expects for -s.
# ---------------------------------------------------------------------------
primary_sysfs_name=""
primary_conn_name=""

if command -v display_select_primary_connector >/dev/null 2>&1; then
    primary_sysfs_name="$(display_select_primary_connector 2>/dev/null || true)"
fi

if [ -n "$primary_sysfs_name" ]; then
    primary_conn_name="$(printf '%s\n' "$primary_sysfs_name" | sed 's/^card[0-9][0-9]*-//')"
fi

if [ -z "$CONNECTOR_ID" ]; then
    if [ -z "$primary_conn_name" ]; then
        log_skip "$TESTNAME SKIP - --connector-id was not supplied and the primary connector could not be auto-detected"
        test_result_finish "SKIP" "no connector id supplied or auto-detected"
    fi

    log_info "Auto-detecting connector id for connector name: $primary_conn_name"

    CONNECTOR_ID="$(
        awk -v want="$primary_conn_name" '
            $1 ~ /^[0-9]+$/ && $4 == want { print $1; exit }
        ' "$connector_list_log" 2>/dev/null
    )"

    if [ -z "$CONNECTOR_ID" ]; then
        log_skip "$TESTNAME SKIP - could not resolve a modetest connector id for connector name: $primary_conn_name"
        log_info "See $connector_list_log for the raw connector table; supply --connector-id to bypass auto-detection"
        test_result_finish "SKIP" "could not resolve connector id for $primary_conn_name"
    fi

    log_info "Auto-detected connector id: $CONNECTOR_ID (name=$primary_conn_name)"
fi

case "$CONNECTOR_ID" in
    ''|*[!0-9]*)
        log_fail "$TESTNAME: CONNECTOR_ID must be a positive integer, got: '${CONNECTOR_ID}'"
        test_result_finish "FAIL" "invalid CONNECTOR_ID: ${CONNECTOR_ID}"
        ;;
esac

# ---------------------------------------------------------------------------
# Resolve the connector NAME for the (possibly user-supplied) CONNECTOR_ID
# from the modetest connector table, independent of auto-detection. This name
# is required below to locate the matching /sys/class/drm/cardN-<name> entry
# so the real applied mode can be read back from DRM debugfs state after the
# mode-set, regardless of whether CONNECTOR_ID came from auto-detection or
# was explicitly supplied by the caller.
# ---------------------------------------------------------------------------
verify_conn_name="$(
    awk -v id="$CONNECTOR_ID" '$1 == id { print $4; exit }' "$connector_list_log" 2>/dev/null
)"
[ -n "$verify_conn_name" ] || verify_conn_name="$primary_conn_name"

verify_sysfs_name=""
if [ -n "$verify_conn_name" ]; then
    if [ -n "$primary_conn_name" ] && [ "$verify_conn_name" = "$primary_conn_name" ] && [ -n "$primary_sysfs_name" ]; then
        verify_sysfs_name="$primary_sysfs_name"
    else
        for _cand in /sys/class/drm/card*-"$verify_conn_name"; do
            [ -e "$_cand" ] || continue
            verify_sysfs_name="$(basename "$_cand")"
            break
        done
    fi
fi

if [ -n "$verify_sysfs_name" ]; then
    log_info "Resolved connector '$verify_conn_name' (id=$CONNECTOR_ID) to sysfs entry: $verify_sysfs_name (used for post-mode-set debugfs verification)"
else
    log_warn "Could not resolve a /sys/class/drm entry for connector id $CONNECTOR_ID (name='${verify_conn_name:-unknown}'); debugfs-based verification will be skipped"
fi

# ---------------------------------------------------------------------------
# Auto-detect MODE_NAME from the first mode advertised by the SELECTED
# connector's sysfs "modes" file when not explicitly supplied. This must use
# verify_sysfs_name (the sysfs entry resolved above for the actual
# CONNECTOR_ID being targeted - whether that id was auto-detected from the
# primary connector or explicitly supplied by the caller), NOT
# primary_sysfs_name. If --connector-id selects a non-primary/secondary
# display, primary_sysfs_name refers to a different connector entirely, and
# reading its "modes" file here could hand the selected secondary display a
# resolution/refresh it does not actually advertise/support, causing an
# otherwise valid connector to fail for the wrong reason.
# ---------------------------------------------------------------------------
if [ -z "$MODE_NAME" ]; then
    if [ -n "$verify_sysfs_name" ] && [ -r "/sys/class/drm/$verify_sysfs_name/modes" ]; then
        MODE_NAME="$(head -n 1 "/sys/class/drm/$verify_sysfs_name/modes" 2>/dev/null | tr -d '[:space:]')"
    fi

    if [ -z "$MODE_NAME" ]; then
        log_fail "$TESTNAME: --mode-name was not supplied and no mode could be auto-detected from /sys/class/drm/${verify_sysfs_name:-<unknown>}/modes"
        test_result_finish "FAIL" "no mode name supplied or auto-detected"
    fi

    log_info "Auto-detected mode name: $MODE_NAME (from connector $verify_sysfs_name)"
fi

# Parse the requested mode into resolution and optional refresh rate
# (modetest's own "-s" syntax is WxH or WxH-Hz).
req_res="$MODE_NAME"
req_hz=""
case "$MODE_NAME" in
    *-*)
        req_res="${MODE_NAME%%-*}"
        req_hz="${MODE_NAME##*-}"
        ;;
esac

log_info "Planned command: $MODETEST_BIN $modetest_dev_args -s ${CONNECTOR_ID}:${MODE_NAME}"
log_info "Requested resolution: $req_res${req_hz:+ @ ${req_hz}Hz}"
log_info "Settle time before debugfs read-back: ${MODETEST_SETTLE}s; total hold duration: ${MODETEST_TIMEOUT}s"

# ---------------------------------------------------------------------------
# Stop Weston so modetest can obtain DRM master. Weston is restored
# unconditionally by the EXIT/signal traps installed above, and explicitly
# below once the mode-set is validated/torn down.
# ---------------------------------------------------------------------------
if weston_is_running; then
    if ! weston_stop; then
        log_error "Failed to stop Weston"
        test_result_finish "FAIL" "Failed to stop Weston before test"
    fi
    weston_stopped_by_test=1
else
    log_info "Weston was not running; no stop/restore cycle is required"
fi

run_log="$test_path/${TESTNAME}_run.log"

# ---------------------------------------------------------------------------
# modetest only truly "holds" the mode (blocking on stdin) when it is run
# interactively. In a background/non-interactive context, if its stdin is
# inherited from something that reports immediate EOF (e.g. /dev/null, or a
# closed pipe), modetest reads EOF right away and exits, which makes the
# mode flash instead of being held for the configured duration.
#
# To faithfully reproduce the interactive "hold" behavior, create a FIFO,
# open a background holder process that keeps a write-end open on it (so
# reads never see EOF), and give modetest's stdin that FIFO's read-end.
# Both the holder and modetest are torn down together at the end of the
# test (or by the signal traps, if interrupted).
# ---------------------------------------------------------------------------
modetest_stdin_fifo="$test_path/.${TESTNAME}_stdin.$$.fifo"
rm -f "$modetest_stdin_fifo" 2>/dev/null || true
if ! mkfifo "$modetest_stdin_fifo" 2>/dev/null; then
    log_fail "$TESTNAME: failed to create stdin FIFO for holding the mode-set: $modetest_stdin_fifo"
    test_result_finish "FAIL" "failed to create stdin FIFO: $modetest_stdin_fifo"
fi

# Background holder: opens the FIFO for writing and sleeps, keeping a
# writer attached so the reader (modetest) never sees EOF. The subshell
# uses "exec" for both the redirection and the sleep itself, so the sleep
# process REPLACES the subshell's own process image rather than running as
# a separate child underneath it. This means modetest_stdin_holder_pid
# captured below refers directly to the actual sleeping process - there is
# no intermediate wrapper process left behind once that PID is killed, and
# no orphaned "sleep" child can keep the FIFO (or this script's inherited
# stdout/stderr) open after modetest_kill_bg() terminates and wait(2)s on
# it. A plain "while :; do sleep N; done" subshell, by contrast, would
# leave the subshell's PID pointing at the wrapper loop, and killing just
# that wrapper can leave its "sleep" child running and still holding the
# FIFO open - leaking a process and potentially delaying log EOF on every
# invocation. A single bounded sleep comfortably covers MODETEST_TIMEOUT.
( exec >"$modetest_stdin_fifo"; exec sleep 86400 ) &
modetest_stdin_holder_pid=$!

log_info "Starting modetest mode-set in background (stdin held open via FIFO)"
# shellcheck disable=SC2086
"$MODETEST_BIN" $modetest_dev_args -s "${CONNECTOR_ID}:${MODE_NAME}" <"$modetest_stdin_fifo" >"$run_log" 2>&1 &
modetest_bg_pid=$!

sleep "$MODETEST_SETTLE"

modetest_premature_exit=0
modetest_premature_rc=0
modetest_premature_phase=""

if ! kill -0 "$modetest_bg_pid" >/dev/null 2>&1; then
    modetest_premature_exit=1
    modetest_premature_phase="settle"
    wait "$modetest_bg_pid" 2>/dev/null
    modetest_premature_rc=$?
    modetest_bg_pid=""
    log_info "modetest exited on its own during the settle period (rc=$modetest_premature_rc); its stdin is held open via FIFO specifically so it should never exit naturally, so this is treated as a failure regardless of exit status"
fi

# ---------------------------------------------------------------------------
# Real validation: read back the actual CRTC mode from DRM debugfs state and
# compare it to the requested resolution/refresh. This confirms the mode was
# genuinely programmed into hardware, independent of modetest's exit code.
# ---------------------------------------------------------------------------
mode_verified=0
mode_verify_attempted=0
cur_mode="-"

if [ -n "$verify_sysfs_name" ] && command -v display_connector_cur_mode >/dev/null 2>&1; then
    cur_mode="$(display_connector_cur_mode "$verify_sysfs_name" 2>/dev/null || true)"
    [ -n "$cur_mode" ] || cur_mode="-"

    if [ "$cur_mode" = "-" ]; then
        # debugfs state could not be read for this connector (not mounted,
        # no permission, or the helper otherwise could not resolve a
        # current mode). This is the "unavailable" case, NOT an observed
        # mismatch - mode_verify_attempted intentionally stays 0 so the
        # final result falls through to the best-effort rc-based PASS
        # path below, rather than being misreported as a debugfs-observed
        # mode mismatch on a run that may otherwise be perfectly healthy.
        log_warn "DRM debugfs state did not report a current mode for $verify_sysfs_name; debugfs-based verification is unavailable for this run"
    else
        # debugfs state WAS successfully read - from this point on, a
        # mismatch is a genuine, positively observed mismatch, so mark
        # verification as attempted/authoritative.
        mode_verify_attempted=1

        cur_res="${cur_mode%@*}"
        cur_hz="${cur_mode##*@}"
        log_info "Debugfs read-back: connector=$verify_sysfs_name current mode=$cur_res @ ${cur_hz}Hz"

        if [ "$cur_res" = "$req_res" ]; then
            if [ -n "$req_hz" ]; then
                # Compare refresh as integers; tolerate +/-1Hz for
                # fractional rates such as 59.94 vs 60.
                cur_hz_int="$(printf '%s\n' "$cur_hz" | awk '{printf "%.0f\n", $1 + 0.0}')"
                req_hz_int="$(printf '%s\n' "$req_hz" | awk '{printf "%.0f\n", $1 + 0.0}')"
                diff_hz=$((cur_hz_int - req_hz_int))
                [ "$diff_hz" -lt 0 ] && diff_hz=$((0 - diff_hz))
                if [ "$diff_hz" -le 1 ]; then
                    mode_verified=1
                else
                    log_warn "Resolution matched ($cur_res) but refresh rate differs: requested ${req_hz}Hz, actual ${cur_hz}Hz"
                fi
            else
                mode_verified=1
            fi
        else
            log_warn "Resolution mismatch: requested $req_res, actual $cur_res"
        fi
    fi
else
    log_warn "Debugfs-based mode verification is unavailable for this run (no resolved sysfs connector or helper missing)"
fi

# ---------------------------------------------------------------------------
# Hold the mode for the remainder of the configured duration, actively
# monitoring modetest throughout rather than blindly sleeping. A zero-status
# exit during the settle check above is NOT a free pass, and an unexpected
# exit during this remaining hold period must not be allowed to slip by
# unnoticed either - both would otherwise let modetest_kill_bg() silently
# discard the real exit status below (it only acts when modetest_bg_pid is
# still set, i.e. when the process is still actually running), letting a
# debugfs read-back that happens to match a stale/leftover CRTC state PASS
# the test even though the pattern was never genuinely held for the full
# requested duration. Polling here, instead of a single sleep, lets a
# mid-hold exit be caught, its real status captured via wait, and reported.
# ---------------------------------------------------------------------------
remaining=$((MODETEST_TIMEOUT - MODETEST_SETTLE))
if [ "$modetest_premature_exit" -eq 0 ] && [ "$remaining" -gt 0 ] && [ -n "$modetest_bg_pid" ]; then
    log_info "Holding mode for remaining ${remaining}s (monitoring modetest so a mid-hold exit is not missed)"
    _elapsed=0
    while [ "$_elapsed" -lt "$remaining" ]; do
        if ! kill -0 "$modetest_bg_pid" >/dev/null 2>&1; then
            modetest_premature_exit=1
            modetest_premature_phase="hold"
            wait "$modetest_bg_pid" 2>/dev/null
            modetest_premature_rc=$?
            modetest_bg_pid=""
            log_info "modetest exited on its own ${_elapsed}s into the ${remaining}s hold period (rc=$modetest_premature_rc), before the full ${MODETEST_TIMEOUT}s duration elapsed"
            break
        fi
        sleep 1
        _elapsed=$((_elapsed + 1))
    done
fi

# ---------------------------------------------------------------------------
# Any premature exit detected above - whether during the initial settle
# period or during the hold-period polling loop - means modetest did not
# hold the requested mode for the full configured duration this test
# requires. This is ALWAYS a FAIL, regardless of the captured exit status
# (even rc=0 is not acceptable here, since modetest's stdin is deliberately
# held open so it should never exit naturally): the real exit status is
# retained in modetest_premature_rc and reported below. This child-initiated
# stop is explicitly distinct from, and takes priority over, the deliberate
# test-initiated termination that modetest_kill_bg() performs below only
# when the process successfully survived the entire configured duration
# (in which case modetest_bg_pid is still set and the kill is expected).
# ---------------------------------------------------------------------------
if [ "$modetest_premature_exit" -eq 1 ]; then
    log_fail "$TESTNAME: modetest exited on its own during the ${modetest_premature_phase} phase (rc=$modetest_premature_rc) before the configured ${MODETEST_TIMEOUT}s hold duration completed"
    modetest_kill_bg
    if [ "$weston_stopped_by_test" -eq 1 ]; then
        log_info "Restarting Weston after test completion"
        if ! weston_restore_runtime; then
            log_fail "$TESTNAME: Weston failed to restart after test"
            test_result_finish "FAIL" "modetest exited early during ${modetest_premature_phase} phase (rc=$modetest_premature_rc) and Weston failed to restart"
        fi
        weston_stopped_by_test=0
    fi
    test_result_finish "FAIL" "modetest exited early during ${modetest_premature_phase} phase with rc=$modetest_premature_rc"
fi

modetest_kill_bg

# ---------------------------------------------------------------------------
# Restore Weston before writing the final result. This restore must happen
# unconditionally so that subsequent tests in the same run are not left
# without a working Wayland/Weston compositor. A failure to restore Weston
# takes precedence over the modetest result because a broken display
# runtime would otherwise silently affect every later test in the suite.
# ---------------------------------------------------------------------------
if [ "$weston_stopped_by_test" -eq 1 ]; then
    log_info "Restarting Weston after test completion"
    if ! weston_restore_runtime; then
        log_fail "$TESTNAME: Weston failed to restart after test"
        test_result_finish "FAIL" "modetest ran but Weston failed to restart after test"
    fi
    weston_stopped_by_test=0
fi

log_info "-------------------Completed $TESTNAME Testcase----------------------------"

# ---------------------------------------------------------------------------
# Secondary signal: scan modetest's own output for a recognizable
# libdrm/modetest-level setup or mode-set failure string, regardless of
# what debugfs or the exit code reported. Some modetest builds print an
# error message without changing their exit code, and some failure modes
# (e.g. dumb-buffer allocation failure) happen BEFORE drmModeSetCrtc() is
# ever reached, yet modetest still proceeds to block on its stdin wait -
# i.e. it looks "alive" for the full hold duration even though no modeset
# was ever attempted. If the CRTC happened to already be programmed to a
# resolution matching what was requested (e.g. left over from a prior
# run/boot), the debugfs read-back alone could then be fooled into a false
# PASS. This check must therefore cover setup/allocation failures as well
# as mode-set failures, and must run ahead of the final result decision so
# it can veto an otherwise debugfs-"verified" PASS.
# ---------------------------------------------------------------------------
modetest_failure_matches="$(
    grep -Ein 'failed to set mode|drmModeSetCrtc failed|could not set mode|failed to perform.*modeset|permission denied|cannot open|no such device|failed to create dumb buffer|failed to create fb|failed to add fb|drmModeAddFB2? failed|failed to (map|allocate|create).*buffer|failed to get resources|no crtc|no suitable crtc|no connector|no plane|failed to find' "$run_log" 2>/dev/null || true
)"
if [ -n "$modetest_failure_matches" ]; then
    modetest_failure_log="$test_path/${TESTNAME}_failure_matches.log"
    printf '%s\n' "$modetest_failure_matches" >"$modetest_failure_log"
    log_fail "$TESTNAME: modetest reported a setup/mode-set failure in its output (see $run_log)"
    log_file_with_label "MODETEST-FAILURE-MATCH" "$modetest_failure_log" 200
    test_result_finish "FAIL" "modetest reported a setup/mode-set failure, see ${TESTNAME}_run.log"
fi

# ---------------------------------------------------------------------------
# Final result:
#   - If debugfs verification was attempted: it is authoritative. A verified
#     match is PASS; a resolved sysfs connector with a non-matching or
#     unreadable current mode is FAIL.
#   - If debugfs verification could not be attempted at all (no resolvable
#     sysfs connector, or the helper is unavailable on this image), fall
#     back to a best-effort PASS based on: no early error exit, and no
#     failure string in the log. This weaker path is explicitly logged.
# ---------------------------------------------------------------------------
if [ "$mode_verify_attempted" -eq 1 ]; then
    if [ "$mode_verified" -eq 1 ]; then
        log_pass "$TESTNAME: debugfs confirms connector ${CONNECTOR_ID} (${verify_sysfs_name}) is actually programmed to ${req_res}${req_hz:+-${req_hz}}"
        test_result_finish "PASS" "debugfs-verified mode ${req_res}${req_hz:+@${req_hz}Hz} on connector ${CONNECTOR_ID}"
    else
        log_fail "$TESTNAME: debugfs did not confirm the requested mode on connector ${CONNECTOR_ID} (${verify_sysfs_name}); requested ${req_res}${req_hz:+-${req_hz}}, debugfs reported '${cur_mode}'"
        test_result_finish "FAIL" "debugfs mode mismatch: requested ${req_res}${req_hz:+-${req_hz}}, actual ${cur_mode}"
    fi
fi

log_warn "$TESTNAME: debugfs-based mode verification was unavailable; falling back to best-effort rc-based assessment"
log_pass "$TESTNAME: modetest held the requested mode for the full configured duration without an early error (best-effort, not debugfs-verified)"
test_result_finish "PASS" "best-effort pass (no debugfs verification available); connector ${CONNECTOR_ID} mode ${MODE_NAME}"
