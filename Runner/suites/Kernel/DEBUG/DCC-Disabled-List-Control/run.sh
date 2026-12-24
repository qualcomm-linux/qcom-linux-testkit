#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Negative control for the DCC software trigger: a programmed but disabled
# link list must capture nothing. The list is programmed and left disabled,
# the software trigger is fired, and the SRAM must stay byte for byte as it
# was. The same list is then enabled and must capture, then disabled again.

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

TESTNAME="DCC-Disabled-List-Control"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

LIST="auto"
ADDRESS=""
WORDS=""
TRIGGERS=5

usage() {
    cat <<EOF2
Usage: $0 [--list auto|N] [--address 0xADDR] [--words N] [--triggers N] [--help]

  --list      DCC link list to program. auto (default) picks the highest
              unconfigured and disabled list.
  --address   Register address to capture over the AHB bus. By default one
              word of the GCC GPLL0 mode register, found in the device tree.
  --words     32-bit words to capture with --address, 1 to 127, default 1.
  --triggers  Software triggers fired while the list is disabled, 1 to 100,
              default 5.
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --list|--address|--words|--triggers)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --list) LIST=$2 ;;
                --address) ADDRESS=$2 ;;
                --words) WORDS=$2 ;;
                --triggers) TRIGGERS=$2 ;;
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
case "$LIST" in
    auto) ;;
    ''|*[!0-9]*) test_result_finish FAIL "--list must be auto or a list number, got '$LIST'" ;;
esac
case "$ADDRESS" in
    ''|0x[0-9a-fA-F]*) ;;
    *) test_result_finish FAIL "--address must be a 0x-prefixed hexadecimal address, got '$ADDRESS'" ;;
esac
case "$ADDRESS" in
    0x*[!0-9a-fA-F]*|0x) test_result_finish FAIL "--address must be a 0x-prefixed hexadecimal address, got '$ADDRESS'" ;;
esac
case "$WORDS" in
    '') ;;
    *[!0-9]*|0) test_result_finish FAIL "--words must be an integer from 1 to 127, got '$WORDS'" ;;
    *) [ "$WORDS" -le 127 ] || test_result_finish FAIL "--words must be at most 127, got $WORDS" ;;
esac
case "$TRIGGERS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--triggers must be an integer from 1 to 100, got '$TRIGGERS'" ;;
    *) [ "$TRIGGERS" -le 100 ] || test_result_finish FAIL "--triggers must be at most 100, got $TRIGGERS" ;;
esac
if [ -n "$WORDS" ] && [ -z "$ADDRESS" ] && [ "$WORDS" -ne 1 ]; then
    test_result_finish FAIL "--words $WORDS needs --address: the default GCC GPLL0 mode register is captured as one word"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat cmp sort tr sed mkdir wc; then
    test_result_finish SKIP "Image-provided utilities for DCC validation are unavailable (awk od cat cmp sort tr sed mkdir wc)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Selection: list=$LIST address=${ADDRESS:-gcc} words=${WORDS:-1} triggers=$TRIGGERS"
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
trap 'test_result_finish FAIL "DCC disabled-list control interrupted"' HUP INT TERM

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
        test_result_finish SKIP "Every DCC link list is configured or enabled, no free list is available for the disabled-list control"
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
    read -r ADDRESS WORDS BUS <<EOF3
$gcc
EOF3
fi
[ -n "$WORDS" ] || WORDS=1
log_info "Test list $LIST reads $WORDS word(s) at $ADDRESS on $BUS"

# A software trigger runs every enabled list, and the kernel default lists
# read registers that are not safe at runtime: disable them (dcc_restore
# re-enables them) so the trigger touches only the test list.
DCC_TOUCHED=1
default_lists=$(dcc_disable_enabled_lists) ||
    test_result_finish FAIL "Cannot disable the kernel default DCC lists before the control"
[ -z "$default_lists" ] ||
    log_info "Disabled the kernel default DCC lists $default_lists, they are restored afterwards"
dcc_write "$DCC_DEBUGFS_ROOT/config_reset" 1 ||
    test_result_finish FAIL "DCC config_reset was rejected, the SRAM placement of the disabled lists cannot be released"

# Step 1: program the list and leave it disabled.
SRAM="$OUT_DIR/sram"
dcc_read_sram "$SRAM-baseline.bin" ||
    test_result_finish FAIL "Cannot read $DCC_SRAM_DEV before programming list $LIST"
dcc_program_read "$LIST" "$ADDRESS" "$WORDS" "$BUS" >"$OUT_DIR/config.txt" ||
    test_result_finish FAIL "$DCC_REASON"
log_info "[STEP 1] list $LIST programmed with '$(cat "$OUT_DIR/config.txt")'"
if dcc_list_enabled "$LIST"; then
    test_result_finish FAIL "DCC list $LIST reads enabled after only a config write, it must stay disabled until enable is written"
fi
test_result_record PASS "DCC list $LIST accepted the instruction and stays disabled"
dcc_read_sram "$SRAM-programmed.bin" ||
    test_result_finish FAIL "Cannot read $DCC_SRAM_DEV after programming list $LIST"
diff_prog=$(dcc_sram_diff_words "$SRAM-baseline.bin" "$SRAM-programmed.bin")
log_info "[STEP 1] SRAM words changed by programming the disabled list: $diff_prog (fill words $(dcc_poison_words "$SRAM-programmed.bin"), first live word $(dcc_first_live_word "$SRAM-programmed.bin"))"
if [ "$diff_prog" -ne 0 ]; then
    dcc_sram_log_changes "$SRAM-baseline.bin" "$SRAM-programmed.bin" "program"
    test_result_record FAIL "Programming disabled list $LIST changed $diff_prog SRAM words, the driver must write the SRAM only when a list is enabled"
else
    test_result_record PASS "Programming disabled list $LIST left the SRAM unchanged"
fi

# Step 2: trigger with the list disabled.
n=0
trig_fail=0
trig_changed=0
while [ "$n" -lt "$TRIGGERS" ]; do
    n=$((n + 1))
    if ! dcc_write "$DCC_DEBUGFS_ROOT/trigger" 1; then
        trig_fail=$((trig_fail + 1))
        log_info "[STEP 2] trigger $n: rejected"
        continue
    fi
    if ! dcc_read_sram "$SRAM-disabled-$n.bin"; then
        trig_fail=$((trig_fail + 1))
        log_info "[STEP 2] trigger $n: SRAM unreadable"
        continue
    fi
    d=$(dcc_sram_diff_words "$SRAM-programmed.bin" "$SRAM-disabled-$n.bin")
    log_info "[STEP 2] trigger $n: ok, SRAM words changed vs before the trigger: $d"
    if [ "$d" -ne 0 ]; then
        trig_changed=$((trig_changed + 1))
        [ "$trig_changed" -ne 1 ] || dcc_sram_log_changes "$SRAM-programmed.bin" "$SRAM-disabled-$n.bin" "disabled-trigger"
    fi
done
if [ "$trig_fail" -ne 0 ]; then
    test_result_record FAIL "$trig_fail of $TRIGGERS software triggers failed with only disabled list $LIST configured"
else
    test_result_record PASS "$TRIGGERS software triggers succeeded with list $LIST disabled"
fi
if [ "$trig_changed" -ne 0 ]; then
    test_result_record FAIL "Data was captured for disabled list $LIST: SRAM changed after $trig_changed of $TRIGGERS software triggers"
else
    test_result_record PASS "No SRAM word changed over $TRIGGERS software triggers with list $LIST disabled"
fi
dcc_list_enabled "$LIST" &&
    test_result_record FAIL "DCC list $LIST reads enabled after the disabled-list triggers"
got=$(cat "$DCC_DEV_DIR/$LIST/config" 2>/dev/null)
[ "$got" = "$(cat "$OUT_DIR/config.txt")" ] ||
    test_result_record FAIL "DCC list $LIST config changed to '$got' during the disabled-list triggers"

# Step 3: enable the same list and capture.
dcc_enable_list "$LIST"
rc=$?
if [ "$rc" -eq 3 ]; then
    test_result_finish_skip_unless_failed "$DCC_REASON"
elif [ "$rc" -ne 0 ]; then
    if dcc_read_sram "$SRAM-enable-failed.bin" && dcc_sram_cleared "$SRAM-enable-failed.bin"; then
        test_result_finish_skip_unless_failed "DCC SRAM has no room for list $LIST ($WORDS words), the driver cleared it on enable"
    fi
    test_result_finish FAIL "$DCC_REASON"
fi
dcc_list_enabled "$LIST" ||
    test_result_finish FAIL "DCC list $LIST does not read enabled after enable"
ready=$(tr -d '\0\n' <"$DCC_DEBUGFS_ROOT/ready" 2>/dev/null || printf 'unreadable')
[ "$ready" = "Y" ] ||
    test_result_finish FAIL "DCC is not ready after enabling list $LIST (ready=$ready)"
dcc_read_sram "$SRAM-enabled.bin" ||
    test_result_finish FAIL "Cannot read $DCC_SRAM_DEV before the capture trigger"
poison_before=$(dcc_poison_words "$SRAM-enabled.bin")
log_info "[STEP 3] list $LIST enabled, fill words $poison_before, first live word $(dcc_first_live_word "$SRAM-enabled.bin")"
dcc_write "$DCC_DEBUGFS_ROOT/trigger" 1 ||
    test_result_finish FAIL "DCC software trigger failed with list $LIST enabled, the engine stayed busy or reported a bus access error for $ADDRESS"
dcc_read_sram "$SRAM-captured.bin" ||
    test_result_finish FAIL "Cannot read $DCC_SRAM_DEV after the capture trigger"
captured=$((poison_before - $(dcc_poison_words "$SRAM-captured.bin")))
dcc_sram_log_changes "$SRAM-enabled.bin" "$SRAM-captured.bin" "capture"
log_info "[STEP 3] words written by the capture: $captured, expected at least $WORDS"
if [ "$captured" -lt "$WORDS" ]; then
    test_result_record FAIL "The enabled list $LIST replaced only $captured fill words, expected at least $WORDS: the control passed because nothing captured, not because the list was disabled"
else
    test_result_record PASS "Enabled list $LIST captured $captured words from $ADDRESS"
fi

# Step 4: disable again, a trigger must not touch the captured data.
dcc_write "$DCC_DEV_DIR/$LIST/enable" 0 ||
    test_result_record FAIL "Disabling DCC list $LIST was rejected"
if dcc_list_enabled "$LIST"; then
    test_result_record FAIL "DCC list $LIST still reads enabled after disable"
fi
if dcc_write "$DCC_DEBUGFS_ROOT/trigger" 1 && dcc_read_sram "$SRAM-redisabled.bin"; then
    d=$(dcc_sram_diff_words "$SRAM-captured.bin" "$SRAM-redisabled.bin")
    log_info "[STEP 4] SRAM words changed by a trigger after disable: $d"
    if [ "$d" -ne 0 ]; then
        test_result_record FAIL "A trigger after disabling list $LIST changed $d SRAM words, a disabled list must capture nothing"
    else
        test_result_record PASS "A trigger after disabling list $LIST left the SRAM unchanged"
    fi
else
    test_result_record FAIL "The software trigger or SRAM read failed after disabling list $LIST"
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
        test_result_record FAIL "Kernel logged DCC errors during the control, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, DCC driver messages during the control were not checked"
fi

test_result_finish
