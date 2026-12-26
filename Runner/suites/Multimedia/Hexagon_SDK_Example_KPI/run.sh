#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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
# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_hexagon_sdk.sh"

TESTNAME="Hexagon_SDK_Example_KPI"
hsdk_prescan_example "$@"
RES_FILE="$SCRIPT_DIR/${TESTNAME}_${HSDK_EXAMPLE}.res"
test_result_init "${TESTNAME}_${HSDK_EXAMPLE}" "$RES_FILE" || exit 1
LOG_ROOT="$SCRIPT_DIR/results/${TESTNAME}_${HSDK_EXAMPLE}"
mkdir -p "$LOG_ROOT" || test_result_finish FAIL "$TESTNAME FAIL - cannot create evidence directory $LOG_ROOT"
WARMUP="${WARMUP:-2}"
SAMPLES="${SAMPLES:-10}"
GOAL_MAX_WALL_MS="${GOAL_MAX_WALL_MS:-}"
GOAL_MAX_VALUE="${GOAL_MAX_VALUE:-}"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

KPI: warm-up then SAMPLES verified runs per domain and PD, reporting median/min/max of the wall time and of the cycles/time figure the example prints.

Options:
  --example <name>        benchmark|calculator_plus|corner_detect|image_dspq|qhl|qhl_hvx|ubwcdma|run_main_on_hexagon|version (default: calculator_plus)
  --sdk-dir <dir>         Directory with the Hexagon SDK example binaries and skeletons (default: /opt/hexagon-sdk-examples)
  --sdk-url <url>         Archive fetched with extract_tar_from_url when --sdk-dir is absent
  --args <template>       Example arguments, @DOMAIN@ and @PD@ are substituted (default: -d @DOMAIN@ -U @PD@)
  --success-regex <ere>   Success line, case-insensitive (default depends on the example)
  --domain-name <name>    Run one DSP domain only (adsp|cdsp|cdsp1|gdsp0|...), default: every discovered domain
  --pd-mode <both|signed-only|unsigned-only>  (default: both)
  --repeat <n>            Runs per domain and PD (default: 1)
  --timeout <s>           Timeout of each example run (default: 120)
  --healthcheck-timeout <s>  Timeout of fastrpc-healthcheck (default: 15)
  --warmup <n>            Discarded warm-up runs (default: 2)
  --samples <n>           Measured runs (default: 10)
  --goal-max-wall-ms <n>  Optional goal for the median wall time
  --goal-max-value <n>    Optional goal for the median reported cycles/time value
  -h, --help              Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --warmup)
            [ $# -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL - option $1 needs a value"
            WARMUP="$2"
            shift 2
            ;;
        --samples)
            [ $# -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL - option $1 needs a value"
            SAMPLES="$2"
            shift 2
            ;;
        --goal-max-wall-ms)
            [ $# -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL - option $1 needs a value"
            GOAL_MAX_WALL_MS="$2"
            shift 2
            ;;
        --goal-max-value)
            [ $# -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL - option $1 needs a value"
            GOAL_MAX_VALUE="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            hsdk_parse_common "$#" "$1" "${2:-}"
            hp_rc=$?
            if [ "$hp_rc" -eq 0 ]; then
                shift 2
            elif [ "$hp_rc" -eq 2 ]; then
                test_result_finish FAIL "$TESTNAME FAIL - option $1 needs a value"
            else
                usage
                test_result_finish FAIL "$TESTNAME FAIL - unknown option: $1"
            fi
            ;;
    esac
done

hsdk_is_uint "$WARMUP" || test_result_finish FAIL "$TESTNAME FAIL - --warmup must be a number, got '$WARMUP'"
hsdk_is_posint "$SAMPLES" || test_result_finish FAIL "$TESTNAME FAIL - --samples must be a positive integer, got '$SAMPLES'"
if [ -n "$GOAL_MAX_WALL_MS" ] && ! hsdk_is_posint "$GOAL_MAX_WALL_MS"; then
    test_result_finish FAIL "$TESTNAME FAIL - --goal-max-wall-ms must be a positive integer, got '$GOAL_MAX_WALL_MS'"
fi


trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

hsdk_prepare "$LOG_ROOT"

uptime_cs() {
    awk '{ printf "%d", $1 * 100 }' /proc/uptime
}
TABLE="$LOG_ROOT/kpi.tsv"
printf 'domain\tpd\tsample\twall_ms\treported_value\treported_unit\n' >"$TABLE"
mkdir -p "$PWD/results" 2>/dev/null || true
log_info "[HSDK-KPI] workload=$HSDK_EXAMPLE warmup=$WARMUP samples=$SAMPLES (Config 2/overlay build)"
for pair in $HSDK_MATRIX; do
    d=${pair%%:*}
    pd=${pair##*:}
    dname=$(domain_to_name "$d")
    wall="$LOG_ROOT/wall_${dname}_${pd}.txt"
    rep="$LOG_ROOT/rep_${dname}_${pd}.txt"
    : >"$wall"
    : >"$rep"
    unit=""
    bad=""
    n=1
    total=$((WARMUP + SAMPLES))
    while [ "$n" -le "$total" ]; do
        tag="${dname}_pd${pd}_s${n}"
        hsdk_klog_begin
        t0=$(uptime_cs)
        hsdk_exec "$tag" "$d" "$pd" "$LOG_ROOT"
        t1=$(uptime_cs)
        jreason=$(hsdk_judge "$tag" "$LOG_ROOT") || bad="$jreason"
        if kreason=$(hsdk_klog_check "$tag" "$LOG_ROOT"); then
            :
        else
            bad="$bad; $kreason"
        fi
        if [ -n "$bad" ]; then
            log_file_with_label EXAMPLE-OUT "$LOG_ROOT/$tag.log" 40
            test_result_record FAIL "$HSDK_EXAMPLE $dname pd=$pd sample $n invalid: ${bad#; }, log $LOG_ROOT/$tag.log"
            break
        fi
        ms=$(( (t1 - t0) * 10 ))
        m=$(hsdk_metric "$tag" "$LOG_ROOT")
        mv=${m%% *}
        mu=${m#* }
        [ -n "$m" ] || { mv=""; mu=""; }
        if [ "$n" -le "$WARMUP" ]; then
            log_info "[HSDK-KPI-WARMUP] $tag wall_ms=$ms reported='${m:-none}'"
        else
            log_info "[HSDK-KPI-SAMPLE] $tag wall_ms=$ms reported='${m:-none}'"
            echo "$ms" >>"$wall"
            [ -z "$mv" ] || echo "$mv" >>"$rep"
            [ -n "$unit" ] || unit="$mu"
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$dname" "$pd" "$((n - WARMUP))" "$ms" "$mv" "$mu" >>"$TABLE"
        fi
        n=$((n + 1))
    done
    [ -z "$bad" ] || continue
    wmed=$(hsdk_median "$wall")
    wmin=$(sort -n "$wall" | head -n 1)
    wmax=$(sort -n "$wall" | tail -n 1)
    log_info "[HSDK-KPI-RESULT] $HSDK_EXAMPLE $dname pd=$pd wall_ms median=$wmed min=$wmin max=$wmax samples=$SAMPLES (clock resolution 10 ms)"
    kpi_ok=1
    if [ -n "$GOAL_MAX_WALL_MS" ] && [ "$wmed" -gt "$GOAL_MAX_WALL_MS" ] 2>/dev/null; then
        test_result_record FAIL "$HSDK_EXAMPLE $dname pd=$pd median wall time ${wmed} ms exceeds the goal $GOAL_MAX_WALL_MS ms"
        kpi_ok=0
    fi
    if [ -s "$rep" ]; then
        rmed=$(hsdk_median "$rep")
        rmin=$(sort -n "$rep" | head -n 1)
        rmax=$(sort -n "$rep" | tail -n 1)
        log_info "[HSDK-KPI-RESULT] $HSDK_EXAMPLE $dname pd=$pd reported_$unit median=$rmed min=$rmin max=$rmax"
        if [ -n "$GOAL_MAX_VALUE" ] && awk -v v="$rmed" -v g="$GOAL_MAX_VALUE" 'BEGIN { exit !(v > g) }'; then
            test_result_record FAIL "$HSDK_EXAMPLE $dname pd=$pd median reported $unit $rmed exceeds the goal $GOAL_MAX_VALUE"
            kpi_ok=0
        fi
    elif [ -n "$GOAL_MAX_VALUE" ]; then
        test_result_record FAIL "$HSDK_EXAMPLE $dname pd=$pd a reported-value goal $GOAL_MAX_VALUE was given but the example printed no cycles/time figure"
        kpi_ok=0
    fi
    if [ "$kpi_ok" -eq 1 ]; then
        test_result_record PASS "$HSDK_EXAMPLE $dname pd=$pd KPI measured, wall median $wmed ms over $SAMPLES verified runs"
    fi
done
cp "$TABLE" "$PWD/results/${TESTNAME}_${HSDK_EXAMPLE}.tsv" 2>/dev/null || true

test_result_finish
