#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Read the AArch64 ID registers by MRS from EL0 on every online CPU with
# idregs-arm64 and check them against each other and against what the kernel
# reports elsewhere: the ID_AA64 registers (the kernel's sanitised
# system-wide value) are identical on every CPU, MIDR_EL1 (each CPU's own)
# matches /sys/devices/system/cpu/cpuN/regs/identification, MPIDR_EL1 and
# REVIDR_EL1 read as the kernel emulates them, and the hwcaps of /proc/cpuinfo are exactly those the ID fields imply.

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

TESTNAME="CPU_ID_Register_Views_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

BINARY=""
BINARY_DIR=""
TIMEOUT=120

usage() {
    cat <<USAGE
Usage: $0 [options]

  --binary PATH      idregs-arm64 to use (default: the installed one, then --binary-dir)
  --binary-dir DIR   Directory holding a staged idregs-arm64, used when none is installed
  --timeout S        Limit for each idregs-arm64 run (default $TIMEOUT)
USAGE
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --binary|--binary-dir|--timeout)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --binary) BINARY=$2 ;;
                    --binary-dir) BINARY_DIR=$2 ;;
                    --timeout) TIMEOUT=$2 ;;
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
}

parse_args "$@"
case "$TIMEOUT" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--timeout must be a positive number of seconds, got '$TIMEOUT'" ;;
esac
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed head tr cat uname; then
    test_result_finish SKIP "Image-provided utilities for ID register validation are unavailable (awk grep sed head tr cat uname)"
fi
[ "$(uname -m)" = aarch64 ] ||
    test_result_finish SKIP "AArch64 ID registers exist only on arm64 kernels, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Kernel: $(uname -r)"
ensure_reasonable_clock || log_warn "System clock is still before 2020, log timestamps are not wall-clock time"
wait_for_time_sync || log_info "System clock is not synchronized, log timestamps may step later"
tool_status=0
cpu_idregs_select_tool "$BINARY" "$BINARY_DIR" || tool_status=$?
case "$tool_status" in
    0) ;;
    1) test_result_finish SKIP "$CPU_IDREGS_REASON" ;;
    *) test_result_finish FAIL "$CPU_IDREGS_REASON" ;;
esac

# shellcheck disable=SC2034 # Shared finish invokes the owned-child cleanup.
TEST_RESULT_CLEANUP=bounded_timeout_cancel
REGS="$OUT_DIR/idregs-el0.txt"
run_status=0
cpu_idregs_run "$CPU_IDREGS_TOOL" el0 "$REGS" "$TIMEOUT" || run_status=$?
log_file_with_label idregs "$REGS"
if [ "$run_status" -ne 0 ]; then
    test_result_finish FAIL "idregs-arm64 el0 failed (status $run_status, 124 is a timeout, 3 an unknown output format), see the idregs lines above"
fi

online=$(cat /sys/devices/system/cpu/online 2>/dev/null)
[ -n "$online" ] || test_result_finish FAIL "Cannot read /sys/devices/system/cpu/online"
cpus=$(expand_cpu_list "$online" | tr '\n' ' ')
log_info "Online CPUs: $online"
regs_cpu0=$(awk '$1 == "el0" && $2 == "cpu0" && $3 ~ /^ID_AA64/ && $4 ~ /^0x/ { n++ } END { print n + 0 }' "$REGS")
[ "$regs_cpu0" -gt 0 ] || test_result_finish FAIL "idregs-arm64 printed no ID_AA64 register for cpu0"

# Every online CPU must report the same set of registers.
missing=""
for cpu in $cpus; do
    n=$(awk -v c="cpu$cpu" '$1 == "el0" && $2 == c && $3 ~ /^ID_AA64/ && $4 ~ /^0x/ { n++ } END { print n + 0 }' "$REGS")
    [ "$n" -eq "$regs_cpu0" ] || missing="$missing cpu$cpu($n of $regs_cpu0)"
done
if [ -n "$missing" ]; then
    test_result_record FAIL "Online CPUs without a complete EL0 ID register read:$missing"
else
    test_result_record PASS "Every online CPU ($online) returned $regs_cpu0 ID_AA64 registers by MRS from EL0"
fi

# The kernel emulates ID_AA64 reads with its system-wide sanitised value.
differ=$(cpu_idregs_el0_consistency "$REGS")
if [ -n "$differ" ]; then
    printf '%s\n' "$differ" >"$OUT_DIR/el0-differences.txt"
    log_file_with_label el0-differs "$OUT_DIR/el0-differences.txt"
    test_result_record FAIL "The EL0 view of ID_AA64 registers differs between CPUs, the kernel must return one sanitised value: $(printf '%s' "$differ" | tr '\n' ';')"
else
    test_result_record PASS "The EL0 view of every ID_AA64 register is identical on all online CPUs"
fi

# The kernel emulates MIDR_EL1 with the CPU's own value, which sysfs shows
# too, MPIDR_EL1 with SYS_MPIDR_SAFE_VAL (bit 31 only) and REVIDR_EL1 with 0
# (emulate_id_reg in arch/arm64/kernel/cpufeature.c).
bad=""
checked=0
for cpu in $cpus; do
    id=/sys/devices/system/cpu/cpu$cpu/regs/identification
    mrs_midr=$(awk -v c="cpu$cpu" '$1 == "el0" && $2 == c && $3 == "MIDR_EL1" { print tolower($4) }' "$REGS")
    mrs_mpidr=$(awk -v c="cpu$cpu" '$1 == "el0" && $2 == c && $3 == "MPIDR_EL1" { print tolower($4) }' "$REGS")
    mrs_revidr=$(awk -v c="cpu$cpu" '$1 == "el0" && $2 == c && $3 == "REVIDR_EL1" { print tolower($4) }' "$REGS")
    sys_midr=""
    [ -r "$id/midr_el1" ] && sys_midr=$(tr 'A-F' 'a-f' <"$id/midr_el1")
    sys_revidr=""
    [ -r "$id/revidr_el1" ] && sys_revidr=$(cat "$id/revidr_el1")
    log_info "cpu$cpu MIDR_EL1: MRS ${mrs_midr:-none} sysfs ${sys_midr:-none}; MPIDR_EL1 MRS ${mrs_mpidr:-none}; REVIDR_EL1 MRS ${mrs_revidr:-none} sysfs ${sys_revidr:-none}"
    if [ -z "$sys_midr" ]; then
        bad="$bad cpu$cpu(no $id/midr_el1 for an online CPU)"
    elif [ "$mrs_midr" != "$sys_midr" ]; then
        bad="$bad cpu$cpu(MIDR_EL1 MRS ${mrs_midr:-none} sysfs $sys_midr)"
    fi
    [ "$mrs_mpidr" = 0x0000000080000000 ] || bad="$bad cpu$cpu(MPIDR_EL1 MRS ${mrs_mpidr:-none}, the kernel emulates 0x0000000080000000)"
    [ "$mrs_revidr" = 0x0000000000000000 ] || bad="$bad cpu$cpu(REVIDR_EL1 MRS ${mrs_revidr:-none}, the kernel emulates 0)"
    checked=$((checked + 1))
done
if [ -n "$bad" ]; then
    test_result_record FAIL "MIDR_EL1, MPIDR_EL1 or REVIDR_EL1 read by MRS from EL0 do not match the kernel's emulation and sysfs:$bad"
else
    test_result_record PASS "MIDR_EL1 by MRS matches sysfs regs/identification and MPIDR_EL1/REVIDR_EL1 read as the kernel emulates them on all $checked online CPUs"
fi

# hwcaps: one system-wide set, equal to the set the ID fields imply.
cpu_cpuinfo_hwcaps >"$OUT_DIR/hwcaps.txt"
log_file_with_label hwcaps "$OUT_DIR/hwcaps.txt"
sets=$(awk 'END { print NR }' "$OUT_DIR/hwcaps.txt")
if [ "$sets" -ne 1 ]; then
    test_result_record FAIL "/proc/cpuinfo reports $sets different Features lines, arm64 hwcaps are system-wide (see the hwcaps lines above)"
fi
hwcaps=$(head -n 1 "$OUT_DIR/hwcaps.txt" | sed 's/^[^:]*: //')
[ -n "$hwcaps" ] || test_result_finish FAIL "/proc/cpuinfo has no Features line"
cpu_idregs_hwcap_mismatches "$REGS" "$hwcaps" >"$OUT_DIR/hwcap-mismatches.txt"
if [ -s "$OUT_DIR/hwcap-mismatches.txt" ]; then
    log_file_with_label hwcap-mismatch "$OUT_DIR/hwcap-mismatches.txt"
    test_result_record FAIL "The /proc/cpuinfo hwcaps disagree with the EL0 ID register fields: $(tr '\n' ';' <"$OUT_DIR/hwcap-mismatches.txt")"
else
    test_result_record PASS "The /proc/cpuinfo hwcaps are exactly those the EL0 ID register fields imply"
fi

test_result_finish
