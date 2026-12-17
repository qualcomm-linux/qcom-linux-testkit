#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate that the modem remote processor booted through the remoteproc
# framework: every enabled modem node in the device tree (an *-mpss-pas or
# *-mss-pil compatible) must have a registered remote processor that is
# running with no crash since boot, and the modem firmware must have opened
# rpmsg channels on the GLINK or SMD edge the device tree describes. It does
# not stop, restart or crash the modem.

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

TESTNAME="Modem_Remoteproc_Boot_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

BOOT_TO=30
POLL_I=1
# Compatibles of the modem (MPSS) remoteproc bindings: the PAS driver and the
# self-authenticating MSS driver.
MODEM_COMPATIBLE='^qcom,([[:alnum:]_-]+-mpss-pas|[[:alnum:]_-]+-mss-pil|q6v5-pil)$'

usage() {
    cat <<EOF
Usage: $0 [--boot-to SECONDS] [--help]

Checks that each enabled modem remote processor is running without a crash
since boot and that the modem opened its IPC channels. It is read-only.

  --boot-to  Seconds to wait for the modem to run and open its channels,
             default $BOOT_TO
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --boot-to)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--boot-to needs a number of seconds"
            BOOT_TO=$2
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
case "$BOOT_TO" in
    ''|*[!0-9]*|0[0-9]*)
        test_result_finish FAIL "--boot-to must be whole decimal seconds without leading zeros, got '$BOOT_TO'"
        ;;
esac
if [ "${#BOOT_TO}" -gt 5 ] || [ "$BOOT_TO" -gt 86400 ]; then
    test_result_finish FAIL "--boot-to must not exceed 86400 seconds"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk cat cp date find grep readlink sed sleep sort tr wc; then
    test_result_finish SKIP "Image-provided utilities for modem boot validation are unavailable (awk cat cp date find grep readlink sed sleep sort tr wc)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

DT_ROOT=$(dt_runtime_root) ||
    test_result_finish SKIP "The runtime device tree is not exposed under /sys/firmware/devicetree or /proc/device-tree, so the modem description cannot be read"
if ! dt_compatible_node_status "$DT_ROOT" "$MODEM_COMPATIBLE" >"$OUT_DIR/modem_nodes.txt"; then
    test_result_finish SKIP "The device tree describes no modem remote processor (an *-mpss-pas or *-mss-pil node), this target has no modem"
fi
log_file_with_label MODEM-DT "$OUT_DIR/modem_nodes.txt"

boot_log="$OUT_DIR/boot.log"
if kernel_boot_log_capture "$boot_log"; then
    have_boot_log=1
else
    have_boot_log=0
    [ -s "$boot_log" ] || boot_log=""
    log_warn "The kernel log no longer reaches early boot, an offline modem is treated as a failed boot"
fi

enabled=0
disabled=""
not_started=""
while IFS='|' read -r node status; do
    [ -n "$node" ] || continue
    node_name=${node#"$DT_ROOT"}
    if [ "$status" != okay ]; then
        disabled="$disabled, $node_name (status \"$status\")"
        continue
    fi
    enabled=$((enabled + 1))
    compatible=$(dt_property_text "$node" compatible 2>/dev/null || true)

    if ! rp_path=$(remoteproc_for_dt_node "$node"); then
        why="no platform device was created for it"
        if pdev=$(find_platform_device_for_dt_node "$node"); then
            why="its platform device ${pdev##*/} is not bound to a driver"
            if [ -e "$pdev/driver" ]; then
                drv=$(readlink -f "$pdev/driver" 2>/dev/null) || drv=unknown
                why="its platform device ${pdev##*/} is bound to ${drv##*/}, which registered no remote processor"
            fi
            if [ -r /sys/kernel/debug/devices_deferred ] &&
               deferred=$(grep -F "${pdev##*/}" /sys/kernel/debug/devices_deferred 2>/dev/null); then
                why="$why, probe deferred: $deferred"
            fi
        fi
        test_result_record FAIL "Modem node $node_name ($compatible) is enabled but no remote processor is registered for it: $why"
        continue
    fi
    rp_id=${rp_path##*/}
    rp_name=$(cat "$rp_path/name" 2>/dev/null || printf '%s' unknown)
    rp_fw=$(cat "$rp_path/firmware" 2>/dev/null || printf '%s' unknown)
    rp_state=$(get_remoteproc_state "$rp_path") || rp_state=unknown
    label="$rp_id ($rp_name, $node_name)"
    log_info "$label: firmware=$rp_fw state=$rp_state"

    # Some modem drivers do not auto-boot the modem and leave starting it to
    # userspace. Starting it here would change the target state, so a modem
    # that nothing tried to start is reported rather than started.
    if [ "$rp_state" = offline ] && [ "$have_boot_log" -eq 1 ] &&
       ! remoteproc_boot_attempted "$OUT_DIR/boot.log" "$rp_id"; then
        log_info "$label is offline and the kernel log shows no attempt to boot it since boot"
        not_started="$not_started, $label with firmware $rp_fw"
        continue
    fi

    if ! wait_remoteproc_boot_ready "$rp_path" "$BOOT_TO" "$POLL_I" "$OUT_DIR/$rp_id/boot" "$rp_state"; then
        last=$(grep '^final=' "$OUT_DIR/$rp_id/boot/readiness.log" 2>/dev/null | tail -n 1)
        test_result_record FAIL "Modem $label with firmware $rp_fw is not running cleanly within ${BOOT_TO}s: ${last:-no readiness record}, see $OUT_DIR/$rp_id/boot"
        remoteproc_log_failure_evidence "$rp_path" "$OUT_DIR/$rp_id" "$boot_log"
        continue
    fi
    test_result_record PASS "Modem $label booted firmware $rp_fw through remoteproc and is running with no crash since boot"

    edge_kind=""
    for kind in glink-edge smd-edge; do
        if [ -d "$node/$kind" ] && dt_node_enabled "$node/$kind"; then
            edge_kind=$kind
            break
        fi
    done
    if [ -z "$edge_kind" ]; then
        log_info "$label: the device tree describes no enabled glink-edge or smd-edge, IPC channels are not checked"
        continue
    fi
    # The modem opens its channels shortly after it reports ready.
    waited=0
    while :; do
        edge=$(remoteproc_ipc_edge_channels "$rp_path" "$OUT_DIR/$rp_id/channels.txt")
        rc=$?
        [ "$rc" -eq 0 ] && break
        [ "$rc" -eq 3 ] && break
        [ "$waited" -ge "$BOOT_TO" ] && break
        sleep "$POLL_I"
        waited=$((waited + POLL_I))
    done
    case "$rc" in
        0)
            channels=$(awk '{ print $2 }' "$OUT_DIR/$rp_id/channels.txt" | sort | tr '\n' ' ' | sed 's/ $//')
            count=$(wc -l <"$OUT_DIR/$rp_id/channels.txt" | tr -d ' ')
            test_result_record PASS "Modem $label opened $count rpmsg channels on $edge: $channels"
            ;;
        1)
            test_result_record FAIL "Modem $label is running but its $edge_kind from the device tree is not registered under $rp_path, so the modem IPC transport did not start"
            remoteproc_log_failure_evidence "$rp_path" "$OUT_DIR/$rp_id" "$boot_log"
            ;;
        2)
            test_result_record FAIL "Modem $label is running but opened no rpmsg channel on $edge within ${BOOT_TO}s, so the modem firmware did not bring up IPC"
            remoteproc_log_failure_evidence "$rp_path" "$OUT_DIR/$rp_id" "$boot_log"
            ;;
        *)
            test_result_record FAIL "Cannot record the modem channels of $label under $OUT_DIR"
            ;;
    esac
done <"$OUT_DIR/modem_nodes.txt"

if [ "$enabled" -eq 0 ]; then
    test_result_finish SKIP "The device tree describes a modem remote processor but does not enable it: ${disabled#, }"
fi
[ -z "$disabled" ] || log_info "Modem nodes not enabled, not checked: ${disabled#, }"
if [ -n "$not_started" ]; then
    if [ "$TEST_RESULT_PASS_COUNT" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
        test_result_finish SKIP "The modem is offline and was never started since boot, its driver does not auto-boot it and nothing in userspace started it: ${not_started#, }"
    fi
    log_info "Modems never started since boot, not checked: ${not_started#, }"
fi
test_result_finish
