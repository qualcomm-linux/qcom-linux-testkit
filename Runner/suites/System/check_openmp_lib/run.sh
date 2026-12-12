#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1
INVOCATION_CWD="$PWD"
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
    echo "[ERROR] Could not find init_env, starting at $SCRIPT_DIR" >&2
    exit 1
fi

if [ "${__INIT_ENV_LOADED:-}" != "1" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV" || {
        echo "[ERROR] Could not load init_env: $INIT_ENV" >&2
        exit 1
    }
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh" || {
    echo "[ERROR] Could not load functestlib.sh" >&2
    exit 1
}
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh" || { log_error "Could not load lib_pkg_provider.sh"; exit 1; }
TESTNAME="check_openmp_lib"
LAVA_CASE_ID="$TESTNAME"
RES_FILE="$INVOCATION_CWD/${TESTNAME}.res"
test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1

trap 'runner_finalize_interrupted_test 129' HUP
trap 'runner_finalize_interrupted_test 130' INT
trap 'runner_finalize_interrupted_test 143' TERM




log_info "Starting $TESTNAME"
log_info "Resolving the OpenMP runtime library libgomp.so.1"

resolve_openmp_library() {
    RUNTIME_LIBRARY=""
    if command -v ldconfig >/dev/null 2>&1; then
        cache_paths="$(ldconfig -p 2>/dev/null | awk '$1 == "libgomp.so.1" { print $NF }')"
        for cache_path in $cache_paths; do
            if [ -r "$cache_path" ]; then
                if [ -f "$cache_path" ]; then
                    RUNTIME_LIBRARY="$cache_path"
                    return 0
                fi
            fi
        done
    fi

    machine="$(uname -m 2>/dev/null || printf '%s' unknown)"
    case "$machine" in
        aarch64|arm64) multiarch="/usr/lib/aarch64-linux-gnu /lib/aarch64-linux-gnu" ;;
        x86_64|amd64) multiarch="/usr/lib/x86_64-linux-gnu /lib/x86_64-linux-gnu" ;;
        armv7*|armv6*) multiarch="/usr/lib/arm-linux-gnueabihf /lib/arm-linux-gnueabihf" ;;
        *) multiarch="" ;;
    esac

    for library_root in /usr/lib /usr/lib64 /usr/local/lib /usr/local/lib64 \
        /lib /lib64 /opt/qcom/lib $multiarch; do
        [ -n "$library_root" ] || continue
        for library_path in "$library_root/libgomp.so.1" "$library_root"/*/libgomp.so.1; do
            if [ -r "$library_path" ]; then
                if [ -f "$library_path" ]; then
                    RUNTIME_LIBRARY="$library_path"
                    return 0
                fi
            fi
        done
    done
    return 1
}

if ! resolve_openmp_library; then
    if pkg_check_dependencies_recover_enabled; then
        log_info "Attempting package-provider recovery for the OpenMP runtime"
        pkg_ensure_package_set openmp-runtime || true
        resolve_openmp_library || true
    fi
fi

if [ -z "$RUNTIME_LIBRARY" ]; then
    test_result_record FAIL "No usable libgomp.so.1 runtime library was found"
    test_result_finish
fi

log_info "Selected OpenMP runtime library: $RUNTIME_LIBRARY"

log_info "Completed $TESTNAME"
test_result_record PASS "OpenMP runtime library is available at $RUNTIME_LIBRARY"
test_result_finish
