#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
TESTNAME="Early_Memtest_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

PATTERNS=""
# The kernel's pattern table (mm/memtest.c patterns[]) in the order of its
# index, as the kernel prints it: cpu_to_be64(pattern), so the one
# asymmetric entry 0x7a6c7258554e494c reads 4c494e5558726c7a on a
# little-endian CPU. A bare "memtest" runs all of them.
PATTERN_TABLE="0000000000000000 ffffffffffffffff 5555555555555555 aaaaaaaaaaaaaaaa
1111111111111111 2222222222222222 4444444444444444 8888888888888888
3333333333333333 6666666666666666 9999999999999999 cccccccccccccccc
7777777777777777 bbbbbbbbbbbbbbbb dddddddddddddddd eeeeeeeeeeeeeeee
4c494e5558726c7a"
PATTERN_COUNT=17
BOOT_HINT="Build the image with the argument in its UKI command line (meta-qcom KERNEL_CMDLINE_EXTRA, recipes-kernel/images/esp-qcom-image.bb UKI_CMDLINE) or boot a kernel with it, then run this suite first after that boot; the suite never changes boot configuration"

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Validate the kernel's early memory test of a boot with memtest=N.
  --patterns <N>  Number of patterns the kernel must have run
                  (default: the memtest= value of /proc/cmdline)
EOF
}

# parse_args <arguments>...
# Parse explicit values before reading any runtime evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$1" in
            --patterns) PATTERNS="$2" ;;
            *) test_result_finish FAIL "Unknown option=$1" ;;
        esac
        shift 2
    done
}

# expected_pattern <pass-index-from-the-last>
# Print the pattern the kernel writes in pass <i>, counting i from N-1
# down to 0 (mm/memtest.c early_memtest: idx = i % ARRAY_SIZE(patterns)).
expected_pattern() {
    printf '%s\n' "$PATTERN_TABLE" | tr ' ' '\n' | sed -n "$(($1 % PATTERN_COUNT + 1))p"
}

parse_args "$@"
if [ -n "$PATTERNS" ]; then
    case "$PATTERNS" in
        *[!0-9]*|0*)
            test_result_finish FAIL "--patterns must be a positive decimal number, got $PATTERNS"
            ;;
    esac
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr; then
    test_result_finish SKIP "Required shell tools are missing from the image, install awk, grep, sed and tr"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"

if ! cat /proc/cmdline >"$OUT_DIR/cmdline.txt" 2>/dev/null; then
    test_result_finish FAIL "/proc/cmdline is unreadable, the boot arguments cannot be checked"
fi
log_file_with_label "KERNEL-CMDLINE" "$OUT_DIR/cmdline.txt"

config_state=$(kernel_config_state CONFIG_MEMTEST 2>/dev/null)
config_status=$?
if [ "$config_status" -ne 0 ]; then
    if kernel_config_source >/dev/null 2>&1; then
        config_state=absent
    else
        config_state=unreadable
    fi
fi
log_info "Kernel CONFIG_MEMTEST=$config_state"
case "$config_state" in
    n|absent)
        test_result_finish SKIP "The running kernel is built without CONFIG_MEMTEST (kernel config: $config_state), it has no early memory test"
        ;;
esac

memtest_arg=$(kernel_cmdline_param memtest)
case $? in
    0) ;;
    1)
        test_result_finish SKIP "memtest= is not on the kernel command line, the early memory test runs only on a boot with memtest=N (opt-in boot argument off). $BOOT_HINT"
        ;;
    *)
        test_result_finish FAIL "/proc/cmdline is unreadable, the boot arguments cannot be checked"
        ;;
esac
# The kernel parses the value with kstrtouint(arg, 0, ...): decimal, 0x hex
# or 0 octal. A bare memtest runs the whole table.
case "$memtest_arg" in
    "")
        requested=$PATTERN_COUNT
        ;;
    0[xX]*[!0-9a-fA-F]*|0[xX])
        test_result_finish FAIL "memtest=$memtest_arg is not a number the kernel accepts, the job asked for an early memory test the kernel does not run"
        ;;
    0[xX]*)
        requested=$((memtest_arg))
        ;;
    *[!0-9]*)
        test_result_finish FAIL "memtest=$memtest_arg is not a number the kernel accepts, the job asked for an early memory test the kernel does not run"
        ;;
    0*[89]*)
        test_result_finish FAIL "memtest=$memtest_arg is not a valid octal number, the kernel does not run the early memory test"
        ;;
    *)
        requested=$((memtest_arg))
        ;;
esac
log_info "Kernel command line memtest=${memtest_arg:-bare} -> $requested patterns"
if [ "$requested" -eq 0 ]; then
    test_result_finish SKIP "memtest=0 on the kernel command line disables the early memory test (opt-in boot argument off). $BOOT_HINT"
fi
expected=${PATTERNS:-$requested}
if [ "$expected" != "$requested" ]; then
    test_result_record FAIL "The job expects $expected patterns but the kernel command line asks for $requested (memtest=${memtest_arg:-bare})"
fi

boot_log="$OUT_DIR/boot-kernel.log"
if ! kernel_boot_log_capture "$boot_log"; then
    test_result_finish FAIL "The kernel log no longer covers early boot (source=${KERNEL_BOOT_LOG_SOURCE:-none}), the early memory test cannot be judged; run this suite first after the memtest boot"
fi
log_info "Kernel boot log source=$KERNEL_BOOT_LOG_SOURCE lines=$(wc -l <"$boot_log" | tr -d ' ')"

if grep "Unknown kernel command line parameters" "$boot_log" | grep -Eq '[" ]memtest(=[^ "]*)?[" ]'; then
    grep "Unknown kernel command line parameters" "$boot_log" >"$OUT_DIR/unknown-params.txt"
    log_file_with_label "UNKNOWN-PARAMS" "$OUT_DIR/unknown-params.txt"
    if [ "$config_state" = unreadable ]; then
        test_result_finish SKIP "The kernel does not know memtest= (Unknown kernel command line parameters), it is built without CONFIG_MEMTEST"
    fi
    test_result_finish FAIL "CONFIG_MEMTEST=$config_state but the kernel reports memtest= as an unknown parameter"
fi

grep -E 'early_memtest:|0x[0-9a-f]+ - 0x[0-9a-f]+ pattern [0-9a-f]{16}|bad mem addr|Malformed early option .memtest' \
    "$boot_log" >"$OUT_DIR/memtest-lines.txt" || true
log_file_with_label "EARLY-MEMTEST" "$OUT_DIR/memtest-lines.txt" 80
log_info "Early memtest kernel lines: $(wc -l <"$OUT_DIR/memtest-lines.txt" | tr -d ' ')"
if grep -q "Malformed early option .memtest" "$OUT_DIR/memtest-lines.txt"; then
    test_result_finish FAIL "The kernel rejected memtest=$memtest_arg (Malformed early option), no early memory test ran"
fi

tests=$(sed -n 's/.*early_memtest: # of tests: \([0-9][0-9]*\).*/\1/p' "$boot_log" | tail -n 1)
if [ -z "$tests" ]; then
    test_result_finish FAIL "No 'early_memtest: # of tests' line in the boot log of a memtest=$requested boot with CONFIG_MEMTEST=$config_state, the kernel did not run the early memory test"
fi
if [ "$tests" -eq "$expected" ]; then
    test_result_record PASS "The kernel announced $tests early memtest patterns, as expected"
else
    test_result_record FAIL "The kernel announced $tests early memtest patterns, expected $expected"
fi

# One line per free memory range and pass: "<start> - <end> pattern <p>".
# A pass ends where the pattern changes, consecutive passes never share one.
grep -oE '0x[0-9a-f]+ - 0x[0-9a-f]+ pattern [0-9a-f]{16}' "$boot_log" >"$OUT_DIR/ranges.txt" || true
awk '{ print $NF }' "$OUT_DIR/ranges.txt" | uniq >"$OUT_DIR/pass-patterns.txt"
passes=$(wc -l <"$OUT_DIR/pass-patterns.txt" | tr -d ' ')
log_info "Early memtest passes observed=$passes expected=$expected"
if [ "$passes" -ne "$expected" ]; then
    test_result_record FAIL "The kernel ran $passes early memtest passes, expected $expected"
fi

# Pass order: the kernel runs patterns[(N-1) % 17] first and patterns[0]
# (zero) last, which leaves the tested memory zeroed.
order_ok=1
pass_no=0
while IFS= read -r observed; do
    want=$(expected_pattern $((expected - 1 - pass_no)))
    if [ "$observed" != "$want" ]; then
        log_fail "Pass $((pass_no + 1)) wrote pattern $observed, the kernel table orders $want there"
        order_ok=0
    fi
    pass_no=$((pass_no + 1))
done <"$OUT_DIR/pass-patterns.txt"
last_pattern=$(tail -n 1 "$OUT_DIR/pass-patterns.txt")
if [ "$passes" -eq "$expected" ] && [ "$order_ok" -eq 1 ] && [ "$last_pattern" = 0000000000000000 ]; then
    test_result_record PASS "All $passes passes ran in the kernel's pattern order and the last one zeroed the memory"
elif [ "$passes" -eq "$expected" ]; then
    test_result_record FAIL "The early memtest pass order differs from the kernel pattern table (last pattern ${last_pattern:-none})"
fi

# Bytes covered per pass. Bad memory found in one pass is reserved, so later
# passes cover less only when bad memory was reported.
: >"$OUT_DIR/pass-bytes.txt"
pass_bytes=0
pass_pattern=""
while read -r start _ end _ pattern; do
    if [ -n "$pass_pattern" ] && [ "$pattern" != "$pass_pattern" ]; then
        printf '%s %s\n' "$pass_pattern" "$pass_bytes" >>"$OUT_DIR/pass-bytes.txt"
        pass_bytes=0
    fi
    pass_pattern=$pattern
    pass_bytes=$((pass_bytes + end - start))
done <"$OUT_DIR/ranges.txt"
[ -z "$pass_pattern" ] || printf '%s %s\n' "$pass_pattern" "$pass_bytes" >>"$OUT_DIR/pass-bytes.txt"
log_file_with_label "PASS-BYTES" "$OUT_DIR/pass-bytes.txt"
first_bytes=$(awk 'NR == 1 { print $2 }' "$OUT_DIR/pass-bytes.txt")
distinct_sizes=$(awk '{ print $2 }' "$OUT_DIR/pass-bytes.txt" | sort -u | wc -l | tr -d ' ')
log_info "Early memtest first pass covered $(( ${first_bytes:-0} / 1048576 )) MiB, distinct pass sizes=$distinct_sizes"

bad_lines=$(grep -c "bad mem addr" "$boot_log" || true)
grep "bad mem addr" "$boot_log" >"$OUT_DIR/bad-memory.txt" || true
bad_kb=$(awk '$1 == "EarlyMemtestBad:" { print $2 }' /proc/meminfo 2>/dev/null)
log_info "Early memtest bad mem addr lines=${bad_lines:-0} EarlyMemtestBad=${bad_kb:-not-reported} kB"
if [ "${first_bytes:-0}" -le 0 ]; then
    test_result_record FAIL "The early memory test covered no memory"
elif [ "${bad_lines:-0}" -eq 0 ] && [ "$distinct_sizes" -ne 1 ]; then
    test_result_record FAIL "Early memtest passes covered different sizes without bad memory, inspect $OUT_DIR/pass-bytes.txt"
fi
if [ "${bad_lines:-0}" -gt 0 ] || [ "${bad_kb:-0}" != 0 ]; then
    log_file_with_label "BAD-MEMORY" "$OUT_DIR/bad-memory.txt" 40
    test_result_record FAIL "The early memory test reserved bad memory: ${bad_lines:-0} ranges, EarlyMemtestBad ${bad_kb:-not-reported} kB"
elif [ -z "$bad_kb" ]; then
    test_result_record FAIL "/proc/meminfo has no EarlyMemtestBad line after an early memory test (fs/proc/meminfo.c memtest_report_meminfo)"
else
    test_result_record PASS "The early memory test found no bad memory over $(( first_bytes / 1048576 )) MiB (EarlyMemtestBad 0 kB)"
fi

test_result_finish
