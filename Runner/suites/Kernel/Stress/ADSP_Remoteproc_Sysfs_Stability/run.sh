#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# ADSP_Remoteproc_Sysfs_ABI: functional validation of the remoteproc sysfs ABI
# of every ADSP instance (drivers/remoteproc/remoteproc_sysfs.c). Never stops,
# starts or crashes the DSP; every attribute it changes is restored.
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
. "$TOOLS/lib_adsp_rproc.sh"

TESTNAME="ADSP_Remoteproc_Sysfs_Stability"
RES_FILE="${RES_FILE:-$SCRIPT_DIR/$TESTNAME.res}"
OUT_BASE="${OUT_BASE:-$SCRIPT_DIR/results}"
REQUIRE="${REQUIRE:-0}"
ITERATIONS="${ITERATIONS:-300}"
MEM_GROWTH_KB="${MEM_GROWTH_KB:-20480}"
SLAB_GROWTH_KB="${SLAB_GROWTH_KB:-4096}"
FD_GROWTH="${FD_GROWTH:-2}"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

usage() {
    echo "Usage: $0 [--require 0|1] [--iterations N] [--mem-growth-kb N] [--slab-growth-kb N] [--fd-growth N]"
}

num_ok() {
    case "$1" in
        ''|*[!0-9]*|0[0-9]*) return 1 ;;
    esac
    [ "${#1}" -le 7 ]
}

while [ $# -gt 0 ]; do
    case "$1" in
        --require|--iterations|--mem-growth-kb|--slab-growth-kb|--fd-growth)
            [ $# -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --require) REQUIRE="$2" ;;
                --iterations) ITERATIONS="$2" ;;
                --mem-growth-kb) MEM_GROWTH_KB="$2" ;;
                --slab-growth-kb) SLAB_GROWTH_KB="$2" ;;
                --fd-growth) FD_GROWTH="$2" ;;
            esac
            shift 2
            ;;
        -h|--help)
            usage
            test_result_finish SKIP "help requested, no test run"
            ;;
        *)
            usage
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

case "$REQUIRE" in
    0|1) ;;
    *) test_result_finish FAIL "--require must be 0 or 1, got '$REQUIRE'" ;;
esac
for v in "$ITERATIONS" "$MEM_GROWTH_KB" "$SLAB_GROWTH_KB" "$FD_GROWTH"; do
    if ! num_ok "$v"; then
        test_result_finish FAIL "numeric options must be decimals without leading zeros, got '$v'"
    fi
done
if [ "$ITERATIONS" -eq 0 ] || [ "$ITERATIONS" -gt 100000 ]; then
    test_result_finish FAIL "--iterations must be 1-100000, got $ITERATIONS"
fi

OUT_DIR=$(test_create_run_directory "$OUT_BASE/$TESTNAME") ||
    test_result_finish FAIL "cannot create evidence directory under $OUT_BASE"
# shellcheck disable=SC2034 # read by lib_adsp_rproc.sh
ARP_TMPDIR="$OUT_DIR"
LIST="$OUT_DIR/instances.txt"
TARGET=""
ORIG_CORE=""

cleanup() {
    if [ -n "$TARGET" ] && [ -n "$ORIG_CORE" ] &&
       [ "$(arp_read "$TARGET" coredump)" != "$ORIG_CORE" ]; then
        if ! arp_write "$TARGET" coredump "$ORIG_CORE" || [ "$(arp_read "$TARGET" coredump)" != "$ORIG_CORE" ]; then
            log_fail "could not restore coredump='$ORIG_CORE' on $TARGET (err=$ARP_ERR)"
            return 1
        fi
    fi
    return 0
}
# shellcheck disable=SC2034 # consumed by test_result_finalize
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

arp_discover "$LIST"
disc_rc=$?
if [ "$disc_rc" -ne 0 ]; then
    dt_has_remoteproc_fw adsp
    dt_rc=$?
    case "$dt_rc" in
        0) test_result_finish FAIL "ADSP is enabled in DT but no ADSP remoteproc is exposed" ;;
        1) test_result_finish_unavailable "$REQUIRE" "no ADSP remoteproc in sysfs and no enabled ADSP in DT" ;;
        *) test_result_finish FAIL "no ADSP remoteproc (discover rc=$disc_rc) and the runtime DT could not be scanned (rc=$dt_rc)" ;;
    esac
fi
IFS='|' read -r TARGET T_NAME T_FW T_STATE <"$LIST"
ORIG_CORE=$(arp_read "$TARGET" coredump)
ORIG_REC=$(arp_read "$TARGET" recovery)
log_info "Selection: iterations=$ITERATIONS mem_growth_kb=$MEM_GROWTH_KB slab_growth_kb=$SLAB_GROWTH_KB fd_growth=$FD_GROWTH target=$TARGET name='$T_NAME' firmware='$T_FW' state='$T_STATE' coredump='$ORIG_CORE' recovery='$ORIG_REC'"
if [ -z "$T_NAME" ] || [ -z "$T_FW" ] || ! arp_state_valid "$T_STATE"; then
    test_result_finish FAIL "baseline invalid: name='$T_NAME' firmware='$T_FW' state='$T_STATE'"
fi
case "$ORIG_CORE" in
    disabled|enabled|inline) ;;
    *) ORIG_CORE=""; test_result_finish FAIL "baseline coredump unreadable or invalid" ;;
esac
WRITABLE=0
if arp_owner_writable "$TARGET" coredump && [ "$T_STATE" != crashed ]; then
    WRITABLE=1
fi

memavail() {
    awk '/^MemAvailable:/ {print $2; exit}' /proc/meminfo 2>/dev/null
}
fdcount() {
    fdc=0
    for fdp in "/proc/$$/fd"/*; do
        [ -e "$fdp" ] && fdc=$((fdc + 1))
    done
    echo "$fdc"
}
slab() {
    awk '/^SUnreclaim:/ {print $2; exit}' /proc/meminfo 2>/dev/null
}

scan_dmesg_errors "$OUT_DIR/dmesg_before" "remoteproc[0-9]*|adsp|rproc" "dummy regulator"
BASE_STATUS="${DMESG_ACCESS_STATUS:-unknown}"

mem0=$(memavail); fd0=$(fdcount); sl0=$(slab)
log_info "baseline: MemAvailable_kB=${mem0:-n/a} SUnreclaim_kB=${sl0:-n/a} open_fds=$fd0 coredump_writes=$WRITABLE"
log_info "iter | state | coredump | mem_kB | fds"

i=0; bad=""
while [ "$i" -lt "$ITERATIONS" ]; do
    i=$((i + 1))
    n=$(arp_read "$TARGET" name); f=$(arp_read "$TARGET" firmware); s=$(arp_read "$TARGET" state)
    c=$(arp_read "$TARGET" coredump)
    if [ "$WRITABLE" -eq 1 ]; then
        case $((i % 3)) in 0) v=disabled ;; 1) v=enabled ;; *) v=inline ;; esac
        if ! arp_write "$TARGET" coredump "$v"; then
            bad="iteration $i: write coredump '$v' failed: $ARP_ERR"
            break
        fi
        c=$(arp_read "$TARGET" coredump)
        if [ "$c" != "$v" ]; then
            bad="iteration $i: coredump wrote '$v' read '$c'"
            break
        fi
    fi
    if [ ! -d "$TARGET" ] || [ "$n" != "$T_NAME" ] || [ "$f" != "$T_FW" ] || [ "$s" != "$T_STATE" ]; then
        bad="iteration $i: instance changed: name='$n' firmware='$f' state='$s' (baseline '$T_NAME' '$T_FW' '$T_STATE')"
        break
    fi
    if [ $((i % 20)) -eq 0 ] || [ "$i" -le 3 ] || [ "$i" -eq "$ITERATIONS" ]; then
        log_info "$i | $s | $c | $(memavail) | $(fdcount)"
    fi
done
if [ -n "$bad" ]; then
    test_result_record FAIL "$bad"
else
    test_result_record PASS "$i iterations: instance stable (coredump writes per iteration: $WRITABLE)"
fi

mem1=$(memavail); fd1=$(fdcount); sl1=$(slab)
log_info "end: MemAvailable_kB=${mem1:-n/a} SUnreclaim_kB=${sl1:-n/a} open_fds=$fd1"
if [ "$fd1" -le $((fd0 + FD_GROWTH)) ]; then
    test_result_record PASS "open fds $fd0 -> $fd1 (limit +$FD_GROWTH)"
else
    test_result_record FAIL "open fd growth $fd0 -> $fd1 exceeds +$FD_GROWTH"
fi
# SUnreclaim is the kernel-leak signal. MemAvailable also moves with page cache
# and userspace activity (LAVA log, evidence files), so it gates only when
# SUnreclaim is unreadable and is otherwise reported for reference.
if [ -n "$sl0" ] && [ -n "$sl1" ]; then
    log_info "MemAvailable $mem0 -> $mem1 kB (informational, reclaimable cache included)"
    if [ $((sl1 - sl0)) -le "$SLAB_GROWTH_KB" ]; then
        test_result_record PASS "SUnreclaim $sl0 -> $sl1 kB (limit +${SLAB_GROWTH_KB} kB)"
    else
        test_result_record FAIL "SUnreclaim grew $sl0 -> $sl1 kB, more than $SLAB_GROWTH_KB kB"
    fi
elif [ -z "$mem0" ] || [ -z "$mem1" ]; then
    test_result_record SKIP "SUnreclaim and MemAvailable not readable from /proc/meminfo"
elif [ $((mem0 - mem1)) -le "$MEM_GROWTH_KB" ]; then
    test_result_record PASS "MemAvailable $mem0 -> $mem1 kB (limit -${MEM_GROWTH_KB} kB)"
else
    test_result_record FAIL "MemAvailable dropped $mem0 -> $mem1 kB, more than $MEM_GROWTH_KB kB"
fi

scan_dmesg_errors "$OUT_DIR/dmesg_after" "remoteproc[0-9]*|adsp|rproc" "dummy regulator"
if [ "$BASE_STATUS" != available ] || [ "${DMESG_ACCESS_STATUS:-unknown}" != available ]; then
    test_result_record SKIP "kernel log unavailable (before=$BASE_STATUS after=${DMESG_ACCESS_STATUS:-unknown})"
else
    new="$OUT_DIR/new_errors.log"
    grep -vxFf "$OUT_DIR/dmesg_before/dmesg_errors.log" "$OUT_DIR/dmesg_after/dmesg_errors.log" >"$new" 2>/dev/null || true
    if [ -s "$new" ]; then
        log_file_with_label_escaped KERNEL-FAULT "$new"
        test_result_record FAIL "new remoteproc/ADSP kernel errors during the run"
    else
        test_result_record PASS "no new remoteproc/ADSP kernel errors"
    fi
fi

test_result_finish
