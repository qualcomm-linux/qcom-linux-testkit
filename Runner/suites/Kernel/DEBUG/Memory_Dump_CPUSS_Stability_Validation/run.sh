#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat configure, verify and reset cycles of the Memory Dump V2 CPUSS dump
# table interfaces for ITERATIONS or DURATION with per-iteration checks and
# driver, file descriptor, memory and kernel log health. Debug build.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_memdump.sh"

TESTNAME="Memory_Dump_CPUSS_Stability_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

REQUIRED=0
ITERATIONS=100
DURATION=0
HEALTH_EVERY=10
MAX_KERNEL_GROWTH_KB=4096
MAX_FD_GROWTH=8

usage() {
    cat <<USG
Usage: $0 [--required 0|1] [--iterations N] [--duration S] [--health-every N]
          [--max-kernel-growth-kb KB] [--max-fd-growth N] [--help]

Repeats a full configure, verify and reset cycle of the Memory Dump V2 dump
table interfaces: SPR entries on every CPU region and CPUSS per-core and
system registers with a changing core_reg_num, rejected requests, then
sprs_register_reset and register_reset with default-state checks. Every
iteration asserts its own result; every --health-every iterations the driver
binding, process file descriptors, kernel memory and the kernel log are
checked. The run ends after --iterations iterations or --duration seconds,
whichever comes first (0 disables a bound; at least one is required).

  --iterations N             iteration bound (default 100)
  --duration S               time bound in seconds (default 0)
  --health-every N           iterations between health checks (default 10)
  --max-kernel-growth-kb KB  allowed growth of kernel-held memory (default 4096)
  --max-fd-growth N          allowed growth of this test's open files (default 8)
USG
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --required) [ "$#" -ge 2 ] || test_result_finish FAIL "--required needs a value"; REQUIRED=$2; shift 2 ;;
        --iterations) [ "$#" -ge 2 ] || test_result_finish FAIL "--iterations needs a value"; ITERATIONS=$2; shift 2 ;;
        --duration) [ "$#" -ge 2 ] || test_result_finish FAIL "--duration needs a value"; DURATION=$2; shift 2 ;;
        --health-every) [ "$#" -ge 2 ] || test_result_finish FAIL "--health-every needs a value"; HEALTH_EVERY=$2; shift 2 ;;
        --max-kernel-growth-kb) [ "$#" -ge 2 ] || test_result_finish FAIL "--max-kernel-growth-kb needs a value"; MAX_KERNEL_GROWTH_KB=$2; shift 2 ;;
        --max-fd-growth) [ "$#" -ge 2 ] || test_result_finish FAIL "--max-fd-growth needs a value"; MAX_FD_GROWTH=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
case "$REQUIRED" in 0|1) ;; *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;; esac
for v in "$ITERATIONS" "$DURATION" "$MAX_KERNEL_GROWTH_KB" "$MAX_FD_GROWTH"; do
    is_unsigned_number "$v" || test_result_finish FAIL "numeric options must be unsigned integers, got '$v'"
done
if ! is_unsigned_number "$HEALTH_EVERY" || [ "$HEALTH_EVERY" -lt 1 ]; then
    test_result_finish FAIL "--health-every must be a positive integer, got '$HEALTH_EVERY'"
fi
if [ "$ITERATIONS" -eq 0 ] && [ "$DURATION" -eq 0 ]; then
    test_result_finish FAIL "--iterations and --duration are both 0, the run would never end"
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed cat wc cmp tr; then
    test_result_finish SKIP "Image-provided utilities for Memory Dump V2 validation are unavailable (awk grep sed cat wc cmp tr)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

memdump_prepare "$REQUIRED" any
LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
log_info "Selection: iterations=$ITERATIONS duration=${DURATION}s health-every=$HEALTH_EVERY max-kernel-growth=${MAX_KERNEL_GROWTH_KB}KB max-fd-growth=$MAX_FD_GROWTH"
CHANGED_SPR=0
CHANGED_REG=0
CLEANUP_ERR=""

cleanup() {
    cl_rc=0
    if [ "$CHANGED_SPR" -eq 1 ]; then
        CHANGED_SPR=0
        memdump_spr_reset "$OUT_DIR/cleanup-spr.err" || { CLEANUP_ERR="sprs_register_reset rejected 1: $(cat "$OUT_DIR/cleanup-spr.err" 2>/dev/null)"; cl_rc=1; }
    fi
    if [ "$CHANGED_REG" -eq 1 ]; then
        CHANGED_REG=0
        if ! memdump_reg_reset "$OUT_DIR/cleanup-reg.err" || ! memdump_reg_is_default; then
            CLEANUP_ERR="register_reset did not restore the default register list"
            cl_rc=1
        fi
    fi
    if [ "$cl_rc" -eq 0 ]; then
        log_info "Cleanup: lists at defaults"
    else
        log_error "Cleanup failed: $CLEANUP_ERR"
    fi
    return "$cl_rc"
}
# shellcheck disable=SC2034 # Run by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME was interrupted"' HUP INT TERM

CPUS=""
NCPU=0
if [ "$MD_HAS_SPR" -eq 1 ]; then
    memdump_spr_cpu_list "$OUT_DIR/spr-cpus.txt" || test_result_finish FAIL "sprs_format_version lists no CPU with an SPR dump region"
    memdump_spr_entries "$OUT_DIR/entries-initial.txt" || test_result_finish FAIL "spr_config is not readable"
    if [ -s "$OUT_DIR/entries-initial.txt" ]; then
        memdump_finish_skip_keep_fail "SPR dump collection is already configured, the stability cycles were skipped and the lists left unchanged"
    fi
    CPUS=$(awk '{ printf "%s%s", sep, $1; sep = " " }' "$OUT_DIR/spr-cpus.txt")
    NCPU=$(wc -l <"$OUT_DIR/spr-cpus.txt" | tr -d ' ')
    CHANGED_SPR=1
fi
REG_OK=0
if [ "$MD_HAS_REG" -eq 1 ]; then
    if memdump_reg_prepare_default; then
        REG_OK=1
        CHANGED_REG=1
    else
        test_result_record SKIP "The CPUSS register dump is already configured, its stability cycle was skipped and the list left unchanged"
    fi
fi
if [ "$MD_HAS_SPR" -eq 0 ] && [ "$REG_OK" -eq 0 ]; then
    memdump_finish_skip_keep_fail "No dump table interface is free to cycle"
fi

fd_count() {
    fd_count=0
    for fd_entry in "/proc/$$/fd"/*; do
        if [ -e "$fd_entry" ] || [ -L "$fd_entry" ]; then
            fd_count=$((fd_count + 1))
        fi
    done
    printf '%s\n' "$fd_count"
}
snap_value() {
    printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -n 1
}

# spr_cycle <iteration>: sets ITER_MSG on failure.
spr_cycle() {
    sc_it=$1
    sc_n=$((1 + sc_it % 3))
    : >"$OUT_DIR/spr-expected.txt"
    memdump_spr_reset "$OUT_DIR/it.err" || { ITER_MSG="sprs_register_reset rejected 1: $(cat "$OUT_DIR/it.err")"; return 1; }
    for c in $CPUS; do
        k=0
        while [ "$k" -lt "$sc_n" ]; do
            v=$((sc_it * 7 + c * 13 + k))
            if ! sysfs_attr_write "$MD_DEV/spr_config" "$v $c" "$OUT_DIR/it.err"; then
                ITER_MSG="spr_config rejected '$v $c': $(cat "$OUT_DIR/it.err")"
                return 1
            fi
            printf '%s %s\n' "$c" "$v" >>"$OUT_DIR/spr-expected.txt"
            k=$((k + 1))
        done
    done
    memdump_spr_entries "$OUT_DIR/spr-actual.txt" || { ITER_MSG="spr_config unreadable"; return 1; }
    if [ "$(wc -c <"$OUT_DIR/spr-actual.txt.raw" | tr -d ' ')" -lt 4000 ] && ! cmp -s "$OUT_DIR/spr-expected.txt" "$OUT_DIR/spr-actual.txt"; then
        ITER_MSG="spr_config lists $(wc -l <"$OUT_DIR/spr-actual.txt" | tr -d ' ') entries, expected $(wc -l <"$OUT_DIR/spr-expected.txt" | tr -d ' ') (see spr-expected.txt, spr-actual.txt)"
        return 1
    fi
    if sysfs_attr_write "$MD_DEV/spr_config" "1 $((${CPUS##* } + MEMDUMP_MAX_CORE))" "$OUT_DIR/it.err"; then
        ITER_MSG="spr_config accepted a CPU number outside the table"
        return 1
    fi
    memdump_spr_reset "$OUT_DIR/it.err" || { ITER_MSG="sprs_register_reset rejected 1: $(cat "$OUT_DIR/it.err")"; return 1; }
    memdump_spr_entries "$OUT_DIR/spr-actual.txt" || { ITER_MSG="spr_config unreadable after reset"; return 1; }
    if [ -s "$OUT_DIR/spr-actual.txt" ]; then
        ITER_MSG="spr_config still lists $(wc -l <"$OUT_DIR/spr-actual.txt" | tr -d ' ') entries after the reset"
        return 1
    fi
    return 0
}

# reg_cycle <iteration>: core_reg_num varies 1..4, per-core fill to capacity.
reg_cycle() {
    rc_it=$1
    rc_n=$((1 + rc_it % 4))
    memdump_reg_reset "$OUT_DIR/it.err" || { ITER_MSG="register_reset rejected 1: $(cat "$OUT_DIR/it.err")"; return 1; }
    sysfs_attr_write "$MD_DEV/core_reg_num" "$rc_n" "$OUT_DIR/it.err" || { ITER_MSG="core_reg_num rejected $rc_n: $(cat "$OUT_DIR/it.err")"; return 1; }
    : >"$OUT_DIR/reg-expected.txt"
    k=0
    while [ "$k" -lt "$rc_n" ]; do
        memdump_reg_add "$OUT_DIR/it.err" "$(printf '%x' "$((0x8000 + k * 4))") 8 r 1" || { ITER_MSG="per-core register $((k + 1)) of $rc_n rejected: $(cat "$OUT_DIR/it.err")"; return 1; }
        printf 'p 0x%x 0x8 r\n' "$((0x8000 + k * 4))" >>"$OUT_DIR/reg-expected.txt"
        k=$((k + 1))
    done
    if memdump_reg_add "$OUT_DIR/it.err" "9000 8 r 1"; then
        ITER_MSG="a per-core register beyond core_reg_num $rc_n was accepted"
        return 1
    fi
    for req in "9000 4 r 0|s 0x9000 0x4 r" "9004 8 r 0|s 0x9004 0x8 r" "9008 $(printf '%x' "$rc_it") w 0|s 0x9008 0x$(printf '%x' "$rc_it") w" "900c 10 R 0|s 0x900c 0x10 R" "0 7 d 0|s 0x0 0x7 d"; do
        memdump_reg_add "$OUT_DIR/it.err" "${req%%|*}" || { ITER_MSG="register_config rejected '${req%%|*}': $(cat "$OUT_DIR/it.err")"; return 1; }
        printf '%s\n' "${req#*|}" >>"$OUT_DIR/reg-expected.txt"
    done
    if memdump_reg_add "$OUT_DIR/it.err" "9002 4 r 0"; then
        ITER_MSG="an unaligned register offset was accepted"
        return 1
    fi
    memdump_reg_snapshot it || { ITER_MSG="register_config unreadable or malformed: $(cat "$OUT_DIR/reg-it.bad" 2>/dev/null)"; return 1; }
    if ! cmp -s "$OUT_DIR/reg-expected.txt" "$OUT_DIR/reg-it.entries"; then
        ITER_MSG="register_config does not list what was configured (see reg-expected.txt, reg-it.entries)"
        return 1
    fi
    if [ "$(cat "$OUT_DIR/reg-it.num")" != "$rc_n" ]; then
        ITER_MSG="core_reg_num reads $(cat "$OUT_DIR/reg-it.num"), expected $rc_n"
        return 1
    fi
    memdump_reg_reset "$OUT_DIR/it.err" || { ITER_MSG="register_reset rejected 1: $(cat "$OUT_DIR/it.err")"; return 1; }
    memdump_reg_is_default || { ITER_MSG="register_reset did not restore core_reg_num 1 and an empty list"; return 1; }
    return 0
}

KML=/sys/kernel/debug/kmemleak
KML_ON=0
if [ -w "$KML" ] && printf 'clear\n' >"$KML" 2>/dev/null; then
    KML_ON=1
fi
log_info "kmemleak: $([ "$KML_ON" -eq 1 ] && printf 'enabled, cleared' || printf 'not available in this kernel')"
SNAP0=$(system_resource_snapshot)
FD0=$(fd_count)
log_info "Resources at start: $SNAP0 open_fds=$FD0"
START=$(get_monotonic_seconds)
it=0
failed=0
: >"$OUT_DIR/iterations.txt"
printf '%s\n' "iteration spr reg elapsed_s" >"$OUT_DIR/iterations.txt"
while :; do
    [ "$ITERATIONS" -eq 0 ] || [ "$it" -lt "$ITERATIONS" ] || break
    elapsed=$(($(get_monotonic_seconds) - START))
    [ "$DURATION" -eq 0 ] || [ "$elapsed" -lt "$DURATION" ] || break
    it=$((it + 1))
    spr_res=n/a
    reg_res=n/a
    ITER_MSG=""
    if [ "$MD_HAS_SPR" -eq 1 ]; then
        if spr_cycle "$it"; then spr_res=ok; else spr_res=FAIL; fi
    fi
    if [ "$spr_res" != FAIL ] && [ "$REG_OK" -eq 1 ]; then
        if reg_cycle "$it"; then reg_res=ok; else reg_res=FAIL; fi
    fi
    printf '%s %s %s %s\n' "$it" "$spr_res" "$reg_res" "$elapsed" >>"$OUT_DIR/iterations.txt"
    log_info "iteration $it: spr=$spr_res reg=$reg_res t=${elapsed}s"
    if [ "$spr_res" = FAIL ] || [ "$reg_res" = FAIL ]; then
        test_result_record FAIL "Iteration $it failed (spr=$spr_res reg=$reg_res): $ITER_MSG"
        failed=1
        break
    fi
    if [ $((it % HEALTH_EVERY)) -eq 0 ]; then
        drv=$(platform_device_driver_name "$MD_DEV" || true)
        fdn=$(fd_count)
        log_info "health @ $it: driver=${drv:-none} open_fds=$fdn $(system_resource_snapshot)"
        if [ "$drv" != msm_mem_dump ]; then
            test_result_record FAIL "After iteration $it msm_mem_dump is no longer bound to its driver (driver: ${drv:-none})"
            failed=1
            break
        fi
        if [ "$fdn" -gt $((FD0 + MAX_FD_GROWTH)) ]; then
            test_result_record FAIL "Open file descriptors of this test grew from $FD0 to $fdn by iteration $it"
            failed=1
            break
        fi
    fi
done
log_info "Ran $it iterations in $(($(get_monotonic_seconds) - START))s, see iterations.txt"
log_file_with_label "iterations" "$OUT_DIR/iterations.txt" 30

if [ "$failed" -eq 0 ]; then
    if [ "$it" -eq 0 ]; then
        test_result_record FAIL "No iteration ran within the duration bound"
    else
        test_result_record PASS "$it configure, verify and reset iterations passed (SPR regions: ${NCPU}, CPUSS register dump: $([ "$REG_OK" -eq 1 ] && printf yes || printf no))"
    fi
    SNAP1=$(system_resource_snapshot)
    FD1=$(fd_count)
    log_info "Resources at end: $SNAP1 open_fds=$FD1"
    k0=$(snap_value "$SNAP0" kernel_kb)
    k1=$(snap_value "$SNAP1" kernel_kb)
    t0=$(snap_value "$SNAP0" tasks)
    t1=$(snap_value "$SNAP1" tasks)
    if [ "${k0:--1}" -ge 0 ] && [ "${k1:--1}" -ge 0 ]; then
        growth=$((k1 - k0))
        if [ "$growth" -gt "$MAX_KERNEL_GROWTH_KB" ]; then
            test_result_record FAIL "Kernel-held memory grew by ${growth}KB over $it iterations (limit ${MAX_KERNEL_GROWTH_KB}KB): $k0 -> $k1 KB"
        else
            test_result_record PASS "Kernel-held memory changed by ${growth}KB over $it iterations (limit ${MAX_KERNEL_GROWTH_KB}KB)"
        fi
    else
        log_warn "Kernel memory counters are unavailable, growth was not checked"
    fi
    if [ "${t0:--1}" -ge 0 ] && [ "${t1:--1}" -gt $((t0 + 8)) ]; then
        test_result_record FAIL "Task count grew from $t0 to $t1 over the run"
    fi
    if [ "$FD1" -gt $((FD0 + MAX_FD_GROWTH)) ]; then
        test_result_record FAIL "Open file descriptors of this test grew from $FD0 to $FD1"
    fi
    if [ "$KML_ON" -eq 1 ]; then
        printf 'scan\n' >"$KML" 2>/dev/null || true
        sleep 2
        cat "$KML" >"$OUT_DIR/kmemleak.txt" 2>/dev/null || true
        if grep -qE 'memory_dump|msm_mem_dump|spr_config|register_config' "$OUT_DIR/kmemleak.txt"; then
            test_result_record FAIL "kmemleak reports memory leaked by the memory dump driver"
            log_file_with_label "kmemleak" "$OUT_DIR/kmemleak.txt" 40
        else
            test_result_record PASS "kmemleak reports no leak from the memory dump driver"
        fi
    fi
fi
cleanup || test_result_record FAIL "The lists are not at their defaults after the test: $CLEANUP_ERR"

rc=0
memdump_kernel_faults "$LOG_MARK" run || rc=$?
case "$rc" in
    0) log_info "The kernel logged no memory dump fault during the test" ;;
    1) test_result_record FAIL "Repeated dump table configuration faulted the kernel: $(head -n 1 "$OUT_DIR/kernel-faults-run.log")" ;;
    *) log_warn "Kernel log is unavailable, faults during the test were not checked" ;;
esac
test_result_finish
