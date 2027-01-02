#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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
. "$TOOLS/lib_iommu_debug.sh"

TESTNAME="IOMMU_Debug_Map_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ITERATIONS=40
MAX_CLIENTS=16
IOVA_BASE_ARG=""
WORKER_TIMEOUT=600

usage() {
    cat <<USAGE
Usage: $0 [--iterations N] [--max-clients N] [--iova-base HEX] [--help]

  --iterations     map/verify/unmap iterations per worker (default 40)
  --max-clients    upper bound on concurrent clients (default 16)
  --iova-base      first IOVA to try, else probed per client (default auto)
USAGE
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --iterations|--max-clients|--iova-base)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
                case "$1" in
                    --iterations) ITERATIONS=$2 ;;
                    --max-clients) MAX_CLIENTS=$2 ;;
                    --iova-base) IOVA_BASE_ARG=$2 ;;
                esac
                shift 2
                ;;
            --help|-h)
                usage
                exit 0
                ;;
            *)
                test_result_finish FAIL "Unsupported option: $1, see --help"
                ;;
        esac
    done
}

suite_cleanup() {
    sc_rc=0
    if ! iommu_dbg_release; then
        log_fail "Detach of an attached client was refused: $IOMMU_DBG_LAST_ERR"
        sc_rc=1
    fi
    debugfs_release_owned_mount || sc_rc=1
    return "$sc_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=suite_cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by a signal, clients detached by cleanup"' HUP INT TERM

parse_args "$@"
is_decimal_in_range "$ITERATIONS" 1 100000 || test_result_finish FAIL "--iterations must be 1 to 100000, got '$ITERATIONS'"
is_decimal_in_range "$MAX_CLIENTS" 2 32 || test_result_finish FAIL "--max-clients must be 2 to 32, got '$MAX_CLIENTS'"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr cut cat head basename wc sleep; then
    test_result_finish SKIP "Image-provided utilities are unavailable (awk grep sed tr cut cat head basename wc sleep)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create the evidence directory under $PWD/results/$TESTNAME"
iommu_dbg_set_errdir "$OUT_DIR"
ensure_reasonable_clock || true
wait_for_time_sync || log_warn "Clock not synchronized, durations use the monotonic clock"
log_info "Evidence: $OUT_DIR"
log_info "kernel=$(uname -r) model=$(tr -d '\000' </proc/device-tree/model 2>/dev/null) uid=$(id -u)"
log_info "Settings: iterations=$ITERATIONS max-clients=$MAX_CLIENTS iova-base=$IOVA_BASE_ARG"
iommu_dbg_locate || test_result_finish SKIP "$IOMMU_DBG_WHY"
[ -n "${IOMMU_DBG_TESTS_DIR:-}" ] || [ "$(id -u)" -eq 0 ] || test_result_finish FAIL "Writing the iommu-debug nodes under $IOMMU_DBG_TESTS needs root (uid $(id -u))"
log_info "Test nodes: $IOMMU_DBG_TESTS, clients with attach: $(iommu_dbg_clients attach | tr '\n' ' ')"

CLIENTS=$(iommu_dbg_clients attach | head -n "$MAX_CLIENTS")
NC=$(printf '%s\n' "$CLIENTS" | grep -c .)
[ "$NC" -ge 2 ] || test_result_finish SKIP "Concurrency needs two or more context-bank clients with an attach node, found $NC: $CLIENTS"
iommu_dbg_pick_phys || test_result_finish SKIP "no System RAM range of 128 MiB or more in /proc/iomem to map from"
iommu_dbg_fault_baseline "$OUT_DIR"
PIDS=""
K=0
WDIR="$OUT_DIR/workers"
mkdir -p "$WDIR"
rm -f "$WDIR/go"
worker() {
    w_c=$1
    w_k=$2
    w_log="$WDIR/$w_c.log"
    w_rc=0
    {
        log_info "WORKER[$w_c] start k=$w_k"
        if ! iommu_dbg_setup_client "$w_c" "" "$IOVA_BASE_ARG"; then
            log_info "WORKER[$w_c] setup failed: $IOMMU_DBG_WHY"
            : >"$WDIR/$w_c.ready"
            echo "setup: $IOMMU_DBG_WHY" >"$WDIR/$w_c.fail"
            iommu_dbg_detach "$w_c" >/dev/null 2>&1
            : >"$WDIR/$w_c.done"
            exit 1
        fi
        # Distinct phys per client with the same IOVA: ATOS must return own phys.
        IOMMU_DBG_PHYS_BASE=$((IOMMU_DBG_PHYS_BASE + w_k * 2097152))
        : >"$WDIR/$w_c.ready"
        w_wait=0
        while [ ! -e "$WDIR/go" ] && [ "$w_wait" -lt 300 ]; do
            sleep 0.1 2>/dev/null || sleep 1
            w_wait=$((w_wait + 1))
        done
        w_i=0
        while [ "$w_i" -lt "$ITERATIONS" ]; do
            for w_sz in 4096 65536 2097152; do
                if ! iommu_dbg_map_check "$w_c" "$IOMMU_DBG_IOVA_BASE" "$w_sz"; then
                    echo "iter $w_i: $IOMMU_DBG_WHY" >"$WDIR/$w_c.fail"
                    w_rc=1
                    break 2
                fi
            done
            w_p=0
            while [ "$w_p" -lt 16 ]; do
                iommu_dbg_map "$w_c" $((IOMMU_DBG_IOVA_BASE + 4194304 + w_p * 4096)) "$IOMMU_DBG_PHYS_BASE" 4096 || { echo "iter $w_i page $w_p: map $IOMMU_DBG_LAST_ERR" >"$WDIR/$w_c.fail"; w_rc=1; break 2; }
                w_p=$((w_p + 1))
            done
            while [ "$w_p" -gt 0 ]; do
                w_p=$((w_p - 1))
                iommu_dbg_unmap "$w_c" $((IOMMU_DBG_IOVA_BASE + 4194304 + w_p * 4096)) 4096 || { echo "iter $w_i page $w_p: unmap $IOMMU_DBG_LAST_ERR" >"$WDIR/$w_c.fail"; w_rc=1; break 2; }
            done
            w_i=$((w_i + 1))
        done
        echo "$w_i" >"$WDIR/$w_c.iters"
        iommu_dbg_detach "$w_c" || { echo "detach: $IOMMU_DBG_LAST_ERR" >>"$WDIR/$w_c.fail"; w_rc=1; }
        log_info "WORKER[$w_c] done iterations=$w_i rc=$w_rc"
        : >"$WDIR/$w_c.done"
        exit "$w_rc"
    } >"$w_log" 2>&1
}
stop_workers() {
    for sw_p in $PIDS; do
        kill "$sw_p" 2>/dev/null
    done
    for sw_c in $CLIENTS; do
        if [ -e "$WDIR/$sw_c.ready" ] && [ ! -e "$WDIR/$sw_c.done" ]; then
            iommu_dbg_detach "$sw_c" >/dev/null 2>&1
        fi
    done
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=conc_cleanup
conc_cleanup() {
    stop_workers
    suite_cleanup
}
for C in $CLIENTS; do
    log_info "LAUNCH worker client=$C k=$K iterations=$ITERATIONS cmd=worker $C $K (sizes 4K 64K 2M + 16 outstanding pages)"
    worker "$C" "$K" &
    PIDS="$PIDS $!"
    K=$((K + 1))
done
READY_WAIT=0
while [ "$(find "$WDIR" -name '*.ready' | wc -l)" -lt "$NC" ] && [ "$READY_WAIT" -lt 300 ]; do
    sleep 0.1 2>/dev/null || sleep 1
    READY_WAIT=$((READY_WAIT + 1))
done
: >"$WDIR/go"
T0=$(get_monotonic_ms)
FAILED=0
WAIT_DEADLINE=$(($(get_monotonic_seconds) + WORKER_TIMEOUT))
while :; do
    ALIVE=""
    for P in $PIDS; do
        if kill -0 "$P" 2>/dev/null; then
            ALIVE="$ALIVE $P"
        fi
    done
    [ -n "$ALIVE" ] || break
    if [ "$(get_monotonic_seconds)" -ge "$WAIT_DEADLINE" ]; then
        log_fail "Workers still running after ${WORKER_TIMEOUT}s, killing pids:$ALIVE"
        for C in $CLIENTS; do
            if [ ! -e "$WDIR/$C.done" ]; then
                echo "worker on client $C did not finish within ${WORKER_TIMEOUT}s (hung map/unmap write)" >>"$WDIR/$C.fail"
            fi
        done
        stop_workers
        break
    fi
    sleep 1
done
for P in $PIDS; do
    wait "$P" 2>/dev/null || FAILED=$((FAILED + 1))
done
log_info "All $NC workers finished in $(($(get_monotonic_ms) - T0)) ms, failed=$FAILED"
for C in $CLIENTS; do
    log_file_with_label "WORKER-$C" "$WDIR/$C.log" 20
    if [ -e "$WDIR/$C.fail" ]; then
        test_result_record FAIL "Worker on client $C failed: $(head -n 1 "$WDIR/$C.fail")"
    elif [ "$(cat "$WDIR/$C.iters" 2>/dev/null)" = "$ITERATIONS" ]; then
        test_result_record PASS "Client $C completed $ITERATIONS overlapping map/verify/unmap iterations with its own phys window"
    else
        test_result_record FAIL "Worker on client $C finished without completing $ITERATIONS iterations (iters=$(cat "$WDIR/$C.iters" 2>/dev/null))"
    fi
done
if iommu_dbg_fault_scan "$OUT_DIR" concurrency; then
    test_result_record PASS "No new IOMMU/SMMU kernel errors with $NC clients mapping together"
else
    test_result_record FAIL "New IOMMU/SMMU kernel errors were logged while $NC clients mapped together, see IOMMU-ERROR lines"
fi
test_result_finish
