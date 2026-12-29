#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate DCC capture stability: repeat the program, enable, trigger and
# disable cycle of one link list and check resources and kernel log.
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

TESTNAME="DCC-Capture-Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ITERATIONS="${ITERATIONS:-20}"
MAX_FD_GROWTH="${MAX_FD_GROWTH:-0}"
MAX_SLAB_GROWTH_KB="${MAX_SLAB_GROWTH_KB:-8192}"

usage() {
    cat <<EOF
Usage: $0 [--iterations N] [--help]

  --iterations  config/enable/trigger/disable cycles of one test link list,
                1 to 1000, default 20 (env ITERATIONS).
Env: MAX_SLAB_GROWTH_KB (default 8192) allowed SUnreclaim growth in kB (MemAvailable is logged only),
     MAX_FD_GROWTH (default 0) allowed open descriptor growth.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            ITERATIONS=$2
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
case "$ITERATIONS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--iterations must be an integer from 1 to 1000, got '$ITERATIONS'" ;;
    *) [ "$ITERATIONS" -le 1000 ] || test_result_finish FAIL "--iterations must be at most 1000, got $ITERATIONS" ;;
esac
case "$MAX_SLAB_GROWTH_KB" in
    ''|*[!0-9]*) test_result_finish FAIL "MAX_SLAB_GROWTH_KB must be a non-negative integer, got '$MAX_SLAB_GROWTH_KB'" ;;
esac
case "$MAX_FD_GROWTH" in
    ''|*[!0-9]*) test_result_finish FAIL "MAX_FD_GROWTH must be a non-negative integer, got '$MAX_FD_GROWTH'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat cmp sort tr mkdir wc; then
    test_result_finish SKIP "Image-provided utilities for DCC validation are unavailable (awk od cat cmp sort tr mkdir wc)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR iterations=$ITERATIONS max_fd_growth=$MAX_FD_GROWTH max_slab_growth_kb=$MAX_SLAB_GROWTH_KB"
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
trap 'test_result_finish FAIL "DCC capture stability run interrupted"' HUP INT TERM

# settle_mem
# Flush dirty data and drop clean page cache, dentries and inodes so that
# MemAvailable reflects kernel allocations and not reclaimable cache created by
# the loop's own file and console output. Best effort.
settle_mem() {
    sync 2>/dev/null || true
    if [ -w /proc/sys/vm/drop_caches ]; then
        printf '3\n' >/proc/sys/vm/drop_caches 2>/dev/null || true
    fi
}

# sunreclaim_kb
# Print SUnreclaim (unreclaimable slab, where driver leaks land) in kB.
sunreclaim_kb() {
    awk '/^SUnreclaim:/ { print $2; exit }' /proc/meminfo 2>/dev/null
}

# mem_avail_kb
# Print MemAvailable in kB.
mem_avail_kb() {
    awk '/^MemAvailable:/ { print $2; exit }' /proc/meminfo 2>/dev/null
}

# fd_count
# Print this shell's open descriptor count.
fd_count() {
    fdc=0
    fdd="/proc/$$/fd"
    for fdn in "$fdd"/*; do
        [ -e "$fdn" ] || [ -L "$fdn" ] || continue
        fdc=$((fdc + 1))
    done
    printf '%s\n' "$fdc"
}

# kmemleak_count
# Print the number of kmemleak reports mentioning dcc after a scan. Returns 1
# when kmemleak is not available.
kmemleak_count() {
    kml=/sys/kernel/debug/kmemleak
    [ -w "$kml" ] || return 1
    printf 'scan\n' >"$kml" 2>/dev/null || return 1
    grep -ci 'dcc' "$kml" 2>/dev/null || true
}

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
        test_result_finish FAIL "Cannot disable kernel default DCC list $lst before the capture loop"
done

settle_mem
mem0=$(mem_avail_kb)
slab0=$(sunreclaim_kb)
fd0=$(fd_count)
kml0=$(kmemleak_count) || kml0=""
log_info "Baseline: MemAvailable=${mem0} kB SUnreclaim=${slab0} kB open_fds=$fd0 (caches dropped when writable)"
HDR='iter result captured_words sram_bytes mem_avail_kb fds sunreclaim_kb'
printf '%s\n' "$HDR" | tee "$OUT_DIR/iterations.tbl"

fail_iter=""
fail_reason=""
i=1
while [ "$i" -le "$ITERATIONS" ]; do
    reason=""
    # config_reset rewinds SRAM placement and deletes every list config, so
    # each cycle starts from a known state.
    if ! dcc_write "$DCC_DEBUGFS_ROOT/config_reset" 1; then
        reason="config_reset rejected"
    elif ! dcc_write "$DCC_DEV_DIR/$LIST/config" "R $ADDRESS $WORDS $BUS"; then
        reason="list $LIST rejected 'R $ADDRESS $WORDS $BUS'"
    elif [ "$(cat "$DCC_DEV_DIR/$LIST/config" 2>/dev/null)" != "$EXPECTED_CONFIG" ]; then
        reason="config reads back '$(cat "$DCC_DEV_DIR/$LIST/config" 2>/dev/null)', expected '$EXPECTED_CONFIG'"
    elif ! dcc_write "$DCC_DEV_DIR/$LIST/enable" 1; then
        reason="enable rejected"
    elif ! dcc_list_enabled "$LIST"; then
        reason="list does not read enabled"
    elif [ "$(tr -d '\0\n' <"$DCC_DEBUGFS_ROOT/ready" 2>/dev/null)" != "Y" ]; then
        reason="ready is not Y after enable"
    elif ! dcc_read_sram "$OUT_DIR/sram-before.bin"; then
        reason="cannot read SRAM before trigger"
    elif ! dcc_write "$DCC_DEBUGFS_ROOT/trigger" 1; then
        reason="software trigger failed"
    elif ! dcc_read_sram "$OUT_DIR/sram-after.bin"; then
        reason="cannot read SRAM after trigger"
    fi
    cap=0
    sz=0
    if [ -z "$reason" ]; then
        pb=$(dcc_poison_words "$OUT_DIR/sram-before.bin")
        pa=$(dcc_poison_words "$OUT_DIR/sram-after.bin")
        cap=$((pb - pa))
        sz=$(wc -c <"$OUT_DIR/sram-after.bin" | tr -d ' ')
        if cmp -s "$OUT_DIR/sram-before.bin" "$OUT_DIR/sram-after.bin"; then
            reason="SRAM unchanged after trigger"
        elif [ "$cap" -lt "$WORDS" ]; then
            reason="capture replaced only $cap fill words, expected at least $WORDS"
        fi
    fi
    if ! dcc_write "$DCC_DEV_DIR/$LIST/enable" 0; then
        [ -n "$reason" ] || reason="disable rejected"
    elif [ -z "$reason" ] && dcc_list_enabled "$LIST"; then
        reason="list still reads enabled after disable"
    fi
    if [ -n "$reason" ]; then
        res=FAIL
    else
        res=PASS
    fi
    row="$i $res $cap $sz $(mem_avail_kb) $(fd_count) $(sunreclaim_kb)"
    printf '%s\n' "$row" | tee -a "$OUT_DIR/iterations.tbl"
    if [ -n "$reason" ]; then
        fail_iter=$i
        fail_reason=$reason
        break
    fi
    if [ "$i" -eq 1 ] && [ "$ITERATIONS" -gt 1 ]; then
        # Warm-up: first-use allocations (tool binaries, page cache, debugfs
        # buffers) are not a per-cycle leak. Re-baseline after cycle 1 so the
        # check measures growth across the remaining cycles.
        settle_mem
        mem0=$(mem_avail_kb)
        slab0=$(sunreclaim_kb)
        log_info "Warm-up cycle done, re-baseline: MemAvailable=${mem0} kB SUnreclaim=${slab0} kB"
    fi
    i=$((i + 1))
done

if [ -n "$fail_iter" ]; then
    test_result_record FAIL "DCC capture cycle $fail_iter of $ITERATIONS failed: $fail_reason, table in $OUT_DIR/iterations.tbl"
else
    test_result_record PASS "$ITERATIONS config/enable/trigger/disable capture cycles of list $LIST each stored captured data"
fi

settle_mem
mem1=$(mem_avail_kb)
slab1=$(sunreclaim_kb)
fd1=$(fd_count)
log_info "End: SUnreclaim=${slab1} kB (baseline $slab0) MemAvailable=${mem1} kB (baseline $mem0) open_fds=$fd1 (baseline $fd0)"
if [ "$((fd1 - fd0))" -gt "$MAX_FD_GROWTH" ]; then
    test_result_record FAIL "Open descriptors grew from $fd0 to $fd1 (allowed growth $MAX_FD_GROWTH)"
else
    test_result_record PASS "Runner-shell descriptor count stable ($fd0 -> $fd1)"
fi
kml1=$(kmemleak_count) || kml1=""
if [ -n "$kml0" ] && [ -n "$kml1" ]; then
    log_info "kmemleak reports mentioning dcc: $kml0 -> $kml1"
    if [ "$kml1" -gt "$kml0" ]; then
        test_result_record FAIL "kmemleak reports mentioning dcc grew from $kml0 to $kml1 over the loop, see /sys/kernel/debug/kmemleak"
    else
        test_result_record PASS "kmemleak reports mentioning dcc did not grow ($kml0 -> $kml1)"
    fi
else
    log_info "kmemleak is not available, driver-side leak check not performed"
fi
if [ -n "$slab0" ] && [ -n "$slab1" ]; then
    if [ "$((slab1 - slab0))" -gt "$MAX_SLAB_GROWTH_KB" ]; then
        test_result_record FAIL "SUnreclaim grew $((slab1 - slab0)) kB over the loop (allowed $MAX_SLAB_GROWTH_KB kB)"
    else
        test_result_record PASS "SUnreclaim change $slab0 -> $slab1 kB is within $MAX_SLAB_GROWTH_KB kB"
    fi
else
    test_result_record FAIL "SUnreclaim unreadable from /proc/meminfo (before='${slab0:-}' after='${slab1:-}'), kernel memory check not performed"
fi
# FF02: MemAvailable is a system-wide endpoint (page cache, services still
# starting), so it is logged only. SUnreclaim above is the kernel-memory gate.
if [ -z "$mem0" ] || [ -z "$mem1" ]; then
    log_info "MemAvailable unreadable from /proc/meminfo (before='${mem0:-}' after='${mem1:-}'), informational only"
else
    log_info "MemAvailable change $mem0 -> $mem1 kB ($((mem0 - mem1)) kB drop), informational only, not a leak gate"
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
