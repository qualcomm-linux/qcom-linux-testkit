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

TESTNAME="Video_Runtime_PM_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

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
Verify hardware decode correctness after an observed runtime suspend and resume.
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
if [ ! -r "$DEVICE/power/runtime_status" ] || [ ! -r "$DEVICE/power/runtime_active_time" ]; then
    test_result_finish SKIP "Codec device $DEVICE has no runtime-PM accounting, CONFIG_PM is required"
fi
# A driver that never enables runtime PM on the codec device, such as the
# downstream msm_vidc, gates power through the genpd virtual devices that it
# attached for its power domains, so their runtime PM is the evidence. In
# msm_vidc, __enable_power_domains and __disable_power_domains call
# pm_runtime_get_sync and pm_runtime_put_sync on the GDSC virtual devices,
# and __init_power_domains links the rail virtual devices to them as
# runtime-PM suppliers on kernels 6.13 and later. Before 6.13 it links the
# rails to the codec device itself with DL_FLAG_RPM_ACTIVE, so with the
# codec's runtime PM disabled those rails stay active by design.
PM_DEVICES=$DEVICE
PM_PINNED=""
PM_EVIDENCE=codec
PM_LABEL="Codec device"
if [ "$(kernel_attribute_value "$DEVICE/power/runtime_status")" = unsupported ]; then
    if ! pm_consumers=$(device_genpd_consumers "$DEVICE"); then
        test_result_finish SKIP "Codec device $DEVICE has runtime PM disabled (runtime_status=unsupported) and no genpd:<index>:${DEVICE##*/} consumer under /sys/bus/genpd/devices, so no runtime-PM evidence exists"
    fi
    PM_EVIDENCE=genpd
    PM_LABEL="genpd consumer"
    log_info "Evidence=genpd: codec device $DEVICE reports runtime_status=unsupported, its driver gates power through its genpd consumers"
    PM_DEVICES=""
    for pm_device in $pm_consumers; do
        pm_index=${pm_device##*/genpd:}
        pm_index=${pm_index%%:*}
        pm_domain=$(dt_property_string_at "$DEVICE/of_node" power-domain-names "$pm_index") || pm_domain=unnamed
        # A supplier of the codec device is asserted only when it is also
        # the supplier of a sibling consumer, the rail link of 6.13 and later.
        pm_role=asserted
        if device_link_exists "$DEVICE" "$pm_device"; then
            pm_role=pinned
            for pm_sibling in $pm_consumers; do
                [ "$pm_sibling" != "$pm_device" ] || continue
                if device_link_exists "$pm_sibling" "$pm_device"; then
                    pm_role=asserted
                    break
                fi
            done
        fi
        if [ "$pm_role" = pinned ]; then
            log_info "genpd consumer ${pm_device##*/} power-domain=$pm_domain is pinned by the codec's disabled runtime PM (pre-6.13 link $DEVICE/supplier:genpd:${pm_device##*/}), excluded from the idle-suspend and active-time assertions"
            PM_PINNED="$PM_PINNED $pm_device"
            continue
        fi
        log_info "genpd consumer ${pm_device##*/} power-domain=$pm_domain is asserted, path=$pm_device"
        PM_DEVICES="$PM_DEVICES $pm_device"
    done
    if [ -z "$PM_DEVICES" ]; then
        test_result_finish SKIP "Every genpd consumer of codec device $DEVICE is pinned active through a device link from the codec, whose runtime PM is disabled, so no consumer can show a runtime suspend"
    fi
else
    log_info "Evidence=codec: runtime PM of codec device $DEVICE"
fi
for pm_device in $PM_DEVICES; do
    if [ ! -r "$pm_device/power/runtime_status" ] || [ ! -r "$pm_device/power/runtime_active_time" ]; then
        test_result_finish SKIP "$PM_LABEL $pm_device has no runtime-PM accounting, CONFIG_PM is required"
    fi
    if [ "$(kernel_attribute_value "$pm_device/power/control")" != auto ]; then
        test_result_finish SKIP "$PM_LABEL $pm_device is not configured for automatic runtime PM, the policy is left unchanged"
    fi
done
# Faults attributed to the codec driver stack fail the test.
VIDEO_FAULT_MODULES='iris|venus|vidc|v4l2|videobuf|vb2'
VIDEO_ERRORS='(iris|venus|vidc).*(fail|error|timed out)'
mark=$(kernel_log_mark) || test_result_finish SKIP "Lifecycle validation requires a readable kernel log"

if ! video_iris_decode_output "$CONFIG" "$CLIPS" "$OUT_DIR/baseline.yuv" \
    "$OUT_DIR/baseline-decode.log" "$TIMEOUT"; then
    log_file_with_label BASELINE "$OUT_DIR/baseline-decode.log" 30
    test_result_finish FAIL "Baseline iris_v4l2_test decode of $input failed, no lifecycle operation was attempted"
fi
log_info "Baseline decode wrote $(wc -c <"$OUT_DIR/baseline.yuv") bytes, md5=$(md5sum "$OUT_DIR/baseline.yuv" | cut -d' ' -f1)"

: >"$OUT_DIR/runtime-status.log"
wait_status=0
# shellcheck disable=SC2086 # One sysfs path per line, no spaces.
suspend_result=$(device_runtime_status_wait suspended "$TIMEOUT" "$OUT_DIR/runtime-status.log" $PM_DEVICES) ||
    wait_status=$?
case "$wait_status" in
    0)
        ;;
    1)
        log_file_tail_with_label RUNTIME-PM "$OUT_DIR/runtime-status.log" 20
        if [ "$PM_EVIDENCE" = genpd ]; then
            test_result_finish FAIL "genpd consumers of the codec did not all runtime-suspend within ${TIMEOUT}s of the idle decoder, still $(printf '%s' "$suspend_result" | tr '\n' ',' | sed 's/,$//'), the driver kept these power domains on while idle"
        fi
        test_result_finish FAIL "Codec device did not runtime-suspend within ${TIMEOUT}s of the idle decoder"
        ;;
    2)
        test_result_finish FAIL "Runtime-PM status became unreadable, $suspend_result"
        ;;
    3)
        if [ "$PM_EVIDENCE" = genpd ]; then
            test_result_finish FAIL "genpd consumer runtime PM became disabled during the validation, $suspend_result"
        fi
        test_result_finish SKIP "Codec device $DEVICE does not support runtime PM"
        ;;
    *)
        log_file_tail_with_label RUNTIME-PM "$OUT_DIR/runtime-status.log" 20
        test_result_finish FAIL "Unexpected runtime-PM state of $suspend_result"
        ;;
esac
elapsed=$suspend_result
if [ "$PM_EVIDENCE" = genpd ]; then
    log_file_tail_with_label RUNTIME-PM "$OUT_DIR/runtime-status.log" 10
    log_info "Every asserted genpd consumer of the codec runtime-suspended ${elapsed}s after the baseline decode"
    # The domain state corroborates the consumer votes, a domain that stays on
    # may have other consumers, so it is reported and not judged here.
    if debugfs_root=$(socinfra_debugfs_root) && [ -r "$debugfs_root/pm_genpd/pm_genpd_summary" ] &&
       cat "$debugfs_root/pm_genpd/pm_genpd_summary" >"$OUT_DIR/pm-genpd-idle.log" 2>/dev/null; then
        # shellcheck disable=SC2086 # One sysfs path per line, no spaces.
        if genpd_summary_device_domains "$OUT_DIR/pm-genpd-idle.log" $PM_DEVICES $PM_PINNED \
            >"$OUT_DIR/pm-genpd-idle-domains.log"; then
            log_file_with_label GENPD-IDLE "$OUT_DIR/pm-genpd-idle-domains.log"
            while read -r domain domain_status consumer consumer_status; do
                case "$domain:$domain_status" in
                    *gdsc*:on*)
                        log_warn "PM domain $domain stays on with consumer $consumer $consumer_status, another consumer may hold it, see $OUT_DIR/pm-genpd-idle.log"
                        if genpd_summary_domain_block "$OUT_DIR/pm-genpd-idle.log" "$domain" \
                            >"$OUT_DIR/pm-genpd-idle-$domain.log"; then
                            log_file_with_label GENPD-HOLDERS "$OUT_DIR/pm-genpd-idle-$domain.log"
                        fi
                        ;;
                esac
            done <"$OUT_DIR/pm-genpd-idle-domains.log"
        else
            log_info "pm_genpd_summary lists no genpd consumer of the codec, domain corroboration omitted, see $OUT_DIR/pm-genpd-idle.log"
        fi
    else
        log_info "debugfs pm_genpd_summary is unavailable, domain corroboration omitted, the consumer runtime PM is the evidence"
    fi
else
    log_info "Codec device runtime-suspended ${elapsed}s after the baseline decode"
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
# shellcheck disable=SC2086 # One sysfs path per line, no spaces.
device_runtime_active_snapshot "$OUT_DIR/runtime-active-before.log" $PM_DEVICES ||
    test_result_finish FAIL "Cannot capture runtime active accounting"

if ! video_iris_decode_output "$CONFIG" "$CLIPS" "$OUT_DIR/recovered.yuv" \
    "$OUT_DIR/recovered-decode.log" "$TIMEOUT"; then
    log_file_with_label RECOVERED "$OUT_DIR/recovered-decode.log" 30
    test_result_record FAIL "iris_v4l2_test decode of $input failed after runtime resume"
elif ! cmp -s "$OUT_DIR/baseline.yuv" "$OUT_DIR/recovered.yuv"; then
    test_result_record FAIL "Decoded frames after runtime resume differ from the baseline, $(wc -c <"$OUT_DIR/baseline.yuv") vs $(wc -c <"$OUT_DIR/recovered.yuv") bytes"
elif [ "$(readlink -f "$DEVICE/driver")" != "$DRIVER" ]; then
    test_result_record FAIL "Codec device changed driver during the lifecycle operation"
else
    if [ "$PM_EVIDENCE" = genpd ]; then
        test_result_record PASS "After every asserted genpd consumer of the codec runtime-suspended, the codec resumed and decoded $input bit-identical to the baseline"
    else
        test_result_record PASS "After a runtime suspend, the codec device resumed and decoded $input bit-identical to the baseline"
    fi
fi
# shellcheck disable=SC2086 # One sysfs path per line, no spaces.
device_runtime_active_snapshot "$OUT_DIR/runtime-active-after.log" $PM_DEVICES || true
active_status=0
device_runtime_active_advanced "$OUT_DIR/runtime-active-before.log" "$OUT_DIR/runtime-active-after.log" \
    >"$OUT_DIR/runtime-active-time.log" || active_status=$?
log_file_with_label RUNTIME-ACTIVE "$OUT_DIR/runtime-active-time.log"
if [ "$active_status" -eq 2 ]; then
    test_result_record FAIL "Runtime active accounting snapshots are unavailable, see $OUT_DIR/runtime-active-before.log"
elif [ "$active_status" -ne 0 ]; then
    test_result_record FAIL "Runtime active accounting of $PM_LABEL $(grep -v ' advanced$' "$OUT_DIR/runtime-active-time.log" | tr '\n' ',' | sed 's/,$//') did not advance during the resumed decode"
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
