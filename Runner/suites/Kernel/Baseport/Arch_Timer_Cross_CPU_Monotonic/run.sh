#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Arch_Timer_Cross_CPU_Monotonic: the architected counter must read as one
# clock on every CPU. Pinned processes on each CPU pair hand clock readings
# back and forth; a reading taken after seeing the other CPU's reading must
# never be smaller.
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

TESTNAME="Arch_Timer_Cross_CPU_Monotonic"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ROUNDS=20000
TIMEOUT=600
SEL_CPUS=""

usage() {
    cat <<EOF2
Usage: $0 [--cpus LIST] [--rounds N] [--timeout S]

  --cpus LIST   Online CPUs to pair, Linux CPU list (default: every online CPU)
  --rounds N    Hand-offs per CPU pair and clock, 100 to 1000000 (default $ROUNDS)
  --timeout S   Bound for all pairs, 30 to 86400 s (default $TIMEOUT)

Every pair of the selected CPUs is tested with CLOCK_MONOTONIC_RAW and
CLOCK_MONOTONIC, both read from the arch counter through the vDSO.
EOF2
}

# parse_args <args...>: read the options. Returns 1 on bad input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --cpus|--rounds|--timeout)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --cpus) SEL_CPUS="$2" ;;
                    --rounds) ROUNDS="$2" ;;
                    *) TIMEOUT="$2" ;;
                esac
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
    is_decimal_in_range "$ROUNDS" 100 1000000 && is_decimal_in_range "$TIMEOUT" 30 86400
}

# cleanup: stop a client still running when the suite is interrupted.
cleanup() {
    bounded_timeout_cancel >/dev/null 2>&1 || true
    return 0
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $* (--rounds 100..1000000, --timeout 30..86400)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"

case "$(uname -m 2>/dev/null)" in
    aarch64|arm64|armv8*|arm*) : ;;
    *) test_result_finish SKIP "not an ARM target ($(uname -m)); architected timer absent" ;;
esac
cur_cs="$(read_first_line /sys/devices/system/clocksource/clocksource0/current_clocksource)"
[ "$cur_cs" = arch_sys_counter ] ||
    test_result_finish FAIL "current clocksource is '${cur_cs:-unreadable}', not arch_sys_counter, so the clocks do not read the arch counter"
command -v python3 >/dev/null 2>&1 ||
    test_result_finish SKIP "python3 is not available; the pinned ping-pong needs two processes sharing memory with nanosecond clock reads (image: python3)"

ONLINE="$(read_first_line /sys/devices/system/cpu/online)"
kernel_cpu_list_valid "$ONLINE" ||
    test_result_finish FAIL "/sys/devices/system/cpu/online is unreadable or malformed ('$ONLINE')"
if [ -n "$SEL_CPUS" ]; then
    kernel_cpu_list_valid "$SEL_CPUS" || test_result_finish FAIL "--cpus '$SEL_CPUS' is not a Linux CPU list"
    if missing="$(cpu_list_missing "$SEL_CPUS" "$ONLINE")"; then :; else
        test_result_finish FAIL "--cpus selects offline CPUs: $(printf '%s' "$missing" | tr '\n' ' ')(online: $ONLINE)"
    fi
    CPUS="$(expand_cpu_list "$SEL_CPUS" | tr '\n' ',' | sed 's/,$//')"
else
    CPUS="$(expand_cpu_list "$ONLINE" | tr '\n' ',' | sed 's/,$//')"
fi
ncpu=$(printf '%s\n' "$CPUS" | tr ',' '\n' | grep -c .)
[ "$ncpu" -ge 2 ] || test_result_finish SKIP "only $ncpu CPU selected ($CPUS); a cross-CPU check needs two"
pairs=$((ncpu * (ncpu - 1) / 2))
log_info "Selection: cpus=$CPUS pairs=$pairs rounds=$ROUNDS per pair and clock, timeout=${TIMEOUT}s, kernel=$(uname -r)"
for c in $(printf '%s\n' "$CPUS" | tr ',' ' '); do
    log_info "cpu$c tick device: $(timer_list_tick_device "$c" 2>/dev/null || printf 'unavailable')"
done

XOUT="$OUT_DIR/cross_cpu.txt"
run_with_bounded_timeout $((TIMEOUT + 30)) python3 "$TOOLS/arch_timer_client.py" cross-cpu \
    --cpus "$CPUS" --rounds "$ROUNDS" --timeout "$TIMEOUT" >"$XOUT" 2>"$OUT_DIR/cross_cpu.err"
xrc=$?
log_file_with_label XCPU "$XOUT"
log_file_tail_with_label XCPU-ERR "$OUT_DIR/cross_cpu.err" 5
xerr="$(read_last_line "$OUT_DIR/cross_cpu.err")"
[ "$xrc" -ne 124 ] || test_result_record FAIL "the ping-pong client did not finish within $((TIMEOUT + 30))s"

done_ok=0
bad=0
while IFS= read -r line; do
    case "$line" in XCPU\ *) ;; *) continue ;; esac
    a="$(system_resource_field "$line" a)"
    b="$(system_resource_field "$line" b)"
    clk="$(system_resource_field "$line" clock)"
    st="$(system_resource_field "$line" status)"
    back="$(system_resource_field "$line" backward)"
    if [ "${back:-0}" != 0 ]; then
        bad=$((bad + 1))
        test_result_record FAIL "CPU$a/CPU$b $clk: $back of $(system_resource_field "$line" rounds) hand-offs read an earlier time on the receiving CPU, worst $(system_resource_field "$line" worst_ns) ns (per-CPU counter offset or unstable counter)"
    elif [ "$st" != ok ]; then
        bad=$((bad + 1))
        test_result_record FAIL "CPU$a/CPU$b $clk: ping-pong did not complete ($st after $(system_resource_field "$line" rounds) rounds)"
    else
        done_ok=$((done_ok + 1))
    fi
done <"$XOUT"

# The client's summary bounds the offset between two CPUs that this method
# could still miss (the smallest forward hand-off delay each way).
summary="$(grep '^XCPU-SUMMARY ' "$XOUT" | head -n 1)"
kpi=""
[ -z "$summary" ] || kpi="min_handoff_ns=$(system_resource_field "$summary" min_handoff_ns) max_undetectable_offset_ns=$(system_resource_field "$summary" max_undetectable_offset_ns) worst_pair=$(system_resource_field "$summary" worst_pair)"
[ -z "$kpi" ] || log_info "KPI $kpi"

want=$((pairs * 2))
if [ "$bad" -eq 0 ] && [ "$done_ok" -eq "$want" ]; then
    test_result_record PASS "CLOCK_MONOTONIC_RAW and CLOCK_MONOTONIC never went backwards across $pairs CPU pairs x $ROUNDS hand-offs each way ($kpi)"
elif [ "$bad" -eq 0 ]; then
    test_result_record FAIL "only $done_ok of $want pair and clock runs completed within ${TIMEOUT}s (client rc=$xrc${xerr:+: $xerr}); lower --rounds or raise --timeout"
fi
test_result_finish
