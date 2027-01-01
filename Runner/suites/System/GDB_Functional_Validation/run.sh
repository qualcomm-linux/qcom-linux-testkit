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

TESTNAME="gdb_functional_validation"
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

OUT="$RUN_DIR/segv.log"
log_info "Running: gdb -nx --batch -ex run -ex bt --args sh -c 'kill -SEGV \$\$'"
gdb_run_bounded "$OUT" "$GDB_TIMEOUT" "$GDB_BIN" -nx --batch -ex run -ex bt --args sh -c 'kill -SEGV $$'
rc=$?
gdb_tail "$OUT"
if [ "$rc" -eq 124 ]; then
    test_result_finish FAIL "gdb run of a self-SEGV shell timed out after ${GDB_TIMEOUT}s"
fi
if gdb_attach_denied "$OUT"; then
    DENY=$(grep -Ei 'Could not attach|ptrace:|personality|address space' "$OUT" | head -n 1)
    if [ "$(id -u)" -ne 0 ]; then
        test_result_finish SKIP "gdb cannot run the inferior for a non-root user (ptrace_scope=$PTRACE_SCOPE): $DENY"
    fi
    test_result_finish FAIL "gdb cannot run the inferior as root (ptrace_scope=$PTRACE_SCOPE): $DENY"
fi
if ! grep -Eq 'SIGSEGV|Segmentation fault' "$OUT"; then
    test_result_finish FAIL "gdb output (rc=$rc) does not report SIGSEGV; see tail above"
fi
FRAMES=$(grep -Ec '^#[0-9]+ ' "$OUT")
log_info "rc=$rc backtrace_frames=$FRAMES"
if [ "$FRAMES" -lt 1 ]; then
    test_result_finish FAIL "no backtrace frame ('#N') after the SIGSEGV stop; see tail above"
fi
test_result_record PASS "gdb stopped on SIGSEGV and printed $FRAMES backtrace frame(s)"
test_result_finish
