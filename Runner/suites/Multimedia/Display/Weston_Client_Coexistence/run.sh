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

TESTNAME="Weston_Client_Coexistence"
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
SCENARIO="three-resources"
CLIENT_DIR=""

# usage
# List the focused coexistence variants and discovery overrides.
usage() {
    echo "Usage: $0 [--scenario NAME] [--duration SECONDS] [--socket PATH] [--client-dir PATH]"
    echo "Scenarios: three-resources, three-subsurfaces, nine-mixed, egl-damage,"
    echo "           egl-shm, egl-presentation, egl-calibrator-clickdot, egl-modes"
    echo "Duration: 5..300 seconds, default 30. Default scenario: three-resources."
    echo "The client directory overrides each selected binary without changing PATH."
}

# parse_args
# Validate the scenario and duration before preparing the runtime.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h)
                usage
                test_result_finish SKIP "Help requested"
                ;;
            --scenario|--duration|--socket|--client-dir)
                [ "$#" -ge 2 ] && [ -n "$2" ] || return 1
                case "$1" in
                    --scenario)
                        SCENARIO="$2"
                        ;;
                    --duration)
                        DURATION="$2"
                        ;;
                    --socket)
                        SOCKET="$2"
                        ;;
                    --client-dir)
                        CLIENT_DIR="$2"
                        ;;
                esac
                shift 2
                ;;
            *)
                return 1
                ;;
        esac
    done
    case "$SCENARIO" in
        three-resources|three-subsurfaces|nine-mixed|egl-damage|egl-shm|egl-presentation|egl-calibrator-clickdot|egl-modes)
            ;;
        *)
            return 1
            ;;
    esac
    case "$DURATION" in
        ''|*[!0-9]*|0*)
            return 1
            ;;
    esac
    [ "${#DURATION}" -le 3 ] && [ "$DURATION" -ge 5 ] && [ "$DURATION" -le 300 ]
}

# scenario_clients
# Print command, required evidence and optional single flag for this scenario.
# These are coexistence variants, not input simulation or calibration tests.
scenario_clients() {
    case "$SCENARIO" in
        three-resources)
            printf '%s\n' "weston-multi-resource normal" \
                "weston-multi-resource normal" "weston-multi-resource normal"
            ;;
        three-subsurfaces)
            printf '%s\n' "weston-subsurfaces subsurfaces" \
                "weston-subsurfaces subsurfaces" "weston-subsurfaces subsurfaces"
            ;;
        nine-mixed)
            repetition=0
            while [ "$repetition" -lt 3 ]; do
                printf '%s\n' "weston-resizor normal" \
                    "weston-presentation-shm presentation" "weston-scaler normal"
                repetition=$((repetition + 1))
            done
            ;;
        egl-damage)
            printf '%s\n' "weston-simple-egl normal" "weston-simple-damage damage"
            ;;
        egl-shm)
            printf '%s\n' "weston-simple-egl normal" "weston-simple-shm normal"
            ;;
        egl-presentation)
            printf '%s\n' "weston-simple-egl normal" "weston-presentation-shm presentation"
            ;;
        egl-calibrator-clickdot)
            printf '%s\n' "weston-simple-egl fullscreen -f" "weston-simple-egl normal" \
                "weston-calibrator normal" "weston-clickdot normal"
            ;;
        egl-modes)
            printf '%s\n' "weston-simple-egl fullscreen -f" \
                "weston-simple-egl normal" "weston-simple-egl opaque -o"
            ;;
    esac
}

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "Invalid arguments"
fi
# The file remains fixed for send-to-lava, each variant has a distinct result id.
test_result_init "${TESTNAME}_${SCENARIO}" "$RES_FILE" || exit 1
DISPLAY_CLIENT_RUN="$(test_create_run_directory "$PWD/weston-client-coexistence")" ||
    test_result_finish FAIL "Cannot create artifact directory"
scenario_clients >"$DISPLAY_CLIENT_RUN/selection"
mkdir -p "$DISPLAY_CLIENT_RUN/binaries" || test_result_finish FAIL "Cannot create binary inventory"
while read -r client_name client_mode client_flag; do
    if [ -f "$DISPLAY_CLIENT_RUN/binaries/$client_name" ]; then
        continue
    fi
    override=""
    if [ -n "$CLIENT_DIR" ]; then
        override="$CLIENT_DIR/$client_name"
    fi
    resolve_rc=0
    client_binary="$(display_client_resolve "$client_name" "$override")" || resolve_rc=$?
    case "$resolve_rc" in
        1)
            test_result_finish FAIL "Invalid executable override for $client_name"
            ;;
        2)
            test_result_finish SKIP "Complete $SCENARIO workload unavailable, missing $client_name"
            ;;
    esac
    printf '%s\n' "$client_binary" >"$DISPLAY_CLIENT_RUN/binaries/$client_name" ||
        test_result_finish FAIL "Cannot save executable identity"
done <"$DISPLAY_CLIENT_RUN/selection"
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
client_count=0
while read -r client_name client_mode client_flag; do
    client_count=$((client_count + 1))
    client_path="$DISPLAY_CLIENT_RUN/clients/$client_count"
    client_binary="$(cat "$DISPLAY_CLIENT_RUN/binaries/$client_name")"
    set -- "$client_binary"
    if [ -n "$client_flag" ]; then
        set -- "$@" "$client_flag"
    fi
    if ! display_client_start "$client_path" "$@"; then
        test_result_finish FAIL "$client_name failed to start"
    fi
    printf '%s\n' "$client_mode" >"$client_path/mode" ||
        test_result_finish FAIL "Cannot save client evidence mode"
done <"$DISPLAY_CLIENT_RUN/selection"
log_info "Observing $client_count concurrent clients for $DURATION seconds, scenario=$SCENARIO"
if ! display_clients_observe "$DISPLAY_CLIENT_RUN" "$DURATION"; then
    test_result_finish FAIL "$SCENARIO client/runtime observation failed"
fi
unsupported=0
for client_path in "$DISPLAY_CLIENT_RUN"/clients/*; do
    evidence_rc=0
    display_client_evidence "$client_path/client.log" "$(cat "$client_path/mode")" \
        >"$client_path/evidence.log" 2>&1 || evidence_rc=$?
    log_file_with_label "CLIENT-${client_path##*/}" "$client_path/evidence.log"
    case "$evidence_rc" in
        0)
            test_result_record PASS "Client ${client_path##*/} has configured buffer submission and required protocol evidence"
            ;;
        2)
            unsupported=1
            test_result_record SKIP "Client ${client_path##*/} requires an unadvertised compositor extension"
            ;;
        *)
            test_result_record FAIL "Client ${client_path##*/} lacks required evidence or reports a protocol error"
            ;;
    esac
done
if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
    test_result_finish FAIL "$SCENARIO client validation failed"
fi
if [ "$unsupported" -eq 1 ]; then
    test_result_finish SKIP "$SCENARIO was not fully validated, compositor extension unavailable"
fi
test_result_finish PASS "$client_count clients coexisted for $DURATION seconds with the same Weston"
