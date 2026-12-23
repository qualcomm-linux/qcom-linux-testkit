#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure Qualcomm DCC software-trigger KPIs on one free link list: the time
# for a trigger write to complete (the driver waits for the engine to go
# idle), the SRAM readback time and their sum, trigger-to-readback, in
# microseconds as median, minimum and maximum after warm-up triggers.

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
. "$TOOLS/lib_dcc.sh"

TESTNAME="DCC-Trigger-Latency-KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

SAMPLES=30
WARMUP=3
LIST="auto"
ADDRESS=""
WORDS=""
MAX_TRIGGER_US=""
MAX_READBACK_US=""

usage() {
    cat <<EOF
Usage: $0 [options]

  --samples N           Measured triggers (default $SAMPLES, at least 3)
  --warmup N            Unmeasured triggers first (default $WARMUP)
  --list auto|N         DCC link list to use, auto picks the highest free one
  --address 0xADDR      Register to capture over AHB. By default one word of
                        the GCC GPLL0 mode register from the device tree.
  --words N             32-bit words to capture with --address, 1 to 127
  --max-trigger-us N    Optional goal: FAIL when the median trigger time is higher
  --max-readback-us N   Optional goal: FAIL when the median trigger-to-readback
                        time is higher
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples|--warmup|--list|--address|--words|--max-trigger-us|--max-readback-us)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --samples) SAMPLES=$2 ;;
                --warmup) WARMUP=$2 ;;
                --list) LIST=$2 ;;
                --address) ADDRESS=$2 ;;
                --words) WORDS=$2 ;;
                --max-trigger-us) MAX_TRIGGER_US=$2 ;;
                --max-readback-us) MAX_READBACK_US=$2 ;;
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
for spec in "samples:$SAMPLES:3" "warmup:$WARMUP:0"; do
    name=${spec%%:*}
    val=${spec#*:}
    min=${val#*:}
    val=${val%:*}
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "--$name must be a number, got '$val'" ;;
    esac
    [ "$val" -ge "$min" ] || test_result_finish FAIL "--$name must be at least $min, got $val"
done
for spec in "max-trigger-us:$MAX_TRIGGER_US" "max-readback-us:$MAX_READBACK_US"; do
    case "${spec#*:}" in
        ''|[0-9]*) ;;
        *) test_result_finish FAIL "--${spec%%:*} must be a number of microseconds, got '${spec#*:}'" ;;
    esac
    case "${spec#*:}" in
        *[!0-9]*) test_result_finish FAIL "--${spec%%:*} must be a number of microseconds, got '${spec#*:}'" ;;
    esac
done
case "$LIST" in
    auto) ;;
    ''|*[!0-9]*) test_result_finish FAIL "--list must be auto or a list number, got '$LIST'" ;;
esac
case "$ADDRESS" in
    '') ;;
    0x*[!0-9a-fA-F]*|0x|[!0]*|0[!x]*) test_result_finish FAIL "--address must be a 0x-prefixed hexadecimal address, got '$ADDRESS'" ;;
esac
case "$WORDS" in
    '') ;;
    *[!0-9]*|0) test_result_finish FAIL "--words must be an integer from 1 to 127, got '$WORDS'" ;;
    *) [ "$WORDS" -le 127 ] || test_result_finish FAIL "--words must be at most 127, got $WORDS" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat cmp sort tr mkdir date; then
    test_result_finish SKIP "Image-provided utilities for DCC validation are unavailable (awk od cat cmp sort tr mkdir date)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
LOG_MARK=$(kernel_log_mark || printf '0\n')

DCC_TOUCHED=0
# cleanup
# Restore the DCC configuration snapshot and the debugfs/module state.
cleanup() {
    cleanup_rc=0
    if [ "$DCC_TOUCHED" -eq 1 ]; then
        if dcc_restore "$OUT_DIR/snapshot"; then
            DCC_TOUCHED=0
            log_info "DCC link lists restored to the pre-test configuration"
        else
            log_fail "DCC link lists differ from the pre-test snapshot in $OUT_DIR/snapshot"
            cleanup_rc=1
        fi
    fi
    dcc_release_environment
    if [ "$cleanup_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "DCC KPI measurement interrupted"' HUP INT TERM

dcc_locate
case $? in
    0) ;;
    2) test_result_finish SKIP "$DCC_REASON" ;;
    *) test_result_finish FAIL "$DCC_REASON" ;;
esac
dcc_snapshot "$OUT_DIR/snapshot" ||
    test_result_finish FAIL "Cannot snapshot the DCC link list configuration from $DCC_DEV_DIR"
if [ "$LIST" = "auto" ]; then
    LIST=$(dcc_free_list "$OUT_DIR/snapshot") ||
        test_result_finish SKIP "Every DCC link list is configured or enabled, no free list is available for a test capture"
else
    [ -e "$DCC_DEV_DIR/$LIST/config" ] ||
        test_result_finish FAIL "DCC link list $LIST does not exist under $DCC_DEV_DIR"
    if [ -s "$OUT_DIR/snapshot/list-$LIST.config" ] || dcc_list_enabled "$LIST"; then
        test_result_finish FAIL "DCC link list $LIST is already configured or enabled, choose a free list"
    fi
fi
BUS=ahb
if [ -z "$ADDRESS" ]; then
    gcc=$(dcc_gcc_read) ||
        test_result_finish SKIP "No enabled qcom GCC node in the device tree, so no register is known to be safe for a runtime DCC capture, pass --address with one"
    read -r ADDRESS WORDS BUS <<EOF
$gcc
EOF
fi
[ -n "$WORDS" ] || WORDS=1

DCC_TOUCHED=1
default_lists=$(dcc_disable_enabled_lists) ||
    test_result_finish FAIL "Cannot disable the kernel default DCC lists before the measurement"
[ -z "$default_lists" ] ||
    log_info "Disabled the kernel default DCC lists $default_lists for the measurement, they are restored afterwards"
CONFIG=$(dcc_program_read "$LIST" "$ADDRESS" "$WORDS" "$BUS") || test_result_finish FAIL "$DCC_REASON"
dcc_write "$DCC_DEV_DIR/$LIST/enable" 1 ||
    test_result_finish FAIL "Enabling DCC list $LIST was rejected, see the kernel log for qcom-dcc errors"
dcc_read_sram "$OUT_DIR/sram-enabled.bin" ||
    test_result_finish FAIL "Cannot read $DCC_SRAM_DEV after enabling list $LIST"
poison_enabled=$(dcc_poison_words "$OUT_DIR/sram-enabled.bin")
SRAM_BYTES=$(wc -c <"$OUT_DIR/sram-enabled.bin" | tr -d ' ')

# Clock overhead: two back-to-back readings, the floor of every sample.
: >"$OUT_DIR/clock-overhead-us.txt"
n=0
while [ "$n" -lt 10 ]; do
    n=$((n + 1))
    u0=$(awk '{ print $1 }' /proc/uptime)
    c0=$(get_clock_ns)
    c1=$(get_clock_ns)
    u1=$(awk '{ print $1 }' /proc/uptime)
    d=$(clock_ns_interval "$c0" "$c1" "$u0" "$u1") && awk -v d="$d" 'BEGIN { printf "%.1f\n", d / 1000 }' >>"$OUT_DIR/clock-overhead-us.txt"
done

n=0
while [ "$n" -lt "$WARMUP" ]; do
    n=$((n + 1))
    dcc_write "$DCC_DEBUGFS_ROOT/trigger" 1 ||
        test_result_finish FAIL "Warm-up software trigger $n failed with list $LIST enabled"
done
: >"$OUT_DIR/trigger-us.txt"
: >"$OUT_DIR/readback-us.txt"
: >"$OUT_DIR/total-us.txt"
printf 'sample\ttrigger_us\treadback_us\ttrigger_to_readback_us\n' >"$OUT_DIR/samples.tsv"
discarded=0
s=0
while [ "$s" -lt "$SAMPLES" ]; do
    s=$((s + 1))
    u0=$(awk '{ print $1 }' /proc/uptime)
    c0=$(get_clock_ns)
    if ! dcc_write "$DCC_DEBUGFS_ROOT/trigger" 1; then
        test_result_record FAIL "Software trigger of sample $s failed with list $LIST enabled"
        break
    fi
    c1=$(get_clock_ns)
    if ! dcc_read_sram "$OUT_DIR/sram-sample.bin"; then
        test_result_record FAIL "SRAM readback of sample $s failed"
        break
    fi
    c2=$(get_clock_ns)
    u2=$(awk '{ print $1 }' /proc/uptime)
    if ! total=$(clock_ns_interval "$c0" "$c2" "$u0" "$u2"); then
        discarded=$((discarded + 1))
        log_warn "Sample $s discarded: the wall clock moved differently from /proc/uptime (clock step)"
        continue
    fi
    trig=$((c1 - c0))
    back=$((c2 - c1))
    awk -v s="$s" -v a="$trig" -v b="$back" -v t="$total" 'BEGIN { printf "%d\t%.1f\t%.1f\t%.1f\n", s, a / 1000, b / 1000, t / 1000 }' >>"$OUT_DIR/samples.tsv"
    awk -v v="$trig" 'BEGIN { printf "%.1f\n", v / 1000 }' >>"$OUT_DIR/trigger-us.txt"
    awk -v v="$back" 'BEGIN { printf "%.1f\n", v / 1000 }' >>"$OUT_DIR/readback-us.txt"
    awk -v v="$total" 'BEGIN { printf "%.1f\n", v / 1000 }' >>"$OUT_DIR/total-us.txt"
done
captured=$((poison_enabled - $(dcc_poison_words "$OUT_DIR/sram-sample.bin" 2>/dev/null || printf '%s' "$poison_enabled")))
[ -e "$OUT_DIR/sram-sample.bin" ] && dcc_sram_log_changes "$OUT_DIR/sram-enabled.bin" "$OUT_DIR/sram-sample.bin" capture
log_file_with_label "samples sample/trigger_us/readback_us/total_us" "$OUT_DIR/samples.tsv" 120
log_info "[clock-overhead-us] $(tr '\n' ' ' <"$OUT_DIR/clock-overhead-us.txt")"
if [ "$captured" -lt "$WORDS" ]; then
    test_result_record FAIL "The measured triggers replaced $captured SRAM fill words, expected at least $WORDS, the timing is not of a real capture"
fi

KPI="$OUT_DIR/kpi.tsv"
printf 'metric\tunit\tsamples\tmedian\tmin\tmax\n' >"$KPI"
for metric in clock-overhead trigger readback total; do
    case "$metric" in
        clock-overhead) file="$OUT_DIR/clock-overhead-us.txt" ;;
        trigger) file="$OUT_DIR/trigger-us.txt" ;;
        readback) file="$OUT_DIR/readback-us.txt" ;;
        total) file="$OUT_DIR/total-us.txt" ;;
    esac
    if stats=$(numeric_min_median_max "$file"); then
        read -r cnt mn md mx <<EOF
$stats
EOF
        printf '%s\tus\t%s\t%s\t%s\t%s\n' "$metric" "$cnt" "$md" "$mn" "$mx" >>"$KPI"
    fi
done
log_info "Provenance: kernel $(uname -r), DCC $DCC_DEV_DIR, list $LIST '$CONFIG', SRAM $SRAM_BYTES bytes, clock $(date +%s%N 2>/dev/null | grep -q '^[0-9]*$' && printf 'date +%%s%%N' || printf '/proc/uptime'), $WARMUP warm-up triggers, $discarded samples discarded"
log_info "KPI (microseconds, includes the clock-overhead floor):"
while IFS= read -r row; do
    log_info "  $row"
done <"$KPI"
trig_med=$(awk -F'\t' '$1 == "trigger" { print $4 }' "$KPI")
total_med=$(awk -F'\t' '$1 == "total" { print $4 }' "$KPI")
total_n=$(awk -F'\t' '$1 == "total" { print $3 }' "$KPI")
if [ -z "$total_med" ] || [ "${total_n:-0}" -lt 3 ]; then
    test_result_record FAIL "Fewer than 3 valid samples were measured ($discarded discarded), see $OUT_DIR/samples.tsv"
else
    test_result_record PASS "DCC software trigger KPI over $total_n samples: trigger median $trig_med us, trigger-to-readback median $total_med us for a $SRAM_BYTES-byte SRAM, see $KPI"
    if [ -n "$MAX_TRIGGER_US" ]; then
        if awk -v m="$trig_med" -v g="$MAX_TRIGGER_US" 'BEGIN { exit !(m > g) }'; then
            test_result_record FAIL "Median trigger time $trig_med us exceeds the goal of $MAX_TRIGGER_US us"
        else
            test_result_record PASS "Median trigger time $trig_med us meets the goal of $MAX_TRIGGER_US us"
        fi
    fi
    if [ -n "$MAX_READBACK_US" ]; then
        if awk -v m="$total_med" -v g="$MAX_READBACK_US" 'BEGIN { exit !(m > g) }'; then
            test_result_record FAIL "Median trigger-to-readback time $total_med us exceeds the goal of $MAX_READBACK_US us"
        else
            test_result_record PASS "Median trigger-to-readback time $total_med us meets the goal of $MAX_READBACK_US us"
        fi
    fi
fi

dcc_write "$DCC_DEV_DIR/$LIST/enable" 0 ||
    test_result_record FAIL "Disabling DCC list $LIST was rejected"
if dcc_restore "$OUT_DIR/snapshot"; then
    DCC_TOUCHED=0
    test_result_record PASS "DCC link lists match the pre-test configuration"
else
    test_result_record FAIL "DCC link lists could not be restored, compare $OUT_DIR/snapshot with the current debugfs state"
fi
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if dcc_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log"; then
        log_file_with_label kernel-fault "$OUT_DIR/kernel-faults.log" 60
        test_result_record FAIL "Kernel logged DCC errors during the measurement, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, DCC driver messages during the measurement were not checked"
fi

test_result_finish
