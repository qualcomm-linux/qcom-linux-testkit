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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_system.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_bootargs.sh"
TESTNAME="Early_Memory_Test_Validation"
RES_FILE="$PWD/$TESTNAME.res"
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

PHASE=check
STATE_DIR="/var/lib/testkit/$TESTNAME"
MEMTEST=2
REBOOT_DELAY=20
EXPECTED_PASSES=""
ARG_ERROR=""
# The kernel's pattern table (mm/memtest.c patterns[]) in index order, as the
# kernel prints it: cpu_to_be64(pattern), so the one asymmetric entry
# 0x7a6c7258554e494c reads 4c494e5558726c7a on a little-endian CPU. A bare
# "memtest" runs all of them.
PATTERN_TABLE="0000000000000000 ffffffffffffffff 5555555555555555 aaaaaaaaaaaaaaaa
1111111111111111 2222222222222222 4444444444444444 8888888888888888
3333333333333333 6666666666666666 9999999999999999 cccccccccccccccc
7777777777777777 bbbbbbbbbbbbbbbb dddddddddddddddd eeeeeeeeeeeeeeee
4c494e5558726c7a"
PATTERN_COUNT=17
BOOT_HINT="Boot with memtest=N: run the arm and verify phases (the YAML testkit.reboot sequence sets it for one boot through OSTree kargs, a one-shot systemd-boot entry or a one-shot GRUB entry), or build the image with the argument in its UKI command line (meta-qcom KERNEL_CMDLINE_EXTRA, recipes-kernel/images/esp-qcom-image.bb UKI_CMDLINE), then run this suite first after that boot"

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Validate completed kernel early memory testing and retained pattern coverage.
  --phase check|arm|verify|trigger|restore
                             check (default): validate the current boot, which
                               must already have memtest=N; never changes the
                               boot configuration.
                             arm: DESTRUCTIVE, set memtest=N for the next boot
                               (Runner/utils/lib_bootargs.sh).
                             verify: run twice, on the memtest boot (require
                               it, validate, restore the boot configuration)
                               and on the boot after it (require the baseline
                               command line, publish the verdict).
                             trigger: last step, reboot when a reboot is pending.
                             restore: undo an armed boot configuration.
  --state-dir <dir>          Persistent state across reboots (default: $STATE_DIR)
  --memtest <1-17>           Pattern count the arm phase sets (default: $MEMTEST,
                               the all-ones then all-zeros passes; every further
                               pattern adds about one pass over free memory to
                               the boot)
  --reboot-delay <0-3600>    Seconds between trigger returning and the reboot (default: $REBOOT_DELAY)
  --expected-passes <value>  Pattern count the kernel must have run
                             (default: the memtest= value of /proc/cmdline)
Standalone, as root: ./run.sh --phase arm; ./run.sh --phase trigger; after each
of the next two boots ./run.sh --phase verify; ./run.sh --phase trigger.
EOF
}

# parse_args <arguments>...
# Parse explicit values before accessing runtime evidence. Errors are kept in
# ARG_ERROR so the trigger phase never writes a result file.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            PHASE=help
            return 0
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            ARG_ERROR="Missing value for $1"
            return 0
        fi
        case "$2" in
            --*)
                ARG_ERROR="Missing value for $1 before option=$2"
                return 0
                ;;
        esac
        case "$1" in
            --phase) PHASE="$2" ;;
            --state-dir) STATE_DIR="$2" ;;
            --memtest) MEMTEST="$2" ;;
            --reboot-delay) REBOOT_DELAY="$2" ;;
            --expected-passes) EXPECTED_PASSES="$2" ;;
            *)
                ARG_ERROR="Unknown option=$1"
                return 0
                ;;
        esac
        shift 2
    done
}

# emtv_expected_pattern <pass-index-from-the-last>
# Print the pattern the kernel writes in pass <i>, counting i from N-1 down
# to 0 (mm/memtest.c early_memtest(): idx = i % ARRAY_SIZE(patterns)).
emtv_expected_pattern() {
    printf '%s\n' "$PATTERN_TABLE" | tr ' ' '\n' | sed -n "$(($1 % PATTERN_COUNT + 1))p"
}

# finish_precondition <SKIP|FAIL> <reason>
# End a run whose preconditions fail. In the arm phase the shared driver
# publishes <TESTNAME>_Arm and still requests the reboot the harness waits
# for, so the verify phases carry the verdict. A FAIL in the verify or restore
# phase also goes through the driver, which restores the boot configuration
# and keeps the reboot sequence going; other results finish directly.
finish_precondition() {
    case "$PHASE" in
        arm)
            if [ "$1" = FAIL ]; then
                # shellcheck disable=SC2034 # Read by bootargs_phase_main.
                BOOTARGS_ARM_FAIL="$2"
            else
                # shellcheck disable=SC2034 # Read by bootargs_phase_main.
                BOOTARGS_ARM_SKIP="$2"
            fi
            bootargs_phase_main arm "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" ""
            exit 0
            ;;
        verify|restore)
            if [ "$1" = FAIL ]; then
                # The driver still restores, advances the sequence and
                # requests the reboot, then publishes this FAIL.
                # shellcheck disable=SC2034 # Read by bootargs_phase_main.
                BOOTARGS_PHASE_FAIL="$2"
                bootargs_phase_main "$PHASE" "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" ""
                exit 0
            fi
            ;;
    esac
    test_result_finish "$1" "$2"
}

parse_args "$@"

# Numeric option checks shared by every phase.
if [ -z "$ARG_ERROR" ]; then
    case "$REBOOT_DELAY" in
        ''|*[!0-9]*) ARG_ERROR="--reboot-delay must be a decimal between 0 and 3600, got '$REBOOT_DELAY'" ;;
        *) [ "$REBOOT_DELAY" -le 3600 ] || ARG_ERROR="--reboot-delay must be at most 3600, got $REBOOT_DELAY" ;;
    esac
fi
case "$STATE_DIR" in
    /*) ;;
    *) STATE_DIR="$PWD/$STATE_DIR" ;;
esac

# --- trigger: no result file, only the reboot a phase left pending ---
if [ "$PHASE" = trigger ]; then
    if [ -n "$ARG_ERROR" ]; then
        log_warn "$ARG_ERROR, a pending reboot uses a 20 s delay"
        REBOOT_DELAY=20
    fi
    bootargs_phase_main trigger "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" ""
    exit 0
fi

if [ "$PHASE" = help ]; then
    exit 0
fi
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
if [ -n "$ARG_ERROR" ]; then
    finish_precondition FAIL "$ARG_ERROR"
fi
# The verify and restore phases are the shared driver's; the check they run
# is a child "--phase check" that makes its own checks.
case "$PHASE" in
    verify)
        bootargs_phase_main verify "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" "" \
            "$SCRIPT_DIR/run.sh" --phase check ${EXPECTED_PASSES:+--expected-passes "$EXPECTED_PASSES"}
        exit 0
        ;;
    restore)
        bootargs_phase_main restore "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" ""
        exit 0
        ;;
esac
if [ "$PHASE" = arm ]; then
    # --memtest is what the arm phase sets; the check reads the value from
    # /proc/cmdline.
    case "$MEMTEST" in
        ''|*[!0-9]*) finish_precondition FAIL "--memtest must be a decimal 1 to 17, got '$MEMTEST'" ;;
    esac
    # mm/memtest.c has 17 patterns; a larger count repeats them and only lengthens boot.
    if [ "$MEMTEST" -lt 1 ] || [ "$MEMTEST" -gt 17 ]; then
        finish_precondition FAIL "--memtest must be 1 to 17, got $MEMTEST"
    fi
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr od dd; then
    finish_precondition SKIP "Required shell tools are missing from the image, install awk, grep, sed, tr, od and dd"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    finish_precondition FAIL "Cannot create retained evidence under CWD=$PWD"
BOOT_ID=$(system_boot_id || echo unknown)
# CONFIG_MEMTEST: y, n, absent (the config is readable but has no such
# option) or unreadable (no config source; the boot log decides later).
config_state=$(kernel_config_state CONFIG_MEMTEST 2>"$OUT_DIR/config.log")
config_status=$?
if [ "$config_status" -ne 0 ]; then
    if kernel_config_source >/dev/null 2>&1; then
        config_state=absent
    else
        config_state=unreadable
    fi
fi

log_info "PHASE=$PHASE STATE_DIR=$STATE_DIR MEMTEST=$MEMTEST REBOOT_DELAY=$REBOOT_DELAY EXPECTED_PASSES=${EXPECTED_PASSES:-unset} boot_id=$BOOT_ID CONFIG_MEMTEST=$config_state"
case "$PHASE" in
    check)
        ;;
    arm)
        if [ "$(id -u 2>/dev/null)" != 0 ]; then
            finish_precondition SKIP "Changing the boot configuration needs root (--phase arm)"
        fi
        if ! CHECK_DEPS_NO_EXIT=1 check_dependencies tee sync; then
            finish_precondition SKIP "Required tools are missing from the image: tee and sync"
        fi
        case "$config_state" in
            y|unreadable) ;;
            *)
                # shellcheck disable=SC2034 # Read by bootargs_phase_main.
                BOOTARGS_ARM_SKIP="The running kernel is built without CONFIG_MEMTEST (kernel config: $config_state), memtest=N would be ignored"
                ;;
        esac
        bootargs_phase_main arm "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" "memtest=$MEMTEST"
        exit 0
        ;;
    *)
        test_result_finish FAIL "Unsupported --phase $PHASE, use check, arm, verify, trigger or restore"
        ;;
esac
log_info "cmdline: $(cat /proc/cmdline 2>/dev/null || echo unreadable)"

if [ -n "$EXPECTED_PASSES" ] && ! printf '%s\n' "$EXPECTED_PASSES" | grep -Eq '^[1-9][0-9]*$'; then
    test_result_finish FAIL "--expected-passes must be a positive decimal integer"
fi
if ! cat /proc/cmdline >"$OUT_DIR/cmdline.log" 2>/dev/null; then
    test_result_finish FAIL "/proc/cmdline is unreadable, the boot arguments cannot be checked"
fi
log_file_with_label "KERNEL-CMDLINE" "$OUT_DIR/cmdline.log"
case "$config_state" in
    y|unreadable) ;;
    *) test_result_finish SKIP "The running kernel is built without CONFIG_MEMTEST (kernel config: $config_state), it has no early memory test" ;;
esac
argument=$(kernel_cmdline_param memtest)
case $? in
    0) ;;
    1) test_result_finish SKIP "memtest= is not on the kernel command line, the early memory test runs only on a boot with memtest=N (opt-in boot argument off). $BOOT_HINT" ;;
    *) test_result_finish FAIL "/proc/cmdline is unreadable, the boot arguments cannot be checked" ;;
esac
# The kernel parses the value with kstrtouint(arg, 0, ...): an optional "+",
# then decimal, 0x hex or leading-zero octal, at most UINT_MAX. A rejected
# value leaves the test off. A bare memtest runs the whole table.
value=${argument#+}
case "$argument:$value" in
    :) requested=$PATTERN_COUNT ;;
    *:) requested=invalid ;;
esac
case "$value" in
    "") ;;
    0[xX]*[!0-9a-fA-F]*|0[xX]) requested=invalid ;;
    0[xX]*)
        digits=$(printf '%s\n' "${value#0[xX]}" | sed 's/^0*//')
        if [ "${#digits}" -gt 8 ]; then requested=invalid; else requested=$((value)); fi
        ;;
    *[!0-9]*|0*[89]*) requested=invalid ;;
    0*)
        digits=$(printf '%s\n' "$value" | sed 's/^0*//')
        if [ "${#digits}" -gt 11 ]; then requested=invalid; else requested=$((value)); fi
        ;;
    *)
        if [ "${#value}" -gt 10 ]; then requested=invalid; else requested=$value; fi
        ;;
esac
if [ "$requested" != invalid ] && [ "$requested" -gt 4294967295 ]; then
    requested=invalid
fi
if [ "$requested" = invalid ]; then
    test_result_finish FAIL "memtest=$argument is not an unsigned integer the kernel accepts (kstrtouint base 0), the job asked for an early memory test the kernel does not run"
fi
log_info "Kernel command line memtest=${argument:-bare} -> $requested patterns"
if [ "$requested" -eq 0 ]; then
    test_result_finish SKIP "memtest=0 on the kernel command line disables the early memory test (opt-in boot argument off). $BOOT_HINT"
fi
expected=${EXPECTED_PASSES:-$requested}
if [ "$expected" != "$requested" ]; then
    test_result_record FAIL "The job expects $expected patterns but the kernel command line asks for $requested (memtest=${argument:-bare})"
fi

snapshot="$OUT_DIR/boot-kernel.log"
if ! kernel_boot_log_capture "$snapshot"; then
    test_result_finish FAIL "The kernel log no longer covers early boot (source=${KERNEL_BOOT_LOG_SOURCE:-none}), the early memory test cannot be judged; keep the journal or run this suite first after the memtest boot"
fi
log_info "Kernel boot log source=$KERNEL_BOOT_LOG_SOURCE lines=$(wc -l <"$snapshot" | tr -d ' ')"
if ! cat /proc/meminfo >"$OUT_DIR/meminfo.log"; then
    test_result_finish FAIL "Cannot capture /proc/meminfo for the early memory-test result"
fi

# Without CONFIG_MEMTEST the kernel does not know the parameter.
grep "Unknown kernel command line parameters" "$snapshot" >"$OUT_DIR/unknown-params.txt" || true
if grep -Eq '[" ]memtest(=[^ "]*)?[" ]' "$OUT_DIR/unknown-params.txt"; then
    log_file_with_label "UNKNOWN-PARAMS" "$OUT_DIR/unknown-params.txt"
    if [ "$config_state" = unreadable ]; then
        test_result_finish SKIP "The kernel does not know memtest= (Unknown kernel command line parameters), it is built without CONFIG_MEMTEST"
    fi
    test_result_finish FAIL "CONFIG_MEMTEST=$config_state but the kernel reports memtest= as an unknown parameter"
fi

grep -E 'early_memtest:|0x[0-9a-f]+ - 0x[0-9a-f]+ pattern [0-9a-f]{16}|bad mem addr|Malformed early option .memtest' \
    "$snapshot" >"$OUT_DIR/memtest-lines.txt" || true
log_info "Early memtest kernel lines: $(wc -l <"$OUT_DIR/memtest-lines.txt" | tr -d ' ')"
log_file_with_label "EARLY-MEMTEST" "$OUT_DIR/memtest-lines.txt" 80
if grep -q "Malformed early option .memtest" "$OUT_DIR/memtest-lines.txt"; then
    test_result_finish FAIL "The kernel rejected memtest=$argument (Malformed early option), no early memory test ran"
fi

announced=$(grep -c 'early_memtest: # of tests:' "$snapshot" || true)
tests=$(sed -n 's/.*early_memtest: # of tests: \([0-9][0-9]*\)[[:space:]]*$/\1/p' "$snapshot" | tail -n 1)
if [ -z "$tests" ]; then
    test_result_finish FAIL "No 'early_memtest: # of tests' line in the boot log of a memtest=$requested boot with CONFIG_MEMTEST=$config_state, the kernel did not run the early memory test"
fi
if [ "${announced:-0}" -ne 1 ]; then
    test_result_record FAIL "The boot log announces the early memory test $announced times, the kernel runs it once per boot"
elif [ "$tests" -eq "$expected" ]; then
    test_result_record PASS "The kernel announced $tests early memtest patterns, as expected"
else
    test_result_record FAIL "The kernel announced $tests early memtest patterns, expected $expected"
fi

# One line per free memory range and pass: "<start> - <end> pattern <p>".
# A pass ends where the pattern changes; consecutive passes never share one,
# because consecutive indexes of the 17-entry table differ.
grep -oE '0x[0-9a-f]+ - 0x[0-9a-f]+ pattern [0-9a-f]{16}' "$snapshot" >"$OUT_DIR/ranges.txt" || true
awk '{ print $NF }' "$OUT_DIR/ranges.txt" | uniq >"$OUT_DIR/pass-patterns.txt"
passes=$(wc -l <"$OUT_DIR/pass-patterns.txt" | tr -d ' ')
log_info "Early memtest passes observed=$passes expected=$expected ranges=$(wc -l <"$OUT_DIR/ranges.txt" | tr -d ' ')"
if [ "$passes" -ne "$expected" ]; then
    test_result_record FAIL "The kernel ran $passes early memtest passes, expected $expected"
fi

# Pass order for the N the kernel announced: patterns[(N-1) % 17] first and
# patterns[0] (zero) last, which leaves the tested memory zeroed.
if [ "$passes" -eq "$tests" ]; then
    order_ok=1
    pass_no=0
    while read -r observed; do
        want=$(emtv_expected_pattern $((tests - 1 - pass_no)))
        if [ "$observed" != "$want" ]; then
            log_fail "Pass $((pass_no + 1)) wrote pattern $observed, the kernel table orders $want there"
            order_ok=0
        fi
        pass_no=$((pass_no + 1))
    done <"$OUT_DIR/pass-patterns.txt"
    last_pattern=$(tail -n 1 "$OUT_DIR/pass-patterns.txt")
    if [ "$order_ok" -eq 1 ] && [ "$last_pattern" = 0000000000000000 ]; then
        test_result_record PASS "All $passes passes ran in the kernel's pattern order and the last one zeroed the memory"
    else
        test_result_record FAIL "The early memtest pass order differs from the kernel pattern table (last pattern ${last_pattern:-none})"
    fi
else
    test_result_record FAIL "The kernel announced $tests patterns but logged $passes passes, the pass order cannot match its pattern table"
fi

# Bytes covered per pass. Bad memory found in one pass is reserved, so a
# later pass covers less only when bad memory was reported.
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

grep "bad mem addr" "$snapshot" >"$OUT_DIR/bad-memory.txt" || true
bad_lines=$(wc -l <"$OUT_DIR/bad-memory.txt" | tr -d ' ')
grep '^EarlyMemtestBad:' "$OUT_DIR/meminfo.log" >"$OUT_DIR/meminfo-memtest.txt" || true
log_file_with_label "MEMINFO" "$OUT_DIR/meminfo-memtest.txt"
bad_kb=$(awk '$1 == "EarlyMemtestBad:" { print $2 }' "$OUT_DIR/meminfo-memtest.txt" | tail -n 1)
log_info "Early memtest bad mem addr lines=$bad_lines EarlyMemtestBad=${bad_kb:-not-reported} kB"
if [ "${first_bytes:-0}" -le 0 ]; then
    test_result_record FAIL "The early memory test covered no memory"
elif [ "$bad_lines" -eq 0 ] && [ "$distinct_sizes" -ne 1 ]; then
    test_result_record FAIL "Early memtest passes covered different sizes without bad memory, see PASS-BYTES above"
fi
# fs/proc/meminfo.c memtest_report_meminfo(): one "EarlyMemtestBad: <n> kB"
# line once the early memory test ran.
if [ "$bad_lines" -gt 0 ]; then
    log_file_with_label "BAD-MEMORY" "$OUT_DIR/bad-memory.txt" 40
    test_result_record FAIL "The early memory test reserved bad memory: $bad_lines ranges, EarlyMemtestBad ${bad_kb:-not-reported} kB"
elif ! awk '
    $1 == "EarlyMemtestBad:" {
        count++
        if (NF != 3 || $2 !~ /^[0-9]+$/ || $3 != "kB") bad = 1
    }
    END { exit !(count == 1 && !bad) }
' "$OUT_DIR/meminfo-memtest.txt"; then
    if [ -z "$bad_kb" ]; then
        test_result_record FAIL "/proc/meminfo has no EarlyMemtestBad line after an early memory test (fs/proc/meminfo.c memtest_report_meminfo)"
    else
        test_result_record FAIL "/proc/meminfo EarlyMemtestBad is malformed, see MEMINFO above"
    fi
elif [ "$bad_kb" -ne 0 ]; then
    test_result_record FAIL "The early memory test reserved bad memory: EarlyMemtestBad $bad_kb kB without a bad mem addr line"
else
    test_result_record PASS "The early memory test found no bad memory over $(( first_bytes / 1048576 )) MiB (EarlyMemtestBad 0 kB)"
fi

# Boot-time cost of the requested passes, from the kernel printk times
# (the journal's receive times of early boot messages are not printk times).
if kernel_boot_log_capture "$OUT_DIR/boot-kernel-printk.log" printk; then
    awk '/early_memtest: # of tests:|0x[0-9a-fA-F]+ - 0x[0-9a-fA-F]+ pattern / {
        if (match($0, /^\[ *[0-9]+\.[0-9]+\]/)) {
            t = substr($0, RSTART + 1, RLENGTH - 2) + 0
            if (first == "") first = t
            last = t
        }
    } END { if (first != "") printf "early memtest kernel time (%s): first=%.6f last=%.6f span=%.6fs\n", src, first, last, last - first }' \
        src="$KERNEL_BOOT_LOG_SOURCE" "$OUT_DIR/boot-kernel-printk.log" |
        while read -r span_line; do
            log_info "$span_line"
        done
else
    log_info "early memtest kernel time: no printk-timestamped boot log (source=${KERNEL_BOOT_LOG_SOURCE:-none}), span not printed"
fi

test_result_finish
