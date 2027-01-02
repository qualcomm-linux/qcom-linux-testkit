#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure GPIO character-device operation latency on one safe line of every
# gpiochip: line request, value get, reconfiguration, output request, value
# set and release, in microseconds as median, minimum and maximum after a
# warm-up. With --bias-stimulus 1 on user-selected unconnected lines, also
# the latency from a pull change to its edge event.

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

TESTNAME="GPIO_Line_Operation_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

SAMPLES=200
WARMUP=20
DRIVE_OUTPUT=0
LINE_LIST=""
ALLOW_BOARD_LINES=0
BIAS_STIMULUS=0
TOGGLES=40
CLIENT_TIMEOUT=120
# Ceilings for the median latencies. Empty selects the default of the
# line's pin-controller type, about ten times the slowest median measured on
# Qualcomm boards for that type (TLMM, pinctrl-msm MMIO: request 19 us, get
# 5 us, set 6 us, reconfigure 8 us, release 3 us; PMIC GPIO over SPMI:
# request 132 us, get 17 us, set 128 us, reconfigure 129 us, release 3 us).
# A value applies to every line, 0 disables that ceiling.
MAX_REQUEST_US=""
MAX_GET_US=""
MAX_SET_US=""
MAX_RECONFIGURE_US=""
MAX_RELEASE_US=""
MAX_EDGE_US=""

usage() {
    cat <<EOF
Usage: $0 [options]

  --samples N          Measured samples per operation (default $SAMPLES)
  --warmup N           Unmeasured warm-up samples (default $WARMUP)
  --drive-output 0|1   1 also measures the output request and value set,
                       driving the resting level (default $DRIVE_OUTPUT).
                       Output drive is opt-in, only use it on lines verified
                       safe to drive
  --lines LIST         Measure these lines, chip:offset[,chip:offset...],
                       instead of one safe line per gpiochip
  --allow-board-lines 0|1
                       1 uses --lines entries that the board DT or a device
                       uses (default 0: such a selection is refused with a
                       SKIP). Unsafe: only use it when the connected device
                       tolerates the requests
  --bias-stimulus 0|1  1 also measures edge event latency by flipping the
                       pull of each line. This changes the pin level, so it
                       needs --lines naming unconnected lines (default $BIAS_STIMULUS)
  --toggles N          Pull changes for the edge latency (default $TOGGLES)
  --client-timeout S   Deadline of one client measurement in seconds (default $CLIENT_TIMEOUT)

Ceilings in microseconds, FAIL a line whose median is slower. A value
applies to every line, 0 disables the ceiling. The defaults depend on the
pin controller of the line, TLMM (pinctrl-msm) / PMIC GPIO (pinctrl-spmi-gpio):
  --max-request-us N   Line request (default 200 / 1500)
  --max-get-us N       Value get (default 50 / 200)
  --max-set-us N       Value set, with --drive-output 1 (default 60 / 1500)
  --max-reconfigure-us N
                       Reconfiguration (default 80 / 1500)
  --max-release-us N   Release (default 40 / 40)
  --max-edge-us N      Edge event latency, with --bias-stimulus 1 (default 20000)
Floor: the median of request, reconfigure and output request must not be
below the line's ioctl_floor median (GPIO_GET_CHIPINFO_IOCTL), which would
mean that the sample did not time the operation.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples|--warmup|--drive-output|--lines|--allow-board-lines|--bias-stimulus|--toggles|--client-timeout|--max-request-us|--max-get-us|--max-set-us|--max-reconfigure-us|--max-release-us|--max-edge-us)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --samples) SAMPLES=$2 ;;
                --warmup) WARMUP=$2 ;;
                --drive-output) DRIVE_OUTPUT=$2 ;;
                --lines) LINE_LIST=$2 ;;
                --allow-board-lines) ALLOW_BOARD_LINES=$2 ;;
                --bias-stimulus) BIAS_STIMULUS=$2 ;;
                --toggles) TOGGLES=$2 ;;
                --client-timeout) CLIENT_TIMEOUT=$2 ;;
                --max-request-us) MAX_REQUEST_US=$2 ;;
                --max-get-us) MAX_GET_US=$2 ;;
                --max-set-us) MAX_SET_US=$2 ;;
                --max-reconfigure-us) MAX_RECONFIGURE_US=$2 ;;
                --max-release-us) MAX_RELEASE_US=$2 ;;
                --max-edge-us) MAX_EDGE_US=$2 ;;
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

for spec in "samples:$SAMPLES:5" "warmup:$WARMUP:0" "toggles:$TOGGLES:2" "client-timeout:$CLIENT_TIMEOUT:1" \
            "max-request-us:${MAX_REQUEST_US:-0}:0" "max-get-us:${MAX_GET_US:-0}:0" "max-set-us:${MAX_SET_US:-0}:0" \
            "max-reconfigure-us:${MAX_RECONFIGURE_US:-0}:0" "max-release-us:${MAX_RELEASE_US:-0}:0" "max-edge-us:${MAX_EDGE_US:-0}:0"; do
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

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr grep cat uname; then
    test_result_finish SKIP "Image-provided utilities for GPIO KPI measurement are unavailable (awk sed tr grep cat uname)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
gpio_cdev_select || test_result_finish SKIP "$GPIO_REASON"

LINES_FILE="$OUT_DIR/lines.txt"
TOUCHED=0
CLIENT_HUNG=0
GPIO_CDEV_PID=""

# cleanup
# Return every measured line to an input with the bias that held it, unless
# a client did not finish, after which further requests may block too.
cleanup() {
    [ "$TOUCHED" -eq 1 ] || return 0
    TOUCHED=0
    if [ "$CLIENT_HUNG" -eq 1 ]; then
        log_warn "Lines were not restored because the client did not finish${GPIO_CDEV_PID:+, pid $GPIO_CDEV_PID is still blocked}"
        return 0
    fi
    cl_failed=0
    while read -r cl_chip cl_off _cl_lvl cl_bias; do
        [ "$cl_bias" = - ] && cl_bias=""
        gpio_get "$cl_chip" "$cl_off" 0 "$cl_bias" >/dev/null 2>&1 || cl_failed=1
    done <"$LINES_FILE"
    if [ "$cl_failed" -ne 0 ]; then
        log_fail "A measured line could not be requested to restore it, see $OUT_DIR"
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "GPIO KPI measurement interrupted"' HUP INT TERM

gpio_chip_list >"$OUT_DIR/gpiochips.txt" || : >"$OUT_DIR/gpiochips.txt"
: >"$OUT_DIR/selection.log"
if [ -n "$LINE_LIST" ]; then
    gpio_safe_lines_from_list "$LINE_LIST" "$OUT_DIR/selection.log" "$ALLOW_BOARD_LINES" >"$LINES_FILE"
    case $? in
        0) ;;
        2) test_result_finish SKIP "$GPIO_REASON; pass --allow-board-lines 1 to use it anyway, only when the connected device tolerates the requests" ;;
        *) test_result_finish FAIL "$GPIO_REASON" ;;
    esac
elif ! gpio_find_safe_lines 1 "$OUT_DIR/gpiochips.txt" "$OUT_DIR/selection.log" >"$LINES_FILE"; then
    while IFS= read -r l; do log_info "$l"; done <"$OUT_DIR/selection.log"
    test_result_finish SKIP "No gpiochip has an unused GPIO-function input resting at its pull level with a free interrupt, see $OUT_DIR/selection.log"
fi
while IFS= read -r l; do log_info "[selection] $l"; done <"$OUT_DIR/selection.log"

# Workload and build provenance.
{
    printf 'kernel\t%s\n' "$(uname -r)"
    printf 'machine\t%s\n' "$(tr -d '\0' 2>/dev/null </proc/device-tree/model || printf 'unknown')"
    printf 'image\t%s\n' "$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d '"')"
    printf 'python\t%s\n' "$(python3 -c 'import sys; print(sys.version.split()[0])' 2>/dev/null)"
    printf 'cpu0_governor\t%s\n' "$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || printf 'unknown')"
    printf 'workload\t%s warm-up and %s measured samples per operation, one process, drive-output=%s\n' "$WARMUP" "$SAMPLES" "$DRIVE_OUTPUT"
} >"$OUT_DIR/provenance.tsv"
while IFS="$(printf '\t')" read -r k v; do log_info "[provenance] $k: $v"; done <"$OUT_DIR/provenance.tsv"
log_info "Samples are wall-clock microseconds around each ioctl or close made by the bundled Python client, including its call overhead, which ioctl_floor (GPIO_GET_CHIPINFO_IOCTL) shows"

DRIVE_FLAG=""
[ "$DRIVE_OUTPUT" -eq 1 ] && DRIVE_FLAG="--drive-output"
if [ "$DRIVE_OUTPUT" -eq 0 ]; then
    test_result_record SKIP "Output request and value set latency were not measured: output drive is opt-in, pass --drive-output 1 for lines verified safe to drive"
fi
KPI_TSV="$OUT_DIR/kpi.tsv"
printf 'chip\tdriver\tline\toperation\tsamples\tmedian_us\tmin_us\tmax_us\n' >"$KPI_TSV"
LOG_MARK=$(kernel_log_mark || printf '0\n')
TOUCHED=1

while read -r chip off lvl bias; do
    drv=$(gpio_chip_driver "$chip" || printf 'unbound\n')
    drv=${drv#* }
    label="$chip:$off ($drv)"
    # Default ceilings of the line's pin-controller type, see usage.
    fmt=$(gpio_debugfs_pin_states "$chip" | awk -v o="$off" '$1 == o { print $6; exit }')
    if [ "$fmt" = spmi ]; then
        set -- 1500 200 1500 1500 40
    else
        set -- 200 50 60 80 40
    fi
    lim_request=${MAX_REQUEST_US:-$1}
    lim_get=${MAX_GET_US:-$2}
    lim_set=${MAX_SET_US:-$3}
    lim_reconfigure=${MAX_RECONFIGURE_US:-$4}
    lim_release=${MAX_RELEASE_US:-$5}
    lim_edge=${MAX_EDGE_US:-20000}
    log_info "$label ceilings (us, 0 = off): request $lim_request, get $lim_get, set $lim_set, reconfigure $lim_reconfigure, release $lim_release, edge $lim_edge; floor: the line's ioctl_floor median"
    out="$OUT_DIR/kpi-$chip-$off.log"
    # shellcheck disable=SC2086 # The optional flag is a single word.
    gpio_cdev_bounded "$CLIENT_TIMEOUT" "$out" kpi "$chip" "$off" --level "$lvl" --bias "$bias" -n "$SAMPLES" -w "$WARMUP" \
        --raw "$OUT_DIR/samples-$chip-$off.txt" $DRIVE_FLAG
    rc=$?
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 125 ]; then
        CLIENT_HUNG=1
        test_result_record FAIL "$label: the measurement did not finish within ${CLIENT_TIMEOUT}s (exit $rc, a request, reconfiguration or release blocked): $(tail -n 1 "$out")"
        break
    elif [ "$rc" -ne 0 ]; then
        test_result_record FAIL "$label: measurement failed: $(grep -v '^kpi ' "$out" | tail -n 1)"
        continue
    fi
    if [ "$BIAS_STIMULUS" -eq 1 ]; then
        if [ "$bias" = - ]; then
            log_info "$label rests on a PMIC pull-up current that a bias request would change, edge latency not measured"
        else
            gpio_cdev_bounded "$CLIENT_TIMEOUT" "$out.watch" watch "$chip" "$off" --bias "$bias" --toggles "$TOGGLES"
            rc=$?
            cat "$out.watch" >>"$out"
            if [ "$rc" -eq 124 ] || [ "$rc" -eq 125 ]; then
                CLIENT_HUNG=1
                test_result_record FAIL "$label: the edge latency measurement did not finish within ${CLIENT_TIMEOUT}s (exit $rc): $(tail -n 1 "$out.watch")"
                break
            elif [ "$rc" -ne 0 ]; then
                test_result_record FAIL "$label: edge events did not follow the pull changes: $(grep -E '^toggle|^gpio_cdev:' "$out.watch" | tail -n 1)"
            fi
        fi
    fi
    gpio_kpi_rows "$out" "$chip" "$drv" "$off" >>"$KPI_TSV"
    summary=$(awk -v c="$chip" -v l="$off" -F '\t' '$1 == c && $3 == l && $4 != "ioctl_floor" { printf "%s %s us, ", $4, $6 }' "$KPI_TSV")
    if [ -z "$summary" ]; then
        test_result_record FAIL "$label: the client reported no latency"
        continue
    fi
    # A ceiling of 0 is not judged.
    if bad=$(gpio_kpi_check "$KPI_TSV" "$chip" "$off" "request:${lim_request#0}" "get:${lim_get#0}" \
            "set:${lim_set#0}" "reconfigure:${lim_reconfigure#0}" "release:${lim_release#0}" "edge_event:${lim_edge#0}"); then
        test_result_record PASS "$label median latency within the ceilings and above the ioctl floor: ${summary%, }"
    else
        test_result_record FAIL "$label: $(printf '%s\n' "$bad" | tr '\n' ';' | sed 's/;$//') (medians: ${summary%, })"
    fi
done <"$LINES_FILE"

log_info "KPI table (microseconds), also in $KPI_TSV:"
while IFS= read -r row; do
    log_info "  $(printf '%s\n' "$row" | tr '\t' ' ')"
done <"$KPI_TSV"

if [ "$CLIENT_HUNG" -eq 1 ]; then
    # Line info requests could block the same way, only the kernel log is
    # read before the result is published.
    gpio_log_hang_kernel_faults "$LOG_MARK" "$OUT_DIR" measurement || true
    test_result_finish
fi

while read -r chip off _lvl _bias; do
    info=$(gpio_line_info "$chip" "$off" || printf 'unlisted\n')
    case "$info" in
        *used=0*) ;;
        *) test_result_record FAIL "$chip:$off is still reported in use after the measurement: $info" ;;
    esac
done <"$LINES_FILE"
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if gpio_scan_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log"; then
        test_result_record FAIL "Kernel logged GPIO, pin-controller, interrupt or fault messages during the measurement, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, messages during the measurement were not checked"
fi

test_result_finish
