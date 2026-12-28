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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_display.sh"

TESTNAME="Weston_Fullscreen_Request"
RES_FILE="$PWD/$TESTNAME.res"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
DISPLAY_CLIENT_RUN=""
# Read by test_result_finalize in functestlib.sh.
# shellcheck disable=SC2034
TEST_RESULT_CLEANUP=display_client_test_cleanup
trap 'display_client_test_exit "$?"' 0
trap 'display_client_test_exit 129' HUP
trap 'display_client_test_exit 130' INT
trap 'display_client_test_exit 143' TERM
DURATION=30
SOCKET=""
BINARY=""

# usage
# Explain the fullscreen-request and buffer-submission contract.
usage() {
    echo "Usage: $0 [--duration SECONDS] [--socket PATH] [--binary PATH]"
    echo "Request fullscreen with weston-fullscreen -f and validate its configured buffer commit."
    echo "Duration: 5..300 seconds, default 30. Reuses an existing Weston."
}

# parse_args
# Validate CLI values before starting any client or installing dependencies.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h)
                usage
                test_result_finish SKIP "Help requested"
                ;;
            --duration|--socket|--binary)
                [ "$#" -ge 2 ] && [ -n "$2" ] || return 1
                case "$1" in
                    --duration)
                        DURATION="$2"
                        ;;
                    --socket)
                        SOCKET="$2"
                        ;;
                    --binary)
                        BINARY="$2"
                        ;;
                esac
                shift 2
                ;;
            *)
                return 1
                ;;
        esac
    done
    case "$DURATION" in
        ''|*[!0-9]*|0*)
            return 1
            ;;
    esac
    [ "${#DURATION}" -le 3 ] && [ "$DURATION" -ge 5 ] && [ "$DURATION" -le 300 ]
}

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "Invalid arguments"
fi
DISPLAY_CLIENT_RUN="$(test_create_run_directory "$PWD/weston-fullscreen-request")" ||
    test_result_finish FAIL "Cannot create artifact directory"
resolve_rc=0
CLIENT="$(display_client_resolve weston-fullscreen "$BINARY")" || resolve_rc=$?
case "$resolve_rc" in
    1)
        test_result_finish FAIL "Invalid weston-fullscreen executable override"
        ;;
    2)
        test_result_finish SKIP "weston-fullscreen is not available under the current dependency policy"
        ;;
esac
runtime_rc=0
display_observe_weston "$DISPLAY_CLIENT_RUN/runtime" "$SOCKET" || runtime_rc=$?
case "$runtime_rc" in
    1)
        test_result_finish FAIL "Cannot save compositor identity"
        ;;
    2)
        test_result_finish SKIP "No identifiable existing Weston listener, select --socket or allow reading its /proc identity"
        ;;
esac
scan_dmesg_errors "$DISPLAY_CLIENT_RUN/kernel-before" 'drm|msm|dpu|adreno|gpu|kgsl' || true
if ! display_client_start "$DISPLAY_CLIENT_RUN/clients/1" "$CLIENT" -f; then
    test_result_finish FAIL "weston-fullscreen failed to start"
fi
if ! display_clients_observe "$DISPLAY_CLIENT_RUN" "$DURATION"; then
    test_result_finish FAIL "Fullscreen client/runtime observation failed"
fi
if display_client_evidence "$DISPLAY_CLIENT_RUN/clients/1/client.log" fullscreen \
    >"$DISPLAY_CLIENT_RUN/evidence.log" 2>&1; then
    log_file_with_label "FULLSCREEN" "$DISPLAY_CLIENT_RUN/evidence.log"
    test_result_record PASS "Fullscreen request, acknowledged configure and buffer submission, alive for $DURATION seconds"
else
    log_file_with_label "FULLSCREEN" "$DISPLAY_CLIENT_RUN/evidence.log"
    test_result_record FAIL "Missing fullscreen-request/buffer evidence or client protocol error"
fi
test_result_finish
