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
        -h|--help)
            echo "Usage: $0 [--guests N] [--transport 9p|virtiofs] [--guest-timeout S] [--kernel F] [--busybox F] [--mem MiB] [--payload-kb N]"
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
PIDS=""
on_signal() {
    for p in $PIDS; do
        kill "$p" 2>/dev/null
    done
    for p in $PIDS; do
        wait "$p" 2>/dev/null
    done
    test_result_finish FAIL "$TESTNAME FAIL - interrupted"
}
trap on_signal HUP INT TERM

log_info "Selection: guests=$GUESTS transport=$TRANSPORT timeout=${GUEST_TIMEOUT}s extra='$EXTRA' (each guest has its own share dir, token and result file)"
i=1
while [ "$i" -le "$GUESTS" ]; do
    : >"$OUT/guest$i.res"
    # shellcheck disable=SC2086
    sh "$VAL" --transports "$TRANSPORT" --guest-timeout "$GUEST_TIMEOUT" --outdir "$OUT/guest$i" --res-file "$OUT/guest$i.res" $EXTRA >"$OUT/guest$i.out" 2>&1 &
    PIDS="$PIDS $!"
    i=$((i + 1))
done
log_info "started guest runners:$PIDS"
i=1
npass=0
nskip=0
nfail=0
for p in $PIDS; do
    wait "$p"
    rc=$?
    res="$(cat "$OUT/guest$i.res" 2>/dev/null)"
    log_info "guest $i pid=$p rc=$rc result='$res'"
    case "$res" in
        *" PASS"*) npass=$((npass + 1)); test_result_record PASS "guest $i ($TRANSPORT) passed while $GUESTS guests ran together" ;;
        *" SKIP"*) nskip=$((nskip + 1)); test_result_record SKIP "guest $i ($TRANSPORT) skipped: $(grep '^\[SKIP\]' "$OUT/guest$i.out" | head -n 1)" ;;
        *)
            nfail=$((nfail + 1))
            tail -n 40 "$OUT/guest$i.out"
            test_result_record FAIL "guest $i ($TRANSPORT) failed or published no result (rc=$rc, result='$res')" ;;
    esac
    i=$((i + 1))
done
log_info "summary: guests=$GUESTS pass=$npass skip=$nskip fail=$nfail"
if [ "$nfail" -eq 0 ] && [ "$npass" -lt 2 ]; then
    if [ "$npass" -eq 0 ]; then
        test_result_finish SKIP "$TESTNAME SKIP - every guest skipped, nothing overlapped: $(grep -h '^\[SKIP\]' "$OUT"/guest*.out | head -n 1)"
    fi
    test_result_record FAIL "only $npass of $GUESTS guests passed and $nskip skipped unevenly, so the guests did not overlap"
fi
test_result_finish
