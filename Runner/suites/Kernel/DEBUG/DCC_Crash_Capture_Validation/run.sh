#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# DCC_Crash_Capture_Validation: phased reset suite. The arm phase programs two
# DCC link lists (dual link) that read known registers, proves them with a
# software trigger and records where the driver placed them in the DCC SRAM.
# The trigger phase crashes (sysrq-c panic) or warm-resets the board so the
# hardware trigger fires, and the verify phase in the next boot reads the SRAM
# back and checks that it still holds both lists and their captured words.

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

TESTNAME="DCC_Crash_Capture_Validation"
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

PHASE="${PHASE:-auto}"
STATE_DIR="${STATE_DIR:-/var/tmp/DCC_Crash_Capture_Validation}"
TRIGGER="${TRIGGER:-auto}"
ADDRESS_A="${ADDRESS_A:-}"
ADDRESS_B="${ADDRESS_B:-}"
REBOOT_DELAY="${REBOOT_DELAY:-20}"
PANIC_TIMEOUT="${PANIC_TIMEOUT:-5}"
REBOOT_WAIT="${REBOOT_WAIT:-180}"
ARG_ERROR=""

usage() {
    cat <<EOT
Usage: $0 [--phase arm|trigger|verify|auto] [--state-dir DIR]
          [--trigger auto|warm|cold|panic] [--address-a 0xADDR] [--address-b 0xADDR]
          [--reboot-delay SEC] [--panic-timeout SEC] [--reboot-wait SEC]
          [--help]

  DESTRUCTIVE: the trigger phase crashes or resets the target.
  arm      program two DCC link lists with known register reads, prove them
           with a software trigger, record their SRAM placement in --state-dir.
  trigger  schedule the reset after --reboot-delay seconds and return.
           auto/warm: echo warm > /sys/kernel/reboot/mode and an orderly
           reboot (a firmware warm reset, which keeps the DCC SRAM powered);
           cold: sysrq-b with the default reboot mode; panic: sysrq-c (LAVA
           ends a job whose boot action sees "Kernel panic" unless it ignores
           kernel messages). After an arm SKIP or FAIL it schedules a plain
           reboot so the verify phase runs after a boot and reports the arm
           result.
  verify   run after the boot: the boot_id changed and the SRAM still holds
           both lists and their captured words.
  auto     verify when the trigger phase ran for the armed lists, else arm
           (default). An armed state whose trigger never ran is discarded.
  --address-a/--address-b  registers to capture on the AHB bus. Default: the
           GCC GPLL0 mode register of the runtime device tree and the register
           0x10 above it.
Standalone: --phase arm, --phase trigger, then after the boot --phase verify.
EOT
}

dcr_need() {
    [ "$2" -ge 2 ] || ARG_ERROR="$1 needs a value"
    [ "$2" -ge 2 ]
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --phase) dcr_need "$1" "$#" || break; PHASE="$2"; shift 2 ;;
        --state-dir) dcr_need "$1" "$#" || break; STATE_DIR="$2"; shift 2 ;;
        --trigger) dcr_need "$1" "$#" || break; TRIGGER="$2"; shift 2 ;;
        --address-a) dcr_need "$1" "$#" || break; ADDRESS_A="$2"; shift 2 ;;
        --address-b) dcr_need "$1" "$#" || break; ADDRESS_B="$2"; shift 2 ;;
        --reboot-delay) dcr_need "$1" "$#" || break; REBOOT_DELAY="$2"; shift 2 ;;
        --panic-timeout) dcr_need "$1" "$#" || break; PANIC_TIMEOUT="$2"; shift 2 ;;
        --reboot-wait) dcr_need "$1" "$#" || break; REBOOT_WAIT="$2"; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) ARG_ERROR="Unsupported option: $1, see --help"; break ;;
    esac
done

# dcr_num NAME VALUE MIN MAX: validate a decimal option
dcr_num() {
    case "$2" in
        ''|*[!0-9]*) ARG_ERROR="$1 must be a decimal, got '$2'"; return 1 ;;
    esac
    [ "${#2}" -le 6 ] && [ "$2" -ge "$3" ] && [ "$2" -le "$4" ] && return 0
    ARG_ERROR="$1 must be between $3 and $4, got '$2'"
    return 1
}
# dcr_hex NAME VALUE: validate an empty or 0x-prefixed hexadecimal address
dcr_hex() {
    case "$2" in
        '') return 0 ;;
        0x[0-9a-fA-F]*) ;;
        *) ARG_ERROR="$1 must be a 0x-prefixed hexadecimal address, got '$2'"; return 1 ;;
    esac
    case "$2" in
        0x*[!0-9a-fA-F]*) ARG_ERROR="$1 must be a 0x-prefixed hexadecimal address, got '$2'"; return 1 ;;
    esac
    return 0
}
if [ -z "$ARG_ERROR" ]; then
    case "$PHASE" in
        arm|verify|trigger|auto) ;;
        *) ARG_ERROR="Unsupported --phase $PHASE, use arm, verify, trigger or auto" ;;
    esac
    case "$TRIGGER" in
        auto|warm|cold|panic) ;;
        *) [ -n "$ARG_ERROR" ] || ARG_ERROR="--trigger must be auto, warm, cold or panic, got '$TRIGGER'" ;;
    esac
fi
if [ -z "$ARG_ERROR" ]; then
    dcr_num --reboot-delay "$REBOOT_DELAY" 0 3600 &&
        dcr_num --panic-timeout "$PANIC_TIMEOUT" 1 600 &&
        dcr_num --reboot-wait "$REBOOT_WAIT" 1 3600 &&
        dcr_hex --address-a "$ADDRESS_A" &&
        dcr_hex --address-b "$ADDRESS_B"
fi
case "$STATE_DIR" in
    /*) ;;
    *) STATE_DIR="$(pwd)/$STATE_DIR" ;;
esac
STATE_FILE="$STATE_DIR/state.env"

# --- trigger phase: no result file, only the scheduled reset -------------------
if [ -n "$ARG_ERROR" ] && [ "$PHASE" = trigger ]; then
    log_fail "Trigger step not run, invalid or incomplete argument: $ARG_ERROR"
    exit 1
fi
# The reset is requested only for a capture armed in this boot whose reset
# was not requested yet, so a stale or failed state never crashes the board.
if [ -z "$ARG_ERROR" ] && [ "$PHASE" = trigger ]; then
    tr_pending=$(state_file_get "$STATE_FILE" pending)
    tr_armed=$(state_file_get "$STATE_FILE" boot_id)
    tr_done=$(state_file_get "$STATE_FILE" triggered_boot)
    tr_boot=$(boot_identity)
    log_info "Trigger check: state $STATE_FILE pending=${tr_pending:-none} armed boot_id=${tr_armed:-none} triggered boot_id=${tr_done:-none} current boot_id=$tr_boot"
    tr_arm=$(state_file_get "$STATE_FILE" arm_result)
    if [ -n "$tr_arm" ] && [ "$tr_armed" = "$tr_boot" ] && [ -z "$tr_done" ]; then
        # The reboot layout waits for a boot after this step: give it one
        # without a capture, the verify phase reports the recorded arm result.
        log_info "The arm phase ended $tr_arm in this boot ($(state_file_get "$STATE_FILE" arm_reason)), requesting a plain reboot so the verify phase reports it after the boot"
        state_file_set "$STATE_FILE" triggered_boot "$tr_boot" || exit 1
        state_file_set "$STATE_FILE" trigger_mode warm || exit 1
        sync
        schedule_target_reset warm "$REBOOT_DELAY" "$PANIC_TIMEOUT" "$STATE_DIR/trigger.log" || exit 1
        state_file_set "$STATE_FILE" reboot_mode "$TARGET_RESET_REBOOT_MODE" || true
        exit 0
    fi
    if [ "$tr_pending" != 1 ]; then
        log_info "No armed crash capture is pending (pending=${tr_pending:-none}), not resetting the target"
        exit 0
    fi
    if [ -n "$tr_done" ]; then
        log_info "A reset was already requested for this capture in boot $tr_done, not resetting the target again"
        exit 0
    fi
    if [ "$tr_armed" != "$tr_boot" ]; then
        log_info "The capture was armed in boot $tr_armed, not in the current boot $tr_boot: its lists are not programmed now, not resetting the target"
        exit 0
    fi
    mode=$TRIGGER
    dl=$(qcom_scm_download_mode_state)
    # auto is a warm reset: an orderly reboot in reboot mode warm. sysrq-b
    # keeps the cold reboot mode (a PMIC hard reset that powers the SRAM
    # down) and a panic prints "Kernel panic - not syncing", which ends a
    # LAVA job in the following boot action.
    [ "$mode" != auto ] || mode=warm
    log_info "Trigger mode: $mode (requested $TRIGGER), qcom_scm download_mode=$dl"
    if [ "$dl" != off ] && [ "$mode" != warm ]; then
        log_warn "download_mode=$dl: the unclean $mode reset skips the qcom_scm shutdown and may stop in a dump mode that needs a host to recover the board"
    fi
    state_file_set "$STATE_FILE" trigger_mode "$mode" || exit 1
    state_file_set "$STATE_FILE" triggered_boot "$tr_boot" || exit 1
    sync
    if ! schedule_target_reset "$mode" "$REBOOT_DELAY" "$PANIC_TIMEOUT" "$STATE_DIR/trigger.log"; then
        state_file_set "$STATE_FILE" triggered_boot "" || true
        log_fail "Cannot schedule the $mode reset (log $STATE_DIR/trigger.log not writable)"
        exit 1
    fi
    state_file_set "$STATE_FILE" reboot_mode "$TARGET_RESET_REBOOT_MODE" || true
    exit 0
fi

RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM
# The boot identity and the exit hook come first, so every arm exit, an
# argument error included, records its result for the trigger and verify steps.
CUR_BOOT=$(boot_identity)
DCC_TOUCHED=0
# cleanup
# Restore the driver default DCC lists when the arm phase stopped before the
# crash capture was armed, or when verify found no reset.
cleanup() {
    cleanup_rc=0
    if [ "$DCC_TOUCHED" -eq 1 ]; then
        if dcc_restore "$STATE_DIR/snapshot"; then
            DCC_TOUCHED=0
            log_info "DCC link lists restored to the pre-test configuration"
        else
            log_fail "DCC link lists differ from the pre-test snapshot in $STATE_DIR/snapshot (enabled now: $(dcc_enabled_lists))"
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
# dcr_record_arm_outcome: after a non-PASS arm, keep its verdict and reason in
# the state so the trigger step can give the reboot layout its boot and the
# verify phase can report the arm result instead of a missing state.
DCR_KEEP_STATE=0
dcr_record_arm_outcome() {
    [ "$DCR_KEEP_STATE" -eq 0 ] || return 0
    case "$PHASE" in
        arm) ;;
        auto)
            # Unresolved auto: never overwrite a capture that awaits verify.
            [ "$(state_file_get "$STATE_FILE" pending)" = 1 ] &&
                [ -n "$(state_file_get "$STATE_FILE" triggered_boot)" ] && return 0
            ;;
        *) return 0 ;;
    esac
    case "${TEST_RESULT_FINAL_STATUS:-}" in
        SKIP|FAIL) ;;
        *) return 0 ;;
    esac
    dro_reason=$(printf '%s' "${test_result_message:-}" | tr '\n' ' ' | cut -c1-400)
    mkdir -p "$STATE_DIR" 2>/dev/null || true
    printf 'boot_id=%s\narm_result=%s\narm_reason=%s\npending=0\n' \
        "$CUR_BOOT" "$TEST_RESULT_FINAL_STATUS" "$dro_reason" >"$STATE_FILE" 2>/dev/null ||
        log_warn "Cannot record the arm result in $STATE_FILE"
}
trap 'cleanup; dcr_record_arm_outcome' 0
log_info "------------------- Starting $TESTNAME Testcase ----------------------------"
if [ -n "$ARG_ERROR" ]; then
    usage
    test_result_finish FAIL "Invalid or incomplete argument: $ARG_ERROR"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat cmp sort tr mkdir sed grep wc; then
    test_result_finish SKIP "Image-provided utilities for DCC validation are unavailable (awk od cat cmp sort tr mkdir sed grep wc)"
fi
mkdir -p "$STATE_DIR" || test_result_finish FAIL "Cannot create --state-dir $STATE_DIR"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

# Seed the clock so console and evidence timestamps correlate across the
# reset; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020 (date: $(date '+%F %T')); durations stay monotonic"
wait_for_time_sync "${TIME_SYNC_WAIT:-20}" || log_info "System clock is not synchronized (date: $(date '+%F %T')); durations stay monotonic"

# Freshness of a pending capture is decided by boot identity, never by wall
# clock age (the target clock steps at time sync): the trigger phase records
# the boot it reset, which must be the boot the lists were armed in.
ST_PENDING=$(state_file_get "$STATE_FILE" pending)
ST_ARMED=$(state_file_get "$STATE_FILE" boot_id)
ST_TRIG=$(state_file_get "$STATE_FILE" triggered_boot)
log_info "State $STATE_FILE: pending=${ST_PENDING:-none} armed boot_id=${ST_ARMED:-none} at $(state_file_get "$STATE_FILE" armed_at) triggered boot_id=${ST_TRIG:-none} trigger mode=$(state_file_get "$STATE_FILE" trigger_mode) current boot_id=$CUR_BOOT"
if [ "$PHASE" = auto ]; then
    PHASE=arm
    if [ "$ST_PENDING" = 1 ] && [ -n "$ST_TRIG" ] && [ "$ST_TRIG" = "$ST_ARMED" ]; then
        PHASE=verify
    elif [ "$ST_PENDING" = 1 ]; then
        log_warn "Pending capture discarded: the trigger phase never ran in the armed boot $ST_ARMED (triggered_boot=${ST_TRIG:-none}), arming a new run"
    fi
fi

REARM_SAME_BOOT=0
if [ "$PHASE" = arm ]; then
    if [ "$ST_PENDING" = 1 ] && [ "$ST_ARMED" = "$CUR_BOOT" ]; then
        if [ -n "$ST_TRIG" ]; then
            DCR_KEEP_STATE=1
            test_result_finish FAIL "A $(state_file_get "$STATE_FILE" trigger_mode) reset requested in this boot ($CUR_BOOT) is still pending: run --phase verify or wait for the reset before arming again"
        fi
        # The earlier arm of this boot left its lists enabled: keep its
        # pre-test snapshot and boot baseline, they hold the driver defaults.
        REARM_SAME_BOOT=1
        state_file_set "$STATE_FILE" pending 0 ||
            test_result_finish FAIL "Cannot update $STATE_FILE before re-arming"
        rm -f "$STATE_DIR/trigger.log" "$STATE_DIR/captured.txt"
    else
        rm -f "$STATE_FILE" "$STATE_DIR/trigger.log" "$STATE_DIR/captured.txt" "$STATE_DIR/sram-boot-default.bin" "$STATE_DIR/sram-armed-final.bin"
        rm -rf "$STATE_DIR/snapshot"
    fi
elif [ "$ST_ARMED" != "$CUR_BOOT" ] && [ "$ST_PENDING" = 1 ]; then
    # A new boot verifies once: clear the pending flag before any early exit,
    # so the trigger step can never reset the board again for this state.
    state_file_set "$STATE_FILE" pending 0 ||
        test_result_finish FAIL "Cannot update $STATE_FILE, the pending capture would be verified again"
fi
log_info "Tunables: PHASE=$PHASE STATE_DIR=$STATE_DIR TRIGGER=$TRIGGER ADDRESS_A=${ADDRESS_A:-auto} ADDRESS_B=${ADDRESS_B:-auto} REBOOT_DELAY=$REBOOT_DELAY PANIC_TIMEOUT=$PANIC_TIMEOUT REBOOT_WAIT=$REBOOT_WAIT re-arm in the armed boot=$REARM_SAME_BOOT"
log_info "Kernel: $(uname -r), cmdline: $(cat /proc/cmdline 2>/dev/null)"


dcc_locate
case $? in
    0) ;;
    2) test_result_finish SKIP "$DCC_REASON" ;;
    *) test_result_finish FAIL "$DCC_REASON" ;;
esac
log_info "DCC device: $DCC_DEV_DIR lists: $(dcc_lists | tr '\n' ' ') SRAM node: $DCC_SRAM_DEV enabled now: $(dcc_enabled_lists)"

# dcr_arm_lists: program ADDRESS_A on LIST_A and ADDRESS_B on LIST_B after a
# config_reset, enable both and check ready. dcc_enable fills the SRAM with
# 0xdededede when no list is enabled, then writes the linked lists.
dcr_arm_lists() {
    log_info "Run: echo 1 > $DCC_DEBUGFS_ROOT/config_reset"
    dcc_write "$DCC_DEBUGFS_ROOT/config_reset" 1 ||
        test_result_finish FAIL "DCC config_reset was rejected, the SRAM placement cannot be released before arming"
    for pair in "$LIST_A:$ADDRESS_A" "$LIST_B:$ADDRESS_B"; do
        lst=${pair%%:*}
        adr=${pair#*:}
        log_info "Run: echo 'R $adr 1 ahb' > $DCC_DEV_DIR/$lst/config"
        cfg=$(dcc_program_read "$lst" "$adr" 1 ahb) || test_result_finish FAIL "$DCC_REASON"
        log_info "List $lst config: $cfg"
    done
    for lst in "$LIST_A" "$LIST_B"; do
        rc=0
        log_info "Run: echo 1 > $DCC_DEV_DIR/$lst/enable"
        dcc_enable_list "$lst" || rc=$?
        if [ "$rc" -eq 3 ]; then
            test_result_finish SKIP "$DCC_REASON"
        elif [ "$rc" -ne 0 ]; then
            test_result_finish FAIL "$DCC_REASON"
        fi
        dcc_list_enabled "$lst" || test_result_finish FAIL "DCC list $lst does not read enabled after enable"
    done
    ready=$(tr -d '\0\n' <"$DCC_DEBUGFS_ROOT/ready" 2>/dev/null || printf 'unreadable')
    [ "$ready" = "Y" ] || test_result_finish FAIL "DCC is not ready to capture with lists $LIST_A and $LIST_B enabled (ready=$ready)"
}

# --- arm ------------------------------------------------------------------------
if [ "$PHASE" = arm ]; then
    nlists=$(dcc_lists | wc -l | tr -d ' ')
    [ "$nlists" -ge 2 ] ||
        test_result_finish SKIP "DCC exposes $nlists link list(s), the dual-link capture needs two"

    if [ "$REARM_SAME_BOOT" -eq 1 ]; then
        log_info "Re-arming in the armed boot: restoring the pre-test lists from $STATE_DIR/snapshot first"
        dcc_restore "$STATE_DIR/snapshot" ||
            test_result_finish FAIL "Cannot restore the pre-test DCC lists from $STATE_DIR/snapshot before re-arming (enabled now: $(dcc_enabled_lists))"
        [ -s "$STATE_DIR/sram-boot-default.bin" ] ||
            test_result_finish FAIL "The boot baseline $STATE_DIR/sram-boot-default.bin of the earlier arm is missing, run --phase arm after a fresh boot"
    else
        dcc_snapshot "$STATE_DIR/snapshot" ||
            test_result_finish FAIL "Cannot snapshot the DCC link list configuration from $DCC_DEV_DIR"
        dcc_read_sram "$STATE_DIR/sram-boot-default.bin" ||
            test_result_finish FAIL "Cannot read $DCC_SRAM_DEV for the boot-default baseline"
    fi
    dcc_sram_words "$STATE_DIR/sram-boot-default.bin" "$OUT_DIR/sram-boot-default.words"
    dcc_log_sram_words boot-default "$OUT_DIR/sram-boot-default.words" 12

    # Lists enabled at boot come from the qcom-dcc-dev default configuration of
    # this SoC: every probe enables them again, and the first dcc_enable fills
    # the whole SRAM with 0xdededede before userspace runs (qcom-dcc.c
    # dcc_probe -> dcc_configure_list -> dcc_enable), so no capture survives a
    # reset into Linux. Decide it here, before any reset is requested.
    boot_lists=""
    for lst in $(dcc_lists); do
        [ "$(cat "$STATE_DIR/snapshot/list-$lst.enable" 2>/dev/null)" = Y ] && boot_lists="$boot_lists $lst"
    done
    boot_lists=${boot_lists# }
    log_info "Lists enabled at boot (pre-test snapshot): ${boot_lists:-none}"
    if [ -n "$boot_lists" ]; then
        test_result_finish SKIP "DCC list(s) [$boot_lists] are enabled at boot by the qcom-dcc-dev default configuration of this SoC: every qcom-dcc probe enables them and dcc_enable refills the whole SRAM with 0xdededede before userspace, so a capture retained across a reset cannot be read from Linux on this kernel; SKIP before any capture is armed, the trigger step does only a plain warm reset for the reboot layout"
    fi

    if [ -z "$ADDRESS_A" ]; then
        gcc=$(dcc_gcc_read) ||
            test_result_finish SKIP "No enabled qcom GCC node in the device tree, so no register is known to be safe for a DCC capture, pass --address-a and --address-b"
        read -r ADDRESS_A gwords gbus <<EOT
$gcc
EOT
        log_info "Address A: GCC GPLL0 mode register $ADDRESS_A (${gwords} word, $gbus)"
    fi
    [ -n "$ADDRESS_B" ] || ADDRESS_B=$(printf '0x%x' $((ADDRESS_A + 16)))
    if [ $((ADDRESS_A >> 4)) -eq $((ADDRESS_B >> 4)) ]; then
        test_result_finish FAIL "--address-a $ADDRESS_A and --address-b $ADDRESS_B share a 16-byte block, the two lists would not carry distinct address descriptors"
    fi
    DESC_A=$(dcc_read_descriptor "$ADDRESS_A")
    DESC_B=$(dcc_read_descriptor "$ADDRESS_B")

    # A trigger runs every enabled list, so only the two test lists stay
    # enabled for the software trigger and for the reset.
    DCC_TOUCHED=1
    log_info "Run: echo 0 > $DCC_DEV_DIR/<list>/enable for every enabled list"
    dcc_disable_enabled_lists >"$OUT_DIR/disabled-lists.txt" ||
        test_result_finish FAIL "Cannot disable the enabled DCC lists before arming"
    log_info "Disabled lists: $(cat "$OUT_DIR/disabled-lists.txt")"
    # Free lists are tried from the highest. A list another DCC owner, such
    # as firmware, has locked in hardware is rejected by the driver and
    # skipped, as in DCC-Concurrent-Capture.
    cands=$(dcc_free_lists "$STATE_DIR/snapshot" | tr '\n' ' ')
    [ -n "$cands" ] || cands=$(dcc_lists | sort -rn | tr '\n' ' ')
    log_info "Candidate lists, highest first: $cands"
    log_info "Run: echo 1 > $DCC_DEBUGFS_ROOT/config_reset"
    dcc_write "$DCC_DEBUGFS_ROOT/config_reset" 1 ||
        test_result_finish FAIL "DCC config_reset was rejected, the SRAM placement cannot be released before arming"
    LIST_A=""
    LIST_B=""
    locked=""
    for lst in $cands; do
        if [ -z "$LIST_A" ]; then adr=$ADDRESS_A; else adr=$ADDRESS_B; fi
        log_info "Run: echo 'R $adr 1 ahb' > $DCC_DEV_DIR/$lst/config"
        cfg=$(dcc_program_read "$lst" "$adr" 1 ahb) || test_result_finish FAIL "$DCC_REASON"
        log_info "Run: echo 1 > $DCC_DEV_DIR/$lst/enable ($cfg)"
        rc=0
        dcc_enable_list "$lst" || rc=$?
        if [ "$rc" -eq 3 ]; then
            log_info "$DCC_REASON, trying the next free list"
            locked="$locked $lst"
            continue
        elif [ "$rc" -ne 0 ]; then
            test_result_finish FAIL "$DCC_REASON${LIST_A:+ with list $LIST_A enabled}"
        fi
        dcc_list_enabled "$lst" || test_result_finish FAIL "DCC list $lst does not read enabled after enable"
        if [ -z "$LIST_A" ]; then
            LIST_A=$lst
        else
            LIST_B=$lst
            break
        fi
    done
    [ -n "$LIST_B" ] ||
        test_result_finish SKIP "Fewer than two DCC link lists can be enabled (candidates: $cands, locked by another DCC owner:${locked:- none})"
    ready=$(tr -d '\0\n' <"$DCC_DEBUGFS_ROOT/ready" 2>/dev/null || printf 'unreadable')
    [ "$ready" = "Y" ] || test_result_finish FAIL "DCC is not ready to capture with lists $LIST_A and $LIST_B enabled (ready=$ready)"
    log_info "Dual-link lists: $LIST_A reads $ADDRESS_A (descriptor 0x$DESC_A), $LIST_B reads $ADDRESS_B (descriptor 0x$DESC_B), locked and skipped:${locked:- none}"
    test_result_record PASS "Two DCC lists enabled together: $LIST_A reads $ADDRESS_A, $LIST_B reads $ADDRESS_B, ready=Y"

    dcc_read_sram "$OUT_DIR/sram-armed.bin" || test_result_finish FAIL "Cannot read $DCC_SRAM_DEV after enabling the lists"
    dcc_sram_words "$OUT_DIR/sram-armed.bin" "$OUT_DIR/sram-armed.words"
    dcc_log_sram_words armed "$OUT_DIR/sram-armed.words"
    IDX_A=$(dcc_word_index "$OUT_DIR/sram-armed.words" "$DESC_A")
    IDX_B=$(dcc_word_index "$OUT_DIR/sram-armed.words" "$DESC_B")
    if [ -z "$IDX_A" ] || [ -z "$IDX_B" ]; then
        test_result_finish FAIL "The armed SRAM lacks the address descriptor of list A (0x$DESC_A at ${IDX_A:-none}) or list B (0x$DESC_B at ${IDX_B:-none}), dcc_emit_read did not place both lists"
    fi
    if [ "$IDX_B" -le "$IDX_A" ]; then
        test_result_finish FAIL "List B descriptor (word $IDX_B) is not placed after list A (word $IDX_A), the lists overlap in the SRAM"
    fi
    test_result_record PASS "SRAM holds both linked lists: 0x$DESC_A at word $IDX_A, 0x$DESC_B at word $IDX_B"

    log_info "Run: echo 1 > $DCC_DEBUGFS_ROOT/trigger (software trigger)"
    dcc_write "$DCC_DEBUGFS_ROOT/trigger" 1 ||
        test_result_finish FAIL "DCC software trigger failed with lists $LIST_A and $LIST_B enabled, the engine reported a bus access error or stayed busy"
    dcc_read_sram "$OUT_DIR/sram-captured.bin" || test_result_finish FAIL "Cannot read $DCC_SRAM_DEV after the software trigger"
    dcc_sram_words "$OUT_DIR/sram-captured.bin" "$OUT_DIR/sram-captured.words"
    dcc_log_sram_words captured "$OUT_DIR/sram-captured.words"
    # Words the trigger stored: fill pattern before, something else after.
    dcc_sram_filled_words "$OUT_DIR/sram-armed.words" "$OUT_DIR/sram-captured.words" >"$STATE_DIR/captured.txt"
    ncap=$(wc -l <"$STATE_DIR/captured.txt" | tr -d ' ')
    log_info "Words stored by the software trigger (index:value): $(tr '\n' ' ' <"$STATE_DIR/captured.txt")"
    [ "$ncap" -ge 2 ] ||
        test_result_finish FAIL "The software trigger stored $ncap word(s), expected one per list (2): no capture position to check after the reset"
    test_result_record PASS "Software trigger stored $ncap captured words for the two lists"

    # Re-arm so the capture words hold the fill pattern again: after the reset
    # only the hardware trigger can have stored data there.
    log_info "Re-arming: disable both lists, config_reset, program and enable them again, so dcc_enable refills the SRAM"
    for lst in "$LIST_A" "$LIST_B"; do
        log_info "Run: echo 0 > $DCC_DEV_DIR/$lst/enable"
        dcc_write "$DCC_DEV_DIR/$lst/enable" 0 || test_result_finish FAIL "Cannot disable DCC list $lst before re-arming"
    done
    dcr_arm_lists
    dcc_read_sram "$OUT_DIR/sram-rearmed.bin" || test_result_finish FAIL "Cannot read $DCC_SRAM_DEV after re-arming"
    cp "$OUT_DIR/sram-rearmed.bin" "$STATE_DIR/sram-armed-final.bin" ||
        test_result_finish FAIL "Cannot save the armed SRAM to $STATE_DIR for the verify phase"
    dcc_sram_words "$OUT_DIR/sram-rearmed.bin" "$OUT_DIR/sram-rearmed.words"
    dcc_log_sram_words rearmed "$OUT_DIR/sram-rearmed.words"
    re_a=$(dcc_word_at "$OUT_DIR/sram-rearmed.words" "$IDX_A")
    re_b=$(dcc_word_at "$OUT_DIR/sram-rearmed.words" "$IDX_B")
    if [ "$re_a" != "$DESC_A" ] || [ "$re_b" != "$DESC_B" ]; then
        test_result_finish FAIL "Re-armed placement changed: word $IDX_A holds 0x${re_a:-none} (expected 0x$DESC_A), word $IDX_B holds 0x${re_b:-none} (expected 0x$DESC_B)"
    fi
    nfill=0
    while IFS=: read -r idx val; do
        [ -n "$idx" ] || continue
        now_w=$(dcc_word_at "$OUT_DIR/sram-rearmed.words" "$idx")
        log_info "Capture word $idx: 0x$val after the software trigger, 0x${now_w:-none} after re-arming"
        [ "$now_w" = dededede ] && nfill=$((nfill + 1))
    done <"$STATE_DIR/captured.txt"
    [ "$nfill" -eq "$ncap" ] ||
        test_result_finish FAIL "Only $nfill of $ncap capture words hold the 0xdededede fill after re-arming: the SRAM was not refilled, a later capture could not be told from the software one"
    test_result_record PASS "Re-armed: both descriptors at words $IDX_A and $IDX_B, all $ncap capture words hold the fill again"

    {
        printf 'list_a=%s\nlist_b=%s\n' "$LIST_A" "$LIST_B"
        printf 'address_a=%s\naddress_b=%s\n' "$ADDRESS_A" "$ADDRESS_B"
        printf 'desc_a=%s\ndesc_b=%s\n' "$DESC_A" "$DESC_B"
        printf 'idx_a=%s\nidx_b=%s\n' "$IDX_A" "$IDX_B"
        printf 'boot_id=%s\narmed_at=%s\npending=1\n' "$CUR_BOOT" "$(date '+%F %T')"
    } >"$STATE_FILE" || test_result_finish FAIL "Cannot write $STATE_FILE"
    # The lists stay armed for the reset: the restore is the driver's probe.
    DCC_TOUCHED=0
    log_info "Armed lists stay enabled until the reset, run --phase trigger now"
    test_result_finish PASS "Armed: lists $LIST_A ($ADDRESS_A) and $LIST_B ($ADDRESS_B) enabled, $ncap capture words at the fill pattern, run --phase trigger now"
fi

# --- verify ---------------------------------------------------------------------
ST_ARM_RESULT=$(state_file_get "$STATE_FILE" arm_result)
if [ -n "$ST_ARM_RESULT" ]; then
    st_reason=$(state_file_get "$STATE_FILE" arm_reason)
    log_info "The arm phase in boot $ST_ARMED ended $ST_ARM_RESULT, no capture was armed: $st_reason"
    if [ "$ST_ARM_RESULT" = SKIP ]; then
        test_result_finish SKIP "$st_reason"
    fi
    test_result_finish FAIL "The arm phase failed, no capture was armed: $st_reason"
fi
if [ -z "$ST_ARMED" ]; then
    now_lists=$(dcc_enabled_lists)
    if [ -n "$now_lists" ]; then
        test_result_finish SKIP "No armed state in $STATE_FILE, and DCC list(s) [$now_lists] are enabled by the qcom-dcc-dev default configuration of this SoC: every qcom-dcc probe enables them and dcc_enable refills the whole SRAM with 0xdededede before userspace, so a capture retained across a reset cannot be read from Linux on this kernel"
    fi
    test_result_finish FAIL "No armed state in $STATE_FILE: --phase verify needs --phase arm and --phase trigger first"
fi
[ "$ST_PENDING" = 1 ] ||
    test_result_finish FAIL "No crash capture is pending in $STATE_FILE (pending=${ST_PENDING:-none}), it was verified already: run --phase arm to start again"
if [ "$ST_TRIG" != "$ST_ARMED" ]; then
    # Still in the armed boot: put the driver default lists back.
    [ "$ST_ARMED" != "$CUR_BOOT" ] || DCC_TOUCHED=1
    state_file_set "$STATE_FILE" pending 0 || true
    test_result_finish FAIL "The trigger phase never ran in the armed boot $ST_ARMED (triggered_boot=${ST_TRIG:-none}): no reset was requested for these lists, run --phase arm then --phase trigger"
fi
TRIG_MODE=$(state_file_get "$STATE_FILE" trigger_mode)
REBOOT_MODE=$(state_file_get "$STATE_FILE" reboot_mode)
log_info "Requested reset: $TRIG_MODE, reboot mode before the reset: ${REBOOT_MODE:-not recorded}"
if [ "$ST_ARMED" = "$CUR_BOOT" ]; then
    # The reset is scheduled in the background: wait for it, bounded.
    deadline=$(($(get_monotonic_seconds) + REBOOT_DELAY + REBOOT_WAIT))
    log_info "The $TRIG_MODE reset has not happened yet, waiting up to $((REBOOT_DELAY + REBOOT_WAIT))s"
    while [ "$(get_monotonic_seconds)" -lt "$deadline" ]; do
        sleep 2
    done
    log_file_with_label TRIGGER-LOG "$STATE_DIR/trigger.log" 20
    DCC_TOUCHED=1
    state_file_set "$STATE_FILE" pending 0 || true
    test_result_finish FAIL "boot_id $CUR_BOOT did not change within $((REBOOT_DELAY + REBOOT_WAIT))s, the target neither crashed nor reset (trigger mode $TRIG_MODE)"
fi

# How the previous boot ended (pstore, including the systemd-pstore archive).
prc=0
pstore_reset_evidence "$OUT_DIR/reset-evidence.txt" || prc=$?
case "$prc" in
    0)
        log_file_with_label RESET-EVIDENCE "$OUT_DIR/reset-evidence.txt" 12
        RESET_EVIDENCE="pstore: $(head -n 1 "$OUT_DIR/reset-evidence.txt" | cut -c1-160)"
        ;;
    1)
        RESET_EVIDENCE="pstore records hold no crash or reset line"
        log_warn "The pstore records of the previous boot show no crash or reset line for the requested $TRIG_MODE reset: $(find /sys/fs/pstore -type f 2>/dev/null | tr '\n' ' ')"
        ;;
    *)
        RESET_EVIDENCE="no pstore record, the reset type is not confirmed"
        log_info "No pstore record of the previous boot (pstore absent or not configured), the reset type cannot be confirmed"
        ;;
esac
dmesg 2>/dev/null >"$OUT_DIR/dmesg-after.log"
grep -iE 'reboot reason|restart reason|boot reason|download mode|qcom-dcc|dcc:' "$OUT_DIR/dmesg-after.log" | head -n 12 | sed 's/^/    [boot-log] /'

DESC_A=$(state_file_get "$STATE_FILE" desc_a)
DESC_B=$(state_file_get "$STATE_FILE" desc_b)
IDX_A=$(state_file_get "$STATE_FILE" idx_a)
IDX_B=$(state_file_get "$STATE_FILE" idx_b)
dcc_read_sram "$OUT_DIR/sram-after-crash.bin" ||
    test_result_finish FAIL "Cannot read $DCC_SRAM_DEV after the reset"
dcc_sram_words "$OUT_DIR/sram-after-crash.bin" "$OUT_DIR/sram-after-crash.words"
dcc_log_sram_words after-crash "$OUT_DIR/sram-after-crash.words"

# A list enabled now was not programmed by this boot's test: the probe
# enabled a default configuration and dcc_enable refilled the SRAM.
now_lists=$(dcc_enabled_lists)
log_info "Lists enabled in this boot before the verify touched DCC: ${now_lists:-none}"
if [ -n "$now_lists" ]; then
    same=no
    cmp -s "$OUT_DIR/sram-after-crash.bin" "$STATE_DIR/sram-boot-default.bin" && same=yes
    test_result_finish SKIP "DCC list(s) [$now_lists] were enabled by the qcom-dcc probe in this boot (default configuration) and dcc_enable refilled the SRAM with 0xdededede, so the retained capture was overwritten before userspace (SRAM equals the armed-boot baseline: $same)"
fi

sram_bytes=$(wc -c <"$OUT_DIR/sram-after-crash.bin" | tr -d ' ')
armed_bytes=$(wc -c <"$STATE_DIR/sram-boot-default.bin" | tr -d ' ')
[ "$sram_bytes" = "$armed_bytes" ] ||
    test_result_finish FAIL "DCC SRAM size changed across the reset: $armed_bytes bytes before, $sram_bytes after"

got_a=$(dcc_word_at "$OUT_DIR/sram-after-crash.words" "$IDX_A")
got_b=$(dcc_word_at "$OUT_DIR/sram-after-crash.words" "$IDX_B")
log_info "Expected descriptor A 0x$DESC_A at word $IDX_A, found 0x${got_a:-none}; B 0x$DESC_B at word $IDX_B, found 0x${got_b:-none}"
if [ "$got_a" != "$DESC_A" ] || [ "$got_b" != "$DESC_B" ]; then
    # Retained or not: the armed SRAM was almost all 0xdededede fill, and a
    # SRAM that lost power holds its power-up pattern, close to the power-up
    # snapshot the arm phase took before touching DCC.
    fill_armed=$(dcc_poison_words "$STATE_DIR/sram-armed-final.bin")
    fill_now=$(dcc_poison_words "$OUT_DIR/sram-after-crash.bin")
    read -r bd_diff bd_bits bd_pct <<EOT
$(dcc_sram_bit_distance "$STATE_DIR/sram-boot-default.bin" "$OUT_DIR/sram-after-crash.bin")
EOT
    sram_facts="fill words $fill_now after the reset against ${fill_armed:-unknown} when armed, bit distance to the armed boot's power-up snapshot $bd_diff of $bd_bits bits ($bd_pct%), requested $TRIG_MODE reset, reboot mode ${REBOOT_MODE:-not recorded}, $RESET_EVIDENCE"
    log_info "SRAM after the reset: $sram_facts"
    if dcc_sram_cleared "$OUT_DIR/sram-after-crash.bin"; then
        test_result_finish FAIL "DCC SRAM reads all zero after the $TRIG_MODE reset: the retained capture is absent ($sram_facts)"
    fi
    case "$fill_armed" in ''|*[!0-9]*) fill_armed=0 ;; esac
    if [ $((fill_now * 10)) -lt "$fill_armed" ]; then
        test_result_finish FAIL "DCC SRAM lost power across the $TRIG_MODE reset, the reset did not retain it: descriptor A 0x$DESC_A expected at word $IDX_A (found 0x${got_a:-none}), B 0x$DESC_B at word $IDX_B (found 0x${got_b:-none}); $sram_facts"
    fi
    test_result_finish FAIL "DCC SRAM after the $TRIG_MODE reset kept its fill but not the armed lists, the retained data is corrupt: descriptor A 0x$DESC_A expected at word $IDX_A (found 0x${got_a:-none}), B 0x$DESC_B at word $IDX_B (found 0x${got_b:-none}); $sram_facts"
fi
test_result_record PASS "Both armed link lists survived the $TRIG_MODE reset: 0x$DESC_A at word $IDX_A, 0x$DESC_B at word $IDX_B"

# The capture words held the fill pattern when the board was reset, so data
# there now was stored by the hardware trigger.
bad=0
ncheck=0
while IFS=: read -r idx val; do
    [ -n "$idx" ] || continue
    ncheck=$((ncheck + 1))
    now_w=$(dcc_word_at "$OUT_DIR/sram-after-crash.words" "$idx")
    log_info "Capture word $idx: fill at the reset, 0x${now_w:-none} now (software capture at arm was 0x$val, a live register may differ)"
    if [ -z "$now_w" ] || [ "$now_w" = dededede ]; then
        bad=$((bad + 1))
        log_fail "Capture word $idx still holds the 0xdededede fill after the reset: the hardware trigger stored nothing there"
    fi
done <"$STATE_DIR/captured.txt"
if [ "$ncheck" -lt 2 ]; then
    test_result_record FAIL "Only $ncheck capture word(s) were recorded at arm in $STATE_DIR/captured.txt, expected 2"
elif [ "$bad" -gt 0 ]; then
    test_result_record FAIL "$bad of $ncheck capture words hold the fill pattern after the $TRIG_MODE reset: the hardware trigger did not capture both lists"
else
    test_result_record PASS "The hardware trigger stored all $ncheck capture words of both lists before the $TRIG_MODE reset (each held the fill when armed)"
fi

krc=0
kscan_lines=$(wc -l <"$OUT_DIR/dmesg-after.log" 2>/dev/null | tr -d ' ')
log_info "Kernel fault scan: source=dmesg of the boot after the reset (whole boot, ${kscan_lines:-0} lines), fault headers='$KERNEL_FAULT_HEADER_ERE', counted when attributed to 'qcom_dcc|qcom-dcc|dcc_', other fault blocks reported as not counted"
kernel_fault_report "$OUT_DIR/dmesg-after.log" 'qcom_dcc|qcom-dcc|dcc_' "$OUT_DIR" "the DCC crash capture" || krc=$?
kscan_counted=0
kscan_other=0
[ ! -s "$OUT_DIR/kernel-faults.log" ] ||
    kscan_counted=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$OUT_DIR/kernel-faults.log" 2>/dev/null) || kscan_counted=0
[ ! -s "$OUT_DIR/kernel-other-faults.log" ] ||
    kscan_other=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$OUT_DIR/kernel-other-faults.log" 2>/dev/null) || kscan_other=0
log_info "Kernel fault scan summary: lines read=${kscan_lines:-0}, fault headers collected=$((kscan_counted + kscan_other)), not counted (outside DCC)=$kscan_other, counted (DCC)=$kscan_counted, rc=$krc"
if [ "$krc" -eq 0 ]; then
    kscan_first=$(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$OUT_DIR/kernel-faults.log" 2>/dev/null | cut -c1-200)
    test_result_record FAIL "Kernel logged $kscan_counted DCC fault(s) after the reset, first: ${kscan_first:-see KERNEL-FAULT lines above}"
elif [ "$krc" -eq 2 ]; then
    log_warn "Kernel fault scan could not read $OUT_DIR/dmesg-after.log, no clean kernel log is claimed"
fi

DCC_TOUCHED=0
test_result_finish
