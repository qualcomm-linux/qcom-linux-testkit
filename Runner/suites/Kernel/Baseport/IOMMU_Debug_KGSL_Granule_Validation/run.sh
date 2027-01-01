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

TESTNAME="IOMMU_Debug_KGSL_Granule_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CLIENT=""
IOVA_BASE_ARG=""

usage() {
    cat <<USAGE
Usage: $0 [--client NAME] [--iova-base HEX] [--help]

  --client         KGSL client under iommu/tests (default first client named kgsl, adreno or gfx) (default auto)
  --iova-base      first IOVA to try, else probed on the client (default auto)
USAGE
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --client|--iova-base)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
                case "$1" in
                    --client) CLIENT=$2 ;;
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
log_info "Settings: client=$CLIENT iova-base=$IOVA_BASE_ARG"
iommu_dbg_locate || test_result_finish SKIP "$IOMMU_DBG_WHY"
[ -n "${IOMMU_DBG_TESTS_DIR:-}" ] || [ "$(id -u)" -eq 0 ] || test_result_finish FAIL "Writing the iommu-debug nodes under $IOMMU_DBG_TESTS needs root (uid $(id -u))"
log_info "Test nodes: $IOMMU_DBG_TESTS, clients with attach: $(iommu_dbg_clients attach | tr '\n' ' ')"

if [ -n "$CLIENT" ]; then
    [ -d "$IOMMU_DBG_TESTS/$CLIENT" ] || test_result_finish SKIP "Client $CLIENT has no directory under $IOMMU_DBG_TESTS"
else
    CLIENT=$(iommu_dbg_match_client attach 'kgsl|adreno|gfx')
    [ -n "$CLIENT" ] || test_result_finish SKIP "No KGSL context-bank client (name matching kgsl|adreno|gfx) with an attach node under $IOMMU_DBG_TESTS, clients: $(iommu_dbg_clients attach | tr '\n' ' ')"
fi
iommu_dbg_fault_baseline "$OUT_DIR"
iommu_dbg_setup_client "$CLIENT" "" "$IOVA_BASE_ARG" || test_result_finish FAIL "Client $CLIENT: $IOMMU_DBG_WHY"
W=$IOMMU_DBG_IOVA_BASE
PB=$IOMMU_DBG_PHYS_BASE
M2=2097152
P4=4096
BIG=$((M2 - P4))

# gm <iova> <size>: map iova to the phys at the same offset from the window start.
gm() {
    gm_off=$(($1 - CUR_W))
    if ! iommu_dbg_map "$CLIENT" "$1" $((PB + gm_off)) "$2"; then
        log_info "map iova=$(printf '0x%x' "$1") size=$(printf '0x%x' "$2") refused: $IOMMU_DBG_LAST_ERR"
        return 1
    fi
    iommu_dbg_roundtrip "$CLIENT" "$1" $((PB + gm_off)) "$2" || return 1
    return 0
}
gu() {
    if ! iommu_dbg_unmap "$CLIENT" "$1" "$2"; then
        log_info "unmap iova=$(printf '0x%x' "$1") size=$(printf '0x%x' "$2") refused: $IOMMU_DBG_LAST_ERR"
        return 1
    fi
    return 0
}

CASE_N=0
# run_case <name> <function>: each case uses its own 2 MiB window.
run_case() {
    CASE_N=$((CASE_N + 1))
    CUR_W=$((W + CASE_N * 4 * M2))
    log_info "CASE $1 window=$(printf '0x%x' "$CUR_W")"
    if "$2"; then
        test_result_record PASS "KGSL $1"
    else
        test_result_record FAIL "KGSL $1 failed on $CLIENT, see the refused or mismatching line above"
    fi
}
case_block() { gm "$CUR_W" "$M2" && gu "$CUR_W" "$M2"; }
case_big_then_page() { gm "$CUR_W" "$BIG" && gm $((CUR_W + BIG)) "$P4" && gu $((CUR_W + BIG)) "$P4" && gu "$CUR_W" "$BIG"; }
case_page_then_big() { gm "$CUR_W" "$P4" && gm $((CUR_W + P4)) "$BIG" && gu "$CUR_W" "$P4" && gu $((CUR_W + P4)) "$BIG"; }
case_reverse_fill() { gm $((CUR_W + BIG)) "$P4" && gm "$CUR_W" "$BIG" && gu "$CUR_W" "$BIG" && gu $((CUR_W + BIG)) "$P4"; }
case_granule64() { gm "$CUR_W" 65536 && gm $((CUR_W + 65536)) $((M2 - 65536)) && gu $((CUR_W + 65536)) $((M2 - 65536)) && gu "$CUR_W" 65536; }
case_pages_then_block() {
    cpb_i=0
    while [ "$cpb_i" -lt 512 ]; do
        gm $((CUR_W + cpb_i * P4)) "$P4" || return 1
        cpb_i=$((cpb_i + 1))
    done
    gu "$CUR_W" "$M2" || return 1
    gm "$CUR_W" "$M2" && gu "$CUR_W" "$M2"
}
case_block_then_pages() {
    gm "$CUR_W" "$M2" || return 1
    gu "$CUR_W" "$M2" || return 1
    cbp_i=0
    while [ "$cbp_i" -lt 512 ]; do
        gm $((CUR_W + cbp_i * P4)) "$P4" || return 1
        cbp_i=$((cbp_i + 1))
    done
    cbp_i=511
    while [ "$cbp_i" -ge 0 ]; do
        gu $((CUR_W + cbp_i * P4)) "$P4" || return 1
        cbp_i=$((cbp_i - 1))
    done
    return 0
}
run_case "2M block map and unmap" case_block
run_case "2M-4K map then 4K map completes the 2M window" case_big_then_page
run_case "4K map then 2M-4K map at the next page" case_page_then_big
run_case "4K map at the window end, then 2M-4K below it" case_reverse_fill
run_case "64K then 2M-64K granules in one window" case_granule64
run_case "512 x 4K pages replaced by one 2M block after a single 2M unmap" case_pages_then_block
run_case "2M block unmapped then the same window filled with 4K pages and unmapped" case_block_then_pages
if iommu_dbg_fault_scan "$OUT_DIR" kgsl-granule; then
    test_result_record PASS "No new IOMMU/SMMU kernel errors during the granule cases"
else
    test_result_record FAIL "New IOMMU/SMMU kernel errors were logged during the granule cases, see IOMMU-ERROR lines"
fi
test_result_finish
