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

TESTNAME="gdb_stability"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"
REQUIRE_GDB="${REQUIRE_GDB:-true}"
GDB_TIMEOUT="${GDB_TIMEOUT:-60}"
ITERATIONS="${ITERATIONS:-10}"

usage() {
    cat <<EOF
Usage: $0 [--require-gdb true|false] [--timeout SECONDS] [--iterations N]
  --require-gdb  FAIL instead of SKIP when gdb is absent (default: true)
  --timeout      bound for every gdb run (default: 60)
  --iterations   attach/detach cycles against one target (default: 10)
EOF
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

while [ $# -gt 0 ]; do
    case "$1" in
        --require-gdb) REQUIRE_GDB="${2:-}"; shift 2 ;;
        --timeout) GDB_TIMEOUT="${2:-}"; shift 2 ;;
        --iterations) ITERATIONS="${2:-}"; shift 2 ;;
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

case "$ITERATIONS" in
    ''|*[!0-9]*) test_result_finish FAIL "invalid --iterations '$ITERATIONS'" ;;
esac
if [ "$ITERATIONS" -lt 1 ]; then
    test_result_finish FAIL "invalid --iterations '$ITERATIONS', must be >= 1"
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
OUT="$RUN_DIR/iter.log"
FD0=$(find /proc/$$/fd -type l 2>/dev/null | wc -l)
TFD0=$(find "/proc/$TARGET/fd" -type l 2>/dev/null | wc -l)
i=1
while [ "$i" -le "$ITERATIONS" ]; do
    gdb_run_bounded "$OUT" "$GDB_TIMEOUT" "$GDB_BIN" -nx --batch -p "$TARGET" -ex "info registers pc" -ex detach
    rc=$?
    if [ "$rc" -eq 124 ] || ! grep -Eq '^pc[[:space:]]+0x' "$OUT"; then
        gdb_tail "$OUT"
        cleanup
        if gdb_attach_denied "$OUT"; then
            if [ "$(id -u)" -ne 0 ]; then
                test_result_finish SKIP "attach denied for non-root user (ptrace_scope=$PTRACE_SCOPE)"
            fi
            test_result_finish FAIL "iteration $i/$ITERATIONS: attach to $TARGET denied as root (ptrace_scope=$PTRACE_SCOPE)"
        fi
        if [ "$rc" -eq 124 ]; then
            test_result_finish FAIL "iteration $i/$ITERATIONS: gdb attach/detach timed out after ${GDB_TIMEOUT}s"
        fi
        test_result_finish FAIL "iteration $i/$ITERATIONS: gdb printed no pc (rc=$rc)"
    fi
    STATE=$(awk '/^State:/ {print $2}' "/proc/$TARGET/status" 2>/dev/null)
    case "$STATE" in
        S|R|D) : ;;
        *) gdb_tail "$OUT"; cleanup; test_result_finish FAIL "iteration $i: target not running after detach (state='${STATE:-gone}')" ;;
    esac
    TRACER=$(awk '/^TracerPid:/ {print $2}' "/proc/$TARGET/status" 2>/dev/null)
    if [ "${TRACER:-x}" != "0" ]; then
        gdb_tail "$OUT"; cleanup
        test_result_finish FAIL "iteration $i/$ITERATIONS: target still traced after detach (TracerPid='${TRACER:-gone}')"
    fi
    ZOMB=$(ps -eo stat,comm 2>/dev/null | awk '$1 ~ /^Z/ && $2 ~ /gdb/ {n++} END {print n+0}')
    if [ "$ZOMB" -gt 0 ]; then
        cleanup
        test_result_finish FAIL "iteration $i/$ITERATIONS: $ZOMB zombie gdb process(es) left"
    fi
    log_info "iteration $i/$ITERATIONS ok rc=$rc target_state=$STATE"
    i=$((i + 1))
done
FD1=$(find /proc/$$/fd -type l 2>/dev/null | wc -l)
TFD1=$(find "/proc/$TARGET/fd" -type l 2>/dev/null | wc -l)
log_info "fd count before=$FD0 after=$FD1; tracee fd before=$TFD0 after=$TFD1"
if [ "$TFD1" -gt "$TFD0" ]; then
    cleanup
    test_result_finish FAIL "tracee file descriptors grew from $TFD0 to $TFD1 over $ITERATIONS attaches"
fi
if [ "$FD1" -gt "$((FD0 + 2))" ]; then
    cleanup
    test_result_finish FAIL "file descriptors grew from $FD0 to $FD1 over $ITERATIONS attaches"
fi
cleanup
trap - HUP INT TERM
test_result_record PASS "$ITERATIONS attach/detach cycles succeeded and the target stayed running"
test_result_finish
