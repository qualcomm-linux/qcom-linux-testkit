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

TESTNAME="IOMMU_Debug_Map_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CLIENT=""
ITERATIONS=100
DURATION=0
SLAB_GROWTH_KB=8192
IOVA_BASE_ARG=""

usage() {
    cat <<USAGE
Usage: $0 [--client NAME] [--iterations N] [--duration S] [--slab-growth-kb KB] [--iova-base HEX] [--help]

  --client         client under iommu/tests (default first non-KGSL client) (default auto)
  --iterations     attach/map/unmap/detach iterations (default 100)
  --duration       stop early after this many seconds, 0 = iterations only (default 0)
  --slab-growth-kb Slab growth allowed after 3 warm-up iterations (default 8192)
  --iova-base      first IOVA to try, else probed (default auto)
USAGE
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --client|--iterations|--duration|--slab-growth-kb|--iova-base)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
                case "$1" in
                    --client) CLIENT=$2 ;;
                    --iterations) ITERATIONS=$2 ;;
                    --duration) DURATION=$2 ;;
                    --slab-growth-kb) SLAB_GROWTH_KB=$2 ;;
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
is_unsigned_number "$SLAB_GROWTH_KB" || test_result_finish FAIL "--slab-growth-kb must be a number, got '$SLAB_GROWTH_KB'"
is_unsigned_number "$DURATION" || test_result_finish FAIL "--duration must be a number of seconds, got '$DURATION'"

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
log_info "Settings: client=$CLIENT iterations=$ITERATIONS duration=$DURATION iova-base=$IOVA_BASE_ARG"
iommu_dbg_locate || test_result_finish SKIP "$IOMMU_DBG_WHY"
[ -n "${IOMMU_DBG_TESTS_DIR:-}" ] || [ "$(id -u)" -eq 0 ] || test_result_finish FAIL "Writing the iommu-debug nodes under $IOMMU_DBG_TESTS needs root (uid $(id -u))"
log_info "Test nodes: $IOMMU_DBG_TESTS, clients with attach: $(iommu_dbg_clients attach | tr '\n' ' ')"

if [ -n "$CLIENT" ]; then
    [ -d "$IOMMU_DBG_TESTS/$CLIENT" ] || test_result_finish SKIP "Client $CLIENT has no directory under $IOMMU_DBG_TESTS"
else
    CLIENT=$(iommu_dbg_clients attach | grep -v -i -E 'kgsl|adreno|gfx' | head -n 1)
    [ -n "$CLIENT" ] || CLIENT=$(iommu_dbg_clients attach | head -n 1)
    [ -n "$CLIENT" ] || test_result_finish SKIP "No client directory with an attach node under $IOMMU_DBG_TESTS"
fi
iommu_dbg_fault_baseline "$OUT_DIR"
meminfo() { awk -v k="$1:" '$1 == k { print $2 }' /proc/meminfo; }
fdcount() {
    fdc_n=0
    for fdc_f in "/proc/$$"/fd/*; do
        [ -e "$fdc_f" ] && fdc_n=$((fdc_n + 1))
    done
    printf '%s
' "$fdc_n"
}
FD0=$(fdcount)
MEM0=$(meminfo MemAvailable)
SLAB0=$(meminfo Slab)
log_info "BASELINE fds=$FD0 MemAvailable_kB=$MEM0 Slab_kB=$SLAB0 client=$CLIENT"
T0=$(get_monotonic_seconds)
I=0
WARM=3
SLAB_W=
BAD=""
while [ "$I" -lt "$ITERATIONS" ]; do
    if ! iommu_dbg_setup_client "$CLIENT" "" "$IOVA_BASE_ARG"; then
        BAD="iteration $I setup: $IOMMU_DBG_WHY"
        break
    fi
    for SZ in 4096 65536 2097152 20971520; do
        if ! iommu_dbg_map_check "$CLIENT" "$IOMMU_DBG_IOVA_BASE" "$SZ"; then
            BAD="iteration $I: $IOMMU_DBG_WHY"
            break 2
        fi
    done
    if ! iommu_dbg_release; then
        BAD="iteration $I detach refused: $IOMMU_DBG_LAST_ERR"
        break
    fi
    I=$((I + 1))
    if [ "$I" -eq "$WARM" ]; then
        SLAB_W=$(meminfo Slab)
        log_info "SLAB warm-up done after $I iterations: Slab_kB=$SLAB_W"
    fi
    if [ $((I % 25)) -eq 0 ]; then
        log_info "ITER $I/$ITERATIONS ok fds=$(fdcount) MemAvailable_kB=$(meminfo MemAvailable) Slab_kB=$(meminfo Slab) elapsed_s=$(($(get_monotonic_seconds) - T0))"
    fi
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - T0)) -ge "$DURATION" ]; then
        log_info "DURATION ${DURATION}s reached after $I iterations"
        break
    fi
done
FD1=$(fdcount)
log_info "END iterations=$I fds=$FD1 (start $FD0) MemAvailable_kB=$(meminfo MemAvailable) (start $MEM0) Slab_kB=$(meminfo Slab) (start $SLAB0)"
if [ -n "$BAD" ]; then
    test_result_record FAIL "First failing $BAD (client $CLIENT)"
else
    test_result_record PASS "$I attach/map/verify/unmap/detach iterations on $CLIENT with sizes 4K 64K 2M 20M all passed"
fi
SLAB1=$(meminfo Slab)
if [ -n "$SLAB_W" ] && [ "$((I - WARM))" -ge 10 ]; then
    SLAB_GROW=$((SLAB1 - SLAB_W))
    log_info "SLAB growth after warm-up: $SLAB_GROW kB over $((I - WARM)) iterations (limit $SLAB_GROWTH_KB kB, warm-up Slab_kB=$SLAB_W end Slab_kB=$SLAB1)"
    if [ "$SLAB_GROW" -gt "$SLAB_GROWTH_KB" ]; then
        test_result_record FAIL "Slab grew by $SLAB_GROW kB over $((I - WARM)) iterations after warm-up, above $SLAB_GROWTH_KB kB: a per-iteration kernel allocation may leak"
    else
        test_result_record PASS "Slab growth $SLAB_GROW kB over $((I - WARM)) iterations after warm-up, within $SLAB_GROWTH_KB kB"
    fi
else
    log_info "SLAB growth not judged: fewer than 10 iterations after the $WARM warm-up iterations (ran $I)"
fi
if [ "$FD1" != "$FD0" ]; then
    test_result_record FAIL "Open file descriptors of the runner changed from $FD0 to $FD1"
else
    test_result_record PASS "Runner file descriptor count unchanged at $FD1"
fi
if iommu_dbg_fault_scan "$OUT_DIR" stability; then
    test_result_record PASS "No new IOMMU/SMMU kernel errors over $I iterations"
else
    test_result_record FAIL "New IOMMU/SMMU kernel errors were logged over $I iterations, see IOMMU-ERROR lines"
fi
test_result_finish
