#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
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
    echo "[ERROR] Could not find init_env" >&2
    exit 1
fi

if [ -z "$__INIT_ENV_LOADED" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
fi

# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_coresight_binding.sh"

TESTNAME="CoreSight-Driver-Binding-Stability"
res_file="./$TESTNAME.res"
OUT_DIR="$PWD/results/$TESTNAME"

EXCLUDE_CSDEV='^arm,coresight-cpu-debug$'
ITERATIONS=30
DURATION=0
INTERVAL=1
KERNEL_GROWTH_KB=""

usage() {
    cat <<USAGE
Usage: $0 [--iterations N] [--duration SECONDS] [--interval SECONDS]
          [--kernel-growth-kb KB] [--exclude-csdev REGEX]
  --iterations N        binding snapshots to take (default 30)
  --duration SECONDS    run for this long instead of a fixed count (default 0 = off)
  --interval SECONDS    pause between snapshots (default 1)
  --kernel-growth-kb KB fail on steady kernel-memory growth above KB over the run
                        (default unset: the trend is only logged)
Debug build only (distro=debug). Results: $res_file and $OUT_DIR
USAGE
}

test_result_init "$TESTNAME" "$res_file" || exit 1
trap 'test_result_finalize FAIL "interrupted by signal"; exit 1' HUP INT TERM

need_val() {
    [ $# -ge 2 ] || { usage; test_result_finish FAIL "option $1 needs a value"; }
}

while [ $# -gt 0 ]; do
    case "$1" in
        --iterations) need_val "$@"; ITERATIONS="$2"; shift 2 ;;
        --duration) need_val "$@"; DURATION="$2"; shift 2 ;;
        --interval) need_val "$@"; INTERVAL="$2"; shift 2 ;;
        --kernel-growth-kb) need_val "$@"; KERNEL_GROWTH_KB="$2"; shift 2 ;;
        --exclude-csdev) need_val "$@"; EXCLUDE_CSDEV="$2"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "help requested, nothing run" ;;
        *) usage; test_result_finish FAIL "unknown or incomplete option: $1" ;;
    esac
done
for v in "$ITERATIONS" "$DURATION" "$INTERVAL"; do
    case "$v" in
        ""|*[!0-9]*) test_result_finish FAIL "--iterations, --duration and --interval need a non-negative integer (got '$v')" ;;
    esac
done
if [ "$ITERATIONS" -eq 0 ] && [ "$DURATION" -eq 0 ]; then
    test_result_finish FAIL "--iterations and --duration are both 0: nothing to run"
fi
case "$KERNEL_GROWTH_KB" in
    ""|[0-9]*) ;;
    *) test_result_finish FAIL "--kernel-growth-kb needs an integer (got '$KERNEL_GROWTH_KB')" ;;
esac
case "$KERNEL_GROWTH_KB" in *[!0-9]*) test_result_finish FAIL "--kernel-growth-kb needs an integer (got '$KERNEL_GROWTH_KB')" ;; esac

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR" || test_result_finish FAIL "cannot create evidence directory $OUT_DIR"
log_info "Selection: iterations=$ITERATIONS duration=${DURATION}s interval=${INTERVAL}s kernel-growth-kb=${KERNEL_GROWTH_KB:-log-only} exclude-csdev='$EXCLUDE_CSDEV'"

csb_precheck "$OUT_DIR/base" "$EXCLUDE_CSDEV"
case "$?" in
    0) ;;
    1|2) test_result_finish SKIP "$CSB_REASON" ;;
    *) test_result_finish FAIL "$CSB_REASON" ;;
esac

if ! awk -F '|' '$1 == "OK" || $1 == "NOCS_EXEMPT" { found = 1 } END { exit !found }' "$OUT_DIR/base/binding.tsv" 2>/dev/null; then
    test_result_finish FAIL "baseline has no bound node (no OK or NOCS_EXEMPT row in $OUT_DIR/base/binding.tsv); nothing to keep stable"
fi

base_fp=$(csb_fingerprint "$OUT_DIR/base")
sleep 1
csb_snapshot "$OUT_DIR/base2" "$EXCLUDE_CSDEV"
if [ "$(csb_fingerprint "$OUT_DIR/base2")" != "$base_fp" ]; then
    diff "$OUT_DIR/base/binding.tsv" "$OUT_DIR/base2/binding.tsv"
    test_result_finish FAIL "binding state changed between two baseline snapshots: devices are still probing or unbinding"
fi
nrows=$(wc -l <"$OUT_DIR/base/binding.tsv" | tr -d ' ')
bad=$(awk -F '|' '$1 != "OK" && $1 != "DISABLED" && $1 != "NOCS_EXEMPT" && $1 != "DUP_CSDEV"' "$OUT_DIR/base/binding.tsv" | wc -l | tr -d ' ')
csb_print_table "$OUT_DIR/base"
if [ "$bad" -gt 0 ]; then
    log_warn "$bad node(s) are not fully bound at the baseline: stability compares against that state, binding correctness is judged by CoreSight-Driver-Binding-Validation"
fi
log_info "baseline fingerprint $base_fp over $nrows node(s)"

# Set a sane clock and let time sync settle before the first measurement,
# so a clock step cannot land in it (durations use a monotonic clock).
ensure_reasonable_clock || log_warn "System clock still looks invalid; log timestamps may be wrong"
wait_for_time_sync || log_warn "System clock is not synchronized after the bounded wait; measured durations use a monotonic clock"

fd_count() { find "/proc/$$/fd" -type l 2>/dev/null | wc -l | tr -d ' '; }
mark=$(kernel_log_mark 2>/dev/null || true)
fd0=$(fd_count)
: >"$OUT_DIR/series.txt"
log_info "iter | binding fingerprint | open fds | system_resource_snapshot counters"
start=$(awk '{ print int($1) }' /proc/uptime)
i=0
first_bad=""
while :; do
    i=$((i + 1))
    csb_snapshot "$OUT_DIR/it" "$EXCLUDE_CSDEV"
    fp=$(csb_fingerprint "$OUT_DIR/it")
    fds=$(fd_count)
    res=$(system_resource_snapshot)
    printf '%s %s\n' "$i" "$res" >>"$OUT_DIR/series.txt"
    log_info "iter $i | $fp | fds=$fds | $res"
    if [ "$fp" != "$base_fp" ] && [ -z "$first_bad" ]; then
        first_bad="iteration $i fingerprint $fp expected $base_fp"
        diff "$OUT_DIR/base/binding.tsv" "$OUT_DIR/it/binding.tsv"
        cp "$OUT_DIR/it/binding.tsv" "$OUT_DIR/first_mismatch.tsv"
        break
    fi
    if [ "$fds" -gt "$((fd0 + 2))" ]; then
        first_bad="iteration $i leaked file descriptors: $fds open, $fd0 at start"
        break
    fi
    now=$(awk '{ print int($1) }' /proc/uptime)
    if [ "$DURATION" -gt 0 ]; then
        [ $((now - start)) -lt "$DURATION" ] || break
    elif [ "$i" -ge "$ITERATIONS" ]; then
        break
    fi
    sleep "$INTERVAL"
done

if [ -n "$first_bad" ]; then
    test_result_record FAIL "binding state not stable: $first_bad"
else
    test_result_record PASS "$i iteration(s): binding fingerprint $base_fp unchanged, no descriptor growth ($fd0 -> $(fd_count)); binding correctness is not asserted here"
fi

# Resource trend (FF02: trend of kernel memory, never endpoint MemAvailable).
if [ "$i" -ge 4 ]; then
    for counter in kernel_kb sunreclaim_kb; do
        limit="${KERNEL_GROWTH_KB:-0}"
        trend=$(system_resource_trend_growth "$counter" "$OUT_DIR/series.txt" "$limit" iteration 2>&1)
        trc=$?
        log_info "$counter trend: $trend"
        if [ "$trc" -eq 1 ] && [ -n "$KERNEL_GROWTH_KB" ]; then
            test_result_record FAIL "$counter grows steadily across $i iteration(s) beyond $KERNEL_GROWTH_KB kB: $trend"
        fi
    done
    log_info "MemAvailable series (log only): $(system_resource_series_field "$OUT_DIR/series.txt" mem_available_kb 2>/dev/null)"
else
    log_info "fewer than 4 iterations: memory trend not evaluated"
fi

devre=$(csb_device_regex "$OUT_DIR/base")
csb_window_errors "$mark" "$OUT_DIR" "$devre"
case "$?" in
    0) test_result_record PASS "no CoreSight kernel error during $i iteration(s)" ;;
    1) test_result_record FAIL "CoreSight kernel error during the run: $(head -n 1 "$OUT_DIR/window_failures.log")" ;;
    *) test_result_record SKIP "kernel log unavailable: window error scan not run" ;;
esac
test_result_finish
