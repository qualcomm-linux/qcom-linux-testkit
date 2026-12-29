#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Sanity: libion userspace library is absent from the image.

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

TESTNAME="ION_Legacy_Interface_Absence"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

FULL_FIND=1

usage() {
    cat <<USAGE
Usage: $0 [--full-find 0|1] [--find-timeout SEC] [--help]

  --full-find     1 also runs find over the whole root file system (default 1).
  --find-timeout  Bound in seconds for the root find (default 120).
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --full-find|--find-timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --full-find) FULL_FIND=$2 ;;
                --find-timeout) ION_FIND_TIMEOUT=$2 ;;
            esac
            shift 2
            ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done

ION_FIND_TIMEOUT="${ION_FIND_TIMEOUT:-120}"
case "$FULL_FIND" in 0|1) ;; *) test_result_finish FAIL "--full-find must be 0 or 1, got '$FULL_FIND'" ;; esac
if ! is_unsigned_number "$ION_FIND_TIMEOUT" || [ "$ION_FIND_TIMEOUT" -lt 1 ] || [ "$ION_FIND_TIMEOUT" -gt 3600 ]; then
    test_result_finish FAIL "ION_FIND_TIMEOUT must be an integer 1..3600, got '$ION_FIND_TIMEOUT'"
fi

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

log_info "Kernel $(uname -r 2>/dev/null) machine $(uname -m 2>/dev/null) full-find=$FULL_FIND find-timeout=${ION_FIND_TIMEOUT}s"
log_info "Searched dirs: $ION_LIB_DIRS"
scan_libs
log_info "ldconfig cache: $SCAN_LD_STATE, readable lib dirs: $SCAN_DIRS"
if [ "$SCAN_LD_STATE" != "ok" ] && [ "$SCAN_DIRS" -eq 0 ]; then
    test_result_finish SKIP "Neither the ldconfig cache nor any standard library directory is readable"
fi
if [ -n "$SCAN_HITS" ]; then
    ion_log_hits "libion found" "$SCAN_HITS"
    if printf '%s\n' "$SCAN_HITS" | grep -q '^incomplete:'; then
        test_result_record FAIL "Root file system scan incomplete (not a clean result): $(printf '%s\n' "$SCAN_HITS" | grep '^incomplete:' | head -n 1)"
    else
        test_result_record FAIL "Legacy libion present: $(printf '%s\n' "$SCAN_HITS" | wc -l) hit(s), first: $(printf '%s\n' "$SCAN_HITS" | head -n 1)"
    fi
else
    test_result_record PASS "No libion in ldconfig cache ($SCAN_LD_STATE), $SCAN_DIRS lib dir(s)$([ "$FULL_FIND" -eq 1 ] && printf ' or root file system')"
fi
test_result_finish
