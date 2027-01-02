#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# shellcheck disable=SC2086 # Pid, log-file and line lists are split on purpose.
# Validate concurrent GPIO character-device clients on real lines: processes
# reconfiguring distinct lines at the same time, processes contending for one
# line (exactly one wins, the others get EBUSY from gpiolib), concurrent edge
# watchers that must see no spurious event, and all of them mixed at once.
# Lines are unused GPIO-function inputs resting at their pull level, and no
# request moves a line away from that level.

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
. "$TOOLS/lib_gpio.sh"

TESTNAME="GPIO_Line_Concurrent_Request_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

WORKERS=4
CYCLES=100
RACERS=4
RACE_ROUNDS=3
WATCH_SECONDS=3
DRIVE_OUTPUT=0
LINE_LIST=""
ALLOW_BOARD_LINES=0
BIAS_STIMULUS=0
TIMEOUT=300
HOLD_MS=1500

usage() {
    cat <<EOF
Usage: $0 [options]

  --workers N        Concurrent workers per scenario, bounded by the safe
                     lines found (default $WORKERS)
  --cycles N         Request/reconfigure/release cycles per worker (default $CYCLES)
  --racers N         Processes contending for one line (default $RACERS)
  --race-rounds N    Contention rounds (default $RACE_ROUNDS)
  --watch-seconds N  Duration of the concurrent edge watch (default $WATCH_SECONDS)
  --drive-output 0|1 1 also requests the lines as outputs driving their
                     resting level (default $DRIVE_OUTPUT). Output drive is
                     opt-in, only use it on lines verified safe to drive
  --lines LIST       Use these lines, chip:offset[,chip:offset...], instead
                     of the automatic selection
  --allow-board-lines 0|1
                     1 uses --lines entries that the board DT or a device
                     uses (default 0: such a selection is refused with a
                     SKIP). Unsafe: only use it when the connected device
                     tolerates the requests
  --bias-stimulus 0|1
                     1 makes the edge watchers flip the pull of their own
                     line and expect each edge event. This changes the pin
                     level, so it needs --lines naming unconnected lines
                     (default $BIAS_STIMULUS)
  --timeout N        Bound for each scenario in seconds (default $TIMEOUT)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --workers|--cycles|--racers|--race-rounds|--watch-seconds|--drive-output|--lines|--allow-board-lines|--bias-stimulus|--timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --workers) WORKERS=$2 ;;
                --cycles) CYCLES=$2 ;;
                --racers) RACERS=$2 ;;
                --race-rounds) RACE_ROUNDS=$2 ;;
                --watch-seconds) WATCH_SECONDS=$2 ;;
                --drive-output) DRIVE_OUTPUT=$2 ;;
                --lines) LINE_LIST=$2 ;;
                --allow-board-lines) ALLOW_BOARD_LINES=$2 ;;
                --bias-stimulus) BIAS_STIMULUS=$2 ;;
                --timeout) TIMEOUT=$2 ;;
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

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

for spec in "workers:$WORKERS:2" "cycles:$CYCLES:1" "racers:$RACERS:2" "race-rounds:$RACE_ROUNDS:1" \
            "watch-seconds:$WATCH_SECONDS:1" "timeout:$TIMEOUT:10"; do
    name=${spec%%:*}
    val=${spec#*:}
    min=${val#*:}
    val=${val%:*}
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "--$name must be a number, got '$val'" ;;
    esac
    [ "$val" -ge "$min" ] || test_result_finish FAIL "--$name must be at least $min, got $val"
done
case "$DRIVE_OUTPUT:$BIAS_STIMULUS" in
    [01]:[01]) ;;
    *) test_result_finish FAIL "--drive-output and --bias-stimulus must be 0 or 1, got $DRIVE_OUTPUT and $BIAS_STIMULUS" ;;
esac
case "$ALLOW_BOARD_LINES" in
    0|1) ;;
    *) test_result_finish FAIL "--allow-board-lines must be 0 or 1, got '$ALLOW_BOARD_LINES'" ;;
esac
if [ "$BIAS_STIMULUS" -eq 1 ] && [ -z "$LINE_LIST" ]; then
    test_result_finish FAIL "--bias-stimulus 1 changes pin levels and needs --lines naming unconnected lines"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr grep cat sleep kill date wc; then
    test_result_finish SKIP "Image-provided utilities for GPIO concurrency validation are unavailable (awk sed tr grep cat sleep kill date wc)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
gpio_cdev_select || test_result_finish SKIP "$GPIO_REASON"

GO="$OUT_DIR/go"
STOP="$OUT_DIR/stop"
LINES_FILE="$OUT_DIR/lines.txt"
PIDS=""
TOUCHED=0

# restore_lines
# Return every selected line to an input with the bias that held it, in case
# a worker was stopped while it held the line as an output.
restore_lines() {
    [ "$TOUCHED" -eq 1 ] || return 0
    TOUCHED=0
    rl_failed=0
    while read -r rl_chip rl_off _rl_lvl rl_bias; do
        [ "$rl_bias" = - ] && rl_bias=""
        gpio_get "$rl_chip" "$rl_off" 0 "$rl_bias" >/dev/null 2>&1 || rl_failed=1
    done <"$LINES_FILE"
    return "$rl_failed"
}

# cleanup
# Stop test-owned workers and restore the selected lines.
cleanup() {
    for pid in $PIDS; do
        gpio_stop_pid "$pid"
    done
    PIDS=""
    if ! restore_lines; then
        log_fail "A selected line could not be requested to restore it, see $OUT_DIR"
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "GPIO concurrency validation interrupted"' HUP INT TERM

gpio_chip_list >"$OUT_DIR/gpiochips.txt" || : >"$OUT_DIR/gpiochips.txt"
: >"$OUT_DIR/selection.log"
if [ -n "$LINE_LIST" ]; then
    gpio_safe_lines_from_list "$LINE_LIST" "$OUT_DIR/selection.log" "$ALLOW_BOARD_LINES" >"$OUT_DIR/lines.raw"
    case $? in
        0) ;;
        2) test_result_finish SKIP "$GPIO_REASON; pass --allow-board-lines 1 to use it anyway, only when the connected device tolerates the requests" ;;
        *) test_result_finish FAIL "$GPIO_REASON" ;;
    esac
elif ! gpio_find_safe_lines $((WORKERS * 2 + 1)) "$OUT_DIR/gpiochips.txt" "$OUT_DIR/selection.log" >"$OUT_DIR/lines.raw"; then
    while IFS= read -r l; do log_info "$l"; done <"$OUT_DIR/selection.log"
    test_result_finish SKIP "No gpiochip has an unused GPIO-function input resting at its pull level with a free interrupt, see $OUT_DIR/selection.log"
fi
while IFS= read -r l; do log_info "[selection] $l"; done <"$OUT_DIR/selection.log"
gpio_lines_interleave "$OUT_DIR/lines.raw" >"$LINES_FILE"
NLINES=$(wc -l <"$LINES_FILE" | tr -d ' ')
# Lines of one pin controller share its gpio_device and register path, so
# workers on them contend in the same driver. The interleaved list spans as
# many controllers as possible.
SAME_FILE="$OUT_DIR/lines-same-chip.txt"
gpio_lines_same_chip "$LINES_FILE" >"$SAME_FILE" || : >"$SAME_FILE"
NSAME=$(wc -l <"$SAME_FILE" | tr -d ' ')
SAME_CHIP=$(awk 'NR == 1 { print $1 }' "$SAME_FILE")
gpio_debugfs_snapshot "$OUT_DIR/debugfs-before.txt" ||
    test_result_finish SKIP "gpiolib debugfs became unreadable after line selection"
gpio_lines_pin_states "$LINES_FILE" "$OUT_DIR/debugfs-before.txt" >"$OUT_DIR/pins-before.txt"
CHIPS=$(awk '{ print $1 }' "$LINES_FILE" | sort -u | tr '\n' ' ')
CHIPS=${CHIPS% }
for chip in $CHIPS; do
    printf '%s %s\n' "$chip" "$(gpio_chip_driver "$chip" || printf 'unbound\n')"
done >"$OUT_DIR/drivers-before.txt"
log_info "$NLINES safe lines on $CHIPS (${LINE_LIST:+user selection, }drive-output=$DRIVE_OUTPUT), $NSAME of them on ${SAME_CHIP:-none}"
[ "$NLINES" -ge 2 ] || log_info "Only one safe line was found, scenarios that need distinct lines are skipped"
if [ "$DRIVE_OUTPUT" -eq 0 ]; then
    test_result_record SKIP "Output requests at the resting level are not part of the reconfiguration cycles: output drive is opt-in, pass --drive-output 1 for lines verified safe to drive"
fi

DRIVE_FLAG=""
[ "$DRIVE_OUTPUT" -eq 1 ] && DRIVE_FLAG="--drive-output"
LOG_MARK=$(kernel_log_mark || printf '0\n')
TOUCHED=1

# Line numbers of the helpers below refer to SEL_FILE, the interleaved
# selection or the same-controller lines.
SEL_FILE=$LINES_FILE

# line_spec <n>
# Print line <n> of SEL_FILE as gpio_cdev cycle CHIP:OFFSET:LEVEL:BIAS.
line_spec() {
    awk -v n="$1" 'NR == n { printf "%s:%s:%s:%s\n", $1, $2, $3, $4 }' "$SEL_FILE"
}

# line_field <n> <field>
# Print one field of line <n> of SEL_FILE.
line_field() {
    awk -v n="$1" -v f="$2" 'NR == n { print $f }' "$SEL_FILE"
}

# line_names <n>...
# Print the selection lines <n>... as chip:offset words.
line_names() {
    for ln_n in "$@"; do
        printf ' %s:%s' "$(line_field "$ln_n" 1)" "$(line_field "$ln_n" 2)"
    done
}

# start_worker <log> <gpio_cdev command and args...>
# Start one worker of this suite and remember its pid for cleanup.
start_worker() {
    gpio_cdev_start "$@"
    PIDS="$PIDS $GPIO_CDEV_PID"
    SCEN_PIDS="$SCEN_PIDS $GPIO_CDEV_PID"
}

# workers_ready <label> <log>...
# Wait until every worker of a scenario holds its setup and waits for the
# start file. Returns 1 after recording a FAIL when one did not get ready.
workers_ready() {
    wr_label=$1
    shift
    gpio_cdev_wait_ready 30 "$@" && return 0
    wr_bad=""
    for wr_log in "$@"; do
        grep -q '^ready$' "$wr_log" || wr_bad="${wr_log##*/}: $(tail -n 1 "$wr_log" 2>/dev/null)"
    done
    test_result_record FAIL "$wr_label: a worker did not get ready, $wr_bad"
    return 1
}

# check_cycle_workers <label> <status-file> <log>...
# Record the outcome of gpio_cdev cycle workers from their exit status and
# logs. Returns 1 when one failed.
check_cycle_workers() {
    ccw_label=$1
    ccw_status=$2
    shift 2
    ccw_failed=0
    for ccw_log in "$@"; do
        ccw_pid=$(awk -v f="$ccw_log" '$3 == f { print $1 }' "$OUT_DIR/pid-logs.txt")
        ccw_rc=$(awk -v p="$ccw_pid" '$1 == p { print $2 }' "$ccw_status")
        ccw_fds=$(awk '$1 == "fds" { print $2 " " $3 }' "$ccw_log")
        if [ "$ccw_rc" != 0 ] || ! grep -q "^cycle $CYCLES ok$" "$ccw_log"; then
            test_result_record FAIL "$ccw_label: worker $(head -n 1 "$ccw_log.lines") exit ${ccw_rc:-unknown}: $(grep -E 'FAIL|^gpio_cdev:' "$ccw_log" | head -n 1)"
            ccw_failed=1
        elif [ "${ccw_fds% *}" != "${ccw_fds#* }" ]; then
            test_result_record FAIL "$ccw_label: worker $(head -n 1 "$ccw_log.lines") left file descriptors open (before/after: $ccw_fds)"
            ccw_failed=1
        fi
    done
    return "$ccw_failed"
}

# start_cycle_worker <log> <line-number>...
# Start one reconfiguration worker cycling the given lines.
start_cycle_worker() {
    scw_log=$1
    shift
    scw_specs=""
    for scw_n in "$@"; do
        scw_specs="$scw_specs $(line_spec "$scw_n")"
    done
    printf '%s\n' "${scw_specs# }" >"$scw_log.lines"
    start_worker "$scw_log" cycle $scw_specs -n "$CYCLES" $DRIVE_FLAG --go "$GO"
    printf '%s cycle %s\n' "$GPIO_CDEV_PID" "$scw_log" >>"$OUT_DIR/pid-logs.txt"
}

# check_racers <label> <status-file> <log>...
# Record a contention round: exactly one racer wins, every other one fails
# with EBUSY while the winner holds the line. Returns 1 on a wrong outcome.
check_racers() {
    cr_label=$1
    cr_status=$2
    shift 2
    cr_won=0
    cr_busy=0
    cr_other=""
    cr_release=""
    for cr_log in "$@"; do
        cr_pid=$(awk -v f="$cr_log" '$3 == f { print $1 }' "$OUT_DIR/pid-logs.txt")
        cr_rc=$(awk -v p="$cr_pid" '$1 == p { print $2 }' "$cr_status")
        case "$cr_rc" in
            0)
                cr_won=$((cr_won + 1))
                cr_release=$(awk '$1 == "released" { print $3 }' "$cr_log")
                ;;
            3) cr_busy=$((cr_busy + 1)) ;;
            *) cr_other="$cr_other rc=$cr_rc:$(tail -n 1 "$cr_log")" ;;
        esac
    done
    cr_late=0
    if [ -n "$cr_release" ]; then
        cr_late=$(awk -v r="$cr_release" '$1 == "lost" && $4 > r { n++ } END { print n + 0 }' "$@")
    fi
    if [ "$cr_won" -eq 1 ] && [ "$cr_busy" -eq $(($# - 1)) ] && [ "$cr_late" -eq 0 ] && [ -z "$cr_other" ]; then
        return 0
    fi
    test_result_record FAIL "$cr_label: $# concurrent requests of one line gave $cr_won winners and $cr_busy EBUSY refusals ($cr_late after the winner released it)${cr_other:+, errors:$cr_other}, expected 1 winner and $(($# - 1)) EBUSY"
    return 1
}

# start_racers <log-prefix> <line-number>
# Start RACERS processes contending for one line.
start_racers() {
    sr_i=1
    sr_logs=""
    while [ "$sr_i" -le "$RACERS" ]; do
        start_worker "$1-$sr_i.log" race "$(line_field "$2" 1)" "$(line_field "$2" 2)" --hold-ms "$HOLD_MS" --go "$GO"
        printf '%s race %s\n' "$GPIO_CDEV_PID" "$1-$sr_i.log" >>"$OUT_DIR/pid-logs.txt"
        sr_logs="$sr_logs $1-$sr_i.log"
        sr_i=$((sr_i + 1))
    done
    RACER_LOGS=${sr_logs# }
}

# start_watchers <log-prefix> <seconds> <line-number>...
# Start one edge watcher per line, flipping its pull with --bias-stimulus 1.
start_watchers() {
    sw_prefix=$1
    sw_seconds=$2
    shift 2
    sw_logs=""
    for sw_n in "$@"; do
        sw_bias=$(line_field "$sw_n" 4)
        sw_extra=""
        if [ "$BIAS_STIMULUS" -eq 1 ] && [ "$sw_bias" != - ]; then
            sw_extra="--toggles 20"
        fi
        start_worker "$sw_prefix-$sw_n.log" watch "$(line_field "$sw_n" 1)" "$(line_field "$sw_n" 2)" \
            --bias "$sw_bias" --seconds "$sw_seconds" --stop "$STOP" --go "$GO" $sw_extra
        printf '%s watch %s\n' "$GPIO_CDEV_PID" "$sw_prefix-$sw_n.log" >>"$OUT_DIR/pid-logs.txt"
        sw_logs="$sw_logs $sw_prefix-$sw_n.log"
    done
    WATCH_LOGS=${sw_logs# }
}

# check_watchers <label> <status-file> <log>...
# Record edge watchers: every one exited 0 and, without the bias stimulus,
# saw no event on its resting line. Returns 1 when one did not.
check_watchers() {
    cw_label=$1
    cw_status=$2
    shift 2
    cw_failed=0
    for cw_log in "$@"; do
        cw_pid=$(awk -v f="$cw_log" '$3 == f { print $1 }' "$OUT_DIR/pid-logs.txt")
        cw_rc=$(awk -v p="$cw_pid" '$1 == p { print $2 }' "$cw_status")
        cw_events=$(awk '$1 == "events" { print $2 }' "$cw_log")
        if [ "$cw_rc" != 0 ]; then
            test_result_record FAIL "$cw_label: edge watcher ${cw_log##*/} exit ${cw_rc:-unknown}: $(grep -E '^toggle|^toggles|^gpio_cdev:' "$cw_log" | tail -n 1)"
            cw_failed=1
        elif grep -q '^toggles' "$cw_log"; then
            log_info "$cw_label: ${cw_log##*/} $(grep -E '^toggles|^kpi' "$cw_log" | tr '\n' ' ')"
        elif [ "$cw_events" != 0 ]; then
            test_result_record FAIL "$cw_label: edge watcher ${cw_log##*/} on a line resting at its pull saw ${cw_events:-no count of} events, expected none"
            cw_failed=1
        fi
    done
    return "$cw_failed"
}

: >"$OUT_DIR/pid-logs.txt"
W=$WORKERS
[ "$W" -gt "$NLINES" ] && W=$NLINES

# 1. Distinct lines reconfigured by concurrent processes, first all on the
# pin controller with the most safe lines, then spread over controllers. All
# workers must run at once for at least half of the quickest one's run.
CHIP_COUNT=$(printf '%s\n' "$CHIPS" | wc -w | tr -d ' ')
for scen in same cross; do
    if [ "$scen" = same ]; then
        SEL_FILE=$SAME_FILE
        n_avail=$NSAME
        label="Same-controller reconfiguration"
        where="distinct lines of $SAME_CHIP ($(gpio_chip_driver "$SAME_CHIP" 2>/dev/null | awk '{ print $2 }'))"
        need="two safe lines on one gpiochip"
    else
        SEL_FILE=$LINES_FILE
        n_avail=$NLINES
        [ "$CHIP_COUNT" -ge 2 ] || n_avail=0
        label="Cross-controller reconfiguration"
        where="distinct lines of different gpiochips"
        need="safe lines on two gpiochips, only ${CHIPS:-none} has them"
    fi
    w=$WORKERS
    [ "$w" -gt "$n_avail" ] && w=$n_avail
    if [ "$w" -lt 2 ]; then
        test_result_record SKIP "$label needs $need"
        continue
    fi
    rm -f "$GO"
    SCEN_PIDS=""
    logs=""
    names=""
    n=1
    while [ "$n" -le "$w" ]; do
        start_cycle_worker "$OUT_DIR/$scen-w$n.log" "$n"
        logs="$logs $OUT_DIR/$scen-w$n.log"
        names="$names$(line_names "$n")"
        n=$((n + 1))
    done
    log_info "$label: $w workers on$names"
    if workers_ready "$label" $logs; then
        : >"$GO"
        wait_pids_bounded "$TIMEOUT" "$OUT_DIR/$scen.status" $SCEN_PIDS ||
            test_result_record FAIL "$label: a worker did not finish within $TIMEOUT s"
        if check_cycle_workers "$label" "$OUT_DIR/$scen.status" $logs; then
            ov=$(gpio_workers_overlap --min-percent 50 $logs)
            ov_rc=$?
            ov_us=$(printf '%s\n' "$ov" | awk '{ print $4 }')
            ov_short=$(printf '%s\n' "$ov" | awk '{ print $3 }')
            log_info "$label: latest start, earliest end (ns), shortest run, overlap (us): ${ov:-unavailable}"
            case "$ov_rc" in
                0) test_result_record PASS "$w processes reconfigured $where concurrently, $CYCLES cycles each (input, bias, active-low, edge detection${DRIVE_FLAG:+, output}), all overlapping for $ov_us us of the quickest worker's $ov_short us" ;;
                2) test_result_record FAIL "$label workers overlapped for only $ov_us us, less than half of the quickest worker's $ov_short us run, so they did not contend" ;;
                *) test_result_record FAIL "$label workers did not run at the same time (latest start, earliest end, shortest run, overlap: ${ov:-unavailable})" ;;
            esac
        fi
    fi
    for pid in $SCEN_PIDS; do gpio_stop_pid "$pid"; done
done
SEL_FILE=$LINES_FILE

# 2. Contention for one line.
round=1
race_ok=0
while [ "$round" -le "$RACE_ROUNDS" ]; do
    rm -f "$GO"
    SCEN_PIDS=""
    start_racers "$OUT_DIR/race-r$round" 1
    if workers_ready "Contention round $round" $RACER_LOGS; then
        : >"$GO"
        wait_pids_bounded 60 "$OUT_DIR/race-r$round.status" $SCEN_PIDS ||
            test_result_record FAIL "Contention round $round: a requester did not finish within 60 s"
        check_racers "Contention round $round" "$OUT_DIR/race-r$round.status" $RACER_LOGS &&
            race_ok=$((race_ok + 1))
    fi
    for pid in $SCEN_PIDS; do gpio_stop_pid "$pid"; done
    round=$((round + 1))
done
race_line="$(line_field 1 1):$(line_field 1 2)"
if [ "$race_ok" -eq "$RACE_ROUNDS" ]; then
    test_result_record PASS "$RACE_ROUNDS rounds of $RACERS concurrent requests of $race_line: exactly one won each round and the others got EBUSY while it held the line"
fi
info=$(gpio_line_info "$(line_field 1 1)" "$(line_field 1 2)" || printf 'unlisted\n')
case "$info" in
    *used=0*) ;;
    *) test_result_record FAIL "$race_line is still reported in use after the contention rounds: $info" ;;
esac

# 3. Concurrent edge watchers.
if [ "$W" -ge 2 ]; then
    rm -f "$GO" "$STOP"
    SCEN_PIDS=""
    irq_base=$(gpio_irq_count "$GPIO_TOOL_CONSUMER")
    set --
    n=1
    while [ "$n" -le "$W" ]; do
        set -- "$@" "$n"
        n=$((n + 1))
    done
    start_watchers "$OUT_DIR/watch" "$WATCH_SECONDS" "$@"
    if workers_ready "Concurrent edge watchers" $WATCH_LOGS; then
        irq_held=$(gpio_irq_count "$GPIO_TOOL_CONSUMER")
        : >"$GO"
        wait_pids_bounded $((WATCH_SECONDS + 60)) "$OUT_DIR/watch.status" $SCEN_PIDS ||
            test_result_record FAIL "Concurrent edge watchers did not finish within $((WATCH_SECONDS + 60)) s"
        irq_after=$(gpio_irq_count "$GPIO_TOOL_CONSUMER")
        if [ "$irq_held" -lt $((irq_base + W)) ]; then
            test_result_record FAIL "$W concurrent edge watchers held only $((irq_held - irq_base)) interrupts labelled $GPIO_TOOL_CONSUMER in /proc/interrupts"
        elif [ "$irq_after" -ne "$irq_base" ]; then
            test_result_record FAIL "$((irq_after - irq_base)) interrupts labelled $GPIO_TOOL_CONSUMER remain in /proc/interrupts after the edge watchers released their lines"
        elif check_watchers "Concurrent edge watchers" "$OUT_DIR/watch.status" $WATCH_LOGS; then
            ov_us=$(gpio_workers_overlap $WATCH_LOGS | awk '{ print $4 }')
            if [ "$BIAS_STIMULUS" -eq 1 ]; then
                test_result_record PASS "$W concurrent edge watchers received every edge of their own pull changes in order (overlap ${ov_us:-unavailable} us)"
            else
                test_result_record PASS "$W concurrent edge watchers held $W interrupts, saw no spurious event on their resting lines for $WATCH_SECONDS s and freed the interrupts on release (overlap ${ov_us:-unavailable} us)"
            fi
        fi
    fi
    for pid in $SCEN_PIDS; do gpio_stop_pid "$pid"; done
else
    test_result_record SKIP "Concurrent edge watchers need two safe lines, $NLINES found"
fi

# 4. Mixed: watchers on idle lines while other lines are reconfigured and a
# further line is contended, all on the pin controller with the most safe
# lines when it has three, otherwise spread over the controllers.
SEL_FILE=$LINES_FILE
mixed_n=$NLINES
if [ "$NSAME" -ge 3 ]; then
    SEL_FILE=$SAME_FILE
    mixed_n=$NSAME
fi
if [ "$mixed_n" -ge 3 ]; then
    rm -f "$GO" "$STOP"
    SCEN_PIDS=""
    watch_lines=""
    work_lines=""
    mixed_race_line="$(line_field 1 1):$(line_field 1 2)"
    n=2
    while [ "$n" -le "$mixed_n" ]; do
        if [ $((n % 2)) -eq 0 ]; then
            [ "$(printf '%s\n' "$watch_lines" | wc -w)" -lt "$WORKERS" ] && watch_lines="$watch_lines $n"
        else
            [ "$(printf '%s\n' "$work_lines" | wc -w)" -lt "$WORKERS" ] && work_lines="$work_lines $n"
        fi
        n=$((n + 1))
    done
    start_watchers "$OUT_DIR/mixed-watch" "$TIMEOUT" $watch_lines
    watch_pids=$SCEN_PIDS
    SCEN_PIDS=""
    work_logs=""
    for n in $work_lines; do
        start_cycle_worker "$OUT_DIR/mixed-w$n.log" "$n"
        work_logs="$work_logs $OUT_DIR/mixed-w$n.log"
    done
    cyc_pids=$SCEN_PIDS
    SCEN_PIDS=""
    start_racers "$OUT_DIR/mixed-race" 1
    race_pids=$SCEN_PIDS
    SCEN_PIDS="$watch_pids $cyc_pids $race_pids"
    if workers_ready "Mixed load" $WATCH_LOGS $work_logs $RACER_LOGS; then
        : >"$GO"
        wait_pids_bounded "$TIMEOUT" "$OUT_DIR/mixed-work.status" $cyc_pids $race_pids ||
            test_result_record FAIL "Mixed load: a worker did not finish within $TIMEOUT s"
        : >"$STOP"
        wait_pids_bounded 30 "$OUT_DIR/mixed-watch.status" $watch_pids ||
            test_result_record FAIL "Mixed load: an edge watcher did not stop within 30 s"
        cat "$OUT_DIR/mixed-watch.status" >>"$OUT_DIR/mixed-work.status"
        mixed_ok=1
        check_cycle_workers "Mixed load" "$OUT_DIR/mixed-work.status" $work_logs || mixed_ok=0
        check_racers "Mixed load contention" "$OUT_DIR/mixed-work.status" $RACER_LOGS || mixed_ok=0
        check_watchers "Mixed load" "$OUT_DIR/mixed-work.status" $WATCH_LOGS || mixed_ok=0
        ov=$(gpio_workers_overlap --min-percent 50 $WATCH_LOGS $work_logs)
        ov_rc=$?
        ov_us=$(printf '%s\n' "$ov" | awk '{ print $4 }')
        ov_short=$(printf '%s\n' "$ov" | awk '{ print $3 }')
        log_info "Mixed load: latest start, earliest end (ns), shortest run, overlap (us): ${ov:-unavailable}"
        if [ "$mixed_ok" -eq 1 ] && [ "$ov_rc" -eq 0 ]; then
            test_result_record PASS "Mixed load: edge watchers on$(line_names $watch_lines) saw no event while$(line_names $work_lines) were reconfigured and $mixed_race_line was contended (overlap $ov_us us of the quickest worker's $ov_short us)"
        elif [ "$mixed_ok" -eq 1 ] && [ "$ov_rc" -eq 2 ]; then
            test_result_record FAIL "Mixed load: the watchers and reconfiguration workers overlapped for only $ov_us us, less than half of the quickest worker's $ov_short us run"
        elif [ "$mixed_ok" -eq 1 ]; then
            test_result_record FAIL "Mixed load: the watchers and reconfiguration workers did not run at the same time"
        fi
    fi
    for pid in $SCEN_PIDS; do gpio_stop_pid "$pid"; done
else
    test_result_record SKIP "The mixed load scenario needs three safe lines, $NLINES found"
fi
SEL_FILE=$LINES_FILE

# Every line is free again and kept its direction, function and pull.
while read -r chip off _lvl _bias; do
    info=$(gpio_line_info "$chip" "$off" || printf 'unlisted\n')
    case "$info" in
        *used=0*) ;;
        *) test_result_record FAIL "$chip:$off is still reported in use after all workers exited: $info" ;;
    esac
done <"$LINES_FILE"
if gpio_debugfs_snapshot "$OUT_DIR/debugfs-after.txt"; then
    gpio_lines_pin_states "$LINES_FILE" "$OUT_DIR/debugfs-after.txt" >"$OUT_DIR/pins-after.txt"
    if cmp -s "$OUT_DIR/pins-before.txt" "$OUT_DIR/pins-after.txt"; then
        test_result_record PASS "All $NLINES lines are free and kept their direction, function and pull"
    else
        test_result_record FAIL "Pin state changed during the test: $(diff "$OUT_DIR/pins-before.txt" "$OUT_DIR/pins-after.txt" 2>/dev/null | grep '^[<>]' | tr '\n' ' ')"
    fi
fi
for chip in $CHIPS; do
    printf '%s %s\n' "$chip" "$(gpio_chip_driver "$chip" || printf 'unbound\n')"
done >"$OUT_DIR/drivers-after.txt"
cmp -s "$OUT_DIR/drivers-before.txt" "$OUT_DIR/drivers-after.txt" ||
    test_result_record FAIL "A gpiochip or its driver binding changed during the test: $(tr '\n' ' ' <"$OUT_DIR/drivers-after.txt")"
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if gpio_scan_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log"; then
        test_result_record FAIL "Kernel logged GPIO, pin-controller, interrupt or fault messages during the test, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    else
        test_result_record PASS "Kernel log is free of GPIO, pin-controller, interrupt and fault messages during the test"
    fi
else
    log_warn "Kernel log is unavailable, messages during the test were not checked"
fi

test_result_finish
