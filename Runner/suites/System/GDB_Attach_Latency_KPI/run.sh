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

TESTNAME="gdb_attach_latency_kpi"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"
REQUIRE_GDB="${REQUIRE_GDB:-true}"
GDB_TIMEOUT="${GDB_TIMEOUT:-60}"
SAMPLES="${SAMPLES:-5}"
MAX_MS="${MAX_MS:-}"

usage() {
    cat <<EOF
Usage: $0 [--require-gdb true|false] [--timeout SECONDS] [--samples N] [--max-ms MS]
  --require-gdb  FAIL instead of SKIP when gdb is absent (default: true)
  --timeout      bound for every gdb run (default: 60)
  --samples      measured samples after one discarded warm-up (default: 5)
  --max-ms       optional goal: FAIL when the median exceeds MS (default: none)
EOF
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

while [ $# -gt 0 ]; do
    case "$1" in
        --require-gdb) REQUIRE_GDB="${2:-}"; shift 2 ;;
        --timeout) GDB_TIMEOUT="${2:-}"; shift 2 ;;
        --samples) SAMPLES="${2:-}"; shift 2 ;;
        --max-ms) MAX_MS="${2:-}"; shift 2 ;;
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

case "$SAMPLES" in
    ''|*[!0-9]*) test_result_finish FAIL "invalid --samples '$SAMPLES'" ;;
esac
if [ "$SAMPLES" -lt 1 ]; then
    test_result_finish FAIL "invalid --samples '$SAMPLES', must be >= 1"
fi
case "$MAX_MS" in
    *[!0-9]*) test_result_finish FAIL "invalid --max-ms '$MAX_MS'" ;;
esac

RUN_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Could not create a diagnostics directory"
runner_install_bounded_timeout_cleanup

log_info "Starting $TESTNAME on $(uname -n) kernel $(uname -r) arch $(uname -m)"
gdb_find || GDB_BIN=""
if [ -z "$GDB_BIN" ]; then
    gdb_missing_finish "$REQUIRE_GDB"
fi
GDB_VER=$("$GDB_BIN" --version 2>&1 | head -n 1)
PTRACE_SCOPE=$(gdb_ptrace_scope)
log_info "gdb=$GDB_BIN version='$GDB_VER' kernel.yama.ptrace_scope=$PTRACE_SCOPE timeout=${GDB_TIMEOUT}s"

if [ "$PTRACE_SCOPE" = "3" ]; then
    test_result_finish SKIP "kernel.yama.ptrace_scope=3 disables ptrace attach"
fi
# Durations come from the monotonic clock; a settled wall clock keeps the
# console timestamps comparable with other logs.
ensure_reasonable_clock || log_warn "wall clock still invalid, durations use the monotonic clock"
wait_for_time_sync 20 || log_info "time sync not confirmed, durations use the monotonic clock"
if sleep 0.001 2>/dev/null; then
    RESOLUTION="10 ms (/proc/uptime), 20 ms completion poll"
else
    RESOLUTION="1 s (sleep without fractional support polls once a second)"
fi
log_info "timing: monotonic clock, resolution $RESOLUTION"
# Test-owned tracee; it outlives any bounded run and cleanup kills it.
sleep 86400 &
TARGET=$!
cleanup() {
    kill -KILL "$TARGET" 2>/dev/null || true
    wait "$TARGET" 2>/dev/null || true
}
trap 'cleanup; test_result_finish FAIL "interrupted"' HUP INT TERM
sleep 1
OUT="$RUN_DIR/kpi.log"
TABLE="$RUN_DIR/gdb_attach_latency_kpi.tsv"
: > "$TABLE"
n=0
while [ "$n" -le "$SAMPLES" ]; do
    monotonic_ms_now
    t0=$MONOTONIC_MS
    gdb_run_bounded "$OUT" "$GDB_TIMEOUT" "$GDB_BIN" -nx --batch -p "$TARGET" -ex "info registers pc" -ex detach
    rc=$?
    monotonic_ms_now
    t1=$MONOTONIC_MS
    if [ "$rc" -eq 124 ] || ! grep -Eq '^pc[[:space:]]+0x' "$OUT"; then
        gdb_tail "$OUT"
        cleanup
        if gdb_attach_denied "$OUT"; then
            if [ "$(id -u)" -ne 0 ]; then
                test_result_finish SKIP "attach denied for non-root user (ptrace_scope=$PTRACE_SCOPE)"
            fi
            test_result_finish FAIL "sample $n: attach to $TARGET denied as root (ptrace_scope=$PTRACE_SCOPE)"
        fi
        if [ "$rc" -eq 124 ]; then
            test_result_finish FAIL "sample $n: gdb attach/detach timed out after ${GDB_TIMEOUT}s"
        fi
        test_result_finish FAIL "sample $n invalid (rc=$rc), no pc printed"
    fi
    STATE=$(awk '/^State:/ {print $2}' "/proc/$TARGET/status" 2>/dev/null)
    TRACER=$(awk '/^TracerPid:/ {print $2}' "/proc/$TARGET/status" 2>/dev/null)
    case "$STATE" in
        S|R|D) : ;;
        *) gdb_tail "$OUT"; cleanup; test_result_finish FAIL "sample $n invalid: target not running after detach (state='${STATE:-gone}')" ;;
    esac
    if [ "${TRACER:-x}" != "0" ]; then
        gdb_tail "$OUT"; cleanup
        test_result_finish FAIL "sample $n invalid: target still traced after detach (TracerPid='${TRACER:-gone}')"
    fi
    ms=$((t1 - t0))
    if [ "$n" -eq 0 ]; then
        log_info "warm-up attach/detach ${ms} ms (discarded)"
    else
        log_info "sample $n: ${ms} ms"
        echo "$ms" >> "$TABLE"
    fi
    n=$((n + 1))
done
cleanup
trap - HUP INT TERM
SORTED=$(sort -n "$TABLE")
MIN=$(echo "$SORTED" | head -n 1)
MAX=$(echo "$SORTED" | tail -n 1)
MED=$(echo "$SORTED" | awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}')
log_info "gdb attach+pc+detach latency (workload: sleep tracee, base build): min=${MIN} ms median=${MED} ms max=${MAX} ms samples=$SAMPLES resolution=$RESOLUTION"
if [ -n "$MAX_MS" ] && [ "$MED" -gt "$MAX_MS" ]; then
    test_result_finish FAIL "median ${MED} ms exceeds supplied goal MAX_MS=${MAX_MS}"
fi
test_result_record PASS "attach latency median ${MED} ms (min ${MIN}, max ${MAX}) over $SAMPLES samples"
test_result_finish
