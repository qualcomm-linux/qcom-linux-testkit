#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate GPIO line configuration through the character device: input
# reads, active-low inversion, bias, output drive, release and edge events.
# The default target is a test-owned gpio-sim chip whose simulated pull and
# value attributes provide the external stimulus and observation. A real
# line is used only when selected with --chip and --line.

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

usage() {
    cat <<EOF
Usage: $0 [--chip gpiochipN --line OFFSET [--set-bias 0|1] [--drive-output 0|1]] [--help]

Without --chip, a test-owned gpio-sim chip is created and removed.

  --chip          Real gpiochip to use instead of gpio-sim.
  --line          Line offset on --chip. Select an unused line.
  --set-bias      1 also requests pull-up and pull-down on the real line and
                  expects it to follow them (default 0). Only use on a line
                  that is not connected to anything.
  --drive-output  1 also drives the real line as output high and low
                  (default 0). Only use on a line that is safe to drive.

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
REAL_TOUCHED=0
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
        # Without gpio-sim, use a real line whose pin a request leaves as it is.
        gpio_chip_list >"$OUT_DIR/gpiochips.txt" || : >"$OUT_DIR/gpiochips.txt"
        : >"$OUT_DIR/edge-rejected.log"
        sel=$(gpio_find_idle_input_lines 1 "$OUT_DIR/gpiochips.txt" "$OUT_DIR/edge-rejected.log") ||
            test_result_finish SKIP "$GPIO_REASON; no interrupt-capable gpiochip has an unused GPIO-function input resting at its pull level in pin-controller debugfs whose interrupt is free for edge detection (see $OUT_DIR/edge-rejected.log)"
        CHIP=${sel%% *}
        LINE=${sel#* }
        while IFS= read -r rej; do
            log_info "Skipped candidate $rej"
        done <"$OUT_DIR/edge-rejected.log"
        log_info "$GPIO_REASON, using the idle input line $CHIP:$LINE"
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
    got=$(gpio_get "$CHIP" "$IN_LINE" 0 || printf 'error\n')
    inv=$(gpio_get "$CHIP" "$IN_LINE" 1 || printf 'error\n')
    case "$got:$inv" in
        0:1|1:0) test_result_record PASS "Input requests were accepted and active-low inverts the read value ($got, active-low $inv)" ;;
        *) test_result_record FAIL "Input read value=$got active-low value=$inv are not a valid inverted pair" ;;
    esac
fi

# Bias applied through the line request.
if [ "$GPIO_TOOL_API" = v1-nobias ]; then
    test_result_record SKIP "Installed libgpiod tools cannot request bias, install libgpiod 1.5 or later, or remove them to use the bundled character-device client"
elif [ "$SIM" -eq 0 ] && [ "$SET_BIAS" -ne 1 ]; then
    log_info "Bias requests on real line $CHIP:$LINE are disabled, pass --set-bias 1 on an unconnected line to validate them"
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
else
    log_info "Output drive on real line $CHIP:$OUT_LINE is disabled, pass --drive-output 1 to validate it"
fi

# Edge detection and event delivery.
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
    irq_seen=$(grep -c "$GPIO_TOOL_CONSUMER" /proc/interrupts 2>/dev/null || true)
    gpio_stop_pid "$GPIO_MON_PID"
    GPIO_MON_PID=""
    test_result_record PASS "Edge detection request on $CHIP:$EV_LINE was accepted (interrupt entries labelled $GPIO_TOOL_CONSUMER: ${irq_seen:-0})"
    test_result_record SKIP "Edge event delivery on a real line needs an external stimulus and was not checked"
fi

test_result_finish
