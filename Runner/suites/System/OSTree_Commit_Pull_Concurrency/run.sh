#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Several clients pull the published OSTree commit of this build into one
# shared scratch repository at the same time, while a writer keeps the same
# filesystem busy with fsync'd I/O. OSTree serializes them with the shared
# repository transaction lock (ostree-repo-commit.c ostree_repo_lock_push
# SHARED, core.locking default true, lock-timeout-secs default 300), so every
# pull must succeed, the repository must fsck clean and the ref must resolve
# to the bundle's commit and version. Repeated for --rounds, each round in a
# fresh repository. Nothing outside the test directory is modified.

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1
. "$SCRIPT_DIR/../../../init_env" || exit 1
. "$TOOLS/functestlib.sh" || exit 1
. "$TOOLS/lib_ostree.sh" || exit 1

TEST_NAME="OSTree_Commit_Pull_Concurrency"
RES_FILE="$SCRIPT_DIR/$TEST_NAME.res"
RESULTS_DIR="$SCRIPT_DIR/results"
BUNDLE=""
REF=""
WORK_BASE="$SCRIPT_DIR/work"
WORK_DIR=""
WORKERS=auto
ROUNDS=3
TIMEOUT_S=900
IO_LOAD=1
test_result_init "$TEST_NAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup
# Sub-second polls, so short ostree steps are not padded to whole seconds.
export BOUNDED_TIMEOUT_POLL_INTERVAL=0.1

usage() {
    cat <<USAGE
Usage: $0 --bundle FILE [--ref NAME] [--workers N] [--rounds N] [--timeout S]
          [--io-load 0|1] [--work-dir DIR]
  --bundle    <image>-<machine>.rootfs.ostreecommit.tar.zst of the same build
  --ref       ref to pull when the bundle holds several (default: its only ref)
  --workers   concurrent pull-local clients; auto (or 0) = online CPUs (nproc)
              capped to 2..4 (default $WORKERS)
  --rounds    rounds, each in a fresh scratch repository (default $ROUNDS)
  --timeout   deadline in seconds for unpacking, for each round's pulls and for fsck (default $TIMEOUT_S)
  --io-load   1 runs an fsync'd dd writer on the same filesystem during the pulls (default $IO_LOAD)
  --work-dir  where to create the private scratch directory, which is
              removed at exit (default $WORK_BASE)
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --bundle|--ref|--workers|--rounds|--timeout|--io-load|--work-dir)
            if [ $# -lt 2 ]; then
                usage
                test_result_finish FAIL "$1 needs a value"
            fi
            case "$1" in
                --bundle) BUNDLE=$2 ;;
                --ref) REF=$2 ;;
                --workers) WORKERS=$2 ;;
                --rounds) ROUNDS=$2 ;;
                --timeout) TIMEOUT_S=$2 ;;
                --io-load) IO_LOAD=$2 ;;
                --work-dir) WORK_BASE=$2 ;;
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

case "$WORKERS" in
    ''|auto) WORKERS=0 ;;
esac
for value in "workers:$WORKERS" "rounds:$ROUNDS" "timeout:$TIMEOUT_S"; do
    case "${value#*:}" in
        ''|*[!0-9]*) test_result_finish FAIL "--${value%%:*} must be an unsigned integer, got '${value#*:}'" ;;
    esac
done
if [ "$ROUNDS" -lt 1 ] || [ "$TIMEOUT_S" -lt 1 ]; then
    test_result_finish FAIL "--rounds and --timeout must be at least 1"
fi
case "$IO_LOAD" in
    0|1) ;;
    *) test_result_finish FAIL "--io-load must be 0 or 1, got '$IO_LOAD'" ;;
esac
WORKERS_SOURCE="--workers $WORKERS"
if [ "$WORKERS" -eq 0 ]; then
    WORKERS=$(nproc 2>/dev/null || echo 2)
    WORKERS_SOURCE="auto: nproc=$WORKERS, capped to 2..4"
    [ "$WORKERS" -gt 4 ] && WORKERS=4
fi
if [ "$WORKERS" -lt 2 ]; then
    WORKERS_SOURCE="$WORKERS_SOURCE, raised to the 2 clients an overlap needs"
    WORKERS=2
fi

PIDS=""
LOAD_PID=""
# Stop the client subshells and what they started: killing a subshell does
# not stop its ostree child, so the descendants are saved first and stopped by
# PID and start time.
stop_children() {
    [ -n "$WORK_DIR" ] && : >"$WORK_DIR/ioload.stop" 2>/dev/null
    [ -n "$PIDS$LOAD_PID" ] || return 0
    # shellcheck disable=SC2086 # One word per PID.
    sc_saved=$(process_descendants $PIDS $LOAD_PID) || sc_saved=""
    for pid in $PIDS $LOAD_PID; do
        kill "$pid" 2>/dev/null
    done
    process_kill_saved TERM "$sc_saved"
    sc_wait=0
    while [ "$(process_saved_alive "$sc_saved")" -gt 0 ] && [ "$sc_wait" -lt 10 ]; do
        sleep 1
        sc_wait=$((sc_wait + 1))
    done
    process_kill_saved KILL "$sc_saved"
    for pid in $PIDS $LOAD_PID; do
        wait "$pid" 2>/dev/null
    done
    PIDS=""
    LOAD_PID=""
}

cleanup() {
    stop_children
    [ -z "$WORK_DIR" ] || rm -rf "$WORK_DIR"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup

log_info "Starting $TEST_NAME"
log_info "Host: $(uname -a 2>/dev/null)"
log_info "bundle=$BUNDLE ref=${REF:-<only ref>} workers=$WORKERS ($WORKERS_SOURCE) rounds=$ROUNDS timeout=${TIMEOUT_S}s io_load=$IO_LOAD work_dir=$WORK_BASE"
if ! mkdir -p "$RESULTS_DIR"; then
    test_result_finish FAIL "cannot create results directory $RESULTS_DIR"
fi
OSTREE_BIN=$(command -v "$OSTREE_CMD" 2>/dev/null) || OSTREE_BIN=""
if [ -z "$OSTREE_BIN" ]; then
    test_result_finish SKIP "ostree is not installed: only OSTree (sota) images ship it (meta-updater classes/sota.bbclass IMAGE_INSTALL:append:sota)"
fi
# Durations below use the monotonic clock; seed a sane wall clock and give
# time sync a bounded chance first, so an NTP step cannot land mid-pull.
ensure_reasonable_clock || log_warn "system clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_warn "system clock is not synchronized yet; durations stay monotonic"
BOOTED=0
[ -e "$OSTREE_BOOTED_FILE" ] && BOOTED=1
log_info "ostree binary: $OSTREE_BIN, OSTree-booted: $BOOTED, nproc: $(nproc 2>/dev/null || echo unknown)"
[ -n "$BUNDLE" ] || usage
# Only the private directory is removed at exit, never the --work-dir itself.
if ! mkdir -p "$WORK_BASE" || ! WORK_DIR=$(mktemp -d "$WORK_BASE/ostree-pull.XXXXXX"); then
    WORK_DIR=""
    test_result_finish FAIL "cannot create a scratch directory below $WORK_BASE"
fi
SRC="$WORK_DIR/bundle"
DST="$WORK_DIR/shared"
# The unpacked bundle plus one copy per client: every concurrent pull-local
# runs its own transaction and stages all objects before its commit (each
# client reports the whole commit written), plus a 64 MiB load file and margin.
ostree_bundle_open "$BUNDLE" "$SRC" "$WORK_DIR" 131072 "$TIMEOUT_S" "$RESULTS_DIR/extract.log" "$REF" $((WORKERS + 1))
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
B_REF="$OSTREE_BUNDLE_REF"
B_CSUM="$OSTREE_BUNDLE_CSUM"
ostree_commit_version "$SRC" "$B_CSUM" "$RESULTS_DIR/bundle_version.txt"
B_VER="$OSTREE_COMMIT_VERSION"
if [ "$OSTREE_RC" -ne 0 ] || [ -z "$B_VER" ]; then
    test_result_finish FAIL "bundle commit $B_CSUM cannot be read or has no version metadata (exit $OSTREE_RC)"
fi
log_info "bundle ref $B_REF -> $B_CSUM, version '$B_VER'"
PROCS0=$(ostree_process_count)
log_info "ostree processes before the first round: $PROCS0"

round=1
while [ "$round" -le "$ROUNDS" ]; do
    rm -rf "$DST" "$WORK_DIR/ioload" "$WORK_DIR/ioload.stop" "$WORK_DIR/ioload.count"
    ostree_run "$RESULTS_DIR/init_r$round.txt" 60 init --repo="$DST" --mode=archive
    if [ "$OSTREE_RC" -ne 0 ]; then
        test_result_finish FAIL "round $round: ostree init of $DST exited $OSTREE_RC"
    fi
    if [ "$IO_LOAD" -eq 1 ]; then
        (
            n=0
            while [ ! -e "$WORK_DIR/ioload.stop" ]; do
                dd if=/dev/zero of="$WORK_DIR/ioload" bs=1048576 count=64 conv=fsync 2>/dev/null || break
                n=$((n + 1))
            done
            echo "$n" >"$WORK_DIR/ioload.count"
        ) &
        LOAD_PID=$!
        log_info "round $round: I/O writer pid $LOAD_PID (64 MiB fsync'd dd passes on $WORK_DIR)"
    fi
    log_info "round $round: starting $WORKERS concurrent: $OSTREE_BIN pull-local --repo=$DST --untrusted $SRC $B_REF"
    w=1
    while [ "$w" -le "$WORKERS" ]; do
        f="$RESULTS_DIR/pull_r${round}_w${w}"
        rm -f "$f.out" "$f.rc"
        ( "$OSTREE_BIN" pull-local --repo="$DST" --untrusted "$SRC" "$B_REF" >"$f.out" 2>&1; echo "$?" >"$f.rc" ) &
        PIDS="$PIDS $!"
        w=$((w + 1))
    done
    start=$(get_monotonic_ms)
    while :; do
        pending=0
        w=1
        while [ "$w" -le "$WORKERS" ]; do
            [ -s "$RESULTS_DIR/pull_r${round}_w${w}.rc" ] || pending=$((pending + 1))
            w=$((w + 1))
        done
        [ "$pending" -eq 0 ] && break
        if [ $(( ($(get_monotonic_ms) - start) / 1000 )) -ge "$TIMEOUT_S" ]; then
            ps -e -o pid,stat,comm,args 2>/dev/null | awk 'NR == 1 || $3 == "ostree"'
            ls -la "$DST" 2>&1
            stop_children
            test_result_finish FAIL "round $round: $pending of $WORKERS concurrent pulls still running after ${TIMEOUT_S}s (hang or lock contention)"
        fi
        sleep 1
    done
    elapsed=$(($(get_monotonic_ms) - start))
    for pid in $PIDS; do
        wait "$pid" 2>/dev/null
    done
    PIDS=""
    if [ -n "$LOAD_PID" ]; then
        : >"$WORK_DIR/ioload.stop"
        wait "$LOAD_PID" 2>/dev/null
        LOAD_PID=""
        log_info "round $round: I/O writer completed $(cat "$WORK_DIR/ioload.count" 2>/dev/null || echo '?') 64 MiB passes during the pulls"
    fi
    failed=0
    first_fail=""
    w=1
    while [ "$w" -le "$WORKERS" ]; do
        f="$RESULTS_DIR/pull_r${round}_w${w}"
        rc=$(cat "$f.rc" 2>/dev/null)
        log_info "round $round worker $w: exit=$rc"
        log_file_tail_with_label "PULL-r${round}-w${w}" "$f.out" 20
        if [ "$rc" != 0 ]; then
            failed=$((failed + 1))
            if [ -z "$first_fail" ]; then
                first_fail="worker $w exit=${rc:-none}: $(tail -n 1 "$f.out" 2>/dev/null)"
            fi
        fi
        w=$((w + 1))
    done
    if [ "$failed" -ne 0 ]; then
        df -Pk "$WORK_DIR" 2>&1
        test_result_finish FAIL "round $round: $failed of $WORKERS concurrent pull-local clients failed, first: $first_fail"
    fi
    ostree_run "$RESULTS_DIR/fsck_r$round.txt" "$TIMEOUT_S" fsck --repo="$DST"
    if [ "$OSTREE_RC" -ne 0 ]; then
        test_result_finish FAIL "round $round: ostree fsck of the shared repository exited $OSTREE_RC (timed out $OSTREE_TIMED_OUT)"
    fi
    ostree_run "$RESULTS_DIR/rev_r$round.txt" 60 rev-parse --repo="$DST" "$B_REF"
    S_CSUM=$(head -n 1 "$RESULTS_DIR/rev_r$round.txt")
    ostree_commit_version "$DST" "$B_CSUM" "$RESULTS_DIR/version_r$round.txt"
    if [ "$S_CSUM" != "$B_CSUM" ] || [ "$OSTREE_COMMIT_VERSION" != "$B_VER" ]; then
        test_result_finish FAIL "round $round: shared ref $B_REF -> '$S_CSUM' version '$OSTREE_COMMIT_VERSION', the bundle records $B_CSUM '$B_VER'"
    fi
    procs=$(ostree_process_count)
    if [ "$procs" -gt "$PROCS0" ]; then
        ps -e -o pid,stat,comm,args 2>/dev/null | awk 'NR == 1 || $3 == "ostree"'
        test_result_finish FAIL "round $round: $procs ostree processes remain after the pulls returned, $PROCS0 before"
    fi
    test_result_record PASS "round $round: $WORKERS concurrent pulls in ${elapsed} ms, fsck clean, $B_REF -> $B_CSUM '$B_VER'"
    round=$((round + 1))
done
test_result_finish
