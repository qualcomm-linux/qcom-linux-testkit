#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC_Full_Suite_Stability: repeated full test list runs with identical per-test outcomes and flat resource use.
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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_diag.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_fastrpc_fullsuite.sh"

TESTNAME="FastRPC_Full_Suite_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

if ! ffs_parse_args "$@"; then
    ffs_usage
    test_result_finish FAIL "$TESTNAME invalid command line: $FFS_ARG_ERR"
fi
if [ "$FFS_ARG_HELP" -eq 1 ]; then
    echo "Usage: $0 [options]"
    ffs_usage
    test_result_finish SKIP "help requested, no test was run"
fi
cd "$SCRIPT_DIR" || test_result_finish FAIL "cannot enter $SCRIPT_DIR"
if [ "$FFS_DURATION" -gt 0 ] && [ "$FFS_DEADLINE" -gt 0 ] && [ "$FFS_DURATION" -ge "$FFS_DEADLINE" ]; then
    test_result_finish FAIL "$TESTNAME invalid command line: --duration ${FFS_DURATION}s must be shorter than --deadline ${FFS_DEADLINE}s, raise DEADLINE"
fi

count_fds() {
    find "/proc/$$/fd" -mindepth 1 2>/dev/null | wc -l
}
ffs_prepare "$TESTNAME"
series="$FFS_OUT/resources.series"
: >"$series"
fds_before="$(count_fds)"
log_info "[FFS] suite=$TESTNAME level=stability iterations=$FFS_ITERATIONS duration=${FFS_DURATION}s groups:$FFS_COMBOS runner_fds=$fds_before"
it=0
done_iter=0
start_s="$(get_monotonic_seconds)"
while :; do
    it=$((it + 1))
    if [ "$it" -gt "$FFS_ITERATIONS" ]; then
        now_s="$(get_monotonic_seconds)"
        [ $((now_s - start_s)) -ge "$FFS_DURATION" ] && break
    fi
    if ffs_deadline_reached; then
        if [ "$it" -le "$FFS_ITERATIONS" ]; then
            test_result_record FAIL "run deadline ${FFS_DEADLINE}s reached after $done_iter iteration(s), requested $FFS_ITERATIONS, raise DEADLINE or lower ITERATIONS"
        else
            now_s="$(get_monotonic_seconds)"
            test_result_record FAIL "run deadline ${FFS_DEADLINE}s reached after $((now_s - start_s))s of the requested DURATION ${FFS_DURATION}s ($done_iter iteration(s)), raise DEADLINE or lower DURATION"
        fi
        break
    fi
    for combo in $FFS_COMBOS; do
        ffs_run_group "$combo" "it$it"
        ffs_record "$FFS_VERDICT" "iteration $it: $FFS_REASON"
        sort "$FFS_TESTS" >"$FFS_OUT/$(ffs_combo_tag "$combo").it$it.sorted"
        if [ "$it" -gt 1 ]; then
            ref="$FFS_OUT/$(ffs_combo_tag "$combo").it1.sorted"
            if [ -s "$ref" ] && ! cmp -s "$ref" "$FFS_OUT/$(ffs_combo_tag "$combo").it$it.sorted"; then
                diff "$ref" "$FFS_OUT/$(ffs_combo_tag "$combo").it$it.sorted" | head -n 20
                test_result_record FAIL "iteration $it $(ffs_combo_tag "$combo"): per-test outcomes differ from iteration 1"
            fi
        fi
    done
    left="$(pgrep -x "$FFS_BIN_NAME" 2>/dev/null | wc -l)"
    fds_now="$(count_fds)"
    snap="$(system_resource_snapshot)"
    echo "$it $snap" >>"$series"
    log_info "[FFS-STAB] iteration=$it leftover_clients=$left runner_fds=$fds_now $snap"
    [ "$left" -eq 0 ] || test_result_record FAIL "iteration $it: $left $FFS_BIN_NAME process(es) left running"
    [ "$fds_now" -le "$fds_before" ] || test_result_record FAIL "iteration $it: runner file descriptors grew from $fds_before to $fds_now"
    done_iter=$it
    [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ] || { log_info "[FFS] first failing iteration: $it"; break; }
done
log_info "[FFS-STAB] sunreclaim_kb series: $(system_resource_series_field "$series" sunreclaim_kb)"
log_info "[FFS-STAB] mem_available_kb series (reported only): $(system_resource_series_field "$series" mem_available_kb)"
if [ "$FFS_MAX_SLAB_KB" -gt 0 ] && [ "$done_iter" -ge 3 ]; then
    first_s="$(awk 'NR == 1 { for (f = 2; f <= NF; f++) if ($f ~ /^sunreclaim_kb=/) { sub(/.*=/, "", $f); print $f } }' "$series")"
    last_s="$(awk 'END { for (f = 2; f <= NF; f++) if ($f ~ /^sunreclaim_kb=/) { sub(/.*=/, "", $f); print $f } }' "$series")"
    if [ -n "$first_s" ] && [ -n "$last_s" ] && [ $((last_s - first_s)) -gt "$FFS_MAX_SLAB_KB" ]; then
        test_result_record FAIL "unreclaimable slab grew $((last_s - first_s)) kB over $done_iter iterations, goal $FFS_MAX_SLAB_KB kB"
    else
        test_result_record PASS "unreclaimable slab change ${first_s:-?} -> ${last_s:-?} kB within goal $FFS_MAX_SLAB_KB kB"
    fi
elif [ "$FFS_MAX_SLAB_KB" -gt 0 ]; then
    log_info "[FFS-STAB] slab goal $FFS_MAX_SLAB_KB kB not evaluated: only $done_iter iteration(s) completed, at least 3 are needed"
    if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
        test_result_record FAIL "slab growth goal $FFS_MAX_SLAB_KB kB supplied but not evaluated: $done_iter iteration(s) completed, at least 3 required"
    fi
fi
log_info "[FFS] iterations completed=$done_iter requested=$FFS_ITERATIONS"
test_result_finish
