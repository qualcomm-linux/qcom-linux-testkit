#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1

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
    echo "[ERROR] Could not find init_env, starting at $SCRIPT_DIR" >&2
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
. "$TOOLS/lib_systemctl_unit.sh"

TESTNAME="Systemctl_Enable_Disable_KPI"
RES_FILE="$PWD/${TESTNAME}.res"
RESULTS_DIR="$PWD/results/$TESTNAME"
CTL_TIMEOUT=20
WARMUP=2
SAMPLES=10
MAX_MEDIAN_MS=0
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=scu_cleanup

usage() {
    cat <<'USAGE'
Usage: ./run.sh [options]
  --warmup N      rounds not recorded, 0-100 (default 2)
  --samples N     recorded rounds, 3-1000 (default 10)
  --max-median-ms MS  goal for each median, 0 = report only (default 0)
  --ctl-timeout SEC   deadline of every systemctl call, 1-600 (default 20)
  -h, --help          show this help
USAGE
}

bad_option() {
    log_error "$1"
    usage >&2
    test_result_finish FAIL "$1"
}

need_value() {
    [ "$2" -ge 2 ] || bad_option "option $1 needs a value"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --warmup)
            need_value "$1" "$#"
            WARMUP=$2
            shift 2
            ;;
        --samples)
            need_value "$1" "$#"
            SAMPLES=$2
            shift 2
            ;;
        --max-median-ms)
            need_value "$1" "$#"
            MAX_MEDIAN_MS=$2
            shift 2
            ;;
        --ctl-timeout)
            need_value "$1" "$#"
            CTL_TIMEOUT=$2
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            bad_option "unknown option: $1"
            ;;
    esac
done

scu_uint_ok "$CTL_TIMEOUT" 1 600 || bad_option "--ctl-timeout must be 1-600, got '$CTL_TIMEOUT'"
scu_uint_ok "$WARMUP" 0 100 || bad_option "--warmup must be 0-100, got '$WARMUP'"
scu_uint_ok "$SAMPLES" 3 1000 || bad_option "--samples must be 3-1000, got '$SAMPLES'"
scu_uint_ok "$MAX_MEDIAN_MS" 0 600000 || bad_option "--max-median-ms must be 0-600000, got '$MAX_MEDIAN_MS'"
log_info "Test: $TESTNAME on $(uname -n 2>/dev/null) kernel $(uname -r 2>/dev/null); systemctl: $(command -v systemctl 2>/dev/null)"
log_info "Parameters: ctl-timeout=$CTL_TIMEOUT warmup=$WARMUP samples=$SAMPLES max-median-ms=$MAX_MEDIAN_MS"

if ! scu_setup "$RESULTS_DIR" "$CTL_TIMEOUT"; then
    test_result_finish FAIL "cannot create the evidence directory $RESULTS_DIR"
fi
if ! scu_preflight; then
    test_result_finish SKIP "$SCU_SKIP_REASON"
fi
# Durations use the monotonic clock; settle the wall clock first so the
# console timestamps of the run are not stepped by an NTP sync mid-run.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
log_info "systemd: $(systemctl --version 2>/dev/null | head -n 1)"

scu_new_unit kpi
UNIT="$SCU_UNIT"
scu_create_unit "$UNIT" "$SCU_UNIT_DIR" install || test_result_finish FAIL "cannot create the test unit"
scu_expect_enabled "$UNIT" disabled "initial state" || test_result_finish FAIL "test unit is not disabled at start"

BOUNDED_TIMEOUT_POLL_INTERVAL=0.01
export BOUNDED_TIMEOUT_POLL_INTERVAL
if sleep 0.01 2>/dev/null; then
    RES_NOTE="poll interval 0.01 s, monotonic clock /proc/uptime (10 ms resolution)"
else
    RES_NOTE="sleep has no fractional support: the bounded helper polls once per second, so the values are rounded up to whole seconds"
fi
log_info "KPI: unit state change latency of systemctl calls (ms), workload: enable/disable/enable --now/disable --now of one Type=simple sleep unit and daemon-reload, build: base image. $RES_NOTE"
KDIR="$RESULTS_DIR/samples"
mkdir -p "$KDIR" || test_result_finish FAIL "cannot create $KDIR"
for m in enable disable enable_now disable_now daemon_reload; do
    : > "$KDIR/$m.txt"
done

# measure <metric> <systemctl args...>: one call; the duration is recorded only
# when the sample is not a warm-up round.
measure() {
    me_metric=$1
    shift
    scu_ctl "$@"
    scu_check_rc "$me_metric" ok || return 1
    if [ "$ROUND" -gt "$WARMUP" ]; then
        echo "$SCU_CTL_MS" >> "$KDIR/$me_metric.txt"
    fi
    return 0
}

ROUND=0
TOTAL=$((WARMUP + SAMPLES))
while [ "$ROUND" -lt "$TOTAL" ]; do
    ROUND=$((ROUND + 1))
    measure enable enable ${SCU_SCOPE:+"$SCU_SCOPE"} "$UNIT" || break
    scu_expect_enabled "$UNIT" "$SCU_ENABLED_STATE" "round $ROUND enable" || break
    measure disable disable ${SCU_SCOPE:+"$SCU_SCOPE"} "$UNIT" || break
    scu_expect_enabled "$UNIT" disabled "round $ROUND disable" || break
    measure enable_now enable ${SCU_SCOPE:+"$SCU_SCOPE"} --now "$UNIT" || break
    scu_expect_active "$UNIT" active running "round $ROUND enable --now" || break
    measure disable_now disable ${SCU_SCOPE:+"$SCU_SCOPE"} --now "$UNIT" || break
    scu_expect_active "$UNIT" inactive dead "round $ROUND disable --now" || break
    measure daemon_reload daemon-reload || break
done

# ROUND counts warm-up rounds too; only rounds above WARMUP are recorded.
TABLE="$RESULTS_DIR/kpi_table.txt"
{
    printf '%-14s %7s %9s %9s %9s %s\n' metric samples min_ms median_ms max_ms goal_ms
} > "$TABLE"
for m in enable disable enable_now disable_now daemon_reload; do
    scu_stats "$KDIR/$m.txt"
    printf '%-14s %7s %9s %9s %9s %s\n' "$m" "$SCU_STAT_N" "$SCU_STAT_MIN" "$SCU_STAT_MED" "$SCU_STAT_MAX" "$MAX_MEDIAN_MS" >> "$TABLE"
    if [ "$SCU_STAT_N" -ne "$SAMPLES" ]; then
        test_result_record FAIL "$m: collected $SCU_STAT_N of $SAMPLES samples, the measurement is invalid"
    elif [ "$MAX_MEDIAN_MS" -gt 0 ] && [ "${SCU_STAT_MED%%.*}" -gt "$MAX_MEDIAN_MS" ]; then
        test_result_record FAIL "$m: median ${SCU_STAT_MED} ms exceeds the goal $MAX_MEDIAN_MS ms"
    else
        test_result_record PASS "$m: samples=$SCU_STAT_N min=$SCU_STAT_MIN median=$SCU_STAT_MED max=$SCU_STAT_MAX ms"
    fi
done
log_info "KPI table ($TABLE), warm-up rounds $WARMUP, goal 0 = report only:"
while IFS= read -r kline; do
    log_info "$kline"
done < "$TABLE"

test_result_finish
