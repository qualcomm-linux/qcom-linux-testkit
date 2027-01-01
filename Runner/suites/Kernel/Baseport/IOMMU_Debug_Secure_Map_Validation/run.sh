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

TESTNAME="IOMMU_Debug_Secure_Map_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CLIENT=""
IOVA_BASE_ARG=""
CYCLES=20

usage() {
    cat <<USAGE
Usage: $0 [--client NAME] [--iova-base HEX] [--cycles N] [--help]

  --client         client with a secure_attach node (default first such client) (default auto)
  --iova-base      first IOVA to try, else probed on the client (default auto)
  --cycles         repeat cycles of the three sizes (default 20)
USAGE
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --client|--iova-base|--cycles)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
                case "$1" in
                    --client) CLIENT=$2 ;;
                    --iova-base) IOVA_BASE_ARG=$2 ;;
                    --cycles) CYCLES=$2 ;;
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
is_decimal_in_range "$CYCLES" 1 10000 || test_result_finish FAIL "--cycles must be 1 to 10000, got '$CYCLES'"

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
log_info "Settings: client=$CLIENT iova-base=$IOVA_BASE_ARG cycles=$CYCLES"
iommu_dbg_locate || test_result_finish SKIP "$IOMMU_DBG_WHY"
[ -n "${IOMMU_DBG_TESTS_DIR:-}" ] || [ "$(id -u)" -eq 0 ] || test_result_finish FAIL "Writing the iommu-debug nodes under $IOMMU_DBG_TESTS needs root (uid $(id -u))"
log_info "Test nodes: $IOMMU_DBG_TESTS, clients with attach: $(iommu_dbg_clients attach | tr '\n' ' ')"

if [ -n "$CLIENT" ]; then
    [ -d "$IOMMU_DBG_TESTS/$CLIENT" ] || test_result_finish SKIP "Client $CLIENT has no directory under $IOMMU_DBG_TESTS"
    [ -e "$IOMMU_DBG_TESTS/$CLIENT/secure_attach" ] || test_result_finish SKIP "Client $CLIENT has no secure_attach node"
else
    CLIENT=$(iommu_dbg_clients secure_attach | head -n 1)
    [ -n "$CLIENT" ] || test_result_finish SKIP "No secure context-bank client: no secure_attach node under $IOMMU_DBG_TESTS, clients: $(iommu_dbg_clients attach | tr '\n' ' ')"
fi
iommu_dbg_fault_baseline "$OUT_DIR"
iommu_dbg_setup_client "$CLIENT" secure "$IOVA_BASE_ARG" || test_result_finish FAIL "Secure client $CLIENT: $IOMMU_DBG_WHY"
# Secure translations are not walked through the non-secure ATOS node.
iommu_dbg_disable_atos
W=$IOMMU_DBG_IOVA_BASE
PB=$IOMMU_DBG_PHYS_BASE
S2M=2097152
S512K=524288
S15M=1572864
log_info "STEP secure map and unmap of 2M, 512K and 1.5M on $CLIENT from $(printf '0x%x' "$W"), no ATOS (secure context bank)"
for SZ in $S2M $S512K $S15M; do
    if iommu_dbg_map_check "$CLIENT" "$W" "$SZ"; then
        test_result_record PASS "Secure map and unmap of $((SZ / 1024)) KiB accepted on $CLIENT"
    else
        test_result_record FAIL "Secure $IOMMU_DBG_WHY"
    fi
done
# All three coexist back to back, then unmap out of order.
A=$W
B=$((W + S2M))
C=$((B + S512K))
if iommu_dbg_map "$CLIENT" "$A" "$PB" "$S2M" && iommu_dbg_map "$CLIENT" "$B" "$PB" "$S512K" && iommu_dbg_map "$CLIENT" "$C" "$PB" "$S15M" &&
   iommu_dbg_unmap "$CLIENT" "$B" "$S512K" && iommu_dbg_unmap "$CLIENT" "$A" "$S2M" && iommu_dbg_unmap "$CLIENT" "$C" "$S15M"; then
    test_result_record PASS "2M, 512K and 1.5M coexisted back to back and unmapped out of order on $CLIENT"
else
    test_result_record FAIL "Coexisting secure 2M/512K/1.5M maps failed on $CLIENT: $IOMMU_DBG_LAST_ERR"
    iommu_dbg_unmap "$CLIENT" "$A" "$S2M" >/dev/null 2>&1
    iommu_dbg_unmap "$CLIENT" "$B" "$S512K" >/dev/null 2>&1
    iommu_dbg_unmap "$CLIENT" "$C" "$S15M" >/dev/null 2>&1
fi
# Repeat to expose leaked secure mappings: a leak refuses the same IOVA.
CY=0
CY_BAD=""
while [ "$CY" -lt "$CYCLES" ]; do
    for SZ in $S2M $S512K $S15M; do
        iommu_dbg_map_check "$CLIENT" "$W" "$SZ" || { CY_BAD="cycle $CY: $IOMMU_DBG_WHY"; break 2; }
    done
    CY=$((CY + 1))
done
if [ -n "$CY_BAD" ]; then
    test_result_record FAIL "Secure map/unmap repeat failed at $CY_BAD"
else
    test_result_record PASS "$CYCLES secure map/unmap cycles of 2M, 512K and 1.5M left the IOVA reusable"
fi
if iommu_dbg_fault_scan "$OUT_DIR" secure; then
    test_result_record PASS "No new IOMMU/SMMU kernel errors during the secure cases"
else
    test_result_record FAIL "New IOMMU/SMMU kernel errors were logged during the secure cases, see IOMMU-ERROR lines"
fi
test_result_finish
