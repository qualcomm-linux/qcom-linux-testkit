#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Read-only walk of tracefs by one reader: every regular readable file except
# the blocking pipes, with a progress watchdog, errno classification, options
# 0/1 and tracer-state invariance. Nothing is written. Debug build validation.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
INIT_ENV=""
SEARCH="$SCRIPT_DIR"
while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH")
done
if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    exit 1
fi
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_tracefs.sh"

TESTNAME="Tracefs-Node-Access"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

TRACEFS=""
READ_TIMEOUT=30


usage() {
    cat <<EOF2
Usage: $0 [--tracefs DIR] [--read-timeout SEC] [--help]
EOF2
}

need_value() {
    [ "$2" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --tracefs) need_value "$1" "$#"; TRACEFS=$2; shift 2 ;;
        --read-timeout) need_value "$1" "$#"; READ_TIMEOUT=$2; shift 2 ;;

        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done

case "$READ_TIMEOUT" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--read-timeout must be a positive number, got '$READ_TIMEOUT'" ;;
esac

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
tfs_init
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "Tracefs read walk interrupted, see $OUT_DIR"' HUP INT TERM

tfs_locate
tfs_make_list
log_info "tracefs=$TRACEFS read_timeout=${READ_TIMEOUT}s evidence=$OUT_DIR"
KMARK=$(kernel_log_mark) || KMARK=""
STATE0=$(tracer_state)
log_info "Tracer state before: $(printf '%s' "$STATE0" | tr '\n' ' ')"
run_readers seq 1
if [ "$RR_BAD" -eq 0 ]; then
    test_result_record PASS "Single-reader walk of $NFILES tracefs files finished with 0 or tolerated errno only, options hold 0 or 1"
else
    test_result_record FAIL "Single-reader walk found $RR_BAD hang or unexpected-result findings, see $RD_ROOT/seq-1"
fi
TOL=$(cat "$RD_ROOT"/seq-1/tol 2>/dev/null)
if [ -n "$TOL" ]; then
    log_info "Tolerated errno table (count per errno):"
    printf '%s\n' "$TOL" | awk -F'|' '{ c[$2]++ } END { for (e in c) printf "  %s %d\n", e, c[e] }'
    printf '%s\n' "$TOL" | head -n 20 | sed 's/^/  /'
fi
tfs_tracer_verdict "$STATE0" "the single-reader walk"
tfs_kernel_check "$KMARK"
test_result_finish
