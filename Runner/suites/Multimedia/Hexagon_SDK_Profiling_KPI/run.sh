#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# shellcheck disable=SC2034 # CLI_DOMAIN_NAME is consumed by lib_fastrpc.sh
# Hexagon SDK profiling example validation (one variant per invocation).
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
# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_diag.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_hexagon_profiling.sh"

TESTNAME="Hexagon_SDK_Profiling_KPI"
SDK_DIR=""
APP_DIR=""
EXAMPLE_NAME="profiling"
SKEL_NAME="libprofiling_skel.so"
TIMEOUT="120"
PD_MODE="both"
CLI_DOMAIN_NAME=""
# Consumed by lib_fastrpc.sh resolve_domains_to_test and requested_pds.
# shellcheck disable=SC2034
CLI_DOMAIN=""
# shellcheck disable=SC2034
DOMAIN_MODE="all-supported"
# shellcheck disable=SC2034
UNSIGNED_PD_FLAG=0
SAMPLES="5"
GOAL_US=""

RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) ;;
        -*) [ "$#" -ge 2 ] || test_result_finish FAIL "$TESTNAME: option $1 needs a value" ;;
    esac
    case "$1" in
        --sdk-dir) SDK_DIR="$2"; shift ;;
        --app-dir) APP_DIR="$2"; shift ;;
        --example) EXAMPLE_NAME="$2"; shift ;;
        --skel) SKEL_NAME="$2"; shift ;;
        --domain-name) CLI_DOMAIN_NAME="$2"; shift ;;
        --pd-mode) PD_MODE="$2"; shift ;;
        --timeout) TIMEOUT="$2"; shift ;;
        --samples) SAMPLES="$2"; shift ;;
        --goal-us) GOAL_US="$2"; shift ;;
        -h|--help) echo "Usage: $0 [--sdk-dir D] [--app-dir D] [--example N] [--skel F] [--domain-name N] [--pd-mode M] [--timeout S] [--samples N] [--goal-us US]"; exit 0 ;;
        *) test_result_finish FAIL "$TESTNAME: unknown option $1" ;;
    esac
    shift
done
case "$PD_MODE" in
    both|signed-only|unsigned-only) ;;
    *) test_result_finish FAIL "$TESTNAME: invalid --pd-mode '$PD_MODE'" ;;
esac
case "$TIMEOUT" in
    ''|*[!0-9]*|0*) test_result_finish FAIL "$TESTNAME: --timeout must be a positive integer without leading zeros, got '$TIMEOUT'" ;;
esac
case "$SAMPLES" in
    ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME: --samples must be a positive integer, got '$SAMPLES'" ;;
esac
case "$GOAL_US" in
    '') ;;
    *[!0-9.]*|.*|*.|*.*.*) test_result_finish FAIL "$TESTNAME: --goal-us must be numeric, got '$GOAL_US'" ;;
    [0-9]*) ;;
    *) test_result_finish FAIL "$TESTNAME: --goal-us must be numeric, got '$GOAL_US'" ;;
esac

RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence directory"
KPI_FILE="$RESULT_DIR/kpi.tsv"
printf 'variant\tdomain\tpd\tmetric\tmin_us\tmedian_us\tmax_us\tcalls\n' >"$KPI_FILE"
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM
if [ "$(id -u)" -ne 0 ]; then
    test_result_finish SKIP "$TESTNAME: not root, FastRPC endpoints need root"
fi
hexprof_prepare
ran=0
for d in $DOMAINS; do
    dn="$(domain_to_name "$d")"
    if ! fastrpc_domain_ready "$d"; then
        test_result_record SKIP "$dn: domain not ready"
        continue
    fi
    pds="$(effective_pds_for_domain "$d")"
    if [ -z "$pds" ]; then
        test_result_record SKIP "$dn: requested PD mode $PD_MODE unsupported by this domain"
        continue
    fi
    kmark=$(kernel_log_mark 2>/dev/null) || kmark=""
    for pd in $pds; do
        ran=$((ran + 1))
        hexprof_run_one default "$d" "$pd" >/dev/null 2>&1 || true
        s=1
        bad=""
        : >"$RESULT_DIR/medians_${dn}_pd${pd}.txt"
        while [ "$s" -le "$SAMPLES" ]; do
            if ! hexprof_run_one default "$d" "$pd"; then
                bad="sample $s: $RUN_REASON"
                break
            fi
            echo "$MED_HLOS" >>"$RESULT_DIR/medians_${dn}_pd${pd}.txt"
            s=$((s + 1))
        done
        if [ -n "$bad" ]; then
            test_result_record FAIL "$dn pd$pd measurement invalid, $bad"
            continue
        fi
        awk '{ print $1, $1, $1, $1 }' "$RESULT_DIR/medians_${dn}_pd${pd}.txt" >"$RESULT_DIR/m.tmp"
        stat="$(hexprof_stat "$RESULT_DIR/m.tmp" 2)"
        k_min=$(printf '%s\n' "$stat" | cut -d ' ' -f 1)
        k_med=$(printf '%s\n' "$stat" | cut -d ' ' -f 2)
        k_max=$(printf '%s\n' "$stat" | cut -d ' ' -f 3)
        k_n=$(printf '%s\n' "$stat" | cut -d ' ' -f 4)
        log_info "[KPI] workload=profiling-example build=overlay domain=$dn pd=$pd metric=hlos_roundtrip_median_of_medians unit=us warmup=1 samples=$k_n min=$k_min median=$k_med max=$k_max"
        printf 'summary\t%s\tpd%s\thlos_median_of_medians\t%s\t%s\t%s\t%s\n' "$dn" "$pd" "$k_min" "$k_med" "$k_max" "$k_n" >>"$KPI_FILE"
        if [ -n "$GOAL_US" ] && ! hexprof_ratio_ok "$k_med" "$GOAL_US" le 0; then
            test_result_record FAIL "$dn pd$pd median round trip ${k_med}us exceeds goal ${GOAL_US}us"
        else
            test_result_record PASS "$dn pd$pd median round trip ${k_med}us (min $k_min, max $k_max, $k_n samples)"
        fi
    done
    kreason=$(fastrpc_kernel_window_check "$kmark" "$d" "$RESULT_DIR/kfaults_${dn}" "$dn Hexagon profiling runs")
    case $? in
        0) log_info "[HEXPROF] $dn: no FastRPC/DSP kernel fault or DSP crash in the run window" ;;
        *) test_result_record FAIL "$dn: $kreason" ;;
    esac
done
sed -n '1,80p' "$KPI_FILE" | sed 's/^/[KPI-TABLE] /'
if [ "$ran" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "$TESTNAME: no domain was runnable for the requested PD mode"
fi
test_result_finish
