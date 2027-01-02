#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure arm64 secondary CPU bring-up time at boot from the kernel printk
# timestamps: the whole smp_init() bring-up and the slowest single CPU, with
# optional maximum thresholds.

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

TESTNAME="Multi_Core_Boot_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

MAX_TOTAL_MS=""
MAX_CPU_MS=""

usage() {
    cat <<EOF
Usage: $0 [--max-total-ms N] [--max-cpu-ms N] [--help]

  --max-total-ms N  Fail when bringing up all secondary CPUs took longer than
                    N milliseconds
  --max-cpu-ms N    Fail when a single secondary CPU took longer than N
                    milliseconds to boot

Without thresholds the suite reports the KPIs and passes when every present
CPU was brought up and timed.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --max-total-ms|--max-cpu-ms)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$2" in
                ''|*[!0-9.]*|*.*.*|.*|*.) test_result_finish FAIL "$1 must be a positive number of milliseconds, got '$2'" ;;
            esac
            if [ "$1" = "--max-total-ms" ]; then
                MAX_TOTAL_MS=$2
            else
                MAX_CPU_MS=$2
            fi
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

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr cat sort wc; then
    test_result_finish SKIP "Image-provided utilities for the multi-core boot KPI are unavailable (awk grep sed tr cat sort wc)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

arch=$(uname -m 2>/dev/null || printf 'unknown\n')
case "$arch" in
    aarch64|arm64) ;;
    *) test_result_finish SKIP "Secondary CPU boot timestamps are parsed from the arm64 boot messages, this target is $arch" ;;
esac
if kernel_cmdline_param nosmp >/dev/null; then
    test_result_finish SKIP "The kernel command line has nosmp, no secondary CPU was brought up to measure"
fi
present=$(cat /sys/devices/system/cpu/present 2>/dev/null || true)
kernel_cpu_list_valid "$present" ||
    test_result_finish FAIL "/sys/devices/system/cpu/present is unreadable or malformed ('$present')"
present_count=$(expand_cpu_list "$present" | kernel_count_lines)
if maxcpus=$(kernel_cmdline_param maxcpus); then
    case "$maxcpus" in
        ''|*[!0-9]*) test_result_finish FAIL "The kernel command line has a malformed maxcpus='$maxcpus'" ;;
    esac
    if [ "$maxcpus" -lt "$present_count" ]; then
        test_result_finish SKIP "maxcpus=$maxcpus limits boot bring-up to part of the $present_count present CPUs, boot without maxcpus to measure it"
    fi
fi
if [ "$present_count" -lt 2 ]; then
    test_result_finish SKIP "Only $present_count CPU is present, there is no secondary CPU bring-up to measure"
fi

boot_log="$OUT_DIR/boot-kernel.log"
if ! kernel_boot_log_capture "$boot_log" printk; then
    test_result_finish SKIP "No kernel log with printk timestamps reaches the boot banner (the dmesg ring buffer has wrapped and the journal has no kernel _SOURCE_BOOTTIME_TIMESTAMP/_SOURCE_MONOTONIC_TIMESTAMP records), run the KPI early after boot or keep the journal"
fi
log_info "Boot log source: $KERNEL_BOOT_LOG_SOURCE"
# The boot banner is printed at printk time 0. A later banner means the log
# carries another clock, such as the time a log daemon received the record,
# and intervals between its lines do not time the bring-up.
banner=$(kernel_log_first_seconds "$boot_log" 'Booting Linux on physical CPU|Linux version ') ||
    test_result_finish SKIP "The first boot banner line in the $KERNEL_BOOT_LOG_SOURCE log has no timestamp, see boot-kernel.log"
log_info "Boot banner timestamp: ${banner}s"
if decimal_greater_than "$banner" 1; then
    test_result_finish SKIP "The $KERNEL_BOOT_LOG_SOURCE log timestamps are not kernel printk times (boot banner at ${banner}s, expected below 1s), see boot-kernel.log"
fi
start=$(kernel_log_first_seconds "$boot_log" 'Bringing up secondary CPUs') ||
    test_result_finish SKIP "The $KERNEL_BOOT_LOG_SOURCE boot log has no timestamped 'smp: Bringing up secondary CPUs' line, so the bring-up cannot be timed, see boot-kernel.log"
end=$(kernel_log_first_seconds "$boot_log" 'Brought up [0-9]+ nodes?, [0-9]+ CPUs?') ||
    test_result_finish FAIL "The boot log has no timestamped 'smp: Brought up' line after 'Bringing up secondary CPUs', SMP bring-up did not complete"
brought=$(grep -m 1 -E 'Brought up [0-9]+ nodes?, [0-9]+ CPUs?' "$boot_log" | sed 's/^.*Brought up [0-9]* nodes*, \([0-9]*\) CPU.*$/\1/')
total_ms=$(kernel_seconds_delta_ms "$start" "$end") ||
    test_result_finish FAIL "The bring-up timestamps are not ordered (start $start, end $end)"

# Each secondary is timed from the previous CPU's boot message, the first one
# from "Bringing up secondary CPUs"; arm64 brings CPUs up one at a time.
window="$OUT_DIR/boot-smp-window.log"
sed -n '/Bringing up secondary CPUs/,/Brought up [0-9]* node/p' "$boot_log" >"$window"
arm64_boot_log_cpus "$window" >"$OUT_DIR/boot-cpus.txt" || true
KPI="$OUT_DIR/multicore_boot_kpi.tsv"
printf 'cpu\tmpidr\tmidr\tbooted_s\tbringup_ms\n' >"$KPI"
prev=$start
timed=0
untimed=""
max_ms=0
max_cpu=""
while read -r cpu mpidr midr secs; do
    [ "$cpu" = "0" ] && continue
    if [ "$secs" = "-" ] || ! cpu_ms=$(kernel_seconds_delta_ms "$prev" "$secs"); then
        untimed="$untimed CPU$cpu"
        continue
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$cpu" "$mpidr" "$midr" "$secs" "$cpu_ms" >>"$KPI"
    if decimal_greater_than "$cpu_ms" "$max_ms"; then
        max_ms=$cpu_ms
        max_cpu=$cpu
    fi
    prev=$secs
    timed=$((timed + 1))
done <"$OUT_DIR/boot-cpus.txt"
printf 'total_bringup_ms=%s\nslowest_cpu=%s\nslowest_cpu_ms=%s\nsecondaries_timed=%s\nbrought_up_cpus=%s\npresent_cpus=%s\nlog_source=%s\n' \
    "$total_ms" "${max_cpu:-none}" "$max_ms" "$timed" "${brought:-unknown}" "$present_count" "$KERNEL_BOOT_LOG_SOURCE" >"$OUT_DIR/multicore_boot_kpi.txt"
log_info "[KPI] total_bringup_ms=$total_ms slowest_cpu=CPU${max_cpu:-none} slowest_cpu_ms=$max_ms secondaries_timed=$timed brought_up=${brought:-unknown}/$present_count"
log_info "KPI table: $KPI"

expected=$((present_count - 1))
if [ "${brought:-0}" != "$present_count" ]; then
    test_result_record FAIL "smp_init() brought up ${brought:-an unknown number of} of $present_count present CPUs, the bring-up time does not cover every CPU"
elif [ "$timed" -ne "$expected" ]; then
    test_result_record FAIL "Only $timed of $expected secondary CPUs have a timestamped boot message${untimed:+ (untimed:$untimed)}, see boot-smp-window.log"
else
    test_result_record PASS "All $present_count CPUs brought up in $total_ms ms, slowest secondary CPU$max_cpu took $max_ms ms"
fi
if [ -n "$MAX_TOTAL_MS" ]; then
    if decimal_greater_than "$total_ms" "$MAX_TOTAL_MS"; then
        test_result_record FAIL "Secondary CPU bring-up took $total_ms ms, above --max-total-ms $MAX_TOTAL_MS"
    else
        test_result_record PASS "Secondary CPU bring-up took $total_ms ms, within --max-total-ms $MAX_TOTAL_MS"
    fi
fi
if [ -n "$MAX_CPU_MS" ] && [ -n "$max_cpu" ]; then
    if decimal_greater_than "$max_ms" "$MAX_CPU_MS"; then
        test_result_record FAIL "CPU$max_cpu took $max_ms ms to boot, above --max-cpu-ms $MAX_CPU_MS"
    else
        test_result_record PASS "The slowest secondary CPU$max_cpu took $max_ms ms, within --max-cpu-ms $MAX_CPU_MS"
    fi
fi

test_result_finish
