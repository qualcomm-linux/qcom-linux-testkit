#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure the DCC software trigger latency with warm-up and several samples.
# The driver default lists are restored afterwards.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_dcc.sh"

TESTNAME="DCC-Capture-KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

SAMPLES="${SAMPLES:-20}"
WARMUP="${WARMUP:-3}"
MAX_MEDIAN_US="${MAX_MEDIAN_US:-}"

usage() {
    cat <<EOF
Usage: $0 [--samples N] [--warmup N] [--max-median-us N] [--help]
  Measure the DCC software trigger write latency. Goal optional.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples|--warmup|--max-median-us)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --samples) SAMPLES=$2 ;;
                --warmup) WARMUP=$2 ;;
                --max-median-us) MAX_MEDIAN_US=$2 ;;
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
    ''|*[!0-9]*|0) test_result_finish FAIL "--samples must be an integer from 1 to 1000, got '$SAMPLES'" ;;
    *) [ "$SAMPLES" -le 1000 ] || test_result_finish FAIL "--samples must be at most 1000, got $SAMPLES" ;;
esac
case "$WARMUP" in
    ''|*[!0-9]*) test_result_finish FAIL "--warmup must be a non-negative integer, got '$WARMUP'" ;;
esac
case "$MAX_MEDIAN_US" in
    '') ;;
    *[!0-9]*|0) test_result_finish FAIL "--max-median-us must be a positive integer, got '$MAX_MEDIAN_US'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk cat sort tr mkdir sed date; then
    test_result_finish SKIP "Image-provided utilities for DCC validation are unavailable (awk cat sort tr mkdir sed date)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR samples=$SAMPLES warmup=$WARMUP"
LOG_MARK=$(kernel_log_mark || printf '0\n')

DCC_TOUCHED=0
# cleanup
# Restore the DCC configuration snapshot and the debugfs/module state.
cleanup() {
    cleanup_rc=0
    if [ "$DCC_TOUCHED" -eq 1 ]; then
        if dcc_restore "$OUT_DIR/snapshot"; then
            DCC_TOUCHED=0
            log_info "DCC link lists restored to the pre-test configuration"
        else
            log_fail "DCC link lists differ from the pre-test snapshot in $OUT_DIR/snapshot"
            cleanup_rc=1
        fi
    fi
    dcc_release_environment
    if [ "$cleanup_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "DCC capture KPI run interrupted"' HUP INT TERM

dcc_locate
case $? in
    0) ;;
    2) test_result_finish SKIP "$DCC_REASON" ;;
    *) test_result_finish FAIL "$DCC_REASON" ;;
esac
log_info "DCC device: $DCC_DEV_DIR lists: $(dcc_lists | tr '\n' ' ')"
dcc_snapshot "$OUT_DIR/snapshot" ||
    test_result_finish FAIL "Cannot snapshot the DCC link list configuration from $DCC_DEV_DIR"
LIST=$(dcc_free_list "$OUT_DIR/snapshot") ||
    test_result_finish SKIP "Every DCC link list is configured or enabled, no free list is available for a capture loop"
gcc=$(dcc_gcc_read) ||
    test_result_finish SKIP "No enabled qcom GCC node in the device tree, so no register is known to be safe for a runtime DCC capture"
read -r ADDRESS WORDS BUS <<EOF
$gcc
EOF
EXPECTED_CONFIG=$(printf 'R 0x%x 0x%x %s' "$((ADDRESS))" "$WORDS" "$BUS")
log_info "Test list $LIST, instruction: $EXPECTED_CONFIG"

# Default lists read registers unsafe at runtime and a trigger runs every
# enabled list, so disable them first (restored from the snapshot).
DCC_TOUCHED=1
for lst in $(dcc_lists); do
    dcc_list_enabled "$lst" || continue
    dcc_write "$DCC_DEV_DIR/$lst/enable" 0 ||
        test_result_finish FAIL "Cannot disable kernel default DCC list $lst before the measurement"
done

# now_ns
# Print a nanosecond timestamp, empty when date lacks %N.
now_ns() {
    t=$(date +%s%N 2>/dev/null)
    case "$t" in
        ''|*[!0-9]*) return 1 ;;
    esac
    printf '%s\n' "$t"
}
now_ns >/dev/null ||
    test_result_finish SKIP "date +%s%N is unavailable, trigger latency cannot be measured"
dcc_write "$DCC_DEBUGFS_ROOT/config_reset" 1 ||
    test_result_finish FAIL "config_reset rejected before the measurement"
dcc_write "$DCC_DEV_DIR/$LIST/config" "R $ADDRESS $WORDS $BUS" ||
    test_result_finish FAIL "list $LIST rejected 'R $ADDRESS $WORDS $BUS'"
dcc_write "$DCC_DEV_DIR/$LIST/enable" 1 ||
    test_result_finish FAIL "enable of list $LIST rejected"
dcc_read_sram "$OUT_DIR/sram-before.bin" ||
    test_result_finish FAIL "Cannot read $DCC_SRAM_DEV before the measurement"
log_info "Note: trigger_us is an end-to-end shell figure (debugfs write plus one date process spawn), use it to compare builds, not as raw driver latency"
log_info "Workload: software trigger of one GCC word on list $LIST, build: debug, warm-up $WARMUP, samples $SAMPLES"
: >"$OUT_DIR/samples.tbl"
printf 'sample trigger_us\n' | tee "$OUT_DIR/samples.tbl"
n=0
bad=""
while [ "$n" -lt "$((WARMUP + SAMPLES))" ]; do
    if ! t0=$(now_ns); then
        bad="timestamp before trigger $n unavailable"
        break
    fi
    if ! dcc_write "$DCC_DEBUGFS_ROOT/trigger" 1; then
        bad="trigger $n failed"
        break
    fi
    if ! t1=$(now_ns); then
        bad="timestamp after trigger $n unavailable"
        break
    fi
    n=$((n + 1))
    if [ "$n" -gt "$WARMUP" ]; then
        printf '%s %s\n' "$((n - WARMUP))" "$(((t1 - t0) / 1000))" | tee -a "$OUT_DIR/samples.tbl"
    fi
done
if [ -z "$bad" ]; then
    if ! dcc_read_sram "$OUT_DIR/sram-after.bin"; then
        bad="cannot read $DCC_SRAM_DEV after the triggers"
    else
        pb=$(dcc_poison_words "$OUT_DIR/sram-before.bin")
        pa=$(dcc_poison_words "$OUT_DIR/sram-after.bin")
        log_info "SRAM fill words before=$pb after=$pa, list reads $WORDS word(s)"
        if [ "$((pb - pa))" -lt "$WORDS" ]; then
            bad="triggers replaced only $((pb - pa)) SRAM fill words, expected at least $WORDS, so no capture was verified"
        fi
    fi
fi
dcc_write "$DCC_DEV_DIR/$LIST/enable" 0 || log_warn "disable of list $LIST rejected"
if [ -n "$bad" ]; then
    test_result_record FAIL "DCC measurement invalid: $bad"
else
    tail -n +2 "$OUT_DIR/samples.tbl" | sort -n -k2 | awk '{ v[++c]=$2 } END { if (c % 2) m=v[(c+1)/2]; else m=int((v[c/2]+v[c/2+1])/2); printf "min=%d median=%d max=%d\n", v[1], m, v[c] }' >"$OUT_DIR/summary.txt"
    log_info "Trigger latency (us, includes shell and debugfs write): $(cat "$OUT_DIR/summary.txt")"
    cp "$OUT_DIR/samples.tbl" "$PWD/results/$TESTNAME.table" 2>/dev/null || true
    med=$(sed 's/.*median=\([0-9]*\).*/\1/' "$OUT_DIR/summary.txt")
    if [ -n "$MAX_MEDIAN_US" ] && [ "$med" -gt "$MAX_MEDIAN_US" ]; then
        test_result_record FAIL "Median trigger latency ${med} us exceeds goal $MAX_MEDIAN_US us"
    else
        test_result_record PASS "Trigger latency measured over $SAMPLES samples: $(cat "$OUT_DIR/summary.txt") us"
    fi
fi

if dcc_restore "$OUT_DIR/snapshot"; then
    DCC_TOUCHED=0
    test_result_record PASS "DCC link lists match the pre-test configuration"
else
    test_result_record FAIL "DCC link lists could not be restored, compare $OUT_DIR/snapshot with the current debugfs state"
fi
if [ -r "$DCC_SRAM_DEV" ] && [ -d "$DCC_DEV_DIR" ]; then
    test_result_record PASS "DCC debugfs and $DCC_SRAM_DEV are still present and readable"
else
    test_result_record FAIL "DCC debugfs directory or $DCC_SRAM_DEV vanished during the loop"
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    {
        awk '
            { l[NR] = $0 }
            END {
                for (i = 1; i <= NR; i++) {
                    if (l[i] !~ /Unable to handle kernel|Oops|BUG:|WARNING:/) continue
                    for (j = i; j <= i + 30 && j <= NR; j++) {
                        if (j > i && l[j] ~ /Unable to handle kernel|Oops|BUG:|WARNING:/) break
                        if (tolower(l[j]) ~ /dcc/) { for (k = i; k <= j; k++) print l[k]; print "--"; break }
                    }
                }
            }' "$OUT_DIR/kernel-during-test.log"
        grep -Ei 'dcc.*(error|busy|invalid|malformed)' "$OUT_DIR/kernel-during-test.log"
    } >"$OUT_DIR/kernel-faults.log"
    if [ -s "$OUT_DIR/kernel-faults.log" ]; then
        log_info "DCC-related kernel fault evidence (first 60 lines of $OUT_DIR/kernel-faults.log):"
        head -n 60 "$OUT_DIR/kernel-faults.log"
        test_result_record FAIL "Kernel logged errors during the loop, see $OUT_DIR/kernel-faults.log: $(grep -i -m1 dcc "$OUT_DIR/kernel-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, kernel messages during the loop were not checked"
fi

test_result_finish
