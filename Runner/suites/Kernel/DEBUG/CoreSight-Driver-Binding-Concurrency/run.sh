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

TESTNAME="CoreSight-Driver-Binding-Concurrency"
res_file="./$TESTNAME.res"
OUT_DIR="$PWD/results/$TESTNAME"

EXCLUDE_CSDEV='^arm,coresight-cpu-debug$'
WORKERS=auto
ROUNDS=10
LOAD=1
LOAD_PIDS=""

usage() {
    cat <<USAGE
Usage: $0 [--workers N] [--rounds N] [--background-load 0|1] [--exclude-csdev REGEX]
  --workers N|auto     concurrent binding scanners (default auto: one per online CPU,
                       capped at 4 x online CPUs)
  --rounds N           snapshots per scanner (default 10)
  --background-load 0|1  run one CPU spinner per online CPU meanwhile (default 1)
Debug build only (distro=debug). Results: $res_file and $OUT_DIR
USAGE
}

test_result_init "$TESTNAME" "$res_file" || exit 1

stop_load() {
    for sl_p in $LOAD_PIDS; do
        kill "$sl_p" 2>/dev/null
        wait "$sl_p" 2>/dev/null
    done
    LOAD_PIDS=""
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=stop_load
trap 'test_result_finalize FAIL "interrupted by signal"; exit 1' HUP INT TERM

need_val() {
    [ $# -ge 2 ] || { usage; test_result_finish FAIL "option $1 needs a value"; }
}

while [ $# -gt 0 ]; do
    case "$1" in
        --workers) need_val "$@"; WORKERS="$2"; shift 2 ;;
        --rounds) need_val "$@"; ROUNDS="$2"; shift 2 ;;
        --background-load) need_val "$@"; LOAD="$2"; shift 2 ;;
        --exclude-csdev) need_val "$@"; EXCLUDE_CSDEV="$2"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "help requested, nothing run" ;;
        *) usage; test_result_finish FAIL "unknown or incomplete option: $1" ;;
    esac
done
ncpu=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
case "$ncpu" in ""|*[!0-9]*|0) ncpu=1 ;; esac
workers_src="--workers"
case "$WORKERS" in
    ""|auto|null)
        WORKERS=$ncpu
        workers_src="auto (getconf _NPROCESSORS_ONLN)"
        ;;
esac
for v in "$WORKERS" "$ROUNDS"; do
    case "$v" in
        ""|*[!0-9]*|0) test_result_finish FAIL "--workers and --rounds need a positive integer or --workers auto (got '$v')" ;;
    esac
done
case "$LOAD" in 0|1) ;; *) test_result_finish FAIL "--background-load takes 0 or 1 (got '$LOAD')" ;; esac

if [ "$WORKERS" -gt $((ncpu * 4)) ]; then
    log_warn "workers $WORKERS capped to $((ncpu * 4)) (4 x $ncpu online CPUs)"
    WORKERS=$((ncpu * 4))
fi

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR" || test_result_finish FAIL "cannot create evidence directory $OUT_DIR"
log_info "Selection: workers=$WORKERS (from $workers_src) rounds=$ROUNDS background-load=$LOAD cpus=$ncpu exclude-csdev='$EXCLUDE_CSDEV'"

ensure_reasonable_clock || log_warn "System clock still looks invalid; log timestamps may be wrong"
wait_for_time_sync || log_warn "System clock is not synchronized after the bounded wait"

csb_precheck "$OUT_DIR/base" "$EXCLUDE_CSDEV"
case "$?" in
    0) ;;
    1|2) test_result_finish SKIP "$CSB_REASON" ;;
    *) test_result_finish FAIL "$CSB_REASON" ;;
esac

# Baseline: two snapshots must agree, otherwise another component is still
# changing the binding state and a mismatch could not be blamed on concurrency.
base_fp=""
try=0
while [ "$try" -lt 5 ]; do
    csb_snapshot "$OUT_DIR/base" "$EXCLUDE_CSDEV"
    fp1=$(csb_fingerprint "$OUT_DIR/base")
    csb_snapshot "$OUT_DIR/base2" "$EXCLUDE_CSDEV"
    fp2=$(csb_fingerprint "$OUT_DIR/base2")
    if [ "$fp1" = "$fp2" ]; then
        base_fp="$fp1"
        break
    fi
    try=$((try + 1))
    sleep 1
done
if [ -z "$base_fp" ]; then
    diff "$OUT_DIR/base/binding.tsv" "$OUT_DIR/base2/binding.tsv"
    test_result_finish FAIL "binding state not stable across 5 baseline attempts ($fp1 vs $fp2): the CoreSight devices are still probing or unbinding"
fi
nrows=$(wc -l <"$OUT_DIR/base/binding.tsv" | tr -d ' ')
csb_print_table "$OUT_DIR/base"
log_info "baseline fingerprint $base_fp over $nrows node(s)"

scan_worker() {
    sw_id="$1"
    sw_i=1
    while [ "$sw_i" -le "$ROUNDS" ]; do
        if ! csb_snapshot "$OUT_DIR/w$sw_id" "$EXCLUDE_CSDEV"; then
            echo "worker $sw_id round $sw_i: snapshot failed" >"$OUT_DIR/w$sw_id.err"
            return 1
        fi
        sw_fp=$(csb_fingerprint "$OUT_DIR/w$sw_id")
        if [ "$sw_fp" != "$base_fp" ]; then
            echo "worker $sw_id round $sw_i: fingerprint $sw_fp expected $base_fp" >"$OUT_DIR/w$sw_id.err"
            diff "$OUT_DIR/base/binding.tsv" "$OUT_DIR/w$sw_id/binding.tsv" >>"$OUT_DIR/w$sw_id.err"
            return 1
        fi
        sw_i=$((sw_i + 1))
    done
    echo "$ROUNDS" >"$OUT_DIR/w$sw_id.done"
}

mark=$(kernel_log_mark 2>/dev/null || true)
if [ "$LOAD" -eq 1 ]; then
    log_info "launch: $ncpu background busy-loop spinner(s) ( while :; do :; done ) &, one per online CPU"
    i=0
    while [ "$i" -lt "$ncpu" ]; do
        ( while :; do :; done ) &
        LOAD_PIDS="$LOAD_PIDS $!"
        i=$((i + 1))
    done
    log_info "background load: $ncpu spinner(s) pid(s)$LOAD_PIDS"
fi

PIDS=""
w=1
while [ "$w" -le "$WORKERS" ]; do
    log_info "launch: scan_worker $w (csb_snapshot + csb_fingerprint x $ROUNDS round(s), exclude-csdev='$EXCLUDE_CSDEV', evidence $OUT_DIR/w$w.err)"
    scan_worker "$w" &
    PIDS="$PIDS $w:$!"
    w=$((w + 1))
done
log_info "started $WORKERS scanner(s):$PIDS"
failed=0
for entry in $PIDS; do
    id=${entry%%:*}
    pid=${entry#*:}
    if wait "$pid"; then
        log_info "worker $id: $(cat "$OUT_DIR/w$id.done" 2>/dev/null) round(s), fingerprint matched baseline"
    else
        failed=$((failed + 1))
        head -n 20 "$OUT_DIR/w$id.err" 2>/dev/null
        test_result_record FAIL "worker $id (pid $pid) saw a binding state different from the baseline or failed: $(head -n 1 "$OUT_DIR/w$id.err" 2>/dev/null)"
    fi
done
stop_load

done_n=$(find "$OUT_DIR" -maxdepth 1 -name 'w*.done' | wc -l | tr -d ' ')
if [ "$failed" -eq 0 ] && [ "$done_n" -eq "$WORKERS" ]; then
    test_result_record PASS "$WORKERS concurrent scanner(s) x $ROUNDS round(s) all matched baseline $base_fp ($nrows node(s)); binding correctness is not asserted here"
elif [ "$failed" -eq 0 ]; then
    test_result_record FAIL "only $done_n of $WORKERS scanner(s) completed"
fi

final=$(csb_snapshot "$OUT_DIR/final" "$EXCLUDE_CSDEV" && csb_fingerprint "$OUT_DIR/final")
if [ "$final" = "$base_fp" ]; then
    test_result_record PASS "binding state after the run is unchanged"
else
    test_result_record FAIL "binding state changed during the run: $base_fp -> ${final:-unreadable}"
fi

devre=$(csb_device_regex "$OUT_DIR/base")
csb_window_errors "$mark" "$OUT_DIR" "$devre"
case "$?" in
    0) test_result_record PASS "no CoreSight kernel error in the concurrency window" ;;
    1) test_result_record FAIL "CoreSight kernel error during the run: $(head -n 1 "$OUT_DIR/window_failures.log")" ;;
    *) test_result_record SKIP "kernel log unavailable: window error scan not run" ;;
esac
test_result_finish
