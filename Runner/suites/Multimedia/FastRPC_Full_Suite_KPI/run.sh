#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC_Full_Suite_KPI: wall time of the complete test list per domain and PD, warm-up discarded, median/min/max.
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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_diag.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_fastrpc_fullsuite.sh"

TESTNAME="FastRPC_Full_Suite_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

if ! ffs_parse_args "$@"; then
    ffs_usage
    test_result_finish FAIL "$TESTNAME invalid command line: $FFS_ARG_ERR"
fi
if [ "$FFS_ARG_HELP" -eq 1 ]; then
    echo "Usage: $0 [options]"
    ffs_usage
    test_result_finish SKIP "help requested, no test was run"
fi
cd "$SCRIPT_DIR" || test_result_finish FAIL "cannot enter $SCRIPT_DIR"

ffs_prepare "$TESTNAME"
table="$FFS_OUT/kpi_results.csv"
echo "group,tests,samples,min_ms,median_ms,max_ms" >"$table"
log_info "[FFS] suite=$TESTNAME level=kpi workload=fastrpc_test full list samples=$FFS_SAMPLES warmup=$FFS_WARMUP goal_median=${FFS_GOAL_S}s (0 = report only) build=$(uname -r)"
for combo in $FFS_COMBOS; do
    tag0="$(ffs_combo_tag "$combo")"
    samples="$FFS_OUT/$tag0.samples"
    : >"$samples"
    w=1
    valid=1
    tests_n=0
    while [ "$w" -le "$FFS_WARMUP" ]; do
        ffs_run_group "$combo" "warm$w"
        if [ "$FFS_VERDICT" != PASS ]; then
            valid=0
            ffs_record "$FFS_VERDICT" "warm-up of $tag0 did not pass, measurement invalid: $FFS_REASON"
            break
        fi
        w=$((w + 1))
    done
    s=1
    while [ "$valid" -eq 1 ] && [ "$s" -le "$FFS_SAMPLES" ]; do
        if ffs_deadline_reached; then
            ffs_record FAIL "run deadline ${FFS_DEADLINE}s reached with $((s - 1)) of $FFS_SAMPLES samples of $tag0"
            valid=0
            break
        fi
        ffs_run_group "$combo" "s$s"
        if [ "$FFS_VERDICT" != PASS ]; then
            valid=0
            ffs_record "$FFS_VERDICT" "sample $s of $tag0 did not pass, measurement invalid: $FFS_REASON"
            break
        fi
        tests_n=$((FFS_N_PASS + FFS_N_SKIP))
        echo "$FFS_ELAPSED_MS" >>"$samples"
        log_info "[FFS-KPI] $tag0 sample=$s elapsed_ms=$FFS_ELAPSED_MS tests=$tests_n"
        s=$((s + 1))
    done
    [ "$valid" -eq 1 ] || continue
    mn="$(sort -n "$samples" | head -n 1)"
    mx="$(sort -n "$samples" | tail -n 1)"
    md="$(ffs_median "$samples")"
    echo "$tag0,$tests_n,$FFS_SAMPLES,$mn,$md,$mx" >>"$table"
    log_info "[FFS-KPI] $tag0 tests=$tests_n samples=$FFS_SAMPLES min=${mn}ms median=${md}ms max=${mx}ms"
    if [ "$FFS_GOAL_S" -gt 0 ] && [ "$md" -gt $((FFS_GOAL_S * 1000)) ]; then
        test_result_record FAIL "$tag0 median ${md} ms exceeds the goal ${FFS_GOAL_S} s"
    else
        test_result_record PASS "$tag0 median ${md} ms (min ${mn}, max ${mx}) over $FFS_SAMPLES samples"
    fi
done
log_info "[FFS-KPI] results table $table:"
cat "$table"
test_result_finish
