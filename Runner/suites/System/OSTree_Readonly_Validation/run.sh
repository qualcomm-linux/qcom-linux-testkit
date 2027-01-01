#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1
. "$SCRIPT_DIR/../../../init_env" || exit 1
. "$TOOLS/functestlib.sh" || exit 1
. "$TOOLS/lib_ostree.sh" || exit 1

TEST_NAME="OSTree_Readonly_Validation"
RES_FILE="$SCRIPT_DIR/$TEST_NAME.res"
RESULTS_DIR="$SCRIPT_DIR/results"
test_result_init "$TEST_NAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup


usage() {
    cat <<USAGE
Usage: $0 [--help]
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in

        -h|--help)
            usage
            test_result_finish SKIP "usage requested, no test run"
            ;;
        *)
            usage
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done


log_info "Starting $TEST_NAME"
log_info "Host: $(uname -a 2>/dev/null)"
if ! mkdir -p "$RESULTS_DIR"; then
    test_result_finish FAIL "cannot create results directory $RESULTS_DIR"
fi
ostree_prereq_or_skip
# Seed the clock once before the first step, so the console timestamps are
# real time; durations and deadlines stay on the monotonic clock.
if ! ensure_reasonable_clock; then
    log_warn "system clock is still before 2020 after the RTC and build-time fallbacks: console timestamps are not wall-clock time"
fi
if ! wait_for_time_sync; then
    log_info "system clock not synchronized: it may still step at NTP sync, durations use get_monotonic_seconds/get_monotonic_ms"
fi
USR_DIR="${OSTREE_USR_DIR:-/usr}"
SYSROOT_DIR="${OSTREE_SYSROOT_DIR:-/sysroot}"
ETC_DIR="${OSTREE_ETC_DIR:-/etc}"
VAR_DIR="${OSTREE_VAR_DIR:-/var}"
PROBE=".testkit_ostree_probe.$$"
LC_ALL=C
export LC_ALL

# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=suite_cleanup
suite_cleanup() {
    rm -f "${USR_DIR:?}/bin/${PROBE:?}" "${ETC_DIR:?}/${PROBE:?}" "${VAR_DIR:?}/${PROBE:?}" 2>/dev/null
    return 0
}

check_ro_mount() {
    crm_dir="$1"
    crm_info=$(ostree_mount_options "$crm_dir")
    log_info "mount covering $crm_dir: $crm_info"
    # crm_info is empty or exactly "<mountpoint> <options> <fstype>".
    crm_mp="${crm_info%% *}"
    crm_rest="${crm_info#* }"
    crm_opts="${crm_rest%% *}"
    crm_type="${crm_rest#* }"
    if [ -z "$crm_mp" ]; then
        test_result_record FAIL "no mount entry covers $crm_dir in $OSTREE_MOUNTS_FILE"
        return 1
    fi
    if ostree_opts_have_ro "$crm_opts"; then
        test_result_record PASS "$crm_dir is on $crm_mp ($crm_type) mounted ro"
        return 0
    fi
    case "$crm_type" in
        composefs|erofs|squashfs)
            test_result_record PASS "$crm_dir is on a $crm_type mount, read-only by filesystem type"
            return 0
            ;;
    esac
    test_result_record FAIL "$crm_dir is on $crm_mp ($crm_type) with options '$crm_opts': no ro option and not a read-only filesystem type"
    return 1
}

check_write_fails() {
    cwf_file="$1"
    log_info "run: : >$cwf_file (expect EROFS)"
    if cwf_err=$(file_create_error "$cwf_file"); then
        suite_cleanup
        test_result_record FAIL "creating $cwf_file succeeded: the filesystem is writable"
        return 1
    fi
    log_info "create $cwf_file failed: $cwf_err"
    case "$cwf_err" in
        *"Read-only file system"*)
            test_result_record PASS "creating $cwf_file failed with EROFS"
            ;;
        *)
            test_result_record FAIL "creating $cwf_file failed but not with EROFS: '$cwf_err'"
            ;;
    esac
}

check_write_ok() {
    cwo_file="$1"
    log_info "run: : >$cwo_file (expect success)"
    if cwo_err=$(file_create_error "$cwo_file"); then
        suite_cleanup
        test_result_record PASS "$cwo_file can be created and removed"
    else
        test_result_record FAIL "creating $cwo_file failed: $cwo_err"
    fi
}

check_ro_mount "$USR_DIR"
if [ -d "$SYSROOT_DIR" ]; then
    # /sysroot is read-only only when the repo sets sysroot.readonly.
    CFG_OUT="$RESULTS_DIR/ostree_config_sysroot_readonly.txt"
    log_info "run: $OSTREE_BIN config --repo=$OSTREE_REPO_DIR get sysroot.readonly (timeout 30s)"
    run_with_bounded_timeout 30 "$OSTREE_BIN" config --repo="$OSTREE_REPO_DIR" get sysroot.readonly >"$CFG_OUT" 2>&1
    cfg_rc=$?
    log_file_with_label "OSTREE-CONFIG" "$CFG_OUT"
    sysroot_ro_cfg=""
    if [ "$cfg_rc" -eq 0 ]; then
        sysroot_ro_cfg=$(head -n 1 "$CFG_OUT" | tr -d ' \r')
    fi
    # An unset key exits non-zero ("does not have key"): that is sysroot.readonly off.
    log_info "ostree config exit=$cfg_rc timed_out=$BOUNDED_TIMEOUT_EXPIRED sysroot.readonly='$sysroot_ro_cfg'"
    if [ "$BOUNDED_TIMEOUT_EXPIRED" = 1 ]; then
        test_result_record FAIL "ostree config get sysroot.readonly exceeded its 30 s deadline"
    fi
    if [ "$sysroot_ro_cfg" = "true" ]; then
        check_ro_mount "$SYSROOT_DIR"
    else
        log_info "sysroot.readonly is not true: $SYSROOT_DIR mount state ($(ostree_mount_options "$SYSROOT_DIR")) is informational, no read-only check"
    fi
else
    log_info "$SYSROOT_DIR does not exist, sysroot mount check not applicable"
fi
check_write_fails "$USR_DIR/bin/$PROBE"
check_write_ok "$ETC_DIR/$PROBE"
check_write_ok "$VAR_DIR/$PROBE"

OSTREE_REAL=$(readlink -f "$OSTREE_BIN" 2>/dev/null)
log_info "ostree binary: $OSTREE_BIN -> $OSTREE_REAL"
# shellcheck disable=SC2012 # human-readable evidence only
ls -la "$OSTREE_BIN" "$OSTREE_REAL" 2>&1 | while IFS= read -r line; do log_info "ls: $line"; done
case "$OSTREE_REAL" in
    "$USR_DIR"/*)
        test_result_record PASS "ostree binary lives under $USR_DIR"
        ;;
    *)
        test_result_record FAIL "ostree binary $OSTREE_REAL is outside $USR_DIR"
        ;;
esac
if [ -w "$OSTREE_REAL" ]; then
    test_result_record FAIL "access(W_OK) reports $OSTREE_REAL writable"
else
    test_result_record PASS "access(W_OK) reports $OSTREE_REAL not writable"
fi
# Append, not create: file_create_error would truncate the binary.
log_info "run: : >>$OSTREE_REAL (expect EROFS)"
if bin_err=$( { : >>"$OSTREE_REAL"; } 2>&1 ); then
    test_result_record FAIL "opening $OSTREE_REAL for append succeeded"
else
    log_info "append open of $OSTREE_REAL failed: $bin_err"
    case "$bin_err" in
        *"Read-only file system"*)
            test_result_record PASS "opening $OSTREE_REAL for write failed with EROFS"
            ;;
        *)
            test_result_record FAIL "opening $OSTREE_REAL for write failed but not with EROFS: '$bin_err'"
            ;;
    esac
fi
test_result_finish
