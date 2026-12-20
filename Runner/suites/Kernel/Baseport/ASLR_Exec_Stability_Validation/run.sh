#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate that userspace ASLR stays effective over many executions: every
# iteration executes a batch of fresh processes and each randomized region
# must keep the kernel's randomization width without excess repeats. Across
# the whole run no region or full layout repeats beyond the expectation of a
# uniform source, and file handles, tasks, slab and kernel-held memory do
# not grow.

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

TESTNAME="ASLR_Exec_Stability_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ITERATIONS=100
LAUNCHES=64
DURATION=300
FALLBACK_MIN_BITS=8
ASLR_LOG_REGEX='binfmt_elf|vdso'
ASLR_FAULT_REGEX='binfmt_elf|vdso|load_elf_binary|arch_setup_additional_pages|arch_mmap_rnd|arch_randomize_brk|randomize_page|randomize_stack_top|setup_arg_pages'
# Growth allowed across the run for unrelated system activity.
MAX_FILE_HANDLE_GROWTH=128
MAX_TASK_GROWTH=32
MAX_SLAB_GROWTH_KB=8192
MAX_KERNEL_MEM_GROWTH_KB=65536

usage() {
    cat <<EOF
Usage: $0 [--iterations N] [--launches N] [--duration S] [--help]

  --iterations  Batches of fresh executions, 1 to 10000 (default $ITERATIONS).
  --launches    Fresh executions per batch, 32 to 1024 (default $LAUNCHES).
  --duration    Stop after S seconds even if iterations remain, 0 for no
                limit (default $DURATION).
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --iterations|--launches|--duration)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --iterations) ITERATIONS=$2 ;;
                    --launches) LAUNCHES=$2 ;;
                    --duration) DURATION=$2 ;;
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
if ! is_unsigned_number "$ITERATIONS" || [ "$ITERATIONS" -lt 1 ] || [ "$ITERATIONS" -gt 10000 ]; then
    test_result_finish FAIL "--iterations must be an integer from 1 to 10000, got '$ITERATIONS'"
fi
if ! is_unsigned_number "$LAUNCHES" || [ "$LAUNCHES" -lt 32 ] || [ "$LAUNCHES" -gt 1024 ]; then
    test_result_finish FAIL "--launches must be an integer from 32 to 1024, got '$LAUNCHES'"
fi
if ! is_unsigned_number "$DURATION"; then
    test_result_finish FAIL "--duration must be a whole number of seconds, got '$DURATION'"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr cat od readlink sort head wc grep; then
    test_result_finish SKIP "Image-provided utilities for ASLR stability validation are unavailable (awk sed tr cat od readlink sort head wc grep)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

aslr_sampling_context
case $? in
    0) ;;
    2) test_result_finish SKIP "$ASLR_REASON" ;;
    *) test_result_finish FAIL "$ASLR_REASON" ;;
esac
if [ "$ASLR_LEVEL" -eq 0 ]; then
    test_result_finish FAIL "kernel.randomize_va_space is 0, userspace ASLR is disabled"
fi
log_info "Kernel $(uname -r 2>/dev/null), randomize_va_space=$ASLR_LEVEL, $ASLR_RND_FILE=${ASLR_RND_BITS:-unreadable}, page shift ${ASLR_PAGE_SHIFT:-unknown}"
log_info "Sampling program: $ASLR_PROGRAM -> $ASLR_PROGRAM_REAL (ELF type $ASLR_PROGRAM_TYPE)"
log_info "Iterations: $ITERATIONS of $LAUNCHES executions, duration limit: ${DURATION}s"

mkdir -p "$OUT_DIR/batch" || test_result_finish FAIL "Cannot create $OUT_DIR/batch"
ALL="$OUT_DIR/layouts.tsv"
: >"$ALL"
printf 'iteration region distinct varying_bits pairs allowed_pairs expected_bits\n' >"$OUT_DIR/iterations.log"
scan_dmesg_errors "$OUT_DIR/kernel-before" "$ASLR_LOG_REGEX" "" "$ASLR_FAULT_REGEX" >/dev/null 2>&1 || true
RES_BEFORE=$(system_resource_snapshot)
printf '0 %s\n' "$RES_BEFORE" >"$OUT_DIR/resources.log"
log_info "Resources before: $RES_BEFORE"

start_s=$(get_monotonic_seconds)
REGIONS=""
i=1
done_iter=0
fail_iter=0
first_fail=""
while [ "$i" -le "$ITERATIONS" ]; do
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - start_s)) -ge "$DURATION" ]; then
        log_info "Duration limit of ${DURATION}s reached after $done_iter iterations"
        break
    fi
    why=""
    if ! aslr_sample_layouts "$ASLR_PROGRAM" "$OUT_DIR/batch/s" "$LAUNCHES"; then
        why="executing $ASLR_PROGRAM failed: $(head -n 3 "$OUT_DIR"/batch/s-*.err 2>/dev/null | tr '\n' ' ')"
    elif ! aslr_layout_table "$OUT_DIR/batch/s" "$LAUNCHES" >"$OUT_DIR/batch/table.tsv"; then
        why="the sampled layouts cannot be parsed"
    else
        pids=$(awk '{ print $2 }' "$OUT_DIR/batch/table.tsv" | sort -u | grep -c . || true)
        [ "$pids" -eq "$LAUNCHES" ] || why="$pids distinct processes in $LAUNCHES samples"
        [ -n "$REGIONS" ] || REGIONS=$(aslr_table_regions "$OUT_DIR/batch/table.tsv")
        cat "$OUT_DIR/batch/table.tsv" >>"$ALL"
        for region in $REGIONS; do
            if ! stats=$(aslr_region_stats "$OUT_DIR/batch/table.tsv" "$region"); then
                why="${why:+$why, }$region is missing from some samples"
                continue
            fi
            # shellcheck disable=SC2086 # Fixed-format numeric fields.
            set -- $stats
            distinct=$2 varying=$3 pairs=$6 expected=$9
            shift 9
            allowed=$2
            if [ "$expected" = - ]; then
                expected=$FALLBACK_MIN_BITS
                allowed=$(values_uniform_bounds "$LAUNCHES" "$expected" | awk '{ print $2 }')
            fi
            printf '%s %s %s %s %s %s %s\n' "$i" "$region" "$distinct" "$varying" "$pairs" "$allowed" "$expected" >>"$OUT_DIR/iterations.log"
            if [ "$varying" -lt "$expected" ] || [ "$pairs" -gt "$allowed" ]; then
                why="${why:+$why, }$region has $varying varying bits (at least $expected) and $pairs repeated pairs (at most $allowed)"
            fi
        done
    fi
    if [ -n "$why" ]; then
        fail_iter=$((fail_iter + 1))
        [ -n "$first_fail" ] || first_fail="iteration $i: $why"
        mkdir -p "$OUT_DIR/failed-$i" && cp "$OUT_DIR"/batch/* "$OUT_DIR/failed-$i/" 2>/dev/null
    fi
    done_iter=$i
    if [ $((i % 10)) -eq 0 ]; then
        printf '%s %s\n' "$i" "$(system_resource_snapshot)" >>"$OUT_DIR/resources.log"
    fi
    i=$((i + 1))
done
elapsed=$(($(get_monotonic_seconds) - start_s))

if [ "$done_iter" -eq 0 ]; then
    test_result_record FAIL "No iteration completed"
elif [ "$fail_iter" -eq 0 ]; then
    test_result_record PASS "$done_iter iterations of $LAUNCHES executions in ${elapsed}s kept the randomization width of every region: $REGIONS"
else
    test_result_record FAIL "$fail_iter of $done_iter iterations lost randomization, first failing $first_fail (evidence $OUT_DIR/iterations.log)"
fi

# Whole-run repeats: a degrading random source shows up as excess repeats
# only over many samples.
n_all=$(grep -c . "$ALL" || true)
tuple_bits=0
tuple_cols=""
if [ "$n_all" -ge 2 ]; then
    for region in $REGIONS; do
        stats=$(aslr_region_stats "$ALL" "$region") || continue
        # shellcheck disable=SC2086 # Fixed-format numeric fields.
        set -- $stats
        n=$1 pairs=$6 expected=$9
        shift 9
        allowed=$2
        if [ "$expected" = - ]; then
            expected=$FALLBACK_MIN_BITS
            allowed=$(values_uniform_bounds "$n" "$expected" | awk '{ print $2 }')
        fi
        case "$region" in
            vdso) ;;
            *)
                tuple_bits=$((tuple_bits + expected))
                tuple_cols="$tuple_cols $(aslr_region_column "$region")"
                ;;
        esac
        if [ "$pairs" -le "$allowed" ]; then
            test_result_record PASS "$region: $pairs repeated pairs over all $n executions (at most $allowed for $expected random bits)"
        else
            test_result_record FAIL "$region repeats too often over the run: $pairs repeated pairs in $n executions, at most $allowed for $expected random bits"
        fi
    done
fi
if [ -n "$tuple_cols" ]; then
    full_pairs=$(awk -v cols="$tuple_cols" 'BEGIN { m = split(cols, c, " ") } { k = ""; for (i = 1; i <= m; i++) k = k " " $(c[i]); print k }' "$ALL" | lines_equal_pairs)
    full_allowed=$(values_uniform_bounds "$n_all" "$tuple_bits" | awk '{ print $2 }')
    if [ "$full_pairs" -le "$full_allowed" ]; then
        test_result_record PASS "No full layout repeated beyond expectation over $n_all executions ($full_pairs repeated pairs, at most $full_allowed for $tuple_bits combined bits)"
    else
        test_result_record FAIL "$full_pairs pairs of executions got the same full layout over the run, at most $full_allowed expected for $tuple_bits combined random bits"
    fi
fi

RES_AFTER=$(system_resource_snapshot)
printf 'end %s\n' "$RES_AFTER" >>"$OUT_DIR/resources.log"
log_info "Resources after: $RES_AFTER"
if growth=$(system_resource_growth "$RES_BEFORE" "$RES_AFTER" "$MAX_FILE_HANDLE_GROWTH" "$MAX_TASK_GROWTH" "$MAX_SLAB_GROWTH_KB" "$MAX_KERNEL_MEM_GROWTH_KB"); then
    test_result_record PASS "No resource growth over $n_all executions: $(system_resource_summary "$RES_BEFORE" "$RES_AFTER")"
else
    log_file_with_label "resources" "$OUT_DIR/resources.log" 20
    test_result_record FAIL "Resources grew over $n_all executions: $(printf '%s' "$growth" | tr '\n' ',') see $OUT_DIR/resources.log"
fi

kernel_log_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$ASLR_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log" "$ASLR_FAULT_REGEX"
case $? in
    0)
        log_file_with_label "kernel" "$OUT_DIR/kernel-new-errors.log" 20
        test_result_record FAIL "New kernel errors were logged during the executions, see $OUT_DIR/kernel-new-errors.log"
        ;;
    1)
        test_result_record PASS "No new exec or vDSO errors and no kernel faults in the ELF loader or address randomization code were logged"
        ;;
    *)
        test_result_record SKIP "The kernel log is unavailable, new kernel errors cannot be checked"
        ;;
esac

test_result_finish
