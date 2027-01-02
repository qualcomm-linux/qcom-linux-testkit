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

TESTNAME="Hexagon_SDK_Profiling_Stability"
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
ITERATIONS="20"
MAX_MEM_DROP_KB="65536"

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
        --iterations) ITERATIONS="$2"; shift ;;
        --max-mem-drop-kb) MAX_MEM_DROP_KB="$2"; shift ;;
        -h|--help) echo "Usage: $0 [--sdk-dir D] [--app-dir D] [--example N] [--skel F] [--domain-name N] [--pd-mode M] [--timeout S] [--iterations N] [--max-mem-drop-kb K]"; exit 0 ;;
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
case "$ITERATIONS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME: --iterations must be a positive integer, got '$ITERATIONS'" ;;
esac
case "$MAX_MEM_DROP_KB" in
    ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME: --max-mem-drop-kb must be a positive integer, got '$MAX_MEM_DROP_KB'" ;;
esac

RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence directory"
KPI_FILE="$RESULT_DIR/kpi.tsv"
printf 'variant\tdomain\tpd\tmetric\tmin_us\tmedian_us\tmax_us\tcalls\n' >"$KPI_FILE"
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM
if [ "$(id -u)" -ne 0 ]; then
    test_result_finish SKIP "$TESTNAME: not root, FastRPC endpoints need root"
fi
hexprof_prepare
# FastRPC device fds still held by the example's own processes: every run has
# returned when this is sampled, so any left over belongs to a stuck example
# process. Session or mapping leaks show in the FastRPC daemons, which hold the
# DSP sessions between clients: their fds and threads are compared with their
# usage after the first iteration (warm-up, the daemons open lazily).
fd_count() { hexprof_fastrpc_fd_owners "$EXAMPLE_NAME" | awk -F: '{n += $2} END {print n + 0}'; }
ran=0
fd0=$(fd_count)
mem0=$(hexprof_sunreclaim_kb)
log_info "[HEXPROF-STAB] iterations=$ITERATIONS fd_start=$fd0 sunreclaim_start_kb=$mem0 max_mem_drop_kb=$MAX_MEM_DROP_KB"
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
        i=1
        bad=""
        dmn0=""
        while [ "$i" -le "$ITERATIONS" ]; do
            for v in default powerboost uncached; do
                if ! hexprof_run_one "$v" "$d" "$pd"; then
                    bad="iteration $i variant $v: $RUN_REASON"
                    break
                fi
            done
            [ -z "$bad" ] || break
            [ -n "$dmn0" ] || dmn0=$(fastrpc_daemon_usage)
            log_info "[HEXPROF-STAB] domain=$dn pd=$pd iteration=$i/$ITERATIONS ok hlos_median_us=$MED_HLOS fd=$(fd_count) fastrpc_daemons(count fds threads)='$(fastrpc_daemon_usage)' (after it1 '$dmn0') sunreclaim_kb=$(hexprof_sunreclaim_kb)"
            i=$((i + 1))
        done
        if [ -n "$bad" ]; then
            test_result_record FAIL "$dn pd$pd first failing $bad"
            continue
        fi
        fd1=$(fd_count)
        fd1_pids=$(hexprof_fastrpc_fd_owners "$EXAMPLE_NAME" | tr '\n' ' ')
        mem1=$(hexprof_sunreclaim_kb)
        drop=$((mem1 - mem0))
        dmn1=$(fastrpc_daemon_usage)
        dn0=$(printf '%s\n' "$dmn0" | cut -d ' ' -f 1)
        dfd0=$(printf '%s\n' "$dmn0" | cut -d ' ' -f 2)
        dth0=$(printf '%s\n' "$dmn0" | cut -d ' ' -f 3)
        dn1=$(printf '%s\n' "$dmn1" | cut -d ' ' -f 1)
        dfd1=$(printf '%s\n' "$dmn1" | cut -d ' ' -f 2)
        dth1=$(printf '%s\n' "$dmn1" | cut -d ' ' -f 3)
        log_info "[HEXPROF-STAB] $dn pd$pd FastRPC daemons after it1: count=$dn0 fds=$dfd0 threads=$dth0; at the end: count=$dn1 fds=$dfd1 threads=$dth1 (slack 2)"
        if [ "$fd1" -gt "$fd0" ]; then
            test_result_record FAIL "$dn pd$pd example processes still hold FastRPC fds after the runs returned: $fd0 -> $fd1 (pid:fds ${fd1_pids:-none})"
        elif [ "$dn1" -ne "$dn0" ]; then
            test_result_record FAIL "$dn pd$pd FastRPC daemon count changed from $dn0 to $dn1 during the iterations (restarted or died)"
        elif [ "$dfd1" -gt $((dfd0 + 2)) ] || [ "$dth1" -gt $((dth0 + 2)) ]; then
            test_result_record FAIL "$dn pd$pd FastRPC daemon fds $dfd0 -> $dfd1 or threads $dth0 -> $dth1 grew beyond 2 over $ITERATIONS iterations, session or mapping leak"
        elif [ "$drop" -gt "$MAX_MEM_DROP_KB" ]; then
            test_result_record FAIL "$dn pd$pd SUnreclaim slab grew ${drop}kB (limit ${MAX_MEM_DROP_KB}kB) over $ITERATIONS iterations"
        else
            test_result_record PASS "$dn pd$pd $ITERATIONS iterations of default/powerboost/uncached completed; example fds $fd0->$fd1, FastRPC daemon fds $dfd0->$dfd1 threads $dth0->$dth1, SUnreclaim growth ${drop}kB"
        fi
    done
    kreason=$(fastrpc_kernel_window_check "$kmark" "$d" "$RESULT_DIR/kfaults_${dn}" "$dn Hexagon profiling runs")
    case $? in
        0) log_info "[HEXPROF] $dn: no FastRPC/DSP kernel fault or DSP crash in the run window" ;;
        *) test_result_record FAIL "$dn: $kreason" ;;
    esac
done
if [ "$ran" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "$TESTNAME: no domain was runnable for the requested PD mode"
fi
test_result_finish
