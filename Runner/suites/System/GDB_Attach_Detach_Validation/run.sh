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

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh" || exit 1
# shellcheck disable=SC1091
. "$TOOLS/gdb_common.sh" || exit 1

TESTNAME="gdb_attach_detach_validation"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"
REQUIRE_GDB="${REQUIRE_GDB:-true}"
GDB_TIMEOUT="${GDB_TIMEOUT:-60}"

usage() {
    cat <<EOF
Usage: $0 [--require-gdb true|false] [--timeout SECONDS]
  --require-gdb  FAIL instead of SKIP when gdb is absent (default: true)
  --timeout      bound for every gdb run (default: 60)
EOF
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

while [ $# -gt 0 ]; do
    case "$1" in
        --require-gdb) REQUIRE_GDB="${2:-}"; shift 2 ;;
        --timeout) GDB_TIMEOUT="${2:-}"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "help requested" ;;
        *) usage; test_result_finish FAIL "unknown option: $1" ;;
    esac
done

case "$GDB_TIMEOUT" in
    ''|*[!0-9]*) test_result_finish FAIL "invalid --timeout '$GDB_TIMEOUT'" ;;
esac
if [ "$GDB_TIMEOUT" -lt 1 ]; then
    test_result_finish FAIL "invalid --timeout '$GDB_TIMEOUT'"
fi

RUN_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Could not create a diagnostics directory"
runner_install_bounded_timeout_cleanup

log_info "Starting $TESTNAME on $(uname -n) kernel $(uname -r) arch $(uname -m)"
gdb_find || GDB_BIN=""
if [ -z "$GDB_BIN" ]; then
    gdb_missing_finish "$REQUIRE_GDB"
fi
gdb_seed_clock
GDB_VER=$("$GDB_BIN" --version 2>&1 | head -n 1)
PTRACE_SCOPE=$(gdb_ptrace_scope)
log_info "gdb=$GDB_BIN version='$GDB_VER' kernel.yama.ptrace_scope=$PTRACE_SCOPE timeout=${GDB_TIMEOUT}s"

if [ "$PTRACE_SCOPE" = "3" ]; then
    test_result_finish SKIP "kernel.yama.ptrace_scope=3 disables ptrace attach"
fi
# Test-owned tracee; it outlives any bounded run and cleanup kills it.
sleep 86400 &
TARGET=$!
cleanup() {
    kill -KILL "$TARGET" 2>/dev/null || true
    wait "$TARGET" 2>/dev/null || true
}
trap 'cleanup; test_result_finish FAIL "interrupted"' HUP INT TERM
sleep 1
if ! kill -0 "$TARGET" 2>/dev/null; then
    test_result_finish FAIL "test-owned sleep $TARGET did not start"
fi
OUT="$RUN_DIR/attach.log"
log_info "Running: gdb -nx --batch -p $TARGET -ex 'info registers pc' -ex detach"
gdb_run_bounded "$OUT" "$GDB_TIMEOUT" "$GDB_BIN" -nx --batch -p "$TARGET" -ex "info registers pc" -ex detach
rc=$?
gdb_tail "$OUT"
if [ "$rc" -eq 124 ]; then
    cleanup
    test_result_finish FAIL "gdb attach/detach timed out after ${GDB_TIMEOUT}s"
fi
if gdb_attach_denied "$OUT"; then
    cleanup
    if [ "$(id -u)" -ne 0 ]; then
        test_result_finish SKIP "attach denied for non-root user (ptrace_scope=$PTRACE_SCOPE)"
    fi
    test_result_finish FAIL "attach to $TARGET denied as root (ptrace_scope=$PTRACE_SCOPE)"
fi
if ! grep -Eq '^pc[[:space:]]+0x[0-9a-fA-F]+' "$OUT"; then
    cleanup
    test_result_finish FAIL "gdb did not print the pc register (rc=$rc)"
fi
if ! grep -Eqi 'Detaching from program|\[Inferior [0-9]+ \(process [0-9]+\) detached\]' "$OUT"; then
    cleanup
    test_result_finish FAIL "gdb did not report detaching from the target"
fi
sleep 1
STATE=$(awk '/^State:/ {print $2}' "/proc/$TARGET/status" 2>/dev/null)
log_info "target pid=$TARGET state after detach='$STATE'"
case "$STATE" in
    S|R|D) : ;;
    *) cleanup; test_result_finish FAIL "target not running after detach (state='${STATE:-gone}')" ;;
esac
cleanup
trap - HUP INT TERM
test_result_record PASS "gdb attached to $TARGET, printed pc and the target kept running after detach"
test_result_finish
