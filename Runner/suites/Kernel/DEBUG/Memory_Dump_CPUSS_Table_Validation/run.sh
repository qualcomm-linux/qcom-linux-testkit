#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the Memory Dump V2 CPUSS dump table as exposed by msm_mem_dump:
# per-CPU SPR and CPUSS register dump regions against the possible and online
# CPUs, format versions, region wiring, capacity and isolation. Debug build.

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

TESTNAME="Memory_Dump_CPUSS_Table_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

REQUIRED=0
FILL_LIMIT=4096
EXPECT_ALL_CPUS=1

usage() {
    cat <<USG
Usage: $0 [--required 0|1] [--fill-limit N] [--expect-all-cpus 0|1] [--help]

Checks the Memory Dump V2 dump table as seen through msm_mem_dump: the
attribute sets match the table, the CPUs with an SPR dump region match the
possible and online CPUs, every region has format version 1 (SPR) or 2 (CPUSS
register dump), regions are separate and have the same capacity.

  --required 0|1        1 fails instead of skipping when Memory Dump V2 is not
                        enabled in this kernel (default 0)
  --fill-limit N        most SPR writes per CPU while measuring a region's
                        capacity (default 4096)
  --expect-all-cpus 0|1 1 requires an SPR region for every possible CPU below
                        MEMDUMP_MAX_CORE (default 1)
USG
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --required) [ "$#" -ge 2 ] || test_result_finish FAIL "--required needs a value"; REQUIRED=$2; shift 2 ;;
        --fill-limit) [ "$#" -ge 2 ] || test_result_finish FAIL "--fill-limit needs a value"; FILL_LIMIT=$2; shift 2 ;;
        --expect-all-cpus) [ "$#" -ge 2 ] || test_result_finish FAIL "--expect-all-cpus needs a value"; EXPECT_ALL_CPUS=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
case "$REQUIRED" in 0|1) ;; *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;; esac
case "$EXPECT_ALL_CPUS" in 0|1) ;; *) test_result_finish FAIL "--expect-all-cpus must be 0 or 1, got '$EXPECT_ALL_CPUS'" ;; esac
if ! is_unsigned_number "$FILL_LIMIT" || [ "$FILL_LIMIT" -lt 1 ]; then
    test_result_finish FAIL "--fill-limit must be a positive integer, got '$FILL_LIMIT'"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed cat wc sort cmp tr; then
    test_result_finish SKIP "Image-provided utilities for Memory Dump V2 validation are unavailable (awk grep sed cat wc sort cmp tr)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
scan_dmesg_errors "$OUT_DIR" "memory_dump|msm_mem_dump|mem dump" "" "" >/dev/null 2>&1 || true
log_info "Kernel log access: ${DMESG_ACCESS_STATUS:-unknown}"

memdump_prepare "$REQUIRED" any
LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
CHANGED=0
CLEANUP_ERR=""

cleanup() {
    [ "$CHANGED" -eq 1 ] || return 0
    CHANGED=0
    if ! memdump_spr_reset "$OUT_DIR/cleanup-reset.err"; then
        CLEANUP_ERR="sprs_register_reset rejected 1: $(cat "$OUT_DIR/cleanup-reset.err" 2>/dev/null)"
    elif ! memdump_spr_entries "$OUT_DIR/entries-final.txt"; then
        CLEANUP_ERR="spr_config is not readable after the reset"
    elif [ -s "$OUT_DIR/entries-final.txt" ]; then
        CLEANUP_ERR="spr_config still lists SPRs after the reset"
    else
        log_info "Cleanup: SPR lists emptied"
        return 0
    fi
    log_error "Cleanup failed: $CLEANUP_ERR"
    return 1
}
# shellcheck disable=SC2034 # Run by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME was interrupted"' HUP INT TERM

# Boot-time table construction errors, from the whole retained kernel log.
if kernel_log_since 0 "$OUT_DIR/kernel-boot.log" 2>/dev/null; then
    grep -E 'MSM Memory Dump|mem dump base table|Data dump setup failed|Memory Dump table set up|shm bridge|Couldn.t create sysfs|Fail to create files' "$OUT_DIR/kernel-boot.log" | head -n 20 >"$OUT_DIR/kernel-memdump-lines.log" || true
    log_file_with_label "memory dump boot messages" "$OUT_DIR/kernel-memdump-lines.log" 20
    bad=$(grep -E 'Data dump setup failed|Memory Dump table set up is failed|mem dump base table (entry [0-9]+ invalid|does not exist)|mem dump (apps )?data table register failed|Failed to create shm bridge|mapping failed|Couldn.t create sysfs|Fail to create files' "$OUT_DIR/kernel-memdump-lines.log" | head -n 1)
    if [ -n "$bad" ]; then
        test_result_record FAIL "The dump table was not built cleanly: $bad"
    else
        test_result_record PASS "No dump table construction error in the kernel log ($(wc -l <"$OUT_DIR/kernel-memdump-lines.log" | tr -d ' ') memory dump lines)"
    fi
else
    log_warn "Kernel log is unavailable, dump table construction messages were not checked"
fi

# Possible and online CPUs.
memdump_possible_cpus >"$OUT_DIR/possible.txt" || : >"$OUT_DIR/possible.txt"
get_online_cpus >"$OUT_DIR/online.txt" 2>/dev/null || : >"$OUT_DIR/online.txt"
possible=$(tr '\n' ' ' <"$OUT_DIR/possible.txt")
online=$(tr '\n' ' ' <"$OUT_DIR/online.txt")
log_info "Possible CPUs: ${possible:-unknown}; online CPUs: ${online:-unknown}; driver MAX_CORE_NUM=$MEMDUMP_MAX_CORE"

if [ "$MD_HAS_SPR" -eq 1 ]; then
    if ! memdump_spr_cpu_list "$OUT_DIR/spr-cpus.txt"; then
        log_file_with_label "sprs_format_version" "$OUT_DIR/spr-cpus.txt.raw" 20
        test_result_finish FAIL "sprs_format_version lists no CPU with an SPR dump region although spr_config exists"
    fi
    log_info "SPR dump regions (cpu version):"
    log_file_with_label "spr regions" "$OUT_DIR/spr-cpus.txt" 40
    cpus=$(awk '{ printf "%s%s", sep, $1; sep = " " }' "$OUT_DIR/spr-cpus.txt")
    ncpus=$(wc -l <"$OUT_DIR/spr-cpus.txt" | tr -d ' ')
    dups=$(awk '{ print $1 }' "$OUT_DIR/spr-cpus.txt" | sort -n | uniq -d | tr '\n' ' ')
    if [ -n "$dups" ]; then
        test_result_record FAIL "sprs_format_version lists CPU(s) more than once: $dups, two dump table entries share one CPU"
    else
        test_result_record PASS "Each of the $ncpus SPR dump regions belongs to a distinct CPU (CPUs $cpus)"
    fi
    badver=$(awk '$2 != 1 { printf "cpu%s=%s ", $1, $2 }' "$OUT_DIR/spr-cpus.txt")
    if [ -n "$badver" ]; then
        test_result_record FAIL "SPR regions report a format version other than 1: $badver"
    else
        test_result_record PASS "All $ncpus SPR regions report format version 1"
    fi
    outside=""
    for c in $cpus; do
        grep -qx "$c" "$OUT_DIR/possible.txt" || outside="$outside cpu$c"
        [ "$c" -lt "$MEMDUMP_MAX_CORE" ] || outside="$outside cpu$c(>=MAX_CORE_NUM)"
    done
    if [ ! -s "$OUT_DIR/possible.txt" ]; then
        test_result_record SKIP "The possible CPU mask is unreadable, SPR regions were not compared with the CPUs"
    elif [ -n "$outside" ]; then
        test_result_record FAIL "SPR dump regions exist for CPUs this kernel does not have or the driver cannot index:$outside (possible: $possible)"
    else
        test_result_record PASS "Every SPR dump region belongs to a possible CPU (possible: $possible)"
    fi
    if [ -s "$OUT_DIR/possible.txt" ]; then
        missing=""
        while read -r c; do
            [ -n "$c" ] || continue
            [ "$c" -lt "$MEMDUMP_MAX_CORE" ] || continue
            awk -v c="$c" '$1 == c { f = 1 } END { exit !f }' "$OUT_DIR/spr-cpus.txt" || missing="$missing cpu$c"
        done <"$OUT_DIR/possible.txt"
        if [ -z "$missing" ]; then
            test_result_record PASS "Every possible CPU below $MEMDUMP_MAX_CORE has an SPR dump region"
        elif [ "$EXPECT_ALL_CPUS" -eq 1 ]; then
            test_result_record FAIL "Possible CPUs without an SPR dump region:$missing, a crash would not save their SPRs (regions: $cpus)"
        else
            log_warn "Possible CPUs without an SPR dump region:$missing (--expect-all-cpus 0)"
        fi
        offregion=""
        while read -r c; do
            [ -n "$c" ] || continue
            awk -v c="$c" '$1 == c { f = 1 } END { exit !f }' "$OUT_DIR/spr-cpus.txt" || offregion="$offregion cpu$c"
        done <"$OUT_DIR/online.txt"
        if [ -z "$offregion" ]; then
            test_result_record PASS "Every online CPU has an SPR dump region"
        elif [ "$EXPECT_ALL_CPUS" -eq 1 ]; then
            test_result_record FAIL "Online CPUs without an SPR dump region:$offregion; the SoC dump table (memory_dump_dev.c) or MAX_CORE_NUM of the running kernel does not cover them"
        fi
    fi
else
    log_info "No per-CPU SPR dump regions on this SoC, SPR table checks are not applicable"
fi

if [ "$MD_HAS_REG" -eq 1 ]; then
    ver=$(sysfs_attr_read "$MD_DEV/format_version" || printf 'unreadable')
    num=$(sysfs_attr_read "$MD_DEV/core_reg_num" || printf 'unreadable')
    log_info "CPUSS register dump region: format_version=$ver core_reg_num=$num"
    if [ "$ver" = 2 ]; then
        test_result_record PASS "The CPUSS register dump region reports format version 2"
    elif [ "$ver" = 0 ] && [ "$num" = 0 ]; then
        test_result_record FAIL "The CPUSS register dump region is uninitialised after boot (format_version 0, core_reg_num 0): the driver probe never calls update_reg_dump_table, so the region carries no input magic or version 2 until register_reset 1 is written"
    else
        test_result_record FAIL "The CPUSS register dump region reports format version '$ver', the driver writes 2"
    fi
fi

# Region wiring: give CPU n (n+1)... distinct entry counts, each region must list
# exactly its own entries. A table entry mapped to another CPU's memory shows up.
if [ "$MD_HAS_SPR" -eq 1 ]; then
    if ! memdump_spr_entries "$OUT_DIR/entries-initial.txt"; then
        test_result_finish FAIL "spr_config is not readable"
    fi
    if [ -s "$OUT_DIR/entries-initial.txt" ]; then
        log_file_with_label "initial cpu spr" "$OUT_DIR/entries-initial.txt" 20
        memdump_finish_skip_keep_fail "SPR dump collection is already configured, the region wiring and capacity checks were skipped and the lists left unchanged"
    fi
    CHANGED=1
    : >"$OUT_DIR/wiring-expected.txt"
    k=0
    for c in $cpus; do
        k=$((k + 1))
        j=0
        while [ "$j" -lt "$k" ]; do
            if ! sysfs_attr_write "$MD_DEV/spr_config" "$((5000 + c)) $c" "$OUT_DIR/wiring.err"; then
                test_result_record FAIL "spr_config rejected an SPR for CPU$c: $(cat "$OUT_DIR/wiring.err")"
                break
            fi
            printf '%s %s\n' "$c" "$((5000 + c))" >>"$OUT_DIR/wiring-expected.txt"
            j=$((j + 1))
        done
    done
    memdump_spr_entries "$OUT_DIR/wiring-actual.txt" || true
    if cmp -s "$OUT_DIR/wiring-expected.txt" "$OUT_DIR/wiring-actual.txt"; then
        test_result_record PASS "Each of the $ncpus regions lists exactly its own entries (CPU n holds n+1... distinct counts, $(wc -l <"$OUT_DIR/wiring-expected.txt" | tr -d ' ') entries)"
    else
        test_result_record FAIL "SPR regions do not hold the entries written to them, see wiring-expected.txt and wiring-actual.txt"
        log_file_with_label "expected" "$OUT_DIR/wiring-expected.txt" 30
        log_file_with_label "actual" "$OUT_DIR/wiring-actual.txt" 30
    fi
    memdump_spr_reset "$OUT_DIR/reset.err" || test_result_finish FAIL "sprs_register_reset rejected 1: $(cat "$OUT_DIR/reset.err")"

    # Capacity of every region: the same table entry size must give the same
    # number of SPRs, and filling one region must not touch another.
    first=${cpus%% *}
    : >"$OUT_DIR/capacity.txt"
    limited=0
    iso_bad=""
    for c in $cpus; do
        memdump_spr_reset "$OUT_DIR/reset.err" || test_result_finish FAIL "sprs_register_reset rejected 1: $(cat "$OUT_DIR/reset.err")"
        if [ "$c" != "$first" ]; then
            sysfs_attr_write "$MD_DEV/spr_config" "4242 $first" "$OUT_DIR/marker.err" || iso_bad="$iso_bad cpu$first(marker rejected)"
        fi
        if n=$(memdump_spr_fill "$c" 7 "$FILL_LIMIT" "$OUT_DIR/fill.err"); then
            :
        else
            limited=1
        fi
        printf '%s %s %s\n' "$c" "$n" "$(cat "$OUT_DIR/fill.err")" >>"$OUT_DIR/capacity.txt"
        if [ "$c" != "$first" ]; then
            memdump_spr_entries "$OUT_DIR/iso.txt" || true
            [ "$(awk -v f="$first" '$1 == f { printf "%s;", $2 }' "$OUT_DIR/iso.txt")" = "4242;" ] || iso_bad="$iso_bad cpu$first(after filling cpu$c)"
        fi
    done
    log_info "Region capacity (cpu accepted-writes terminating-errno):"
    log_file_with_label "capacity" "$OUT_DIR/capacity.txt" 40
    memdump_spr_reset "$OUT_DIR/reset.err" || true
    if [ "$limited" -eq 1 ]; then
        log_warn "Some region accepted $FILL_LIMIT writes without filling, capacity uniformity not decided (--fill-limit)"
    else
        stats=$(awk '{ print $2 }' "$OUT_DIR/capacity.txt" | values_summary_stats)
        log_info "Capacity writes count/min/median/max: $stats"
        if awk '{ if (NR == 1) v = $2; else if ($2 != v) d = 1 } END { exit d ? 0 : 1 }' "$OUT_DIR/capacity.txt"; then
            test_result_record FAIL "SPR regions have different capacities, see capacity.txt: $stats"
        else
            test_result_record PASS "All $ncpus SPR regions hold the same number of SPRs before ENOMEM ($stats)"
        fi
        if awk '$0 !~ /allocate memory/ { b = 1 } END { exit b ? 0 : 1 }' "$OUT_DIR/capacity.txt"; then
            test_result_record FAIL "A full SPR region stopped with an error other than ENOMEM, see capacity.txt"
        fi
    fi
    if [ -n "$iso_bad" ]; then
        test_result_record FAIL "Filling one SPR region changed another region:$iso_bad"
    else
        test_result_record PASS "Filling a region to ENOMEM leaves the list of CPU$first untouched"
    fi
    cleanup || test_result_record FAIL "The SPR lists are not empty after the test: $CLEANUP_ERR"
fi

rc=0
memdump_kernel_faults "$LOG_MARK" run || rc=$?
case "$rc" in
    0) log_info "The kernel logged no memory dump fault during the test" ;;
    1) test_result_record FAIL "Reading the dump table interfaces faulted the kernel: $(head -n 1 "$OUT_DIR/kernel-faults-run.log")" ;;
    *) log_warn "Kernel log is unavailable, faults during the test were not checked" ;;
esac

test_result_finish
