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
TESTNAME="libvirt_presence"
LAVA_CASE_ID="$TESTNAME"
RES_FILE="$INVOCATION_CWD/${TESTNAME}.res"
test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1

trap 'runner_finalize_interrupted_test 129' HUP
trap 'runner_finalize_interrupted_test 130' INT
trap 'runner_finalize_interrupted_test 143' TERM

RUN_DIR="$(test_create_run_directory "$INVOCATION_CWD/results/$TESTNAME")" || {
    test_result_record FAIL "Could not create a unique diagnostics directory under $INVOCATION_CWD/results"
    test_result_finish
}

usage() {
    printf 'Usage: %s [--require-libvirt true|false]\n' "$0"
}

parse_args() {
    REQUIRE_LIBVIRT=false
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --require-libvirt)
                [ "$#" -ge 2 ] || return 2
                REQUIRE_LIBVIRT="$2"
                shift 2
                ;;
            --require-libvirt=*)
                REQUIRE_LIBVIRT="${1#*=}"
                shift
                ;;
            -h|--help)
                usage
                return 1
                ;;
            *)
                usage >&2
                log_error "Unknown option: $1"
                return 2
                ;;
        esac
    done
    case "$REQUIRE_LIBVIRT" in
        true|TRUE|yes|YES|1) REQUIRE_LIBVIRT=true ;;
        false|FALSE|no|NO|0) REQUIRE_LIBVIRT=false ;;
        *) log_error "--require-libvirt must be true or false"; return 2 ;;
    esac
}

parse_args "$@"
parse_status=$?
if [ "$parse_status" -ne 0 ]; then
    if [ "$parse_status" -eq 1 ]; then
        test_result_record SKIP "Help requested; no device check was run"
    else
        test_result_record FAIL "Invalid command-line arguments"
    fi
    test_result_finish
fi




log_info "Starting $TESTNAME"
log_info "Checking for the virsh libvirt client in PATH"

VIRSH_COMMAND=$(command -v virsh)
if [ -z "$VIRSH_COMMAND" ] && pkg_check_dependencies_recover_enabled; then
    log_info "Attempting package-provider recovery for virsh"
    pkg_ensure_command virsh || true
    VIRSH_COMMAND=$(command -v virsh)
fi

if [ -z "$VIRSH_COMMAND" ]; then
    if [ "$REQUIRE_LIBVIRT" = true ]; then
        test_result_record FAIL "virsh is unavailable in PATH; libvirt is required on this DUT"
        test_result_finish
    fi

    test_result_record SKIP "virsh is unavailable in PATH; set REQUIRE_LIBVIRT=true when libvirt is required"
    test_result_finish
fi

VIRSH_OUTPUT="$RUN_DIR/${TESTNAME}.virsh-version.log"
if ! : > "$VIRSH_OUTPUT"; then
    test_result_record FAIL "Could not create output file: $VIRSH_OUTPUT"
    test_result_finish
fi

BOUNDED_TIMEOUT_EXPIRED=0
run_with_bounded_timeout 5 "$VIRSH_COMMAND" --version > "$VIRSH_OUTPUT" 2>&1
VIRSH_STATUS=$?
log_file_with_label "VIRSH-VERSION" "$VIRSH_OUTPUT"
if [ "${BOUNDED_TIMEOUT_EXPIRED:-0}" -eq 1 ]; then
    test_result_record FAIL "virsh --version exceeded its 5-second deadline"
    test_result_finish
fi
if [ "$VIRSH_STATUS" -ne 0 ]; then
    test_result_record FAIL "virsh --version failed with status $VIRSH_STATUS"
    test_result_finish
fi

test_result_record PASS "virsh is executable and reports its libvirt client version"
test_result_finish
