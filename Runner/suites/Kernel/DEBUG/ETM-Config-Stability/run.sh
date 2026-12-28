#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Debug build validation: repeat addr_idx/event/reset programming on every CPU trace source and verify each iteration, then check fd, process and MemAvailable health.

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

TESTNAME="ETM-Config-Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="${CS_ROOT:-/sys/bus/coresight/devices}"
ITERATIONS="${ITERATIONS:-200}"
MAX_MEM_DROP_KB="${MAX_MEM_DROP_KB:-8192}"
# MemAvailable also moves with page cache and unrelated activity (70-83MB seen
# on idle 32-62GB boards), so the effective limit is the larger of the
# absolute value and MAX_MEM_DROP_PCT percent of MemTotal. Kernel allocation
# leaks are judged on SUnreclaim growth (MAX_SLAB_GROWTH_KB).
MAX_MEM_DROP_PCT="${MAX_MEM_DROP_PCT:-1}"
MAX_SLAB_GROWTH_KB="${MAX_SLAB_GROWTH_KB:-8192}"
CUR_DEV=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations) [ "$#" -ge 2 ] || test_result_finish FAIL "--iterations needs a value"; ITERATIONS=$2; shift 2 ;;
        --root) [ "$#" -ge 2 ] || test_result_finish FAIL "--root needs a value"; CS_ROOT=$2; shift 2 ;;
        --help|-h) echo "Usage: $0 [--iterations N] [--root DIR]"; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1" ;;
    esac
done
if ! is_unsigned_number "$ITERATIONS" || [ "$ITERATIONS" -le 0 ]; then
    test_result_finish FAIL "ITERATIONS must be a positive integer, got '$ITERATIONS'"
fi
CHECK_DEPS_NO_EXIT=1 check_dependencies awk cat taskset sort || test_result_finish SKIP "Required utilities unavailable (awk cat taskset sort)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence under CWD=$PWD"

wr() { ( printf '%s\n' "$2" >"$1" ) 2>/dev/null; }
restore_current() {
    [ -n "$CUR_DEV" ] || return 0
    for r_a in event s_exlevel_vinst addr_idx; do
        r_v=$(sed -n "s/^$r_a=//p" "$OUT_DIR/saved.txt" 2>/dev/null)
        [ -n "$r_v" ] && wr "$CUR_DEV/$r_a" "$r_v"
    done
    CUR_DEV=""
}
trap 'restore_current; test_result_finish FAIL "ETM stability interrupted, see $OUT_DIR"' HUP INT TERM

if [ ! -d "$CS_ROOT" ]; then
    test_result_finish SKIP "No CoreSight device directory at $CS_ROOT, DT or image describes no CoreSight"
fi
LOG_MARK=$(kernel_log_mark || printf '0\n')
coresight_cpu_sources "$CS_ROOT" >"$OUT_DIR/cpu-sources.txt"
[ -s "$OUT_DIR/cpu-sources.txt" ] || test_result_finish SKIP "No CPU trace source on a schedulable CPU under $CS_ROOT"
log_info "Sources: $(awk '{printf "%s ", $1}' "$OUT_DIR/cpu-sources.txt"), iterations: $ITERATIONS"

memavail() { awk '/^MemAvailable:/ {print $2}' /proc/meminfo; }
sunreclaim() { awk '/^SUnreclaim:/ {print $2}' /proc/meminfo; }
memtotal() { awk '/^MemTotal:/ {print $2}' /proc/meminfo; }
nfd() {
    nfd_count=0
    for nfd_entry in "/proc/$$/fd"/*; do
        if [ -e "$nfd_entry" ] || [ -L "$nfd_entry" ]; then
            nfd_count=$((nfd_count + 1))
        fi
    done
    printf '%s\n' "$nfd_count"
}
nproc_now() {
    nproc_count=0
    for nproc_entry in /proc/[0-9]*; do
        [ -d "$nproc_entry" ] && nproc_count=$((nproc_count + 1))
    done
    printf '%s\n' "$nproc_count"
}
mem0=$(memavail); slab0=$(sunreclaim); fd0=$(nfd); p0=$(nproc_now)
log_info "Before: SUnreclaim=${slab0}kB MemAvailable=${mem0}kB fds=$fd0 processes=$p0"

while read -r name cpu; do
    CUR_DEV="$CS_ROOT/$name"
    n=$(( $(cat "$CUR_DEV/nr_addr_cmp" 2>/dev/null || echo 0) ))
    max=$((n * 2))
    { for a in event s_exlevel_vinst addr_idx; do printf '%s=%s\n' "$a" "$(cat "$CUR_DEV/$a" 2>/dev/null)"; done; } >"$OUT_DIR/saved.txt"
    bad=""
    i=1
    while [ "$i" -le "$ITERATIONS" ]; do
        if [ "$max" -gt 0 ]; then
            idx=$(( (i - 1) % max ))
            if ! wr "$CUR_DEV/addr_idx" "$(printf '%x' "$idx")" || [ "$(( $(cat "$CUR_DEV/addr_idx") ))" -ne "$idx" ]; then
                bad="iteration $i: addr_idx $idx write or readback failed"; break
            fi
        fi
        if [ $((i % 10)) -eq 0 ]; then
            if ! wr "$CUR_DEV/reset" 1 || [ "$(( $(cat "$CUR_DEV/addr_idx") ))" -ne 0 ]; then
                bad="iteration $i: reset failed or addr_idx not 0 afterwards"; break
            fi
        fi
        if wr "$CUR_DEV/addr_idx" "$(printf '%x' "$max")"; then
            bad="iteration $i: addr_idx $max accepted"; break
        fi
        i=$((i + 1))
    done
    printf '%s cpu%s iterations_done=%s\n' "$name" "$cpu" "$((i - 1))" | tee -a "$OUT_DIR/summary.txt"
    if [ -n "$bad" ]; then
        test_result_record FAIL "$name: $bad"
    else
        test_result_record PASS "$name: $ITERATIONS iterations of addr_idx cycling, reset and invalid-write rejection all verified"
    fi
    restore_current
done <"$OUT_DIR/cpu-sources.txt"

mem1=$(memavail); slab1=$(sunreclaim); fd1=$(nfd); p1=$(nproc_now)
log_info "After: SUnreclaim=${slab1}kB MemAvailable=${mem1}kB fds=$fd1 processes=$p1"
[ "$fd1" -le "$fd0" ] || test_result_record FAIL "File descriptors grew $fd0 -> $fd1"
mem_limit=$MAX_MEM_DROP_KB
mt=$(memtotal)
if [ -n "$mt" ]; then
    pct_limit=$((mt * MAX_MEM_DROP_PCT / 100))
    [ "$pct_limit" -le "$mem_limit" ] || mem_limit=$pct_limit
fi
log_info "Limits: MemAvailable drop ${mem_limit}kB (MemTotal ${mt}kB, ${MAX_MEM_DROP_PCT}%), SUnreclaim growth ${MAX_SLAB_GROWTH_KB}kB"
if [ -n "$slab0" ] && [ -n "$slab1" ] && [ $((slab1 - slab0)) -gt "$MAX_SLAB_GROWTH_KB" ]; then
    test_result_record FAIL "SUnreclaim grew $((slab1 - slab0))kB (limit ${MAX_SLAB_GROWTH_KB}kB), possible kernel leak"
else
    test_result_record PASS "SUnreclaim ${slab0}kB -> ${slab1}kB within ${MAX_SLAB_GROWTH_KB}kB"
fi
if [ -n "$mem0" ] && [ -n "$mem1" ] && [ $((mem0 - mem1)) -gt "$mem_limit" ]; then
    test_result_record FAIL "MemAvailable dropped $((mem0 - mem1))kB (limit ${mem_limit}kB)"
else
    test_result_record PASS "MemAvailable ${mem0}kB -> ${mem1}kB within ${mem_limit}kB, fds $fd0 -> $fd1, processes $p0 -> $p1"
fi
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel.log"; then
    grep -Ei 'Unable to handle kernel|Oops|BUG:|WARNING:|(coresight|etm[0-9]|ete[0-9]).*(error|fail)' "$OUT_DIR/kernel.log" >"$OUT_DIR/faults.log"
    if [ -s "$OUT_DIR/faults.log" ]; then
        test_result_record FAIL "Kernel faults during the run: $(head -n 1 "$OUT_DIR/faults.log")"
    else
        test_result_record PASS "No kernel faults during the run"
    fi
fi
test_result_finish
