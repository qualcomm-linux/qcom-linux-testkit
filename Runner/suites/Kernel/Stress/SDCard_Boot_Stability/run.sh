#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# SDCard_Boot_Stability: bounded repeated read-back of the SD card boot area.
# Read-only. Each iteration re-reads the first READ_MIB MiB and a mid-card
# region, compares their sha256 with the baseline, checks the card is still
# listed with the same capacity, and the run checks open fds, MemAvailable and
# new mmc/ext4/vfat kernel faults.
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

SUITE_NAME="SDCard_Boot_Stability"
TESTNAME="$SUITE_NAME"
SD_DEVICE="${SD_DEVICE:-}"
READ_MIB="${READ_MIB:-4}"
ITERATIONS="${ITERATIONS:-20}"
DURATION="${DURATION:-0}"
MEM_GROWTH_KB="${MEM_GROWTH_KB:-65536}"

usage() {
    cat >&2 <<USAGE
Usage: $0 [--sd-device NAME] [--read-mib N] [--iterations N] [--duration SEC] [--result-name NAME]
  --read-mib N     MiB per region, 1 to 64 (default: $READ_MIB)
  --iterations N   iterations, 1 to 100000 (default: $ITERATIONS)
  --duration SEC   stop after SEC seconds when > 0 (default: $DURATION)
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
        --iterations)
            if [ $# -lt 2 ]; then ARG_ERROR="Missing value for $1"; break; fi
            ITERATIONS="$2"; shift 2 ;;
        --duration)
            if [ $# -lt 2 ]; then ARG_ERROR="Missing value for $1"; break; fi
            DURATION="$2"; shift 2 ;;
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

for v in "$READ_MIB" "$ITERATIONS" "$DURATION"; do
    case "$v" in
        ""|*[!0-9]*) test_result_finish FAIL "--read-mib, --iterations and --duration must be decimals (got '$v')" ;;
    esac
done
if [ "$READ_MIB" -lt 1 ] || [ "$READ_MIB" -gt 64 ] || [ "$ITERATIONS" -lt 1 ] || [ "$ITERATIONS" -gt 100000 ]; then
    test_result_finish FAIL "--read-mib must be 1 to 64 and --iterations 1 to 100000"
fi

log_info "Suite $SUITE_NAME host=$(uname -n) kernel=$(uname -r) read-mib=$READ_MIB iterations=$ITERATIONS duration=$DURATION"
for t in dd blockdev sha256sum; do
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
if [ -z "$bytes" ] || [ "$bytes" -lt $((READ_MIB * 2097152)) ]; then
    test_result_finish SKIP "SD card $dev (${bytes:-?} bytes) is smaller than two regions of $READ_MIB MiB"
fi
mkdir -p "$PWD/results" || test_result_finish FAIL "Cannot create $PWD/results"
mid=$(( (bytes / 1048576) / 2 ))

region_sha() { # skip-MiB
    blockdev --flushbufs "$dev" 2>/dev/null || true
    dd if="$dev" bs=1M skip="$1" count="$READ_MIB" 2>/dev/null | sha256sum | awk '{print $1}'
}
mem_avail_kb() { awk '/^MemAvailable:/ { print $2 }' /proc/meminfo; }
fd_count() { find /proc/$$/fd -mindepth 1 2>/dev/null | wc -l; }

dmesg >"$PWD/results/dmesg_before.log" 2>/dev/null
lines_before="$(wc -l <"$PWD/results/dmesg_before.log" | tr -d ' ')"
base_a="$(region_sha 0)"
base_b="$(region_sha "$mid")"
mem0="$(mem_avail_kb)"
fd0="$(fd_count)"
log_info "baseline: first=$base_a mid=$base_b MemAvailable=${mem0}kB fds=$fd0 capacity=$bytes"
if [ -z "$base_a" ] || [ -z "$base_b" ]; then
    test_result_finish FAIL "Baseline read of $dev returned no data"
fi

start="$(get_monotonic_seconds)"
i=1
done_it=0
while [ "$i" -le "$ITERATIONS" ]; do
    if [ "$DURATION" -gt 0 ] && [ $(( $(get_monotonic_seconds) - start )) -ge "$DURATION" ]; then
        log_info "Duration $DURATION s reached after $done_it iterations"
        break
    fi
    sd_now="$(sdb_select_sd_card "$sd")" || { test_result_record FAIL "Iteration $i: SD card $sd is no longer listed by the mmc host"; break; }
    cb="$(blockdev --getsize64 "$dev" 2>/dev/null)"
    a="$(region_sha 0)"
    b="$(region_sha "$mid")"
    log_info "iter $i/$ITERATIONS: card=$sd_now capacity=$cb first=$a mid=$b"
    if [ "$cb" != "$bytes" ]; then
        test_result_record FAIL "Iteration $i: capacity changed from $bytes to ${cb:-?}"
        break
    fi
    if [ "$a" != "$base_a" ] || [ "$b" != "$base_b" ]; then
        test_result_record FAIL "Iteration $i: read-back differs from baseline (first $a vs $base_a, mid $b vs $base_b)"
        break
    fi
    done_it=$i
    i=$((i + 1))
done

mem1="$(mem_avail_kb)"
fd1="$(fd_count)"
log_info "end: iterations=$done_it MemAvailable ${mem0}kB -> ${mem1}kB, fds $fd0 -> $fd1"
if [ "$fd1" -gt $((fd0 + 2)) ]; then
    test_result_record FAIL "Open file descriptors grew from $fd0 to $fd1"
fi
if [ -n "$mem0" ] && [ -n "$mem1" ] && [ $((mem0 - mem1)) -gt "$MEM_GROWTH_KB" ]; then
    test_result_record FAIL "MemAvailable fell by $((mem0 - mem1)) kB (limit $MEM_GROWTH_KB kB)"
fi

dmesg >"$PWD/results/dmesg_after.log" 2>/dev/null
tail -n +"$((lines_before + 1))" "$PWD/results/dmesg_after.log" >"$PWD/results/dmesg_delta.log"
kernel_fault_report "$PWD/results/dmesg_delta.log" 'mmc[0-9]|mmcblk|sdhci' "$PWD/results" "SD read loop"
krc=$?
case "$krc" in
    0) test_result_record FAIL "New mmc/mmcblk/sdhci kernel fault during the loop (KERNEL-FAULT lines above)" ;;
    1) log_info "No new mmc kernel fault in $(wc -l <"$PWD/results/dmesg_delta.log" | tr -d ' ') new log lines" ;;
    *) test_result_record SKIP "Kernel log unreadable, clean mmc log not claimed" ;;
esac
if [ "$done_it" -ge 1 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_record PASS "$done_it iterations of two $READ_MIB MiB regions reproduced the baseline, no fd or memory growth, no new mmc fault"
fi
test_result_finish
