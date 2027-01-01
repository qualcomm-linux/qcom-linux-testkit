#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Repeat KVM_QEMU_Guest_Preempt_Model_Validation ITERATIONS times with the same
# guest kernel: every launch must pass and report the same build (uname -r,
# uname -v, preemption model). A SKIP after a launch that ran is a FAIL.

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

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kvm.sh"

TESTNAME="KVM_QEMU_Guest_Preempt_Model_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

ITERATIONS=3
EXTRA=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations) ITERATIONS="${2:-}"; shift 2 || break ;;
        --guest-kernel|--vcpus|--mem|--busybox|--guest-timeout)
            [ -n "${2:-}" ] || test_result_finish FAIL "$TESTNAME FAIL - option $1 is missing its value"
            EXTRA="$EXTRA $1 $2"; shift 2 || break ;;
        --allow-tcg) EXTRA="$EXTRA --allow-tcg"; shift ;;
        -h|--help)
            echo "Usage: $0 [--iterations N (>=2, default 3)] [--guest-kernel FILE] [--vcpus N|max] [--mem MiB] [--busybox FILE] [--guest-timeout S] [--allow-tcg]"
            test_result_finish SKIP "$TESTNAME SKIP - usage requested" ;;
        *) test_result_finish FAIL "$TESTNAME FAIL - unknown or incomplete option: $1" ;;
    esac
done
if [ "$#" -gt 0 ]; then
    test_result_finish FAIL "$TESTNAME FAIL - option is missing its value"
fi
case "$ITERATIONS" in
    ''|*[!0-9]*|0|1) test_result_finish FAIL "$TESTNAME FAIL - --iterations must be an integer of at least 2, got '$ITERATIONS'" ;;
esac

VAL="$SCRIPT_DIR/../KVM_QEMU_Guest_Preempt_Model_Validation/run.sh"
[ -f "$VAL" ] || test_result_finish FAIL "$TESTNAME FAIL - missing $VAL"
OUT="$SCRIPT_DIR/results/$TESTNAME"
rm -rf "$OUT"
mkdir -p "$OUT" || test_result_finish FAIL "$TESTNAME FAIL - cannot create $OUT"

log_info "-------------------Starting $TESTNAME Testcase----------------------------"
log_info "Selection: iterations=$ITERATIONS extra='$EXTRA'"
ensure_reasonable_clock || :
wait_for_time_sync || :
TIME_SYNC_WAIT=0
export TIME_SYNC_WAIT
HOST_MARK="$(kernel_log_mark 2>/dev/null || true)"

CHILD=""
READER=""
i=0
on_signal() {
    if [ -n "$CHILD" ]; then
        kill "$CHILD" 2>/dev/null
        kvm_stream_finish "$CHILD" "$READER" "$OUT/iter$i.out"
    fi
    test_result_finish FAIL "$TESTNAME FAIL - interrupted"
}
trap on_signal HUP INT TERM

FIRST_ID=""
passed=0
i=1
while [ "$i" -le "$ITERATIONS" ]; do
    : >"$OUT/iter$i.res"
    # Each launch is saved to iter$i.out and streamed tagged [iter$i].
    # shellcheck disable=SC2086 # EXTRA holds several options.
    kvm_stream_start "iter$i" "$OUT/iter$i.out" sh "$VAL" --outdir "$OUT/iter$i" --res-file "$OUT/iter$i.res" $EXTRA ||
        test_result_finish FAIL "$TESTNAME FAIL - cannot start launch $i"
    CHILD=$KVM_STREAM_PID
    READER=$KVM_STREAM_READER
    kvm_stream_finish "$CHILD" "$READER" "$OUT/iter$i.out"
    CHILD=""
    res="$(cat "$OUT/iter$i.res" 2>/dev/null)"
    id="$(grep -m 1 '^GUEST_IDENTITY ' "$OUT/iter$i.out" 2>/dev/null)"
    log_info "launch $i/$ITERATIONS: result='$res' ${id:-no GUEST_IDENTITY line}"
    case "$res" in
        *" PASS") ;;
        *" SKIP")
            if [ "$i" -eq 1 ]; then
                test_result_finish SKIP "$TESTNAME SKIP - the guest cannot launch here: $(grep -m 1 '^\[SKIP\]' "$OUT/iter$i.out" | sed 's/^\[SKIP\] [0-9-]* [0-9:]* - //')"
            fi
            test_result_record FAIL "launch $i/$ITERATIONS skipped after $((i - 1)) passing launch(es): $(grep -m 1 '^\[SKIP\]' "$OUT/iter$i.out")"
            break ;;
        *)
            test_result_record FAIL "launch $i/$ITERATIONS failed or published no result (result='$res'); its output is above tagged [iter$i]"
            break ;;
    esac
    if [ -z "$id" ]; then
        test_result_record FAIL "launch $i/$ITERATIONS passed but printed no GUEST_IDENTITY line"
        break
    fi
    if [ -z "$FIRST_ID" ]; then
        FIRST_ID="$id"
    elif [ "$id" != "$FIRST_ID" ]; then
        test_result_record FAIL "launch $i/$ITERATIONS reports '$id', launch 1 reported '$FIRST_ID'"
        break
    fi
    passed=$((passed + 1))
    i=$((i + 1))
done

if [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    if grep -q '\[SKIP\].* rt: ' "$OUT/iter1.out" 2>/dev/null; then
        log_info "the guest kernel is not a real-time build, each launch recorded the RT identity case as SKIP: $(grep -m 1 '\[SKIP\].* rt: ' "$OUT/iter1.out" | sed 's/^\[SKIP\] [0-9-]* [0-9:]* - //')"
    fi
    test_result_record PASS "$passed of $ITERATIONS launches passed with the same guest build: ${FIRST_ID#GUEST_IDENTITY }"
fi
if [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt 0 ]; then
    kvm_host_log_since "$HOST_MARK" "$OUT/host-dmesg.log" host-dmesg
fi
test_result_finish
