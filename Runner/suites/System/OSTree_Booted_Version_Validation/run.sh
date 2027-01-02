#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1
. "$SCRIPT_DIR/../../../init_env" || exit 1
. "$TOOLS/functestlib.sh" || exit 1
. "$TOOLS/lib_ostree.sh" || exit 1

TEST_NAME="OSTree_Booted_Version_Validation"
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
VID=$(ostree_os_release_field VERSION_ID)
VFULL=$(ostree_os_release_field VERSION)
log_info "os-release: VERSION_ID='$VID' VERSION='$VFULL' (file $OSTREE_OS_RELEASE)"
REPO_ARG=""
if [ -d "$OSTREE_REPO_DIR" ]; then
    REPO_ARG="--repo=$OSTREE_REPO_DIR"
fi
META=""
SHOW_OUT="$RESULTS_DIR/ostree_show_version.txt"
log_info "run: $OSTREE_BIN ${REPO_ARG:+$REPO_ARG }show --print-metadata-key=version $OSTREE_BOOTED_CSUM (timeout 30s)"
# shellcheck disable=SC2086 # REPO_ARG is empty or one word
run_with_bounded_timeout 30 "$OSTREE_BIN" $REPO_ARG show --print-metadata-key=version "$OSTREE_BOOTED_CSUM" >"$SHOW_OUT" 2>&1
SHOW_RC=$?
if [ "$SHOW_RC" -eq 0 ]; then
    META=$(head -n 1 "$SHOW_OUT" | sed "s/^[\"']//; s/[\"']\$//")
    log_info "ostree show version metadata of $OSTREE_BOOTED_CSUM: '$META'"
elif [ "$BOUNDED_TIMEOUT_EXPIRED" -ne 1 ] && grep -q 'No such metadata key' "$SHOW_OUT" 2>/dev/null; then
    # ostree show exits non-zero when the commit was read and has no such key.
    log_file_with_label "OSTREE-SHOW" "$SHOW_OUT"
    if [ -n "$OSTREE_BOOTED_VERSION" ]; then
        # admin status reads the same commit's version key.
        test_result_finish FAIL "admin status shows version '$OSTREE_BOOTED_VERSION' but ostree show finds no version key in $OSTREE_BOOTED_CSUM"
    fi
    log_info "ostree show exit=$SHOW_RC: commit $OSTREE_BOOTED_CSUM was read and carries no version metadata key"
else
    # The booted commit is in the local repo by construction, so ostree show
    # must read it; without it the metadata cross-check cannot run.
    log_file_with_label "OSTREE-SHOW" "$SHOW_OUT"
    test_result_finish FAIL "ostree show --print-metadata-key=version $OSTREE_BOOTED_CSUM exit=$SHOW_RC timed_out=$BOUNDED_TIMEOUT_EXPIRED: the booted commit's metadata cannot be read, first line: '$(head -n 1 "$SHOW_OUT" 2>/dev/null)'"
fi
SHOWN="$OSTREE_BOOTED_VERSION"
if [ -z "$SHOWN" ]; then
    SHOWN="$META"
fi
if [ -z "$SHOWN" ]; then
    # SOTA images always stamp it: meta-updater commits with
    # --add-metadata-string=version="${OSTREE_COMMIT_VERSION}", which defaults to DISTRO_VERSION.
    log_file_with_label "OSTREE-ADMIN-STATUS" "$STATUS_OUT"
    log_file_with_label "OSTREE-SHOW" "$SHOW_OUT"
    test_result_finish FAIL "booted commit $OSTREE_BOOTED_CSUM has no version metadata (no Version in admin status, none from ostree show); SOTA images stamp version=OSTREE_COMMIT_VERSION (DISTRO_VERSION)"
fi
if [ -z "$VID" ] && [ -z "$VFULL" ]; then
    test_result_finish FAIL "$OSTREE_OS_RELEASE has neither VERSION_ID nor VERSION to compare with '$SHOWN'"
fi
if [ "$SHOWN" != "$VID" ] && [ "$SHOWN" != "$VFULL" ]; then
    test_result_finish FAIL "booted deployment version '$SHOWN' equals neither os-release VERSION_ID '$VID' nor VERSION '$VFULL'"
fi
test_result_record PASS "booted deployment version '$SHOWN' matches os-release"
if [ -n "$OSTREE_BOOTED_VERSION" ] && [ -n "$META" ] && [ "$OSTREE_BOOTED_VERSION" != "$META" ]; then
    test_result_finish FAIL "admin status version '$OSTREE_BOOTED_VERSION' differs from ostree show metadata '$META' for $OSTREE_BOOTED_CSUM"
fi
test_result_finish
