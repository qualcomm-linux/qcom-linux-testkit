#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure the per-operation cost of the Memory Dump V2 CPUSS dump table
# interfaces: SPR and register writes, listing reads and resets, with warm-up,
# several samples and min/median/max in a results table. Debug build.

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

TESTNAME="Memory_Dump_CPUSS_Config_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

REQUIRED=0
SAMPLES=7
BATCH=50
WARMUP=1
MAX_SPR_WRITE_US=0
MAX_REG_WRITE_US=0
MAX_READ_US=0
MAX_RESET_US=0

usage() {
    cat <<USG
Usage: $0 [--required 0|1] [--samples N] [--batch N] [--warmup N]
          [--max-spr-write-us US] [--max-reg-write-us US] [--max-read-us US]
          [--max-reset-us US] [--help]

Measures the cost of the Memory Dump V2 CPUSS dump table interfaces of
msm_mem_dump (debug build, idle system): per-operation time of spr_config and
register_config writes, of reading spr_config and register_config listings
holding BATCH entries, and of sprs_register_reset and register_reset. Each
metric has --warmup discarded samples and --samples measured samples; the
min, median and max are reported in microseconds per operation with a loop
baseline (the same loop writing a regular file). Goals default to 0 (not
enforced) and are never derived from one run. PASS needs every metric
measured with valid data; a supplied goal that the median misses is a FAIL.

  --samples N   measured samples per metric (default 7)
  --batch N     operations per sample, 1..100 (default 50)
  --warmup N    discarded samples per metric (default 1)
USG
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --required) [ "$#" -ge 2 ] || test_result_finish FAIL "--required needs a value"; REQUIRED=$2; shift 2 ;;
        --samples) [ "$#" -ge 2 ] || test_result_finish FAIL "--samples needs a value"; SAMPLES=$2; shift 2 ;;
        --batch) [ "$#" -ge 2 ] || test_result_finish FAIL "--batch needs a value"; BATCH=$2; shift 2 ;;
        --warmup) [ "$#" -ge 2 ] || test_result_finish FAIL "--warmup needs a value"; WARMUP=$2; shift 2 ;;
        --max-spr-write-us) [ "$#" -ge 2 ] || test_result_finish FAIL "--max-spr-write-us needs a value"; MAX_SPR_WRITE_US=$2; shift 2 ;;
        --max-reg-write-us) [ "$#" -ge 2 ] || test_result_finish FAIL "--max-reg-write-us needs a value"; MAX_REG_WRITE_US=$2; shift 2 ;;
        --max-read-us) [ "$#" -ge 2 ] || test_result_finish FAIL "--max-read-us needs a value"; MAX_READ_US=$2; shift 2 ;;
        --max-reset-us) [ "$#" -ge 2 ] || test_result_finish FAIL "--max-reset-us needs a value"; MAX_RESET_US=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
case "$REQUIRED" in 0|1) ;; *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;; esac
for v in "$SAMPLES" "$BATCH" "$WARMUP" "$MAX_SPR_WRITE_US" "$MAX_REG_WRITE_US" "$MAX_READ_US" "$MAX_RESET_US"; do
    is_unsigned_number "$v" || test_result_finish FAIL "numeric options must be unsigned integers, got '$v'"
done
if [ "$SAMPLES" -lt 3 ] || [ "$BATCH" -lt 1 ] || [ "$BATCH" -gt 100 ]; then
    test_result_finish FAIL "--samples must be at least 3 and --batch 1..100, got samples=$SAMPLES batch=$BATCH"
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed cat wc sort tr; then
    test_result_finish SKIP "Image-provided utilities for Memory Dump V2 validation are unavailable (awk grep sed cat wc sort tr)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

memdump_prepare "$REQUIRED" any
LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
get_clock_ns >/dev/null || test_result_finish SKIP "No nanosecond clock (date +%s%N or /proc/uptime) is available for timing"
log_info "Workload: idle system, debug build, $SAMPLES samples of $BATCH operations after $WARMUP warm-up samples; loops run in the shell, baseline = same loop on a regular file; load average $(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)"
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
    [ "$cl_rc" -eq 0 ] || log_error "Cleanup failed: $CLEANUP_ERR"
    return "$cl_rc"
}
# shellcheck disable=SC2034 # Run by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME was interrupted"' HUP INT TERM

CPU=""
if [ "$MD_HAS_SPR" -eq 1 ]; then
    memdump_spr_cpu_list "$OUT_DIR/spr-cpus.txt" || test_result_finish FAIL "sprs_format_version lists no CPU with an SPR dump region"
    memdump_spr_entries "$OUT_DIR/entries-initial.txt" || test_result_finish FAIL "spr_config is not readable"
    if [ -s "$OUT_DIR/entries-initial.txt" ]; then
        memdump_finish_skip_keep_fail "SPR dump collection is already configured, the measurements were skipped and the lists left unchanged"
    fi
    CPU=$(awk 'NR == 1 { print $1 }' "$OUT_DIR/spr-cpus.txt")
    CHANGED_SPR=1
fi
REG_OK=0
if [ "$MD_HAS_REG" -eq 1 ]; then
    if memdump_reg_prepare_default; then
        REG_OK=1
        CHANGED_REG=1
    else
        test_result_record SKIP "The CPUSS register dump is already configured, its measurements were skipped and the list left unchanged"
    fi
fi
if [ "$MD_HAS_SPR" -eq 0 ] && [ "$REG_OK" -eq 0 ]; then
    memdump_finish_skip_keep_fail "No dump table interface is free to measure"
fi

TABLE="$OUT_DIR/kpi-results.txt"
printf '%-24s %-8s %8s %12s %12s %12s\n' metric unit samples min median max >"$TABLE"
SAMPLE_FILE="$OUT_DIR/samples.txt"
: >"$SAMPLE_FILE"

# elapsed_us <start_ns> <end_ns> <ops>: microseconds per operation, 3 decimals.
elapsed_us() {
    awk -v s="$1" -v e="$2" -v n="$3" 'BEGIN { printf "%.3f", (e - s) / n / 1000 }'
}
# measure <metric> <setup-function> <loop-function> <ops>
# Runs warm-up then samples; setup restores a known state before each sample.
measure() {
    m_name=$1
    m_setup=$2
    m_loop=$3
    m_ops=$4
    m_file="$OUT_DIR/$m_name.samples"
    : >"$m_file"
    m_i=0
    while [ "$m_i" -lt $((WARMUP + SAMPLES)) ]; do
        $m_setup || { test_result_record FAIL "$m_name: could not prepare sample $m_i: $KPI_ERR"; return 1; }
        t0=$(get_clock_ns) || { test_result_record FAIL "$m_name: clock read failed"; return 1; }
        $m_loop || { test_result_record FAIL "$m_name: operation failed in sample $m_i: $KPI_ERR"; return 1; }
        t1=$(get_clock_ns) || { test_result_record FAIL "$m_name: clock read failed"; return 1; }
        us=$(elapsed_us "$t0" "$t1" "$m_ops")
        if ! awk -v u="$us" 'BEGIN { exit !(u > 0) }'; then
            test_result_record FAIL "$m_name: invalid sample $m_i (elapsed ${us}us/op, clock resolution too coarse for $m_ops operations)"
            return 1
        fi
        if [ "$m_i" -ge "$WARMUP" ]; then
            printf '%s\n' "$us" >>"$m_file"
            printf '%s %s %s\n' "$m_name" "$((m_i - WARMUP + 1))" "$us" >>"$SAMPLE_FILE"
        fi
        m_i=$((m_i + 1))
    done
    m_stats=$(numeric_min_median_max "$m_file") || { test_result_record FAIL "$m_name: no valid sample"; return 1; }
    # shellcheck disable=SC2086 # numeric_min_median_max prints four numeric fields to split.
    set -- $m_stats
    printf '%-24s %-8s %8s %12s %12s %12s\n' "$m_name" "us/op" "$1" "$2" "$3" "$4" >>"$TABLE"
    log_info "$m_name: samples=$1 min=$2 median=$3 max=$4 us/op; raw: $(tr '\n' ' ' <"$m_file")"
    KPI_MEDIAN=$3
    return 0
}
# check_goal <metric> <median> <goal>
check_goal() {
    [ "$3" -gt 0 ] || return 0
    if awk -v m="$2" -v g="$3" 'BEGIN { exit !(m > g) }'; then
        test_result_record FAIL "$1: median ${2}us/op exceeds the goal of ${3}us/op"
    else
        test_result_record PASS "$1: median ${2}us/op meets the goal of ${3}us/op"
    fi
}

KPI_ERR=""
# Loop baseline: the same shell loop writing a regular file.
base_setup() { : >"$OUT_DIR/baseline.file"; }
base_loop() {
    b_k=0
    while [ "$b_k" -lt "$BATCH" ]; do
        printf '%s\n' "$((1000 + b_k)) 0" >"$OUT_DIR/baseline.file" || return 1
        b_k=$((b_k + 1))
    done
}
measure loop_baseline base_setup base_loop "$BATCH" || test_result_finish FAIL "The loop baseline could not be measured"
BASE=$KPI_MEDIAN

if [ "$MD_HAS_SPR" -eq 1 ]; then
    spr_setup() { memdump_spr_reset "$OUT_DIR/kpi.err" || { KPI_ERR=$(cat "$OUT_DIR/kpi.err"); return 1; }; }
    spr_write_loop() {
        w_k=0
        while [ "$w_k" -lt "$BATCH" ]; do
            if ! sysfs_attr_write "$MD_DEV/spr_config" "$((1000 + w_k)) $CPU" "$OUT_DIR/kpi.err"; then
                KPI_ERR="write $w_k: $(cat "$OUT_DIR/kpi.err")"
                return 1
            fi
            w_k=$((w_k + 1))
        done
    }
    spr_fill_setup() { spr_setup && spr_write_loop; }
    spr_read_loop() {
        r_k=0
        while [ "$r_k" -lt "$BATCH" ]; do
            cat "$MD_DEV/spr_config" >"$OUT_DIR/kpi.read" || { KPI_ERR="read $r_k failed"; return 1; }
            r_k=$((r_k + 1))
        done
    }
    spr_reset_loop() {
        z_k=0
        while [ "$z_k" -lt "$BATCH" ]; do
            memdump_spr_reset "$OUT_DIR/kpi.err" || { KPI_ERR="reset $z_k: $(cat "$OUT_DIR/kpi.err")"; return 1; }
            z_k=$((z_k + 1))
        done
    }
    if measure spr_config_write spr_setup spr_write_loop "$BATCH"; then
        check_goal spr_config_write "$KPI_MEDIAN" "$MAX_SPR_WRITE_US"
    fi
    if measure spr_config_read spr_fill_setup spr_read_loop "$BATCH"; then
        check_goal spr_config_read "$KPI_MEDIAN" "$MAX_READ_US"
        if [ "$(wc -l <"$OUT_DIR/kpi.read" | tr -d ' ')" -lt "$BATCH" ]; then
            test_result_record FAIL "spr_config_read: the listing held fewer than $BATCH lines, the measured read was not of a populated list"
        fi
    fi
    if measure sprs_register_reset spr_fill_setup spr_reset_loop "$BATCH"; then
        check_goal sprs_register_reset "$KPI_MEDIAN" "$MAX_RESET_US"
    fi
fi

if [ "$REG_OK" -eq 1 ]; then
    reg_setup() { memdump_reg_reset "$OUT_DIR/kpi.err" || { KPI_ERR=$(cat "$OUT_DIR/kpi.err"); return 1; }; }
    reg_write_loop() {
        g_k=0
        while [ "$g_k" -lt "$BATCH" ]; do
            if ! memdump_reg_add "$OUT_DIR/kpi.err" "$(printf '%x %x w 0' "$((0x20000 + g_k * 4))" "$((g_k + 1))")"; then
                KPI_ERR="write $g_k: $(cat "$OUT_DIR/kpi.err")"
                return 1
            fi
            g_k=$((g_k + 1))
        done
    }
    reg_fill_setup() { reg_setup && reg_write_loop; }
    reg_read_loop() {
        q_k=0
        while [ "$q_k" -lt "$BATCH" ]; do
            cat "$MD_DEV/register_config" >"$OUT_DIR/kpi.rread" || { KPI_ERR="read $q_k failed"; return 1; }
            q_k=$((q_k + 1))
        done
    }
    reg_reset_loop() {
        y_k=0
        while [ "$y_k" -lt "$BATCH" ]; do
            memdump_reg_reset "$OUT_DIR/kpi.err" || { KPI_ERR="reset $y_k: $(cat "$OUT_DIR/kpi.err")"; return 1; }
            y_k=$((y_k + 1))
        done
    }
    if measure register_config_write reg_setup reg_write_loop "$BATCH"; then
        check_goal register_config_write "$KPI_MEDIAN" "$MAX_REG_WRITE_US"
    fi
    if measure register_config_read reg_fill_setup reg_read_loop "$BATCH"; then
        check_goal register_config_read "$KPI_MEDIAN" "$MAX_READ_US"
        if [ "$(grep -c ', w$' "$OUT_DIR/kpi.rread")" -lt "$BATCH" ]; then
            test_result_record FAIL "register_config_read: the listing held fewer than $BATCH registers, the measured read was not of a populated list"
        fi
    fi
    if measure register_reset reg_fill_setup reg_reset_loop "$BATCH"; then
        check_goal register_reset "$KPI_MEDIAN" "$MAX_RESET_US"
    fi
fi

log_info "KPI results (loop baseline median ${BASE}us/op; $SAMPLES samples of $BATCH operations):"
log_file_with_label "kpi results" "$TABLE" 20
cleanup || test_result_record FAIL "The lists are not at their defaults after the test: $CLEANUP_ERR"

rc=0
memdump_kernel_faults "$LOG_MARK" run || rc=$?
case "$rc" in
    0) log_info "The kernel logged no memory dump fault during the test" ;;
    1) test_result_record FAIL "The measurements faulted the kernel: $(head -n 1 "$OUT_DIR/kernel-faults-run.log")" ;;
    *) log_warn "Kernel log is unavailable, faults during the test were not checked" ;;
esac
if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_record PASS "All $(($(wc -l <"$TABLE") - 2)) dump table metrics were measured with valid data (see kpi-results.txt)"
fi
test_result_finish
