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

TESTNAME="IOMMU_Debug_Map_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CLIENT=""
IOVA_BASE_ARG=""
MAP_LIMIT=512
SMALL_COUNT=32
MAX_RUNTIME=120

usage() {
    cat <<USAGE
Usage: $0 [--client NAME] [--iova-base HEX] [--map-limit N] [--small-count N] [--max-runtime S] [--help]

  --client         context-bank client under iommu/tests (default first non-KGSL client) (default auto)
  --iova-base      first IOVA to try, else probed on the client (default auto)
  --map-limit      maximum sequential maps (default 512)
  --small-count    leading mixed-size (4K 64K 2M 20M) maps before 20M blocks (default 32)
  --max-runtime    bound for the mapping loop in seconds (default 120)
USAGE
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --client|--iova-base|--map-limit|--small-count|--max-runtime)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
                case "$1" in
                    --client) CLIENT=$2 ;;
                    --iova-base) IOVA_BASE_ARG=$2 ;;
                    --map-limit) MAP_LIMIT=$2 ;;
                    --small-count) SMALL_COUNT=$2 ;;
                    --max-runtime) MAX_RUNTIME=$2 ;;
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
is_decimal_in_range "$MAP_LIMIT" 1 100000 || test_result_finish FAIL "--map-limit must be 1 to 100000, got '$MAP_LIMIT'"
is_decimal_in_range "$SMALL_COUNT" 0 100000 || test_result_finish FAIL "--small-count must be 0 to 100000, got '$SMALL_COUNT'"
is_decimal_in_range "$MAX_RUNTIME" 5 3600 || test_result_finish FAIL "--max-runtime must be 5 to 3600, got '$MAX_RUNTIME'"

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
log_info "Settings: client=$CLIENT iova-base=$IOVA_BASE_ARG map-limit=$MAP_LIMIT small-count=$SMALL_COUNT max-runtime=$MAX_RUNTIME"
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
START_MS=$(get_monotonic_ms)
iommu_dbg_fault_baseline "$OUT_DIR"
iommu_dbg_setup_client "$CLIENT" "" "$IOVA_BASE_ARG" || test_result_finish FAIL "Client $CLIENT: $IOMMU_DBG_WHY"
SEQ_TSV="$OUT_DIR/seq_maps.tsv"
: >"$SEQ_TSV"
SEQ_N=0
SEQ_IOVA=$IOMMU_DBG_IOVA_BASE
SEQ_ERR=""
SEQ_BAD=0
SEQ_BYTES=0
T0=$(get_monotonic_seconds)
log_info "STEP sequential maps without unmap on $CLIENT from $(printf '0x%x' "$SEQ_IOVA"): $SMALL_COUNT mixed (4K 64K 2M 20M) then 20M blocks, limit $MAP_LIMIT"
while [ "$SEQ_N" -lt "$MAP_LIMIT" ]; do
    if [ "$SEQ_N" -lt "$SMALL_COUNT" ]; then
        case $((SEQ_N % 4)) in
            0) SZ=4096 ;;
            1) SZ=65536 ;;
            2) SZ=2097152 ;;
            *) SZ=20971520 ;;
        esac
    else
        SZ=20971520
    fi
    AL=$SZ
    [ "$AL" -le 2097152 ] || AL=2097152
    SEQ_IOVA=$(((SEQ_IOVA + AL - 1) / AL * AL))
    iommu_dbg_map "$CLIENT" "$SEQ_IOVA" "$IOMMU_DBG_PHYS_BASE" "$SZ"
    SEQ_RC=$?
    if [ "$SEQ_RC" -ne 0 ]; then
        SEQ_ERR="map #$SEQ_N iova=$(printf '0x%x' "$SEQ_IOVA") size=$(printf '0x%x' "$SZ") rc=$SEQ_RC err=$IOMMU_DBG_LAST_ERR"
        break
    fi
    printf '%s\t%s\t%s\n' "$SEQ_IOVA" "$SZ" "$IOMMU_DBG_PHYS_BASE" >>"$SEQ_TSV"
    if ! iommu_dbg_roundtrip "$CLIENT" "$SEQ_IOVA" "$IOMMU_DBG_PHYS_BASE" "$SZ"; then
        SEQ_BAD=$((SEQ_BAD + 1))
    fi
    SEQ_BYTES=$((SEQ_BYTES + SZ))
    SEQ_IOVA=$((SEQ_IOVA + SZ))
    SEQ_N=$((SEQ_N + 1))
    [ $((SEQ_N % 32)) -ne 0 ] || log_info "PROGRESS $SEQ_N maps, $((SEQ_BYTES / 1048576)) MiB mapped, next iova=$(printf '0x%x' "$SEQ_IOVA"), atos mismatches=$SEQ_BAD"
    if [ $(($(get_monotonic_seconds) - T0)) -gt "$MAX_RUNTIME" ]; then
        SEQ_ERR="runtime bound ${MAX_RUNTIME}s reached after $SEQ_N maps"
        SEQ_TIMEOUT=1
        break
    fi
done
log_info "SEQUENCE maps=$SEQ_N mapped_mib=$((SEQ_BYTES / 1048576)) atos_mismatches=$SEQ_BAD stop_reason='${SEQ_ERR:-limit reached}'"
if [ "$SEQ_N" -eq 0 ]; then
    test_result_record FAIL "The first sequential map on $CLIENT failed: $SEQ_ERR"
elif [ "$SEQ_BAD" -ne 0 ]; then
    test_result_record FAIL "$SEQ_BAD of $SEQ_N sequential maps did not translate to the mapped phys (ATOS), see lines above"
else
    test_result_record PASS "$SEQ_N sequential maps ($((SEQ_BYTES / 1048576)) MiB) on $CLIENT kept their iova to phys translation"
fi
if [ -n "$SEQ_ERR" ] && [ "${SEQ_TIMEOUT:-0}" -eq 0 ] && [ "$SEQ_N" -gt 0 ]; then
    if [ "$SEQ_RC" -eq 124 ]; then
        test_result_record FAIL "The map after the IOVA space filled did not return within 30 s: $SEQ_ERR"
    else
        case "$IOMMU_DBG_LAST_ERR" in
            *"Cannot allocate memory"* | *"No space left"* | *"File exists"* | *"Device or resource busy"* | *"No such device or address"*)
                test_result_record PASS "IOVA space exhausted after $SEQ_N maps and rejected with a resource-exhaustion errno: $SEQ_ERR"
                ;;
            *)
                test_result_record FAIL "Map #$((SEQ_N + 1)) was refused with an errno that is not IOVA exhaustion (expected ENOMEM, ENOSPC, EEXIST or EBUSY, got '$IOMMU_DBG_LAST_ERR'): $SEQ_ERR"
                ;;
        esac
    fi
elif [ "${SEQ_TIMEOUT:-0}" -eq 1 ]; then
    log_info "Mapping stopped at the ${MAX_RUNTIME}s runtime bound after $SEQ_N maps (all verified so far, stop condition not a failure): $SEQ_ERR"
else
    log_info "IOVA space not exhausted within MAP_LIMIT=$MAP_LIMIT (aperture larger than $((SEQ_BYTES / 1048576)) MiB), recovery is checked on the mapped set"
fi
# Unmap in reverse, every unmap must be accepted.
UN_BAD=0
UN_N=0
for LINE in $(sort -r -n "$SEQ_TSV" | tr '\t' ','); do
    IOVA=${LINE%%,*}
    REST=${LINE#*,}
    SZ=${REST%%,*}
    if ! iommu_dbg_unmap "$CLIENT" "$IOVA" "$SZ"; then
        UN_BAD=$((UN_BAD + 1))
        log_info "unmap iova=$(printf '0x%x' "$IOVA") size=$(printf '0x%x' "$SZ") refused: $IOMMU_DBG_LAST_ERR"
    fi
    UN_N=$((UN_N + 1))
done
if [ "$UN_BAD" -ne 0 ]; then
    test_result_record FAIL "$UN_BAD of $UN_N unmaps were refused after the sequence on $CLIENT"
else
    test_result_record PASS "All $UN_N sequential mappings unmapped"
fi
# Recovery and leak check: the same set maps again, a leaked IOVA would refuse it.
RE_BAD=0
RE_N=0
for LINE in $(sort -n "$SEQ_TSV" | tr '\t' ','); do
    IOVA=${LINE%%,*}
    REST=${LINE#*,}
    SZ=${REST%%,*}
    [ -n "$IOVA" ] || continue
    if ! iommu_dbg_map_check "$CLIENT" "$IOVA" "$SZ"; then
        RE_BAD=$((RE_BAD + 1))
        log_info "REMAP $IOMMU_DBG_WHY"
    fi
    RE_N=$((RE_N + 1))
done
if [ "$RE_BAD" -ne 0 ]; then
    test_result_record FAIL "$RE_BAD of $RE_N regions could not be mapped again after unmap, first reason above (leaked IOVA or stale PTE)"
else
    test_result_record PASS "All $RE_N regions mapped again, verified and unmapped after the unmap: IOVA space recovered"
fi
if iommu_dbg_fault_scan "$OUT_DIR" sequence; then
    test_result_record PASS "No new IOMMU/SMMU kernel errors during the sequence"
else
    test_result_record FAIL "New IOMMU/SMMU kernel errors were logged during the sequence, see IOMMU-ERROR lines"
fi
log_info "Elapsed $(($(get_monotonic_ms) - START_MS)) ms"
test_result_finish
