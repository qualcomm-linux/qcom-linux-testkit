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

SECONDS_PER_PHASE=6
MIN_RATIO=0.80
MIN_RATIO_MULTI=0.80
MULTI_TASKS=3
MAX_CPUS=0

usage() {
    echo "Usage: $0 [--seconds N] [--min-ratio R] [--multi-tasks N] [--min-ratio-multi R] [--max-cpus N]"
}

# parse_args <arguments...>
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --seconds|--min-ratio|--multi-tasks|--min-ratio-multi|--max-cpus)
                [ "$#" -ge 2 ] || test_result_finish FAIL "option $1 needs a value"
                case "$1" in
                    --seconds) SECONDS_PER_PHASE="$2" ;;
                    --min-ratio) MIN_RATIO="$2" ;;
                    --multi-tasks) MULTI_TASKS="$2" ;;
                    --min-ratio-multi) MIN_RATIO_MULTI="$2" ;;
                    *) MAX_CPUS="$2" ;;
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

# judge_all <tag> <cpus> <min-ratio>
# Judge every CPU of a phase and record one PASS or FAIL for the phase.
judge_all() {
    ja_bad=""
    ja_n=0
    for ja_c in $(printf '%s\n' "$2" | tr ',' ' '); do
        ja_n=$((ja_n + 1))
        if ! pelt_fairness_judge "$1" "$ja_c" "$3"; then
            ja_bad="$ja_bad cpu$ja_c=$(pelt_kv "$OUT_DIR/$1.kv" "cpu.$ja_c.ratio")"
        fi
    done
    if [ "$ja_n" -eq 0 ]; then
        test_result_record FAIL "$1: no CPU was judged"
    elif [ -n "$ja_bad" ]; then
        test_result_record FAIL "$1: runtime ratio below $3 on:$ja_bad"
    else
        test_result_record PASS "$1: runtime ratio >= $3 on all $ja_n CPUs"
    fi
}

pelt_init Sched_PELT_CFS_Concurrency
parse_args "$@"
pelt_need_uint --seconds "$SECONDS_PER_PHASE" 2
pelt_need_num --min-ratio "$MIN_RATIO"
pelt_need_num --min-ratio-multi "$MIN_RATIO_MULTI"
pelt_need_uint --multi-tasks "$MULTI_TASKS" 3
pelt_need_uint --max-cpus "$MAX_CPUS" 0
pelt_outdir
pelt_prepare
CPU_LIST="$PELT_CPUS"
if [ "$MAX_CPUS" -gt 0 ]; then
    CPU_LIST=$(printf '%s\n' "$PELT_CPUS" | tr ',' '\n' | head -n "$MAX_CPUS" | tr '\n' ',' | sed 's/,$//')
fi
LAST=$(printf '%s\n' "$CPU_LIST" | tr ',' '\n' | tail -n 1)
log_info "Selection: phases=${SECONDS_PER_PHASE}s cpus=$CPU_LIST pair_ratio>=$MIN_RATIO multi_tasks=$MULTI_TASKS multi_ratio>=$MIN_RATIO_MULTI mixed cpu=$LAST"
pelt_dmesg_baseline "$OUT_DIR/dmesg-before"
snap0=$(system_resource_snapshot)

# Phase A: a busy pair on every CPU at the same time, one barrier for all.
pelt_fairness_run all-pairs "$CPU_LIST" 2 0,0 "$SECONDS_PER_PHASE"
rc=$?
if pelt_client_status all-pairs "$rc" "all-CPU pairs"; then
    judge_all all-pairs "$CPU_LIST" "$MIN_RATIO"
fi

# Phase B: N equal tasks pinned to every CPU, each CPU shared N ways.
pelt_fairness_run multi "$CPU_LIST" "$MULTI_TASKS" 0 "$SECONDS_PER_PHASE"
rc=$?
if pelt_client_status multi "$rc" "$MULTI_TASKS-way sharing"; then
    judge_all multi "$CPU_LIST" "$MIN_RATIO_MULTI"
fi

# Phase C: pair on one CPU with a 50% duty periodic task pinned beside it.
periods=$((SECONDS_PER_PHASE * 1000 / 20 + 100))
python3 "$PELT_CLIENT" periodic --cpu "$LAST" --run-ms 10 --sleep-ms 10 --periods "$periods" --warmup 0 --sleep-source none >"$OUT_DIR/mixed-bg.kv" 2>"$OUT_DIR/mixed-bg.kv.err" &
bg_pid=$!
# shellcheck disable=SC2034 # Read by pelt_cleanup.
PELT_BG_PIDS="$bg_pid"
log_info "mixed: background 50% duty task pid=$bg_pid pinned to CPU$LAST for about $((periods * 20 / 1000))s"
pelt_fairness_run mixed "$LAST" 2 0,0 "$SECONDS_PER_PHASE"
rc=$?
if pelt_client_status mixed "$rc" "pair beside a periodic task"; then
    judge_all mixed "$LAST" "$MIN_RATIO"
fi
wait "$bg_pid"
bg_rc=$?
# shellcheck disable=SC2034 # Read by pelt_cleanup.
PELT_BG_PIDS=""
sed 's/^/    bg: /' "$OUT_DIR/mixed-bg.kv"
if [ "$bg_rc" -eq 0 ] && [ "$(pelt_kv "$OUT_DIR/mixed-bg.kv" status)" = OK ]; then
    test_result_record PASS "mixed: background periodic task completed (duty $(pelt_kv "$OUT_DIR/mixed-bg.kv" duty_pct)%)"
else
    test_result_record FAIL "mixed: background periodic task failed rc=$bg_rc: $(pelt_kv "$OUT_DIR/mixed-bg.kv" reason)"
fi

snap1=$(system_resource_snapshot)
log_info "resources: $(system_resource_summary "$snap0" "$snap1")"
if growth=$(system_resource_growth "$snap0" "$snap1" 256 64 - 20480); then
    test_result_record PASS "no worker leaked: tasks and kernel memory stable"
else
    test_result_record FAIL "resource growth after the concurrent phases: $(printf '%s' "$growth" | tr '\n' ';')"
fi
pelt_dmesg_check "after workload" "$OUT_DIR/dmesg-after"
test_result_finish
