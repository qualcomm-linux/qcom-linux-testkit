#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate userspace address space layout randomization: the
# kernel.randomize_va_space policy matches the expected level, and freshly
# executed processes get differing stack, vDSO, shared library, PIE code and
# heap (brk) bases, while ADDR_NO_RANDOMIZE disables randomization.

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

TESTNAME="ASLR_Userspace_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

SAMPLES=16
EXPECTED_LEVEL=2
MIN_BITS=8

usage() {
    cat <<EOF
Usage: $0 [--samples N] [--expected-level 0|1|2] [--min-entropy-bits N] [--help]

  --samples           Freshly executed processes to sample, 4 to 256
                      (default $SAMPLES).
  --expected-level    Required kernel.randomize_va_space value (default
                      $EXPECTED_LEVEL). 0 requires identical layouts.
  --min-entropy-bits  Minimum address bits that must vary across the
                      samples for each randomized region, 1 to 40
                      (default $MIN_BITS).
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples|--expected-level|--min-entropy-bits)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --samples) SAMPLES=$2 ;;
                --expected-level) EXPECTED_LEVEL=$2 ;;
                --min-entropy-bits) MIN_BITS=$2 ;;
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
case "$SAMPLES" in
    ''|*[!0-9]*) test_result_finish FAIL "--samples must be an integer from 4 to 256, got '$SAMPLES'" ;;
esac
if [ "$SAMPLES" -lt 4 ] || [ "$SAMPLES" -gt 256 ]; then
    test_result_finish FAIL "--samples must be from 4 to 256, got $SAMPLES"
fi
case "$EXPECTED_LEVEL" in
    0|1|2) ;;
    *) test_result_finish FAIL "--expected-level must be 0, 1 or 2, got '$EXPECTED_LEVEL'" ;;
esac
case "$MIN_BITS" in
    ''|*[!0-9]*) test_result_finish FAIL "--min-entropy-bits must be an integer from 1 to 40, got '$MIN_BITS'" ;;
esac
if [ "$MIN_BITS" -lt 1 ] || [ "$MIN_BITS" -gt 40 ]; then
    test_result_finish FAIL "--min-entropy-bits must be from 1 to 40, got $MIN_BITS"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr cat od readlink sort uniq head wc; then
    test_result_finish SKIP "Image-provided utilities for ASLR validation are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

ASLR_LEVEL=$(cat /proc/sys/kernel/randomize_va_space 2>/dev/null || true)
case "$ASLR_LEVEL" in
    0|1|2) ;;
    *) test_result_finish FAIL "Cannot read kernel.randomize_va_space (got '$ASLR_LEVEL')" ;;
esac
if [ "$ASLR_LEVEL" = "$EXPECTED_LEVEL" ]; then
    test_result_record PASS "kernel.randomize_va_space is $ASLR_LEVEL as expected"
else
    test_result_record FAIL "kernel.randomize_va_space is $ASLR_LEVEL, expected $EXPECTED_LEVEL (0 disables ASLR, 1 randomizes stack, mmap, vDSO and PIE, 2 also randomizes brk)"
fi

# The sampled program must be a real executable started with execve, not a
# shell builtin or an in-process applet, or every sample shares one layout.
CAT_BIN=$(path_executable_file cat) ||
    test_result_finish SKIP "No cat executable is in PATH to sample fresh process layouts"
CAT_REAL=$(readlink -f "$CAT_BIN" 2>/dev/null || printf '%s\n' "$CAT_BIN")
CAT_TYPE=$(elf_file_type "$CAT_REAL" || printf 'unknown\n')
log_info "Sampling program: $CAT_BIN -> $CAT_REAL (ELF type $CAT_TYPE)"

# Library, PIE code and, on arm64, vDSO bases are fixed offsets from the mmap
# base, which arch_mmap_rnd() in mm/util.c randomizes by vm.mmap_rnd_bits (or
# vm.mmap_rnd_compat_bits for 32-bit tasks) page-number bits. Segment
# alignment above the page size masks low bits, so the requirement is reduced
# by the bits between the page shift and the lowest varying bit. With 16 or
# more samples a randomized bit stays constant with probability
# 2^(1-samples), so one bit of margin keeps false failures negligible.
CAT_CLASS=$(od -An -tx1 -j4 -N1 "$CAT_REAL" 2>/dev/null | tr -d ' \n')
RND_FILE=/proc/sys/vm/mmap_rnd_bits
if [ "$CAT_CLASS" = 01 ] && [ -e /proc/sys/vm/mmap_rnd_compat_bits ]; then
    RND_FILE=/proc/sys/vm/mmap_rnd_compat_bits
fi
MMAP_RND_BITS=$(cat "$RND_FILE" 2>/dev/null || true)
PAGE_KB=$(awk '/^KernelPageSize:/ { print $2; exit }' /proc/self/smaps 2>/dev/null || true)
case "$PAGE_KB" in
    4) PAGE_SHIFT=12 ;;
    16) PAGE_SHIFT=14 ;;
    64) PAGE_SHIFT=16 ;;
    *) PAGE_SHIFT="" ;;
esac
case "$MMAP_RND_BITS" in
    ''|*[!0-9]*)
        log_info "$RND_FILE is not readable, mmap-based regions are checked against --min-entropy-bits only"
        MMAP_RND_BITS=""
        ;;
    *)
        if [ "$SAMPLES" -lt 16 ]; then
            log_info "$RND_FILE=$MMAP_RND_BITS is not enforced with fewer than 16 samples, mmap-based regions are checked against --min-entropy-bits only"
            MMAP_RND_BITS=""
        elif [ -z "$PAGE_SHIFT" ]; then
            log_info "$RND_FILE=$MMAP_RND_BITS is not enforced, the page size is not in /proc/self/smaps"
            MMAP_RND_BITS=""
        else
            log_info "$RND_FILE=$MMAP_RND_BITS with ${PAGE_KB}K pages, mmap-based regions must vary in at least $((MMAP_RND_BITS - 1)) bits less any alignment bits"
        fi
        ;;
esac

# sample_layouts <prefix> <count> [wrapper...]
# Execute cat N times and save each process's own stat and maps.
sample_layouts() {
    sl_prefix=$1
    sl_count=$2
    shift 2
    sl_i=1
    while [ "$sl_i" -le "$sl_count" ]; do
        ( exec "$@" "$CAT_BIN" /proc/self/stat /proc/self/maps ) >"$sl_prefix-$sl_i.txt" 2>"$sl_prefix-$sl_i.err" || return 1
        sl_i=$((sl_i + 1))
    done
    return 0
}

# region_values <prefix> <count> <stack|brk|code|vdso|lib>
# Print one decimal base address per sample for a region, nothing when the
# region is absent from a sample.
region_values() {
    rv_i=1
    while [ "$rv_i" -le "$2" ]; do
        rv_f="$1-$rv_i.txt"
        head -n 1 "$rv_f" >"$rv_f.stat"
        case "$3" in
            stack) proc_stat_field "$rv_f.stat" 28 ;;
            brk) proc_stat_field "$rv_f.stat" 47 ;;
            code) proc_stat_field "$rv_f.stat" 26 ;;
            vdso)
                awk '$6 == "[vdso]" { split($1, a, "-"); print a[1]; exit }' "$rv_f" | hex_to_decimal
                ;;
            lib)
                awk '$6 ~ /\/(ld-|ld\.so|lib)[^\/]*\.so/ { split($1, a, "-"); print a[1]; exit }' "$rv_f" | hex_to_decimal
                ;;
        esac
        rv_i=$((rv_i + 1))
    done
}

sample_layouts "$OUT_DIR/sample" "$SAMPLES" ||
    test_result_finish FAIL "Executing $CAT_BIN to sample /proc/self failed, see $OUT_DIR/sample-*.err"
# Each sample must come from its own executed process, not this shell.
pids=""
i=1
while [ "$i" -le "$SAMPLES" ]; do
    pids="$pids $(awk 'NR == 1 { print $1 }' "$OUT_DIR/sample-$i.txt")"
    i=$((i + 1))
done
distinct_pids=$(printf '%s\n' "$pids" | tr ' ' '\n' | sort -u | grep -c .)
case " $pids " in
    *" $$ "*)
        test_result_finish FAIL "A sample reports this shell's pid $$, $CAT_BIN did not run as a separate executed process"
        ;;
esac
if [ "$distinct_pids" -ne "$SAMPLES" ]; then
    test_result_finish FAIL "Samples came from $distinct_pids distinct processes, expected $SAMPLES (pids:$pids)"
fi

regions="stack vdso"
[ "$CAT_TYPE" = dyn ] && regions="$regions code"
[ -n "$(region_values "$OUT_DIR/sample" 1 lib)" ] && regions="$regions lib"
regions="$regions brk"
log_info "Regions sampled: $regions"

for region in $regions; do
    region_values "$OUT_DIR/sample" "$SAMPLES" "$region" >"$OUT_DIR/$region.values"
    got=$(grep -c . "$OUT_DIR/$region.values" || true)
    if [ "$got" -ne "$SAMPLES" ]; then
        test_result_record FAIL "$region base is missing in $((SAMPLES - got)) of $SAMPLES samples"
        continue
    fi
    vb=$(values_varying_bits <"$OUT_DIR/$region.values")
    distinct=${vb%% *}
    bits=${vb#* }
    low_bit=${bits#* }
    bits=${bits%% *}
    log_info "[$region] distinct=$distinct/$SAMPLES varying_bits=$bits lowest_varying_bit=$low_bit"
    need=$MIN_BITS
    need_src="--min-entropy-bits"
    mmap_region=0
    case "$region" in
        lib|code) mmap_region=1 ;;
        vdso) [ "$(uname -m)" = aarch64 ] && [ "$CAT_CLASS" = 02 ] && mmap_region=1 ;;
    esac
    if [ "$mmap_region" -eq 1 ] && [ -n "$MMAP_RND_BITS" ]; then
        align_bits=0
        [ "$low_bit" -gt "$PAGE_SHIFT" ] && align_bits=$((low_bit - PAGE_SHIFT))
        rnd_need=$((MMAP_RND_BITS - align_bits - 1))
        if [ "$rnd_need" -gt "$need" ]; then
            need=$rnd_need
            need_src="$RND_FILE=$MMAP_RND_BITS, less $align_bits alignment bits and one bit of sampling margin"
        fi
    fi
    randomized=1
    [ "$ASLR_LEVEL" -eq 0 ] && randomized=0
    [ "$region" = brk ] && [ "$ASLR_LEVEL" -lt 2 ] && randomized=0
    if [ "$randomized" -eq 1 ]; then
        # Allow one birthday collision among the samples.
        if [ "$distinct" -lt $((SAMPLES - 1)) ]; then
            test_result_record FAIL "$region base repeated across executions: $distinct distinct values in $SAMPLES samples at randomize_va_space=$ASLR_LEVEL"
        elif [ "$bits" -lt "$need" ]; then
            test_result_record FAIL "$region base randomization is weak: only $bits address bits varied in $SAMPLES samples, at least $need required ($need_src)"
        else
            test_result_record PASS "$region base is randomized: $distinct distinct values, $bits varying address bits in $SAMPLES executions (at least $need required)"
        fi
    elif [ "$ASLR_LEVEL" -eq 0 ]; then
        if [ "$distinct" -ne 1 ]; then
            test_result_record FAIL "$region base varies ($distinct distinct values) although randomize_va_space=0"
        else
            test_result_record PASS "$region base is fixed with randomize_va_space=0"
        fi
    else
        log_info "[$region] not required to vary at randomize_va_space=$ASLR_LEVEL"
    fi
done

# Negative control: ADDR_NO_RANDOMIZE must give every execution one layout.
if [ "$ASLR_LEVEL" -gt 0 ] && command -v setarch >/dev/null 2>&1; then
    nr_ok=0
    for persona in "$(uname -m)" linux64; do
        if sample_layouts "$OUT_DIR/norandom" 3 setarch "$persona" -R; then
            nr_ok=1
            log_info "ADDR_NO_RANDOMIZE control: setarch $persona -R"
            break
        fi
    done
    if [ "$nr_ok" -eq 1 ]; then
        nr_bad=""
        for region in $regions; do
            region_values "$OUT_DIR/norandom" 3 "$region" >"$OUT_DIR/norandom-$region.values"
            nr_n=$(grep -c . "$OUT_DIR/norandom-$region.values" || true)
            nr_d=$(sort -u "$OUT_DIR/norandom-$region.values" | grep -c . || true)
            if [ "$nr_n" -ne 3 ]; then
                nr_bad="$nr_bad $region(missing in $((3 - nr_n)) of 3)"
            elif [ "$nr_d" -ne 1 ]; then
                nr_bad="$nr_bad $region"
            fi
        done
        if [ -n "$nr_bad" ]; then
            test_result_record FAIL "setarch -R (ADDR_NO_RANDOMIZE) did not give one fixed layout for:$nr_bad"
        else
            test_result_record PASS "setarch -R (ADDR_NO_RANDOMIZE) gives one fixed layout for: $regions"
        fi
    else
        log_info "setarch cannot run $CAT_BIN with -R, the ADDR_NO_RANDOMIZE control was not run"
    fi
else
    log_info "setarch is unavailable or ASLR is disabled, the ADDR_NO_RANDOMIZE control was not run"
fi

test_result_finish
