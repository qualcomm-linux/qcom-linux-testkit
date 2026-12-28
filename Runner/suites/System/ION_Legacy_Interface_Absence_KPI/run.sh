#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# KPI: duration of the legacy ION absence scan (median, min, max).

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_ion_absence.sh"

TESTNAME="ION_Legacy_Interface_Absence_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

SAMPLES=5
WARMUP=1
MAX_SCAN_MS=""
FULL_FIND=0

usage() {
    cat <<USAGE
Usage: $0 [--samples N] [--warmup N] [--max-scan-ms MS] [--full-find 0|1] [--help]

  --samples      Timed scans, 3..100 (default 5).
  --warmup       Untimed scans first, 0..20 (default 1).
  --max-scan-ms  Optional goal for the median scan time. No default goal.
  --full-find    1 includes the root file system find in the scan (default 0).
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples|--warmup|--max-scan-ms|--full-find)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --samples) SAMPLES=$2 ;;
                --warmup) WARMUP=$2 ;;
                --max-scan-ms) MAX_SCAN_MS=$2 ;;
                --full-find) FULL_FIND=$2 ;;
            esac
            shift 2
            ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
if ! is_unsigned_number "$SAMPLES" || [ "$SAMPLES" -lt 3 ] || [ "$SAMPLES" -gt 100 ]; then
    test_result_finish FAIL "SAMPLES must be an integer 3..100, got '$SAMPLES'"
fi
if ! is_unsigned_number "$WARMUP" || [ "$WARMUP" -lt 0 ] || [ "$WARMUP" -gt 20 ]; then
    test_result_finish FAIL "WARMUP must be an integer 0..20, got '$WARMUP'"
fi
if [ -n "$MAX_SCAN_MS" ] && ! is_unsigned_number "$MAX_SCAN_MS"; then
    test_result_finish FAIL "--max-scan-ms must be an unsigned integer, got '$MAX_SCAN_MS'"
fi
case "$FULL_FIND" in 0|1) ;; *) test_result_finish FAIL "--full-find must be 0 or 1, got '$FULL_FIND'" ;; esac

# scan_libs: set SCAN_HITS to every libion hit (ldcache, lib dirs, optional
# rootfs find), SCAN_LD_STATE to ok|unavailable and SCAN_DIRS to the number of
# readable library dirs.
scan_libs() {
    if ion_ldcache_available; then
        SCAN_LD_STATE=ok
    else
        SCAN_LD_STATE=unavailable
    fi
    SCAN_DIRS=$(ion_libdir_count)
    SCAN_HITS="$(ion_ldcache_scan)
$(ion_libdir_scan)"
    if [ "$FULL_FIND" -eq 1 ]; then
        SCAN_HITS="$SCAN_HITS
$(ion_rootfs_scan)"
    fi
    SCAN_HITS="$(printf '%s\n' "$SCAN_HITS" | sed '/^$/d' | sort -u)"
}

one_scan() {
    scan_libs
    os_all="$(printf '%s\n%s\n%s\n%s\n' "$SCAN_HITS" "$(ion_dev_scan)" "$(ion_config_scan)" "$(ion_maps_scan)" | sed '/^$/d')"
}
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
TABLE="$OUT_DIR/kpi.tsv"
log_info "Kernel $(uname -r 2>/dev/null) samples=$SAMPLES warmup=$WARMUP full-find=$FULL_FIND workload=ldcache+libdir+devnode+config+maps scan, base image"
w=0
while [ "$w" -lt "$WARMUP" ]; do
    one_scan
    w=$((w + 1))
done
printf 'sample\tscan_ms\thits\n' >"$TABLE"
i=1
while [ "$i" -le "$SAMPLES" ]; do
    s=$(get_monotonic_ms)
    one_scan
    e=$(get_monotonic_ms)
    hits=$(printf '%s
' "$os_all" | sed '/^$/d' | wc -l)
    printf '%s\t%s\t%s\n' "$i" "$((e - s))" "$hits" >>"$TABLE"
    log_info "sample $i: scan_ms=$((e - s)) hits=$hits ldcache=$SCAN_LD_STATE libdirs=$SCAN_DIRS"
    if [ "$SCAN_LD_STATE" != "ok" ] && [ "$SCAN_DIRS" -eq 0 ]; then
        test_result_finish SKIP "Neither the ldconfig cache nor any standard library directory is readable"
    fi
    if [ "$hits" -gt 0 ]; then
        ion_log_hits "sample $i" "$os_all"
        test_result_finish FAIL "Legacy ION interface found while measuring sample $i: $(printf '%s\n' "$os_all" | head -n 1)"
    fi
    i=$((i + 1))
done
STATS=$(awk -F'\t' 'NR > 1 { print $2 }' "$TABLE" | sort -n | awk '
    { v[NR] = $1 }
    END { m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
          printf "%s %s %s", m, v[1], v[NR] }')
MED=${STATS%% *}
MIN=${STATS#* }
MAX=${MIN#* }
MIN=${MIN%% *}
log_info "KPI scan time (ms, n=$SAMPLES): median=$MED min=$MIN max=$MAX"
cat "$TABLE"
if [ -z "$MED" ]; then
    test_result_finish FAIL "No valid timing samples in $TABLE"
fi
test_result_record PASS "Measured $SAMPLES clean scans, median ${MED} ms, table $TABLE"
if [ -n "$MAX_SCAN_MS" ]; then
    if awk -v m="$MED" -v g="$MAX_SCAN_MS" 'BEGIN { exit !(m <= g) }'; then
        test_result_record PASS "Median $MED ms <= goal $MAX_SCAN_MS ms"
    else
        test_result_record FAIL "Median scan time $MED ms exceeds goal $MAX_SCAN_MS ms"
    fi
fi
test_result_finish
