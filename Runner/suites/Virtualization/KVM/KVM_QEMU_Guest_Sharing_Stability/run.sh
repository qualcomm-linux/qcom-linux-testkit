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

TESTNAME="KVM_QEMU_Guest_Sharing_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

ITERATIONS=3
TRANSPORTS="9p network"
GUEST_TIMEOUT=120
TAP_IF=tap0
EXTRA=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations) ITERATIONS="${2:-}"; shift 2 || break ;;
        --transports) TRANSPORTS="${2:-}"; shift 2 || break ;;
        --guest-timeout) GUEST_TIMEOUT="${2:-}"; shift 2 || break ;;
        --tap-if) TAP_IF="${2:-}"; EXTRA="$EXTRA --tap-if ${2:-}"; shift 2 || break ;;
        --kernel|--busybox|--mem|--payload-kb|--host-ip|--guest-ip) EXTRA="$EXTRA $1 ${2:-}"; shift 2 || break ;;
        --allow-tcg) EXTRA="$EXTRA --allow-tcg"; shift ;;
        -h|--help)
            echo "Usage: $0 [--iterations N] [--transports LIST] [--guest-timeout S] [--kernel F] [--busybox F] [--mem MiB] [--payload-kb N] [--tap-if IF] [--host-ip A] [--guest-ip A] [--allow-tcg]"
            test_result_finish SKIP "$TESTNAME SKIP - usage requested" ;;
        *) test_result_finish FAIL "$TESTNAME FAIL - unknown or incomplete option: $1" ;;
    esac
done
if [ "$#" -gt 0 ]; then
    test_result_finish FAIL "$TESTNAME FAIL - option is missing its value"
fi
case "$ITERATIONS$GUEST_TIMEOUT" in
    ''|*[!0-9]*) test_result_finish FAIL "$TESTNAME FAIL - --iterations and --guest-timeout must be positive integers" ;;
esac
if [ "$ITERATIONS" -lt 1 ]; then
    test_result_finish FAIL "$TESTNAME FAIL - --iterations must be at least 1"
fi

VAL="$SCRIPT_DIR/../KVM_QEMU_Guest_Sharing_Network_Validation/run.sh"
if [ ! -f "$VAL" ]; then
    test_result_finish FAIL "$TESTNAME FAIL - missing $VAL"
fi
OUT="$SCRIPT_DIR/results/$TESTNAME"
mkdir -p "$OUT" || test_result_finish FAIL "$TESTNAME FAIL - cannot create results directory"

count_qemu() {
    cq_n=0
    for cq_c in /proc/[0-9]*/comm; do
        case "$(cat "$cq_c" 2>/dev/null)" in
            qemu-system*) cq_n=$((cq_n + 1)) ;;
        esac
    done
    echo "$cq_n"
}
count_dirs() {
    cd_n=0
    for cd_d in "$OUT"/iter*/kvm-guest-share.*; do
        [ -d "$cd_d" ] && cd_n=$((cd_n + 1))
    done
    echo "$cd_n"
}

TAP_BEFORE=0
if [ -d "/sys/class/net/$TAP_IF" ]; then
    TAP_BEFORE=1
fi
Q0="$(count_qemu)"
F0="$(count_dirs)"
M0="$(meminfo_kb MemAvailable)"
HOST_MARK="$(kernel_log_mark 2>/dev/null || true)"
log_info "Selection: iterations=$ITERATIONS transports='$TRANSPORTS' timeout=${GUEST_TIMEOUT}s extra='$EXTRA'"
# Seed the wall clock and wait for time synchronization once here; the nested
# validation runs do not wait again. Durations stay monotonic.
ensure_reasonable_clock || :
wait_for_time_sync || :
TIME_SYNC_WAIT=0
export TIME_SYNC_WAIT
log_info "baseline: qemu_procs=$Q0 workdirs=$F0 MemAvailable_kB=$M0 tap_present=$TAP_BEFORE"
CHILD=""
READER=""
on_signal() {
    if [ -n "$CHILD" ]; then
        kill "$CHILD" 2>/dev/null
        kvm_stream_finish "$CHILD" "$READER" "$OUT/iter$i.out"
    fi
    test_result_finish FAIL "$TESTNAME FAIL - interrupted"
}
trap on_signal HUP INT TERM

i=1
passed=0
skipped=0
base_skips=""
while [ "$i" -le "$ITERATIONS" ]; do
    : >"$OUT/iter$i.res"
    # The iteration's output is saved to iter$i.out and streamed tagged [iter$i].
    # shellcheck disable=SC2086
    kvm_stream_start "iter$i" "$OUT/iter$i.out" sh "$VAL" --transports "$TRANSPORTS" --guest-timeout "$GUEST_TIMEOUT" --outdir "$OUT/iter$i" --res-file "$OUT/iter$i.res" $EXTRA ||
        test_result_finish FAIL "$TESTNAME FAIL - cannot start iteration $i"
    CHILD=$KVM_STREAM_PID
    READER=$KVM_STREAM_READER
    kvm_stream_finish "$CHILD" "$READER" "$OUT/iter$i.out"
    CHILD=""
    res="$(cat "$OUT/iter$i.res" 2>/dev/null)"
    log_info "iteration $i/$ITERATIONS: result='$res' qemu_procs=$(count_qemu) workdirs=$(count_dirs) MemAvailable_kB=$(meminfo_kb MemAvailable)"
    iskips="$(grep -c '^\[SKIP\]' "$OUT/iter$i.out" 2>/dev/null)"
    iskips="${iskips:-0}"
    if [ -z "$base_skips" ]; then
        base_skips="$iskips"
    fi
    case "$res" in
        *" PASS"*)
            passed=$((passed + 1))
            if [ "$iskips" -gt "$base_skips" ]; then
                test_result_record FAIL "iteration $i/$ITERATIONS skipped $iskips transport(s), iteration 1 skipped $base_skips"
                break
            fi ;;
        *" SKIP"*)
            skipped=$((skipped + 1))
            if [ "$passed" -gt 0 ]; then
                test_result_record FAIL "iteration $i/$ITERATIONS skipped after $passed passing iteration(s): $(grep '^\[SKIP\]' "$OUT/iter$i.out" | head -n 1)"
                break
            fi ;;
        *)
            test_result_record FAIL "iteration $i/$ITERATIONS failed or published no result (result='$res'), first: $(grep -m 1 '^\[FAIL\]' "$OUT/iter$i.out" 2>/dev/null | cut -c1-200)"
            break ;;
    esac
    i=$((i + 1))
done

if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    if [ "$passed" -eq 0 ]; then
        test_result_finish SKIP "$TESTNAME SKIP - every iteration skipped: $(grep '^\[SKIP\]' "$OUT/iter1.out" | head -n 1)"
    fi
    test_result_record PASS "$passed/$ITERATIONS iterations passed ($skipped skipped)"
fi

Q1="$(count_qemu)"
F1="$(count_dirs)"
log_info "final: qemu_procs=$Q1 (was $Q0) workdirs=$F1 (was $F0) MemAvailable_kB=$(meminfo_kb MemAvailable) (was $M0, informational)"
if [ "$Q1" -gt "$Q0" ]; then
    test_result_record FAIL "leaked QEMU processes: $Q1 now, $Q0 before"
fi
if [ "$F1" -gt "$F0" ]; then
    test_result_record FAIL "leftover guest work directories $OUT/iter*/kvm-guest-share.*: $F1 now, $F0 before"
fi
if [ "$TAP_BEFORE" -eq 0 ] && [ -d "/sys/class/net/$TAP_IF" ]; then
    test_result_record FAIL "host interface $TAP_IF left behind after the iterations"
fi
if [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt 0 ]; then
    kvm_host_log_since "$HOST_MARK" "$OUT/host-dmesg.log" host-dmesg
fi
test_result_finish
