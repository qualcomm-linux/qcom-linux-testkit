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

TESTNAME="Video_Firmware_Missing_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

EXERCISE="0"
STREAMS=""
CODEC="h264"
APP=""
APP_DIR=""
CONFIG=""
FIRMWARE=""
TIMEOUT="60"

# usage
# Print supported options without executing validation.
usage() {
    cat <<USAGE
Usage: $0 [options]
Verify that the codec does not decode while its firmware is missing, and decodes
bit-identical frames again once the firmware is back.
  --exercise <value>  Explicit opt-in on an isolated target (hides firmware, rebinds the driver)
  --streams <value>  Reference clip directory or tar archive for the decode case
  --codec <value>  Decode case to run, h264, hevc or vp9
  --app <value>  iris_v4l2_test binary, otherwise the installed one
  --app-dir <value>  Directory with a staged iris_v4l2_test, used when none is installed
  --config <value>  iris_v4l2_test decode JSON, default the Video_V4L2_Runner base case
  --firmware <value>  Firmware name relative to the firmware root, default the DT firmware-name
  --timeout <value>  Per-operation and readiness deadline in seconds
USAGE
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
            --firmware)
                FIRMWARE="$2"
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
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat awk grep sed tr uname mkdir mktemp readlink wc tar cmp md5sum ls; then
    test_result_finish SKIP "Required shell tools remain unavailable after permitted dependency recovery"
fi

if [ "$EXERCISE" != 0 ] && [ "$EXERCISE" != 1 ]; then
    test_result_finish FAIL "--exercise must be 0 or 1"
fi
[ "$EXERCISE" = 1 ] || test_result_finish SKIP "Hiding the codec firmware requires --exercise 1 on an isolated target"
[ "$(id -u)" = 0 ] || test_result_finish SKIP "Hiding firmware and rebinding the driver require root"

if ! printf '%s\n' "$TIMEOUT" | grep -Eq '^[1-9][0-9]{0,2}$' || [ "$TIMEOUT" -gt 600 ]; then
    test_result_finish FAIL "--timeout must be between 1 and 600 seconds"
fi
case "$FIRMWARE" in
    '')
        ;;
    /*|*..*|*[!A-Za-z0-9_./+-]*)
        test_result_finish FAIL "--firmware must be a name relative to the firmware root, such as qcom/vpu/vpu33_p4.mbn"
        ;;
    */*)
        ;;
    *)
        test_result_finish FAIL "--firmware must include its directory, such as qcom/vpu/vpu33_p4.mbn"
        ;;
esac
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
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies mount umount; then
    test_result_finish SKIP "Hiding the firmware needs mount and umount, provide util-linux or BusyBox mount"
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
firmware_roots=$(firmware_search_roots) ||
    test_result_finish FAIL "No firmware search root exists (/lib/firmware, /usr/lib/firmware), the codec firmware cannot be located"
log_info "Firmware search roots: $(printf '%s\n' "$firmware_roots" | tr '\n' ' ')"
firmware_source=option
if [ -z "$FIRMWARE" ]; then
    firmware_source=dt
    FIRMWARE=$(dt_property_string_at "$DEVICE/of_node" firmware-name 0 2>/dev/null) || FIRMWARE=""
fi
log_info "Codec firmware name=${FIRMWARE:-unset} source=$([ -n "$FIRMWARE" ] && echo "$firmware_source" || echo "driver default directories")"
if ! video_codec_firmware_dirs "$DEVICE" "$FIRMWARE" >"$OUT_DIR/firmware-dirs.list" 2>"$OUT_DIR/firmware-dirs.log"; then
    log_file_with_label VIDEO-FIRMWARE "$OUT_DIR/firmware-dirs.log"
    test_result_finish FAIL "No codec firmware directory found: no DT firmware-name and none of qcom/vpu, qcom/vpu-*, qcom/venus-* in the search roots, although a codec driver is bound"
fi
log_file_with_label VIDEO-FIRMWARE "$OUT_DIR/firmware-dirs.log"
if [ -n "$FIRMWARE" ]; then
    if ! firmware_file=$(find_image_firmware "$FIRMWARE"); then
        test_result_finish FAIL "Firmware=$FIRMWARE requested by the codec is not in any firmware search root, the image does not ship the file the driver loads"
    fi
    log_info "Codec firmware=$FIRMWARE file=$firmware_file size=$(wc -c <"$firmware_file") bytes"
fi
# Faults attributed to the codec driver stack fail the test. Firmware load
# errors are the expected outcome here, so only faults are judged.
VIDEO_FAULT_MODULES='iris|venus|vidc|v4l2|videobuf|vb2'
VIDEO_IDLE_SETTLE_SECONDS=10
mark=$(kernel_log_mark) || test_result_finish SKIP "Lifecycle validation requires a readable kernel log"

if ! video_iris_decode_output "$CONFIG" "$CLIPS" "$OUT_DIR/baseline.yuv" \
    "$OUT_DIR/baseline-decode.log" "$TIMEOUT"; then
    log_file_with_label BASELINE "$OUT_DIR/baseline-decode.log" 30
    test_result_finish FAIL "Baseline iris_v4l2_test decode of $input failed, no firmware was hidden"
fi
log_info "Baseline decode wrote $(wc -c <"$OUT_DIR/baseline.yuv") bytes, md5=$(md5sum "$OUT_DIR/baseline.yuv" | cut -d' ' -f1)"
sleep "$VIDEO_IDLE_SETTLE_SECONDS"

video_device_nodes "$DEVICE" >"$OUT_DIR/nodes-before.list" || test_result_finish FAIL "Cannot retain the codec node inventory"
[ -s "$OUT_DIR/nodes-before.list" ] || test_result_finish FAIL "Codec video nodes disappeared before unbind"
while IFS= read -r affected; do
    users_status=0
    device_node_users "$affected" >"$OUT_DIR/users-${affected##*/}.log" || users_status=$?
    case "$users_status" in
        0)
            log_file_with_label USERS "$OUT_DIR/users-${affected##*/}.log"
            test_result_finish SKIP "Device=$affected is in use by $(head -n 1 "$OUT_DIR/users-${affected##*/}.log"), stop competing clients before isolated firmware validation"
            ;;
        1)
            ;;
        *)
            test_result_finish FAIL "Codec node $affected is not a character device"
            ;;
    esac
done <"$OUT_DIR/nodes-before.list"
baseline_status=0
kernel_log_window_faults "$mark" "$OUT_DIR/kernel-baseline.log" "$VIDEO_FAULT_MODULES" ||
    baseline_status=$?
case "$baseline_status" in
    0)
        log_file_with_label_escaped KERNEL-FAULT "$OUT_DIR/kernel-baseline.log.faults" 20
        test_result_finish FAIL "The baseline decode logged codec faults, no firmware was hidden"
        ;;
    2)
        test_result_finish FAIL "Kernel evidence of the baseline decode is unavailable"
        ;;
esac

MASK_RECORD="$OUT_DIR/firmware-masks.list"
EMPTY_DIR="$OUT_DIR/empty-firmware"
mkdir "$EMPTY_DIR" || test_result_finish FAIL "Cannot create the empty directory $EMPTY_DIR"
: >"$MASK_RECORD" || test_result_finish FAIL "Cannot create $MASK_RECORD"
REBIND_OWNED=0

# video_firmware_cleanup
# Unhide the firmware first, then restore the original binding if the test
# left the codec device unbound. A bind or unbind writer that survived KILL
# still holds the device lock in the kernel: a rebind would block behind it,
# so it is not attempted and the console says the target needs a reboot.
video_firmware_cleanup() {
    vfc_status=0
    vfc_stuck=""
    if ! bounded_timeout_cancel; then
        vfc_status=1
        vfc_stuck=${BOUNDED_TIMEOUT_PID:-unknown}
    fi
    if ! firmware_unmask_dirs "$MASK_RECORD"; then
        log_file_with_label FIRMWARE-MASKS "$MASK_RECORD"
        vfc_status=1
    fi
    if [ "$REBIND_OWNED" = 1 ] && [ -n "$vfc_stuck" ]; then
        log_error "Rebind of $DEVICE to ${DRIVER##*/} not attempted: writer pid=$vfc_stuck is still blocked in the kernel, reboot the target to restore the codec"
    elif [ "$REBIND_OWNED" = 1 ]; then
        vfc_mark=$(kernel_log_mark) || vfc_mark=""
        if video_rebind_driver "$DEVICE" "$DRIVER" "$TIMEOUT" "$OUT_DIR/bind-cleanup.log" \
            "$OUT_DIR/bind-cleanup.state"; then
            REBIND_OWNED=0
        else
            log_file_with_label BIND "$OUT_DIR/bind-cleanup.log" 20
            video_driver_write_report BIND-CLEANUP "$OUT_DIR/bind-cleanup.state" "$DEVICE" \
                "$OUT_DIR/nodes-before.list" "$vfc_mark" "$OUT_DIR/bind-cleanup" || true
            vfc_status=1
        fi
    fi
    return "$vfc_status"
}
# shellcheck disable=SC2034 # Run once by test_result_finalize.
TEST_RESULT_CLEANUP=video_firmware_cleanup
trap 'test_result_finish FAIL "Video firmware validation interrupted"' HUP INT TERM

lifecycle_mark=$(kernel_log_mark) || test_result_finish FAIL "Kernel log mark failed before hiding the firmware"
while IFS= read -r fw_dir; do
    mask_status=0
    firmware_mask_dir "$fw_dir" "$EMPTY_DIR" "$MASK_RECORD" || mask_status=$?
    case "$mask_status" in
        0)
            ;;
        1)
            test_result_finish FAIL "Firmware directory $fw_dir vanished from the search roots before it was hidden"
            ;;
        *)
            test_result_finish FAIL "Cannot bind-mount an empty directory over $fw_dir (status $mask_status), the firmware cannot be hidden"
            ;;
    esac
done <"$OUT_DIR/firmware-dirs.list"
log_file_with_label FIRMWARE-MASKS "$MASK_RECORD"
while IFS= read -r masked; do
    if [ -n "$(ls -A "$masked" 2>/dev/null)" ]; then
        test_result_finish FAIL "Firmware directory $masked still lists files after the bind mount"
    fi
done <"$MASK_RECORD"
if [ -n "$FIRMWARE" ] && hidden_file=$(find_image_firmware "$FIRMWARE"); then
    test_result_finish FAIL "Firmware=$FIRMWARE is still visible at $hidden_file after hiding its directory"
fi
log_info "Codec firmware hidden in $(wc -l <"$MASK_RECORD") directories"

unbind_mark=$(kernel_log_mark) || test_result_finish FAIL "Kernel log mark failed before the unbind"
log_info "Codec ${DEVICE##*/} before unbind: $(device_runtime_pm_state "$DEVICE")"
REBIND_OWNED=1
# The child writes to sysfs itself, so on a timeout its retained wait state
# names the kernel function the driver remove blocks in.
# shellcheck disable=SC2016 # Positional arguments belong to the bounded child.
if ! run_with_bounded_timeout_capture "$TIMEOUT" "$OUT_DIR/unbind.state" \
    sh -c 'printf "%s\n" "$1" >"$2/unbind"' \
    sh "${DEVICE##*/}" "$DRIVER" >"$OUT_DIR/unbind.log" 2>&1 </dev/null; then
    log_file_with_label UNBIND "$OUT_DIR/unbind.log" 20
    video_driver_write_report UNBIND "$OUT_DIR/unbind.state" "$DEVICE" \
        "$OUT_DIR/nodes-before.list" "$unbind_mark" "$OUT_DIR/unbind" || true
    test_result_finish FAIL "Unbinding $DEVICE from ${DRIVER##*/} failed${VIDEO_WRITE_WCHAN:+, the write blocked in $VIDEO_WRITE_WCHAN}"
fi
video_device_nodes "$DEVICE" >"$OUT_DIR/nodes-unbound.list" || test_result_finish FAIL "Cannot observe the node teardown"
if [ -L "$DEVICE/driver" ] || [ -s "$OUT_DIR/nodes-unbound.list" ]; then
    test_result_finish FAIL "Driver or video nodes remained registered after unbind"
fi
log_info "Unbound $DEVICE, binding it again without its firmware"
bind_status=0
bind_mark=$(kernel_log_mark) || test_result_finish FAIL "Kernel log mark failed before the bind"
video_rebind_driver "$DEVICE" "$DRIVER" "$TIMEOUT" "$OUT_DIR/bind-missing.log" \
    "$OUT_DIR/bind-missing.state" || bind_status=$?
log_file_with_label BIND-MISSING "$OUT_DIR/bind-missing.log" 20
# A refused bind returns at once; only a write past the deadline left a capture.
if video_driver_write_report BIND-MISSING "$OUT_DIR/bind-missing.state" "$DEVICE" \
    "$OUT_DIR/nodes-before.list" "$bind_mark" "$OUT_DIR/bind-missing"; then
    test_result_finish FAIL "Binding $DEVICE to ${DRIVER##*/} without its firmware did not return within ${TIMEOUT}s${VIDEO_WRITE_WCHAN:+, the write blocked in $VIDEO_WRITE_WCHAN}"
fi
if [ "$bind_status" -eq 0 ]; then
    started=$(get_monotonic_seconds)
    while :; do
        video_device_nodes "$DEVICE" >"$OUT_DIR/nodes-missing.list" || test_result_finish FAIL "Cannot observe the codec nodes"
        if [ "$(wc -l <"$OUT_DIR/nodes-missing.list")" -eq "$(wc -l <"$OUT_DIR/nodes-before.list")" ]; then
            break
        fi
        if [ "$(($(get_monotonic_seconds) - started))" -ge "$TIMEOUT" ]; then
            log_file_with_label NODES "$OUT_DIR/nodes-missing.list"
            test_result_finish FAIL "${DRIVER##*/} bound without its firmware but registered $(wc -l <"$OUT_DIR/nodes-missing.list") of $(wc -l <"$OUT_DIR/nodes-before.list") codec nodes within ${TIMEOUT}s"
        fi
        sleep 1
    done
    REBIND_OWNED=0
    # Firmware loaded at the first open (iris_core_init from iris_vidc.c): the
    # driver probes, the decode must fail.
    load_model=open
    if video_iris_decode_output "$CONFIG" "$CLIPS" "$OUT_DIR/missing.yuv" \
        "$OUT_DIR/missing-decode.log" "$TIMEOUT"; then
        log_file_with_label MISSING "$OUT_DIR/missing-decode.log" 30
        test_result_finish FAIL "The codec decoded $input with its firmware hidden, md5=$(md5sum "$OUT_DIR/missing.yuv" | cut -d' ' -f1), the driver did not load firmware from ${FIRMWARE:-the hidden directories}"
    fi
    log_file_with_label MISSING "$OUT_DIR/missing-decode.log" 15
    log_info "Without its firmware ${DRIVER##*/} probed and the decode failed as required"
else
    # Firmware loaded at probe (venus): the device must stay unbound without nodes.
    load_model=probe
    video_device_nodes "$DEVICE" >"$OUT_DIR/nodes-missing.list" || test_result_finish FAIL "Cannot observe the codec nodes"
    if [ -L "$DEVICE/driver" ] || [ -s "$OUT_DIR/nodes-missing.list" ]; then
        test_result_finish FAIL "The bind without firmware failed but left driver=$(readlink -f "$DEVICE/driver" 2>/dev/null || echo none) and nodes=$(tr '\n' ' ' <"$OUT_DIR/nodes-missing.list")"
    fi
    log_info "Without its firmware ${DRIVER##*/} refused to probe $DEVICE and registered no codec node"
fi
kernel_log_since "$lifecycle_mark" "$OUT_DIR/kernel-missing.log" ||
    test_result_finish FAIL "Kernel evidence of the missing-firmware step is unavailable"
firmware_re="Direct firmware load for ($(sed 's/[][\\.*^$+?(){}|]/\\&/g' "$OUT_DIR/firmware-dirs.list" | tr '\n' '|' | sed 's/|$//'))/[^ ]+ failed with error"
device_re=$(kernel_log_device_pattern "${DEVICE##*/}" '(firmware|fw).*(fail|error|-2)|(fail|error).*(firmware|fw)')
grep -E -- "$firmware_re|$device_re" "$OUT_DIR/kernel-missing.log" >"$OUT_DIR/kernel-missing.evidence" || true
if [ ! -s "$OUT_DIR/kernel-missing.evidence" ]; then
    log_file_with_label_escaped KERNEL-MISSING "$OUT_DIR/kernel-missing.log" 40
    test_result_finish FAIL "The ${load_model} step without firmware failed, but the kernel logged no firmware load failure for ${DEVICE##*/}, the failure is not attributed to the missing firmware"
fi
log_file_with_label_escaped FIRMWARE-EVIDENCE "$OUT_DIR/kernel-missing.evidence" 10

if ! firmware_unmask_dirs "$MASK_RECORD"; then
    log_file_with_label FIRMWARE-MASKS "$MASK_RECORD"
    test_result_finish FAIL "Cannot unmount the firmware masks, reboot the target to restore the firmware"
fi
if [ -n "$FIRMWARE" ] && ! find_image_firmware "$FIRMWARE" >/dev/null; then
    test_result_finish FAIL "Firmware=$FIRMWARE did not reappear after unhiding"
fi
log_info "Codec firmware restored"
if [ "$load_model" = probe ]; then
    bind_mark=$(kernel_log_mark) || test_result_finish FAIL "Kernel log mark failed before the bind"
    if ! video_rebind_driver "$DEVICE" "$DRIVER" "$TIMEOUT" "$OUT_DIR/bind-restored.log" \
        "$OUT_DIR/bind-restored.state"; then
        log_file_with_label BIND "$OUT_DIR/bind-restored.log" 20
        video_driver_write_report BIND-RESTORED "$OUT_DIR/bind-restored.state" "$DEVICE" \
            "$OUT_DIR/nodes-before.list" "$bind_mark" "$OUT_DIR/bind-restored" || true
        test_result_finish FAIL "Binding $DEVICE to ${DRIVER##*/} failed after the firmware was restored${VIDEO_WRITE_WCHAN:+, the write blocked in $VIDEO_WRITE_WCHAN}"
    fi
    REBIND_OWNED=0
fi
started=$(get_monotonic_seconds)
while :; do
    video_device_nodes "$DEVICE" >"$OUT_DIR/nodes-restored.list" || test_result_finish FAIL "Cannot observe the returned nodes"
    if [ "$(wc -l <"$OUT_DIR/nodes-restored.list")" -eq "$(wc -l <"$OUT_DIR/nodes-before.list")" ]; then
        break
    fi
    if [ "$(($(get_monotonic_seconds) - started))" -ge "$TIMEOUT" ]; then
        test_result_finish FAIL "The codec node inventory did not return within ${TIMEOUT}s of restoring the firmware"
    fi
    sleep 1
done
# For a driver that loads at open, the next open must load the restored
# firmware without a rebind; a driver left in an error state fails here.
if ! video_iris_decode_output "$CONFIG" "$CLIPS" "$OUT_DIR/recovered.yuv" \
    "$OUT_DIR/recovered-decode.log" "$TIMEOUT"; then
    log_file_with_label RECOVERED "$OUT_DIR/recovered-decode.log" 30
    test_result_record FAIL "iris_v4l2_test decode of $input failed after the firmware was restored (firmware loaded at $load_model)"
elif ! cmp -s "$OUT_DIR/baseline.yuv" "$OUT_DIR/recovered.yuv"; then
    test_result_record FAIL "Decoded frames after the firmware was restored differ from the baseline, $(wc -c <"$OUT_DIR/baseline.yuv") vs $(wc -c <"$OUT_DIR/recovered.yuv") bytes"
elif [ "$(readlink -f "$DEVICE/driver")" != "$DRIVER" ]; then
    test_result_record FAIL "Codec device changed driver during the firmware validation"
else
    test_result_record PASS "Without its firmware ${DRIVER##*/} did not decode (firmware loaded at $load_model, load failure logged), and with the firmware restored it decoded $input bit-identical to the baseline"
fi
window_status=0
kernel_log_window_faults "$lifecycle_mark" "$OUT_DIR/kernel-lifecycle.log" "$VIDEO_FAULT_MODULES" ||
    window_status=$?
case "$window_status" in
    0)
        log_file_with_label_escaped KERNEL-FAULT "$OUT_DIR/kernel-lifecycle.log.faults" 20
        test_result_record FAIL "The codec stack logged kernel faults while its firmware was missing or after it returned"
        ;;
    2)
        test_result_record FAIL "Kernel evidence became unavailable during the firmware validation"
        ;;
esac
test_result_finish
