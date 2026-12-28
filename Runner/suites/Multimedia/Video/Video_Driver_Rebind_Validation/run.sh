#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video.sh"

TESTNAME="Video_Driver_Rebind_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

EXERCISE="0"
STREAMS=""
CODEC="h264"
APP=""
APP_DIR=""
CONFIG=""
TIMEOUT="60"

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Verify hardware decode correctness after driver unbind and rebind.
  --exercise <value>  Explicit rebind opt-in on an isolated target
  --streams <value>  Reference clip directory or tar archive for the decode case
  --codec <value>  Decode case to run, h264, hevc or vp9
  --app <value>  iris_v4l2_test binary, otherwise the installed one
  --app-dir <value>  Directory with a staged iris_v4l2_test, used when none is installed
  --config <value>  iris_v4l2_test decode JSON, default the Video_V4L2_Runner base case
  --timeout <value>  Per-operation and readiness deadline in seconds
EOF
}

# parse_args <arguments>...
# Parse explicit values before accessing runtime evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$2" in
            --*)
                test_result_finish FAIL "Missing value for $1 before option=$2"
                ;;
        esac
        case "$1" in
            --exercise)
                EXERCISE="$2"
                ;;
            --streams)
                STREAMS="$2"
                ;;
            --codec)
                CODEC="$2"
                ;;
            --app)
                APP="$2"
                ;;
            --app-dir)
                APP_DIR="$2"
                ;;
            --config)
                CONFIG="$2"
                ;;
            --timeout)
                TIMEOUT="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

pkg_apply_runtime_dependency_policy
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat awk grep sed tr uname mkdir mktemp date readlink wc tar cmp md5sum; then
    test_result_finish SKIP "Required shell tools remain unavailable after permitted dependency recovery"
fi

if [ "$EXERCISE" != 0 ] && [ "$EXERCISE" != 1 ]; then
    test_result_finish FAIL "--exercise must be 0 or 1"
fi
[ "$EXERCISE" = 1 ] || test_result_finish SKIP "Driver rebind requires --exercise 1 on an isolated target"
[ "$(id -u)" = 0 ] || test_result_finish SKIP "Driver rebind requires root"

if ! printf '%s\n' "$TIMEOUT" | grep -Eq '^[1-9][0-9]{0,2}$' || [ "$TIMEOUT" -gt 600 ]; then
    test_result_finish FAIL "--timeout must be between 1 and 600 seconds"
fi
case "$CODEC" in
    h264)
        case_name=base_h264Decoder.json
        ;;
    hevc)
        case_name=base_h265Decoder.json
        ;;
    vp9)
        case_name=base_vp9Decoder.json
        ;;
    *)
        test_result_finish FAIL "Select one supported codec h264, hevc or vp9"
        ;;
esac
CONFIG=${CONFIG:-$TOOLS/../suites/Multimedia/Video/Video_V4L2_Runner/$case_name}
if [ ! -r "$CONFIG" ] || ! video_is_decode_cfg "$CONFIG"; then
    test_result_finish FAIL "Decode case $CONFIG is not a readable iris_v4l2_test decoder JSON"
fi
if [ -z "$STREAMS" ] || { [ ! -d "$STREAMS" ] && [ ! -f "$STREAMS" ]; }; then
    test_result_finish SKIP "Reference clips ${STREAMS:-unset} are absent, provide --streams with the image or job provided video_clips_iris clip directory or tar archive"
fi
# The installed tool takes precedence, a staged copy is only a fallback.
app_status=0
if [ -n "$APP" ]; then
    VIDEO_APP=$(test_resolve_executable iris_v4l2_test "$APP") || app_status=$?
else
    VIDEO_APP=$(test_resolve_executable iris_v4l2_test) || app_status=$?
    if [ "$app_status" -eq 1 ] && [ -n "$APP_DIR" ] && [ -f "$APP_DIR/iris_v4l2_test" ]; then
        app_status=0
        VIDEO_APP=$(test_resolve_executable iris_v4l2_test "$APP_DIR/iris_v4l2_test") || app_status=$?
    fi
fi
case "$app_status" in
    0)
        ;;
    1)
        test_result_finish SKIP "iris_v4l2_test is not installed and no staged copy is in ${APP_DIR:-an --app-dir}, provide --app or --app-dir"
        ;;
    *)
        test_result_finish FAIL "Cannot use iris_v4l2_test=${APP:-$APP_DIR/iris_v4l2_test}, provide a readable executable"
        ;;
esac
export VIDEO_APP

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create results under CWD=$PWD"
log_info "Test=$TESTNAME kernel=$(uname -r) arch=$(uname -m) app=$VIDEO_APP case=$CONFIG artifacts=$OUT_DIR"
CLIPS=$(video_prepare_stream_dir "$STREAMS" "$OUT_DIR/clips") ||
    test_result_finish FAIL "Cannot use reference clips --streams=$STREAMS, provide a readable clip directory or tar archive"
input=$(video_extract_scalar InputPath "$CONFIG" | head -n 1)
if [ -z "$input" ] || [ ! -s "$CLIPS/$input" ]; then
    test_result_finish SKIP "Reference clip ${input:-unnamed} of $CONFIG is not in $STREAMS, provide the video_clips_iris bundle"
fi
if ! DEVICE=$(video_codec_device 2>"$OUT_DIR/codec-device.log"); then
    log_file_with_label VIDEO-CODEC "$OUT_DIR/codec-device.log"
    test_result_finish SKIP "No unique driver-bound codec device owns a registered V4L2 node, load the iris or venus codec driver"
fi
log_file_with_label VIDEO-CODEC "$OUT_DIR/codec-device.log"
DRIVER=$(readlink -f "$DEVICE/driver") || test_result_finish FAIL "Cannot resolve the codec driver of $DEVICE"
log_info "Codec device=$DEVICE driver=$DRIVER"
if [ ! -w "$DRIVER/unbind" ] || [ ! -w "$DRIVER/bind" ]; then
    test_result_finish SKIP "Codec driver ${DRIVER##*/} exposes no writable bind controls"
fi
# Faults attributed to the codec driver stack fail the test.
VIDEO_FAULT_MODULES='iris|venus|vidc|v4l2|videobuf|vb2'
VIDEO_ERRORS='(iris|venus|vidc).*(fail|error|timed out)'
VIDEO_IDLE_SETTLE_SECONDS=10
mark=$(kernel_log_mark) || test_result_finish SKIP "Lifecycle validation requires a readable kernel log"

if ! video_iris_decode_output "$CONFIG" "$CLIPS" "$OUT_DIR/baseline.yuv" \
    "$OUT_DIR/baseline-decode.log" "$TIMEOUT"; then
    log_file_with_label BASELINE "$OUT_DIR/baseline-decode.log" 30
    test_result_finish FAIL "Baseline iris_v4l2_test decode of $input failed, no lifecycle operation was attempted"
fi
log_info "Baseline decode wrote $(wc -c <"$OUT_DIR/baseline.yuv") bytes, md5=$(md5sum "$OUT_DIR/baseline.yuv" | cut -d' ' -f1)"
# Let the idle driver power down inside the baseline window.
sleep "$VIDEO_IDLE_SETTLE_SECONDS"

video_device_nodes "$DEVICE" >"$OUT_DIR/nodes-before.list" || test_result_finish FAIL "Cannot retain the codec node inventory"
[ -s "$OUT_DIR/nodes-before.list" ] || test_result_finish FAIL "Codec video nodes disappeared before unbind"
while IFS= read -r affected; do
    users_status=0
    device_node_users "$affected" >"$OUT_DIR/users-${affected##*/}.log" || users_status=$?
    case "$users_status" in
        0)
            log_file_with_label USERS "$OUT_DIR/users-${affected##*/}.log"
            test_result_finish SKIP "Device=$affected is in use by $(head -n 1 "$OUT_DIR/users-${affected##*/}.log"), stop competing clients before isolated rebind validation"
            ;;
        1)
            ;;
        *)
            test_result_finish FAIL "Codec node $affected is not a character device"
            ;;
    esac
done <"$OUT_DIR/nodes-before.list"
log_info "Codec nodes $(tr '\n' ' ' <"$OUT_DIR/nodes-before.list")have no users"
if [ "$(readlink -f "$DEVICE/driver")" != "$DRIVER" ]; then
    test_result_finish FAIL "Driver identity changed before unbind"
fi

# The baseline window covers the decode and the idle driver power-down after it.
baseline_status=0
kernel_log_window_faults "$mark" "$OUT_DIR/kernel-baseline.log" "$VIDEO_FAULT_MODULES" ||
    baseline_status=$?
case "$baseline_status" in
    0)
        log_file_with_label_escaped KERNEL-FAULT "$OUT_DIR/kernel-baseline.log.faults" 20
        test_result_finish FAIL "The baseline decode logged codec faults, no lifecycle operation was attempted"
        ;;
    2)
        test_result_finish FAIL "Kernel evidence of the baseline decode is unavailable"
        ;;
esac
# Errors the driver logs around any decode are its baseline, only new ones are attributed to the lifecycle operation.
if grep -E -- "$VIDEO_ERRORS" "$OUT_DIR/kernel-baseline.log" >"$OUT_DIR/kernel-baseline.errors"; then
    log_file_with_label_escaped BASELINE-ERRORS "$OUT_DIR/kernel-baseline.errors" 20
    log_info "The driver logged the errors above around the baseline decode, their recurrence is not attributed to the lifecycle operation"
fi
lifecycle_mark=$(kernel_log_mark) || test_result_finish FAIL "Kernel log mark failed before the lifecycle operation"

# video_rebind_cleanup
# Restore the original binding when the test left the codec device unbound.
video_rebind_cleanup() {
    bounded_timeout_cancel || return 1
    [ "$REBIND_OWNED" = 1 ] || return 0
    if video_rebind_driver "$DEVICE" "$DRIVER" "$TIMEOUT" "$OUT_DIR/bind-cleanup.log"; then
        REBIND_OWNED=0
        return 0
    fi
    log_file_with_label BIND "$OUT_DIR/bind-cleanup.log" 20
    return 1
}
# Mark ownership before a write that may partially succeed.
REBIND_OWNED=1
# shellcheck disable=SC2034 # Run once by test_result_finalize.
TEST_RESULT_CLEANUP=video_rebind_cleanup
trap 'test_result_finish FAIL "Video driver rebind validation interrupted"' HUP INT TERM
# shellcheck disable=SC2016 # Positional arguments belong to the bounded child.
if ! run_with_bounded_timeout "$TIMEOUT" sh -c 'printf "%s\n" "$1" >"$2/unbind"' \
    sh "${DEVICE##*/}" "$DRIVER" >"$OUT_DIR/unbind.log" 2>&1 </dev/null; then
    log_file_with_label UNBIND "$OUT_DIR/unbind.log" 20
    test_result_finish FAIL "Unbinding $DEVICE from ${DRIVER##*/} failed, cleanup restores only the original binding"
fi
video_device_nodes "$DEVICE" >"$OUT_DIR/nodes-unbound.list" || test_result_finish FAIL "Cannot observe the node teardown"
if [ -L "$DEVICE/driver" ] || [ -s "$OUT_DIR/nodes-unbound.list" ]; then
    test_result_finish FAIL "Driver or video nodes remained registered after unbind"
fi
log_info "Unbound $DEVICE, its video nodes are gone"
if ! video_rebind_driver "$DEVICE" "$DRIVER" "$TIMEOUT" "$OUT_DIR/bind.log"; then
    log_file_with_label BIND "$OUT_DIR/bind.log" 20
    test_result_finish FAIL "Rebinding $DEVICE to ${DRIVER##*/} failed"
fi
REBIND_OWNED=0
started=$(get_monotonic_seconds)
while :; do
    video_device_nodes "$DEVICE" >"$OUT_DIR/nodes-restored.list" || test_result_finish FAIL "Cannot observe the returned nodes"
    if [ "$(wc -l <"$OUT_DIR/nodes-restored.list")" -eq "$(wc -l <"$OUT_DIR/nodes-before.list")" ]; then
        break
    fi
    if [ "$(($(get_monotonic_seconds) - started))" -ge "$TIMEOUT" ]; then
        test_result_finish FAIL "The codec node inventory did not return within ${TIMEOUT}s of the rebind"
    fi
    sleep 1
done
log_info "Rebound $DEVICE, nodes $(tr '\n' ' ' <"$OUT_DIR/nodes-restored.list")returned after $(($(get_monotonic_seconds) - started))s"

if ! video_iris_decode_output "$CONFIG" "$CLIPS" "$OUT_DIR/recovered.yuv" \
    "$OUT_DIR/recovered-decode.log" "$TIMEOUT"; then
    log_file_with_label RECOVERED "$OUT_DIR/recovered-decode.log" 30
    test_result_record FAIL "iris_v4l2_test decode of $input failed after the driver rebind"
elif ! cmp -s "$OUT_DIR/baseline.yuv" "$OUT_DIR/recovered.yuv"; then
    test_result_record FAIL "Decoded frames after the driver rebind differ from the baseline, $(wc -c <"$OUT_DIR/baseline.yuv") vs $(wc -c <"$OUT_DIR/recovered.yuv") bytes"
elif [ "$(readlink -f "$DEVICE/driver")" != "$DRIVER" ]; then
    test_result_record FAIL "Codec device changed driver during the lifecycle operation"
else
    test_result_record PASS "After unbind and rebind of ${DRIVER##*/}, the codec device decoded $input bit-identical to the baseline"
fi
window_status=0
kernel_log_window_faults "$lifecycle_mark" "$OUT_DIR/kernel-lifecycle.log" "$VIDEO_FAULT_MODULES" ||
    window_status=$?
case "$window_status" in
    0)
        log_file_with_label_escaped KERNEL-FAULT "$OUT_DIR/kernel-lifecycle.log.faults" 20
        test_result_record FAIL "The codec stack logged kernel faults during the lifecycle validation"
        ;;
    2)
        test_result_record FAIL "Kernel evidence became unavailable during the lifecycle validation"
        ;;
esac
if [ "$window_status" -ne 2 ]; then
    errors_status=0
    kernel_log_unseen_errors "$OUT_DIR/kernel-lifecycle.log" "$VIDEO_ERRORS" \
        "$OUT_DIR/kernel-baseline.log" "$OUT_DIR/kernel-lifecycle.errors" || errors_status=$?
    case "$errors_status" in
        0)
            log_file_with_label_escaped KERNEL-ERROR "$OUT_DIR/kernel-lifecycle.errors" 20
            test_result_record FAIL "The codec driver logged errors absent from the baseline decode during the lifecycle validation"
            ;;
        2)
            test_result_record FAIL "Kernel error evidence became unavailable during the lifecycle validation"
            ;;
    esac
fi
test_result_finish
