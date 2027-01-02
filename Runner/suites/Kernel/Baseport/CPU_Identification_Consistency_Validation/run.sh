#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Check that the kernel's two CPU identification interfaces agree, using
# image tools only: /proc/cpuinfo has exactly one processor entry per online
# CPU, the implementer, variant, part and revision of each entry are the
# fields of that CPU's MIDR_EL1 in
# /sys/devices/system/cpu/cpuN/regs/identification/midr_el1, and every entry
# reports the same Features line (arm64 hwcaps are system-wide).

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
. "$TOOLS/lib_cpu_idregs.sh"

TESTNAME="CPU_Identification_Consistency_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

case "${1:-}" in
    "") ;;
    --help|-h)
        echo "Usage: $0"
        exit 0
        ;;
    *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
esac
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed head tr cat uname sort; then
    test_result_finish SKIP "Image-provided utilities for CPU identification validation are unavailable (awk grep sed head tr cat uname sort)"
fi
[ "$(uname -m)" = aarch64 ] ||
    test_result_finish SKIP "MIDR_EL1 identification exists only on arm64 kernels, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Kernel: $(uname -r)"
ensure_reasonable_clock || log_warn "System clock is still before 2020, log timestamps are not wall-clock time"
wait_for_time_sync || log_info "System clock is not synchronized, log timestamps may step later"
cat /proc/cpuinfo >"$OUT_DIR/cpuinfo.txt" 2>/dev/null || test_result_finish FAIL "Cannot read /proc/cpuinfo"
online=$(cat /sys/devices/system/cpu/online 2>/dev/null)
[ -n "$online" ] || test_result_finish FAIL "Cannot read /sys/devices/system/cpu/online"
log_info "Online CPUs: $online"

# processor implementer variant part revision, one line per entry.
awk -F': *' '
    /^processor[[:space:]]*:/ { if (p != "") print p, i, v, pt, r; p = $2; i = v = pt = r = "-" }
    /^CPU implementer[[:space:]]*:/ { i = tolower($2) }
    /^CPU variant[[:space:]]*:/ { v = tolower($2) }
    /^CPU part[[:space:]]*:/ { pt = tolower($2) }
    /^CPU revision[[:space:]]*:/ { r = $2 }
    END { if (p != "") print p, i, v, pt, r }' "$OUT_DIR/cpuinfo.txt" >"$OUT_DIR/entries.txt"
log_file_with_label cpuinfo-entry "$OUT_DIR/entries.txt"
expand_cpu_list "$online" | sort -n >"$OUT_DIR/online.txt"
awk '{ print $1 }' "$OUT_DIR/entries.txt" | sort -n >"$OUT_DIR/processors.txt"
if [ "$(tr '\n' ' ' <"$OUT_DIR/online.txt")" = "$(tr '\n' ' ' <"$OUT_DIR/processors.txt")" ]; then
    test_result_record PASS "/proc/cpuinfo lists exactly the online CPUs ($online)"
else
    test_result_record FAIL "/proc/cpuinfo processors ($(tr '\n' ' ' <"$OUT_DIR/processors.txt")) are not the online CPUs ($online)"
fi

bad=""
checked=0
while read -r cpu impl variant part rev; do
    midr_file=/sys/devices/system/cpu/cpu$cpu/regs/identification/midr_el1
    if [ ! -r "$midr_file" ]; then
        bad="$bad cpu$cpu(no $midr_file)"
        continue
    fi
    midr=$(cat "$midr_file")
    # MIDR_EL1: Implementer 31:24, Variant 23:20, PartNum 15:4, Revision 3:0.
    want=$(printf '%s\n' "$midr" | awk "$CPU_IDREGS_AWK"'{
        h = idregs_hex($1)
        printf "0x%02x 0x%x 0x%03x %d\n", idregs_field(h, 31, 24, "u"), idregs_field(h, 23, 20, "u"),
            idregs_field(h, 15, 4, "u"), idregs_field(h, 3, 0, "u") }')
    got="$impl $variant $part $rev"
    log_info "cpu$cpu: midr_el1 $midr -> $want, /proc/cpuinfo $got"
    [ "$want" = "$got" ] || bad="$bad cpu$cpu(midr_el1 $midr gives $want, cpuinfo $got)"
    checked=$((checked + 1))
done <"$OUT_DIR/entries.txt"
if [ -n "$bad" ]; then
    test_result_record FAIL "/proc/cpuinfo identification differs from sysfs MIDR_EL1:$bad"
elif [ "$checked" -gt 0 ]; then
    test_result_record PASS "Implementer, variant, part and revision of all $checked /proc/cpuinfo entries match sysfs MIDR_EL1"
else
    test_result_record FAIL "/proc/cpuinfo has no processor entry"
fi

cpu_cpuinfo_hwcaps "$OUT_DIR/cpuinfo.txt" >"$OUT_DIR/hwcaps.txt"
log_file_with_label hwcaps "$OUT_DIR/hwcaps.txt"
sets=$(awk 'END { print NR }' "$OUT_DIR/hwcaps.txt")
if [ "$sets" -eq 1 ]; then
    test_result_record PASS "Every /proc/cpuinfo entry reports the same Features line"
else
    test_result_record FAIL "/proc/cpuinfo reports $sets different Features lines, arm64 hwcaps are system-wide (see the hwcaps lines above)"
fi
test_result_finish
