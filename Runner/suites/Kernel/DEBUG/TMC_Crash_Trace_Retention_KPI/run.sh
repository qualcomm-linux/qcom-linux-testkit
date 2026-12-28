#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# TMC_Crash_Trace_Retention_KPI: debug build measurement of the retained TMC
# trace device (/dev/crash_<sink>): retained size and read throughput over
# SAMPLES full reads after WARMUP reads, median/min/max in KB/s. Run it in
# the boot that follows TMC_Crash_Trace_Retention; SKIP when no retained
# device exists. MIN_KBPS (0 = report only) is an optional goal.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_tmc_crash.sh"

TESTNAME="TMC_Crash_Trace_Retention_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
DEV_DIR="/dev"
SAMPLES=7
WARMUP=2
MIN_KBPS=0

usage() {
    cat <<EOF2
Usage: $0 [--samples N] [--warmup N] [--min-kbps KBPS] [--dev-dir DIR] [--help]
Full reads of every /dev/crash_tmc_*; reports retained bytes and KB/s median/min/max.
--min-kbps 0 (default) only reports.
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples|--warmup|--min-kbps|--dev-dir)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --samples) SAMPLES=$2 ;;
                --warmup) WARMUP=$2 ;;
                --min-kbps) MIN_KBPS=$2 ;;
                --dev-dir) DEV_DIR=$2 ;;
            esac
            shift 2
            ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
for v in "$SAMPLES" "$WARMUP" "$MIN_KBPS"; do
    case "$v" in
        ''|*[!0-9]*) test_result_finish FAIL "numeric options must be decimal numbers, got '$v'" ;;
    esac
done
[ "$SAMPLES" -ge 1 ] || test_result_finish FAIL "--samples must be at least 1"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk cat sort wc; then
    test_result_finish SKIP "Image-provided utilities are unavailable (awk cat sort wc)"
fi
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM
devs=$(tcr_crash_devices "$DEV_DIR")
if [ -z "$devs" ]; then
    test_result_finish SKIP "No $DEV_DIR/crash_tmc_* device: the previous boot did not retain TMC trace (run TMC_Crash_Trace_Retention first)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Test: $TESTNAME samples=$SAMPLES warmup=$WARMUP min_kbps=$MIN_KBPS workload: full sequential read of the retained buffer, debug build"
printf 'device\tsample\tbytes\tms\tKB/s\n' >"$OUT_DIR/kpi.tsv"

for dev in $devs; do
    n=0
    while [ "$n" -lt "$WARMUP" ]; do
        n=$((n + 1))
        cat "$dev" >/dev/null 2>&1 || test_result_finish FAIL "$dev: warm-up read failed"
    done
    : >"$OUT_DIR/rates.txt"
    n=0
    while [ "$n" -lt "$SAMPLES" ]; do
        n=$((n + 1))
        t0=$(get_monotonic_ms)
        bytes=$(wc -c <"$dev" 2>/dev/null | tr -d ' ')
        t1=$(get_monotonic_ms)
        ms=$((t1 - t0))
        [ "$ms" -ge 1 ] || ms=1
        if [ "${bytes:-0}" -le 0 ]; then
            test_result_finish FAIL "$dev: sample $n read $bytes bytes, the measurement is invalid"
        fi
        rate=$((bytes * 1000 / 1024 / ms))
        printf '%s\t%s\t%s\t%s\t%s\n' "$dev" "$n" "$bytes" "$ms" "$rate" | tee -a "$OUT_DIR/kpi.tsv"
        printf '%s\n' "$rate" >>"$OUT_DIR/rates.txt"
    done
    sort -n "$OUT_DIR/rates.txt" >"$OUT_DIR/rates.sorted"
    min=$(awk 'NR == 1 { print $1 }' "$OUT_DIR/rates.sorted")
    max=$(awk '{ v = $1 } END { print v }' "$OUT_DIR/rates.sorted")
    med=$(awk '{ a[NR] = $1 } END { print a[int((NR + 1) / 2)] }' "$OUT_DIR/rates.sorted")
    log_info "KPI $dev retained_bytes=$bytes read_KBps median=$med min=$min max=$max (n=$SAMPLES)"
    if [ "$MIN_KBPS" -gt 0 ] && [ "$med" -lt "$MIN_KBPS" ]; then
        test_result_finish FAIL "$dev: median read rate $med KB/s is below the goal $MIN_KBPS KB/s (min $min, max $max)"
    fi
    test_result_record PASS "$dev: $bytes bytes retained, read median $med KB/s (min $min, max $max)"
done
test_result_finish
