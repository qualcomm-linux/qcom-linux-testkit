#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Guest boot time KPI: boot the KVM_QEMU_Guest_Boot_Validation guest
# --samples times (after --warmup unmeasured boots) and report the median,
# min and max time from the QEMU start to the ready line on the virtio
# console, and the guest's own uptime at that line. Every sample must pass
# the functional checks (vCPUs, console command, power off with exit 0), or
# its time is not a valid measurement.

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

TESTNAME="KVM_QEMU_Guest_Boot_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

SAMPLES=5
WARMUP=1
VCPUS=2
MAX_READY_MS=0
GUEST_TIMEOUT=120
KERNEL_OPT=""
BUSYBOX_OPT=""
MEM_OPT=""
ALLOW_TCG_OPT=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples) SAMPLES="${2:-}"; shift 2 || break ;;
        --warmup) WARMUP="${2:-}"; shift 2 || break ;;
        --vcpus) VCPUS="${2:-}"; shift 2 || break ;;
        --max-ready-ms) MAX_READY_MS="${2:-}"; shift 2 || break ;;
        --guest-timeout) GUEST_TIMEOUT="${2:-}"; shift 2 || break ;;
        --kernel) KERNEL_OPT="${2:-}"; shift 2 || break ;;
        --busybox) BUSYBOX_OPT="${2:-}"; shift 2 || break ;;
        --mem) MEM_OPT="${2:-}"; shift 2 || break ;;
        --allow-tcg) ALLOW_TCG_OPT=1; shift ;;
        -h|--help)
            echo "Usage: $0 [--samples N (>=3, default 5)] [--warmup N (default 1)] [--vcpus N|max (default 2)] [--max-ready-ms MS (median goal, 0 = none)] [--guest-timeout S] [--kernel F] [--busybox F] [--mem MiB] [--allow-tcg]"
            test_result_finish SKIP "$TESTNAME SKIP - usage requested" ;;
        *) test_result_finish FAIL "$TESTNAME FAIL - unknown or incomplete option: $1" ;;
    esac
done
if [ "$#" -gt 0 ]; then
    test_result_finish FAIL "$TESTNAME FAIL - option is missing its value"
fi
for v in SAMPLES WARMUP MAX_READY_MS; do
    val=""
    eval "val=\${$v}"
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "$TESTNAME FAIL - $v must be a non-negative integer, got '$val'" ;;
    esac
done
case "$GUEST_TIMEOUT" in
    ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME FAIL - GUEST_TIMEOUT must be a positive integer, got '$GUEST_TIMEOUT'" ;;
esac
if [ -n "$MEM_OPT" ]; then
    case "$MEM_OPT" in
        *[!0-9]*|0) test_result_finish FAIL "$TESTNAME FAIL - --mem must be a positive integer, got '$MEM_OPT'" ;;
    esac
fi
if [ "$SAMPLES" -lt 3 ]; then
    test_result_finish FAIL "$TESTNAME FAIL - --samples must be at least 3 for a median, got $SAMPLES"
fi
case "$VCPUS" in
    max) ;;
    ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME FAIL - --vcpus must be one positive integer or 'max', got '$VCPUS'" ;;
esac

VAL="$SCRIPT_DIR/../KVM_QEMU_Guest_Boot_Validation/run.sh"
[ -f "$VAL" ] || test_result_finish FAIL "$TESTNAME FAIL - missing $VAL"
OUT="$SCRIPT_DIR/results/$TESTNAME"
rm -rf "$OUT"
mkdir -p "$OUT" || test_result_finish FAIL "$TESTNAME FAIL - cannot create $OUT"

log_info "-------------------Starting $TESTNAME Testcase----------------------------"
log_info "Selection: samples=$SAMPLES warmup=$WARMUP vcpus=$VCPUS max_ready_ms=$MAX_READY_MS (0 = none, a measurement only) timeout=${GUEST_TIMEOUT}s kernel='${KERNEL_OPT:-default}' busybox='${BUSYBOX_OPT:-PATH}' mem='${MEM_OPT:-default}' allow_tcg=${ALLOW_TCG_OPT:-0}"
# Seed the wall clock and wait for time synchronization once here; the nested
# boots do not wait again. Every duration is monotonic.
ensure_reasonable_clock || :
wait_for_time_sync || :
TIME_SYNC_WAIT=0
export TIME_SYNC_WAIT
HOST_MARK="$(kernel_log_mark 2>/dev/null || true)"

CHILD=""
READER=""
on_signal() {
    if [ -n "$CHILD" ]; then
        kill "$CHILD" 2>/dev/null
        kvm_stream_finish "$CHILD" "$READER" "$OUT/boot$i.out"
    fi
    test_result_finish FAIL "$TESTNAME FAIL - interrupted"
}
trap on_signal HUP INT TERM

READY="$OUT/ready_ms.txt"
UPTIME="$OUT/guest_uptime_s.txt"
: >"$READY"
: >"$UPTIME"
TOTAL=$((WARMUP + SAMPLES))
i=1
measured=0
while [ "$i" -le "$TOTAL" ]; do
    kind=sample
    [ "$i" -le "$WARMUP" ] && kind=warmup
    : >"$OUT/boot$i.res"
    # Each boot is saved to boot$i.out and streamed tagged [boot$i].
    kvm_stream_start "boot$i" "$OUT/boot$i.out" sh "$VAL" --vcpus "$VCPUS" --guest-timeout "$GUEST_TIMEOUT" --outdir "$OUT/boot$i" --res-file "$OUT/boot$i.res" \
        ${KERNEL_OPT:+--kernel "$KERNEL_OPT"} ${BUSYBOX_OPT:+--busybox "$BUSYBOX_OPT"} ${MEM_OPT:+--mem "$MEM_OPT"} ${ALLOW_TCG_OPT:+--allow-tcg} ||
        test_result_finish FAIL "$TESTNAME FAIL - cannot start boot $i"
    CHILD=$KVM_STREAM_PID
    READER=$KVM_STREAM_READER
    kvm_stream_finish "$CHILD" "$READER" "$OUT/boot$i.out"
    CHILD=""
    res="$(cat "$OUT/boot$i.res" 2>/dev/null)"
    # kv_lines_tsv prints "-" for a key the KPI line lacks.
    kpi_row="$(kv_lines_tsv "$OUT/boot$i.out" '[KPI]' ready_ms guest_uptime_s 2>/dev/null | head -n 1)"
    ms="$(printf '%s\n' "$kpi_row" | cut -f1)"
    up="$(printf '%s\n' "$kpi_row" | cut -f2)"
    [ "$ms" = - ] && ms=""
    [ "$up" = - ] && up=""
    log_info "boot $i/$TOTAL ($kind): result='$res' ready_ms=${ms:-none} guest_uptime_s=${up:-none}"
    case "$res" in
        *" PASS") ;;
        *" SKIP")
            # The boot's verdict is its last [SKIP] line (test_result_finish,
            # which repeats the deciding reason); helpers log earlier ones.
            boot_skip="$(grep -E '^\[SKIP\]' "$OUT/boot$i.out" 2>/dev/null | tail -n 1 | sed 's/^\[SKIP\] [0-9-]* [0-9:]* - //')"
            if [ "$i" -eq 1 ]; then
                test_result_finish SKIP "$TESTNAME SKIP - the guest cannot boot here: ${boot_skip:-no SKIP line printed, see the output tagged [boot1] above}"
            fi
            test_result_record FAIL "boot $i/$TOTAL skipped after $((i - 1)) passing boot(s): ${boot_skip:-no SKIP line printed}"
            break ;;
        *)
            # The last [FAIL] line is the boot's verdict, with its first reason.
            boot_fail="$(grep -E '^\[(FAIL|ERROR)\]' "$OUT/boot$i.out" 2>/dev/null | tail -n 1 | cut -c1-400)"
            test_result_record FAIL "boot $i/$TOTAL ($kind) failed its functional checks or published no result (result='$res'), so its time is no measurement; boot verdict: ${boot_fail:-none printed, see the output tagged [boot$i] above}"
            break ;;
    esac
    case "$ms" in
        ''|*[!0-9]*)
            test_result_record FAIL "boot $i/$TOTAL passed but printed no ready_ms KPI line"
            break ;;
    esac
    if [ "$kind" = sample ]; then
        echo "$ms" >>"$READY"
        case "$up" in
            *[0-9]*) echo "$up" >>"$UPTIME" ;;
        esac
        measured=$((measured + 1))
    fi
    i=$((i + 1))
done

if [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    stats="$(numeric_min_median_max "$READY")"
    ustats="$(numeric_min_median_max "$UPTIME" 2>/dev/null || true)"
    # numeric_min_median_max prints "<count> <min> <median> <max>".
    cnt="$(printf '%s\n' "$stats" | awk '{ print $1 + 0 }')"
    mn="$(printf '%s\n' "$stats" | awk '{ print $2 }')"
    md="$(printf '%s\n' "$stats" | awk '{ print $3 }')"
    mx="$(printf '%s\n' "$stats" | awk '{ print $4 }')"
    med="${md%.*}"
    log_info "KPI kvm_guest_ready_ms: samples=$cnt min=${mn:-?} median=${md:-?} max=${mx:-?} (host monotonic clock from QEMU start to the ready line, poll granularity in the boot logs)"
    [ -n "$ustats" ] && log_info "KPI kvm_guest_uptime_at_ready_s: $(printf '%s\n' "$ustats" | awk '{ printf "samples=%s min=%s median=%s max=%s", $1, $2, $3, $4 }') (guest kernel clock)"
    printf 'metric\tcount\tmin\tmedian\tmax\tgoal\n' >"$OUT/kpi_summary.tsv"
    printf 'ready_ms\t%s\t%s\t%s\t%s\t%s\n' "$cnt" "$mn" "$md" "$mx" "$MAX_READY_MS" >>"$OUT/kpi_summary.tsv"
    if [ "$cnt" -ne "$SAMPLES" ] || [ "$measured" -ne "$SAMPLES" ]; then
        test_result_record FAIL "measured $cnt of $SAMPLES samples"
    elif [ "$MAX_READY_MS" -gt 0 ] && [ "$med" -gt "$MAX_READY_MS" ]; then
        test_result_record FAIL "guest time to ready median $md ms exceeds the goal $MAX_READY_MS ms (min $mn, max $mx, $cnt samples, $VCPUS vCPUs)"
    else
        test_result_record PASS "guest time to ready median $md ms, min $mn, max $mx over $cnt samples ($VCPUS vCPUs, goal $MAX_READY_MS ms, 0 = none)"
    fi
fi
if [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt 0 ]; then
    kvm_host_log_since "$HOST_MARK" "$OUT/host-dmesg.log" host-dmesg
fi
test_result_finish
