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
# shellcheck disable=SC1091
. "$TOOLS/lib_performance.sh"

TESTNAME="Memory_Pattern_Verify_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
PERCENT=10
MAX_MIB=128
SIZE_MIB=""
ENGINE=auto
TIMEOUT=600
PASSES=3
CLIENT_TIMEOUT=300
# MemAvailable left beside the test buffer, in MiB.
HEADROOM_MIB=128
MIN_MIB=16
# memtester tests that must report ok: address lines, single-bit cells and
# adjacent-cell coupling.
REQUIRED_TESTS="Stuck Address|Bit Flip|Walking Ones|Walking Zeroes|Checkerboard"
# Set once an engine verified the buffer.
VERIFIED_BY=""

usage() {
    cat <<EOF2
Usage: $0 [--size-mib N] [--percent P] [--max-mib N] [--engine auto|memtester|both]
          [--timeout S] [--passes N] [--client-timeout S]

  --size-mib N          Buffer size in MiB, 16 to 65536 (default: --percent of
                        the available memory, at most --max-mib)
  --percent P           Share of the available memory, 1 to 50 (default $PERCENT)
  --max-mib N           Ceiling for the automatic size, 16 to 65536 (default $MAX_MIB)
  --engine E            auto: memtester, the bundled client when memtester is
                        not installed or did not run its required tests;
                        memtester: memtester only; both: memtester, then the
                        client (default $ENGINE)
  --timeout S           Bound for the memtester run, 60 to 3600 s (default $TIMEOUT)
  --passes N            Write and verify passes of the client's four patterns,
                        1 to 100 (default $PASSES)
  --client-timeout S    Bound for the client run, 60 to 3600 s (default $CLIENT_TIMEOUT)
EOF2
}

# parse_args <args...>: read the options. Returns 1 on bad input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --size-mib|--percent|--max-mib|--engine|--timeout|--passes|--client-timeout)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --size-mib) SIZE_MIB="$2" ;;
                    --percent) PERCENT="$2" ;;
                    --max-mib) MAX_MIB="$2" ;;
                    --engine) ENGINE="$2" ;;
                    --timeout) TIMEOUT="$2" ;;
                    --passes) PASSES="$2" ;;
                    *) CLIENT_TIMEOUT="$2" ;;
                esac
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
    case "$ENGINE" in auto|memtester|both) ;; *) return 1 ;; esac
    { [ -z "$SIZE_MIB" ] || is_decimal_in_range "$SIZE_MIB" "$MIN_MIB" 65536; } &&
        is_decimal_in_range "$PERCENT" 1 50 && is_decimal_in_range "$MAX_MIB" "$MIN_MIB" 65536 &&
        is_decimal_in_range "$TIMEOUT" 60 3600 && is_decimal_in_range "$PASSES" 1 100 &&
        is_decimal_in_range "$CLIENT_TIMEOUT" 60 3600
}

# cleanup: stop a memtester or client run left by a signal, with the
# children it forked; the tools free their own memory.
cleanup() {
    managed_timeout_cancel_bounded 2 >/dev/null 2>&1 || true
    return 0
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $* (see --help for the ranges and engines)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"

# ---- Buffer size: MemAvailable bounded by the cgroup and, under
# vm.overcommit_memory=2, by the commit limit ----
memory_test_working_set_mib "$PERCENT" "$HEADROOM_MIB" "$MAX_MIB" "$MIN_MIB" "$SIZE_MIB"
ws_rc=$?
AVAIL_KB=$MEMORY_WS_AVAIL_KB
SIZE_MIB=$MEMORY_WS_SIZE_MIB
log_info "[MPV-BUDGET] available_kb=${AVAIL_KB:-unreadable} size_mib=$SIZE_MIB source=$MEMORY_WS_SOURCE engine=$ENGINE"
case $ws_rc in
    0) ;;
    1) test_result_finish SKIP "$MEMORY_WS_REASON" ;;
    *) test_result_finish FAIL "$MEMORY_WS_REASON" ;;
esac

MARK=$(kernel_log_mark 2>/dev/null || printf '0\n')
EDAC_BEFORE="$OUT_DIR/edac-before.txt"
edac_counters_snapshot "$EDAC_BEFORE" || log_info "no EDAC error counters under /sys/devices/system/edac; the kernel log is the only ECC evidence"

# ---- memtester: stuck address, random value, compare, solid bits, block
# sequential, checkerboard, bit spread, bit flip and walking ones/zeroes ----
RUN_CLIENT=0
[ "$ENGINE" = both ] && RUN_CLIENT=1
if ! command -v memtester >/dev/null 2>&1; then
    if [ "$ENGINE" = memtester ]; then
        test_result_record SKIP "memtester is not installed (image: memtester) and --engine memtester excludes the bundled client"
    else
        log_info "[MPV-MEMTESTER] memtester is not installed; the bundled pattern client verifies the buffer instead"
        RUN_CLIENT=1
    fi
else
    MT_LOG="$OUT_DIR/memtester.log"
    MT_SUMMARY="$OUT_DIR/memtester.summary"
    log_info "[MPV-MEMTESTER] running: memtester ${SIZE_MIB}M 1 (bound ${TIMEOUT} s)"
    memtester_run "$TIMEOUT" "$MT_LOG" "$SIZE_MIB"
    mt_rc=$MEMTESTER_RC
    mt_verdict=$(memtester_log_verdict "$MT_LOG" "$MT_SUMMARY" "$REQUIRED_TESTS")
    mt_vrc=$?
    mt_line=$(printf '%s\n' "$mt_verdict" | head -n 1)
    mt_first=$(printf '%s\n' "$mt_verdict" | sed -n 's/^first_failure=//p')
    mt_missing=$(printf '%s\n' "$mt_verdict" | sed -n 's/^missing=//p')
    log_file_with_label_escaped MEMTESTER "$MT_SUMMARY" 30
    log_info "[MPV-MEMTESTER] rc=$mt_rc verdict_rc=$mt_vrc $mt_line"
    if [ "$mt_vrc" -eq 1 ]; then
        test_result_record FAIL "memtester ${SIZE_MIB}M reported a mismatch: ${mt_first:-$mt_line} (rc=$mt_rc)"
    elif [ "$mt_vrc" -eq 2 ]; then
        test_result_record FAIL "memtester ${SIZE_MIB}M did not finish (rc=$mt_rc, bound ${TIMEOUT} s, $mt_line); rc 124 is the bound, rc 1 is memtester's non-starter exit, such as a rejected size"
    elif [ "$mt_rc" -ne 0 ]; then
        test_result_record FAIL "memtester exited rc=$mt_rc although every test said ok ($mt_line)"
    elif [ "$mt_vrc" -eq 3 ]; then
        # memtester shrinks the buffer when malloc or mlock fails, so a pass
        # covers only part of it: not a verification of the requested size.
        mt_tested=$(printf '%s\n' "$mt_line" | sed -n 's/.* tested_bytes=\([0-9]*\).*/\1/p')
        mt_why="memtester tested ${mt_tested:-an unknown number of} bytes of the requested ${SIZE_MIB} MiB: it shrinks the buffer when it cannot allocate it or lock it with mlock (RLIMIT_MEMLOCK, see ulimit -l, is below the size and the process lacks CAP_IPC_LOCK); run as root or raise ulimit -l ($mt_line)"
        if [ "$ENGINE" = memtester ]; then
            test_result_record SKIP "$mt_why"
        else
            log_info "[MPV-MEMTESTER] $mt_why; the bundled pattern client, which needs no mlock, verifies the buffer instead"
            RUN_CLIENT=1
        fi
    elif [ "$mt_vrc" -eq 4 ]; then
        if [ "$ENGINE" = memtester ]; then
            test_result_record SKIP "memtester ${SIZE_MIB}M passed, but this build did not run: $mt_missing ($mt_line)"
        else
            log_info "[MPV-MEMTESTER] this memtester build did not run: $mt_missing; the bundled pattern client verifies the buffer as well"
            RUN_CLIENT=1
        fi
    else
        test_result_record PASS "memtester ${SIZE_MIB}M passed every test over the whole buffer, stuck address, bit flip, walking ones and zeroes and checkerboard included: $mt_line"
        VERIFIED_BY="memtester"
    fi
fi

# ---- Bundled pattern client: walking-ones, address-in-address, random and
# inverse words over anonymous memory, when memtester could not verify the
# buffer, or with --engine both ----
if [ "$RUN_CLIENT" -eq 1 ]; then
    log_info "[MPV-CLIENT] ${SIZE_MIB} MiB of private anonymous memory, $PASSES passes, bound ${CLIENT_TIMEOUT} s"
    memory_pattern_client_run "$CLIENT_TIMEOUT" "$OUT_DIR/pattern-anon.log" --variant anon --no-fork \
        --size-mib "$SIZE_MIB" --passes "$PASSES" --seed "$$" --limit-kb "$AVAIL_KB"
    case "$MPC_VERDICT" in
        PASS)
            test_result_record PASS "bundled client read back zeros, then walking-ones, address, random and inverse patterns $PASSES times over ${SIZE_MIB} MiB of anonymous memory: $MPC_REASON"
            VERIFIED_BY="${VERIFIED_BY:+$VERIFIED_BY and }the bundled client"
            ;;
        SKIP|NA) test_result_record SKIP "bundled pattern client: $MPC_REASON" ;;
        *) test_result_record FAIL "bundled pattern client over ${SIZE_MIB} MiB: $MPC_REASON" ;;
    esac
fi

# ---- Kernel log and EDAC counters over the test ----
memory_test_health_check "$MARK" "$EDAC_BEFORE" "$OUT_DIR"
case $? in
    0) test_result_record PASS "$MEMORY_HEALTH_DETAIL" ;;
    1) test_result_record FAIL "$MEMORY_HEALTH_DETAIL" ;;
    *) log_warn "$MEMORY_HEALTH_DETAIL" ;;
esac

# The kernel checks alone do not verify the buffer.
if [ -z "$VERIFIED_BY" ]; then
    test_result_finish_skip_unless_failed "neither memtester nor the bundled pattern client verified the buffer, the kernel checks alone are not this suite's verification: ${TEST_RESULT_FIRST_SKIP:-no verification ran}"
fi
log_info "[MPV-RESULT] ${SIZE_MIB} MiB verified by $VERIFIED_BY"
test_result_finish
