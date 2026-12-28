#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the etm4x sysfs "mode" attribute of every CPU trace source
# (etm<cpu>/ete<cpu>): the value read back equals the value written masked
# with ETMv4_MODE_ALL (bits 0-27, 30, 31), for an all-ones write and for each
# named feature on its own, and "reset" leaves only the start/stop bit.
# mode is restored afterwards. Debug build validation.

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
. "$TOOLS/coresight_common.sh"

TESTNAME="ETM-Mode-Readback"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"
SOURCE=""
EXCLUDE_BOTH=0
CUR_DEV=""
CUR_MODE=""
CUR_EVENT=""
CUR_CYC=""
CUR_ADDRIDX=""
# ETMv4_MODE_ALL = GENMASK(27, 0) | ETM_MODE_EXCL_KERN (bit 30) | ETM_MODE_EXCL_USER (bit 31)
MODE_ALL=$((0xCFFFFFFF))
# name:bit pairs of the individually named features (coresight-etm4x.h, coresight-priv.h)
FEATURES="branch-broadcast:0x10 cycle-accurate:0x20 context-id:0x40 vmid:0x80 timestamp:0x800 return-stack:0x1000 exclude-kernel:0x40000000 exclude-user:0x80000000"

usage() {
    cat <<EOF2
Usage: $0 [--source etmN|eteN] [--root DIR] [--exclude-both 0|1] [--help]

  --source  validate one CPU trace source, default: every one
  --root    CoreSight devices directory, default $CS_ROOT
  --exclude-both  1 also writes exclude-kernel and exclude-user together
            (all-ones 32-bit); the driver then logs WARN_ON_ONCE in
            etm4_config_trace_mode, so the default is 0
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --source)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--source needs a value"
            SOURCE=$2
            shift 2
            ;;
        --root)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--root needs a value"
            CS_ROOT=$2
            shift 2
            ;;
        --exclude-both)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--exclude-both needs 0 or 1"
            EXCLUDE_BOTH=$2
            case "$EXCLUDE_BOTH" in 0|1) ;; *) test_result_finish FAIL "--exclude-both must be 0 or 1, got '$EXCLUDE_BOTH'" ;; esac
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
case "$SOURCE" in
    ''|etm[0-9]*|ete[0-9]*) ;;
    *) test_result_finish FAIL "--source must name a CPU trace source such as etm0, got '$SOURCE'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk cat taskset sort; then
    test_result_finish SKIP "Image-provided utilities are unavailable (awk cat taskset sort)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR, root: $CS_ROOT, source: ${SOURCE:-all}"

# wr <file> <value>: write, return the shell status.
wr() {
    ( printf '%s\n' "$2" >"$1" ) 2>/dev/null
}

# rd <file>: print the content or nothing.
rd() {
    cat "$1" 2>/dev/null
}

# save_state: remember mode and the configuration that reset 1 clears
# (coresight-etm4x-sysfs.c reset_store) for the source under test.
save_state() {
    CUR_MODE=$(rd "$CUR_DEV/mode")
    CUR_EVENT=$(rd "$CUR_DEV/event")
    CUR_CYC=$(rd "$CUR_DEV/cyc_threshold")
    CUR_ADDRIDX=$(rd "$CUR_DEV/addr_idx")
}

# restore_attr <attr> <value>: write back one saved attribute and record a
# FAIL with the readback when it is rejected.
restore_attr() {
    [ -n "$2" ] || return 0
    [ -e "$CUR_DEV/$1" ] || return 0
    # cyc_threshold_store rejects a value below the minimum (ccitmin) with
    # EINVAL, so the reset value 0 cannot be written back; nothing is to be
    # restored while the readback still equals the saved value. A changed
    # value that cannot be written back still FAILs.
    ra_now=$(rd "$CUR_DEV/$1")
    if [ "$ra_now" = "$2" ]; then
        log_info "${CUR_DEV##*/} $1 unchanged at $2, no restore write needed"
        return 0
    fi
    if ! wr "$CUR_DEV/$1" "$2"; then
        test_result_record FAIL "${CUR_DEV##*/}: restoring $1=$2 was rejected, now '$(rd "$CUR_DEV/$1")'"
        return 0
    fi
    log_info "${CUR_DEV##*/} $1 restored to $2, now $(rd "$CUR_DEV/$1")"
}

# restore_current: write back the state saved for the source under test.
restore_current() {
    [ -n "$CUR_DEV" ] || return 0
    restore_attr event "$CUR_EVENT"
    restore_attr cyc_threshold "$CUR_CYC"
    restore_attr addr_idx "$CUR_ADDRIDX"
    restore_attr mode "$CUR_MODE"
    CUR_DEV=""
    CUR_MODE=""
    CUR_EVENT=""
    CUR_CYC=""
    CUR_ADDRIDX=""
}

trap 'restore_current; test_result_finish FAIL "ETM mode readback interrupted, mode restored, see $OUT_DIR"' HUP INT TERM

if [ ! -d "$CS_ROOT" ]; then
    if [ "$CS_ROOT" = /sys/bus/coresight/devices ]; then
        reason=$(coresight_bus_absent_reason)
        case $? in
            1) test_result_finish FAIL "$reason" ;;
            *) test_result_finish SKIP "$reason" ;;
        esac
    fi
    test_result_finish SKIP "No CoreSight device directory at $CS_ROOT"
fi
LOG_MARK=$(kernel_log_mark || printf '0\n')

coresight_cpu_sources "$CS_ROOT" >"$OUT_DIR/cpu-sources.txt"
[ -s "$OUT_DIR/cpu-sources.txt" ] ||
    test_result_finish SKIP "No CPU trace source (etm/ete with enable_source and cpu) on a schedulable CPU under $CS_ROOT"
if [ -n "$SOURCE" ]; then
    awk -v s="$SOURCE" '$1 == s' "$OUT_DIR/cpu-sources.txt" >"$OUT_DIR/sel.txt"
    [ -s "$OUT_DIR/sel.txt" ] ||
        test_result_finish FAIL "--source $SOURCE is not a registered CPU trace source: $(awk '{printf "%s ", $1}' "$OUT_DIR/cpu-sources.txt")"
    mv "$OUT_DIR/sel.txt" "$OUT_DIR/cpu-sources.txt"
fi
log_info "Sources: $(awk '{printf "%s(cpu%s) ", $1, $2}' "$OUT_DIR/cpu-sources.txt")"
log_info "Expected readback = written value & $(printf '0x%x' "$MODE_ALL") (ETMv4_MODE_ALL); the IDR capabilities gate TRCCONFIGR bits, not the mode attribute"

# check_write <name> <label> <value>: write mode and compare the readback.
check_write() {
    cw_val=$(( $3 ))
    cw_exp=$(( cw_val & MODE_ALL ))
    if ! wr "$CUR_DEV/mode" "$(printf '%x' "$cw_val")"; then
        test_result_record FAIL "$1: mode write of $(printf '0x%x' "$cw_val") ($2) was rejected, errno from the shell redirect"
        return 0
    fi
    cw_raw=$(rd "$CUR_DEV/mode")
    case "$cw_raw" in
        0x[0-9a-fA-F]*) ;;
        *)
            test_result_record FAIL "$1: mode readback '$cw_raw' after writing $(printf '0x%x' "$cw_val") ($2) is not hexadecimal"
            return 0
            ;;
    esac
    cw_got=$(( cw_raw ))
    printf '%s %s wrote=0x%x expect=0x%x got=0x%x\n' "$1" "$2" "$cw_val" "$cw_exp" "$cw_got" | tee -a "$OUT_DIR/readback.txt"
    if [ "$cw_got" -eq "$cw_exp" ]; then
        test_result_record PASS "$1: mode $2 wrote $(printf '0x%x' "$cw_val"), read back $(printf '0x%x' "$cw_got")"
    else
        test_result_record FAIL "$1: mode $2 wrote $(printf '0x%x' "$cw_val"), expected $(printf '0x%x' "$cw_exp") (masked by ETMv4_MODE_ALL), read back $(printf '0x%x' "$cw_got")"
    fi
}

# check_source <name>
check_source() {
    cs_name=$1
    CUR_DEV="$CS_ROOT/$cs_name"
    for cs_a in mode reset nr_addr_cmp enable_source; do
        if [ ! -e "$CUR_DEV/$cs_a" ]; then
            test_result_record FAIL "$cs_name: sysfs attribute $cs_a is missing under $CUR_DEV"
            CUR_DEV=""
            return 0
        fi
    done
    if [ "$(rd "$CUR_DEV/enable_source")" != 0 ]; then
        log_warn "$cs_name is enabled by another user, its configuration is owned by that session, skipped"
        test_result_record SKIP "$cs_name: source is already enabled, mode is not changed under a running trace"
        CUR_DEV=""
        return 0
    fi
    save_state
    log_info "$cs_name saved mode=$CUR_MODE; TRCIDR0=$(rd "$CUR_DEV/mgmt/trcidr0") TRCIDR1=$(rd "$CUR_DEV/mgmt/trcidr1") TRCIDR2=$(rd "$CUR_DEV/mgmt/trcidr2")"
    case "$CUR_MODE" in
        0x[0-9a-fA-F]*) ;;
        *)
            test_result_record FAIL "$cs_name: initial mode '$CUR_MODE' is not hexadecimal"
            CUR_DEV=""
            CUR_MODE=""
            return 0
            ;;
    esac

    # The reset attribute only clears the data, event and filter state, the
    # all-ones writes below must start from a known mode.
    check_write "$cs_name" "all-ones-28bit" 0xFFFFFFF
    # exclude-kernel plus exclude-user together makes etm4_config_trace_mode
    # (coresight-etm4x-core.c) hit WARN_ON_ONCE ("excluding kernel AND user
    # space doesn't make sense"), which the kernel log gate reports on every
    # board. Default: all bits except exclude-kernel; --exclude-both 1 writes
    # the full 32-bit all-ones value.
    check_write "$cs_name" "all-ones-except-exclude-kernel" 0xBFFFFFFF
    if [ "$EXCLUDE_BOTH" -eq 1 ]; then
        check_write "$cs_name" "all-ones-32bit" 0xFFFFFFFF
    fi
    check_write "$cs_name" "zero" 0
    for cs_f in $FEATURES; do
        check_write "$cs_name" "${cs_f%%:*}" "${cs_f#*:}"
        # Each feature must not leak into the next: write 0 between them.
        wr "$CUR_DEV/mode" 0 || true
    done
    # Bits above the mode field (bit 28, 29, 32) are not stored.
    check_write "$cs_name" "bits-28-29" 0x30000000

    # reset: any non-zero value clears mode, then sets start/stop when the
    # source has address comparators (coresight-etm4x-sysfs.c reset_store).
    n=$(rd "$CUR_DEV/nr_addr_cmp")
    case "$n" in
        0x[0-9a-fA-F]*) n=$((n)) ;;
        *) n=0 ;;
    esac
    if [ "$n" -gt 0 ]; then
        rexp=$((0x8000000))
    else
        rexp=0
    fi
    if [ "$EXCLUDE_BOTH" -eq 1 ]; then
        wr "$CUR_DEV/mode" ffffffff || true
    else
        wr "$CUR_DEV/mode" bfffffff || true
    fi
    if wr "$CUR_DEV/reset" 1; then
        rgot=$(( $(rd "$CUR_DEV/mode") ))
        printf '%s reset nr_addr_cmp=%s expect=0x%x got=0x%x\n' "$cs_name" "$n" "$rexp" "$rgot" | tee -a "$OUT_DIR/readback.txt"
        if [ "$rgot" -eq "$rexp" ]; then
            test_result_record PASS "$cs_name: reset left mode $(printf '0x%x' "$rgot") (nr_addr_cmp=$n)"
        else
            test_result_record FAIL "$cs_name: reset left mode $(printf '0x%x' "$rgot"), expected $(printf '0x%x' "$rexp") with nr_addr_cmp=$n"
        fi
    else
        test_result_record FAIL "$cs_name: reset 1 was rejected"
    fi
    restore_current
}

while read -r name cpu; do
    log_info "== $name (CPU $cpu) =="
    check_source "$name"
done <"$OUT_DIR/cpu-sources.txt"

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        test_result_record FAIL "Kernel logged CoreSight errors during the test: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
        log_file_with_label "kernel-fault" "$OUT_DIR/kernel-faults.log" 40
    else
        test_result_record PASS "No CoreSight kernel faults while exercising mode"
    fi
else
    log_warn "Kernel log is unavailable, driver messages were not checked"
fi

test_result_finish
