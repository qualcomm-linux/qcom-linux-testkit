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

CPU=auto
PERIODS=75
PERIOD_MS=20
SHARE_SECONDS=6
MIN_SHARE=2.0
STEP_MARGIN=1.2
IDLE_MS=500

usage() {
    echo "Usage: $0 [--cpu N|auto] [--periods N] [--period-ms N] [--share-seconds N] [--min-share R] [--step-margin R] [--idle-ms N]"
}

# parse_args <arguments...>
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --cpu|--periods|--period-ms|--share-seconds|--min-share|--step-margin|--idle-ms)
                [ "$#" -ge 2 ] || test_result_finish FAIL "option $1 needs a value"
                case "$1" in
                    --cpu) CPU="$2" ;;
                    --periods) PERIODS="$2" ;;
                    --period-ms) PERIOD_MS="$2" ;;
                    --share-seconds) SHARE_SECONDS="$2" ;;
                    --min-share) MIN_SHARE="$2" ;;
                    --step-margin) STEP_MARGIN="$2" ;;
                    *) IDLE_MS="$2" ;;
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

# util_run <tag> <run-ms> <sleep-ms>
# Pinned periodic task with an idle tail; sets UTIL_BUSY and UTIL_IDLE.
util_run() {
    pelt_periodic_run "$1" --cpu "$CPU" --run-ms "$2" --sleep-ms "$3" --periods "$PERIODS" --warmup 0 --sleep-source none --idle-after-ms "$IDLE_MS"
    ur_rc=$?
    UTIL_BUSY=""
    UTIL_IDLE=""
    pelt_client_status "$1" "$ur_rc" "util signal $1" || return 1
    UTIL_BUSY=$(pelt_kv "$OUT_DIR/$1.kv" util_avg)
    UTIL_IDLE=$(pelt_kv "$OUT_DIR/$1.kv" util_avg_after_idle)
    log_info "util[$1] run=${2}ms sleep=${3}ms duty=$(pelt_kv "$OUT_DIR/$1.kv" duty_pct)% util_avg=$UTIL_BUSY after_${IDLE_MS}ms_idle=$UTIL_IDLE"
    if ! is_unsigned_number "$UTIL_BUSY"; then
        test_result_record SKIP "util signal $1: se.avg.util_avg not exposed in /proc/<pid>/sched (CONFIG_SMP/sched debug missing)"
        return 1
    fi
    return 0
}

pelt_init Sched_PELT_Util_Signal_Validation
parse_args "$@"
pelt_need_uint --periods "$PERIODS" 20
pelt_need_uint --period-ms "$PERIOD_MS" 10
pelt_need_uint --share-seconds "$SHARE_SECONDS" 2
pelt_need_num --min-share "$MIN_SHARE"
pelt_need_num --step-margin "$STEP_MARGIN"
pelt_need_uint --idle-ms "$IDLE_MS" 200
pelt_outdir
pelt_prepare
if [ "$CPU" = auto ]; then
    CPU=$(pelt_last_cpu)
fi
case ",$PELT_CPUS," in
    *",$CPU,"*) ;;
    *) test_result_finish FAIL "invalid --cpu $CPU: not usable by this process (usable: $PELT_CPUS)" ;;
esac
log_info "Selection: cpu=$CPU periods=$PERIODS period=${PERIOD_MS}ms idle_tail=${IDLE_MS}ms min_nice_share=$MIN_SHARE step_margin=$STEP_MARGIN"
pelt_dmesg_baseline "$OUT_DIR/dmesg-before"

# Case 1: util_avg orders by duty cycle (100% > 50% > 10%) on one CPU.
half=$((PERIOD_MS / 2))
tenth=$((PERIOD_MS / 10))
[ "$tenth" -ge 1 ] || tenth=1
rest=$((PERIOD_MS - tenth))
if util_run busy100 "$PERIOD_MS" 0; then
    u100="$UTIL_BUSY"
    idle100="$UTIL_IDLE"
    if util_run duty50 "$half" "$half"; then
        u50="$UTIL_BUSY"
        if util_run duty10 "$tenth" "$rest"; then
            u10="$UTIL_BUSY"
            if [ "$u100" -le 0 ] || [ "$u10" -le 0 ]; then
                test_result_record FAIL "util_avg ordering: a running task reports util_avg 0 (100%=$u100 10%=$u10)"
            elif pelt_cmp "$u100" gt "$(awk -v a="$u50" -v m="$STEP_MARGIN" 'BEGIN { print a * m }')" &&
                 pelt_cmp "$u50" gt "$(awk -v a="$u10" -v m="$STEP_MARGIN" 'BEGIN { print a * m }')"; then
                test_result_record PASS "util_avg orders by duty cycle: 100%=$u100 > 50%=$u50 > 10%=$u10 (margin x$STEP_MARGIN)"
            else
                test_result_record FAIL "util_avg does not order by duty cycle: 100%=$u100 50%=$u50 10%=$u10 (need each step above x$STEP_MARGIN)"
            fi
        fi
    fi
    # Case 2: a task that sleeps has its util_avg decayed when it wakes.
    if [ -n "$idle100" ] && is_unsigned_number "$idle100"; then
        if [ "$u100" -gt 0 ] && [ "$idle100" -le $((u100 / 4)) ]; then
            test_result_record PASS "util_avg decays across ${IDLE_MS}ms idle: $u100 -> $idle100 (at most a quarter)"
        else
            test_result_record FAIL "util_avg did not decay across ${IDLE_MS}ms idle: $u100 -> $idle100 (need <= $((u100 / 4)))"
        fi
    else
        test_result_record FAIL "util_avg after idle missing from the client output (busy100)"
    fi
fi

# Case 3: nice 0 gets a larger CPU share than nice 5 (weights 1024:335).
pelt_fairness_run share "$CPU" 2 0,5 "$SHARE_SECONDS"
rc=$?
if pelt_client_status share "$rc" "nice weight share"; then
    sh_ratio=$(pelt_kv "$OUT_DIR/share.kv" "cpu.$CPU.share_first_over_last")
    log_info "share cpu$CPU runtime_ns=$(pelt_kv "$OUT_DIR/share.kv" "cpu.$CPU.runtime_ns") nice0/nice5=$sh_ratio (need >= $MIN_SHARE, weight ratio 3.06)"
    if pelt_cmp "$sh_ratio" ge "$MIN_SHARE"; then
        test_result_record PASS "nice 0 task received ${sh_ratio}x the CPU time of the nice 5 task (>= $MIN_SHARE)"
    else
        test_result_record FAIL "nice 0 / nice 5 CPU time ratio ${sh_ratio:-missing} below $MIN_SHARE on CPU$CPU"
    fi
fi

pelt_dmesg_check "after workload" "$OUT_DIR/dmesg-after"
test_result_finish
