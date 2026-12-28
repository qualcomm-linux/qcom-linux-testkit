#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the etm4x sysfs configuration ABI of every CPU trace source
# (etm<cpu>/ete<cpu>): addr_idx bounds against nr_addr_cmp, rejection of
# non-hexadecimal input, masked exception-level and event fields, and the
# reset attribute restoring the documented defaults. Every attribute is
# restored afterwards. Debug build validation.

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

TESTNAME="ETM-Config-Interface"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"
SOURCE=""
CUR_DEV=""

usage() {
    cat <<EOF2
Usage: $0 [--source etmN|eteN] [--root DIR] [--help]

  --source  validate one CPU trace source, default: every one
  --root    CoreSight devices directory, default $CS_ROOT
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

# restore_current
# Write back the attributes saved for the source under test.
restore_current() {
    [ -n "$CUR_DEV" ] || return 0
    for rc_attr in mode cyc_threshold s_exlevel_vinst ns_exlevel_vinst event addr_idx; do
        rc_val=$(sed -n "s/^$rc_attr=//p" "$OUT_DIR/saved-${CUR_DEV##*/}.txt" 2>/dev/null)
        [ -n "$rc_val" ] || continue
        wr "$CUR_DEV/$rc_attr" "$rc_val" || log_warn "restore $rc_attr=$rc_val on ${CUR_DEV##*/} failed"
    done
    CUR_DEV=""
}
trap 'restore_current; test_result_finish FAIL "ETM config interrupted, attributes restored, see $OUT_DIR"' HUP INT TERM

# wr <file> <value>: write, return the shell status.
wr() {
    ( printf '%s\n' "$2" >"$1" ) 2>/dev/null
}

# rd <file>: print the content or nothing.
rd() {
    cat "$1" 2>/dev/null
}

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

# check_source <name>
check_source() {
    cs_name=$1
    CUR_DEV="$CS_ROOT/$cs_name"
    cs_ok=0
    for cs_a in nr_addr_cmp addr_idx mode cyc_threshold s_exlevel_vinst ns_exlevel_vinst event reset; do
        [ -e "$CUR_DEV/$cs_a" ] || {
            test_result_record FAIL "$cs_name: sysfs attribute $cs_a is missing under $CUR_DEV"
            cs_ok=1
        }
    done
    [ "$cs_ok" -eq 0 ] || { CUR_DEV=""; return 0; }
    {
        for cs_a in mode cyc_threshold s_exlevel_vinst ns_exlevel_vinst event addr_idx; do
            printf '%s=%s\n' "$cs_a" "$(rd "$CUR_DEV/$cs_a")"
        done
    } >"$OUT_DIR/saved-$cs_name.txt"
    log_info "$cs_name saved: $(tr '\n' ' ' <"$OUT_DIR/saved-$cs_name.txt")"

    n=$(rd "$CUR_DEV/nr_addr_cmp")
    case "$n" in
        0x[0-9a-fA-F]*) n=$((n)) ;;
        *)
            test_result_record FAIL "$cs_name: nr_addr_cmp '$n' is not a hexadecimal value"
            CUR_DEV=""
            return 0
            ;;
    esac
    max=$((n * 2))
    log_info "$cs_name nr_addr_cmp=$n, addr_idx valid range 0..$((max - 1))"

    # addr_idx boundaries: highest valid accepted, first invalid rejected
    if [ "$max" -gt 0 ]; then
        last=$((max - 1))
        if wr "$CUR_DEV/addr_idx" "$(printf '%x' "$last")" && [ "$(( $(rd "$CUR_DEV/addr_idx") ))" -eq "$last" ]; then
            test_result_record PASS "$cs_name: addr_idx $last accepted and read back"
        else
            test_result_record FAIL "$cs_name: highest valid addr_idx $last was rejected or read back as $(rd "$CUR_DEV/addr_idx")"
        fi
    fi
    wr "$CUR_DEV/addr_idx" 0 || true
    before=$(rd "$CUR_DEV/addr_idx")
    if wr "$CUR_DEV/addr_idx" "$(printf '%x' "$max")"; then
        test_result_record FAIL "$cs_name: addr_idx $max (== 2*nr_addr_cmp) was accepted, the driver must return EINVAL"
    elif [ "$(rd "$CUR_DEV/addr_idx")" != "$before" ]; then
        test_result_record FAIL "$cs_name: rejected addr_idx $max still changed the value $before -> $(rd "$CUR_DEV/addr_idx")"
    else
        test_result_record PASS "$cs_name: addr_idx $max rejected, value unchanged ($before)"
    fi

    # non-hexadecimal input
    for cs_a in addr_idx mode cyc_threshold s_exlevel_vinst event; do
        before=$(rd "$CUR_DEV/$cs_a")
        if wr "$CUR_DEV/$cs_a" "zz"; then
            test_result_record FAIL "$cs_name: $cs_a accepted non-hexadecimal input"
        elif [ "$(rd "$CUR_DEV/$cs_a")" != "$before" ]; then
            test_result_record FAIL "$cs_name: $cs_a changed after rejected input: $before -> $(rd "$CUR_DEV/$cs_a")"
        else
            test_result_record PASS "$cs_name: $cs_a rejected non-hexadecimal input, value $before kept"
        fi
    done
    if wr "$CUR_DEV/reset" "zz"; then
        test_result_record FAIL "$cs_name: reset accepted non-hexadecimal input"
    else
        test_result_record PASS "$cs_name: reset rejected non-hexadecimal input"
    fi

    # event round trip, exception-level masking
    if wr "$CUR_DEV/event" 0 && [ "$(( $(rd "$CUR_DEV/event") ))" -eq 0 ]; then
        test_result_record PASS "$cs_name: event 0 written and read back"
    else
        test_result_record FAIL "$cs_name: event 0 write failed or read back $(rd "$CUR_DEV/event")"
    fi
    for cs_a in s_exlevel_vinst ns_exlevel_vinst; do
        if ! wr "$CUR_DEV/$cs_a" ffff; then
            test_result_record FAIL "$cs_name: $cs_a rejected ffff, the driver masks it with the supported levels"
            continue
        fi
        v=$(( $(rd "$CUR_DEV/$cs_a") ))
        if [ "$v" -gt 15 ]; then
            test_result_record FAIL "$cs_name: $cs_a read back $v after writing ffff, exceeds the 4-bit EXLEVEL field"
        else
            test_result_record PASS "$cs_name: $cs_a ffff masked to $v"
        fi
    done

    # reset restores defaults
    [ "$max" -gt 1 ] && wr "$CUR_DEV/addr_idx" 1
    wr "$CUR_DEV/s_exlevel_vinst" f || true
    if wr "$CUR_DEV/reset" 1; then
        ai=$(( $(rd "$CUR_DEV/addr_idx") ))
        sx=$(( $(rd "$CUR_DEV/s_exlevel_vinst") ))
        nx=$(( $(rd "$CUR_DEV/ns_exlevel_vinst") ))
        ev=$(( $(rd "$CUR_DEV/event") ))
        log_info "$cs_name after reset: addr_idx=$ai s_exlevel=$sx ns_exlevel=$nx event=$ev mode=$(rd "$CUR_DEV/mode")"
        if [ "$ai" -eq 0 ] && [ "$sx" -eq 0 ] && [ "$nx" -eq 0 ] && [ "$ev" -eq 0 ]; then
            test_result_record PASS "$cs_name: reset 1 cleared addr_idx, exception levels and event"
        else
            test_result_record FAIL "$cs_name: reset 1 left addr_idx=$ai s_exlevel=$sx ns_exlevel=$nx event=$ev, expected all 0"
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
    {
        grep -E 'Unable to handle kernel|Oops|BUG:|WARNING:' "$OUT_DIR/kernel-during-test.log"
        grep -Ei '(coresight|ete[0-9]|etm[0-9]|etm4).*(error|fail|timeout)' "$OUT_DIR/kernel-during-test.log"
    } >"$OUT_DIR/kernel-faults.log"
    if [ -s "$OUT_DIR/kernel-faults.log" ]; then
        test_result_record FAIL "Kernel logged trace errors during the test: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    else
        test_result_record PASS "No CoreSight kernel faults while exercising the config ABI"
    fi
else
    log_warn "Kernel log is unavailable, driver messages were not checked"
fi

test_result_finish
