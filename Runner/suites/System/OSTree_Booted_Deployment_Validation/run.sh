#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1
. "$SCRIPT_DIR/../../../init_env" || exit 1
. "$TOOLS/functestlib.sh" || exit 1
. "$TOOLS/lib_ostree.sh" || exit 1

TEST_NAME="OSTree_Booted_Deployment_Validation"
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
STATUS_OUT="$RESULTS_DIR/ostree_admin_status.txt"
ostree_run_status "$STATUS_OUT" 30
if [ "$OSTREE_TIMED_OUT" -eq 1 ]; then
    test_result_finish FAIL "ostree admin status exceeded its 30 s deadline"
fi
if [ "$OSTREE_RC" -ne 0 ]; then
    test_result_finish FAIL "ostree admin status exited $OSTREE_RC on a booted OSTree system (expected 0)"
fi
test_result_record PASS "ostree admin status exited 0"
ostree_parse_status "$STATUS_OUT"
if [ "$OSTREE_BOOTED_COUNT" -ne 1 ]; then
    test_result_finish FAIL "ostree admin status lists $OSTREE_BOOTED_COUNT booted ('*') deployments, expected exactly 1"
fi
test_result_record PASS "exactly one booted deployment: $OSTREE_BOOTED_OS $OSTREE_BOOTED_ID"
case "$OSTREE_BOOTED_CSUM" in
    ''|*[!0-9a-f]*) test_result_finish FAIL "booted checksum '$OSTREE_BOOTED_CSUM' is not lowercase hex (id '$OSTREE_BOOTED_ID')" ;;
esac
if [ "${#OSTREE_BOOTED_CSUM}" -ne 64 ]; then
    test_result_finish FAIL "booted checksum '$OSTREE_BOOTED_CSUM' has ${#OSTREE_BOOTED_CSUM} characters, expected 64"
fi
case "$OSTREE_BOOTED_SERIAL" in
    ''|*[!0-9]*) test_result_finish FAIL "booted serial '$OSTREE_BOOTED_SERIAL' is not numeric (id '$OSTREE_BOOTED_ID')" ;;
esac
test_result_record PASS "booted id has the checksum.serial form"

KARG=$(ostree_karg_path)
log_info "kernel command line: $(cat "$OSTREE_CMDLINE_FILE" 2>/dev/null)"
if [ -z "$KARG" ]; then
    test_result_finish FAIL "no ostree= argument on $OSTREE_CMDLINE_FILE of an OSTree-booted system"
fi
KARG="${KARG%/}"
log_info "ostree= argument: $KARG"
# ostree=/ostree/boot.N/<os>/<bootcsum>/<serial> is a symlink to
# /sysroot/ostree/deploy/<os>/deploy/<checksum>.<serial> (ostree-prepare-root).
RESOLVED=""
for cand in "$KARG" "/sysroot$KARG"; do
    if RESOLVED=$(readlink -f "$cand" 2>/dev/null) && [ -d "$RESOLVED" ]; then
        log_info "resolved $cand -> $RESOLVED"
        break
    fi
    RESOLVED=""
done
if [ -n "$RESOLVED" ]; then
    RES_ID="${RESOLVED##*/}"
    log_info "ostree= deployment id: $RES_ID, booted per status: $OSTREE_BOOTED_ID"
    if [ "$RES_ID" != "$OSTREE_BOOTED_ID" ]; then
        test_result_finish FAIL "ostree= resolves to deployment $RES_ID but admin status marks $OSTREE_BOOTED_ID as booted"
    fi
    test_result_record PASS "ostree= resolves to the booted deployment $OSTREE_BOOTED_ID"
else
    # The last ostree= component is the tree boot serial, not the deployment
    # serial, so only the os name can be compared. The bootlinks under
    # /ostree/boot.N are rewritten by a deploy or undeploy without a reboot:
    # that is the only healthy reason for ostree= not to resolve.
    ARG_DIR="${KARG%/*}"
    ARG_DIR="${ARG_DIR%/*}"
    ARG_OS="${ARG_DIR##*/}"
    log_warn "ostree= path $KARG does not resolve on this system"
    for bootdir in /ostree/boot.* /sysroot/ostree/boot.*; do
        [ -e "$bootdir" ] && log_info "bootlinks: $(ls -ld "$bootdir" 2>&1)"
    done
    if ! grep -Eq '\((pending|staged)\)' "$STATUS_OUT"; then
        test_result_finish FAIL "ostree= $KARG does not resolve and admin status lists no pending or staged deployment, so nothing rewrote the bootlinks since boot"
    fi
    if [ "$ARG_OS" != "$OSTREE_BOOTED_OS" ]; then
        test_result_finish FAIL "ostree= names os=$ARG_OS but admin status booted os=$OSTREE_BOOTED_OS"
    fi
    test_result_record PASS "ostree= os name matches the booted deployment (bootlinks rewritten since boot by a pending or staged deployment)"
fi
test_result_finish
