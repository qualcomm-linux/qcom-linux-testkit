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

TESTNAME="Memory_Alloc_Touch_Verify_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
PERCENT=25
MAX_MIB=512
SIZE_MIB=""
# Time budget of the whole suite: below the 20 min test-shell budget of a
# LAVA definition, with margin for the kernel checks and the result upload.
TIMEOUT=840
# A variant does not start with less time left than this.
VARIANT_FLOOR_S=60
SEED=""
VARIANTS="anon anon-thp tmpfs-file"
# MemAvailable left beside the working set, in MiB.
HEADROOM_MIB=128
MIN_MIB=16
TMPFS_DIR=""
TMPFS_MOUNTED=0
VERIFIED=0
# Selected variants that ran but did not verify, or did not run.
UNVERIFIED=""

usage() {
    cat <<EOF2
Usage: $0 [--size-mib N] [--percent P] [--max-mib N] [--timeout S] [--seed N]
          [--variants LIST]

  --size-mib N     Working set in MiB, 16 to 65536 (default: --percent of the
                   available memory, at most --max-mib)
  --percent P      Share of the available memory, 1 to 50 (default $PERCENT)
  --max-mib N      Ceiling for the automatic size, 16 to 65536 (default $MAX_MIB)
  --timeout S      Time budget of all variants together, 120 to 7200 s (default
                   $TIMEOUT); a variant gets the time left and does not start
                   with less than $VARIANT_FLOOR_S s
  --seed N         Seed of the random pattern, 0 to 4294967295 (default: printed,
                   derived from the PID and time)
  --variants LIST  Space-separated, from: anon anon-thp tmpfs-file memfd
                   (default "$VARIANTS"). tmpfs-file falls back to a memfd when
                   a tmpfs cannot be mounted; anon-thp is not applicable when
                   transparent huge pages are disabled.
EOF2
}

# parse_args <args...>: read the options. Returns 1 on bad input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --size-mib|--percent|--max-mib|--timeout|--seed|--variants)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --size-mib) SIZE_MIB="$2" ;;
                    --percent) PERCENT="$2" ;;
                    --max-mib) MAX_MIB="$2" ;;
                    --timeout) TIMEOUT="$2" ;;
                    --seed) SEED="$2" ;;
                    *) VARIANTS="$2" ;;
                esac
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
    for pa_variant in $VARIANTS; do
        case "$pa_variant" in
            anon|anon-thp|tmpfs-file|memfd) ;;
            *) return 1 ;;
        esac
    done
    [ -n "$VARIANTS" ] &&
        { [ -z "$SIZE_MIB" ] || is_decimal_in_range "$SIZE_MIB" "$MIN_MIB" 65536; } &&
        { [ -z "$SEED" ] || is_decimal_in_range "$SEED" 0 4294967295; } &&
        is_decimal_in_range "$PERCENT" 1 50 && is_decimal_in_range "$MAX_MIB" "$MIN_MIB" 65536 &&
        is_decimal_in_range "$TIMEOUT" 120 7200
}

# cleanup: stop a client left by a signal with its fork child, then unmount
# the test-owned tmpfs, which frees its pages.
cleanup() {
    managed_timeout_cancel_bounded 2 >/dev/null 2>&1 || true
    if [ "$TMPFS_MOUNTED" -eq 1 ]; then
        umount "$TMPFS_DIR" || return 1
        TMPFS_MOUNTED=0
    fi
    [ -z "$TMPFS_DIR" ] || rmdir "$TMPFS_DIR" 2>/dev/null || true
    TMPFS_DIR=""
    return 0
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $* (see --help for the ranges and variant names)"
fi
START_S=$(get_monotonic_seconds)
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"

command -v python3 >/dev/null 2>&1 ||
    test_result_finish SKIP "python3 is not available; the bundled allocate-touch-verify client needs it (image: python3)"
[ -n "$SEED" ] || SEED=$((($$ * 7919 + $(date +%s)) % 4294967296))

# ---- Working-set size: MemAvailable bounded by the cgroup and, under
# vm.overcommit_memory=2, by the commit limit ----
memory_test_working_set_mib "$PERCENT" "$HEADROOM_MIB" "$MAX_MIB" "$MIN_MIB" "$SIZE_MIB"
ws_rc=$?
AVAIL_KB=$MEMORY_WS_AVAIL_KB
SIZE_MIB=$MEMORY_WS_SIZE_MIB
log_info "[MATV-BUDGET] available_kb=${AVAIL_KB:-unreadable} size_mib=$SIZE_MIB source=$MEMORY_WS_SOURCE seed=$SEED variants=\"$VARIANTS\" budget=${TIMEOUT}s"
case $ws_rc in
    0) ;;
    1) test_result_finish SKIP "$MEMORY_WS_REASON" ;;
    *) test_result_finish FAIL "$MEMORY_WS_REASON" ;;
esac

MARK=$(kernel_log_mark 2>/dev/null || printf '0\n')
EDAC_BEFORE="$OUT_DIR/edac-before.txt"
edac_counters_snapshot "$EDAC_BEFORE" || log_info "no EDAC error counters under /sys/devices/system/edac; the kernel log is the only ECC evidence"

for variant in $VARIANTS; do
    left=$((TIMEOUT - ($(get_monotonic_seconds) - START_S)))
    if [ "$left" -lt "$VARIANT_FLOOR_S" ]; then
        test_result_record SKIP "$variant: not run, only $left s of the ${TIMEOUT} s budget left (needs $VARIANT_FLOOR_S s)"
        UNVERIFIED="$UNVERIFIED $variant(not-run)"
        continue
    fi
    set -- --variant "$variant"
    where="private anonymous memory"
    case "$variant" in
        anon-thp) where="private anonymous memory advised MADV_HUGEPAGE" ;;
        memfd) set -- --variant memfd; where="a MAP_SHARED memfd (internal tmpfs)" ;;
        tmpfs-file)
            # A file on a tmpfs mounted under the evidence directory, sized
            # for the working set, so the pages are freed by the unmount.
            TMPFS_DIR="$OUT_DIR/tmpfs"
            mkdir -p "$TMPFS_DIR" || test_result_finish FAIL "cannot create $TMPFS_DIR"
            if mount -t tmpfs -o "size=$((SIZE_MIB + 4))m,mode=0700" testkit-memory "$TMPFS_DIR" 2>"$OUT_DIR/tmpfs-mount.err"; then
                TMPFS_MOUNTED=1
                set -- --variant tmpfs-file --path "$TMPFS_DIR/working-set.bin"
                where="a MAP_SHARED file on a tmpfs mounted at $TMPFS_DIR"
            else
                log_info "[MATV-TMPFS] cannot mount a tmpfs at $TMPFS_DIR ($(read_last_line "$OUT_DIR/tmpfs-mount.err")); using a memfd, which the kernel backs with its internal tmpfs"
                rmdir "$TMPFS_DIR" 2>/dev/null || true
                TMPFS_DIR=""
                set -- --variant memfd
                where="a MAP_SHARED memfd (internal tmpfs), as the tmpfs mount was refused"
            fi
            ;;
    esac
    log_info "[MATV-RUN] $variant: ${SIZE_MIB} MiB in $where, seed $SEED, ${left} s left of the budget"
    memory_pattern_client_run "$left" "$OUT_DIR/pattern-$variant.log" "$@" --size-mib "$SIZE_MIB" \
        --seed "$SEED" --limit-kb "$AVAIL_KB"
    case "$MPC_VERDICT" in
        PASS)
            huge=""
            if [ "$variant" = anon-thp ]; then
                huge_kb=$(printf '%s\n' "$MPC_RESULT" | sed -n 's/.* anon_huge_kb=\([0-9]*\).*/\1/p')
                huge=" with ${huge_kb:-?} kB of it in transparent huge pages"
            fi
            test_result_record PASS "$variant: ${SIZE_MIB} MiB in $where read zero when new, grew and returned its RSS, and verified walking-ones, address, random and inverse patterns$huge: $MPC_REASON"
            VERIFIED=$((VERIFIED + 1))
            ;;
        NA)
            if [ "$variant" = anon-thp ]; then
                # Logged, not a FAIL: THP disabled, or the kernel fell back to
                # base pages (fragmented memory), so the huge-page path was
                # not exercised (FF15).
                log_info "[MATV-RUN] anon-thp: NA, $MPC_REASON"
            else
                test_result_record SKIP "$variant: $MPC_REASON"
                UNVERIFIED="$UNVERIFIED $variant"
            fi
            ;;
        SKIP)
            test_result_record SKIP "$variant: $MPC_REASON"
            UNVERIFIED="$UNVERIFIED $variant"
            ;;
        *)
            test_result_record FAIL "$variant: ${SIZE_MIB} MiB in $where: $MPC_REASON (seed $SEED)"
            ;;
    esac
    if [ "$TMPFS_MOUNTED" -eq 1 ]; then
        if umount "$TMPFS_DIR"; then
            TMPFS_MOUNTED=0
            rmdir "$TMPFS_DIR" 2>/dev/null || true
            TMPFS_DIR=""
        else
            test_result_record FAIL "cannot unmount the test tmpfs $TMPFS_DIR; cleanup retries at exit"
        fi
    fi
done

# ---- Kernel log and EDAC counters over the test ----
memory_test_health_check "$MARK" "$EDAC_BEFORE" "$OUT_DIR"
case $? in
    0) test_result_record PASS "$MEMORY_HEALTH_DETAIL" ;;
    1) test_result_record FAIL "$MEMORY_HEALTH_DETAIL" ;;
    *) log_warn "$MEMORY_HEALTH_DETAIL" ;;
esac

# A selected variant that did not verify leaves its memory class untested.
if [ -n "$UNVERIFIED" ] || [ "$VERIFIED" -eq 0 ]; then
    test_result_finish_skip_unless_failed "${UNVERIFIED:+not verified:$UNVERIFIED; }$VERIFIED variant(s) verified: ${TEST_RESULT_FIRST_SKIP:-no variant applies to this kernel}"
fi
test_result_finish
