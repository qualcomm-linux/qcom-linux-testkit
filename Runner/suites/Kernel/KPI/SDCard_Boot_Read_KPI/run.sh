#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# SDCard_Boot_Read_KPI: sequential read throughput of the SD card (the boot
# media of the SD boot flow). Read-only. One warm-up read, then SAMPLES timed
# reads of READ_MIB MiB with the page cache flushed before each. Reports
# min/median/max MiB/s; FAILs only when the optional MIN_MBPS goal is missed
# or a sample returns no data.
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
. "$TOOLS/lib_sdcard_boot.sh"

SUITE_NAME="SDCard_Boot_Read_KPI"
TESTNAME="$SUITE_NAME"
SD_DEVICE="${SD_DEVICE:-}"
READ_MIB="${READ_MIB:-64}"
SAMPLES="${SAMPLES:-5}"
MIN_MBPS="${MIN_MBPS:-0}"

usage() {
    cat >&2 <<USAGE
Usage: $0 [--sd-device NAME] [--read-mib N] [--samples N] [--min-mbps N] [--result-name NAME]
  --read-mib N   MiB per sample, 1 to 1024 (default: $READ_MIB)
  --samples N    timed samples, 3 to 50 (default: $SAMPLES)
  --min-mbps N   goal for the median in MiB/s, 0 = report only (default: $MIN_MBPS)
Read-only. SKIP when no SD card is present or only the boot disk is an SD card.
USAGE
}

ARG_ERROR=""
while [ $# -gt 0 ]; do
    case "$1" in
        --sd-device)
            if [ $# -lt 2 ]; then ARG_ERROR="Missing value for $1"; break; fi
            SD_DEVICE="$2"; shift 2 ;;
        --read-mib)
            if [ $# -lt 2 ]; then ARG_ERROR="Missing value for $1"; break; fi
            READ_MIB="$2"; shift 2 ;;
        --samples)
            if [ $# -lt 2 ]; then ARG_ERROR="Missing value for $1"; break; fi
            SAMPLES="$2"; shift 2 ;;
        --min-mbps)
            if [ $# -lt 2 ]; then ARG_ERROR="Missing value for $1"; break; fi
            MIN_MBPS="$2"; shift 2 ;;
        --result-name)
            if [ $# -lt 2 ]; then ARG_ERROR="Missing value for $1"; break; fi
            TESTNAME="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) ARG_ERROR="Unknown argument: $1"; break ;;
    esac
done

test_path=$(find_test_case_by_name "$SUITE_NAME" 2>/dev/null) || test_path="$SCRIPT_DIR"
cd "$test_path" || exit 1
test_result_valid_name "$TESTNAME" || { echo "[FAIL] Invalid --result-name $TESTNAME" >&2; exit 1; }
test_result_init "$TESTNAME" "$PWD/$TESTNAME.res" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

if [ -n "$ARG_ERROR" ]; then
    usage
    test_result_finish FAIL "Invalid or incomplete argument: $ARG_ERROR"
fi

for v in "$READ_MIB" "$SAMPLES" "$MIN_MBPS"; do
    case "$v" in
        ""|*[!0-9]*) test_result_finish FAIL "--read-mib, --samples and --min-mbps must be decimals (got '$v')" ;;
    esac
done
if [ "$READ_MIB" -lt 1 ] || [ "$READ_MIB" -gt 1024 ] || [ "$SAMPLES" -lt 3 ] || [ "$SAMPLES" -gt 50 ]; then
    test_result_finish FAIL "--read-mib must be 1 to 1024 and --samples 3 to 50"
fi

log_info "Suite $SUITE_NAME host=$(uname -n) kernel=$(uname -r) read-mib=$READ_MIB samples=$SAMPLES min-mbps=$MIN_MBPS workload=sequential dd bs=1M, base build"
for t in dd blockdev sort awk; do
    command -v "$t" >/dev/null 2>&1 || test_result_finish SKIP "Required tool $t is not installed on this image"
done
sd="$(sdb_select_sd_card "$SD_DEVICE")"
rc=$?
case "$rc" in
    0) ;;
    2) test_result_finish SKIP "No SD card detected (no mmc host with card type SD)" ;;
    *) test_result_finish SKIP "The only SD card is the current boot/root disk ($(sdb_root_disk)) or does not match --sd-device '$SD_DEVICE'" ;;
esac
dev="$(sdb_devdir)/$sd"
[ -b "$dev" ] || test_result_finish FAIL "SD card $sd is bound but $dev is not a block device"
bytes="$(blockdev --getsize64 "$dev" 2>/dev/null)"
if [ -z "$bytes" ] || [ "$bytes" -lt $((READ_MIB * 1048576)) ]; then
    test_result_finish SKIP "SD card $dev (${bytes:-?} bytes) is smaller than --read-mib $READ_MIB MiB"
fi
mkdir -p "$PWD/results" || test_result_finish FAIL "Cannot create $PWD/results"
OUT="$PWD/results/sd_read_kpi.csv"
echo "sample,mib,ms,mib_per_s" >"$OUT"

sd_read_ms() {
    blockdev --flushbufs "$dev" 2>/dev/null || true
    [ -w /proc/sys/vm/drop_caches ] && echo 3 >/proc/sys/vm/drop_caches 2>/dev/null
    t0="$(get_monotonic_ms)"
    got="$(dd if="$dev" of=/dev/null bs=1M count="$READ_MIB" 2>&1 >/dev/null | tr '\n' ' ')"
    t1="$(get_monotonic_ms)"
    SD_MS=$((t1 - t0))
    SD_DD="$got"
}

sd_read_ms
log_info "warm-up: ${SD_MS} ms ($SD_DD)"
i=1
bad=0
while [ "$i" -le "$SAMPLES" ]; do
    sd_read_ms
    if [ "$SD_MS" -le 0 ]; then
        test_result_record FAIL "Sample $i: invalid duration ${SD_MS} ms ($SD_DD)"
        bad=1
        i=$((i + 1))
        continue
    fi
    case "$SD_DD" in
        *"$((READ_MIB * 1048576)) bytes"*|*"${READ_MIB}+0 records out"*) ;;
        *) test_result_record FAIL "Sample $i: dd did not read $READ_MIB MiB ($SD_DD)"; bad=1 ;;
    esac
    rate=$((READ_MIB * 1000 / SD_MS))
    echo "$i,$READ_MIB,$SD_MS,$rate" >>"$OUT"
    log_info "sample $i: $READ_MIB MiB in $SD_MS ms = $rate MiB/s"
    i=$((i + 1))
done
[ "$bad" = 0 ] || test_result_finish FAIL "Invalid KPI samples, see the sample lines above"
sorted="$(tail -n +2 "$OUT" | cut -d, -f4 | sort -n)"
min="$(echo "$sorted" | head -n 1)"
max="$(echo "$sorted" | tail -n 1)"
med="$(echo "$sorted" | awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}')"
log_info "KPI table: device=$dev workload=sequential-read bs=1M size=${READ_MIB}MiB samples=$SAMPLES"
log_info "KPI result: min=$min median=$med max=$max MiB/s (goal median >= $MIN_MBPS, 0 = report only)"
if [ "$MIN_MBPS" -gt 0 ] && [ "$med" -lt "$MIN_MBPS" ]; then
    test_result_record FAIL "Median read throughput $med MiB/s is below the goal $MIN_MBPS MiB/s (min=$min max=$max)"
else
    test_result_record PASS "SD sequential read: min=$min median=$med max=$max MiB/s over $SAMPLES samples of $READ_MIB MiB"
fi
test_result_finish
