#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Check that the Qualcomm bandwidth monitors (qcom-bwmon,
# drivers/soc/qcom/icc-bwmon.c) still sample traffic after system suspend.
# The driver has no PM callbacks of its own: its shared threaded interrupt
# is disabled by the PM core across suspend and enabled again on resume,
# and nothing reprograms the monitor if it lost its configuration in a deep
# suspend. Before the first suspend, a memory bandwidth load sets the
# reference: the interrupts each bwmon line raises in --load-s seconds.
# Then the board suspends to RAM and an RTC alarm wakes it, in each
# mem_sleep variant offered (s2idle, deep), for a number of cycles, and
# after every resume the same load must make every line that fired for the
# reference fire again. Each cycle must count as a suspend success, and the
# kernel log from the suspend to the end of the load window after it, like
# that of the reference window, must hold no fault attributed to
# qcom-bwmon. The board suspends: run it on a dedicated board.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_system.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_suspend.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_interconnect.sh"

TESTNAME="BWMON_Suspend_Resume_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

CYCLES=2
SLEEP_S=10
MODES=auto
RTC=auto
LOAD_S=4
TIME_BUDGET=600
ORIG_MEM_SLEEP=""
BWMON_ERE='qcom[-_]bwmon|bwmon_[a-z_]+|icc_bwmon'

usage() {
    cat <<EOF
Usage: $0 [options]

  --cycles N          Suspend/resume cycles per variant, 1 to 10 (default $CYCLES)
  --sleep S           Time suspended before the RTC alarm, 5 to 120 s (default $SLEEP_S)
  --modes LIST        mem_sleep variants, "s2idle", "deep" or both (default
                      auto: each of them that /sys/power/mem_sleep offers)
  --rtc DEV           RTC whose alarm wakes the board, e.g. /dev/rtc0 (default
                      auto: the hctosys or sole usable RTC, else the first
                      one with a wakealarm)
  --load-s S          Memory bandwidth load window, 2 to 30 s (default $LOAD_S)
  --time-budget S     The cycles must fit in it, 120 to 3600 s (default $TIME_BUDGET)
EOF
}

# parse_args <arguments...>
# Set the options above; a malformed option is a FAIL.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            --cycles|--sleep|--modes|--rtc|--load-s|--time-budget)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL: $1 needs a value, see --help"
                case "$1" in
                    --cycles) CYCLES=$2 ;;
                    --sleep) SLEEP_S=$2 ;;
                    --modes) MODES=$2 ;;
                    --rtc) RTC=$2 ;;
                    --load-s) LOAD_S=$2 ;;
                    *) TIME_BUDGET=$2 ;;
                esac
                shift 2
                ;;
            *)
                test_result_finish FAIL "$TESTNAME FAIL: unknown option $1, see --help"
                ;;
        esac
    done
}

# restore_state
# Stop any bounded suspend command and memory load, and put mem_sleep back.
# Returns 1 when mem_sleep could not be restored.
# shellcheck disable=SC2317
restore_state() {
    rs_rc=0
    bounded_timeout_cancel 2>/dev/null || :
    [ -z "${MEMORY_LOAD_PIDS:-}" ] || memory_load_workers_stop >/dev/null 2>&1 || :
    if [ -n "$ORIG_MEM_SLEEP" ] && [ "$(suspend_selected_mem_sleep 2>/dev/null)" != "$ORIG_MEM_SLEEP" ]; then
        { printf '%s\n' "$ORIG_MEM_SLEEP" >/sys/power/mem_sleep; } 2>/dev/null || rs_rc=1
    fi
    return "$rs_rc"
}

# load_window <label>
# bwmon_load_irq_delta over LOAD_S seconds into $OUT_DIR/<label>. Returns its
# status.
load_window() {
    lw_rc=0
    bwmon_load_irq_delta "$DEVICES" "$LOAD_S" "$LOAD_WORKERS" "$LOAD_MIB" "$OUT_DIR/$1" || lw_rc=$?
    log_file_with_label "BWMON-IRQ-$1" "$OUT_DIR/$1/bwmon-irq-deltas.txt" 10
    return "$lw_rc"
}

parse_args "$@"
is_decimal_in_range "$CYCLES" 1 10 || test_result_finish FAIL "$TESTNAME FAIL: --cycles must be 1 to 10, got '$CYCLES'"
is_decimal_in_range "$SLEEP_S" 5 120 || test_result_finish FAIL "$TESTNAME FAIL: --sleep must be 5 to 120, got '$SLEEP_S'"
is_decimal_in_range "$LOAD_S" 2 30 || test_result_finish FAIL "$TESTNAME FAIL: --load-s must be 2 to 30, got '$LOAD_S'"
is_decimal_in_range "$TIME_BUDGET" 120 3600 || test_result_finish FAIL "$TESTNAME FAIL: --time-budget must be 120 to 3600, got '$TIME_BUDGET'"
if [ "$MODES" != auto ]; then
    for m in $MODES; do
        case "$m" in
            s2idle|deep) ;;
            *) test_result_finish FAIL "$TESTNAME FAIL: --modes takes s2idle and deep, got '$m'" ;;
        esac
    done
fi

# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=restore_state
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted by a signal, restore attempted"' HUP INT TERM
START_S=$(get_monotonic_seconds)

log_info "-------------------- Starting $TESTNAME --------------------"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr cat; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities (awk grep sed sort tr cat) are missing from the image"
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "$TESTNAME SKIP: suspending the board needs root (uid $(id -u))"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $PWD/results"
log_info "Evidence: $OUT_DIR"
# Settle the wall clock once before the first measurement (RTC, then the
# kernel build time, then a running time sync); durations stay on the
# monotonic clock, since the wall clock can still step at NTP sync.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true
log_info "Settings: cycles=$CYCLES sleep=${SLEEP_S}s modes=$MODES rtc=$RTC load_s=$LOAD_S time_budget=${TIME_BUDGET}s"
log_info "kernel=$(uname -r) model=$(tr -d '\000' 2>/dev/null </proc/device-tree/model) state=[$(cat /sys/power/state 2>/dev/null)] mem_sleep=[$(cat /sys/power/mem_sleep 2>/dev/null)]"

# Bandwidth monitors bound to qcom-bwmon. A node that did not bind is
# QCOM_BWMON_Validation's verdict; this suite checks the ones that did.
DEVICES="$OUT_DIR/bwmon-devices.txt"
bw_rc=0
bwmon_bound_devices "$OUT_DIR/bwmon-nodes.txt" "$DEVICES" >"$OUT_DIR/bwmon-unbound.txt" 2>/dev/null || bw_rc=$?
if [ "$bw_rc" -eq 2 ]; then
    test_result_finish SKIP "$TESTNAME SKIP: the runtime device tree has no enabled qcom CPU or LLCC bandwidth monitor node, there is no bwmon to resume"
fi
if [ "$bw_rc" -ne 0 ]; then
    log_warn "Bandwidth monitor node(s) not bound to qcom-bwmon, not checked here (QCOM_BWMON_Validation reports them): $(head -n 1 "$OUT_DIR/bwmon-unbound.txt")"
fi
[ -s "$DEVICES" ] || test_result_finish SKIP "$TESTNAME SKIP: no bandwidth monitor is bound to qcom-bwmon ($(head -n 1 "$OUT_DIR/bwmon-unbound.txt")), there is no bwmon to resume"
log_file_with_label BWMON-DEVICES "$DEVICES" 20

# Suspend prerequisites.
case " $(cat /sys/power/state 2>/dev/null) " in
    *" mem "*) ;;
    *) test_result_finish SKIP "$TESTNAME SKIP: /sys/power/state offers no mem state ([$(cat /sys/power/state 2>/dev/null)]), the image cannot suspend to RAM" ;;
esac
if level=$(suspend_pm_test_active); then
    test_result_finish SKIP "$TESTNAME SKIP: /sys/power/pm_test selects '$level', a write to /sys/power/state would back out before suspending"
fi
# A cycle is judged from the suspend_stats counters, else from its kernel
# log (suspend_rtc_wake_cycle_checked).
if suspend_read_counter success >/dev/null; then
    log_info "Suspend completion evidence: suspend_stats counters (success=$(suspend_read_counter success), $(suspend_fail_counters 2>/dev/null))"
else
    log_warn "Suspend completion evidence: the kernel log of each cycle, no suspend_stats counter is readable (/sys/power/suspend_stats or /sys/kernel/debug/suspend_stats)"
fi
ORIG_MEM_SLEEP=$(suspend_selected_mem_sleep 2>/dev/null || true)
MODES=$(suspend_mem_sleep_variants "$MODES") ||
    test_result_finish SKIP "$TESTNAME SKIP: --modes asks for $MODES, /sys/power/mem_sleep offers [$(cat /sys/power/mem_sleep 2>/dev/null)]"
rtc_capture_inventory "$OUT_DIR/rtc-inventory.txt" >/dev/null 2>&1 || :
rtc_rc=0
rtc_name=$(suspend_rtc_alarm_select "$RTC") || rtc_rc=$?
case "$rtc_rc" in
    0) ;;
    1) test_result_finish FAIL "$TESTNAME FAIL: --rtc $RTC is not an RTC character device" ;;
    *) test_result_finish SKIP "$TESTNAME SKIP: no RTC with an alarm (/sys/class/rtc/*/wakealarm) to wake the board, RTCs: [$(for r in /sys/class/rtc/rtc*; do [ -e "$r" ] && printf '%s ' "${r##*/}"; done)]" ;;
esac
log_info "Suspend: modes=[$MODES] rtc=$rtc_name ($(cat "/sys/class/rtc/$rtc_name/name" 2>/dev/null)) tool=$(command -v rtcwake >/dev/null 2>&1 && echo rtcwake || echo wakealarm+/sys/power/state)"
mode_count=$(printf '%s\n' "$MODES" | wc -w | tr -d ' ')
cycle_s=$((SLEEP_S + 40 + LOAD_S + 15))
if ! time_budget_fits "$START_S" "$TIME_BUDGET" "$((mode_count * CYCLES * cycle_s + LOAD_S + 30))" >/dev/null; then
    test_result_finish FAIL "$TESTNAME FAIL: $mode_count variant(s) x $CYCLES cycles of about $cycle_s s do not fit the --time-budget of $TIME_BUDGET s; lower --cycles, --sleep or --load-s"
fi

# Reference before the first suspend.
LOAD_WORKERS=$(get_online_cpus | wc -l | tr -d ' ')
[ "${LOAD_WORKERS:-0}" -gt 0 ] || LOAD_WORKERS=1
LOAD_MIB=$(memory_load_size_mib "$LOAD_WORKERS" 64 2>/dev/null || echo 16)
ref_rc=0
ref_mark=$(kernel_log_mark 2>/dev/null || printf '0\n')
load_window ref || ref_rc=$?
case "$ref_rc" in
    0) ;;
    1) test_result_finish SKIP "$TESTNAME SKIP: no memory load tool (lmbench bw_mem or dd) is available, provide one in the image" ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: $MEMORY_LOAD_FAILED memory load worker(s) failed before the first suspend, see $OUT_DIR/ref/memory-load-*.log" ;;
esac
log_info "Reference before suspend: $BWMON_IRQ_DELTA bwmon interrupts in ${LOAD_S}s of memory load ($MEMORY_LOAD_TOOL, $(memory_load_plan "$LOAD_WORKERS" "$LOAD_MIB")), monitors: $(awk '{ print $1 }' "$DEVICES" | tr '\n' ' ')"
# The reference load window is the baseline: a bwmon fault there is not a
# resume defect, but it is a fault all the same.
kernel_log_since "$ref_mark" "$OUT_DIR/ref-kernel.log" 2>/dev/null || : >"$OUT_DIR/ref-kernel.log"
fr_rc=0
ref_fault=""
kernel_fault_report "$OUT_DIR/ref-kernel.log" "$BWMON_ERE" "$OUT_DIR/ref" "qcom-bwmon under the reference load" || fr_rc=$?
case "$fr_rc" in
    0)
        ref_fault="The kernel logged a qcom-bwmon fault under memory load before any suspend: $(grep -m 1 -E 'WARNING:|BUG:|Oops|Unable to handle|blocked for more than|lockup|stall' "$OUT_DIR/ref/kernel-faults.log" | cut -c1-160)"
        test_result_record FAIL "$ref_fault"
        ;;
    2) log_warn "Kernel log of the reference window unreadable, qcom-bwmon faults were not checked there" ;;
esac
# Lines that fired at least REF_MIN times under the reference load are the
# ones judged after resume; one or two interrupts in a window are too close
# to the monitor's threshold to expect them again (FF06).
REF_MIN=3
awk -v m="$REF_MIN" '{ split($2, d, "="); if (d[2] + 0 >= m) print $1 }' "$OUT_DIR/ref/bwmon-irq-deltas.txt" >"$OUT_DIR/ref-lines.txt" 2>/dev/null
if [ ! -s "$OUT_DIR/ref-lines.txt" ]; then
    [ -z "$ref_fault" ] || test_result_finish FAIL "$TESTNAME FAIL: $ref_fault"
    test_result_finish FAIL "$TESTNAME FAIL: no bandwidth monitor interrupt line fired $REF_MIN times or more under ${LOAD_S}s of memory load before any suspend ($(tr '\n' ' ' <"$OUT_DIR/ref/bwmon-irq-deltas.txt")), so their resume cannot be judged; raise --load-s, BWMON_OPP_Vote_Validation checks the load response"
fi

# Cycles.
total=0
cycles_ok=0
judged=0
for mode in $MODES; do
    if [ "$mode" != default ] && [ "$(suspend_selected_mem_sleep 2>/dev/null)" != "$mode" ]; then
        if ! { printf '%s\n' "$mode" >/sys/power/mem_sleep; } 2>"$OUT_DIR/mem_sleep.err"; then
            test_result_record FAIL "Selecting mem_sleep $mode failed ($(cat "$OUT_DIR/mem_sleep.err")) although it is offered"
            continue
        fi
    fi
    cycle=0
    while [ "$cycle" -lt "$CYCLES" ]; do
        if ! used=$(time_budget_fits "$START_S" "$TIME_BUDGET" "$cycle_s"); then
            test_result_record FAIL "Budget cut: ${used}s used, the next $mode cycle may not end within the --time-budget of $TIME_BUDGET s; $total cycles were run"
            break 2
        fi
        cycle=$((cycle + 1))
        total=$((total + 1))
        tag="$mode-$cycle"
        log_info "[$tag] suspending for ${SLEEP_S}s (mem_sleep $(suspend_selected_mem_sleep 2>/dev/null), rtc $rtc_name)"
        cycle_rc=0
        suspend_rtc_wake_cycle_checked "$rtc_name" "$SLEEP_S" "$OUT_DIR/$tag" || cycle_rc=$?
        log_info "[$tag] returned after ${SUSPEND_CYCLE_SECONDS}s $SUSPEND_CYCLE_NOTE"
        log_file_with_label "$tag-SUSPEND" "$OUT_DIR/$tag-suspend.log" 10
        if [ "$cycle_rc" -eq 2 ]; then
            log_file_with_label_escaped "$tag-PM" "$OUT_DIR/$tag-pm.log" 20
            test_result_record FAIL "[$tag] the suspend call returned 0 but nothing shows the cycle completed: $SUSPEND_CYCLE_NOTE; the kernel log of the cycle was unreadable or rotated and no suspend_stats counter is readable, keep the kernel log readable or provide /sys/power/suspend_stats"
            break 2
        fi
        if [ "$cycle_rc" -ne 0 ]; then
            log_file_with_label_escaped "$tag-PM" "$OUT_DIR/$tag-pm.log" 20
            test_result_record FAIL "[$tag] the suspend cycle did not complete: $SUSPEND_CYCLE_NOTE, see $OUT_DIR/$tag-suspend.log"
            break 2
        fi
        cycles_ok=$((cycles_ok + 1))
        if [ "$mode" != default ] && [ "$SUSPEND_CYCLE_ENTRY" != unlogged ] && [ "$SUSPEND_CYCLE_ENTRY" != "$mode" ]; then
            test_result_record FAIL "[$tag] mem_sleep selects $mode but the kernel logged 'PM: suspend entry ($SUSPEND_CYCLE_ENTRY)'"
        fi
        sleep 1
        lw_rc=0
        load_window "$tag" || lw_rc=$?
        if [ "$lw_rc" -ne 0 ]; then
            test_result_record FAIL "[$tag] the memory load after resume did not run as intended (rc=$lw_rc, $MEMORY_LOAD_FAILED worker(s) failed), see $OUT_DIR/$tag/memory-load-*.log"
        else
            # Every line that fired for the reference must fire again.
            silent=$(awk 'FNR == NR { want[$1] = 1; next }
                ($1 in want) { split($2, d, "="); if (d[2] + 0 == 0) printf "%s(%s) ", $1, $3; seen[$1] = 1 }
                END { for (l in want) if (!(l in seen)) printf "%s(gone) ", l }' \
                "$OUT_DIR/ref-lines.txt" "$OUT_DIR/$tag/bwmon-irq-deltas.txt")
            judged=$((judged + 1))
            log_info "[$tag] $BWMON_IRQ_DELTA bwmon interrupts in ${LOAD_S}s of memory load after resume"
            [ -z "$silent" ] || printf '%s %s\n' "$tag" "${silent% }" >>"$OUT_DIR/silent.txt"
        fi
        # bwmon's interrupt thread runs again under the load after resume:
        # judge the kernel log from the suspend to the end of that window.
        kernel_log_since "$SUSPEND_CYCLE_MARK" "$OUT_DIR/$tag-kernel.log" 2>/dev/null || : >"$OUT_DIR/$tag-kernel.log"
        fr_rc=0
        kernel_fault_report "$OUT_DIR/$tag-kernel.log" "$BWMON_ERE" "$OUT_DIR/$tag" "qcom-bwmon across suspend cycle $tag and the load after it" || fr_rc=$?
        case "$fr_rc" in
            0) printf '%s %s\n' "$tag" "$(grep -m 1 -E 'WARNING:|BUG:|Oops|Unable to handle|blocked for more than|lockup|stall' "$OUT_DIR/$tag/kernel-faults.log" | cut -c1-160)" >>"$OUT_DIR/kernel-bad.txt" ;;
            2) log_warn "[$tag] kernel log of the cycle unreadable, qcom-bwmon faults were not checked" ;;
        esac
    done
done

if [ "$cycles_ok" -gt 0 ]; then
    if [ -s "$OUT_DIR/silent.txt" ]; then
        log_file_with_label SILENT "$OUT_DIR/silent.txt" 20
        test_result_record FAIL "A bandwidth monitor interrupt line that fired under memory load before suspend stayed silent under the same load after resume, bwmon did not resume: $(head -n 1 "$OUT_DIR/silent.txt") ($(wc -l <"$OUT_DIR/silent.txt" | tr -d ' ') of $cycles_ok cycles)"
    elif [ "$judged" -gt 0 ]; then
        test_result_record PASS "Every bandwidth monitor interrupt line that fired before suspend fired again under memory load after $judged of $cycles_ok resumes ([$MODES]), $(tr '\n' ' ' <"$OUT_DIR/ref-lines.txt")"
    fi
    if [ -s "$OUT_DIR/kernel-bad.txt" ]; then
        test_result_record FAIL "The kernel logged qcom-bwmon faults across suspend: $(head -n 1 "$OUT_DIR/kernel-bad.txt")"
    fi
fi
restore_state || test_result_record FAIL "mem_sleep could not be restored to $ORIG_MEM_SLEEP after the cycles"
log_info "Run time $(($(get_monotonic_seconds) - START_S)) s of the --time-budget $TIME_BUDGET s"
test_result_finish
