#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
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
. "$TOOLS/lib_kvm.sh"

TESTNAME="KVM_QEMU_Guest_Sharing_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

GUESTS=2
TRANSPORT=9p
GUEST_TIMEOUT=180
EXTRA=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --guests) GUESTS="${2:-}"; shift 2 || break ;;
        --transport) TRANSPORT="${2:-}"; shift 2 || break ;;
        --guest-timeout) GUEST_TIMEOUT="${2:-}"; shift 2 || break ;;
        --kernel|--busybox|--mem|--payload-kb) EXTRA="$EXTRA $1 ${2:-}"; shift 2 || break ;;
        --allow-tcg) EXTRA="$EXTRA --allow-tcg"; shift ;;
        -h|--help)
            echo "Usage: $0 [--guests N] [--transport 9p|virtiofs] [--guest-timeout S] [--kernel F] [--busybox F] [--mem MiB] [--payload-kb N] [--allow-tcg]"
            test_result_finish SKIP "$TESTNAME SKIP - usage requested" ;;
        *) test_result_finish FAIL "$TESTNAME FAIL - unknown or incomplete option: $1" ;;
    esac
done
if [ "$#" -gt 0 ]; then
    test_result_finish FAIL "$TESTNAME FAIL - option is missing its value"
fi
case "$GUESTS$GUEST_TIMEOUT" in
    ''|*[!0-9]*) test_result_finish FAIL "$TESTNAME FAIL - --guests and --guest-timeout must be positive integers" ;;
esac
case "$TRANSPORT" in
    9p|virtiofs) ;;
    *) test_result_finish FAIL "$TESTNAME FAIL - --transport must be 9p or virtiofs" ;;
esac
if [ "$GUESTS" -lt 2 ]; then
    test_result_finish FAIL "$TESTNAME FAIL - --guests must be at least 2 to overlap"
fi
CPUS="$(nproc 2>/dev/null || echo 1)"
if [ "$GUESTS" -gt "$CPUS" ]; then
    log_info "bounding guests $GUESTS to online CPUs $CPUS"
    GUESTS="$CPUS"
fi
if [ "$GUESTS" -lt 2 ]; then
    test_result_finish SKIP "$TESTNAME SKIP - only $CPUS CPU online, at least 2 are needed to overlap guests"
fi

VAL="$SCRIPT_DIR/../KVM_QEMU_Guest_Sharing_Network_Validation/run.sh"
if [ ! -f "$VAL" ]; then
    test_result_finish FAIL "$TESTNAME FAIL - missing $VAL"
fi
OUT="$SCRIPT_DIR/results/$TESTNAME"
mkdir -p "$OUT" || test_result_finish FAIL "$TESTNAME FAIL - cannot create results directory"
# The result globs below read guest*.out: drop the files of an earlier run with more guests.
rm -f "$OUT"/guest*.out "$OUT"/guest*.res
# PIDS holds one runner-pid:reader-pid pair per guest, in guest order.
PIDS=""
on_signal() {
    for pr in $PIDS; do
        kill "${pr%%:*}" 2>/dev/null
    done
    i=1
    for pr in $PIDS; do
        kvm_stream_finish "${pr%%:*}" "${pr#*:}" "$OUT/guest$i.out"
        i=$((i + 1))
    done
    test_result_finish FAIL "$TESTNAME FAIL - interrupted"
}
trap on_signal HUP INT TERM

HOST_MARK="$(kernel_log_mark 2>/dev/null || true)"
log_info "Selection: guests=$GUESTS transport=$TRANSPORT timeout=${GUEST_TIMEOUT}s extra='$EXTRA' (each guest has its own share dir, token and result file)"
# Seed the wall clock and wait for time synchronization once here; the nested
# validation runs do not wait again. Durations stay monotonic.
ensure_reasonable_clock || :
wait_for_time_sync || :
TIME_SYNC_WAIT=0
export TIME_SYNC_WAIT
i=1
while [ "$i" -le "$GUESTS" ]; do
    : >"$OUT/guest$i.res"
    # Each guest's output is saved to guest$i.out and streamed tagged [guest$i].
    # shellcheck disable=SC2086
    kvm_stream_start "guest$i" "$OUT/guest$i.out" sh "$VAL" --transports "$TRANSPORT" --guest-timeout "$GUEST_TIMEOUT" --outdir "$OUT/guest$i" --res-file "$OUT/guest$i.res" $EXTRA ||
        test_result_finish FAIL "$TESTNAME FAIL - cannot start guest $i"
    PIDS="$PIDS $KVM_STREAM_PID:$KVM_STREAM_READER"
    i=$((i + 1))
done
log_info "started guest runners (runner:reader pids):$PIDS"
i=1
npass=0
nskip=0
nfail=0
for pr in $PIDS; do
    p="${pr%%:*}"
    kvm_stream_finish "$p" "${pr#*:}" "$OUT/guest$i.out"
    rc=$?
    res="$(cat "$OUT/guest$i.res" 2>/dev/null)"
    log_info "guest $i pid=$p rc=$rc result='$res'"
    case "$res" in
        *" PASS"*) npass=$((npass + 1)); test_result_record PASS "guest $i ($TRANSPORT) passed while $GUESTS guests ran together" ;;
        *" SKIP"*) nskip=$((nskip + 1)); test_result_record SKIP "guest $i ($TRANSPORT) skipped: $(grep '^\[SKIP\]' "$OUT/guest$i.out" | head -n 1)" ;;
        *)
            nfail=$((nfail + 1))
            test_result_record FAIL "guest $i ($TRANSPORT) failed or published no result (rc=$rc, result='$res'), first: $(grep -m 1 '^\[FAIL\]' "$OUT/guest$i.out" 2>/dev/null | cut -c1-200)" ;;
    esac
    i=$((i + 1))
done
log_info "summary: guests=$GUESTS pass=$npass skip=$nskip fail=$nfail"
# Every guest runs the same configuration, so a SKIP next to a PASS is uneven:
# the skipped guest did not run under overlap.
if [ "$nfail" -eq 0 ] && [ "$npass" -eq 0 ]; then
    test_result_finish SKIP "$TESTNAME SKIP - every guest skipped, nothing overlapped: $(grep -h '^\[SKIP\]' "$OUT"/guest*.out | head -n 1)"
fi
if [ "$nfail" -eq 0 ] && { [ "$nskip" -gt 0 ] || [ "$npass" -lt 2 ]; }; then
    kvm_host_log_since "$HOST_MARK" "$OUT/host-dmesg.log" host-dmesg
    test_result_record FAIL "only $npass of $GUESTS guests passed and $nskip skipped unevenly, so not every guest ran under overlap: $(grep -h '^\[SKIP\]' "$OUT"/guest*.out | head -n 1)"
fi
test_result_finish
