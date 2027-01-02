#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Pull the published OSTree commit of this build into a scratch repository
# below the test directory (ostree pull-local --untrusted, which verifies
# every object checksum while importing), fsck it, and check that its ref,
# commit checksum and version equal what the bundle itself records. Nothing
# outside the test directory is modified.

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1
. "$SCRIPT_DIR/../../../init_env" || exit 1
. "$TOOLS/functestlib.sh" || exit 1
. "$TOOLS/lib_ostree.sh" || exit 1

TEST_NAME="OSTree_Commit_Pull_Local"
RES_FILE="$SCRIPT_DIR/$TEST_NAME.res"
RESULTS_DIR="$SCRIPT_DIR/results"
BUNDLE=""
REF=""
WORK_BASE="$SCRIPT_DIR/work"
WORK_DIR=""
TIMEOUT_S=900
KEEP_WORK=0
test_result_init "$TEST_NAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup
# Sub-second polls, so short ostree steps are not padded to whole seconds.
export BOUNDED_TIMEOUT_POLL_INTERVAL=0.1

usage() {
    cat <<USAGE
Usage: $0 --bundle FILE [--ref NAME] [--work-dir DIR] [--timeout S] [--keep-work 0|1]
  --bundle    <image>-<machine>.rootfs.ostreecommit.tar.zst of the same build
              (the LAVA controller stages it and passes its path)
  --ref       ref to pull when the bundle holds several (default: its only ref)
  --work-dir  where to create the private scratch directory, which is
              removed at exit (default $WORK_BASE)
  --timeout   deadline in seconds for each extract, pull and fsck step (default $TIMEOUT_S)
  --keep-work 1 keeps the scratch directory for inspection (default $KEEP_WORK)
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --bundle|--ref|--work-dir|--timeout|--keep-work)
            if [ $# -lt 2 ]; then
                usage
                test_result_finish FAIL "$1 needs a value"
            fi
            case "$1" in
                --bundle) BUNDLE=$2 ;;
                --ref) REF=$2 ;;
                --work-dir) WORK_BASE=$2 ;;
                --timeout) TIMEOUT_S=$2 ;;
                --keep-work) KEEP_WORK=$2 ;;
            esac
            shift 2
            ;;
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

case "$TIMEOUT_S" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--timeout must be a positive integer, got '$TIMEOUT_S'" ;;
esac
case "$KEEP_WORK" in
    0|1) ;;
    *) test_result_finish FAIL "--keep-work must be 0 or 1, got '$KEEP_WORK'" ;;
esac

cleanup() {
    [ -n "$WORK_DIR" ] || return 0
    if [ "$KEEP_WORK" -eq 1 ]; then
        log_info "keeping scratch directory $WORK_DIR"
        return 0
    fi
    rm -rf "$WORK_DIR"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup

log_info "Starting $TEST_NAME"
log_info "Host: $(uname -a 2>/dev/null)"
log_info "bundle=$BUNDLE ref=${REF:-<only ref>} work_dir=$WORK_BASE timeout=${TIMEOUT_S}s"
if ! mkdir -p "$RESULTS_DIR"; then
    test_result_finish FAIL "cannot create results directory $RESULTS_DIR"
fi
OSTREE_BIN=$(command -v "$OSTREE_CMD" 2>/dev/null) || OSTREE_BIN=""
if [ -z "$OSTREE_BIN" ]; then
    test_result_finish SKIP "ostree is not installed: only OSTree (sota) images ship it (meta-updater classes/sota.bbclass IMAGE_INSTALL:append:sota)"
fi
BOOTED=0
[ -e "$OSTREE_BOOTED_FILE" ] && BOOTED=1
log_info "ostree binary: $OSTREE_BIN, OSTree-booted: $BOOTED"
# Durations below use the monotonic clock; seed a sane wall clock and give
# time sync a bounded chance first, so an NTP step cannot land mid-pull.
ensure_reasonable_clock || log_warn "system clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_warn "system clock is not synchronized yet; durations stay monotonic"
[ -n "$BUNDLE" ] || usage
# Only the private directory is removed at exit, never the --work-dir itself.
if ! mkdir -p "$WORK_BASE" || ! WORK_DIR=$(mktemp -d "$WORK_BASE/ostree-pull.XXXXXX"); then
    WORK_DIR=""
    test_result_finish FAIL "cannot create a scratch directory below $WORK_BASE"
fi
SRC="$WORK_DIR/bundle"
DST="$WORK_DIR/scratch"
# The unpacked bundle and the scratch repository each hold about the content size, plus 64 MiB.
ostree_bundle_open "$BUNDLE" "$SRC" "$WORK_DIR" 65536 "$TIMEOUT_S" "$RESULTS_DIR/extract.log" "$REF"
case $? in
    0) ;;
    2)
        if [ "$BOOTED" -eq 1 ]; then
            test_result_finish FAIL "$OSTREE_BUNDLE_REASON on an OSTree image, which ships zstd with BUILD_OSTREE_REPO_TARBALL (sota.bbclass)"
        fi
        test_result_finish SKIP "$OSTREE_BUNDLE_REASON: this image is not an OSTree (sota) image"
        ;;
    *) test_result_finish FAIL "$OSTREE_BUNDLE_REASON" ;;
esac
test_result_record PASS "bundle unpacked into $SRC"
B_REF="$OSTREE_BUNDLE_REF"
B_CSUM="$OSTREE_BUNDLE_CSUM"
log_info "bundle refs: $OSTREE_BUNDLE_REFS, selected $B_REF -> $B_CSUM"

ostree_run "$RESULTS_DIR/bundle_refs.txt" 60 refs --repo="$SRC"
if [ "$OSTREE_RC" -ne 0 ]; then
    test_result_finish FAIL "ostree refs on the bundle exited $OSTREE_RC (timed out $OSTREE_TIMED_OUT)"
fi
if ! grep -qx "$B_REF" "$RESULTS_DIR/bundle_refs.txt"; then
    test_result_finish FAIL "ostree refs does not list the bundle's ref $B_REF"
fi
ostree_run "$RESULTS_DIR/bundle_rev.txt" 60 rev-parse --repo="$SRC" "$B_REF"
B_REV=$(head -n 1 "$RESULTS_DIR/bundle_rev.txt")
if [ "$OSTREE_RC" -ne 0 ] || [ "$B_REV" != "$B_CSUM" ]; then
    test_result_finish FAIL "ostree rev-parse $B_REF on the bundle gave '$B_REV' (exit $OSTREE_RC), refs/heads/$B_REF holds $B_CSUM"
fi
ostree_run "$RESULTS_DIR/bundle_show.txt" 60 show --repo="$SRC" "$B_CSUM"
if [ "$OSTREE_RC" -ne 0 ]; then
    test_result_finish FAIL "ostree show $B_CSUM on the bundle exited $OSTREE_RC: the ref names a commit the bundle cannot read"
fi
ostree_commit_version "$SRC" "$B_CSUM" "$RESULTS_DIR/bundle_version.txt"
B_VER="$OSTREE_COMMIT_VERSION"
if [ -z "$B_VER" ]; then
    test_result_finish FAIL "bundle commit $B_CSUM has no version metadata (image_types_ostree.bbclass commits --add-metadata-string=version)"
fi
test_result_record PASS "bundle ref $B_REF -> $B_CSUM, version '$B_VER'"

ostree_run "$RESULTS_DIR/init.txt" 60 init --repo="$DST" --mode=archive
if [ "$OSTREE_RC" -ne 0 ]; then
    test_result_finish FAIL "ostree init of the scratch repository $DST exited $OSTREE_RC"
fi
START_MS=$(get_monotonic_ms)
ostree_run "$RESULTS_DIR/pull.txt" "$TIMEOUT_S" pull-local --repo="$DST" --untrusted "$SRC" "$B_REF"
PULL_MS=$(($(get_monotonic_ms) - START_MS))
if [ "$OSTREE_TIMED_OUT" -eq 1 ]; then
    test_result_finish FAIL "ostree pull-local did not finish within ${TIMEOUT_S}s"
fi
if [ "$OSTREE_RC" -ne 0 ]; then
    test_result_finish FAIL "ostree pull-local --untrusted of $B_REF exited $OSTREE_RC"
fi
test_result_record PASS "pull-local --untrusted of $B_REF finished in ${PULL_MS} ms"

START_MS=$(get_monotonic_ms)
ostree_run "$RESULTS_DIR/fsck.txt" "$TIMEOUT_S" fsck --repo="$DST"
FSCK_MS=$(($(get_monotonic_ms) - START_MS))
if [ "$OSTREE_TIMED_OUT" -eq 1 ]; then
    test_result_finish FAIL "ostree fsck of the scratch repository did not finish within ${TIMEOUT_S}s"
fi
if [ "$OSTREE_RC" -ne 0 ]; then
    test_result_finish FAIL "ostree fsck of the pulled repository exited $OSTREE_RC"
fi
test_result_record PASS "fsck of the pulled repository is clean (${FSCK_MS} ms)"

ostree_run "$RESULTS_DIR/scratch_refs.txt" 60 refs --repo="$DST"
if [ "$OSTREE_RC" -ne 0 ] || ! grep -qx "$B_REF" "$RESULTS_DIR/scratch_refs.txt"; then
    test_result_finish FAIL "the pulled repository does not list ref $B_REF (exit $OSTREE_RC)"
fi
ostree_run "$RESULTS_DIR/scratch_rev.txt" 60 rev-parse --repo="$DST" "$B_REF"
S_CSUM=$(head -n 1 "$RESULTS_DIR/scratch_rev.txt")
if [ "$S_CSUM" != "$B_CSUM" ]; then
    test_result_finish FAIL "pulled ref $B_REF -> '$S_CSUM', the bundle records $B_CSUM"
fi
ostree_commit_version "$DST" "$S_CSUM" "$RESULTS_DIR/scratch_version.txt"
if [ "$OSTREE_COMMIT_VERSION" != "$B_VER" ]; then
    test_result_finish FAIL "pulled commit version '$OSTREE_COMMIT_VERSION', the bundle records '$B_VER'"
fi
test_result_record PASS "pulled ref, checksum and version equal the bundle: $B_REF -> $S_CSUM '$B_VER'"

if [ "$BOOTED" -eq 1 ] && ostree_run_status "$RESULTS_DIR/admin_status.txt" 30; then
    ostree_parse_status "$RESULTS_DIR/admin_status.txt"
    if [ "$OSTREE_BOOTED_CSUM" = "$B_CSUM" ]; then
        log_info "the booted deployment is this commit"
    else
        log_info "the booted deployment $OSTREE_BOOTED_CSUM '$OSTREE_BOOTED_VERSION' is another commit than the bundle's"
    fi
fi
test_result_finish
