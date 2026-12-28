#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate GPIO line configuration through the character device: input
# reads, active-low inversion, bias, output drive, release and edge events.
# The default target is a test-owned gpio-sim chip whose simulated pull and
# value attributes provide the external stimulus and observation. Without
# gpio-sim, an unused line that the board leaves unconnected is selected
# automatically and only reconfigured at its resting level, or a real line is
# selected with --chip and --line.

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

TESTNAME="GPIO_Line_Config_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CHIP=""
LINE=""
DRIVE_OUTPUT=0
SET_BIAS=0
ALLOW_BOARD_LINES=0

usage() {
    cat <<EOF
Usage: $0 [--chip gpiochipN --line OFFSET [--set-bias 0|1] [--drive-output 0|1]
          [--allow-board-lines 0|1]] [--help]

Without --chip, a test-owned gpio-sim chip is created and removed.

  --chip          Real gpiochip to use instead of gpio-sim.
  --line          Line offset on --chip. Select an unused line.
  --set-bias      1 also requests pull-up and pull-down on the real line and
                  expects it to follow them (default 0). Only use on a line
                  that is not connected to anything.
  --drive-output  1 also drives the real line as output high and low
                  (default 0). Only use on a line that is safe to drive.
                  --set-bias 1 and --drive-output 1 are refused, with a SKIP,
                  on a line that the board DT or a device uses.
  --allow-board-lines
                  1 runs --set-bias 1 and --drive-output 1 even on a line that
                  the board DT or a device uses (default 0). Unsafe: only use
                  it when you know that the connected device tolerates it.

On a real line the initial direction, level and pull are read from the
pin-controller debugfs and restored when the test exits.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --chip)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--chip needs a value"
            CHIP=$2
            shift 2
            ;;
        --line)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--line needs a value"
            LINE=$2
            shift 2
            ;;
        --drive-output)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--drive-output needs a value"
            DRIVE_OUTPUT=$2
            shift 2
            ;;
        --set-bias)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--set-bias needs a value"
            SET_BIAS=$2
            shift 2
            ;;
        --allow-board-lines)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--allow-board-lines needs a value"
            ALLOW_BOARD_LINES=$2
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
case "$CHIP" in
    ''|gpiochip[0-9]*) ;;
    *) test_result_finish FAIL "--chip must name a gpiochipN device, got '$CHIP'" ;;
esac
if [ -n "$CHIP" ] || [ -n "$LINE" ]; then
    if [ -z "$CHIP" ] || [ -z "$LINE" ]; then
        test_result_finish FAIL "--chip and --line must be given together"
    fi
    case "$LINE" in
        ''|*[!0-9]*) test_result_finish FAIL "--line must be a line offset, got '$LINE'" ;;
    esac
fi
case "$DRIVE_OUTPUT" in
    0|1) ;;
    *) test_result_finish FAIL "--drive-output must be 0 or 1, got '$DRIVE_OUTPUT'" ;;
esac
case "$SET_BIAS" in
    0|1) ;;
    *) test_result_finish FAIL "--set-bias must be 0 or 1, got '$SET_BIAS'" ;;
esac
case "$ALLOW_BOARD_LINES" in
    0|1) ;;
    *) test_result_finish FAIL "--allow-board-lines must be 0 or 1, got '$ALLOW_BOARD_LINES'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr grep cat sleep kill; then
    test_result_finish SKIP "Image-provided utilities for GPIO line validation are unavailable (awk sed tr grep cat sleep kill)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
gpio_tool_probe || test_result_finish SKIP "$GPIO_REASON"
log_info "GPIO line request adapter: $GPIO_TOOL_API"

GPIO_HOLD_PID=""
GPIO_MON_PID=""
GPIO_CDEV_PID=""
REAL_TOUCHED=0
AUTO=0
INIT_STATE=""
INIT_PULL=""

# restore_real_line
# Return a real line to the pull, direction and level read before the test.
# The pin controller keeps the last configuration after a request is
# released, so the original pull is requested through an input request and,
# for an output, the original level through an output request. Returns 1 when
# the resulting state differs from the initial one.
restore_real_line() {
    [ "$REAL_TOUCHED" -eq 1 ] || return 0
    REAL_TOUCHED=0
    rrl_bias=""
    case "$INIT_PULL" in
        pull-up|pull-down|disabled)
            [ "$GPIO_TOOL_API" = v1-nobias ] || rrl_bias=$INIT_PULL
            ;;
    esac
    gpio_get "$CHIP" "$LINE" 0 "$rrl_bias" >/dev/null 2>&1 || true
    case "$INIT_STATE" in
        "out high"|"out low")
            rrl_val=0
            [ "$INIT_STATE" = "out high" ] && rrl_val=1
            gpio_hold_output "$CHIP" "$LINE" "$rrl_val" 0 "$OUT_DIR/restore.log" || true
            gpio_stop_pid "$GPIO_HOLD_PID"
            GPIO_HOLD_PID=""
            ;;
    esac
    if [ -z "$INIT_PULL" ]; then
        # Pin state was unreadable; the line was an input and only input
        # requests were made, so only the direction can be confirmed.
        rrl_info=$(gpio_line_info "$CHIP" "$LINE" || true)
        log_info "[$CHIP:$LINE] after test: $rrl_info"
        [ "$(gpio_line_info_field "$rrl_info" direction)" = input ]
        return
    fi
    rrl_state=$(gpio_debugfs_line_state "$CHIP" "$LINE" || printf 'unavailable\n')
    rrl_pull=$(gpio_debugfs_line_pull "$CHIP" "$LINE" || printf 'unavailable\n')
    log_info "[$CHIP:$LINE] restored: $rrl_state $rrl_pull (initial: $INIT_STATE $INIT_PULL)"
    [ "$rrl_pull" = "$INIT_PULL" ] || return 1
    case "$INIT_STATE" in
        in\ *) [ "${rrl_state%% *}" = in ] ;;
        *) [ "$rrl_state" = "$INIT_STATE" ] ;;
    esac
}

# cleanup
# Stop test-owned line requests, restore a real line and remove the
# gpio-sim chip.
cleanup() {
    cl_failed=0
    gpio_stop_pid "$GPIO_HOLD_PID"
    GPIO_HOLD_PID=""
    gpio_stop_pid "$GPIO_MON_PID"
    GPIO_MON_PID=""
    # A bounded client still running when the run is interrupted.
    bounded_timeout_cancel || true
    gpio_stop_pid "$GPIO_CDEV_PID"
    GPIO_CDEV_PID=""
    if ! restore_real_line; then
        log_fail "Line $LINE of $CHIP was not restored to its initial state '$INIT_STATE${INIT_PULL:+ $INIT_PULL}', see $OUT_DIR"
        cl_failed=1
    fi
    gpio_sim_remove || cl_failed=1
    if [ "$cl_failed" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "GPIO line validation interrupted"' HUP INT TERM

SIM=0
sim_rc=0
if [ -z "$CHIP" ]; then
    gpio_sim_create "testkit-gpio-$$" 8
    sim_rc=$?
    case "$sim_rc" in
        0|2) ;;
        *) test_result_finish FAIL "$GPIO_REASON" ;;
    esac
fi
if [ -z "$CHIP" ] && [ "$sim_rc" -eq 0 ]; then
    SIM=1
    CHIP=$GPIO_SIM_CHIP
    IN_LINE=0
    OUT_LINE=1
    EV_LINE=2
    log_info "Created test-owned gpio-sim chip $CHIP ($GPIO_SIM_DEV)"
else
    if [ -z "$CHIP" ]; then
        # Without gpio-sim, use a real line whose pin a request leaves as it
        # is and that the board does not use (gpio_find_safe_lines).
        AUTO=1
        sim_reason=$GPIO_REASON
        gpio_chip_list >"$OUT_DIR/gpiochips.txt" || : >"$OUT_DIR/gpiochips.txt"
        : >"$OUT_DIR/selection.log"
        gpio_find_safe_lines 1 "$OUT_DIR/gpiochips.txt" "$OUT_DIR/selection.log" >"$OUT_DIR/safe-lines.txt" || true
        while IFS= read -r l; do log_info "[selection] $l"; done <"$OUT_DIR/selection.log"
        awk 'NR == 1' "$OUT_DIR/safe-lines.txt" >"$OUT_DIR/lines.txt"
        [ -s "$OUT_DIR/lines.txt" ] ||
            test_result_finish SKIP "$sim_reason; no interrupt-capable gpiochip has an unused GPIO-function input that rests at its pull level, that the board leaves unconnected and whose interrupt is free, see $OUT_DIR/selection.log"
        read -r CHIP LINE LEVEL BIAS <"$OUT_DIR/lines.txt"
        log_info "$sim_reason, using the unconnected input line $CHIP:$LINE (rests at $LEVEL, bias ${BIAS})"
        gpio_lines_pin_states "$OUT_DIR/lines.txt" >"$OUT_DIR/pins-before.txt"
        for opt in set-bias drive-output; do
            if { [ "$opt" = set-bias ] && [ "$SET_BIAS" -eq 1 ]; } ||
               { [ "$opt" = drive-output ] && [ "$DRIVE_OUTPUT" -eq 1 ]; }; then
                test_result_record SKIP "--$opt changes the pin, so it runs on gpio-sim or on an unconnected line given with --chip and --line, not on the automatically selected $CHIP:$LINE"
            fi
        done
        SET_BIAS=0
        DRIVE_OUTPUT=0
    fi
    [ -c "/dev/$CHIP" ] || test_result_finish FAIL "Selected chip /dev/$CHIP does not exist"
    if [ "$SET_BIAS" -eq 1 ] || [ "$DRIVE_OUTPUT" -eq 1 ]; then
        # Bias requests and output drive change the pin, refuse them on a
        # line that the board DT or a device uses unless explicitly allowed.
        gpio_line_board_use "$CHIP" "$LINE" "$OUT_DIR/board-use.txt"
        rc=$?
        use=$(tr '\n' ' ' <"$OUT_DIR/board-use.txt")
        case $rc in
            0)
                [ "$ALLOW_BOARD_LINES" -eq 1 ] ||
                    test_result_finish SKIP "--set-bias and --drive-output change the pin of $CHIP:$LINE, which the board uses (${use% }); select a line that no DT node, pin state, gpio-hog, line name or device claims, or pass --allow-board-lines 1 if the connected device tolerates it"
                log_warn "[$CHIP:$LINE] the board uses this line (${use% }), bias and output requests run on it as --allow-board-lines 1 allows"
                ;;
            2)
                [ "$ALLOW_BOARD_LINES" -eq 1 ] ||
                    test_result_finish SKIP "--set-bias and --drive-output need proof that the board does not use $CHIP:$LINE, but $GPIO_REASON; python3 for the bundled client is required, or pass --allow-board-lines 1"
                log_warn "[$CHIP:$LINE] the board use of this line cannot be determined ($GPIO_REASON), bias and output requests run on it as --allow-board-lines 1 allows"
                ;;
            *)
                log_info "[$CHIP:$LINE] no DT reference, pin state, gpio-hog, line name or pinmux claim names this line"
                ;;
        esac
    fi
    IN_LINE=$LINE
    OUT_LINE=$LINE
    EV_LINE=$LINE
fi

info=$(gpio_line_info "$CHIP" "$IN_LINE") ||
    test_result_finish FAIL "gpioinfo does not list line $IN_LINE of $CHIP"
log_info "[$CHIP:$IN_LINE] initial: $info"
case "$info" in
    *used=1*)
        test_result_finish FAIL "Line $IN_LINE of $CHIP is in use or reserved ($(gpio_line_info_field "$info" consumer)), select an unused line"
        ;;
esac

if [ "$SIM" -eq 0 ]; then
    # Every request below reconfigures the pin, so its initial state must be
    # known to restore it. A line that is already an input is safe for plain
    # input requests even when the pin state cannot be read.
    INIT_STATE=$(gpio_debugfs_line_state "$CHIP" "$LINE" || true)
    INIT_PULL=$(gpio_debugfs_line_pull "$CHIP" "$LINE" || true)
    log_info "[$CHIP:$LINE] initial pin state: ${INIT_STATE:-unreadable} ${INIT_PULL:-unreadable}"
    if [ -z "$INIT_STATE" ] || [ -z "$INIT_PULL" ]; then
        if [ "$(gpio_line_info_field "$info" direction)" != input ]; then
            test_result_finish SKIP "Line $LINE of $CHIP is not an input and its pin state cannot be read from debugfs to restore it, select an input line or mount debugfs"
        fi
        if [ "$SET_BIAS" -eq 1 ] || [ "$DRIVE_OUTPUT" -eq 1 ]; then
            test_result_finish SKIP "--set-bias and --drive-output need the pin-controller debugfs state of $CHIP:$LINE to restore it, mount debugfs or select a pinctrl-msm line"
        fi
        INIT_STATE="in unknown"
        INIT_PULL=""
    fi
    REAL_TOUCHED=1
fi

# Input level and active-low inversion.
if [ "$SIM" -eq 1 ]; then
    for pull in pull-up pull-down; do
        level=0
        [ "$pull" = "pull-up" ] && level=1
        gpio_sim_set_pull "$IN_LINE" "$pull" || test_result_record FAIL "Cannot set simulated $pull on line $IN_LINE"
        got=$(gpio_get "$CHIP" "$IN_LINE" 0 || printf 'error\n')
        inv=$(gpio_get "$CHIP" "$IN_LINE" 1 || printf 'error\n')
        if [ "$got" = "$level" ] && [ "$inv" = "$((1 - level))" ]; then
            test_result_record PASS "Input follows external $pull: value=$got active-low value=$inv"
        else
            test_result_record FAIL "Input with external $pull read value=$got active-low value=$inv, expected $level and $((1 - level))"
        fi
    done
else
    # gpiolib inverts active-low reads in software, so an inverted pair alone
    # proves nothing about the pin. The plain read must equal the level the
    # pin controller reports from its own input register (in_bit on
    # pinctrl-msm, RT_STS on pinctrl-spmi-gpio).
    pin_now=$(gpio_debugfs_line_state "$CHIP" "$IN_LINE" || true)
    got=$(gpio_get "$CHIP" "$IN_LINE" 0 || printf 'error\n')
    inv=$(gpio_get "$CHIP" "$IN_LINE" 1 || printf 'error\n')
    case "$pin_now" in
        "in high") expect=1 ;;
        "in low") expect=0 ;;
        *) expect="" ;;
    esac
    if [ -n "$expect" ]; then
        if [ "$got" = "$expect" ] && [ "$inv" = "$((1 - expect))" ]; then
            test_result_record PASS "Input reads the level the pin controller reports ('$pin_now' -> $got), active-low reads $inv"
        else
            test_result_record FAIL "Input read value=$got active-low value=$inv, but the pin controller reports '$pin_now', expected $expect and $((1 - expect))"
        fi
    else
        case "$got:$inv" in
            0:1|1:0) test_result_record SKIP "Input requests were accepted (value $got, active-low $inv), but pin-controller debugfs does not show the input level of $CHIP:$IN_LINE ('${pin_now:-unreadable}') to confirm the value" ;;
            *) test_result_record FAIL "Input read value=$got active-low value=$inv are not a valid inverted pair" ;;
        esac
    fi
fi

# Bias applied through the line request.
if [ "$GPIO_TOOL_API" = v1-nobias ]; then
    test_result_record SKIP "Installed libgpiod tools cannot request bias, install libgpiod 1.5 or later, or remove them to use the bundled character-device client"
elif [ "$AUTO" -eq 1 ]; then
    # On the automatically selected line every request keeps the resting
    # level: the bias that holds it, active-low and both-edge detection, each
    # read back, then release (gpio_cdev cycle without --drive-output).
    spec="$CHIP:$LINE:$LEVEL:$BIAS"
    LOG_MARK=$(kernel_log_mark || printf '0\n')
    gpio_cdev_bounded 60 "$OUT_DIR/cycle.log" cycle "$spec" -n 1
    rc=$?
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 125 ]; then
        # A request, reconfiguration or release blocked in the kernel. Later
        # requests of the line, including the restore, could block the same
        # way, so only the kernel log is read before the result is published.
        REAL_TOUCHED=0
        test_result_record FAIL "Resting-level reconfiguration of $spec did not finish within 60 s (exit $rc, a request, reconfiguration or release blocked): $(tail -n 1 "$OUT_DIR/cycle.log")"
        gpio_log_hang_kernel_faults "$LOG_MARK" "$OUT_DIR" run || true
        test_result_finish
    elif [ "$rc" -eq 0 ] && grep -q '^cycle 1 ok$' "$OUT_DIR/cycle.log"; then
        if [ "$BIAS" = - ]; then
            test_result_record PASS "Resting-level reconfiguration of $CHIP:$LINE: input reads $LEVEL, active-low reads $((1 - LEVEL)), both-edge detection queues no event and reads $LEVEL, the line is free after release"
            test_result_record SKIP "$CHIP:$LINE rests on a PMIC pull-up current that a bias request would change, so no bias request was made"
        else
            test_result_record PASS "Resting-level reconfiguration of $CHIP:$LINE: input and $BIAS bias read $LEVEL, active-low reads $((1 - LEVEL)), both-edge detection queues no event and reads $LEVEL, the line is free after release"
        fi
    else
        test_result_record FAIL "Resting-level reconfiguration of $spec failed (exit $rc): $(grep -E 'FAIL|^gpio_cdev:|Error' "$OUT_DIR/cycle.log" | head -n 1)"
    fi
    log_info "Requests of the opposite bias change the pin, they run with --chip, --line and --set-bias 1 on an unconnected line"
elif [ "$SIM" -eq 0 ] && [ "$SET_BIAS" -ne 1 ]; then
    test_result_record SKIP "Bias requests on real line $CHIP:$LINE were not run, pass --set-bias 1 on an unconnected line to validate them"
elif [ "$SIM" -eq 0 ] && [ "$INIT_PULL" = keeper ]; then
    test_result_record SKIP "Line $CHIP:$LINE uses a keeper, which a line request cannot restore after bias requests, select another line"
else
    [ "$SIM" -eq 1 ] && gpio_sim_set_pull "$IN_LINE" pull-down
    up=$(gpio_get "$CHIP" "$IN_LINE" 0 pull-up || printf 'error\n')
    [ "$SIM" -eq 1 ] && gpio_sim_set_pull "$IN_LINE" pull-up
    down=$(gpio_get "$CHIP" "$IN_LINE" 0 pull-down || printf 'error\n')
    if [ "$up" = 1 ] && [ "$down" = 0 ]; then
        test_result_record PASS "Requested bias is applied: pull-up reads 1, pull-down reads 0"
    else
        test_result_record FAIL "Requested bias not applied: pull-up read $up, pull-down read $down (a connected line can also cause this)"
    fi
fi

# Output drive, observed through gpio-sim value or pin-controller debugfs.
if [ "$SIM" -eq 1 ] || [ "$DRIVE_OUTPUT" -eq 1 ]; then
    for spec in "1 0 1" "0 0 0" "1 1 0"; do
        # shellcheck disable=SC2086 # spec holds three single-word fields.
        set -- $spec
        val=$1
        al=$2
        expect=$3
        if ! gpio_hold_output "$CHIP" "$OUT_LINE" "$val" "$al" "$OUT_DIR/gpioset-$val-$al.log"; then
            test_result_record FAIL "Requesting line $OUT_LINE as output $val (active-low=$al) failed: $(tail -n 1 "$OUT_DIR/gpioset-$val-$al.log" 2>/dev/null)"
            gpio_stop_pid "$GPIO_HOLD_PID"
            GPIO_HOLD_PID=""
            continue
        fi
        if [ "$SIM" -eq 1 ]; then
            seen=$(gpio_sim_value "$OUT_LINE" || printf 'unreadable\n')
        else
            state=$(gpio_debugfs_line_state "$CHIP" "$OUT_LINE" || printf 'unavailable\n')
            case "$state" in
                "out high") seen=1 ;;
                "out low") seen=0 ;;
                *) seen="debugfs:$state" ;;
            esac
        fi
        gpio_stop_pid "$GPIO_HOLD_PID"
        GPIO_HOLD_PID=""
        case "$seen" in
            debugfs:unavailable)
                test_result_record SKIP "Output $val (active-low=$al) was requested, but pin-controller debugfs is unreadable to confirm the driven level"
                ;;
            "$expect")
                test_result_record PASS "Output value $val with active-low=$al drives physical level $expect"
                ;;
            *)
                test_result_record FAIL "Output value $val with active-low=$al gave physical level '$seen', expected $expect"
                ;;
        esac
    done
    rel=$(gpio_line_info "$CHIP" "$OUT_LINE" || printf 'unlisted\n')
    case "$rel" in
        *used=0*) test_result_record PASS "Line $OUT_LINE is free again after the output request was released" ;;
        *) test_result_record FAIL "Line $OUT_LINE is still reported in use after release: $rel" ;;
    esac
elif [ "$AUTO" -eq 1 ]; then
    test_result_record SKIP "Output drive is opt-in and is not run on the automatically selected $CHIP:$OUT_LINE, pass --chip, --line and --drive-output 1 for a line that is safe to drive"
else
    test_result_record SKIP "Output drive on real line $CHIP:$OUT_LINE was not run, pass --drive-output 1 for a line that is safe to drive"
fi

# Edge detection and event delivery.
irq_base=$(gpio_irq_count "$GPIO_TOOL_CONSUMER")
if ! gpio_monitor_start "$CHIP" "$EV_LINE" 2 "$OUT_DIR/gpiomon.log"; then
    owner=$(gpio_irq_conflict_owner "$OUT_DIR/gpiomon.log")
    test_result_record FAIL "Edge detection request on $CHIP:$EV_LINE failed: $(tail -n 1 "$OUT_DIR/gpiomon.log" 2>/dev/null)${owner:+, its interrupt is already requested by $owner, select a line whose interrupt no driver uses}"
elif [ "$SIM" -eq 1 ]; then
    gpio_sim_set_pull "$EV_LINE" pull-down
    sleep 0.2 2>/dev/null || sleep 1
    gpio_sim_set_pull "$EV_LINE" pull-up
    sleep 0.2 2>/dev/null || sleep 1
    gpio_sim_set_pull "$EV_LINE" pull-down
    i=0
    while kill -0 "$GPIO_MON_PID" 2>/dev/null && [ "$i" -lt 50 ]; do
        sleep 0.1 2>/dev/null || sleep 1
        i=$((i + 1))
    done
    gpio_stop_pid "$GPIO_MON_PID"
    GPIO_MON_PID=""
    events=$(gpio_count_events "$OUT_DIR/gpiomon.log")
    first=$(grep -Eio 'rising|falling' "$OUT_DIR/gpiomon.log" | head -n 1 | tr '[:upper:]' '[:lower:]')
    if [ "$events" -eq 2 ] && [ "$first" = rising ]; then
        test_result_record PASS "Edge events delivered in order: rising then falling"
    else
        test_result_record FAIL "Expected a rising then a falling edge event, got $events events (first: ${first:-none}), see $OUT_DIR/gpiomon.log"
    fi
else
    # The edge request must request the line's interrupt under the request
    # consumer label (gpiolib-cdev edge_detector_setup) and free it on
    # release. A line resting at its pull must deliver no event meanwhile.
    sleep 1
    irq_held=$(gpio_irq_count "$GPIO_TOOL_CONSUMER")
    gpio_stop_pid "$GPIO_MON_PID"
    GPIO_MON_PID=""
    irq_after=$(gpio_irq_count "$GPIO_TOOL_CONSUMER")
    events=$(gpio_count_events "$OUT_DIR/gpiomon.log")
    log_info "[$CHIP:$EV_LINE] /proc/interrupts entries labelled $GPIO_TOOL_CONSUMER: before $irq_base, held $irq_held, released $irq_after; edge events in 1 s: $events"
    if [ "$irq_held" -le "$irq_base" ]; then
        test_result_record FAIL "Edge detection request on $CHIP:$EV_LINE was accepted but requested no interrupt labelled $GPIO_TOOL_CONSUMER in /proc/interrupts ($irq_base before, $irq_held while held)"
    elif [ "$irq_after" -ne "$irq_base" ]; then
        test_result_record FAIL "The interrupt of the edge request on $CHIP:$EV_LINE was not freed on release ($irq_base before, $irq_after after)"
    elif [ "$AUTO" -eq 1 ] && [ "$events" -ne 0 ]; then
        test_result_record FAIL "Edge detection on $CHIP:$EV_LINE, which rests at its pull, delivered $events events in 1 s, see $OUT_DIR/gpiomon.log"
    else
        test_result_record PASS "Edge detection request on $CHIP:$EV_LINE requested its interrupt ($((irq_held - irq_base)) labelled $GPIO_TOOL_CONSUMER while held), freed it on release and delivered $events events in 1 s"
    fi
    test_result_record SKIP "Edge event delivery on a real line needs an external stimulus and was not checked"
fi

if [ "$AUTO" -eq 1 ] && gpio_debugfs_snapshot "$OUT_DIR/debugfs-after.txt"; then
    gpio_lines_pin_states "$OUT_DIR/lines.txt" "$OUT_DIR/debugfs-after.txt" >"$OUT_DIR/pins-after.txt"
    pins_before=$(cat "$OUT_DIR/pins-before.txt")
    pins_after=$(cat "$OUT_DIR/pins-after.txt")
    if [ "$pins_after" = "$pins_before" ]; then
        test_result_record PASS "$CHIP:$LINE kept its direction, function and pull ($pins_after)"
    else
        test_result_record FAIL "$CHIP:$LINE pin state changed from '$pins_before' to '$pins_after'"
    fi
fi

test_result_finish
