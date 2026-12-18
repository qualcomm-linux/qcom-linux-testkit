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
. "$TOOLS/lib_kvm.sh" || { log_error "Could not load lib_kvm.sh"; exit 1; }
TESTNAME="kvm_device_check"
LAVA_CASE_ID="$TESTNAME"
RES_FILE="$INVOCATION_CWD/${TESTNAME}.res"
test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1

trap 'runner_finalize_interrupted_test 129' HUP
trap 'runner_finalize_interrupted_test 130' INT
trap 'runner_finalize_interrupted_test 143' TERM

usage() {
    printf 'Usage: %s [--require-kvm true|false]\n' "$0"
}

parse_args() {
    REQUIRE_KVM=false
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --require-kvm)
                [ "$#" -ge 2 ] || return 2
                REQUIRE_KVM="$2"
                shift 2
                ;;
            --require-kvm=*)
                REQUIRE_KVM="${1#*=}"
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
    case "$REQUIRE_KVM" in
        true|TRUE|yes|YES|1) REQUIRE_KVM=true ;;
        false|FALSE|no|NO|0) REQUIRE_KVM=false ;;
        *) log_error "--require-kvm must be true or false"; return 2 ;;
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




kvm_check_device_node_presence
KVM_NODE_STATUS=$?
if [ "$KVM_NODE_STATUS" -eq 2 ]; then
    if [ "$REQUIRE_KVM" = true ]; then
        test_result_record FAIL "/dev/kvm does not exist; KVM is required but not exposed on this DUT"
        test_result_finish
    fi

    test_result_record SKIP "/dev/kvm is not exposed on this DUT; set REQUIRE_KVM=true when KVM is required"
    test_result_finish
fi

if [ "$KVM_NODE_STATUS" -ne 0 ]; then
    test_result_record FAIL "/dev/kvm exists but is not a character device"
    test_result_finish
fi

test_result_record PASS "/dev/kvm is present as a character device"
test_result_finish
