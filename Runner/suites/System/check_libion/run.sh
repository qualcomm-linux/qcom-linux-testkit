#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TEST_NAME="check_libion"
LAVA_CASE_ID="check_libion"
RES_FILE="$SCRIPT_DIR/${TEST_NAME}.res"

RUNNER_DIR=""
SEARCH="$SCRIPT_DIR"

while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/utils/functestlib.sh" ]; then
        RUNNER_DIR="$SEARCH"
        break
    fi
    SEARCH=$(dirname "$SEARCH")
done

if [ -z "$RUNNER_DIR" ]; then
    echo "[ERROR] Could not find Runner/utils/functestlib.sh, starting at $SCRIPT_DIR" >&2
    exit 1
fi

INIT_ENV="$RUNNER_DIR/init_env"
if [ ! -f "$INIT_ENV" ]; then
    # shellcheck disable=SC1091
    . "$RUNNER_DIR/utils/functestlib.sh"
    test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
    test_result_record FAIL "Could not find init_env: $INIT_ENV"
    test_result_finish
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# Intentional second source; init_env is guarded against reinitialization.
# shellcheck disable=SC1090
. "$INIT_ENV"

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1

PACKAGE_LIST="$SCRIPT_DIR/${TEST_NAME}.packages.log"
DEPENDENCY_LOG="$SCRIPT_DIR/${TEST_NAME}.dependencies.log"
PACKAGE_QUERY_RAW="$SCRIPT_DIR/${TEST_NAME}.package-query.raw"
DEPENDENCY_QUERY_RAW="$SCRIPT_DIR/${TEST_NAME}.dependency-query.raw"
QUERY_ERROR_LOG="$SCRIPT_DIR/${TEST_NAME}.query-errors.log"

: >"$PACKAGE_LIST"
: >"$DEPENDENCY_LOG"
: >"$QUERY_ERROR_LOG"

case "${LIBDMABUFHEAP_REQUIRED:-no}" in
    1|yes|true|YES|TRUE)
        PACKAGE_REQUIRED="yes"
        ;;
    0|no|false|NO|FALSE)
        PACKAGE_REQUIRED="no"
        ;;
    *)
        test_result_record FAIL "Invalid LIBDMABUFHEAP_REQUIRED value: ${LIBDMABUFHEAP_REQUIRED}; expected yes or no"
        test_result_finish
        ;;
esac

PACKAGE_MANAGER=""
if command -v dpkg-query >/dev/null 2>&1; then
    PACKAGE_MANAGER="dpkg"
elif command -v rpm >/dev/null 2>&1; then
    PACKAGE_MANAGER="rpm"
elif command -v opkg >/dev/null 2>&1; then
    PACKAGE_MANAGER="opkg"
else
    if [ "$PACKAGE_REQUIRED" = "yes" ]; then
        test_result_record FAIL "libdmabufheap is required by this image, but no supported package database (dpkg-query, rpm, or opkg) is available"
    else
        log_info "No supported package database is available; optional libdmabufheap dependency metadata cannot be checked"
        test_result_record SKIP "Package metadata tools are unavailable and libdmabufheap is optional"
    fi
    test_result_finish
fi

if ! command -v awk >/dev/null 2>&1 || ! command -v grep >/dev/null 2>&1; then
    test_result_record FAIL "awk and grep are required to parse package dependency metadata"
    test_result_finish
fi

log_info "Starting $TEST_NAME"
log_info "Checking installed libdmabufheap package metadata with $PACKAGE_MANAGER"

case "$PACKAGE_MANAGER" in
    dpkg)
        dpkg-query -W -f="\${binary:Package}\t\${db:Status-Status}\n" \
            >"$PACKAGE_QUERY_RAW" 2>"$QUERY_ERROR_LOG"
        QUERY_STATUS=$?
        if [ "$QUERY_STATUS" -eq 0 ]; then
            awk -F '\t' 'tolower($2) == "installed" && tolower($1) ~ /^libdmabufheap/ { print $1 }' \
                "$PACKAGE_QUERY_RAW" >"$PACKAGE_LIST" 2>>"$QUERY_ERROR_LOG"
            QUERY_STATUS=$?
        fi
        ;;
    rpm)
        rpm -qa --qf '%{NAME}\n' >"$PACKAGE_QUERY_RAW" 2>"$QUERY_ERROR_LOG"
        QUERY_STATUS=$?
        if [ "$QUERY_STATUS" -eq 0 ]; then
            awk 'tolower($1) ~ /^libdmabufheap/ { print $1 }' \
                "$PACKAGE_QUERY_RAW" >"$PACKAGE_LIST" 2>>"$QUERY_ERROR_LOG"
            QUERY_STATUS=$?
        fi
        ;;
    opkg)
        opkg list-installed >"$PACKAGE_QUERY_RAW" 2>"$QUERY_ERROR_LOG"
        QUERY_STATUS=$?
        if [ "$QUERY_STATUS" -eq 0 ]; then
            awk 'tolower($1) ~ /^libdmabufheap/ { print $1 }' \
                "$PACKAGE_QUERY_RAW" >"$PACKAGE_LIST" 2>>"$QUERY_ERROR_LOG"
            QUERY_STATUS=$?
        fi
        ;;
esac

if [ "$QUERY_STATUS" -ne 0 ]; then
    log_file_with_label "LIBDMABUFHEAP-PACKAGE-QUERY" "$QUERY_ERROR_LOG"
    test_result_record FAIL "Could not enumerate installed packages (status=$QUERY_STATUS); dependency check is unresolved"
    test_result_finish
fi

if [ ! -s "$PACKAGE_LIST" ]; then
    log_info "No installed package with the libdmabufheap name prefix was found"
    if [ "$PACKAGE_REQUIRED" = "yes" ]; then
        test_result_record FAIL "libdmabufheap is required by this image but no matching installed package was found"
        test_result_finish
    fi
    test_result_record SKIP "libdmabufheap is not installed; its runtime dependency contract is not applicable"
    test_result_finish
fi

log_file_with_label "LIBDMABUFHEAP-PACKAGES" "$PACKAGE_LIST"

DEPENDENCY_FAILURE=0
while IFS= read -r package_name; do
    [ -n "$package_name" ] || continue

    : >"$DEPENDENCY_QUERY_RAW"
    : >"$QUERY_ERROR_LOG"
    case "$PACKAGE_MANAGER" in
        dpkg)
            dpkg-query -W -f="\${Pre-Depends}\n\${Depends}\n" "$package_name" \
                >"$DEPENDENCY_QUERY_RAW" 2>"$QUERY_ERROR_LOG"
            QUERY_STATUS=$?
            ;;
        rpm)
            rpm -q --requires "$package_name" \
                >"$DEPENDENCY_QUERY_RAW" 2>"$QUERY_ERROR_LOG"
            QUERY_STATUS=$?
            ;;
        opkg)
            opkg status "$package_name" \
                >"$DEPENDENCY_QUERY_RAW" 2>"$QUERY_ERROR_LOG"
            QUERY_STATUS=$?
            if [ "$QUERY_STATUS" -eq 0 ]; then
                awk -f "$SCRIPT_DIR/opkg_status_dependencies.awk" \
                    "$DEPENDENCY_QUERY_RAW" >"$SCRIPT_DIR/${TEST_NAME}.dependencies.current" 2>>"$QUERY_ERROR_LOG"
                QUERY_STATUS=$?
                if [ "$QUERY_STATUS" -eq 0 ]; then
                    mv "$SCRIPT_DIR/${TEST_NAME}.dependencies.current" "$DEPENDENCY_QUERY_RAW"
                    QUERY_STATUS=$?
                fi
            fi
            ;;
    esac

    if [ "$QUERY_STATUS" -ne 0 ]; then
        printf 'Package: %s\n' "$package_name" >>"$QUERY_ERROR_LOG"
        log_file_with_label "LIBDMABUFHEAP-DEPENDENCY-QUERY-ERROR" "$QUERY_ERROR_LOG"
        test_result_record FAIL "Could not query dependencies for $package_name (status=$QUERY_STATUS); dependency check is unresolved"
        test_result_finish
    fi

    {
        printf 'Package: %s\n' "$package_name"
        if [ -s "$DEPENDENCY_QUERY_RAW" ]; then
            cat "$DEPENDENCY_QUERY_RAW"
        else
            printf '(no runtime dependencies reported)\n'
        fi
        printf '\n'
    } >>"$DEPENDENCY_LOG"

    if grep -qiE '(^|[^[:alnum:]_.+-])libion([[:alnum:]_.+-]*)([^[:alnum:]_.+-]|$)' \
        "$DEPENDENCY_QUERY_RAW"; then
        DEPENDENCY_FAILURE=1
    fi
done <"$PACKAGE_LIST"

log_file_with_label "LIBDMABUFHEAP-DEPENDENCIES" "$DEPENDENCY_LOG"

if [ "$DEPENDENCY_FAILURE" -ne 0 ]; then
    test_result_record FAIL "An installed libdmabufheap package declares a libion runtime dependency"
    test_result_finish
fi

log_pass "$LAVA_CASE_ID: installed libdmabufheap package dependencies do not include libion"
test_result_record PASS "Installed libdmabufheap package dependencies do not include libion"
test_result_finish
exit 0
