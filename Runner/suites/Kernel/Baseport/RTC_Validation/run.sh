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

TESTNAME="RTC_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

RTC_DEVICE="${RTC_DEVICE:-auto}"
RTC_READ_DELAY="${RTC_READ_DELAY:-2}"
RTC_ALARM_ENABLE="${RTC_ALARM_ENABLE:-0}"
RTC_ALARM_DELAY="${RTC_ALARM_DELAY:-5}"
RTC_ALARM_TIMEOUT="${RTC_ALARM_TIMEOUT:-3}"
RTC_TIME_SET_ENABLE="${RTC_TIME_SET_ENABLE:-0}"
RTC_TIME_SET_OFFSET="${RTC_TIME_SET_OFFSET:-3}"
RTC_ALLOW_WRITE="${RTC_ALLOW_WRITE:-0}"

RESULT_DIR="$SCRIPT_DIR/results/$TESTNAME/run-$(date '+%Y%m%d-%H%M%S')-$$"
RTC_RUNNER="$TOOLS/rtc_validation_runner.py"
SELECTED_RTC=""
SELECTED_RTC_SOURCE=""
RTC_CORE_STATUS="PASS"

# usage
# Prints the public command-line interface and examples. Produces no target
# state changes and returns success.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --device PATH             RTC character device, default: auto" \
        "  --read-delay SECONDS      Delay between RTC reads, default: 2" \
        "  --alarm-test              Opt in to bounded wake-alarm validation" \
        "  --alarm-delay SECONDS     Future alarm offset, default: 5" \
        "  --alarm-timeout SECONDS   Allowed expiration margin, default: 3" \
        "  --time-set-test           Opt in to RTC_SET_TIME validation" \
        "  --time-set-offset SECONDS Temporary RTC offset, default: 3" \
        "  --allow-write             Authorize RTC_SET_TIME and restoration" \
        "  -h, --help                Show this help" \
        "" \
        "Examples:" \
        "  ./run.sh" \
        "  ./run.sh --device /dev/rtc0 --alarm-test" \
        "  ./run.sh --time-set-test --allow-write"
}

# parse_args <suite-arguments...>
# Applies CLI overrides without probing or mutating the target. Returns 0 on
# success and 2 for missing values or unknown arguments.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --device)
                [ "$#" -ge 2 ] || return 2
                RTC_DEVICE="$2"
                shift 2
                ;;
            --read-delay)
                [ "$#" -ge 2 ] || return 2
                RTC_READ_DELAY="$2"
                shift 2
                ;;
            --alarm-test)
                RTC_ALARM_ENABLE=1
                shift
                ;;
            --alarm-delay)
                [ "$#" -ge 2 ] || return 2
                RTC_ALARM_DELAY="$2"
                shift 2
                ;;
            --alarm-timeout)
                [ "$#" -ge 2 ] || return 2
                RTC_ALARM_TIMEOUT="$2"
                shift 2
                ;;
            --time-set-test)
                RTC_TIME_SET_ENABLE=1
                shift
                ;;
            --time-set-offset)
                [ "$#" -ge 2 ] || return 2
                RTC_TIME_SET_OFFSET="$2"
                shift 2
                ;;
            --allow-write)
                RTC_ALLOW_WRITE=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                log_error "Unknown argument: $1"
                return 2
                ;;
        esac
    done
}

# rtc_report_value <report> <key>
# Prints the first value for a report key and no diagnostics.
rtc_report_value() {
    rtc_report_file="$1"
    rtc_report_key="$2"
    awk -F '\t' -v wanted="$rtc_report_key" \
        '$1 == wanted { print substr($0, index($0, "\t") + 1); exit }' \
        "$rtc_report_file" 2>/dev/null
}

# rtc_record_helper_result <mode> <return-code> <report>
# Replays helper evidence and records the mode-specific PASS, FAIL, or SKIP.
rtc_record_helper_result() {
    rtc_result_mode="$1"
    rtc_result_rc="$2"
    rtc_result_report="$3"
    rtc_result_reason=$(rtc_report_value "$rtc_result_report" reason)
    rtc_result_reason="${rtc_result_reason:-helper-did-not-produce-a-reason}"
    rtc_result_message=$(rtc_report_value "$rtc_result_report" message)

    log_file_with_label "RTC-REPORT" "$rtc_result_report" 40
    case "$rtc_result_rc" in
        0)
            test_result_record "PASS" "RTC $rtc_result_mode validation passed, reason=$rtc_result_reason report=$rtc_result_report"
            ;;
        2)
            if [ -n "$rtc_result_message" ]; then
                test_result_record "SKIP" "$rtc_result_message, reason=$rtc_result_reason report=$rtc_result_report"
            else
                test_result_record "SKIP" "RTC $rtc_result_mode validation is unavailable, reason=$rtc_result_reason report=$rtc_result_report"
            fi
            ;;
        *)
            test_result_record "FAIL" "RTC $rtc_result_mode validation failed, rc=$rtc_result_rc reason=$rtc_result_reason report=$rtc_result_report"
            ;;
    esac
}

parse_args "$@" || {
    usage >&2
    exit 2
}

for rtc_numeric_value in \
    "$RTC_READ_DELAY" \
    "$RTC_ALARM_DELAY" \
    "$RTC_ALARM_TIMEOUT" \
    "$RTC_TIME_SET_OFFSET"; do
    case "$rtc_numeric_value" in
        ''|*[!0-9]*|0)
            log_error "RTC delay, timeout, and offset values must be positive integers"
            exit 2
            ;;
    esac
done

for rtc_boolean_value in \
    "$RTC_ALARM_ENABLE" \
    "$RTC_TIME_SET_ENABLE" \
    "$RTC_ALLOW_WRITE"; do
    case "$rtc_boolean_value" in
        0|1)
            ;;
        *)
            log_error "RTC enable and write policy values must be 0 or 1"
            exit 2
            ;;
    esac
done

if [ "$RTC_TIME_SET_ENABLE" = "1" ] && [ "$RTC_ALLOW_WRITE" != "1" ]; then
    log_error "RTC time-set validation requires --allow-write or RTC_ALLOW_WRITE=1"
    exit 2
fi

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
if ! mkdir -p "$RESULT_DIR"; then
    test_result_finish "FAIL" "$TESTNAME FAIL: cannot create retained evidence directory $RESULT_DIR"
fi

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "Evidence directory: $RESULT_DIR"
log_info "RTC validation: dynamically selecting a Linux RTC and validating direct ioctl behavior"
log_info "Configuration: device=$RTC_DEVICE read_delay=${RTC_READ_DELAY}s alarm_enable=$RTC_ALARM_ENABLE alarm_delay=${RTC_ALARM_DELAY}s alarm_timeout=${RTC_ALARM_TIMEOUT}s time_set_enable=$RTC_TIME_SET_ENABLE time_set_offset=${RTC_TIME_SET_OFFSET}s allow_write=$RTC_ALLOW_WRITE"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk basename date mkdir python3 readlink tr; then
    test_result_finish "SKIP" "$TESTNAME SKIP: required image-provided base utilities are unavailable"
fi

if [ ! -r "$RTC_RUNNER" ]; then
    test_result_finish "FAIL" "$TESTNAME FAIL: in-repository RTC helper is missing: $RTC_RUNNER"
fi

if [ ! -d /sys/class/rtc ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: Linux RTC class is not exposed"
fi

rtc_capture_inventory "$RESULT_DIR/rtc_devices.tsv"
log_info "[RTC-DISCOVERY] usable=$RTC_USABLE_COUNT hctosys=$RTC_HCTOSYS_COUNT artifact=$RESULT_DIR/rtc_devices.tsv"

rtc_select_device "$RTC_DEVICE"
rtc_select_rc=$?
case "$rtc_select_rc" in
    0)
        log_info "[RTC-SELECTION] device=$SELECTED_RTC source=$SELECTED_RTC_SOURCE"
        ;;
    1)
        test_result_finish "FAIL" "$TESTNAME FAIL: explicit RTC path must resolve to a /dev/rtc* character device"
        ;;
    *)
        if [ "$RTC_DEVICE" != "auto" ]; then
            test_result_finish "SKIP" "$TESTNAME SKIP: requested RTC device is unavailable or unreadable: $RTC_DEVICE"
        elif [ "$RTC_USABLE_COUNT" -eq 0 ]; then
            test_result_finish "SKIP" "$TESTNAME SKIP: no readable RTC character device was discovered"
        else
            test_result_finish "SKIP" "$TESTNAME SKIP: RTC selection is ambiguous, choose one of $RTC_USABLE_COUNT devices with --device"
        fi
        ;;
esac

rtc_read_report="$RESULT_DIR/rtc_read.tsv"
rtc_read_log="$RESULT_DIR/rtc_read.log"
rtc_read_timeout=$((RTC_READ_DELAY + 10))
if run_with_timeout_log \
    "$rtc_read_timeout" \
    "$rtc_read_log" \
    python3 \
    "$RTC_RUNNER" \
    --mode read \
    --device "$SELECTED_RTC" \
    --read-delay "$RTC_READ_DELAY" \
    --report "$rtc_read_report"; then
    rtc_read_rc=0
else
    rtc_read_rc=$?
fi
log_file_with_label "RTC-READ" "$rtc_read_log" 20
rtc_record_helper_result "time-read and progression" "$rtc_read_rc" "$rtc_read_report"
case "$rtc_read_rc" in
    0)
        RTC_CORE_STATUS="PASS"
        ;;
    2)
        RTC_CORE_STATUS="SKIP"
        ;;
    *)
        RTC_CORE_STATUS="FAIL"
        ;;
esac

if [ "$RTC_ALARM_ENABLE" = "1" ]; then
    rtc_alarm_report="$RESULT_DIR/rtc_alarm.tsv"
    rtc_alarm_log="$RESULT_DIR/rtc_alarm.log"
    rtc_alarm_run_timeout=$((RTC_ALARM_DELAY + RTC_ALARM_TIMEOUT + 10))
    if run_with_timeout_log \
        "$rtc_alarm_run_timeout" \
        "$rtc_alarm_log" \
        python3 \
        "$RTC_RUNNER" \
        --mode alarm \
        --device "$SELECTED_RTC" \
        --alarm-delay "$RTC_ALARM_DELAY" \
        --alarm-timeout "$RTC_ALARM_TIMEOUT" \
        --report "$rtc_alarm_report"; then
        rtc_alarm_rc=0
    else
        rtc_alarm_rc=$?
    fi
    log_file_with_label "RTC-ALARM" "$rtc_alarm_log" 20
    rtc_record_helper_result "wake-alarm" "$rtc_alarm_rc" "$rtc_alarm_report"
else
    test_result_record "SKIP" "RTC wake-alarm validation is disabled by default, use --alarm-test to opt in"
fi

if [ "$RTC_TIME_SET_ENABLE" = "1" ]; then
    rtc_time_set_report="$RESULT_DIR/rtc_time_set.tsv"
    rtc_time_set_log="$RESULT_DIR/rtc_time_set.log"
    rtc_time_set_timeout=$((RTC_READ_DELAY + 10))
    if run_with_timeout_log \
        "$rtc_time_set_timeout" \
        "$rtc_time_set_log" \
        python3 \
        "$RTC_RUNNER" \
        --mode set-time \
        --device "$SELECTED_RTC" \
        --read-delay "$RTC_READ_DELAY" \
        --time-set-offset "$RTC_TIME_SET_OFFSET" \
        --report "$rtc_time_set_report"; then
        rtc_time_set_rc=0
    else
        rtc_time_set_rc=$?
    fi
    log_file_with_label "RTC-TIME-SET" "$rtc_time_set_log" 20
    rtc_record_helper_result "time-set and restoration" "$rtc_time_set_rc" "$rtc_time_set_report"
else
    test_result_record "SKIP" "RTC time-set validation is disabled by default, use --time-set-test --allow-write to opt in"
fi

export KERNEL_LOG_JOURNAL_FALLBACK=1
# Match RTC identifier segments such as pm8xxx_rtc_* and qcom_pmic_rtc_glink.
# Bound fault symbols without changing the existing ordinary-error selection.
rtc_fault_regex='([[:alnum:]_]+[-_])*rtc([-_][[:alnum:]_-]+|[0-9]*)'
scan_dmesg_errors \
    "$RESULT_DIR/kernel" \
    'rtc[-_0-9 ]|qpnp_rtc|pmic.*rtc|qcom.*rtc' \
    'registered as rtc[0-9]+|setting system clock|system clock set' \
    "(^|[^[:alnum:]_])($rtc_fault_regex)([^[:alnum:]_]|$)"
rtc_dmesg_rc=$?
if [ "${DMESG_ACCESS_STATUS:-unavailable}" != "available" ]; then
    test_result_record "SKIP" "Kernel log access is unavailable for RTC health validation, status=${DMESG_ACCESS_STATUS:-unknown} provider=${DMESG_ACCESS_PROVIDER:-none} rc=${DMESG_ACCESS_RC:-unknown} artifact=$RESULT_DIR/kernel/dmesg_access.log"
elif [ "$rtc_dmesg_rc" -eq 0 ]; then
    log_file_with_label "RTC-KERNEL-ERROR" "$RESULT_DIR/kernel/dmesg_errors.log" 25
    test_result_record "FAIL" "RTC-related kernel errors were detected, artifact=$RESULT_DIR/kernel/dmesg_errors.log"
else
    test_result_record "PASS" "No non-benign RTC-related kernel errors were found"
fi

if [ "$RTC_CORE_STATUS" = "SKIP" ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: direct RTC time validation was unavailable"
fi

test_result_finish
