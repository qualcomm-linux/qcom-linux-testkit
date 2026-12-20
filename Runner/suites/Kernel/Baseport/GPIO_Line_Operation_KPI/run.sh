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
DRIVE_OUTPUT=1
LINE_LIST=""
BIAS_STIMULUS=0
TOGGLES=40
MAX_REQUEST_US=""
MAX_GET_US=""
MAX_SET_US=""
MAX_EDGE_US=""

usage() {
    cat <<EOF
Usage: $0 [options]

  --samples N          Measured samples per operation (default $SAMPLES)
  --warmup N           Unmeasured warm-up samples (default $WARMUP)
  --drive-output 0|1   1 also measures the output request and value set,
                       driving the resting level (default $DRIVE_OUTPUT)
  --lines LIST         Measure these lines, chip:offset[,chip:offset...],
                       instead of one safe line per gpiochip
  --bias-stimulus 0|1  1 also measures edge event latency by flipping the
                       pull of each line. This changes the pin level, so it
                       needs --lines naming unconnected lines (default $BIAS_STIMULUS)
  --toggles N          Pull changes for the edge latency (default $TOGGLES)
  --max-request-us N   Optional goal: FAIL a line whose median request is slower
  --max-get-us N       Optional goal for the median value get
  --max-set-us N       Optional goal for the median value set
  --max-edge-us N      Optional goal for the median edge event latency
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples|--warmup|--drive-output|--lines|--bias-stimulus|--toggles|--max-request-us|--max-get-us|--max-set-us|--max-edge-us)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --samples) SAMPLES=$2 ;;
                --warmup) WARMUP=$2 ;;
                --drive-output) DRIVE_OUTPUT=$2 ;;
                --lines) LINE_LIST=$2 ;;
                --bias-stimulus) BIAS_STIMULUS=$2 ;;
                --toggles) TOGGLES=$2 ;;
                --max-request-us) MAX_REQUEST_US=$2 ;;
                --max-get-us) MAX_GET_US=$2 ;;
                --max-set-us) MAX_SET_US=$2 ;;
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
for spec in "samples:$SAMPLES:5" "warmup:$WARMUP:0" "toggles:$TOGGLES:2" "max-request-us:${MAX_REQUEST_US:-1}:1" \
            "max-get-us:${MAX_GET_US:-1}:1" "max-set-us:${MAX_SET_US:-1}:1" "max-edge-us:${MAX_EDGE_US:-1}:1"; do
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

# cleanup
# Return every measured line to an input with the bias that held it.
cleanup() {
    [ "$TOUCHED" -eq 1 ] || return 0
    TOUCHED=0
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
    gpio_safe_lines_from_list "$LINE_LIST" "$OUT_DIR/selection.log" >"$LINES_FILE" ||
        test_result_finish FAIL "$GPIO_REASON"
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
KPI_TSV="$OUT_DIR/kpi.tsv"
printf 'chip\tdriver\tline\toperation\tsamples\tmedian_us\tmin_us\tmax_us\n' >"$KPI_TSV"
LOG_MARK=$(kernel_log_mark || printf '0\n')
TOUCHED=1

# goal_check <label> <operation> <median> <goal>
# Record a FAIL when an optional goal is set and the median exceeds it.
goal_check() {
    [ -n "$4" ] || return 0
    if awk -v m="$3" -v g="$4" 'BEGIN { exit !(m > g) }'; then
        test_result_record FAIL "$1: median $2 latency $3 us exceeds the goal of $4 us"
    else
        log_info "$1: median $2 latency $3 us meets the goal of $4 us"
    fi
}

while read -r chip off lvl bias; do
    drv=$(gpio_chip_driver "$chip" || printf 'unbound\n')
    drv=${drv#* }
    label="$chip:$off ($drv)"
    out="$OUT_DIR/kpi-$chip-$off.log"
    # shellcheck disable=SC2086 # The optional flag is a single word.
    if ! gpio_cdev kpi "$chip" "$off" --level "$lvl" --bias "$bias" -n "$SAMPLES" -w "$WARMUP" \
            --raw "$OUT_DIR/samples-$chip-$off.txt" $DRIVE_FLAG >"$out" 2>&1; then
        test_result_record FAIL "$label: measurement failed: $(grep -v '^kpi ' "$out" | tail -n 1)"
        continue
    fi
    if [ "$BIAS_STIMULUS" -eq 1 ]; then
        if [ "$bias" = - ]; then
            log_info "$label rests on a PMIC pull-up current that a bias request would change, edge latency not measured"
        elif ! gpio_cdev watch "$chip" "$off" --bias "$bias" --toggles "$TOGGLES" >>"$out" 2>&1; then
            test_result_record FAIL "$label: edge events did not follow the pull changes: $(grep -E '^toggle|^gpio_cdev:' "$out" | tail -n 1)"
        fi
    fi
    gpio_kpi_rows "$out" "$chip" "$drv" "$off" >>"$KPI_TSV"
    summary=$(awk -v c="$chip" -v l="$off" -F '\t' '$1 == c && $3 == l && $4 != "ioctl_floor" { printf "%s %s us, ", $4, $6 }' "$KPI_TSV")
    if [ -z "$summary" ]; then
        test_result_record FAIL "$label: the client reported no latency"
        continue
    fi
    test_result_record PASS "$label median latency: ${summary%, }"
    for spec in "request:$MAX_REQUEST_US" "get:$MAX_GET_US" "set:$MAX_SET_US" "edge_event:$MAX_EDGE_US"; do
        op=${spec%%:*}
        med=$(awk -v c="$chip" -v l="$off" -v o="$op" -F '\t' '$1 == c && $3 == l && $4 == o { print $6 }' "$KPI_TSV")
        [ -n "$med" ] && goal_check "$label" "$op" "$med" "${spec#*:}"
    done
done <"$LINES_FILE"

log_info "KPI table (microseconds), also in $KPI_TSV:"
while IFS= read -r row; do
    log_info "  $(printf '%s\n' "$row" | tr '\t' ' ')"
done <"$KPI_TSV"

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
