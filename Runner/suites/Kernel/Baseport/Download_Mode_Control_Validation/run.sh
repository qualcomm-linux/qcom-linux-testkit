#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate runtime control of Qualcomm crash dump collection: the qcom_scm
# download_mode parameter accepts each mode and reads it back without a
# kernel error, rejects invalid values without a change, and the boot-time
# mode matches the kernel command line. The read-back is the kernel's cached
# value; the register state the firmware acts on cannot be read back. The
# original mode is restored, and the target is not reset.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_crashdump.sh"

TESTNAME="Download_Mode_Control_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

MODES="off,full,mini,full+mini"
ORIGINAL_MODE=""
MODE_FILE=""

usage() {
    cat <<EOF
Usage: $0 [--modes MODE[,MODE...]] [--help]

  --modes  Download modes to switch through before the original mode is
           restored: off, full, mini or full+mini (default $MODES). mini
           and full+mini are SKIPped, with the devicetree evidence, when the
           qcom,scm node declares no download-mode register or minidump
           SRAM.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --modes)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--modes needs a value"
            MODES=$2
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
for mode in $(printf '%s\n' "$MODES" | tr ',' ' '); do
    case "$mode" in
        off|full|mini|full+mini) ;;
        *) test_result_finish FAIL "--modes accepts off, full, mini and full+mini, got '$mode'" ;;
    esac
done

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr grep head cat dmesg; then
    test_result_finish SKIP "Image-provided utilities for download mode validation are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

# cleanup
# Restore the download mode found at start.
cleanup() {
    [ -n "$ORIGINAL_MODE" ] || return 0
    if crashdump_mode_set "$ORIGINAL_MODE" "$OUT_DIR" restore; then
        log_info "Restored download_mode=$ORIGINAL_MODE"
        ORIGINAL_MODE=""
        return 0
    fi
    log_fail "Could not restore download_mode=$ORIGINAL_MODE: $CRASHDUMP_REASON"
    return 1
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Download mode validation interrupted"' HUP INT TERM

if ! MODE_FILE=$(crashdump_param_file download_mode); then
    scm=$(kernel_config_state CONFIG_QCOM_SCM 2>/dev/null || printf 'unknown\n')
    test_result_finish SKIP "qcom_scm exposes no download_mode parameter at $CRASHDUMP_PARAM_DIR (CONFIG_QCOM_SCM=$scm), this target has no Qualcomm SCM crash dump control"
fi
if ! initial=$(crashdump_attr_read "$MODE_FILE"); then
    test_result_finish FAIL "$MODE_FILE is unreadable"
fi
printf 'download_mode=%s\n' "$initial" >"$OUT_DIR/download-mode-initial.txt"
case "$initial" in
    off|full|mini|full,mini)
        test_result_record PASS "download_mode reports '$initial'"
        ;;
    *)
        test_result_finish FAIL "download_mode reports '$initial', expected off, full, mini or full,mini"
        ;;
esac

if boot_mode=$(crashdump_mode_boot_default); then
    if [ "$boot_mode" = "$initial" ]; then
        test_result_record PASS "download_mode matches qcom_scm.download_mode on the kernel command line ($boot_mode)"
    else
        test_result_record FAIL "download_mode is '$initial' but the kernel command line requests $boot_mode; another component changed it or the request was not applied"
    fi
else
    log_info "The kernel command line does not set qcom_scm.download_mode, the boot mode comes from CONFIG_QCOM_SCM_DOWNLOAD_MODE_DEFAULT"
fi

crashdump_sdi_state >/dev/null
log_info "SDI: $CRASHDUMP_SDI_STATE ($CRASHDUMP_REASON)"

if crashdump_boot_errors "$OUT_DIR/download-mode-boot-errors.log"; then
    test_result_record FAIL "The kernel logged a download mode failure in this boot: $(head -n 1 "$OUT_DIR/download-mode-boot-errors.log")"
fi

if [ "$(id -u)" -ne 0 ]; then
    test_result_finish SKIP "Switching download_mode needs root, only the reported mode was checked"
fi

MINIDUMP=1
if crashdump_minidump_support; then
    log_info "Minidump modes apply: $CRASHDUMP_REASON"
else
    MINIDUMP=0
    MINIDUMP_EVIDENCE=$CRASHDUMP_REASON
    log_info "Minidump modes do not apply: $MINIDUMP_EVIDENCE"
fi

ORIGINAL_MODE=$initial
# The mode the parameter holds after the switches, for the invalid-value check.
LAST_MODE=$initial
for mode in $(printf '%s\n' "$MODES" | tr ',' ' '); do
    [ "$mode" = "full+mini" ] && mode="full,mini"
    if [ "$MINIDUMP" -eq 0 ] && { [ "$mode" = mini ] || [ "$mode" = full,mini ]; }; then
        test_result_record SKIP "download_mode=$mode not switched: the boot firmware minidump interface is not declared ($MINIDUMP_EVIDENCE); without qcom,dload-mode qcom_scm sends only on/off, so $mode would be applied as a full dump"
        continue
    fi
    crashdump_mode_set "$mode" "$OUT_DIR" "$mode"
    case $? in
        0) test_result_record PASS "download_mode parameter set to $mode and reads back without a kernel error (applied state not readable; SDI $CRASHDUMP_SDI_STATE)" ;;
        *) test_result_record FAIL "Switching crash dump collection to $mode failed: $CRASHDUMP_REASON" ;;
    esac
    LAST_MODE=$(crashdump_attr_read "$MODE_FILE" || printf 'unreadable\n')
done

# set_download_mode rejects a value that is neither a mode name nor a boolean.
mark=$(kernel_log_mark 2>/dev/null || printf '0\n')
if sysfs_attr_write "$MODE_FILE" invalid-mode "$OUT_DIR/download-mode-invalid.err"; then
    test_result_record FAIL "download_mode accepted the invalid value 'invalid-mode'"
else
    now=$(crashdump_attr_read "$MODE_FILE" || printf 'unreadable\n')
    if [ "$now" = "$LAST_MODE" ]; then
        test_result_record PASS "download_mode rejects an invalid value without a change ($(cat "$OUT_DIR/download-mode-invalid.err"))"
    else
        test_result_record FAIL "A rejected download_mode write changed the mode from $LAST_MODE to $now"
    fi
fi
kernel_log_since "$mark" "$OUT_DIR/download-mode-invalid.log" 2>/dev/null || true

if MINI_FILE=$(crashdump_param_file minidump_dest); then
    dest=$(crashdump_attr_read "$MINI_FILE" || printf 'unreadable\n')
    case "$dest" in
        usb|storage)
            if sysfs_attr_write "$MINI_FILE" invalid-dest "$OUT_DIR/minidump-dest-invalid.err"; then
                test_result_record FAIL "minidump_dest accepted the invalid value 'invalid-dest'"
            elif [ "$(crashdump_attr_read "$MINI_FILE" || true)" != "$dest" ]; then
                test_result_record FAIL "A rejected minidump_dest write changed it from $dest"
            else
                test_result_record PASS "minidump_dest reports $dest and rejects an invalid destination"
            fi
            ;;
        *)
            test_result_record FAIL "minidump_dest reports '$dest', expected usb or storage"
            ;;
    esac
else
    log_info "qcom_scm has no minidump_dest parameter, the minidump destination was not checked"
fi

test_result_finish
