#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate GPIO line ownership through the character device: a held line
# rejects a second requester and reports its consumer, separate lines are
# held concurrently by separate processes, a released line can be requested
# again, and a kernel-owned line rejects user space. Holders request lines as
# inputs with edge detection, so no line is driven.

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

TESTNAME="GPIO_Line_Exclusive_Request_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CHIP=""
LINES=""

usage() {
    cat <<EOF
Usage: $0 [--chip gpiochipN --lines A,B] [--help]

Without --chip, a test-owned gpio-sim chip (with a kernel-hogged line) is
created and removed. With --chip, two unused real lines are requested as
inputs only.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --chip)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--chip needs a value"
            CHIP=$2
            shift 2
            ;;
        --lines)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--lines needs a value"
            LINES=$2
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
LINE_A=""
LINE_B=""
if [ -n "$CHIP" ] || [ -n "$LINES" ]; then
    case "$CHIP" in
        gpiochip[0-9]*) ;;
        *) test_result_finish FAIL "--chip must name a gpiochipN device, got '$CHIP'" ;;
    esac
    LINE_A=${LINES%%,*}
    LINE_B=${LINES#*,}
    case "$LINE_A:$LINE_B" in
        *[!0-9:]*|:*|*:) test_result_finish FAIL "--lines must be two offsets A,B, got '$LINES'" ;;
    esac
    [ "$LINE_A" != "$LINE_B" ] || test_result_finish FAIL "--lines needs two different offsets, got '$LINES'"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr grep cat sleep kill; then
    test_result_finish SKIP "Image-provided utilities for GPIO request validation are unavailable (awk sed tr grep cat sleep kill)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
gpio_tool_probe || test_result_finish SKIP "$GPIO_REASON"
log_info "GPIO line request adapter: $GPIO_TOOL_API"

HOLD_A=""
HOLD_B=""
# cleanup
# Stop test-owned holders and remove the gpio-sim chip.
cleanup() {
    gpio_stop_pid "$HOLD_A"
    HOLD_A=""
    gpio_stop_pid "$HOLD_B"
    HOLD_B=""
    if ! gpio_sim_remove; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "GPIO request validation interrupted"' HUP INT TERM

SIM=0
PIN_BEFORE=""
HOG_LINE=""
HOG_NAME="testkit-hog"
sim_rc=0
if [ -z "$CHIP" ]; then
    gpio_sim_create "testkit-gpio-excl-$$" 8 3 "$HOG_NAME"
    sim_rc=$?
    case "$sim_rc" in
        0|2) ;;
        *) test_result_finish FAIL "$GPIO_REASON" ;;
    esac
fi
if [ -z "$CHIP" ] && [ "$sim_rc" -eq 2 ]; then
    # Without gpio-sim, hold two real lines of one chip whose pins a request
    # leaves as they are and that the board does not use.
    sim_reason=$GPIO_REASON
    gpio_chip_list >"$OUT_DIR/gpiochips.txt" || : >"$OUT_DIR/gpiochips.txt"
    : >"$OUT_DIR/selection.log"
    gpio_find_safe_lines 2 "$OUT_DIR/gpiochips.txt" "$OUT_DIR/selection.log" >"$OUT_DIR/safe-lines.txt" || true
    while IFS= read -r l; do log_info "[selection] $l"; done <"$OUT_DIR/selection.log"
    gpio_lines_same_chip "$OUT_DIR/safe-lines.txt" 2 >"$OUT_DIR/lines.txt" || : >"$OUT_DIR/lines.txt"
    [ "$(awk 'END { print NR }' "$OUT_DIR/lines.txt")" -eq 2 ] ||
        test_result_finish SKIP "$sim_reason; no interrupt-capable gpiochip has two unused GPIO-function inputs that rest at their pull level, that the board leaves unconnected and whose interrupt is free, see $OUT_DIR/selection.log"
    CHIP=$(awk 'NR == 1 { print $1 }' "$OUT_DIR/lines.txt")
    LINE_A=$(awk 'NR == 1 { print $2 }' "$OUT_DIR/lines.txt")
    LINE_B=$(awk 'NR == 2 { print $2 }' "$OUT_DIR/lines.txt")
    log_info "$sim_reason, using the unconnected input lines $CHIP:$LINE_A and $CHIP:$LINE_B"
    PIN_BEFORE=$(gpio_lines_pin_states "$OUT_DIR/lines.txt" | tr '\n' ' ')
elif [ -z "$CHIP" ]; then
    SIM=1
    CHIP=$GPIO_SIM_CHIP
    LINE_A=0
    LINE_B=1
    HOG_LINE=3
    log_info "Created test-owned gpio-sim chip $CHIP ($GPIO_SIM_DEV) with line $HOG_LINE hogged by $HOG_NAME"
else
    [ -c "/dev/$CHIP" ] || test_result_finish FAIL "Selected chip /dev/$CHIP does not exist"
fi

for off in "$LINE_A" "$LINE_B"; do
    info=$(gpio_line_info "$CHIP" "$off") ||
        test_result_finish FAIL "gpioinfo does not list line $off of $CHIP"
    case "$info" in
        *used=1*) test_result_finish FAIL "Line $off of $CHIP is already in use ($(gpio_line_info_field "$info" consumer)), select unused lines" ;;
    esac
done

# On gpio-sim, holders are edge-detection requests (gpiomon or the bundled
# client), so an edge can be routed to them. On a real line they are plain
# input requests where the adapter allows it, see gpio_hold_input, so line
# ownership does not depend on the line's interrupt. gpiomon block-buffers
# its output to a file
# and writes it only on exit, so on gpio-sim each holder exits after its first
# event: the event isolation check counts events from exited holders only. A
# real line keeps a large limit so that a stray edge cannot end a holder.
HOLD_EVENTS=1000000
[ "$SIM" -eq 1 ] && HOLD_EVENTS=1

# hold_line <offset> <log-file>
# Start this suite's holder for a line, its pid in HOLD_PID. Returns 1 when
# the request failed.
hold_line() {
    if [ "$SIM" -eq 1 ]; then
        gpio_monitor_start "$CHIP" "$1" "$HOLD_EVENTS" "$2"
        hl_rc=$?
        HOLD_PID=$GPIO_MON_PID
    else
        gpio_hold_input "$CHIP" "$1" "$2"
        hl_rc=$?
        HOLD_PID=$GPIO_HOLD_PID
    fi
    return "$hl_rc"
}

# First holder on line A.
hold_line "$LINE_A" "$OUT_DIR/holder-a.log"
hl_a=$?
HOLD_A=$HOLD_PID
if [ "$hl_a" -ne 0 ]; then
    test_result_finish FAIL "Cannot request line $LINE_A of $CHIP: $(tail -n 1 "$OUT_DIR/holder-a.log" 2>/dev/null)"
fi
info_a=$(gpio_line_info "$CHIP" "$LINE_A" || true)
consumer_a=$(gpio_line_info_field "$info_a" consumer)
if [ -n "$consumer_a" ] && [ "$consumer_a" != "-" ]; then
    test_result_record PASS "Held line $LINE_A is reported in use by consumer $consumer_a"
else
    test_result_record FAIL "Held line $LINE_A line info does not name its consumer: $info_a"
fi

# Second requester on the held line must be refused with EBUSY, which
# gpiod_request_commit returns when the line is already requested. Another
# error is a client, adapter or driver failure, not exclusivity.
if second=$(gpio_get "$CHIP" "$LINE_A" 0 2>&1); then
    test_result_record FAIL "A second request of held line $LINE_A succeeded (read $second), line ownership is not exclusive"
else
    case "$second" in
        *EBUSY*|*[Bb]usy*)
            test_result_record PASS "A second request of held line $LINE_A was refused as busy"
            ;;
        *)
            test_result_record FAIL "A second request of held line $LINE_A failed without EBUSY: ${second:-no error message}"
            ;;
    esac
fi
if ! kill -0 "$HOLD_A" 2>/dev/null; then
    test_result_record FAIL "The first holder of line $LINE_A exited after the refused second request"
fi

# A different line is held concurrently by another process.
hold_line "$LINE_B" "$OUT_DIR/holder-b.log"
hl_b=$?
HOLD_B=$HOLD_PID
if [ "$hl_b" -eq 0 ]; then
    info_b=$(gpio_line_info "$CHIP" "$LINE_B" || true)
    case "$info_b" in
        *used=1*) test_result_record PASS "Line $LINE_B is held by a second process while line $LINE_A stays held" ;;
        *) test_result_record FAIL "Line $LINE_B request is running but line info reports: $info_b" ;;
    esac
    if [ "$SIM" -eq 1 ]; then
        gpio_sim_set_pull "$LINE_B" pull-up
        # Holder B exits after its event; wait up to 5 s, then allow holder A
        # the same delivery time before checking that it is still waiting.
        i=0
        while kill -0 "$HOLD_B" 2>/dev/null && [ "$i" -lt 50 ]; do
            sleep 0.1 2>/dev/null || sleep 1
            i=$((i + 1))
        done
        b_done=1
        kill -0 "$HOLD_B" 2>/dev/null && b_done=0
        gpio_stop_pid "$HOLD_B"
        HOLD_B=""
        sleep 0.3 2>/dev/null || sleep 1
        a_alive=0
        kill -0 "$HOLD_A" 2>/dev/null && a_alive=1
        ev_a=$(gpio_count_events "$OUT_DIR/holder-a.log")
        ev_b=$(gpio_count_events "$OUT_DIR/holder-b.log")
        if [ "$b_done" -eq 1 ] && [ "$ev_b" -ge 1 ] && [ "$a_alive" -eq 1 ] && [ "$ev_a" -eq 0 ]; then
            test_result_record PASS "An edge on line $LINE_B reached only its own requester (events A=$ev_a B=$ev_b)"
        else
            test_result_record FAIL "An edge on line $LINE_B gave events A=$ev_a B=$ev_b (holder B exited=$b_done, holder A waiting=$a_alive), expected only B"
        fi
    fi
else
    test_result_record FAIL "Cannot request line $LINE_B while line $LINE_A is held: $(tail -n 1 "$OUT_DIR/holder-b.log" 2>/dev/null)"
fi

# Release and re-request.
gpio_stop_pid "$HOLD_A"
HOLD_A=""
info_a=$(gpio_line_info "$CHIP" "$LINE_A" || true)
case "$info_a" in
    *used=0*)
        if again=$(gpio_get "$CHIP" "$LINE_A" 0); then
            test_result_record PASS "Released line $LINE_A is free and can be requested again (read $again)"
        else
            test_result_record FAIL "Released line $LINE_A is reported free but a new request failed"
        fi
        ;;
    *)
        test_result_record FAIL "Line $LINE_A still reported in use after its holder exited: $info_a"
        ;;
esac
gpio_stop_pid "$HOLD_B"
HOLD_B=""
if [ -n "$PIN_BEFORE" ]; then
    # Direction, function and pull, without the input level.
    pin_after=$(gpio_lines_pin_states "$OUT_DIR/lines.txt" | tr '\n' ' ')
    if [ "$pin_after" = "$PIN_BEFORE" ]; then
        test_result_record PASS "Lines $LINE_A and $LINE_B kept their direction, function and pull after the requests ($pin_after)"
    else
        test_result_record FAIL "Lines $LINE_A and $LINE_B changed from '$PIN_BEFORE' to '$pin_after' after the requests"
    fi
fi

# Kernel-owned line.
if [ -n "$HOG_LINE" ]; then
    hog_info=$(gpio_line_info "$CHIP" "$HOG_LINE" || true)
    hog_consumer=$(gpio_line_info_field "$hog_info" consumer)
    if [ "$hog_consumer" = "$HOG_NAME" ]; then
        test_result_record PASS "Kernel-hogged line $HOG_LINE reports consumer $HOG_NAME"
    else
        test_result_record FAIL "Kernel-hogged line $HOG_LINE reports '$hog_info', expected consumer $HOG_NAME"
    fi
    if hog_read=$(gpio_get "$CHIP" "$HOG_LINE" 0 2>&1); then
        test_result_record FAIL "User space requested kernel-hogged line $HOG_LINE (read $hog_read)"
    else
        case "$hog_read" in
            *EBUSY*|*[Bb]usy*)
                test_result_record PASS "User-space request of kernel-hogged line $HOG_LINE was refused as busy"
                ;;
            *)
                test_result_record FAIL "User-space request of kernel-hogged line $HOG_LINE failed without EBUSY: ${hog_read:-no error message}"
                ;;
        esac
    fi
    hog_val=$(gpio_sim_value "$HOG_LINE" || printf 'unreadable\n')
    if [ "$hog_val" = 1 ]; then
        test_result_record PASS "Kernel-hogged line $HOG_LINE kept its output-high level"
    else
        test_result_record FAIL "Kernel-hogged line $HOG_LINE level changed to '$hog_val'"
    fi
elif held=$(gpio_find_held_line "$CHIP"); then
    # gpiolib refuses a request for a held line with EBUSY before it calls
    # the driver, so this does not touch the line or its owner.
    held_line=${held%% *}
    held_consumer=${held#* }
    if held_read=$(gpio_get "$CHIP" "$held_line" 0 2>&1); then
        test_result_record FAIL "User space requested line $held_line, held by $held_consumer (read $held_read)"
    else
        case "$held_read" in
            *EBUSY*|*[Bb]usy*)
                test_result_record PASS "A request of line $held_line, held by $held_consumer, was refused as busy"
                ;;
            *)
                test_result_record FAIL "A request of line $held_line, held by $held_consumer, failed without EBUSY: $held_read"
                ;;
        esac
    fi
    held_after=$(gpio_line_info_field "$(gpio_line_info "$CHIP" "$held_line" || true)" consumer)
    if [ "$held_after" = "$held_consumer" ]; then
        test_result_record PASS "Line $held_line still reports its consumer $held_consumer after the refused request"
    else
        test_result_record FAIL "Line $held_line reports consumer '$held_after' after the refused request, expected $held_consumer"
    fi
else
    log_info "$CHIP has no valid line held by a named consumer, held-line rejection was not checked"
fi

test_result_finish
