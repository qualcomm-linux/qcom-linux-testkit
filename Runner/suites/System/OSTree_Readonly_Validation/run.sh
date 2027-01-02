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
    IFS=' ' read -r crm_mp crm_opts crm_type <<EOF
$crm_info
EOF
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
    cwf_err=$( { : >"$cwf_file"; } 2>&1 )
    cwf_rc=$?
    if [ "$cwf_rc" -eq 0 ]; then
        suite_cleanup
        test_result_record FAIL "creating $cwf_file succeeded: the filesystem is writable"
        return 1
    fi
    log_info "create $cwf_file failed rc=$cwf_rc: $cwf_err"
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
    if cwo_err=$( { : >"$cwo_file"; } 2>&1 ); then
        suite_cleanup
        test_result_record PASS "$cwo_file can be created and removed"
    else
        test_result_record FAIL "creating $cwo_file failed: $cwo_err"
    fi
}

check_ro_mount "$USR_DIR"
if [ -d "$SYSROOT_DIR" ]; then
    # /sysroot is read-only only when the repo sets sysroot.readonly.
    sysroot_ro_cfg=$("$OSTREE_BIN" config get sysroot.readonly 2>/dev/null | tr -d ' \r')
    log_info "ostree config sysroot.readonly='$sysroot_ro_cfg'"
    if [ "$sysroot_ro_cfg" = "true" ]; then
        check_ro_mount "$SYSROOT_DIR"
    else
        log_info "sysroot.readonly is not enabled: $SYSROOT_DIR mount state ($(ostree_mount_options "$SYSROOT_DIR")) is informational"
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
