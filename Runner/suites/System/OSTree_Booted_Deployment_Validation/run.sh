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
# Seed the clock once before the first step, so the console timestamps are
# real time; durations and deadlines stay on the monotonic clock.
if ! ensure_reasonable_clock; then
    log_warn "system clock is still before 2020 after the RTC and build-time fallbacks: console timestamps are not wall-clock time"
fi
if ! wait_for_time_sync; then
    log_info "system clock not synchronized: it may still step at NTP sync, durations use get_monotonic_seconds/get_monotonic_ms"
fi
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
# The last component is the tree boot serial, not the deployment serial.
RESOLVED=""
RES_LINK=""
for cand in "$KARG" "$OSTREE_SYSROOT_DIR$KARG"; do
    if [ -L "$cand" ] || [ -e "$cand" ]; then
        log_info "ostree= link: $(ls -ld "$cand" 2>&1)"
    fi
    if RESOLVED=$(readlink -f "$cand" 2>/dev/null) && [ -d "$RESOLVED" ]; then
        log_info "resolved $cand -> $RESOLVED"
        RES_LINK="$cand"
        break
    fi
    RESOLVED=""
done
RES_ID="${RESOLVED##*/}"
ARG_DIR="${KARG%/*}"
ARG_DIR="${ARG_DIR%/*}"
ARG_OS="${ARG_DIR##*/}"
ARG_BV=$(ostree_karg_bootversion "$KARG")
ostree_current_bootversion
log_info "ostree= os=$ARG_OS boot version=${ARG_BV:-unparsed} deployment=${RES_ID:-unresolved}; booted per status: $OSTREE_BOOTED_OS $OSTREE_BOOTED_ID"
log_info "current boot version: ${OSTREE_CUR_BOOTVERSION:-invalid} ($OSTREE_LOADER_EVIDENCE)"
for bootdir in /ostree/boot.* "$OSTREE_SYSROOT_DIR"/ostree/boot.*; do
    if [ -e "$bootdir" ] || [ -L "$bootdir" ]; then
        log_info "bootlinks: $(ls -ld "$bootdir" 2>&1)"
    fi
done
if [ -n "$RESOLVED" ] && [ "$RES_ID" = "$OSTREE_BOOTED_ID" ]; then
    test_result_record PASS "ostree= resolves to the booted deployment $OSTREE_BOOTED_ID"
    test_result_finish
fi
if [ -z "$ARG_BV" ]; then
    if [ -n "$RESOLVED" ]; then
        test_result_finish FAIL "ostree= $KARG is not of the form /ostree/boot.N/<os>/<bootcsum>/<serial> and resolves to $RES_ID, not the booted $OSTREE_BOOTED_ID"
    fi
    test_result_finish FAIL "ostree= $KARG is not of the form /ostree/boot.N/<os>/<bootcsum>/<serial> and does not resolve"
fi
if [ -z "$OSTREE_CUR_BOOTVERSION" ]; then
    test_result_finish FAIL "the current boot version cannot be read ($OSTREE_LOADER_EVIDENCE; ostree accepts only loader.0 or loader.1), so ostree= $KARG cannot be judged"
fi
# A deploy or undeploy without a reboot that changes the number of deployments
# or their boot configuration writes the other boot version and removes
# ostree/boot.<old> (ostree-sysroot-deploy.c requires_new_bootversion,
# ostree-sysroot-cleanup.c cleanup_other_bootversions); a second such write
# returns to this boot version with a rebuilt link farm. One that keeps both
# only swaps the subbootversion links. Either way serials are reassigned by
# position among the deployments with the same kernel (assign_bootserials),
# so the ostree= serial can name another deployment or none, while the booted
# deployment, which cannot be removed, keeps a bootlink in the same directory.
if [ "$ARG_BV" = "$OSTREE_CUR_BOOTVERSION" ]; then
    if [ -n "$RESOLVED" ]; then
        if ! ostree_status_lists_deployment "$STATUS_OUT" "$RES_ID"; then
            test_result_finish FAIL "ostree= resolves to deployment $RES_ID, which admin status does not list as a deployment (booted: $OSTREE_BOOTED_ID)"
        fi
        LINK_DIR="${RES_LINK%/*}"
        KARG_STATE="resolves to $RES_ID"
        NOW_NAMES="now names $RES_ID"
    else
        LINK_DIR="${KARG%/*}"
        if [ ! -d "$LINK_DIR" ] && [ -d "$OSTREE_SYSROOT_DIR$LINK_DIR" ]; then
            LINK_DIR="$OSTREE_SYSROOT_DIR$LINK_DIR"
        fi
        KARG_STATE="does not resolve"
        NOW_NAMES="no longer exists"
    fi
    if ! ostree_find_bootlink "$LINK_DIR" "$OSTREE_BOOTED_ID"; then
        test_result_finish FAIL "ostree= $KARG $KARG_STATE at the current boot version $ARG_BV ($OSTREE_LOADER_EVIDENCE), and no bootlink under $LINK_DIR resolves to the booted deployment $OSTREE_BOOTED_ID"
    fi
    REWRITE="the boot version $ARG_BV is current but the bootlink serials were reassigned since boot: ostree= serial ${KARG##*/} $NOW_NAMES, the booted deployment has serial ${OSTREE_BOOTLINK_MATCH##*/}"
else
    REWRITE="ostree= names boot version $ARG_BV, the current one is $OSTREE_CUR_BOOTVERSION: the bootlinks were rewritten since boot"
fi
log_warn "ostree= no longer names the booted deployment: $REWRITE; only the os name is compared"
if [ "$ARG_OS" != "$OSTREE_BOOTED_OS" ]; then
    test_result_finish FAIL "ostree= names os=$ARG_OS but admin status booted os=$OSTREE_BOOTED_OS ($REWRITE)"
fi
test_result_record PASS "ostree= os name $ARG_OS matches the booted deployment ($REWRITE)"
test_result_finish
