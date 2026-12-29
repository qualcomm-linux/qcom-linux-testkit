#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    CDPATH='' cd "$(dirname "$0")" && pwd -P
)" || exit 1

INIT_ENV=""
SEARCH="$SCRIPT_DIR"
while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH") || exit 1
done

if [ -z "$INIT_ENV" ]; then
    printf '[ERROR] Could not find init_env (starting at %s)\n' "$SCRIPT_DIR" >&2
    exit 1
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV" || exit 1
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV" || exit 1
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh" || exit 1

TESTNAME="CheckBusyBoxUtilitiesFunctionality"
RES_FILE="$PWD/${TESTNAME}.res"
LAVA_CASE_ID="$TESTNAME"
KERNEL_REGEX="busybox|busybox.nosuid"

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

RUN_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Could not create a unique diagnostics directory"

capture_kernel_diagnostics() {
    scan_dmesg_errors "$RUN_DIR/kernel" "$KERNEL_REGEX" "" || true
    if [ "${DMESG_ACCESS_STATUS:-unavailable}" != "available" ]; then
        log_warn "Kernel-log diagnostics unavailable (status=${DMESG_ACCESS_STATUS:-unavailable}); see $RUN_DIR/kernel/dmesg_access.log"
    fi
}

TMP_FILE=""
cleanup_temp_file() {
    if [ -n "${TMP_FILE:-}" ] &&
       { [ -e "$TMP_FILE" ] || [ -L "$TMP_FILE" ]; }; then
        if [ -n "${BUSYBOX_PATH:-}" ]; then
            if [ -n "${RM_PATH:-}" ]; then
                "$RM_PATH" -f "$TMP_FILE" >/dev/null 2>&1 ||
                    log_warn "Could not remove test-owned temporary file: $TMP_FILE"
            else
                "$BUSYBOX_PATH" rm -f "$TMP_FILE" >/dev/null 2>&1 ||
                    log_warn "Could not remove test-owned temporary file: $TMP_FILE"
            fi
        else
            rm -f "$TMP_FILE" >/dev/null 2>&1 ||
                log_warn "Could not remove test-owned temporary file: $TMP_FILE"
        fi
    fi
    TMP_FILE=""
}

fail_test() {
    cleanup_temp_file
    capture_kernel_diagnostics
    test_result_finish FAIL "$1"
}

runner_test_cleanup() {
    runner_test_exit_status=$?
    cleanup_temp_file
    (exit "$runner_test_exit_status")
    runner_bounded_timeout_cleanup
}

trap 'runner_test_cleanup' EXIT
trap 'cleanup_temp_file; exit 129' HUP
trap 'cleanup_temp_file; exit 130' INT
trap 'cleanup_temp_file; exit 143' TERM

find_busybox_applet() {
    applet_name="$1"
    APPLET_PATH=""

    command -v readlink >/dev/null 2>&1 || return 1

    for candidate in "/bin/$applet_name" "/usr/bin/$applet_name"; do
        [ -L "$candidate" ] || continue
        link_target=$(readlink "$candidate" 2>/dev/null) || continue
        target_name=${link_target##*/}

        case "$target_name" in
            busybox|busybox.nosuid|busybox.*)
                if [ -f "$candidate" ] && [ -x "$candidate" ]; then
                    APPLET_PATH="$candidate"
                    return 0
                fi
                ;;
        esac
    done

    # Some images place applet links outside /bin and /usr/bin. Check the
    # target's PATH as well, but only accept links that resolve to BusyBox.
    candidate=$(command -v "$applet_name" 2>/dev/null) || candidate=""
    if [ -n "$candidate" ] && [ -L "$candidate" ]; then
        link_target=$(readlink "$candidate" 2>/dev/null) || link_target=""
        target_name=${link_target##*/}
        case "$target_name" in
            busybox|busybox.nosuid|busybox.*)
                if [ -f "$candidate" ] && [ -x "$candidate" ]; then
                    APPLET_PATH="$candidate"
                    return 0
                fi
                ;;
        esac
    fi
    return 1
}

find_busybox_binary() {
    BUSYBOX_PATH=""
    BUSYBOX_CANDIDATE_FOUND=0

    for candidate in /bin/busybox /usr/bin/busybox /bin/busybox.nosuid /usr/bin/busybox.nosuid; do
        if [ ! -f "$candidate" ] || [ ! -x "$candidate" ]; then
            continue
        fi
        BUSYBOX_CANDIDATE_FOUND=1
        candidate_help=$("$candidate" --help 2>&1) || :
        case "$candidate_help" in
        *BusyBox*)
            BUSYBOX_PATH="$candidate"
            return 0
            ;;
        esac
    done

    candidate=$(command -v busybox 2>/dev/null) || candidate=""
    if [ -n "$candidate" ] && [ -f "$candidate" ] && [ -x "$candidate" ]; then
        BUSYBOX_CANDIDATE_FOUND=1
        candidate_help=$("$candidate" --help 2>&1) || :
        case "$candidate_help" in
        *BusyBox*)
            BUSYBOX_PATH="$candidate"
            return 0
            ;;
        esac
    fi
    return 1
}

run_busybox_utility() {
    rbbu_name="$1"
    rbbu_path="$2"
    shift 2

    if [ -n "$rbbu_path" ]; then
        "$rbbu_path" "$@"
    else
        "$BUSYBOX_PATH" "$rbbu_name" "$@"
    fi
}

run_grep() {
    if [ -n "${GREP_PATH:-}" ]; then
        "$GREP_PATH" "$@"
    else
        "$BUSYBOX_PATH" grep "$@"
    fi
}

log_info "Starting $TESTNAME"
log_info "Checking BusyBox applet behavior on the DUT"

find_busybox_binary
BUSYBOX_SEARCH_STATUS=$?
if [ "$BUSYBOX_SEARCH_STATUS" -ne 0 ]; then
    if [ "$BUSYBOX_CANDIDATE_FOUND" -eq 1 ]; then
        fail_test "An executable candidate was found but did not identify itself as BusyBox"
    fi
    case "${REQUIRE_BUSYBOX:-false}" in
        1|true|TRUE|yes|YES)
            fail_test "BusyBox is required by this plan but no executable binary was found"
            ;;
        *)
            test_result_finish SKIP "BusyBox is not installed on this DUT; set REQUIRE_BUSYBOX=true when this plan requires BusyBox"
            ;;
    esac
fi
log_info "Using BusyBox binary at $BUSYBOX_PATH"

GREP_PATH=$(command -v grep 2>/dev/null) || GREP_PATH=""
if [ -z "$GREP_PATH" ] && ! printf '%s\n' BusyBox | "$BUSYBOX_PATH" grep -Fq BusyBox; then
    fail_test "Neither a grep command nor the BusyBox grep applet is available"
fi

PING_APPLET_AVAILABLE=1
for utility in rm date uname ping echo; do
    if ! find_busybox_applet "$utility"; then
        if ! "$BUSYBOX_PATH" --list 2>/dev/null | run_grep -Fxq "$utility"; then
            if [ "$utility" = ping ]; then
                case "${REQUIRE_BUSYBOX_PING:-false}" in
                    1|true|TRUE|yes|YES)
                        fail_test "BusyBox ping is required by this plan but is not provided by this image"
                        ;;
                    *)
                        PING_APPLET_AVAILABLE=0
                        APPLET_PATH=""
                        log_info "BusyBox ping is not provided by this image; the ping subcheck will be skipped"
                        ;;
                esac
            else
                fail_test "BusyBox applet $utility is neither linked in the target PATH nor available in the BusyBox binary"
            fi
        else
            APPLET_PATH=""
            log_info "No applet link for $utility; will invoke it through the BusyBox multi-call binary"
        fi
    else
        log_info "Found BusyBox applet link for $utility at $APPLET_PATH"
    fi
    case "$utility" in
        rm) RM_PATH="$APPLET_PATH" ;;
        date) DATE_PATH="$APPLET_PATH" ;;
        uname) UNAME_PATH="$APPLET_PATH" ;;
        ping) PING_PATH="$APPLET_PATH" ;;
        echo) ECHO_PATH="$APPLET_PATH" ;;
    esac
done

DATE_LOG="$RUN_DIR/date.log"
if ! run_busybox_utility date "$DATE_PATH" > "$DATE_LOG" 2>&1; then
    log_file_with_label_escaped BUSYBOX-DATE "$DATE_LOG"
    fail_test "BusyBox date exited unsuccessfully"
fi
if [ ! -s "$DATE_LOG" ]; then
    fail_test "BusyBox date returned no output"
fi
log_file_with_label_escaped BUSYBOX-DATE "$DATE_LOG"

UNAME_LOG="$RUN_DIR/uname.log"
if ! run_busybox_utility uname "$UNAME_PATH" -s > "$UNAME_LOG" 2>&1; then
    log_file_with_label_escaped BUSYBOX-UNAME "$UNAME_LOG"
    fail_test "BusyBox uname -s exited unsuccessfully"
fi
if ! run_grep -Eq '^Linux$' "$UNAME_LOG"; then
    log_file_with_label_escaped BUSYBOX-UNAME "$UNAME_LOG"
    fail_test "BusyBox uname -s did not report Linux"
fi
log_file_with_label_escaped BUSYBOX-UNAME "$UNAME_LOG"

ECHO_VALUE="busybox-echo-check"
ECHO_LOG="$RUN_DIR/echo.log"
if ! run_busybox_utility echo "$ECHO_PATH" "$ECHO_VALUE" > "$ECHO_LOG" 2>&1; then
    log_file_with_label_escaped BUSYBOX-ECHO "$ECHO_LOG"
    fail_test "BusyBox echo exited unsuccessfully"
fi
if ! run_grep -Fqx "$ECHO_VALUE" "$ECHO_LOG"; then
    log_file_with_label_escaped BUSYBOX-ECHO "$ECHO_LOG"
    fail_test "BusyBox echo returned unexpected output"
fi
log_file_with_label_escaped BUSYBOX-ECHO "$ECHO_LOG"

TMP_FILE="$RUN_DIR/rm-test.temporary"
if ! (set -C; : > "$TMP_FILE") 2>/dev/null; then
    fail_test "Could not create the temporary file for the BusyBox rm test"
fi
if ! printf '%s\n' "temporary file for BusyBox rm test" > "$TMP_FILE"; then
    fail_test "Could not write the temporary file for the BusyBox rm test"
fi
if ! run_busybox_utility rm "$RM_PATH" -f "$TMP_FILE"; then
    fail_test "BusyBox rm exited unsuccessfully"
fi
if [ -e "$TMP_FILE" ] || [ -L "$TMP_FILE" ]; then
    fail_test "BusyBox rm returned success but did not remove its temporary file"
fi
TMP_FILE=""
log_info "BusyBox rm removed its temporary file"

PING_LOG="$RUN_DIR/ping.log"
if [ "$PING_APPLET_AVAILABLE" -eq 1 ]; then
    BOUNDED_TIMEOUT_EXPIRED=0
    if [ -n "$PING_PATH" ]; then
        run_with_bounded_timeout 5 "$PING_PATH" -c 1 127.0.0.1 > "$PING_LOG" 2>&1
    else
        run_with_bounded_timeout 5 "$BUSYBOX_PATH" ping -c 1 127.0.0.1 > "$PING_LOG" 2>&1
    fi
    PING_STATUS=$?
    PING_TIMED_OUT=${BOUNDED_TIMEOUT_EXPIRED:-0}
    log_file_with_label_escaped BUSYBOX-PING "$PING_LOG"
    if [ "$PING_TIMED_OUT" -eq 1 ]; then
        fail_test "BusyBox ping to loopback exceeded its 5-second deadline"
    fi
    if [ "$PING_STATUS" -ne 0 ]; then
        fail_test "BusyBox ping to loopback failed (status=$PING_STATUS)"
    fi
    PASS_MESSAGE="BusyBox rm, date, uname, ping, and echo behavior passed"
else
    PASS_MESSAGE="BusyBox rm, date, uname, and echo behavior passed; ping subcheck skipped because the target image does not provide the BusyBox ping applet"
fi

capture_kernel_diagnostics
test_result_record PASS "$PASS_MESSAGE"
test_result_finish
