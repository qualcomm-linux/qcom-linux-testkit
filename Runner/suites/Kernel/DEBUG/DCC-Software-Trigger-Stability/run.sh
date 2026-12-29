#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate DCC stability: repeat config_reset and programming, enable,
# software trigger, capture check, disable and a trigger with the list
# disabled on one free link list for ITERATIONS or DURATION. Every cycle must
# capture into SRAM, a disabled list must capture nothing, the list's SRAM
# placement must stay fixed and system resources must stay stable. On
# qcom-next DCC lists are defined by the driver, so the supported flow resets
# and reprograms before every enable; enabling and disabling a list again and
# again without config_reset is not supported and not tested
# (qualcomm-linux/kernel#1722). The driver's default lists are restored.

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

TESTNAME="DCC-Software-Trigger-Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ITERATIONS=0
DURATION=120
LIST="auto"
ADDRESS=""
WORDS=""
HEALTH_EVERY=25
MAX_FILE_GROWTH=256
MAX_SLAB_GROWTH_KB=16384
MAX_KERNEL_GROWTH_KB=65536
MAX_TASK_GROWTH=32

usage() {
    cat <<EOF
Usage: $0 [options]

  --iterations N        Cycles to run, 0 for no limit (default $ITERATIONS)
  --duration S          Seconds to run, 0 for no limit (default $DURATION).
                        The run stops at whichever limit comes first.
  --list auto|N         DCC link list to cycle. auto (default) picks the
                        highest unconfigured and disabled list.
  --address 0xADDR      Register to capture over AHB. By default one word of
                        the GCC GPLL0 mode register from the device tree.
  --words N             32-bit words to capture with --address, 1 to 127
  --health-every N      Check system resources every N cycles (default $HEALTH_EVERY)
  --max-file-growth N   Allowed growth of allocated file handles (default $MAX_FILE_GROWTH)
  --max-slab-growth-kb N
                        Allowed growth of slab (default $MAX_SLAB_GROWTH_KB)
  --max-kernel-growth-kb N
                        Allowed growth of kernel-held memory (default $MAX_KERNEL_GROWTH_KB)
  --max-task-growth N   Allowed growth of the task count (default $MAX_TASK_GROWTH)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--duration|--list|--address|--words|--health-every|--max-file-growth|--max-slab-growth-kb|--max-kernel-growth-kb|--max-task-growth)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --duration) DURATION=$2 ;;
                --list) LIST=$2 ;;
                --address) ADDRESS=$2 ;;
                --words) WORDS=$2 ;;
                --health-every) HEALTH_EVERY=$2 ;;
                --max-file-growth) MAX_FILE_GROWTH=$2 ;;
                --max-slab-growth-kb) MAX_SLAB_GROWTH_KB=$2 ;;
                --max-kernel-growth-kb) MAX_KERNEL_GROWTH_KB=$2 ;;
                --max-task-growth) MAX_TASK_GROWTH=$2 ;;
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
for spec in "iterations:$ITERATIONS:0" "duration:$DURATION:0" "health-every:$HEALTH_EVERY:1" \
            "max-file-growth:$MAX_FILE_GROWTH:0" "max-slab-growth-kb:$MAX_SLAB_GROWTH_KB:0" "max-kernel-growth-kb:$MAX_KERNEL_GROWTH_KB:0" \
            "max-task-growth:$MAX_TASK_GROWTH:0"; do
    name=${spec%%:*}
    val=${spec#*:}
    min=${val#*:}
    val=${val%:*}
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "--$name must be a number, got '$val'" ;;
    esac
    [ "$val" -ge "$min" ] || test_result_finish FAIL "--$name must be at least $min, got $val"
done
if [ "$ITERATIONS" -eq 0 ] && [ "$DURATION" -eq 0 ]; then
    test_result_finish FAIL "--iterations and --duration are both 0, set at least one limit"
fi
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
trap 'test_result_finish FAIL "DCC stability validation interrupted"' HUP INT TERM

dcc_locate
case $? in
    0) ;;
    2) test_result_finish SKIP "$DCC_REASON" ;;
    *) test_result_finish FAIL "$DCC_REASON" ;;
esac
log_info "DCC device: $DCC_DEV_DIR lists: $(dcc_lists | tr '\n' ' ')"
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
    test_result_finish FAIL "Cannot disable the kernel default DCC lists before the test captures"
[ -z "$default_lists" ] ||
    log_info "Disabled the kernel default DCC lists $default_lists for the run, they are restored afterwards"
CONFIG=$(dcc_program_read "$LIST" "$ADDRESS" "$WORDS" "$BUS") || test_result_finish FAIL "$DCC_REASON"
log_info "Cycling list $LIST with '$CONFIG', limits: iterations=$ITERATIONS duration=${DURATION}s"

SRAM="$OUT_DIR/sram"
# The DCC maintainers support only lists defined by the driver on qcom-next
# (qualcomm-linux/kernel#1722): the driver-defined lists, a config_reset and
# reprogramming before every enable, a software trigger and the SRAM read
# back. Repeated enable/disable of a list without config_reset does not give
# its SRAM back by design, so no verdict depends on it.
cfg_lists=$(for f in "$OUT_DIR"/snapshot/list-*.config; do [ -s "$f" ] && { n=${f##*/list-}; printf '%s ' "${n%.config}"; }; done)
cfg_lists=${cfg_lists% }
log_info "[FLOW] Validated: driver-defined lists present (configured: ${cfg_lists:-none}, enabled: ${default_lists:-none}), then per cycle config_reset, program list $LIST, enable, software trigger, SRAM read back, disable. Not validated: enable/disable cycles without config_reset, unsupported on qcom-next (qualcomm-linux/kernel#1722)"

BASE=$(system_resource_snapshot)
log_info "Resources at start: $BASE"
printf 'iteration\tresult\tcycle_ms\tlist_sram_word\tpoison_before\tcaptured_words\tfile_handles\tsunreclaim_kb\ttasks\n' >"$OUT_DIR/iterations.tsv"
START=$(get_monotonic_seconds)
FIRST_FAIL=""
FIRST_WORD=""
LAST_WORD=""
i=0
while :; do
    if [ "$ITERATIONS" -gt 0 ] && [ "$i" -ge "$ITERATIONS" ]; then
        break
    fi
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - START)) -ge "$DURATION" ]; then
        break
    fi
    i=$((i + 1))
    t0=$(get_clock_ns || printf '0\n')
    reason=""
    word=-
    poison=-
    captured=-
    if ! dcc_write "$DCC_DEBUGFS_ROOT/config_reset" 1; then
        reason="config_reset was rejected before enabling list $LIST"
    elif ! dcc_program_read "$LIST" "$ADDRESS" "$WORDS" "$BUS" >/dev/null; then
        reason="reprogramming after config_reset failed: $DCC_REASON"
    elif ! dcc_write "$DCC_DEV_DIR/$LIST/enable" 1; then
        if dcc_read_sram "$SRAM-enable-failed.bin" && dcc_sram_cleared "$SRAM-enable-failed.bin"; then
            reason="enabling list $LIST after config_reset was rejected and the driver cleared the SRAM (last placement word ${LAST_WORD:-unknown})"
        else
            reason="enabling list $LIST after config_reset was rejected, see the kernel log for qcom-dcc errors"
        fi
    elif ! dcc_list_enabled "$LIST"; then
        reason="list $LIST does not read enabled after enable"
    elif [ "$(tr -d '\0\n' <"$DCC_DEBUGFS_ROOT/ready" 2>/dev/null)" != Y ]; then
        reason="DCC is not ready after enabling list $LIST"
    elif ! dcc_read_sram "$SRAM-before.bin"; then
        reason="cannot read $DCC_SRAM_DEV before the trigger"
    else
        word=$(dcc_first_live_word "$SRAM-before.bin")
        poison=$(dcc_poison_words "$SRAM-before.bin")
        if ! dcc_write "$DCC_DEBUGFS_ROOT/trigger" 1; then
            reason="the software trigger failed with list $LIST enabled"
        elif ! dcc_read_sram "$SRAM-after.bin"; then
            reason="cannot read $DCC_SRAM_DEV after the trigger"
        else
            captured=$((poison - $(dcc_poison_words "$SRAM-after.bin")))
            [ "$i" -eq 1 ] && dcc_sram_log_changes "$SRAM-before.bin" "$SRAM-after.bin" "cycle-1-capture"
            if [ "$captured" -lt "$WORDS" ]; then
                reason="the trigger replaced $captured fill words, expected at least $WORDS"
            elif ! dcc_write "$DCC_DEV_DIR/$LIST/enable" 0 || dcc_list_enabled "$LIST"; then
                reason="list $LIST did not disable"
            elif ! dcc_write "$DCC_DEBUGFS_ROOT/trigger" 1; then
                reason="the software trigger failed with no list enabled"
            elif ! dcc_read_sram "$SRAM-disabled.bin"; then
                reason="cannot read $DCC_SRAM_DEV after the trigger with the list disabled"
            elif ! cmp -s "$SRAM-after.bin" "$SRAM-disabled.bin"; then
                reason="a trigger with list $LIST disabled changed the SRAM, a disabled list must capture nothing"
            fi
        fi
    fi
    [ -n "$FIRST_WORD" ] || FIRST_WORD=$word
    [ "$word" = - ] || LAST_WORD=$word
    snap=""
    if [ -z "$reason" ] && [ $((i % HEALTH_EVERY)) -eq 0 ]; then
        snap=$(system_resource_snapshot)
        if [ ! -d "$DCC_DEV_DIR" ] || [ ! -c "$DCC_SRAM_DEV" ]; then
            reason="the DCC debugfs device or $DCC_SRAM_DEV disappeared"
        fi
        files_now=$(system_resource_field "$snap" file_handles)
        files_base=$(system_resource_field "$BASE" file_handles)
        if [ -z "$reason" ] && [ "$files_base" -ge 0 ] && [ $((files_now - files_base)) -gt "$MAX_FILE_GROWTH" ]; then
            reason="allocated file handles grew from $files_base to $files_now"
        fi
    fi
    t1=$(get_clock_ns || printf '0\n')
    ms=$(awk -v a="$t0" -v b="$t1" 'BEGIN { if (a > 0 && b >= a) printf "%.1f", (b - a) / 1e6; else print "-" }')
    state=ok
    [ -z "$reason" ] || state=FAIL
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "$state" "$ms" "$word" "$poison" "$captured" \
        "$(system_resource_field "$snap" file_handles)" "$(system_resource_field "$snap" sunreclaim_kb)" \
        "$(system_resource_field "$snap" tasks)" >>"$OUT_DIR/iterations.tsv"
    if [ -n "$reason" ]; then
        FIRST_FAIL=$i
        for f in "$SRAM"-*.bin; do
            [ -e "$f" ] && cp "$f" "$OUT_DIR/iteration-$i-${f##*/}" 2>/dev/null
        done
        log_info "[CYCLE] $i FAIL ms=$ms sram_word=$word poison_before=$poison captured_words=$captured: $reason"
        [ "$captured" = - ] || dcc_sram_log_changes "$SRAM-before.bin" "$SRAM-after.bin" "cycle-$i-capture"
        tail -n 11 "$OUT_DIR/iterations.tsv" >"$OUT_DIR/iterations-tail.tsv"
        log_file_with_label iterations-tail "$OUT_DIR/iterations-tail.tsv" 11
        test_result_record FAIL "First failing cycle $i: $reason, see $OUT_DIR/iterations.tsv"
        break
    fi
    if [ "$i" -le 10 ] || [ $((i % HEALTH_EVERY)) -eq 0 ]; then
        log_info "[CYCLE] $i ok ms=$ms sram_word=$word poison_before=$poison captured_words=$captured${snap:+, $snap}"
    fi
done
ELAPSED=$(($(get_monotonic_seconds) - START))
# Every cycle's placement and capture, folded into counts.
awk -F '\t' 'NR > 1 { n[$4 " " $6]++ } END { for (k in n) { split(k, a, " "); printf "sram_word=%s captured_words=%s cycles=%d\n", a[1], a[2], n[k] } }' \
    "$OUT_DIR/iterations.tsv" | sort >"$OUT_DIR/placement-summary.txt"
log_file_with_label placement "$OUT_DIR/placement-summary.txt" 40
awk -F '\t' 'NR > 1 && $3 != "-" { print $3 }' "$OUT_DIR/iterations.tsv" >"$OUT_DIR/cycle-ms.txt"
ms_stats=$(numeric_min_median_max "$OUT_DIR/cycle-ms.txt") &&
    log_info "[CYCLE] cycle_ms count/min/median/max: $ms_stats"
dcc_list_enabled "$LIST" && dcc_write "$DCC_DEV_DIR/$LIST/enable" 0

END_SNAP=$(system_resource_snapshot)
log_info "Resources at end: $END_SNAP"
for field in file_handles sunreclaim_kb slab_kb mem_available_kb tasks; do
    b=$(system_resource_field "$BASE" "$field")
    e=$(system_resource_field "$END_SNAP" "$field")
    printf '%s\t%s\t%s\t%s\n' "$field" "$b" "$e" "$((e - b))"
done >"$OUT_DIR/resources.tsv"
if [ -z "$FIRST_FAIL" ]; then
    if [ "$i" -eq 0 ]; then
        test_result_record FAIL "No cycle ran within the limits"
    else
        test_result_record PASS "$i config_reset/program/enable/trigger/disable cycles of list $LIST in ${ELAPSED}s: every trigger captured at least $WORDS words from $ADDRESS and a trigger with the list disabled captured nothing"
    fi
fi
# config_reset sets ram_cfg and ram_start to 0 (dcc_config_reset in
# drivers/misc/qcom-dcc.c), so with config_reset before every enable the list
# must be placed at the same SRAM word on every cycle.
if [ -z "$FIRST_FAIL" ] && [ -n "$FIRST_WORD" ] && [ "$FIRST_WORD" != - ] && [ -n "$LAST_WORD" ] && [ "$i" -gt 1 ]; then
    moved=$(awk -F '\t' -v w="$FIRST_WORD" 'NR > 1 && $4 != "-" && $4 != w { n++ } END { print n + 0 }' "$OUT_DIR/iterations.tsv")
    if [ "$moved" -gt 0 ]; then
        test_result_record FAIL "List $LIST was placed away from SRAM word $FIRST_WORD on $moved of $i cycles (last word $LAST_WORD) although config_reset ran before every enable, see $OUT_DIR/iterations.tsv"
    else
        test_result_record PASS "List $LIST stayed at SRAM word $FIRST_WORD across $i cycles with config_reset before every enable"
    fi
fi
if [ -z "$FIRST_FAIL" ] && [ "$i" -gt 0 ]; then
    if growth=$(system_resource_growth "$BASE" "$END_SNAP" "$MAX_FILE_GROWTH" "$MAX_TASK_GROWTH" "$MAX_SLAB_GROWTH_KB" "$MAX_KERNEL_GROWTH_KB"); then
        test_result_record PASS "Resources stable across the run: $(system_resource_summary "$BASE" "$END_SNAP")"
    else
        test_result_record FAIL "Resources grew across the run: $growth see $OUT_DIR/resources.tsv"
    fi
fi

if dcc_restore "$OUT_DIR/snapshot"; then
    DCC_TOUCHED=0
    test_result_record PASS "DCC link lists match the pre-test configuration"
else
    test_result_record FAIL "DCC link lists could not be restored, compare $OUT_DIR/snapshot with the current debugfs state"
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if dcc_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log"; then
        log_file_with_label kernel-fault "$OUT_DIR/kernel-faults.log" 60
        test_result_record FAIL "Kernel logged DCC errors during the run, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, DCC driver messages during the run were not checked"
fi

test_result_finish
