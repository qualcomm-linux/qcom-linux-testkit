#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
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

TESTNAME="Hexagon_SDK_Profiling_Validation"
VARIANT="${VARIANT:-default}"
SDK_EXAMPLES_DIR="${SDK_EXAMPLES_DIR:-/opt/hexagon-sdk-examples}"
SDK_EXAMPLES_URL="${SDK_EXAMPLES_URL:-}"
EXAMPLE_NAME="${EXAMPLE_NAME:-profiling}"
SKEL_NAME="${SKEL_NAME:-libprofiling_skel.so}"
TOLERANCE_PCT="${TOLERANCE_PCT:-20}"
TIMEOUT="${TIMEOUT:-120}"
PD_MODE="${PD_MODE:-both}"
FLAG_UNCACHED="${FLAG_UNCACHED:---uncached}"
FLAG_POWERBOOST="${FLAG_POWERBOOST:---powerboost}"
FLAG_ION_DISABLE="${FLAG_ION_DISABLE:---disable_ion}"
FLAG_CHECK_MEM="${FLAG_CHECK_MEM:---check_mem}"
CLI_DOMAIN_NAME="${DOMAIN_NAME:-}"
# Consumed by lib_fastrpc.sh resolve_domains_to_test and requested_pds.
# shellcheck disable=SC2034
CLI_DOMAIN=""
# shellcheck disable=SC2034
DOMAIN_MODE="all-supported"
# shellcheck disable=SC2034
UNSIGNED_PD_FLAG=0

usage() {
    cat <<USAGE
Usage: $0 [--variant default|uncached|powerboost|ion_disable|check_mem]
          [--sdk-dir DIR] [--sdk-url URL] [--example NAME] [--skel FILE]
          [--domain-name NAME] [--pd-mode both|signed-only|unsigned-only]
          [--tolerance-pct N] [--timeout SEC]
Env equivalents: VARIANT SDK_EXAMPLES_DIR SDK_EXAMPLES_URL EXAMPLE_NAME
SKEL_NAME DOMAIN_NAME PD_MODE TOLERANCE_PCT TIMEOUT FLAG_UNCACHED
FLAG_POWERBOOST FLAG_ION_DISABLE FLAG_CHECK_MEM
USAGE
}

# Pre-scan for the variant so the result file name is known before parsing.
prev=""
for a in "$@"; do
    [ "$prev" = "--variant" ] && VARIANT="$a"
    prev="$a"
done
case "$VARIANT" in
    default|uncached|powerboost|ion_disable|check_mem) ;;
    *) VARIANT="default" ;;
esac
RES_FILE="$SCRIPT_DIR/${TESTNAME}_${VARIANT}.res"
test_result_init "${TESTNAME}_${VARIANT}" "$RES_FILE" || exit 1

while [ $# -gt 0 ]; do
    case "$1" in
        --variant) shift; [ $# -gt 0 ] || test_result_finish FAIL "$TESTNAME: --variant needs a value"; VARIANT="$1" ;;
        --sdk-dir) SDK_EXAMPLES_DIR="${2:-}"; shift ;;
        --sdk-url) SDK_EXAMPLES_URL="${2:-}"; shift ;;
        --example) EXAMPLE_NAME="${2:-}"; shift ;;
        --skel) SKEL_NAME="${2:-}"; shift ;;
        --domain-name) CLI_DOMAIN_NAME="${2:-}"; shift ;;
        --pd-mode) PD_MODE="${2:-}"; shift ;;
        --tolerance-pct) TOLERANCE_PCT="${2:-}"; shift ;;
        --timeout) TIMEOUT="${2:-}"; shift ;;
        -h|--help) usage; test_result_finish SKIP "$TESTNAME: help requested" ;;
        *) usage; test_result_finish FAIL "$TESTNAME: unknown option $1" ;;
    esac
    shift
done

case "$VARIANT" in
    default|uncached|powerboost|ion_disable|check_mem) ;;
    *) test_result_finish FAIL "$TESTNAME: invalid variant '$VARIANT'" ;;
esac
case "$PD_MODE" in
    both|signed-only|unsigned-only) ;;
    *) test_result_finish FAIL "$TESTNAME: invalid --pd-mode '$PD_MODE'" ;;
esac
case "$TOLERANCE_PCT" in
    ''|*[!0-9]*) test_result_finish FAIL "$TESTNAME: --tolerance-pct must be a non-negative integer, got '$TOLERANCE_PCT'" ;;
esac
case "$TIMEOUT" in
    ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME: --timeout must be a positive integer, got '$TIMEOUT'" ;;
esac

RESULT_DIR=$(test_create_run_directory "$PWD/results/${TESTNAME}_${VARIANT}") || test_result_finish FAIL "Cannot create evidence directory"
KPI_FILE="$RESULT_DIR/kpi.tsv"
printf 'variant\tdomain\tpd\tmetric\tmin_us\tmedian_us\tmax_us\tcalls\n' >"$KPI_FILE"
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

log_info "[HEXPROF] variant=$VARIANT sdk_dir=$SDK_EXAMPLES_DIR example=$EXAMPLE_NAME skel=$SKEL_NAME tolerance_pct=$TOLERANCE_PCT timeout=${TIMEOUT}s pd_mode=$PD_MODE domain_name=${CLI_DOMAIN_NAME:-auto}"

if [ "$(id -u)" -ne 0 ]; then
    test_result_finish SKIP "$TESTNAME: not root, FastRPC endpoints need root"
fi

hexprof_prepare

dmesg_before_lines=$(dmesg 2>/dev/null | wc -l)
case "$dmesg_before_lines" in ''|*[!0-9]*) dmesg_before_lines=0 ;; esac

ran=0
for d in $DOMAINS; do
    dn="$(domain_to_name "$d")"
    if ! fastrpc_domain_ready "$d"; then
        test_result_record SKIP "$dn: domain not ready (remoteproc not running or healthcheck not ready)"
        continue
    fi
    pds="$(effective_pds_for_domain "$d")"
    if [ -z "$pds" ]; then
        test_result_record SKIP "$dn: requested PD mode $PD_MODE unsupported by this domain"
        continue
    fi
    for pd in $pds; do
        ran=$((ran + 1))
        if [ "$VARIANT" != "default" ]; then
            if ! hexprof_run_one default "$d" "$pd"; then
                hexprof_record_failure "$dn pd$pd default baseline: $RUN_REASON"
                continue
            fi
            base_med="$MED_HLOS"
        fi
        if ! hexprof_run_one "$VARIANT" "$d" "$pd"; then
            hexprof_record_failure "$dn pd$pd $VARIANT: $RUN_REASON"
            continue
        fi
        tag="${VARIANT}_${dn}_pd${pd}"
        case "$VARIANT" in
            powerboost)
                if hexprof_ratio_ok "$MED_HLOS" "$base_med" le "$TOLERANCE_PCT"; then
                    test_result_record PASS "$dn pd$pd powerboost median ${MED_HLOS}us not slower than default ${base_med}us beyond ${TOLERANCE_PCT}%"
                else
                    test_result_record FAIL "$dn pd$pd powerboost median ${MED_HLOS}us slower than default ${base_med}us beyond ${TOLERANCE_PCT}%"
                fi
                ;;
            uncached)
                if hexprof_ratio_ok "$MED_HLOS" "$base_med" ge "$TOLERANCE_PCT"; then
                    test_result_record PASS "$dn pd$pd uncached median ${MED_HLOS}us not faster than cached ${base_med}us beyond ${TOLERANCE_PCT}%"
                else
                    test_result_record FAIL "$dn pd$pd uncached median ${MED_HLOS}us faster than cached ${base_med}us beyond ${TOLERANCE_PCT}%"
                fi
                ;;
            check_mem)
                hexprof_leak_check "$RESULT_DIR/run_${tag}.log"
                case $? in
                    0) test_result_record PASS "$dn pd$pd memory check reports no leak" ;;
                    1) test_result_record FAIL "$dn pd$pd memory check reports a leak, see $RESULT_DIR/run_${tag}.log" ;;
                    *) test_result_record SKIP "$dn pd$pd memory-check report format not recognised (no leak or no-leak line) in $RESULT_DIR/run_${tag}.log; format unconfirmed" ;;
                esac
                ;;
            *)
                test_result_record PASS "$dn pd$pd $VARIANT: every call completed with positive timings"
                ;;
        esac
    done
done

dmesg 2>/dev/null | tail -n +"$((dmesg_before_lines + 1))" >"$RESULT_DIR/dmesg_after.log"
if kernel_fault_report "$RESULT_DIR/dmesg_after.log" 'fastrpc|adsprpc|cdsp|adsp|remoteproc|qcom_q6v5' "$RESULT_DIR" "the Hexagon profiling run"; then
    test_result_record FAIL "kernel fault attributed to FastRPC/DSP during $VARIANT run, see $RESULT_DIR/kernel-faults.log"
fi
log_info "[KPI-TABLE] $KPI_FILE"
sed -n '1,60p' "$KPI_FILE" | while IFS= read -r l; do printf '[KPI-TABLE] %s\n' "$l"; done

if [ "$ran" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "$TESTNAME: no domain was runnable for the requested PD mode"
fi
test_result_finish
