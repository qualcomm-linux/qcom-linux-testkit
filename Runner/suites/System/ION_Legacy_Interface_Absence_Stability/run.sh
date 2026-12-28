#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Stability: repeated absence checks with fd and process health.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_ion_absence.sh"

TESTNAME="ION_Legacy_Interface_Absence_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

ITERATIONS=20
DURATION=0
FULL_FIND=0

usage() {
    cat <<USAGE
Usage: $0 [--iterations N] [--duration SEC] [--full-find 0|1] [--help]

  --iterations  Passes of every absence check, 1..10000 (default 20).
  --duration    When above 0, keep going until SEC seconds elapsed (default 0).
  --full-find   1 adds the root file system find to each pass (default 0).
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--duration|--full-find)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --duration) DURATION=$2 ;;
                --full-find) FULL_FIND=$2 ;;
            esac
            shift 2
            ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
if ! is_unsigned_number "$ITERATIONS" || [ "$ITERATIONS" -lt 1 ] || [ "$ITERATIONS" -gt 10000 ]; then
    test_result_finish FAIL "ITERATIONS must be an integer 1..10000, got '$ITERATIONS'"
fi
if ! is_unsigned_number "$DURATION" || [ "$DURATION" -lt 0 ] || [ "$DURATION" -gt 86400 ]; then
    test_result_finish FAIL "DURATION must be an integer 0..86400, got '$DURATION'"
fi
case "$FULL_FIND" in 0|1) ;; *) test_result_finish FAIL "--full-find must be 0 or 1, got '$FULL_FIND'" ;; esac

# scan_libs: set SCAN_HITS to every libion hit (ldcache, lib dirs, optional
# rootfs find), SCAN_LD_STATE to ok|unavailable and SCAN_DIRS to the number of
# readable library dirs.
scan_libs() {
    if ion_ldcache_available; then
        SCAN_LD_STATE=ok
    else
        SCAN_LD_STATE=unavailable
    fi
    SCAN_DIRS=$(ion_libdir_count)
    SCAN_HITS="$(ion_ldcache_scan)
$(ion_libdir_scan)"
    if [ "$FULL_FIND" -eq 1 ]; then
        SCAN_HITS="$SCAN_HITS
$(ion_rootfs_scan)"
    fi
    SCAN_HITS="$(printf '%s\n' "$SCAN_HITS" | sed '/^$/d' | sort -u)"
}

count_fds() { ion_count_entries "/proc/$$/fd"; }
count_procs() { ion_count_entries /proc | awk '{ print }'; }
mem_avail() { awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null; }

log_info "Kernel $(uname -r 2>/dev/null) iterations=$ITERATIONS duration=${DURATION}s full-find=$FULL_FIND"
fd0=$(count_fds)
pr0=$(count_procs)
mem0=$(mem_avail)
t0=$(get_monotonic_seconds)
i=1
while :; do
    scan_libs
    if [ "$SCAN_LD_STATE" != "ok" ] && [ "$SCAN_DIRS" -eq 0 ]; then
        test_result_finish SKIP "Neither the ldconfig cache nor any standard library directory is readable"
    fi
    dev="$(ion_dev_scan)"
    cfg="$(ion_config_scan)"
    maps="$(ion_maps_scan)"
    all="$(printf '%s\n%s\n%s\n%s\n' "$SCAN_HITS" "$dev" "$cfg" "$maps" | sed '/^$/d')"
    log_info "iteration $i: ldcache=$SCAN_LD_STATE dirs=$SCAN_DIRS hits=$(printf '%s
' "$all" | sed '/^$/d' | wc -l) fds=$(count_fds) procs=$(count_procs) memavail_kB=$(mem_avail)"
    if [ -n "$all" ]; then
        ion_log_hits "iteration $i" "$all"
        test_result_finish FAIL "Legacy ION interface found in iteration $i: $(printf '%s\n' "$all" | head -n 1)"
    fi
    if [ "$DURATION" -gt 0 ]; then
        [ $(($(get_monotonic_seconds) - t0)) -ge "$DURATION" ] && break
    elif [ "$i" -ge "$ITERATIONS" ]; then
        break
    fi
    i=$((i + 1))
done
fd1=$(count_fds)
pr1=$(count_procs)
mem1=$(mem_avail)
log_info "health: fds $fd0 -> $fd1, processes $pr0 -> $pr1, MemAvailable $mem0 -> $mem1 kB, iterations $i"
if [ "$fd1" -gt "$fd0" ]; then
    test_result_finish FAIL "File descriptor leak: $fd0 -> $fd1 after $i iterations"
fi
if [ "$pr1" -gt $((pr0 + 20)) ]; then
    test_result_finish FAIL "Process count grew $pr0 -> $pr1 after $i iterations, leftover workers"
fi
test_result_finish PASS "ION absent in all $i iterations, no fd growth ($fd0 -> $fd1)"
