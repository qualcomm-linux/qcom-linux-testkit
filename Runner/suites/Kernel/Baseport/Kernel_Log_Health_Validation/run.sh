#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Count the kernel fault reports of the current boot, per class: WARNING
# splats, BUG reports, oopses (Oops, Internal error, Unable to handle kernel),
# call traces and panics. A class passes while its count is at most --max.
# The log must still reach the boot banner, so a wrapped ring buffer cannot
# pass as a clean boot. Meant to run after the suites that exercise the
# system.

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

TESTNAME="Kernel_Log_Health_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

MAX=0
IGNORE=""
CONTEXT=30

usage() {
    cat <<EOT
Usage: $0 [--max N] [--ignore REGEX] [--context N] [--help]

  --max N         Highest count per class that still passes, 0 to 100000
                  (default $MAX)
  --ignore REGEX  Extended regular expression; kernel log lines matching it
                  are not counted (default: count every line)
  --context N     Lines printed from the first report of a failing class,
                  1 to 500 (default $CONTEXT)
EOT
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --max|--ignore|--context)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --max) MAX=$2 ;;
                --ignore) IGNORE=$2 ;;
                --context) CONTEXT=$2 ;;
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
is_decimal_in_range "$MAX" 0 100000 || test_result_finish FAIL "--max must be 0 to 100000, got '$MAX'"
is_decimal_in_range "$CONTEXT" 1 500 || test_result_finish FAIL "--context must be 1 to 500, got '$CONTEXT'"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed head wc tr cat; then
    test_result_finish SKIP "Image-provided text utilities are unavailable (awk grep sed head wc tr cat)"
fi
if [ -n "$IGNORE" ]; then
    # grep exits 2 for a malformed expression, 1 for no match.
    printf '\n' | grep -E -- "$IGNORE" >/dev/null 2>&1
    [ "$?" -le 1 ] || test_result_finish FAIL "--ignore is not a valid extended regular expression: '$IGNORE'"
fi
# Seed the wall clock, so the timestamps of this run can be matched with the
# kernel log and the console; the verdict reads no wall-clock time.
ensure_reasonable_clock || log_warn "System clock is still before 2020 after seeding: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
wait_for_time_sync || true
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Kernel: $(uname -r), max per class: $MAX, ignore: ${IGNORE:-none}"

# The boot banner of arch/arm64/kernel/setup.c and init/main.c.
BANNER='Booting Linux on physical CPU|Linux version '
LOG_ALL="$OUT_DIR/kernel-boot.log"
SOURCE=""
# dmesg first: the printk ring holds every record, journald may rate limit
# or drop records. The journal of the boot covers a ring that has wrapped.
if command -v dmesg >/dev/null 2>&1; then
    log_info "Running: dmesg >$LOG_ALL"
    if dmesg >"$LOG_ALL" 2>"$OUT_DIR/dmesg.err" && grep -Eq "$BANNER" "$LOG_ALL"; then
        SOURCE=dmesg
    fi
fi
if [ -z "$SOURCE" ] && command -v journalctl >/dev/null 2>&1; then
    log_info "Running: journalctl -k -b -o short-monotonic --no-pager >$OUT_DIR/journal-kernel.log"
    if journalctl -k -b -o short-monotonic --no-pager >"$OUT_DIR/journal-kernel.log" 2>"$OUT_DIR/journal.err" &&
       grep -Eq "$BANNER" "$OUT_DIR/journal-kernel.log"; then
        cp "$OUT_DIR/journal-kernel.log" "$LOG_ALL"
        SOURCE="journalctl -k -b"
    fi
fi
if [ -z "$SOURCE" ]; then
    dmesg_lines=$(wc -l <"$LOG_ALL" 2>/dev/null | tr -d '[:space:]')
    if [ "${dmesg_lines:-0}" -eq 0 ]; then
        log_file_with_label_escaped dmesg-error "$OUT_DIR/dmesg.err" 5
        test_result_finish FAIL "The kernel log of this boot is unreadable as uid $(id -u): dmesg gave no lines ($(head -n 1 "$OUT_DIR/dmesg.err" 2>/dev/null)) and no kernel journal reaches the boot banner; an unreadable log cannot pass as a clean one"
    fi
    test_result_record FAIL "The kernel log no longer starts at boot: neither the dmesg ring ($dmesg_lines lines, first: $(head -n 1 "$LOG_ALL")) nor the kernel journal of this boot holds the '$BANNER' banner, so reports from early boot are lost"
    SOURCE="dmesg (incomplete)"
else
    test_result_record PASS "The kernel log from $SOURCE reaches the boot banner ($(wc -l <"$LOG_ALL" | tr -d '[:space:]') lines): $(grep -Em 1 "$BANNER" "$LOG_ALL")"
fi

LOG="$OUT_DIR/kernel-counted.log"
collected=$(wc -l <"$LOG_ALL" | tr -d '[:space:]')
benign=0
if [ -n "$IGNORE" ]; then
    grep -Ev -- "$IGNORE" "$LOG_ALL" >"$LOG"
    grep -E -- "$IGNORE" "$LOG_ALL" >"$OUT_DIR/ignored.log"
    benign=$(wc -l <"$OUT_DIR/ignored.log" | tr -d '[:space:]')
    log_info "Benign: $benign of $collected lines match --ignore '$IGNORE' and are not counted"
    log_file_with_label_escaped "benign --ignore" "$OUT_DIR/ignored.log" 20
else
    cp "$LOG_ALL" "$LOG"
fi
log_info "Scan: source=$SOURCE lines=$collected ignore='${IGNORE:-none}' max-per-class=$MAX"

# class name and extended regex: the headers kernel/panic.c (__warn,
# panic), lib/bug.c and the BUG: reporters, arch/arm64/kernel/traps.c (die)
# and arch/arm64/mm/fault.c (die_kernel_fault) print, and the stack dump of
# arch/arm64/kernel/stacktrace.c (dump_backtrace).
TABLE="$OUT_DIR/classes.tsv"
printf '%s\t%s\t%s\n' class count limit >"$TABLE"
total=0
for class in "warning:WARNING:" "bug:BUG:|kernel BUG at" \
             "oops:Oops|Internal error:|Unable to handle kernel" \
             "call-trace:Call [Tt]race:" "panic:Kernel panic"; do
    name=${class%%:*}
    re=${class#*:}
    log_info "Running: grep -E -- '$re' $LOG (class $name)"
    grep -E -- "$re" "$LOG" >"$OUT_DIR/$name.log"
    n=$(wc -l <"$OUT_DIR/$name.log" | tr -d '[:space:]')
    total=$((total + n))
    printf '%s\t%s\t%s\n' "$name" "$n" "$MAX" >>"$TABLE"
    if [ "$n" -le "$MAX" ]; then
        test_result_record PASS "kernel-$name: $n lines matching '$re', at most $MAX allowed"
        continue
    fi
    log_file_with_label_escaped "counted kernel-$name '$re'" "$OUT_DIR/$name.log" 20
    # The first report with what follows it: the splat header, its
    # registers and its stack.
    awk -v re="$re" -v n="$CONTEXT" 'c == 0 && $0 ~ re { c = n } c > 0 { print; c-- }' "$LOG" >"$OUT_DIR/$name-first.log"
    log_file_with_label_escaped "kernel-$name-first" "$OUT_DIR/$name-first.log" "$CONTEXT"
    test_result_record FAIL "kernel-$name: $n lines matching '$re' in the kernel log of this boot ($SOURCE), at most $MAX allowed; first: $(head -n 1 "$OUT_DIR/$name.log")"
done
log_file_with_label KERNEL-HEALTH "$TABLE"
log_info "Summary: collected=$collected benign=$benign counted=$total (source $SOURCE)"
test_result_finish
