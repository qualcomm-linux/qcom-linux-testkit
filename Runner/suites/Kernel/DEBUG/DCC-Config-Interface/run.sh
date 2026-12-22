#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the DCC debugfs configuration interface: malformed instructions are
# rejected without leaving partial configuration, valid instructions round
# trip through config, the list enable state machine refuses invalid
# transitions and config_reset clears every list. The driver's default lists
# are restored afterwards.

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

TESTNAME="DCC-Config-Interface"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

LIST="auto"
ADDRESS=""

usage() {
    cat <<EOF
Usage: $0 [--list auto|N] [--address 0xADDR] [--help]

  --list     DCC link list used for the interface checks. auto (default)
             picks the highest unconfigured and disabled list.
  --address  Register address for the accepted-instruction and enable checks,
             programmed as a one-word AHB read. By default the GCC GPLL0 mode
             register found in the device tree is used. Without a GCC node,
             only the rejection and reset checks run.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --list|--address)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --list) LIST=$2 ;;
                --address) ADDRESS=$2 ;;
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
trap 'test_result_finish FAIL "DCC validation interrupted"' HUP INT TERM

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
        test_result_finish SKIP "Every DCC link list is configured or enabled, no free list is available for interface checks"
else
    [ -e "$DCC_DEV_DIR/$LIST/config" ] ||
        test_result_finish FAIL "DCC link list $LIST does not exist under $DCC_DEV_DIR"
    if [ -s "$OUT_DIR/snapshot/list-$LIST.config" ] || dcc_list_enabled "$LIST"; then
        test_result_finish FAIL "DCC link list $LIST is already configured or enabled, choose a free list"
    fi
fi
# An explicit address is programmed as a one-word read on the driver's
# default AHB bus, as is the GCC GPLL0 mode register used by default.
WORDS=1
BUS=ahb
if [ -z "$ADDRESS" ] && gcc=$(dcc_gcc_read); then
    read -r ADDRESS WORDS BUS <<EOF
$gcc
EOF
    log_info "Using the GCC GPLL0 mode read 'R $ADDRESS $WORDS $BUS'"
fi
# Rejected instructions never reach the hardware, so any address is valid
# for them. A safe address is needed only once a list is enabled.
PROBE_ADDR=${ADDRESS:-0x0}
SRAM_WORDS=$(($(wc -c <"$DCC_SRAM_DEV" 2>/dev/null || printf '0') / 4))
[ "$SRAM_WORDS" -gt 0 ] || test_result_finish FAIL "Cannot determine the DCC SRAM size from $DCC_SRAM_DEV"
CFG="$DCC_DEV_DIR/$LIST/config"
EN="$DCC_DEV_DIR/$LIST/enable"
log_info "Interface checks on list $LIST, SRAM $SRAM_WORDS words, address ${ADDRESS:-none}"

DCC_TOUCHED=1
if dcc_write "$EN" 1; then
    test_result_record FAIL "Enabling empty DCC list $LIST was accepted"
else
    test_result_record PASS "Enabling empty DCC list $LIST is rejected"
fi

# clear_rejected
# Remove instructions that should have been rejected before anything else
# runs. dcc_restore sees the changed list, disables every list, writes
# config_reset and replays the snapshot. Sets REJECT_LEAK so the
# accepted-instruction and enable checks never run after a leak.
REJECT_LEAK=0
clear_rejected() {
    REJECT_LEAK=1
    if dcc_restore "$OUT_DIR/snapshot"; then
        log_info "Invalid instructions cleared with config_reset, DCC lists restored"
    else
        test_result_finish FAIL "DCC lists could not be restored after invalid instructions were accepted, compare $OUT_DIR/snapshot with the current debugfs state"
    fi
}

# reject_instruction <description> <instruction>
# Record PASS when the config write fails and leaves the list empty.
reject_instruction() {
    if dcc_write "$CFG" "$2"; then
        test_result_record FAIL "$1 was accepted: '$2'"
        clear_rejected
    elif [ -n "$(cat "$CFG" 2>/dev/null)" ]; then
        test_result_record FAIL "$1 was rejected but left configuration: $(tr '\n' ';' <"$CFG")"
        clear_rejected
    else
        test_result_record PASS "$1 is rejected without partial configuration"
    fi
}
reject_instruction "Zero-length read" "R $PROBE_ADDR 0"
reject_instruction "Read longer than the SRAM" "R $PROBE_ADDR $((SRAM_WORDS + 1))"
reject_instruction "Unknown bus type" "R $PROBE_ADDR 1 xyz"
reject_instruction "Unknown instruction type" "X $PROBE_ADDR 1"
reject_instruction "Loop with more than ten addresses" \
    "L 2 11 $PROBE_ADDR $PROBE_ADDR $PROBE_ADDR $PROBE_ADDR $PROBE_ADDR $PROBE_ADDR $PROBE_ADDR $PROBE_ADDR $PROBE_ADDR $PROBE_ADDR $PROBE_ADDR"

if dcc_write "$DCC_DEBUGFS_ROOT/trigger" 2; then
    test_result_record FAIL "DCC trigger accepted the value 2"
else
    test_result_record PASS "DCC trigger rejects values other than 1"
fi

SRAM_FULL=0
# Set when the accepted-instruction or enable checks could not run.
coverage_skip=""
if [ "$REJECT_LEAK" -eq 1 ]; then
    test_result_record SKIP "Invalid instructions were accepted on list $LIST, accepted-instruction and enable checks were not run"
elif [ -n "$ADDRESS" ]; then
    expected=$(printf 'R 0x%x 0x%x %s' "$((ADDRESS))" "$WORDS" "$BUS")
    if dcc_write "$CFG" "R $ADDRESS $WORDS $BUS" && [ "$(cat "$CFG" 2>/dev/null)" = "$expected" ]; then
        test_result_record PASS "Read instruction round trips as '$expected'"
    else
        test_result_record FAIL "Read instruction 'R $ADDRESS $WORDS $BUS' reads back as '$(tr '\n' ';' <"$CFG")', expected '$expected'"
    fi
    if dcc_write "$EN" 1 && dcc_list_enabled "$LIST"; then
        test_result_record PASS "Configured DCC list $LIST enables"
        if dcc_write "$EN" 1; then
            test_result_record FAIL "Enabling the already enabled DCC list $LIST was accepted"
        else
            test_result_record PASS "Enabling an already enabled DCC list is rejected"
        fi
        if dcc_write "$EN" 0 && ! dcc_list_enabled "$LIST"; then
            test_result_record PASS "DCC list $LIST disables"
        else
            test_result_record FAIL "DCC list $LIST did not disable"
        fi
    elif dcc_read_sram "$OUT_DIR/sram-after-enable.bin" &&
         dcc_sram_cleared "$OUT_DIR/sram-after-enable.bin"; then
        SRAM_FULL=1
        log_info "The driver cleared DCC SRAM on enable, the enabled lists leave no room for list $LIST"
    else
        test_result_record FAIL "Configured DCC list $LIST could not be enabled"
    fi
else
    coverage_skip="No enabled qcom GCC node in the device tree and no --address, accepted-instruction and enable checks were not run, pass --address with a register that is safe to read"
    test_result_record SKIP "$coverage_skip"
fi

# config_reset clears every list, so disable all lists first and verify the
# reset before the snapshot is replayed.
for lst in $(dcc_lists); do
    if dcc_list_enabled "$lst"; then
        dcc_write "$DCC_DEV_DIR/$lst/enable" 0 ||
            test_result_record FAIL "Disabling DCC list $lst before config_reset was rejected"
    fi
done
if dcc_write "$DCC_DEBUGFS_ROOT/config_reset" 1; then
    left=""
    for lst in $(dcc_lists); do
        [ -n "$(cat "$DCC_DEV_DIR/$lst/config" 2>/dev/null)" ] && left="$left $lst"
    done
    if [ -z "$left" ]; then
        test_result_record PASS "config_reset clears every DCC list"
    else
        test_result_record FAIL "config_reset left configuration in lists:$left"
    fi
else
    test_result_record FAIL "DCC config_reset write was rejected"
fi

if dcc_restore "$OUT_DIR/snapshot"; then
    DCC_TOUCHED=0
    test_result_record PASS "DCC link lists match the pre-test configuration"
    if [ "$SRAM_FULL" -eq 1 ]; then
        coverage_skip="DCC SRAM is full with the kernel default lists enabled, the enable checks for list $LIST could not run"
        test_result_record SKIP "$coverage_skip"
    fi
else
    test_result_record FAIL "DCC link lists could not be restored, compare $OUT_DIR/snapshot with the current debugfs state"
    [ "$SRAM_FULL" -eq 0 ] ||
        test_result_record FAIL "Configured DCC list $LIST could not be enabled because DCC SRAM is full"
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    {
        grep -E 'Unable to handle kernel|Oops|BUG:' "$OUT_DIR/kernel-during-test.log"
        grep -Ei 'dcc.*(busy|Read access error|Programming error)' "$OUT_DIR/kernel-during-test.log"
    } >"$OUT_DIR/kernel-faults.log"
    if [ -s "$OUT_DIR/kernel-faults.log" ]; then
        test_result_record FAIL "Kernel logged DCC faults during the test, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, DCC driver messages during the test were not checked"
fi

# The rejection and reset checks alone do not cover the interface.
[ -z "$coverage_skip" ] || test_result_finish_skip_unless_failed "$coverage_skip"
test_result_finish
