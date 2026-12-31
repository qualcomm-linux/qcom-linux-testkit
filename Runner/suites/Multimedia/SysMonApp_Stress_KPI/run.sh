#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Warm-up plus repeated samples per test, median/min/max of bandwidth or rate with units.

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
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_sysmon.sh"

TESTNAME="SysMonApp_Stress_KPI"
# shellcheck disable=SC2034 # read by lib_sysmon.sh
SYSMON_SUITE_DIR="$SCRIPT_DIR"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=sysmon_cleanup
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

sysmon_defaults
SM_TESTS="8 9 14 16"
sysmon_parse_args "$@"
sysmon_prepare

# WARMUP unmeasured runs, then SAMPLES measured runs per test. Each run must
# pass and report a bandwidth or rate; median, min and max are tabulated.
tsv="$SM_OUT/sysmon_kpi.tsv"
printf 'test\tmedian\tmin\tmax\tsamples\tunit\n' >"$tsv"
for t in $SM_TESTS; do
    n=0
    ok=1
    unit=""
    : >"$SM_OUT/kpi_$t.txt"
    while [ "$n" -lt "$SM_WARMUP" ]; do
        n=$((n + 1))
        sysmon_run_test "warm${n}_$t" "$t"
        if [ "$SM_WIN_RC" -ne 0 ] || [ "$SM_VERDICT" != PASS ]; then
            test_result_record FAIL "kpi test $t warm-up $n: verdict $SM_VERDICT ($SM_REASON), kernel window: ${SM_WIN_REASON:-clean}"
            ok=0
            break
        fi
        if [ -z "$SM_KPI" ]; then
            test_result_record FAIL "kpi test $t warm-up $n: measurement invalid: no rate in the output (kpi-re '$SM_KPI_RE'), see $SM_OUT/warm${n}_$t.log"
            ok=0
            break
        fi
    done
    n=0
    while [ "$ok" -eq 1 ] && [ "$n" -lt "$SM_SAMPLES" ]; do
        n=$((n + 1))
        sysmon_run_test "s${n}_$t" "$t"
        if [ "$SM_WIN_RC" -ne 0 ] || [ "$SM_VERDICT" != PASS ]; then
            test_result_record FAIL "kpi test $t sample $n: verdict $SM_VERDICT ($SM_REASON), kernel window: ${SM_WIN_REASON:-clean}"
            ok=0
        elif [ -z "$SM_KPI" ]; then
            test_result_record FAIL "kpi test $t sample $n: no bandwidth or rate in the output (kpi-re '$SM_KPI_RE'), measurement invalid"
            ok=0
        elif [ -n "$unit" ] && [ "$unit" != "$SM_UNIT" ]; then
            test_result_record FAIL "kpi test $t sample $n: unit changed from $unit to $SM_UNIT"
            ok=0
        else
            unit="$SM_UNIT"
            printf '%s\n' "$SM_KPI" >>"$SM_OUT/kpi_$t.txt"
            log_info "SAMPLE test=$t n=$n value=$SM_KPI $SM_UNIT"
        fi
    done
    [ "$ok" -eq 1 ] || continue
    stats=$(sysmon_stats "$SM_OUT/kpi_$t.txt") || stats=""
    if [ -z "$stats" ]; then
        test_result_record FAIL "kpi test $t: no samples collected"
        continue
    fi
    # shellcheck disable=SC2086 # three numbers split on purpose
    set -- $stats
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$t" "$1" "$2" "$3" "$4" "$unit" >>"$tsv"
    log_info "KPI test=$t median=$1 min=$2 max=$3 samples=$4 unit=$unit"
    goal_note=""
    [ -z "$SM_GOAL_MIN" ] || goal_note=", goal $SM_GOAL_MIN met"
    if [ -n "$SM_GOAL_MIN" ] && sysmon_num_lt "$1" "$SM_GOAL_MIN"; then
        test_result_record FAIL "kpi test $t: median $1 $unit is below the goal $SM_GOAL_MIN"
    else
        test_result_record PASS "kpi test $t: median $1 min $2 max $3 $unit over $4 samples$goal_note"
    fi
done
log_info "KPI table ($tsv), workload: sysMonApp stress tests on $SM_DOMAIN:"
log_file_with_label KPI-TABLE "$tsv" 60

sysmon_thermal_report
test_result_finish
