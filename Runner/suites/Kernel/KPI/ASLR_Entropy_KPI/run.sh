#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure userspace ASLR entropy: over N freshly executed processes, count the
# distinct stack, mmap (shared library), vDSO, PIE and brk offsets, estimate
# their entropy in bits, and compare each with the width the kernel applies
# for the configured vm.mmap_rnd_bits, page size and ELF alignment. Reports a
# KPI table of bits per region, with optional per-region goals.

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

TESTNAME="ASLR_Entropy_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

LAUNCHES=512
# Without a kernel model of the width (other architectures), at least this
# many bits must vary, as in ASLR_Userspace_Validation.
FALLBACK_MIN_BITS=8
GOAL_STACK=""
GOAL_MMAP=""
GOAL_VDSO=""
GOAL_PIE=""
GOAL_BRK=""

usage() {
    cat <<EOF
Usage: $0 [--launches N] [--goal-stack-bits B] [--goal-mmap-bits B]
          [--goal-vdso-bits B] [--goal-pie-bits B] [--goal-brk-bits B] [--help]

  --launches         Freshly executed processes to sample, 32 to 4096
                     (default $LAUNCHES).
  --goal-*-bits      Optional goals: the estimated entropy of the stack,
                     mmap (shared library base), vDSO, PIE base or brk
                     offset must be at least B bits.
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --launches|--goal-stack-bits|--goal-mmap-bits|--goal-vdso-bits|--goal-pie-bits|--goal-brk-bits)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --launches) LAUNCHES=$2 ;;
                    --goal-stack-bits) GOAL_STACK=$2 ;;
                    --goal-mmap-bits) GOAL_MMAP=$2 ;;
                    --goal-vdso-bits) GOAL_VDSO=$2 ;;
                    --goal-pie-bits) GOAL_PIE=$2 ;;
                    --goal-brk-bits) GOAL_BRK=$2 ;;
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

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

if ! is_unsigned_number "$LAUNCHES" || [ "$LAUNCHES" -lt 32 ] || [ "$LAUNCHES" -gt 4096 ]; then
    test_result_finish FAIL "--launches must be an integer from 32 to 4096, got '$LAUNCHES'"
fi
for goal in "$GOAL_STACK" "$GOAL_MMAP" "$GOAL_VDSO" "$GOAL_PIE" "$GOAL_BRK"; do
    if [ -n "$goal" ] && { ! is_unsigned_number "$goal" || [ "$goal" -gt 48 ]; }; then
        test_result_finish FAIL "Entropy goals must be whole numbers of bits up to 48, got '$goal'"
    fi
done

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr cat od readlink sort head wc grep; then
    test_result_finish SKIP "Image-provided utilities for ASLR entropy measurement are unavailable (awk sed tr cat od readlink sort head wc grep)"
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
    test_result_finish FAIL "kernel.randomize_va_space is 0, userspace ASLR is disabled and every region has 0 bits of entropy"
fi
log_info "Kernel $(uname -r 2>/dev/null), $(uname -m 2>/dev/null), randomize_va_space=$ASLR_LEVEL, $ASLR_RND_FILE=${ASLR_RND_BITS:-unreadable}, page shift ${ASLR_PAGE_SHIFT:-unknown}"
log_info "Sampling program: $ASLR_PROGRAM -> $ASLR_PROGRAM_REAL (ELF type $ASLR_PROGRAM_TYPE, compat $ASLR_COMPAT, PT_LOAD alignment $ASLR_CODE_ALIGN bytes)"

mkdir -p "$OUT_DIR/samples" || test_result_finish FAIL "Cannot create $OUT_DIR/samples"
aslr_sample_layouts "$ASLR_PROGRAM" "$OUT_DIR/samples/s" "$LAUNCHES" ||
    test_result_finish FAIL "Executing $ASLR_PROGRAM to sample /proc/self failed, see $OUT_DIR/samples/s-*.err"
TABLE="$OUT_DIR/layouts.tsv"
aslr_layout_table "$OUT_DIR/samples/s" "$LAUNCHES" >"$TABLE" ||
    test_result_finish FAIL "Cannot parse the sampled layouts in $OUT_DIR/samples"
rows=$(grep -c . "$TABLE" || true)
pids=$(awk '{ print $2 }' "$TABLE" | sort -u | grep -c . || true)
if [ "$rows" -ne "$LAUNCHES" ] || [ "$pids" -ne "$LAUNCHES" ]; then
    test_result_finish FAIL "Expected $LAUNCHES samples from distinct processes, got $rows samples from $pids processes"
fi
case " $(awk '{ print $2 }' "$TABLE" | tr '\n' ' ') " in
    *" $$ "*) test_result_finish FAIL "A sample reports this shell's pid $$, $ASLR_PROGRAM did not run as a separate executed process" ;;
esac
test_result_record PASS "$LAUNCHES samples from $LAUNCHES distinct executed processes"

REGIONS=$(aslr_table_regions "$TABLE")
log_info "Regions measured: $REGIONS (lib is the mmap base region, code the PIE base, brk the start_brk offset from end_data)"
[ "$ASLR_PROGRAM_TYPE" = dyn ] || log_info "$ASLR_PROGRAM_REAL is not PIE, the PIE base cannot be measured with it"
[ "$ASLR_LEVEL" -eq 2 ] || log_info "randomize_va_space=$ASLR_LEVEL does not randomize brk, the brk offset is not measured"

KPI="$OUT_DIR/kpi.tsv"
printf 'region\tsamples\tdistinct\tvarying_bits\tbit_entropy\tpairs\tallowed_pairs\tcollision_entropy\texpected_bits\tresult\n' >"$KPI"
for region in $REGIONS; do
    case "$region" in
        stack) label=stack goal=$GOAL_STACK ;;
        lib) label=mmap goal=$GOAL_MMAP ;;
        vdso) label=vdso goal=$GOAL_VDSO ;;
        code) label=pie goal=$GOAL_PIE ;;
        brk) label=brk goal=$GOAL_BRK ;;
    esac
    if ! stats=$(aslr_region_stats "$TABLE" "$region"); then
        test_result_record FAIL "$label: the region is missing from some samples, see $TABLE"
        continue
    fi
    # shellcheck disable=SC2086 # Fixed-format numeric fields.
    set -- $stats
    n=$1 distinct=$2 varying=$3 hbits=$5 pairs=$6 h2=$7 bound=$8 expected=$9
    shift 9
    allowed=$2 floor=$3
    h2_text=$h2
    [ "$bound" -eq 1 ] && h2_text=">=$h2"
    problems=""
    if [ "$expected" = - ]; then
        [ "$varying" -ge "$FALLBACK_MIN_BITS" ] || problems="only $varying bits vary, at least $FALLBACK_MIN_BITS required"
        allowed="-"
    else
        [ "$varying" -ge "$expected" ] || problems="only $varying bits vary, the kernel randomizes $expected"
        if awk -v h="$hbits" -v f="$floor" 'BEGIN { exit !(h < f) }'; then
            problems="${problems:+$problems, }bit entropy $hbits is below the $floor a uniform $expected-bit source gives in $n samples (biased bits)"
        fi
        if [ "$pairs" -gt "$allowed" ]; then
            problems="${problems:+$problems, }$pairs repeated pairs exceed the $allowed a uniform $expected-bit source allows"
        fi
    fi
    if [ -n "$goal" ] && awk -v h="$hbits" -v g="$goal" 'BEGIN { exit !(h < g) }'; then
        problems="${problems:+$problems, }bit entropy $hbits is below the $goal-bit goal"
    fi
    verdict=PASS
    [ -n "$problems" ] && verdict=FAIL
    width="kernel width $expected bits"
    [ "$expected" = - ] && width="no kernel width model for $(uname -m 2>/dev/null) or this region"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$n" "$distinct" "$varying" "$hbits" "$pairs" "$allowed" "$h2_text" "$expected" "$verdict" >>"$KPI"
    if [ "$verdict" = PASS ]; then
        test_result_record PASS "$label: $hbits bits of entropy, $varying varying bits, $distinct distinct of $n, $pairs repeated pairs ($width${goal:+, goal $goal})"
    else
        test_result_record FAIL "$label: $problems"
    fi
done

log_info "ASLR entropy per region over $LAUNCHES executions (bits):"
awk -F '\t' '{ printf "  %-7s %7s %8s %8s %8s %6s %8s %10s %9s %6s\n", $1, $2, $3, $4, $5, $6, $7, $8, $9, $10 }' "$KPI" | while IFS= read -r row; do
    log_info "$row"
done
log_info "KPI table: $KPI"

test_result_finish
