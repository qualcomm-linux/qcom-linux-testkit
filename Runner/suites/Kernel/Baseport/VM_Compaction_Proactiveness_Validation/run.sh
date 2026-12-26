#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate vm.compaction_proactiveness against the expected product value and
# judge kcompactd behaviour over a window from on-target counters.
# mm/compaction.c kcompactd(): with the value 0 the sleep timeout is
# MAX_SCHEDULE_TIMEOUT, so the thread runs only for a wakeup_kcompactd()
# request (counted by compact_daemon_wake); with a nonzero value it wakes at
# least every HPAGE_FRAG_CHECK_INTERVAL_MSEC << COMPACT_MAX_DEFER_SHIFT = 32 s.
# The thread scheduling counters therefore decide the verdict.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_vm_compaction.sh"

TESTNAME="VM_Compaction_Proactiveness_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# The upstream default (mm/compaction.c) is 20, but the base image ships 0:
# all eight CI boards in the LAVA run report 0. Another product value is
# passed with --expected.
EXPECTED=0
WINDOW=60
MAX_WAKE=""
MAX_SCAN=""
MIN_IDLE=80

usage() {
    cat <<USAGE
Usage: $0 [--expected N] [--window SEC] [--max-wake-delta N]
          [--max-scan-delta N] [--min-idle PCT] [--help]

  --expected         Expected vm.compaction_proactiveness, 0..100
                     (default $EXPECTED, the base image value; upstream default is 20).
  --window           Idle observation window in seconds, 5..3600 (default $WINDOW).
  --max-wake-delta   Optional ceiling for the compact_daemon_wake delta.
  --max-scan-delta   Optional ceiling for the compact_migrate_scanned delta.
  --min-idle         CPU idle percentage (0..100, default $MIN_IDLE) the window must
                     reach before a ceiling is judged; a busier window FAILs
                     when a ceiling is requested, because it cannot be judged.
USAGE
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --expected|--window|--max-wake-delta|--max-scan-delta|--min-idle)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --expected) EXPECTED=$2 ;;
                    --window) WINDOW=$2 ;;
                    --max-wake-delta) MAX_WAKE=$2 ;;
                    --max-scan-delta) MAX_SCAN=$2 ;;
                    --min-idle) MIN_IDLE=$2 ;;
                esac
                shift 2
                ;;
            --help|-h)
                usage
                exit 0
                ;;
            *)
                test_result_finish FAIL "Unsupported option: $1, see --help"
                ;;
        esac
    done
}

parse_args "$@"
if ! is_unsigned_number "$EXPECTED" || [ "$EXPECTED" -gt 100 ]; then
    test_result_finish FAIL "--expected must be an integer 0..100, got '$EXPECTED'"
fi
if ! is_unsigned_number "$WINDOW" || [ "$WINDOW" -lt 5 ] || [ "$WINDOW" -gt 3600 ]; then
    test_result_finish FAIL "--window must be an integer 5..3600, got '$WINDOW'"
fi
if ! is_unsigned_number "$MIN_IDLE" || [ "$MIN_IDLE" -gt 100 ]; then
    test_result_finish FAIL "--min-idle must be an integer 0..100, got '$MIN_IDLE'"
fi
for bound in "$MAX_WAKE" "$MAX_SCAN"; do
    if [ -n "$bound" ] && ! is_unsigned_number "$bound"; then
        test_result_finish FAIL "Delta ceilings must be unsigned integers, got '$bound'"
    fi
done
trap 'test_result_finish FAIL "Compaction proactiveness validation interrupted"' HUP INT TERM

vmc_common_checks
case $? in
    0) ;;
    2) test_result_finish SKIP "$VMC_REASON" ;;
    *) test_result_finish FAIL "$VMC_REASON" ;;
esac

VALUE=$(vmc_read_value)
log_info "Kernel $(uname -r 2>/dev/null), vm.compaction_proactiveness=$VALUE expected=$EXPECTED window=${WINDOW}s"
if [ "$VALUE" -eq "$EXPECTED" ]; then
    test_result_record PASS "vm.compaction_proactiveness is $VALUE as expected"
else
    test_result_record FAIL "vm.compaction_proactiveness is $VALUE, expected $EXPECTED (upstream default is 20, pass --expected for another product value)"
fi

PIDS=$(vmc_kcompactd_pids)
if [ -n "$PIDS" ]; then
    log_info "kcompactd threads: $(printf '%s' "$PIDS" | tr '\n' ' ')"
    test_result_record PASS "kcompactd thread present"
else
    test_result_record FAIL "No kcompactd[0-9]* thread under $VMC_PROC_DIR although compaction_proactiveness exists"
fi

WAKE0=$(vmc_vmstat compact_daemon_wake) || WAKE0=""
SCAN0=$(vmc_vmstat compact_migrate_scanned) || SCAN0=""
if [ -z "$WAKE0" ] || [ -z "$SCAN0" ]; then
    test_result_record FAIL "$VMC_VMSTAT lacks compact_daemon_wake ('$WAKE0') or compact_migrate_scanned ('$SCAN0') although CONFIG_COMPACTION is on"
    test_result_finish
fi
DSCAN0=$(vmc_vmstat compact_daemon_migrate_scanned) || DSCAN0=""
SW0=$(vmc_kcompactd_switches) || SW0=""
CPU0=$(vmc_cpu_times) || CPU0=""
vmc_snapshot "before"
log_info "kcompactd switches before: $(printf '%s' "$SW0" | tr '\n' ';')"
MARK=$(vmc_dmesg_mark)
sleep "$WINDOW"
WAKE1=$(vmc_vmstat compact_daemon_wake) || WAKE1=""
SCAN1=$(vmc_vmstat compact_migrate_scanned) || SCAN1=""
DSCAN1=$(vmc_vmstat compact_daemon_migrate_scanned) || DSCAN1=""
SW1=$(vmc_kcompactd_switches) || SW1=""
CPU1=$(vmc_cpu_times) || CPU1=""
vmc_snapshot "after"
log_info "kcompactd switches after: $(printf '%s' "$SW1" | tr '\n' ';')"
if ! is_unsigned_number "$WAKE1" || ! is_unsigned_number "$SCAN1" ||
   [ "$WAKE1" -lt "$WAKE0" ] || [ "$SCAN1" -lt "$SCAN0" ]; then
    test_result_record FAIL "vmstat counters went backwards or vanished: wake $WAKE0 -> '$WAKE1', migrate_scanned $SCAN0 -> '$SCAN1'"
    test_result_finish
fi
DWAKE=$((WAKE1 - WAKE0))
DSCAN=$((SCAN1 - SCAN0))
IDLE_PCT=""
if [ -n "$CPU0" ] && [ -n "$CPU1" ]; then
    IDLE_PCT=$(printf '%s %s\n' "$CPU0" "$CPU1" | awk '{ t = $4 - $2; if (t > 0) printf "%d", 100 * ($3 - $1) / t }')
fi
log_info "Counter table: counter before after delta over ${WINDOW}s"
log_info "  compact_daemon_wake $WAKE0 $WAKE1 $DWAKE"
log_info "  compact_migrate_scanned $SCAN0 $SCAN1 $DSCAN"
log_info "  cpu idle ${IDLE_PCT:-unknown}% loadavg $(cut -d' ' -f1-3 "$VMC_PROC_DIR/loadavg" 2>/dev/null)"

# Per-thread scheduling deltas: "pid before after delta" and their totals.
SWTAB=""
NTHR=0
DSW=0
if [ -n "$SW0" ] && [ -n "$SW1" ]; then
    SWTAB=$(printf '%s\n--\n%s\n' "$SW0" "$SW1" | awk '
        $1 == "--" { second = 1; next }
        !second { b[$1] = $2; next }
        ($1 in b) { print $1, b[$1], $2, $2 - b[$1] }')
    NTHR=$(printf '%s\n' "$SWTAB" | grep -c .)
    DSW=$(printf '%s\n' "$SWTAB" | awk '{ t += $4 } END { print t + 0 }')
    log_info "kcompactd thread switches: pid before after delta"
    printf '%s\n' "$SWTAB" | while read -r l; do log_info "  $l"; done
fi

if [ "$VALUE" -eq 0 ]; then
    # Value 0: no proactive timer. Without a wakeup request kcompactd must not
    # run; one stale timer armed before the value became 0 may still expire
    # once per thread.
    if [ -z "$SWTAB" ]; then
        log_info "No schedstat or sched counters for kcompactd, idle-sleep check not possible"
    elif [ "$DWAKE" -eq 0 ]; then
        if [ "$DSW" -le "$NTHR" ]; then
            test_result_record PASS "Value 0 and no wake requests: kcompactd ran $DSW times over ${WINDOW}s across $NTHR thread(s), idle sleep holds"
        else
            test_result_record FAIL "Value 0 and compact_daemon_wake delta 0, yet kcompactd threads were scheduled $DSW times over ${WINDOW}s (allowed $NTHR stale-timer expiries): proactive timer still armed: $SWTAB"
        fi
    else
        log_info "Value 0 with $DWAKE wake requests in the window: scheduling cannot be attributed, not judged"
    fi
    if [ -n "$DSCAN0" ] && [ -n "$DSCAN1" ] && [ "$DWAKE" -eq 0 ]; then
        if [ "$DSCAN1" -eq "$DSCAN0" ]; then
            test_result_record PASS "compact_daemon_migrate_scanned unchanged at $DSCAN0 with value 0 and no wake requests"
        else
            test_result_record FAIL "compact_daemon_migrate_scanned grew $DSCAN0 -> $DSCAN1 over ${WINDOW}s with value 0 and no wake requests"
        fi
    fi
elif [ "$WINDOW" -ge 40 ]; then
    # Value > 0: kcompactd wakes at the latest every 500 ms << 6 = 32 s.
    if [ -z "$SWTAB" ]; then
        log_info "No schedstat or sched counters for kcompactd, proactive timer check not possible"
    else
        STALLED=$(printf '%s\n' "$SWTAB" | awk '$4 < 1 { printf "%s ", $1 }')
        if [ -z "$STALLED" ]; then
            test_result_record PASS "Value $VALUE: every kcompactd thread was scheduled within ${WINDOW}s (proactive timer runs, max period 32 s)"
        else
            test_result_record FAIL "Value $VALUE but kcompactd thread(s) $STALLED not scheduled once in ${WINDOW}s although the proactive timeout is at most 32 s: $SWTAB"
        fi
    fi
else
    log_info "Window ${WINDOW}s is below the 32 s maximum proactive period, thread activity is not judged for value $VALUE"
fi

if [ -n "$MAX_WAKE" ] || [ -n "$MAX_SCAN" ]; then
    if [ -z "$IDLE_PCT" ]; then
        test_result_record FAIL "Ceiling requested but $VMC_PROC_DIR/stat is unreadable, idle window cannot be verified"
    elif [ "$IDLE_PCT" -lt "$MIN_IDLE" ]; then
        test_result_record FAIL "Ceiling requested but the window was not idle: cpu idle ${IDLE_PCT}% < --min-idle $MIN_IDLE%, rerun on an idle board"
        MAX_WAKE=""
        MAX_SCAN=""
    else
        test_result_record PASS "Window idle: cpu idle ${IDLE_PCT}% >= $MIN_IDLE%"
    fi
fi
if [ -n "$MAX_WAKE" ]; then
    if [ "$DWAKE" -le "$MAX_WAKE" ]; then
        test_result_record PASS "compact_daemon_wake delta $DWAKE <= $MAX_WAKE"
    else
        test_result_record FAIL "compact_daemon_wake delta $DWAKE over ${WINDOW}s exceeds ceiling $MAX_WAKE"
    fi
else
    log_info "compact_daemon_wake delta $DWAKE is reported only (no applicable --max-wake-delta)"
fi
if [ -n "$MAX_SCAN" ]; then
    if [ "$DSCAN" -le "$MAX_SCAN" ]; then
        test_result_record PASS "compact_migrate_scanned delta $DSCAN <= $MAX_SCAN"
    else
        test_result_record FAIL "compact_migrate_scanned delta $DSCAN over ${WINDOW}s exceeds ceiling $MAX_SCAN"
    fi
else
    log_info "compact_migrate_scanned delta $DSCAN is reported only (no applicable --max-scan-delta)"
fi

if FAULTS=$(vmc_dmesg_faults "$MARK"); then
    test_result_record FAIL "Kernel fault naming compaction during the window: $FAULTS"
else
    test_result_record PASS "No compaction-related kernel fault during the window"
fi
test_result_finish
