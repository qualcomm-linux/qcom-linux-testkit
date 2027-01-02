#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# TMC_Crash_Trace_Retention_KPI: debug build measurement of the retained TMC
# trace device (/dev/crash_<sink>): retained size and read throughput over
# SAMPLES full reads after WARMUP reads, median/min/max in KB/s. DESTRUCTIVE
# phased suite: arm runs TMC_Crash_Trace_Retention --phase arm, the YAML's
# trigger step panics the target, verify measures in the next boot (FAIL when
# the triggered crash left no retained device, SKIP with the arm reason when
# nothing was armed). The verdict rests on integrity (non-empty, the same size
# on every read); MIN_KBPS (0 = report only) is an optional rate goal.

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
PHASE="auto"
KIND="etm"
STATE_DIR=""
CRASH_DELAY=20
RETENTION_RUN="$SCRIPT_DIR/../TMC_Crash_Trace_Retention/run.sh"
SAMPLES=7
WARMUP=2
MIN_KBPS=0

usage() {
    cat <<EOF2
Usage: $0 [--phase arm|verify|auto] [--source-kind etm|stm] [--state-dir DIR]
          [--crash-delay SEC] [--samples N] [--warmup N] [--min-kbps KBPS]
          [--dev-dir DIR] [--help]
DESTRUCTIVE phased suite: arm runs TMC_Crash_Trace_Retention --phase arm into
--state-dir, the YAML's next step runs its --phase trigger (panic), verify runs
after the reset. auto: verify after a triggered crash, else arm.
Full reads of every /dev/crash_tmc_*; reports retained bytes and KB/s median/min/max.
--min-kbps 0 (default) only reports.
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples|--warmup|--min-kbps|--dev-dir|--phase|--source-kind|--state-dir|--crash-delay)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --samples) SAMPLES=$2 ;;
                --warmup) WARMUP=$2 ;;
                --min-kbps) MIN_KBPS=$2 ;;
                --dev-dir) DEV_DIR=$2 ;;
                --phase) PHASE=$2 ;;
                --source-kind) KIND=$2 ;;
                --state-dir) STATE_DIR=$2 ;;
                --crash-delay) CRASH_DELAY=$2 ;;
            esac
            shift 2
            ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
for v in "$SAMPLES" "$WARMUP" "$MIN_KBPS" "$CRASH_DELAY"; do
    case "$v" in
        ''|*[!0-9]*) test_result_finish FAIL "numeric options must be decimal numbers, got '$v'" ;;
    esac
done
[ "$SAMPLES" -ge 1 ] || test_result_finish FAIL "--samples must be at least 1"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk cat sort wc; then
    test_result_finish SKIP "Image-provided utilities are unavailable (awk cat sort wc)"
fi
case "$PHASE" in
    arm|verify|auto) ;;
    *) test_result_finish FAIL "--phase must be arm, verify or auto, got '$PHASE'" ;;
esac
case "$KIND" in
    etm|stm) ;;
    *) test_result_finish FAIL "--source-kind must be etm or stm, got '$KIND'" ;;
esac
[ -n "$STATE_DIR" ] || STATE_DIR="/var/tmp/$TESTNAME-$KIND"
[ -x "$RETENTION_RUN" ] || test_result_finish FAIL "$RETENTION_RUN is missing or not executable"
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM
# Seed the wall clock once (RTC, then the kernel build time) so log and evidence
# timestamps are usable; durations and deadlines stay monotonic.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
log_info "Test: $TESTNAME phase=$PHASE kind=$KIND state=$STATE_DIR kernel $(uname -r 2>/dev/null)"
tcr_retained_phase "$PHASE" "$KIND" "$STATE_DIR" "$CRASH_DELAY" "$RETENTION_RUN"
tcr_require_retained "$DEV_DIR"
devs=$TCR_RETAINED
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
    first_bytes=""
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
        # The retained buffer is static after the crash: every full read must return the same size.
        [ -n "$first_bytes" ] || first_bytes=$bytes
        if [ "$bytes" -ne "$first_bytes" ]; then
            test_result_finish FAIL "$dev: sample $n read $bytes bytes, sample 1 read $first_bytes, the retained size changed between reads"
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
    if [ "$MIN_KBPS" -gt 0 ]; then
        goal="goal $MIN_KBPS KB/s met"
    else
        goal="rate report-only, no --min-kbps goal"
    fi
    test_result_record PASS "$dev: $bytes bytes retained in each of $SAMPLES reads, read median $med KB/s (min $min, max $max; $goal)"
done
test_result_finish
