#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate concurrent DCC use: two free link lists enabled together (the
# dual-list SRAM capture of Axiom DccDualSramSinksSW) while a software
# trigger loop, several debugfs config readers and SRAM dump readers run at
# the same time, optionally under CPU load. Every trigger and read must
# succeed with consistent state, both lists must capture into SRAM and the
# driver's default lists are restored.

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

TESTNAME="DCC-Concurrent-Capture"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

TRIGGERS=200
READERS=4
READS=300
SRAM_READERS=2
SRAM_READS=50
LOAD=1
ADDRESS=""
WORDS=""

usage() {
    cat <<EOF
Usage: $0 [options]

  --triggers N       Software triggers fired by the trigger worker (default $TRIGGERS)
  --readers N        Concurrent config/enable/ready readers (default $READERS)
  --reads N          Reads per config reader (default $READS)
  --sram-readers N   Concurrent SRAM dump readers (default $SRAM_READERS)
  --sram-reads N     Dumps per SRAM reader (default $SRAM_READS)
  --load 0|1         1 runs a finite busy loop on every online CPU at the
                     same time (default $LOAD)
  --address 0xADDR   Register both lists capture over AHB. By default one
                     word of the GCC GPLL0 mode register from the device tree.
  --words N          32-bit words per list with --address, 1 to 127
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --triggers|--readers|--reads|--sram-readers|--sram-reads|--load|--address|--words)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --triggers) TRIGGERS=$2 ;;
                --readers) READERS=$2 ;;
                --reads) READS=$2 ;;
                --sram-readers) SRAM_READERS=$2 ;;
                --sram-reads) SRAM_READS=$2 ;;
                --load) LOAD=$2 ;;
                --address) ADDRESS=$2 ;;
                --words) WORDS=$2 ;;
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
for spec in "triggers:$TRIGGERS:1" "readers:$READERS:0" "reads:$READS:1" "sram-readers:$SRAM_READERS:0" "sram-reads:$SRAM_READS:1"; do
    name=${spec%%:*}
    val=${spec#*:}
    min=${val#*:}
    val=${val%:*}
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "--$name must be a number, got '$val'" ;;
    esac
    [ "$val" -ge "$min" ] || test_result_finish FAIL "--$name must be at least $min, got $val"
done
case "$LOAD" in
    0|1) ;;
    *) test_result_finish FAIL "--load must be 0 or 1, got '$LOAD'" ;;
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

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat cmp sort tr mkdir wc; then
    test_result_finish SKIP "Image-provided utilities for DCC validation are unavailable (awk od cat cmp sort tr mkdir wc)"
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
trap 'test_result_finish FAIL "DCC concurrency validation interrupted"' HUP INT TERM

dcc_locate
case $? in
    0) ;;
    2) test_result_finish SKIP "$DCC_REASON" ;;
    *) test_result_finish FAIL "$DCC_REASON" ;;
esac
log_info "DCC device: $DCC_DEV_DIR lists: $(dcc_lists | tr '\n' ' ')"
dcc_snapshot "$OUT_DIR/snapshot" ||
    test_result_finish FAIL "Cannot snapshot the DCC link list configuration from $DCC_DEV_DIR"
free=$(dcc_free_lists "$OUT_DIR/snapshot" | tr '\n' ' ')
# shellcheck disable=SC2086 # Space-separated list numbers.
set -- $free
[ "$#" -ge 2 ] ||
    test_result_finish SKIP "Two unconfigured, disabled DCC link lists are needed for the dual-list capture, free: ${free:-none}"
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
# Free lists are tried from the highest. A list another DCC owner, such as
# firmware, has locked in hardware is rejected by the driver and skipped.
LIST_A=""
LIST_B=""
locked=""
for lst in $free; do
    cfg=$(dcc_program_read "$lst" "$ADDRESS" "$WORDS" "$BUS") || test_result_finish FAIL "$DCC_REASON"
    dcc_enable_list "$lst"
    case $? in
        0) ;;
        3)
            log_info "$DCC_REASON, trying the next free list"
            locked="$locked $lst"
            continue
            ;;
        *)
            if dcc_read_sram "$OUT_DIR/sram-after-enable.bin" && dcc_sram_cleared "$OUT_DIR/sram-after-enable.bin"; then
                test_result_finish SKIP "DCC SRAM has no room for list $lst${LIST_A:+ with list $LIST_A} after the space reserved by the kernel default lists"
            fi
            test_result_finish FAIL "$DCC_REASON${LIST_A:+ with list $LIST_A enabled}"
            ;;
    esac
    if [ -z "$LIST_A" ]; then
        LIST_A=$lst
        CONFIG_A=$cfg
    else
        LIST_B=$lst
        CONFIG_B=$cfg
        break
    fi
done
[ -n "$LIST_B" ] ||
    test_result_finish SKIP "Fewer than two free DCC link lists can be enabled (free:$free, locked by another DCC owner:${locked:- none})"
if ! dcc_list_enabled "$LIST_A" || ! dcc_list_enabled "$LIST_B"; then
    test_result_finish FAIL "DCC lists $LIST_A and $LIST_B do not both read enabled"
fi
test_result_record PASS "DCC lists $LIST_A and $LIST_B are enabled together with '$CONFIG_A'"
dcc_read_sram "$OUT_DIR/sram-before.bin" ||
    test_result_finish FAIL "Cannot read $DCC_SRAM_DEV before the concurrent captures"
poison_before=$(dcc_poison_words "$OUT_DIR/sram-before.bin")
log_info "[SRAM] lists $LIST_A and $LIST_B enabled: first live word $(dcc_first_live_word "$OUT_DIR/sram-before.bin"), $poison_before fill words of $(($(wc -c <"$OUT_DIR/sram-before.bin" | tr -d ' ') / 4)); list $LIST_A '$(tr '\n' ';' <"$DCC_DEV_DIR/$LIST_A/config" 2>/dev/null)', list $LIST_B '$(tr '\n' ';' <"$DCC_DEV_DIR/$LIST_B/config" 2>/dev/null)'"

# Every worker is started before any is waited for. The driver serializes
# triggers and debugfs reads with one mutex (drivers/misc/qcom-dcc.c), so
# readers must see the programmed state on every read and no trigger may fail.
online=$(get_online_cpus | tr '\n' ' ')
log_info "Workers: 1 trigger loop ($TRIGGERS triggers), $READERS config readers ($READS reads), $SRAM_READERS SRAM readers ($SRAM_READS dumps), CPU load: $LOAD on CPUs $online"
pids=""
dcc_trigger_repeat "$TRIGGERS" "$OUT_DIR/trigger.txt" &
pids="$pids $!"
r=0
while [ "$r" -lt "$READERS" ]; do
    r=$((r + 1))
    if [ $((r % 2)) -eq 1 ]; then
        dcc_config_reader "$LIST_A" "$CONFIG_A" "$READS" "$OUT_DIR/reader-$r.txt" &
    else
        dcc_config_reader "$LIST_B" "$CONFIG_B" "$READS" "$OUT_DIR/reader-$r.txt" &
    fi
    pids="$pids $!"
done
r=0
while [ "$r" -lt "$SRAM_READERS" ]; do
    r=$((r + 1))
    dcc_sram_reader "$SRAM_READS" "$OUT_DIR/sram-reader-$r.bin" "$OUT_DIR/sram-reader-$r.txt" &
    pids="$pids $!"
done
if [ "$LOAD" -eq 1 ]; then
    for cpu in $online; do
        # shellcheck disable=SC2016 # Expanded by the pinned shell.
        taskset -c "$cpu" sh -c 'n=0; while [ "$n" -lt 400000 ]; do n=$((n + 1)); done' >/dev/null 2>&1 &
        pids="$pids $!"
    done
fi
# shellcheck disable=SC2086 # PID list.
if ! wait_pids_bounded 300 "$OUT_DIR/workers.txt" $pids; then
    test_result_record FAIL "A DCC worker did not finish within 300 s, see $OUT_DIR/workers.txt"
fi
log_info "Trigger worker: $(cat "$OUT_DIR/trigger.txt" 2>/dev/null)"
if grep -q ' failed=0$' "$OUT_DIR/trigger.txt" 2>/dev/null; then
    test_result_record PASS "$TRIGGERS software triggers with lists $LIST_A and $LIST_B enabled all completed while readers ran"
else
    test_result_record FAIL "Software triggers failed under concurrent readers: $(cat "$OUT_DIR/trigger.txt" 2>/dev/null || printf 'no worker result')"
fi
bad=""
r=0
while [ "$r" -lt "$READERS" ]; do
    r=$((r + 1))
    line=$(cat "$OUT_DIR/reader-$r.txt" 2>/dev/null || printf 'no result')
    log_info "Config reader $r: $line"
    case "$line" in
        *" config_mismatch=0 enable_mismatch=0 ready_mismatch=0 errors=0") ;;
        *) bad="$bad reader $r: $line;" ;;
    esac
done
r=0
while [ "$r" -lt "$SRAM_READERS" ]; do
    r=$((r + 1))
    line=$(cat "$OUT_DIR/sram-reader-$r.txt" 2>/dev/null || printf 'no result')
    log_info "SRAM reader $r: $line"
    case "$line" in
        *" failed=0 short=0 "*) ;;
        *) bad="$bad SRAM reader $r: $line;" ;;
    esac
done
if [ -n "$bad" ]; then
    test_result_record FAIL "Concurrent DCC readers saw failed or inconsistent reads:$bad see $OUT_DIR"
else
    test_result_record PASS "$READERS config readers and $SRAM_READERS SRAM readers saw the programmed, enabled and ready state on every read"
fi

dcc_read_sram "$OUT_DIR/sram-after.bin" ||
    test_result_finish FAIL "Cannot read $DCC_SRAM_DEV after the concurrent captures"
captured=$((poison_before - $(dcc_poison_words "$OUT_DIR/sram-after.bin")))
dcc_sram_log_changes "$OUT_DIR/sram-before.bin" "$OUT_DIR/sram-after.bin" capture 32
if [ "$captured" -ge $((2 * WORDS)) ]; then
    test_result_record PASS "Both lists captured into SRAM: $captured fill words replaced, at least $((2 * WORDS)) expected for $WORDS words per list"
else
    test_result_record FAIL "Only $captured SRAM fill words were replaced, $((2 * WORDS)) expected from lists $LIST_A and $LIST_B with $WORDS words each, a list did not capture"
fi
for lst in "$LIST_A" "$LIST_B"; do
    dcc_write "$DCC_DEV_DIR/$lst/enable" 0 ||
        test_result_record FAIL "Disabling DCC list $lst was rejected"
done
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
