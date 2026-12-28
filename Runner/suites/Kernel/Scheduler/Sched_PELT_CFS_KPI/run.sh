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
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_sched_pelt.sh"

SAMPLES=5
WARMUP=1
FAIR_SECONDS=5
RUN_MS=2
SLEEP_MS=14
SLEEP_PERIODS=100
STABLE_PERIODS=60
CPU=auto
MIN_FAIRNESS=""
MAX_SLEEP_ERR_PCT=""
MAX_MIGRATIONS=""

usage() {
    echo "Usage: $0 [--samples N] [--warmup N] [--fairness-seconds N] [--cpu N|auto] [--min-fairness R] [--max-sleep-err-pct R] [--max-migrations N]"
}

# parse_args <arguments...>
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --samples|--warmup|--fairness-seconds|--cpu|--min-fairness|--max-sleep-err-pct|--max-migrations)
                [ "$#" -ge 2 ] || test_result_finish FAIL "option $1 needs a value"
                case "$1" in
                    --samples) SAMPLES="$2" ;;
                    --warmup) WARMUP="$2" ;;
                    --fairness-seconds) FAIR_SECONDS="$2" ;;
                    --cpu) CPU="$2" ;;
                    --min-fairness) MIN_FAIRNESS="$2" ;;
                    --max-sleep-err-pct) MAX_SLEEP_ERR_PCT="$2" ;;
                    *) MAX_MIGRATIONS="$2" ;;
                esac
                shift 2
                ;;
            *)
                usage
                test_result_finish FAIL "Unsupported option: $1"
                ;;
        esac
    done
}

# report <metric> <unit> <values...>
# Print median/min/max, append a table row and set REPORT_MEDIAN/MIN/MAX.
report() {
    rp_metric="$1"
    rp_unit="$2"
    shift 2
    if [ "$#" -eq 0 ]; then
        printf '%s\t%s\t-\t-\t-\t0\n' "$rp_metric" "$rp_unit" >>"$OUT_DIR/kpi.tsv"
        log_info "KPI $rp_metric: no verified samples"
        REPORT_MEDIAN=""
        REPORT_MIN=""
        REPORT_MAX=""
        return 1
    fi
    rp_stats=$(pelt_stats "$@")
    # shellcheck disable=SC2086 # Four numeric words.
    set -- $rp_stats
    REPORT_MEDIAN="$1"
    REPORT_MIN="$2"
    REPORT_MAX="$3"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$rp_metric" "$rp_unit" "$1" "$2" "$3" "$4" >>"$OUT_DIR/kpi.tsv"
    log_info "KPI $rp_metric [$rp_unit]: median=$1 min=$2 max=$3 samples=$4"
}

pelt_init Sched_PELT_CFS_KPI
parse_args "$@"
pelt_need_uint --samples "$SAMPLES" 3
pelt_need_uint --warmup "$WARMUP" 0
pelt_need_uint --fairness-seconds "$FAIR_SECONDS" 2
[ -z "$MIN_FAIRNESS" ] || pelt_need_num --min-fairness "$MIN_FAIRNESS"
[ -z "$MAX_SLEEP_ERR_PCT" ] || pelt_need_num --max-sleep-err-pct "$MAX_SLEEP_ERR_PCT"
[ -z "$MAX_MIGRATIONS" ] || pelt_need_uint --max-migrations "$MAX_MIGRATIONS" 0
pelt_outdir
pelt_prepare
if [ "$CPU" = auto ]; then
    CPU=$(pelt_last_cpu)
fi
case ",$PELT_CPUS," in
    *",$CPU,"*) ;;
    *) test_result_finish FAIL "invalid --cpu $CPU: not usable by this process (usable: $PELT_CPUS)" ;;
esac
log_info "Selection: workload=two nice-0 busy tasks on cpu$CPU (${FAIR_SECONDS}s), ${RUN_MS}ms run/${SLEEP_MS}ms sleep task, 50% duty task; samples=$SAMPLES warmup=$WARMUP build=base; goals: min_fairness=${MIN_FAIRNESS:-none} max_sleep_err_pct=${MAX_SLEEP_ERR_PCT:-none} max_migrations=${MAX_MIGRATIONS:-none}"
pelt_dmesg_baseline "$OUT_DIR/dmesg-before"
printf 'metric\tunit\tmedian\tmin\tmax\tsamples\n' >"$OUT_DIR/kpi.tsv"

fair_all=""
steady_all=""
sleep_all=""
err_all=""
mig_all=""
duty_all=""
util_all=""
sleep_ok=1
n=0
log_info "sample fair_ratio steady_ratio sleep_mean_ms sleep_err_pct migrations_steady duty_pct util_avg"
while [ "$n" -lt $((WARMUP + SAMPLES)) ]; do
    n=$((n + 1))
    tag="s$n"
    pelt_fairness_run "$tag-fair" "$CPU" 2 0,0 "$FAIR_SECONDS"
    rc=$?
    pelt_client_status "$tag-fair" "$rc" "KPI sample $n fairness" || continue
    fr=$(pelt_kv "$OUT_DIR/$tag-fair.kv" "cpu.$CPU.ratio")
    sr=$(pelt_kv "$OUT_DIR/$tag-fair.kv" "cpu.$CPU.steady_ratio")
    smean="-"
    serr="-"
    if [ "$sleep_ok" -eq 1 ]; then
        pelt_sleep_check "$tag-sleep" "$SLEEP_MS" 100000 "$SLEEP_PERIODS" "$RUN_MS"
        src=$?
        if [ "$src" -eq 2 ]; then
            sleep_ok=0
        elif [ "$src" -eq 0 ]; then
            smean=$(pelt_kv "$OUT_DIR/$tag-sleep.kv" kernel_sleep_mean_ms)
            serr=$(pelt_sleep_err_pct "$smean" "$SLEEP_MS")
        fi
    fi
    pelt_stable_check "$tag-stable" 20 "$STABLE_PERIODS" 1000000
    mig=$(pelt_kv "$OUT_DIR/$tag-stable.kv" migrations_second_half)
    duty=$(pelt_kv "$OUT_DIR/$tag-stable.kv" duty_pct)
    util=$(pelt_kv "$OUT_DIR/$tag-stable.kv" util_avg)
    note=""
    if [ "$n" -le "$WARMUP" ]; then
        note=" (warm-up, not counted)"
    fi
    log_info "$n $fr $sr $smean $serr $mig $duty $util$note"
    printf '%s %s %s %s %s %s %s %s\n' "$n" "$fr" "$sr" "$smean" "$serr" "$mig" "$duty" "$util" >>"$OUT_DIR/samples.txt"
    [ "$n" -gt "$WARMUP" ] || continue
    pelt_is_number "$fr" && fair_all="$fair_all $fr"
    pelt_is_number "$sr" && steady_all="$steady_all $sr"
    pelt_is_number "$smean" && sleep_all="$sleep_all $smean"
    pelt_is_number "$serr" && err_all="$err_all $serr"
    is_unsigned_number "$mig" && mig_all="$mig_all $mig"
    pelt_is_number "$duty" && duty_all="$duty_all $duty"
    is_unsigned_number "$util" && util_all="$util_all $util"
done

# shellcheck disable=SC2086 # Space separated numeric lists.
if report fairness_ratio min/max $fair_all; then
    fair_med="$REPORT_MEDIAN"
    fair_min="$REPORT_MIN"
else
    test_result_record FAIL "fairness KPI: no valid sample out of $SAMPLES"
    fair_med=""
fi
# shellcheck disable=SC2086
report fairness_ratio_steady_half min/max $steady_all || true
# shellcheck disable=SC2086
if report sleep_mean ms $sleep_all; then
    :
elif [ "$sleep_ok" -eq 0 ]; then
    test_result_record SKIP "sleep KPI: kernel sleep accounting unavailable"
else
    test_result_record FAIL "sleep KPI: no valid sample out of $SAMPLES"
fi
# shellcheck disable=SC2086
report sleep_error pct $err_all
err_rc=$?
err_max="$REPORT_MAX"
# shellcheck disable=SC2086
if report migrations_steady_half count $mig_all; then
    mig_max="$REPORT_MAX"
else
    test_result_record FAIL "migration KPI: no valid sample out of $SAMPLES"
    mig_max=""
fi
# shellcheck disable=SC2086
report duty_cycle pct $duty_all || true
# shellcheck disable=SC2086
report util_avg_50pct_duty util $util_all || true
log_info "KPI table:"
sed 's/^/    /' "$OUT_DIR/kpi.tsv"
cp "$OUT_DIR/kpi.tsv" "$PWD/results/$TESTNAME/kpi-latest.tsv" 2>/dev/null || true

if [ -n "$fair_med" ]; then
    if [ -n "$MIN_FAIRNESS" ]; then
        if pelt_cmp "$fair_min" ge "$MIN_FAIRNESS"; then
            test_result_record PASS "fairness min ratio $fair_min >= goal $MIN_FAIRNESS (median $fair_med)"
        else
            test_result_record FAIL "fairness min ratio $fair_min below goal $MIN_FAIRNESS (median $fair_med)"
        fi
    else
        test_result_record PASS "fairness KPI measured: median $fair_med min $fair_min (no goal supplied)"
    fi
fi
if [ -n "$MAX_SLEEP_ERR_PCT" ] && [ "$err_rc" -eq 0 ]; then
    if pelt_cmp "$err_max" le "$MAX_SLEEP_ERR_PCT"; then
        test_result_record PASS "sleep error max ${err_max}% <= goal ${MAX_SLEEP_ERR_PCT}%"
    else
        test_result_record FAIL "sleep error max ${err_max}% above goal ${MAX_SLEEP_ERR_PCT}%"
    fi
elif [ "$err_rc" -eq 0 ]; then
    test_result_record PASS "sleep KPI measured: error max ${err_max}% (no goal supplied)"
fi
if [ -n "$mig_max" ]; then
    if [ -n "$MAX_MIGRATIONS" ]; then
        if pelt_cmp "$mig_max" le "$MAX_MIGRATIONS"; then
            test_result_record PASS "steady-state migrations max $mig_max <= goal $MAX_MIGRATIONS"
        else
            test_result_record FAIL "steady-state migrations max $mig_max above goal $MAX_MIGRATIONS"
        fi
    else
        test_result_record PASS "migration KPI measured: max $mig_max (no goal supplied)"
    fi
fi
pelt_dmesg_check "after KPI run" "$OUT_DIR/dmesg-after"
test_result_finish
