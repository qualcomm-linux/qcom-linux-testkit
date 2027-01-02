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

TESTNAME="IOMMU_Debug_Map_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CLIENT=""
COUNT=128
SAMPLES=7
WARMUP=2
MAX_MAP_US=""
MAX_UNMAP_US=""
IOVA_BASE_ARG=""

usage() {
    cat <<USAGE
Usage: $0 [--client NAME] [--count N] [--samples N] [--warmup N] [--max-map-us US] [--max-unmap-us US] [--iova-base HEX] [--help]

  --client         client under iommu/tests (default first non-KGSL client) (default auto)
  --count          regions mapped then unmapped per sample (default 128)
  --samples        timed samples per size (default 7)
  --warmup         discarded warm-up samples per size (default 2)
  --max-map-us     optional goal for the median map latency per region (default auto)
  --max-unmap-us   optional goal for the median unmap latency per region (default auto)
  --iova-base      first IOVA to try, else probed (default auto)
USAGE
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --client|--count|--samples|--warmup|--max-map-us|--max-unmap-us|--iova-base)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
                case "$1" in
                    --client) CLIENT=$2 ;;
                    --count) COUNT=$2 ;;
                    --samples) SAMPLES=$2 ;;
                    --warmup) WARMUP=$2 ;;
                    --max-map-us) MAX_MAP_US=$2 ;;
                    --max-unmap-us) MAX_UNMAP_US=$2 ;;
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
is_decimal_in_range "$COUNT" 1 512 || test_result_finish FAIL "--count must be 1 to 512, got '$COUNT'"
is_decimal_in_range "$SAMPLES" 3 1000 || test_result_finish FAIL "--samples must be 3 to 1000, got '$SAMPLES'"
is_decimal_in_range "$WARMUP" 0 100 || test_result_finish FAIL "--warmup must be 0 to 100, got '$WARMUP'"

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
log_info "Settings: client=$CLIENT count=$COUNT samples=$SAMPLES warmup=$WARMUP max-map-us=$MAX_MAP_US max-unmap-us=$MAX_UNMAP_US iova-base=$IOVA_BASE_ARG"
iommu_dbg_locate || test_result_finish SKIP "$IOMMU_DBG_WHY"
[ -n "${IOMMU_DBG_TESTS_DIR:-}" ] || [ "$(id -u)" -eq 0 ] || test_result_finish FAIL "Writing the iommu-debug nodes under $IOMMU_DBG_TESTS needs root (uid $(id -u))"
log_info "Test nodes: $IOMMU_DBG_TESTS, clients with attach: $(iommu_dbg_clients attach | tr '\n' ' ')"

command -v python3 >/dev/null 2>&1 || test_result_finish SKIP "python3 is not available: map timing uses Runner/utils/iommu_debug_map_client.py (image: python3)"
if [ -n "$CLIENT" ]; then
    [ -d "$IOMMU_DBG_TESTS/$CLIENT" ] || test_result_finish SKIP "Client $CLIENT has no directory under $IOMMU_DBG_TESTS"
else
    CLIENT=$(iommu_dbg_clients attach | grep -v -i -E 'kgsl|adreno|gfx' | head -n 1)
    [ -n "$CLIENT" ] || CLIENT=$(iommu_dbg_clients attach | head -n 1)
    [ -n "$CLIENT" ] || test_result_finish SKIP "No client directory with an attach node under $IOMMU_DBG_TESTS"
fi
iommu_dbg_fault_baseline "$OUT_DIR"
iommu_dbg_setup_client "$CLIENT" "" "$IOVA_BASE_ARG" || test_result_finish FAIL "Client $CLIENT: $IOMMU_DBG_WHY"
TABLE="$OUT_DIR/iommu_map_kpi.tsv"
printf 'size_bytes\tmap_us_min\tmap_us_median\tmap_us_max\tunmap_us_min\tunmap_us_median\tunmap_us_max\tsamples\n' >"$TABLE"
log_info "WORKLOAD map and unmap of $COUNT consecutive regions per sample on $CLIENT, $WARMUP warm-up and $SAMPLES timed samples per size, debugfs write round trip timed in python with perf_counter_ns, build=$(uname -r)"
for SZ in 4096 65536 2097152; do
    CMD="python3 $TOOLS/iommu_debug_map_client.py --node-dir $IOMMU_DBG_TESTS/$CLIENT --iova $IOMMU_DBG_IOVA_BASE --phys $IOMMU_DBG_PHYS_BASE --size $SZ --count $COUNT --samples $SAMPLES --warmup $WARMUP"
    log_info "LAUNCH $CMD"
    python3 "$TOOLS/iommu_debug_map_client.py" --node-dir "$IOMMU_DBG_TESTS/$CLIENT" --iova "$IOMMU_DBG_IOVA_BASE" --phys "$IOMMU_DBG_PHYS_BASE" --size "$SZ" --count "$COUNT" --samples "$SAMPLES" --warmup "$WARMUP" >"$OUT_DIR/size-$SZ.log" 2>&1
    RC=$?
    log_info "STEP size=$SZ client exit=$RC"
    cat "$OUT_DIR/size-$SZ.log"
    if [ "$RC" -ne 0 ]; then
        test_result_record FAIL "Timing of $SZ byte maps failed (exit $RC): $(grep ERROR "$OUT_DIR/size-$SZ.log" | head -n 1)"
        continue
    fi
    sed -n 's/.*map_us=\([0-9.]*\) .*/\1/p' "$OUT_DIR/size-$SZ.log" >"$OUT_DIR/map-$SZ.txt"
    sed -n 's/.*unmap_us=\([0-9.]*\)$/\1/p' "$OUT_DIR/size-$SZ.log" >"$OUT_DIR/unmap-$SZ.txt"
    MSTAT=$(numeric_min_median_max "$OUT_DIR/map-$SZ.txt") || MSTAT=""
    USTAT=$(numeric_min_median_max "$OUT_DIR/unmap-$SZ.txt") || USTAT=""
    if [ -z "$MSTAT" ] || [ -z "$USTAT" ]; then
        test_result_record FAIL "No valid timing samples for size $SZ (map='$MSTAT' unmap='$USTAT')"
        continue
    fi
    read -r N MMIN MMED MMAX <<EOF_M
$MSTAT
EOF_M
    read -r _ UMIN UMED UMAX <<EOF_U
$USTAT
EOF_U
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$SZ" "$MMIN" "$MMED" "$MMAX" "$UMIN" "$UMED" "$UMAX" "$N" >>"$TABLE"
    log_info "KPI size=$SZ map_us min/median/max=$MMIN/$MMED/$MMAX unmap_us min/median/max=$UMIN/$UMED/$UMAX samples=$N goal_map_us=${MAX_MAP_US:-none} goal_unmap_us=${MAX_UNMAP_US:-none}"
    if [ -n "$MAX_MAP_US" ] && [ "$(awk -v a="$MMED" -v b="$MAX_MAP_US" 'BEGIN { print (a > b) ? 1 : 0 }')" -eq 1 ]; then
        test_result_record FAIL "Median map latency $MMED us for $SZ bytes exceeds the goal $MAX_MAP_US us"
    elif [ -n "$MAX_UNMAP_US" ] && [ "$(awk -v a="$UMED" -v b="$MAX_UNMAP_US" 'BEGIN { print (a > b) ? 1 : 0 }')" -eq 1 ]; then
        test_result_record FAIL "Median unmap latency $UMED us for $SZ bytes exceeds the goal $MAX_UNMAP_US us"
    else
        test_result_record PASS "Size $SZ: map median $MMED us, unmap median $UMED us over $N samples"
    fi
done
log_info "RESULT TABLE $TABLE"
cat "$TABLE"
if iommu_dbg_fault_scan "$OUT_DIR" kpi; then
    test_result_record PASS "No new IOMMU/SMMU kernel errors during the measurement"
else
    test_result_record FAIL "New IOMMU/SMMU kernel errors were logged during the measurement, see IOMMU-ERROR lines"
fi
test_result_finish
