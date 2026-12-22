#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate DCC capture: program a free link list with register reads, enable
# it, issue a software trigger and verify the DCC engine stored the captured
# words in its SRAM. The driver's default lists are restored afterwards.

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

TESTNAME="DCC-Software-Trigger-Capture"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

LIST="auto"
ADDRESS=""
WORDS=""

usage() {
    cat <<EOF
Usage: $0 [--list auto|N] [--address 0xADDR] [--words N] [--help]

  --list     DCC link list to program. auto (default) picks the highest
             unconfigured and disabled list.
  --address  Register address to capture over the AHB bus. By default one
             word of the GCC GPLL0 mode register, found in the device tree, is
             captured. Without a GCC node the test reports SKIP because no
             safe address is known.
  --words    32-bit words to capture with --address, 1 to 127, default 1.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --list|--address|--words)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --list) LIST=$2 ;;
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
# The default GCC GPLL0 mode read is always one word, so only --words 1 fits it.
if [ -n "$WORDS" ] && [ -z "$ADDRESS" ] && [ "$WORDS" -ne 1 ]; then
    test_result_finish FAIL "--words $WORDS needs --address: the default GCC GPLL0 mode register is captured as one word"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat cmp sort tr mkdir; then
    test_result_finish SKIP "Image-provided utilities for DCC validation are unavailable (awk od cat cmp sort tr mkdir)"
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
trap 'test_result_finish FAIL "DCC validation interrupted"' HUP INT TERM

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

# Both an explicit address and the GCC GPLL0 mode register are read on the
# driver's default AHB bus.
BUS=ahb
if [ -z "$ADDRESS" ]; then
    gcc=$(dcc_gcc_read) ||
        test_result_finish SKIP "No enabled qcom GCC node in the device tree, so no register is known to be safe for a runtime DCC capture, pass --address with one"
    read -r ADDRESS WORDS BUS <<EOF
$gcc
EOF
    log_info "Capturing the GCC GPLL0 mode register $ADDRESS on $BUS"
fi
[ -n "$WORDS" ] || WORDS=1
EXPECTED_CONFIG=$(printf 'R 0x%x 0x%x %s' "$((ADDRESS))" "$WORDS" "$BUS")
log_info "Test list $LIST, instruction: $EXPECTED_CONFIG"

# A software trigger runs every enabled list. The kernel default lists are
# meant for crash-time capture and read registers that are not safe at
# runtime: triggering them reset lemans, monaco, kodiak, pakala and shikra
# boards. Disable them so the trigger runs only the test list. dcc_restore
# re-enables them from the snapshot.
DCC_TOUCHED=1
default_lists=""
for lst in $(dcc_lists); do
    dcc_list_enabled "$lst" || continue
    dcc_write "$DCC_DEV_DIR/$lst/enable" 0 ||
        test_result_finish FAIL "Cannot disable kernel default DCC list $lst before the test capture"
    default_lists="$default_lists $lst"
done
[ -z "$default_lists" ] ||
    log_info "Disabled the kernel default DCC lists$default_lists for the capture, they are restored afterwards"
# dcc_disable() does not give a list's SRAM back: dcc_emit_config() keeps
# placing new lists after the space of every list enabled since the last
# config_reset (qualcomm-linux/kernel#1722). Only config_reset rewinds the
# placement, and it deletes every list's configuration, which dcc_restore
# replays from the snapshot. With no list enabled it is safe here.
dcc_write "$DCC_DEBUGFS_ROOT/config_reset" 1 ||
    test_result_finish FAIL "DCC config_reset was rejected, the SRAM placement of the disabled lists cannot be released before the test capture"
log_info "Wrote config_reset so list $LIST is placed at the start of the DCC SRAM"

if ! dcc_write "$DCC_DEV_DIR/$LIST/config" "R $ADDRESS $WORDS $BUS"; then
    test_result_finish FAIL "DCC list $LIST rejected the read instruction 'R $ADDRESS $WORDS $BUS'"
fi
got_config=$(cat "$DCC_DEV_DIR/$LIST/config" 2>/dev/null)
if [ "$got_config" != "$EXPECTED_CONFIG" ]; then
    test_result_finish FAIL "DCC list $LIST config reads '$got_config', expected '$EXPECTED_CONFIG'"
fi
test_result_record PASS "DCC list $LIST accepted and reports '$EXPECTED_CONFIG'"

if ! dcc_write "$DCC_DEV_DIR/$LIST/enable" 1; then
    # The driver clears the whole SRAM when the lists no longer fit in it.
    if dcc_read_sram "$OUT_DIR/sram-after-enable.bin" &&
       dcc_sram_cleared "$OUT_DIR/sram-after-enable.bin"; then
        if dcc_restore "$OUT_DIR/snapshot"; then
            DCC_TOUCHED=0
            test_result_record PASS "DCC link lists match the pre-test configuration"
            test_result_finish SKIP "DCC SRAM ($(wc -c <"$OUT_DIR/sram-after-enable.bin" | tr -d ' ') bytes) has no room for list $LIST ($WORDS words) even with every list disabled and config_reset written"
        fi
        test_result_finish FAIL "DCC SRAM is full and the link lists could not be restored, compare $OUT_DIR/snapshot with the current debugfs state"
    fi
    test_result_finish FAIL "Enabling DCC list $LIST was rejected, see the kernel log for qcom-dcc programming errors"
fi
dcc_list_enabled "$LIST" ||
    test_result_finish FAIL "DCC list $LIST does not read enabled after enable"
ready=$(tr -d '\0\n' <"$DCC_DEBUGFS_ROOT/ready" 2>/dev/null || printf 'unreadable')
[ "$ready" = "Y" ] ||
    test_result_finish FAIL "DCC is not ready to capture after enabling list $LIST (ready=$ready)"

dcc_read_sram "$OUT_DIR/sram-before-trigger.bin" ||
    test_result_finish FAIL "Cannot read $DCC_SRAM_DEV before the software trigger"
poison_before=$(dcc_poison_words "$OUT_DIR/sram-before-trigger.bin")
sram_bytes=$(wc -c <"$OUT_DIR/sram-before-trigger.bin" | tr -d ' ')
log_info "SRAM $sram_bytes bytes, fill-pattern words before trigger: $poison_before"

if ! dcc_write "$DCC_DEBUGFS_ROOT/trigger" 1; then
    test_result_finish FAIL "DCC software trigger failed with list $LIST enabled, the engine stayed busy or reported a bus access error for $ADDRESS"
fi
dcc_read_sram "$OUT_DIR/sram-after-trigger.bin" ||
    test_result_finish FAIL "Cannot read $DCC_SRAM_DEV after the software trigger"
poison_after=$(dcc_poison_words "$OUT_DIR/sram-after-trigger.bin")
captured=$((poison_before - poison_after))
log_info "Fill-pattern words after trigger: $poison_after, words written by the capture: $captured"
if cmp -s "$OUT_DIR/sram-before-trigger.bin" "$OUT_DIR/sram-after-trigger.bin"; then
    test_result_record FAIL "DCC SRAM is unchanged after the software trigger, no data was captured"
elif [ "$captured" -lt "$WORDS" ]; then
    test_result_record FAIL "DCC capture replaced only $captured fill-pattern words, expected at least $WORDS for list $LIST"
else
    test_result_record PASS "Software trigger captured $WORDS words from $ADDRESS into DCC SRAM ($captured fill words replaced)"
fi

if dcc_write "$DCC_DEBUGFS_ROOT/trigger" 1; then
    test_result_record PASS "A second software trigger completed with list $LIST enabled"
else
    test_result_record FAIL "A second software trigger failed with list $LIST enabled"
fi

dcc_write "$DCC_DEV_DIR/$LIST/enable" 0 ||
    test_result_record FAIL "Disabling DCC list $LIST was rejected"
if dcc_list_enabled "$LIST"; then
    test_result_record FAIL "DCC list $LIST still reads enabled after disable"
fi
if dcc_restore "$OUT_DIR/snapshot"; then
    DCC_TOUCHED=0
    test_result_record PASS "DCC link lists match the pre-test configuration"
else
    test_result_record FAIL "DCC link lists could not be restored, compare $OUT_DIR/snapshot with the current debugfs state"
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    {
        grep -E 'Unable to handle kernel|Oops|BUG:' "$OUT_DIR/kernel-during-test.log"
        grep -Ei 'dcc.*(error|busy|invalid|malformed)' "$OUT_DIR/kernel-during-test.log"
    } >"$OUT_DIR/kernel-faults.log"
    if [ -s "$OUT_DIR/kernel-faults.log" ]; then
        test_result_record FAIL "Kernel logged DCC errors during the test, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, DCC driver messages during the test were not checked"
fi

test_result_finish
