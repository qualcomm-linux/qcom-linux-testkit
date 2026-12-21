#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Debug build validation: overlapping per-source and same-source clients programming etm4x sysfs; verify per-client state isolation and a clean kernel log.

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
# shellcheck disable=SC1091
. "$TOOLS/coresight_common.sh"

TESTNAME="ETM-Config-Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="${CS_ROOT:-/sys/bus/coresight/devices}"
ROUNDS="${ROUNDS:-100}"
LOAD="${LOAD:-1}"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --rounds) [ "$#" -ge 2 ] || test_result_finish FAIL "--rounds needs a value"; ROUNDS=$2; shift 2 ;;
        --root) [ "$#" -ge 2 ] || test_result_finish FAIL "--root needs a value"; CS_ROOT=$2; shift 2 ;;
        --help|-h) echo "Usage: $0 [--rounds N] [--root DIR]  (LOAD=0 disables background CPU load)"; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1" ;;
    esac
done
if ! is_unsigned_number "$ROUNDS" || [ "$ROUNDS" -le 0 ]; then
    test_result_finish FAIL "ROUNDS must be a positive integer, got '$ROUNDS'"
fi
CHECK_DEPS_NO_EXIT=1 check_dependencies awk cat taskset sort || test_result_finish SKIP "Required utilities unavailable (awk cat taskset sort)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence under CWD=$PWD"

wr() { ( printf '%s\n' "$2" >"$1" ) 2>/dev/null; }
PIDS=""
LOADPIDS=""
restore_all() {
    for r_p in $LOADPIDS; do kill "$r_p" 2>/dev/null; done
    while read -r r_n _; do
        for r_a in event s_exlevel_vinst addr_idx; do
            r_v=$(sed -n "s/^$r_a=//p" "$OUT_DIR/saved-$r_n.txt" 2>/dev/null)
            [ -n "$r_v" ] && wr "$CS_ROOT/$r_n/$r_a" "$r_v"
        done
    done <"$OUT_DIR/cpu-sources.txt" 2>/dev/null
}
trap 'restore_all; test_result_finish FAIL "ETM concurrency interrupted, see $OUT_DIR"' HUP INT TERM

[ -d "$CS_ROOT" ] || test_result_finish SKIP "No CoreSight device directory at $CS_ROOT, DT or image describes no CoreSight"
LOG_MARK=$(kernel_log_mark || printf '0\n')
coresight_cpu_sources "$CS_ROOT" >"$OUT_DIR/cpu-sources.txt"
[ -s "$OUT_DIR/cpu-sources.txt" ] || test_result_finish SKIP "No CPU trace source on a schedulable CPU under $CS_ROOT"
count=$(wc -l <"$OUT_DIR/cpu-sources.txt" | tr -d ' ')
log_info "Sources: $count, rounds: $ROUNDS, background load: $LOAD"
while read -r name _; do
    for a in event s_exlevel_vinst addr_idx; do printf '%s=%s\n' "$a" "$(cat "$CS_ROOT/$name/$a" 2>/dev/null)"; done >"$OUT_DIR/saved-$name.txt"
done <"$OUT_DIR/cpu-sources.txt"

# Worker: one per source. Writes a source-specific s_exlevel pattern and addr_idx
# and requires that its own values are never disturbed by the other workers.
worker() {
    w_name=$1; w_i=$2
    w_dev="$CS_ROOT/$w_name"
    w_n=$(( $(cat "$w_dev/nr_addr_cmp" 2>/dev/null || echo 0) ))
    w_max=$((w_n * 2))
    w_pat=$(( (w_i % 2) * 5 ))   # alternates 0 and 5, never reset in this worker
    r=1
    while [ "$r" -le "$ROUNDS" ]; do
        wr "$w_dev/s_exlevel_vinst" "$(printf '%x' "$w_pat")" || { echo "$w_name round $r: s_exlevel write failed"; return 1; }
        if [ "$w_max" -gt 0 ]; then
            w_idx=$(( (r + w_i) % w_max ))
            wr "$w_dev/addr_idx" "$(printf '%x' "$w_idx")" || { echo "$w_name round $r: addr_idx $w_idx write failed"; return 1; }
            got=$(( $(cat "$w_dev/addr_idx") ))
            [ "$got" -eq "$w_idx" ] || { echo "$w_name round $r: addr_idx wrote $w_idx read $got"; return 1; }
        fi
        got=$(( $(cat "$w_dev/s_exlevel_vinst") ))
        # s_exlevel is masked by the supported levels, the value must stay inside the pattern
        [ $((got & ~w_pat)) -eq 0 ] || { echo "$w_name round $r: s_exlevel $got not subset of $w_pat"; return 1; }
        r=$((r + 1))
    done
    echo "$w_name done $((r - 1)) rounds"
}

if [ "$LOAD" = 1 ]; then
    for _ in 1 2; do
        ( while :; do :; done ) &
        LOADPIDS="$LOADPIDS $!"
    done
fi
i=0
while read -r name _; do
    worker "$name" "$i" >"$OUT_DIR/worker-$name.log" 2>&1 &
    PIDS="$PIDS $!:$name"
    # a second client on the same source reading only
    ( r=1; while [ "$r" -le "$ROUNDS" ]; do cat "$CS_ROOT/$name/addr_idx" "$CS_ROOT/$name/event" >/dev/null 2>&1 || exit 1; r=$((r + 1)); done ) &
    PIDS="$PIDS $!:$name-reader"
    i=$((i + 1))
done <"$OUT_DIR/cpu-sources.txt"
log_info "Started: $PIDS"
for p in $PIDS; do
    pid=${p%%:*}; label=${p#*:}
    if wait "$pid"; then
        test_result_record PASS "$label: concurrent client finished"
    else
        test_result_record FAIL "$label: concurrent client failed: $(tail -n 1 "$OUT_DIR/worker-${label%-reader}.log" 2>/dev/null)"
    fi
done
for w in "$OUT_DIR"/worker-*.log; do cat "$w"; done
restore_all
LOADPIDS=""
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel.log"; then
    grep -Ei 'Unable to handle kernel|Oops|BUG:|WARNING:|(coresight|etm[0-9]|ete[0-9]).*(error|fail)' "$OUT_DIR/kernel.log" >"$OUT_DIR/faults.log"
    if [ -s "$OUT_DIR/faults.log" ]; then
        test_result_record FAIL "Kernel faults during the run: $(head -n 1 "$OUT_DIR/faults.log")"
    else
        test_result_record PASS "No kernel faults during concurrent programming"
    fi
fi
test_result_finish
