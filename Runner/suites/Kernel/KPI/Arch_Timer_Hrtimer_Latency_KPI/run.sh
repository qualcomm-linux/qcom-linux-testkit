#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Arch_Timer_Hrtimer_Latency_KPI: wakeup latency of high resolution timers,
# which fire through each CPU's arch_sys_timer clockevent, measured per CPU
# for absolute clock_nanosleep() and for a periodic timerfd.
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

TESTNAME="Arch_Timer_Hrtimer_Latency_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
SEL_CPUS=""
INTERVAL_US=1000
LOOPS=2000
PRIORITY=80
MAX_P99_US=2000
MAX_US=20000
TOOL_REQ=auto

usage() {
    cat <<EOF2
Usage: $0 [--cpus LIST] [--interval-us N] [--loops N] [--priority N]
          [--max-p99-us N] [--max-us N] [--tool auto|python|cyclictest]

  --cpus LIST      Online CPUs to measure, Linux CPU list (default: all online)
  --interval-us N  Timer period, 100 to 100000 us (default $INTERVAL_US)
  --loops N        Wakeups per CPU and mode, 100 to 100000 (default $LOOPS)
  --priority N     SCHED_FIFO priority of the measuring thread, 0 for
                   SCHED_OTHER, 0 to 99 (default $PRIORITY)
  --max-p99-us N   Fail a CPU whose 99th percentile latency is above N us
                   (default $MAX_P99_US)
  --max-us N       Fail a CPU whose worst latency is above N us (default $MAX_US)
  --tool T         nanosleep measurement: cyclictest when installed (auto),
                   or always the bundled python client (python), or require
                   cyclictest (cyclictest). timerfd always uses the client.

A wakeup before the timer expiry is always a FAIL.
EOF2
}

# parse_args <args...>: read the options. Returns 1 on bad input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --cpus|--interval-us|--loops|--priority|--max-p99-us|--max-us|--tool)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --cpus) SEL_CPUS="$2" ;;
                    --interval-us) INTERVAL_US="$2" ;;
                    --loops) LOOPS="$2" ;;
                    --priority) PRIORITY="$2" ;;
                    --max-p99-us) MAX_P99_US="$2" ;;
                    --max-us) MAX_US="$2" ;;
                    *) TOOL_REQ="$2" ;;
                esac
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
    is_decimal_in_range "$INTERVAL_US" 100 100000 || return 1
    is_decimal_in_range "$LOOPS" 100 100000 || return 1
    [ "$PRIORITY" = 0 ] || is_decimal_in_range "$PRIORITY" 1 99 || return 1
    is_decimal_in_range "$MAX_P99_US" 1 10000000 || return 1
    is_decimal_in_range "$MAX_US" 1 10000000 || return 1
    case "$TOOL_REQ" in auto|python|cyclictest) ;; *) return 1 ;; esac
}

# cleanup: stop a measurement still running when the suite is interrupted.
cleanup() {
    bounded_timeout_cancel >/dev/null 2>&1 || true
    return 0
}

# judge <mode> <tool> <summary-line>: record the verdict of one CPU and mode.
judge() {
    j_cpu="$(system_resource_field "$3" cpu)"
    j_p99="$(system_resource_field "$3" p99_us)"
    j_max="$(system_resource_field "$3" max_us)"
    # Missed periods are reported only: the late wakeup that caused them is
    # already in the latency, which the limits below judge.
    j_missed="$(system_resource_field "$3" missed)"
    [ -z "$j_missed" ] || j_missed=", $j_missed missed periods"
    log_info "KPI mode=$1 tool=$2 $3"
    if [ "$(system_resource_field "$3" early)" != 0 ]; then
        test_result_record FAIL "cpu$j_cpu $1: $(system_resource_field "$3" early) wakeups came before the timer expiry (min $(system_resource_field "$3" min_us) us) via $2"
    elif [ "$(system_resource_field "$3" p99_over)" = 1 ]; then
        test_result_record FAIL "cpu$j_cpu $1: more than 1% of wakeups overflowed the ${j_p99} us histogram, so the 99th percentile is at least ${j_p99} us (max ${j_max} us, $2)"
    elif awk -v p="$j_p99" -v m="$MAX_P99_US" 'BEGIN { exit !(p > m) }'; then
        test_result_record FAIL "cpu$j_cpu $1: 99th percentile wakeup latency ${j_p99} us above --max-p99-us $MAX_P99_US (p50 $(system_resource_field "$3" p50_us), max ${j_max} us, $2)"
    elif awk -v p="$j_max" -v m="$MAX_US" 'BEGIN { exit !(p > m) }'; then
        test_result_record FAIL "cpu$j_cpu $1: worst wakeup latency ${j_max} us above --max-us $MAX_US (p99 ${j_p99} us, $2)"
    else
        test_result_record PASS "cpu$j_cpu $1: p50 $(system_resource_field "$3" p50_us) us, p99 ${j_p99} us, max ${j_max} us over $(system_resource_field "$3" samples) wakeups${j_missed} ($2)"
    fi
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $*, see --help for the ranges"
fi

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"

case "$(uname -m 2>/dev/null)" in
    aarch64|arm64|armv8*|arm*) : ;;
    *) test_result_finish SKIP "not an ARM target ($(uname -m)); architected timer absent" ;;
esac
ONLINE="$(read_first_line /sys/devices/system/cpu/online)"
kernel_cpu_list_valid "$ONLINE" ||
    test_result_finish FAIL "/sys/devices/system/cpu/online is unreadable or malformed ('$ONLINE')"
if [ -n "$SEL_CPUS" ]; then
    kernel_cpu_list_valid "$SEL_CPUS" || test_result_finish FAIL "--cpus '$SEL_CPUS' is not a Linux CPU list"
    if missing="$(cpu_list_missing "$SEL_CPUS" "$ONLINE")"; then :; else
        test_result_finish FAIL "--cpus selects offline CPUs: $(printf '%s' "$missing" | tr '\n' ' ')(online: $ONLINE)"
    fi
    CPUS="$(expand_cpu_list "$SEL_CPUS" | tr '\n' ' ')"
else
    CPUS="$(expand_cpu_list "$ONLINE" | tr '\n' ' ')"
fi

# The hrtimers of a CPU fire through its tick device, which must be the
# arch timer for this to measure it, running in high resolution mode:
# hrtimer_switch_to_hres() sets the event handler to hrtimer_interrupt.
# In low resolution mode (tick_handle_periodic, tick_nohz_*handler) the
# timers expire from the tick, and the latency is the tick period.
ev_bad=""
hres_bad=""
for c in $CPUS; do
    dev="$(read_first_line "/sys/devices/system/clockevents/clockevent$c/current_device")"
    tick="$(timer_list_tick_device "$c" 2>/dev/null || true)"
    log_info "cpu$c clockevent=${dev:-<none>} tick: ${tick:-/proc/timer_list unreadable or without this CPU}"
    [ "$dev" = arch_sys_timer ] || ev_bad="$ev_bad cpu$c=${dev:-<none>}"
    handler="$(system_resource_field "$tick" event_handler)"
    [ "$handler" = hrtimer_interrupt ] || hres_bad="$hres_bad cpu$c=${handler:-unknown}"
done
[ -z "$ev_bad" ] ||
    test_result_finish FAIL "selected CPUs whose clockevent is not arch_sys_timer:$ev_bad"
[ -z "$hres_bad" ] ||
    test_result_finish FAIL "selected CPUs whose tick device event_handler is not hrtimer_interrupt in /proc/timer_list (low resolution mode, or the root-only file is unreadable):$hres_bad; check CONFIG_HIGH_RES_TIMERS and the highres= boot parameter"
hres="$(read_first_line /sys/devices/system/clocksource/clocksource0/current_clocksource)"
log_info "Selection: cpus=$CPUS interval=${INTERVAL_US}us loops=$LOOPS priority=$PRIORITY max_p99=${MAX_P99_US}us max=${MAX_US}us tool=$TOOL_REQ clocksource=$hres cpuidle=$(read_first_line /sys/devices/system/cpu/cpuidle/current_driver || printf none) kernel=$(uname -r)"

HAVE_PY=0
command -v python3 >/dev/null 2>&1 && HAVE_PY=1
NS_TOOL=python
if [ "$TOOL_REQ" != python ] && command -v cyclictest >/dev/null 2>&1; then
    NS_TOOL=cyclictest
elif [ "$TOOL_REQ" = cyclictest ]; then
    test_result_finish SKIP "--tool cyclictest requested but cyclictest is not installed (rt-tests)"
fi
if [ "$HAVE_PY" -eq 0 ] && [ "$NS_TOOL" = python ]; then
    test_result_finish SKIP "neither python3 (bundled timer client) nor cyclictest (rt-tests) is available to time wakeups"
fi
log_info "nanosleep measured with $NS_TOOL, timerfd with the python client"

ncpu=$(printf '%s\n' "$CPUS" | wc -w | tr -d ' ')
per_cpu_s=$((LOOPS * INTERVAL_US / 1000000 + 3))
bound=$((ncpu * per_cpu_s * 2 + 30))

# nanosleep: absolute clock_nanosleep() on CLOCK_MONOTONIC, as cyclictest.
NS_OUT="$OUT_DIR/nanosleep.txt"
: >"$NS_OUT"
if [ "$NS_TOOL" = cyclictest ]; then
    hist=$((MAX_P99_US * 2))
    [ "$hist" -le 10000 ] || hist=10000
    for c in $CPUS; do
        run_with_bounded_timeout $((per_cpu_s * 2 + 30)) cyclictest -q -m --laptop -a "$c" -t 1 \
            -p "$PRIORITY" -i "$INTERVAL_US" -l "$LOOPS" -h "$hist" \
            >"$OUT_DIR/cyclictest-cpu$c.txt" 2>"$OUT_DIR/cyclictest-cpu$c.err"
        crc=$?
        if sum="$(cyclictest_histogram_summary "$OUT_DIR/cyclictest-cpu$c.txt")"; then
            printf 'LAT cpu=%s mode=nanosleep status=ok %s\n' "$c" "$sum" >>"$NS_OUT"
        else
            printf 'LAT cpu=%s mode=nanosleep status=cyclictest-rc%s\n' "$c" "$crc" >>"$NS_OUT"
            log_file_tail_with_label CYCLICTEST-ERR "$OUT_DIR/cyclictest-cpu$c.err" 5
        fi
    done
else
    run_with_bounded_timeout "$bound" python3 "$TOOLS/arch_timer_client.py" latency --mode nanosleep \
        --cpus "$(printf '%s' "$CPUS" | tr ' ' ',' | sed 's/,$//')" --interval-us "$INTERVAL_US" \
        --loops "$LOOPS" --priority "$PRIORITY" >"$NS_OUT" 2>"$OUT_DIR/nanosleep.err"
    log_file_tail_with_label NANOSLEEP-ERR "$OUT_DIR/nanosleep.err" 5
fi

# timerfd: periodic absolute timerfd on CLOCK_MONOTONIC, read per period.
TF_OUT="$OUT_DIR/timerfd.txt"
: >"$TF_OUT"
if [ "$HAVE_PY" -eq 1 ]; then
    run_with_bounded_timeout "$bound" python3 "$TOOLS/arch_timer_client.py" latency --mode timerfd \
        --cpus "$(printf '%s' "$CPUS" | tr ' ' ',' | sed 's/,$//')" --interval-us "$INTERVAL_US" \
        --loops "$LOOPS" --priority "$PRIORITY" >"$TF_OUT" 2>"$OUT_DIR/timerfd.err"
    log_file_tail_with_label TIMERFD-ERR "$OUT_DIR/timerfd.err" 5
else
    log_warn "python3 is not available, the periodic timerfd latency is not measured (cyclictest has no timerfd mode)"
fi

for mode in nanosleep timerfd; do
    f="$OUT_DIR/$mode.txt"
    [ "$mode" = timerfd ] && [ "$HAVE_PY" -eq 0 ] && continue
    tool=python
    [ "$mode" = nanosleep ] && tool="$NS_TOOL"
    worst=""
    worst_cpu=""
    for c in $CPUS; do
        line="$(grep "^LAT cpu=$c mode=$mode " "$f" | head -n 1)"
        err="$OUT_DIR/$mode.err"
        [ "$tool" = cyclictest ] && err="$OUT_DIR/cyclictest-cpu$c.err"
        if [ -z "$line" ]; then
            test_result_record FAIL "cpu$c $mode: no latency result from $tool (see $f): $(read_last_line "$err")"
        elif [ "$(system_resource_field "$line" status)" != ok ]; then
            test_result_record FAIL "cpu$c $mode: $tool could not measure: $(system_resource_field "$line" status) $(read_last_line "$err")"
        else
            judge "$mode" "$tool" "$line"
            if [ -z "$worst" ] || awk -v p="$j_p99" -v w="$worst" 'BEGIN { exit !(p > w) }'; then
                worst="$j_p99"
                worst_cpu="$c"
            fi
            [ "$tool" = cyclictest ] || [ "$(system_resource_field "$line" ran_on)" = "$c" ] ||
                test_result_record FAIL "cpu$c $mode: the measuring thread ended on cpu$(system_resource_field "$line" ran_on), not on the CPU it was pinned to"
        fi
    done
    [ -z "$worst" ] || log_info "KPI mode=$mode worst_p99_us=$worst cpu=$worst_cpu"
done
# Without python3 only the nanosleep half ran: coverage is partial, so the
# suite does not PASS on it.
if [ "$HAVE_PY" -eq 0 ]; then
    test_result_finish_skip_unless_failed "partial coverage: nanosleep latency measured with cyclictest, but the periodic timerfd latency needs python3 (bundled timer client), which is not available"
fi
test_result_finish
