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

# shellcheck disable=SC1090
. "$INIT_ENV" || exit 1
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh" || exit 1
# shellcheck disable=SC1091
. "$TOOLS/lib_strace.sh" || exit 1

TESTNAME="Strace_KPI"
RES_FILE="$PWD/${TESTNAME}.res"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

usage() {
    cat <<USAGE
Usage: $0 [options]
  --require-strace BOOL       fail instead of skip when strace is absent (default true)
  --samples N                 measured samples per mode (default 7)
  --warmup N                  warm-up runs per mode, not measured (default 2)
  --forks N                   child processes started by the workload (default 60)
  --max-overhead-pct V        optional goal: fail when median traced time exceeds this percent of the untraced median (empty = report only) (default )
  -h, --help                  show this help
USAGE
}

REQUIRE_STRACE="true"
SAMPLES="7"
WARMUP="2"
FORKS="60"
MAX_OVERHEAD_PCT=""
SUITE_PIDS=""

while [ $# -gt 0 ]; do
    case "$1" in
        --require-strace)
            [ $# -ge 2 ] || test_result_finish FAIL "--require-strace requires a value"
            REQUIRE_STRACE=$2
            shift 2
            ;;
        --samples)
            [ $# -ge 2 ] || test_result_finish FAIL "--samples requires a value"
            SAMPLES=$2
            shift 2
            ;;
        --warmup)
            [ $# -ge 2 ] || test_result_finish FAIL "--warmup requires a value"
            WARMUP=$2
            shift 2
            ;;
        --forks)
            [ $# -ge 2 ] || test_result_finish FAIL "--forks requires a value"
            FORKS=$2
            shift 2
            ;;
        --max-overhead-pct)
            [ $# -ge 2 ] || test_result_finish FAIL "--max-overhead-pct requires a value"
            MAX_OVERHEAD_PCT=$2
            shift 2
            ;;
        -h|--help)
            usage
            test_result_finish SKIP "help requested, nothing was run"
            ;;
        *)
            usage
            test_result_finish FAIL "Unknown option: $1"
            ;;
    esac
done
case "$SAMPLES" in
    ''|*[!0-9]*) test_result_finish FAIL "--samples must be an unsigned integer, got '$SAMPLES'" ;;
esac
case "$WARMUP" in
    ''|*[!0-9]*) test_result_finish FAIL "--warmup must be an unsigned integer, got '$WARMUP'" ;;
esac
case "$FORKS" in
    ''|*[!0-9]*) test_result_finish FAIL "--forks must be an unsigned integer, got '$FORKS'" ;;
esac

suite_cleanup() {
    for sc_pid in $SUITE_PIDS; do
        strace_stop "$sc_pid"
    done
    SUITE_PIDS=""
    strace_stop_sleeper
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=suite_cleanup

RUN_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Could not create a unique diagnostics directory"
WORK="$RUN_DIR/work"
mkdir -p "$WORK" || test_result_finish FAIL "Could not create $WORK"

capture_kernel_diagnostics() {
    scan_dmesg_errors "$RUN_DIR/kernel" "ptrace|strace" "" || true
    if [ "${DMESG_ACCESS_STATUS:-unavailable}" != "available" ]; then
        log_warn "Kernel-log diagnostics unavailable (status=${DMESG_ACCESS_STATUS:-unavailable})"
    fi
}

log_info "Starting $TESTNAME"
strace_prereq "$RUN_DIR" "$REQUIRE_STRACE"

# check_ok DESCRIPTION RC: record PASS/FAIL for a helper return code.
check_ok() {
    if [ "$2" -eq 0 ]; then
        test_result_record PASS "$1"
    else
        test_result_record FAIL "$1: $(strace_reason)"
    fi
}

[ "$SAMPLES" -ge 3 ] || test_result_finish FAIL "--samples must be at least 3"
[ "$FORKS" -ge 1 ] || test_result_finish FAIL "--forks must be at least 1"
case "$MAX_OVERHEAD_PCT" in
    ''|*[!0-9]*) [ -z "$MAX_OVERHEAD_PCT" ] || test_result_finish FAIL "--max-overhead-pct must be an unsigned integer or empty" ;;
esac
KPI_DIR="$PWD/results/$TESTNAME"
mkdir -p "$KPI_DIR"
TABLE="$KPI_DIR/kpi.tsv"
printf 'mode\tsample\tms\trecords\n' > "$TABLE"
WL="n=0; while [ \$n -lt $FORKS ]; do cat /dev/null; n=\$((n + 1)); done"
log_info "workload: sh -c '$WL' (build: base image, workload: $FORKS short-lived children)"

# measure MODE SAMPLE: print elapsed ms and set KPI_RECORDS.
measure() {
    m_start=$(get_monotonic_ms)
    m_rc=0
    if [ "$1" = plain ]; then
        strace_bounded 120 "$WORK/o" "$WORK/e" sh -c "$WL" || m_rc=$?
        KPI_RECORDS=0
    else
        strace_bounded 120 "$WORK/o" "$WORK/e" "$STRACE_BIN" -f -o "$WORK/kpi.log" -e trace=execve,openat,write -- sh -c "$WL" || m_rc=$?
        KPI_RECORDS=$(grep -c 'execve(' "$WORK/kpi.log" 2>/dev/null)
    fi
    m_end=$(get_monotonic_ms)
    KPI_MS=$((m_end - m_start))
    return "$m_rc"
}

invalid=0
plain_list=""
traced_list=""
rec_list=""
for mode in plain traced; do
    n=1
    while [ "$n" -le "$WARMUP" ]; do
        measure "$mode" 0 || true
        n=$((n + 1))
    done
    n=1
    while [ "$n" -le "$SAMPLES" ]; do
        rc=0
        measure "$mode" "$n" || rc=$?
        printf '%s\t%s\t%s\t%s\n' "$mode" "$n" "$KPI_MS" "$KPI_RECORDS" >> "$TABLE"
        log_info "sample mode=$mode n=$n ms=$KPI_MS execve_records=$KPI_RECORDS exit=$rc"
        if [ "$rc" -ne 0 ]; then
            invalid=$((invalid + 1))
        elif [ "$mode" = traced ] && [ "$KPI_RECORDS" -lt "$FORKS" ]; then
            log_info "traced run logged $KPI_RECORDS execve records for $FORKS children"
            strace_dump KPI-LOG "$WORK/kpi.log" 6
            invalid=$((invalid + 1))
        fi
        if [ "$mode" = plain ]; then
            plain_list="$plain_list $KPI_MS"
        else
            traced_list="$traced_list $KPI_MS"
            rec_list="$rec_list $KPI_RECORDS"
        fi
        n=$((n + 1))
    done
done

# shellcheck disable=SC2086
pmed=$(strace_median $plain_list)
# shellcheck disable=SC2086
tmed=$(strace_median $traced_list)
# shellcheck disable=SC2086
pmin=$(printf '%s\n' $plain_list | sort -n | sed -n '1p')
# shellcheck disable=SC2086
pmax=$(printf '%s\n' $plain_list | sort -n | tail -n 1)
# shellcheck disable=SC2086
tmin=$(printf '%s\n' $traced_list | sort -n | sed -n '1p')
# shellcheck disable=SC2086
tmax=$(printf '%s\n' $traced_list | sort -n | tail -n 1)
[ "$pmed" -ge 1 ] || pmed=1
[ "$tmed" -ge 1 ] || tmed=1
ratio_pct=$((tmed * 100 / pmed))
# shellcheck disable=SC2086
recmed=$(strace_median $rec_list)
rate=$((recmed * 1000 / tmed))
{
    printf 'metric\tunit\tmedian\tmin\tmax\n'
    printf 'untraced_time\tms\t%s\t%s\t%s\n' "$pmed" "$pmin" "$pmax"
    printf 'traced_time\tms\t%s\t%s\t%s\n' "$tmed" "$tmin" "$tmax"
    printf 'traced_over_untraced\tpercent\t%s\t-\t-\n' "$ratio_pct"
    printf 'execve_records_rate\trecords/s\t%s\t-\t-\n' "$rate"
} > "$KPI_DIR/summary.tsv"
log_info "KPI summary (workload $FORKS forks, $SAMPLES samples, warm-up $WARMUP):"
while IFS= read -r line; do
    log_info "KPI $line"
done < "$KPI_DIR/summary.tsv"

if [ "$invalid" -ne 0 ]; then
    test_result_record FAIL "$invalid measurement(s) invalid (non-zero exit or too few execve records), KPI not trustworthy"
else
    test_result_record PASS "measured untraced median ${pmed}ms and traced median ${tmed}ms (${ratio_pct}% of untraced), ${rate} execve records/s"
fi
if [ -n "$MAX_OVERHEAD_PCT" ]; then
    if [ "$ratio_pct" -le "$MAX_OVERHEAD_PCT" ]; then
        test_result_record PASS "traced/untraced ${ratio_pct}% within goal ${MAX_OVERHEAD_PCT}%"
    else
        test_result_record FAIL "traced/untraced ${ratio_pct}% exceeds goal ${MAX_OVERHEAD_PCT}%"
    fi
fi

capture_kernel_diagnostics
test_result_finish
