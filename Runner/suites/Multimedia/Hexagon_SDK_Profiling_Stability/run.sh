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
SDK_EXAMPLES_DIR="${SDK_EXAMPLES_DIR:-/opt/hexagon-sdk-examples}"
SDK_EXAMPLES_URL="${SDK_EXAMPLES_URL:-}"
EXAMPLE_NAME="${EXAMPLE_NAME:-profiling}"
SKEL_NAME="${SKEL_NAME:-libprofiling_skel.so}"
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
ITERATIONS="${ITERATIONS:-20}"
MAX_MEM_DROP_KB="${MAX_MEM_DROP_KB:-65536}"

RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

while [ $# -gt 0 ]; do
    case "$1" in
        --sdk-dir) SDK_EXAMPLES_DIR="${2:-}"; shift ;;
        --sdk-url) SDK_EXAMPLES_URL="${2:-}"; shift ;;
        --example) EXAMPLE_NAME="${2:-}"; shift ;;
        --skel) SKEL_NAME="${2:-}"; shift ;;
        --domain-name) CLI_DOMAIN_NAME="${2:-}"; shift ;;
        --pd-mode) PD_MODE="${2:-}"; shift ;;
        --timeout) TIMEOUT="${2:-}"; shift ;;
        --iterations) ITERATIONS="${2:-}"; shift ;;
        --max-mem-drop-kb) MAX_MEM_DROP_KB="${2:-}"; shift ;;
        -h|--help) echo "Usage: $0 [--sdk-dir D] [--sdk-url U] [--example N] [--skel F] [--domain-name N] [--pd-mode M] [--timeout S] [--iterations N] [--max-mem-drop-kb K]"; test_result_finish SKIP "$TESTNAME: help requested" ;;
        *) test_result_finish FAIL "$TESTNAME: unknown option $1" ;;
    esac
    shift
done
case "$PD_MODE" in
    both|signed-only|unsigned-only) ;;
    *) test_result_finish FAIL "$TESTNAME: invalid --pd-mode '$PD_MODE'" ;;
esac
case "$TIMEOUT" in
    ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME: --timeout must be a positive integer, got '$TIMEOUT'" ;;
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
dmesg_before_lines=$(dmesg 2>/dev/null | wc -l)
case "$dmesg_before_lines" in ''|*[!0-9]*) dmesg_before_lines=0 ;; esac
# FastRPC device fds held by the example's own processes only (comm match), so a
# fastrpc daemon or another client opening a session cannot move the count. All
# example children have exited after each run, so any left over is a leaked
# client fd (or a stuck example process). fd_owners prints "pid:fds" per owner.
fd_owners() {
    fd_comm=$(printf '%s' "$(basename "$EXAMPLE_NAME")" | cut -c1-15)
    for fdd in /proc/[0-9]*; do
        [ "$(cat "$fdd/comm" 2>/dev/null)" = "$fd_comm" ] || continue
        fdn=0
        for fdp in "$fdd"/fd/*; do
            case "$(readlink "$fdp" 2>/dev/null)" in
                */fastrpc*|*/adsprpc*) fdn=$((fdn + 1)) ;;
            esac
        done
        if [ "$fdn" -gt 0 ]; then
            echo "${fdd#/proc/}:$fdn"
        fi
    done
}
fd_count() { fd_owners | awk -F: '{n += $2} END {print n + 0}'; }
# Unreclaimable slab (kB): kernel-side growth, unlike system-wide MemAvailable.
mem_avail() { awk '/^SUnreclaim:/ {print $2}' /proc/meminfo; }
ran=0
fd0=$(fd_count)
mem0=$(mem_avail)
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
    for pd in $pds; do
        ran=$((ran + 1))
        i=1
        bad=""
        while [ "$i" -le "$ITERATIONS" ]; do
            for v in default powerboost uncached; do
                if ! hexprof_run_one "$v" "$d" "$pd"; then
                    bad="iteration $i variant $v: $RUN_REASON"
                    break
                fi
            done
            [ -z "$bad" ] || break
            log_info "[HEXPROF-STAB] domain=$dn pd=$pd iteration=$i/$ITERATIONS ok hlos_median_us=$MED_HLOS fd=$(fd_count) sunreclaim_kb=$(mem_avail)"
            i=$((i + 1))
        done
        if [ -n "$bad" ]; then
            hexprof_record_failure "$dn pd$pd first failing $bad"
            continue
        fi
        fd1=$(fd_count)
        fd1_pids=$(fd_owners | tr '\n' ' ')
        mem1=$(mem_avail)
        drop=$((mem1 - mem0))
        if [ "$fd1" -gt "$fd0" ]; then
            test_result_record FAIL "$dn pd$pd file descriptors of the example grew from $fd0 to $fd1 over $ITERATIONS iterations (pid:fds ${fd1_pids:-none})"
        elif [ "$drop" -gt "$MAX_MEM_DROP_KB" ]; then
            test_result_record FAIL "$dn pd$pd SUnreclaim slab grew ${drop}kB (limit ${MAX_MEM_DROP_KB}kB) over $ITERATIONS iterations"
        else
            test_result_record PASS "$dn pd$pd $ITERATIONS iterations of default/powerboost/uncached completed; fd $fd0->$fd1, SUnreclaim growth ${drop}kB"
        fi
    done
done
dmesg 2>/dev/null | tail -n +"$((dmesg_before_lines + 1))" >"$RESULT_DIR/dmesg_after.log"
if kernel_fault_report "$RESULT_DIR/dmesg_after.log" 'fastrpc|adsprpc|cdsp|adsp|remoteproc|qcom_q6v5' "$RESULT_DIR" "the Hexagon profiling run"; then
    test_result_record FAIL "kernel fault attributed to FastRPC/DSP, see $RESULT_DIR/kernel-faults.log"
fi
if [ "$ran" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "$TESTNAME: no domain was runnable for the requested PD mode"
fi
test_result_finish
