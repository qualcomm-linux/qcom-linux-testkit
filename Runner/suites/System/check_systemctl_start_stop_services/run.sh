#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TEST_NAME="adsprpcd_service"
LAVA_CASE_ID="adsprpcd_service"
SERVICE_NAME="adsprpcd.service"
RES_FILE="$SCRIPT_DIR/${TEST_NAME}.res"
# Clear any prior result before initialization can exit this runner.
: >"$RES_FILE" || exit 1
COMMAND_LOG="$SCRIPT_DIR/${TEST_NAME}.command.log"
COMMAND_TIMEOUT=30
STATE_PREFIX="$SCRIPT_DIR/${TEST_NAME}.state"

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
SERVICE_RESTORE_REQUIRED=0

read_service_unit() {
    service_output_prefix="$1"
    shift
    systemd_unit_read_properties "$service_output_prefix" 5 \
        "Id,ActiveState,SubState,Result,Job,LoadState" "$@"
}

# Return success when a space-separated compatible list contains an exact
# compatible token.
dt_compatible_has_token() {
    fct_compat="$1"
    fct_token="$2"
    case " $fct_compat " in
        *" $fct_token "*) return 0 ;;
        *) return 1 ;;
    esac
}

# Find the FastRPC channel node associated with a compute-cb node. On common
# Qualcomm DTs, the domain label is on the parent fastrpc node, not on each
# compute-cb child.
find_fastrpc_channel_node() {
    fcn_node="$1"
    fcn_root="$2"

    while [ "$fcn_node" != "$fcn_root" ] && [ "$fcn_node" != "/" ]; do
        fcn_compatible=$(dt_property_text "$fcn_node" compatible 2>/dev/null || true)
        fcn_name=${fcn_node##*/}
        if [ "$fcn_name" = fastrpc ] ||
           dt_compatible_has_token "$fcn_compatible" qcom,fastrpc; then
            printf '%s\n' "$fcn_node"
            return 0
        fi
        fcn_node=${fcn_node%/*}
        [ -n "$fcn_node" ] || fcn_node="/"
    done

    return 1
}

# Confirm the runtime DT describes an enabled ADSP FastRPC channel. Return 0
# when ADSP is applicable, 1 when a complete readable DT confirms it is not,
# and 2 when the available evidence is incomplete or inconsistent.
discover_adsp_channel() {
    ADSP_DT_CHANNELS="$STATE_PREFIX.dt.fastrpc_channels"
    ADSP_DT_NODES="$STATE_PREFIX.dt.fastrpc_nodes"
    ads_inventory="$STATE_PREFIX.dt.compatible_files"
    ads_scan_errors="$STATE_PREFIX.dt.scan_errors"
    ads_helper_nodes="$STATE_PREFIX.dt.fastrpc_helper_nodes"
    : >"$ADSP_DT_CHANNELS"
    : >"$ADSP_DT_NODES"
    : >"$STATE_PREFIX.dt.fastrpc_seen_channels"
    : >"$ads_scan_errors"

    ads_dt_root=$(dt_runtime_root) || {
        log_fail "Runtime device tree is unavailable; ADSP applicability is unresolved"
        return 2
    }
    ads_root_compatible=$(dt_property_text "$ads_dt_root" compatible 2>/dev/null) || {
        log_fail "Runtime device tree root is unreadable ($ads_dt_root); ADSP applicability is unresolved"
        return 2
    }
    [ -n "$ads_root_compatible" ] || {
        log_fail "Runtime device tree root has an empty compatible property; ADSP applicability is unresolved"
        return 2
    }

    if ! find "$ads_dt_root" -type f -name compatible -print \
        >"$ads_inventory" 2>"$ads_scan_errors"; then
        log_file_with_label DEVICE-TREE-SCAN "$ads_scan_errors" 40
        log_fail "Could not scan the runtime device tree completely; ADSP applicability is unresolved"
        return 2
    fi
    if [ -s "$ads_scan_errors" ] || [ ! -s "$ads_inventory" ]; then
        [ ! -s "$ads_scan_errors" ] || log_file_with_label DEVICE-TREE-SCAN "$ads_scan_errors" 40
        log_fail "Runtime device-tree compatible inventory is incomplete; ADSP applicability is unresolved"
        return 2
    fi
    while IFS= read -r ads_compatible_file; do
        if [ ! -r "$ads_compatible_file" ]; then
            log_fail "Cannot read compatible property at ${ads_compatible_file%/compatible}; ADSP applicability is unresolved"
            return 2
        fi
    done <"$ads_inventory"

    # Ignore a possibly stale index inherited from another test. The shared
    # helper then scans the current runtime tree and filters disabled nodes.
    ads_saved_index_present=${DT_COMPATIBLE_INDEX+x}
    ads_saved_index=${DT_COMPATIBLE_INDEX:-}
    unset DT_COMPATIBLE_INDEX
    dt_list_compatible_nodes 'fastrpc' fixed >"$ads_helper_nodes"
    ads_helper_status=$?
    if [ "$ads_saved_index_present" = x ]; then
        DT_COMPATIBLE_INDEX="$ads_saved_index"
    fi
    if [ "$ads_helper_status" -gt 1 ]; then
        log_fail "Shared DT FastRPC node discovery failed (status=$ads_helper_status); ADSP applicability is unresolved"
        return 2
    fi

    ads_channel_count=0
    ads_adsp_channel_count=0
    while IFS= read -r ads_node; do
        [ -n "$ads_node" ] || continue
        ads_node_real=$(readlink -f "$ads_node" 2>/dev/null) || {
            log_fail "Cannot resolve enabled FastRPC DT node $ads_node; ADSP applicability is unresolved"
            return 2
        }
        case "$ads_node_real" in
            "$ads_dt_root"/*)
                ;;
            *)
                log_fail "Shared DT helper returned a FastRPC node outside the selected runtime tree: $ads_node_real"
                return 2
                ;;
        esac
        if ! grep -Fxq "$ads_node_real/compatible" "$ads_inventory"; then
            log_fail "FastRPC node from shared helper is absent from the complete DT inventory: $ads_node_real"
            return 2
        fi
        if ! dt_node_enabled "$ads_node_real"; then
            log_fail "Shared DT helper returned a disabled FastRPC node: $ads_node_real"
            return 2
        fi
        ads_compatible=$(dt_property_text "$ads_node_real" compatible 2>/dev/null) || {
            log_fail "Cannot read compatible property at $ads_node_real; ADSP applicability is unresolved"
            return 2
        }

        ads_channel_node=$(find_fastrpc_channel_node "$ads_node_real" "$ads_dt_root") || {
            printf 'candidate=%s|compatible=%s|channel=unresolved|domain=unresolved\n' \
                "$ads_node_real" "$ads_compatible" >>"$ADSP_DT_NODES"
            log_info "[ADSP-DT] candidate=$ads_node_real compatible=$ads_compatible channel=unresolved"
            log_fail "Could not associate enabled FastRPC node $ads_node_real with a channel node; ADSP applicability is unresolved"
            return 2
        }
        ads_channel_node=$(readlink -f "$ads_channel_node" 2>/dev/null) || {
            log_fail "Cannot resolve FastRPC channel node for $ads_node_real; ADSP applicability is unresolved"
            return 2
        }
        case "$ads_channel_node" in
            "$ads_dt_root"/*)
                ;;
            *)
                log_fail "FastRPC channel node is outside the selected runtime tree: $ads_channel_node"
                return 2
                ;;
        esac
        if ! dt_node_enabled "$ads_channel_node"; then
            log_fail "FastRPC channel node is disabled or unreadable: $ads_channel_node"
            return 2
        fi

        if grep -Fxq "$ads_channel_node" "$STATE_PREFIX.dt.fastrpc_seen_channels" 2>/dev/null; then
            ads_seen_label=$(awk -F '|' -v node="$ads_channel_node" '$1 == node { print $3; exit }' "$ADSP_DT_CHANNELS")
            printf 'candidate=%s|compatible=%s|channel=%s|domain=%s\n' \
                "$ads_node_real" "$ads_compatible" "$ads_channel_node" "$ads_seen_label" >>"$ADSP_DT_NODES"
            continue
        fi

        ads_channel_compatible=$(dt_property_text "$ads_channel_node" compatible 2>/dev/null || true)
        ads_label=$(dt_property_text "$ads_channel_node" label 2>/dev/null) || ads_label=""
        if [ -z "$ads_label" ]; then
            printf '%s|%s|unresolved|enabled\n' \
                "$ads_channel_node" "${ads_channel_compatible:-unreadable}" >>"$ADSP_DT_CHANNELS"
            printf '%s\n' "$ads_channel_node" >>"$STATE_PREFIX.dt.fastrpc_seen_channels"
            printf 'candidate=%s|compatible=%s|channel=%s|domain=unresolved\n' \
                "$ads_node_real" "$ads_compatible" "$ads_channel_node" >>"$ADSP_DT_NODES"
            log_info "[ADSP-DT] candidate=$ads_node_real compatible=$ads_compatible channel=$ads_channel_node channel_compatible=${ads_channel_compatible:-unreadable} enabled=yes label=unreadable"
            log_fail "FastRPC channel label is unreadable at $ads_channel_node; ADSP applicability is unresolved"
            return 2
        fi

        ads_channel_count=$((ads_channel_count + 1))
        printf '%s|%s|%s|enabled\n' \
            "$ads_channel_node" "${ads_channel_compatible:-unreadable}" "$ads_label" >>"$ADSP_DT_CHANNELS"
        printf '%s\n' "$ads_channel_node" >>"$STATE_PREFIX.dt.fastrpc_seen_channels"
        printf 'candidate=%s|compatible=%s|channel=%s|domain=%s\n' \
            "$ads_node_real" "$ads_compatible" "$ads_channel_node" "$ads_label" >>"$ADSP_DT_NODES"
        log_info "[ADSP-DT] candidate=$ads_node_real compatible=$ads_compatible channel=$ads_channel_node channel_compatible=${ads_channel_compatible:-unreadable} enabled=yes label=$ads_label"
        if [ "$ads_label" = adsp ]; then
            ads_adsp_channel_count=$((ads_adsp_channel_count + 1))
        fi
    done <"$ads_helper_nodes"

    if [ "$ads_helper_status" -eq 0 ] && [ "$ads_channel_count" -eq 0 ]; then
        log_fail "Shared DT FastRPC discovery returned success without any nodes; ADSP applicability is unresolved"
        return 2
    fi
    if [ "$ads_helper_status" -eq 1 ] && [ "$ads_channel_count" -gt 0 ]; then
        log_fail "Shared DT FastRPC discovery returned no-match with nodes present; ADSP applicability is unresolved"
        return 2
    fi

    log_info "[ADSP-DT] root=$ads_dt_root root_compatible=$ads_root_compatible enabled_fastrpc_channels=$ads_channel_count enabled_adsp_channels=$ads_adsp_channel_count"
    [ "$ads_adsp_channel_count" -gt 0 ]
}

capture_service_conditions() {
    conditions_file="$STATE_PREFIX.unit.conditions.raw"
    BOUNDED_TIMEOUT_EXPIRED=0
    run_with_bounded_timeout 5 systemctl show --no-pager \
        --property=Conditions --property=ConditionResult "$SERVICE_NAME" \
        >"$conditions_file" 2>&1
    conditions_status=$?
    if [ "$conditions_status" -eq 0 ]; then
        log_file_with_label SYSTEMD-UNIT-CONDITIONS "$conditions_file" 40
    else
        log_warn "Could not read $SERVICE_NAME systemd condition details (status=$conditions_status, timeout=${BOUNDED_TIMEOUT_EXPIRED:-0})"
        [ ! -s "$conditions_file" ] || log_file_with_label SYSTEMD-UNIT-CONDITIONS "$conditions_file" 40
    fi
}

capture_service_applicability_snapshot() {
    capture_service_conditions
    log_adsp_device_correlation

    snapshot_file="$STATE_PREFIX.applicability_unit.raw"
    BOUNDED_TIMEOUT_EXPIRED=0
    run_with_bounded_timeout 5 systemctl show --all --no-pager \
        --property=Id,LoadState,ActiveState,SubState,Result,Job "$SERVICE_NAME" \
        >"$snapshot_file" 2>&1
    snapshot_status=$?
    log_info "[SYSTEMD-UNIT-DIAGNOSTIC] applicability snapshot rc=$snapshot_status timeout=${BOUNDED_TIMEOUT_EXPIRED:-0}"
    [ ! -s "$snapshot_file" ] || log_file_with_label SYSTEMD-UNIT-STATE "$snapshot_file" 40
}

write_adsp_device_inventory() {
    device_inventory_file="$STATE_PREFIX.adsp_devices"
    ADSP_DEVICE_COUNT=0
    : >"$device_inventory_file"
    for adsp_device in /dev/fastrpc-adsp /dev/fastrpc-adsp-secure; do
        if [ -c "$adsp_device" ]; then
            ADSP_DEVICE_COUNT=$((ADSP_DEVICE_COUNT + 1))
            adsp_device_target=$(readlink -f "$adsp_device" 2>/dev/null || true)
            printf '%s|present-character-device|%s\n' "$adsp_device" "${adsp_device_target:-unknown}" >>"$device_inventory_file"
        elif [ -e "$adsp_device" ]; then
            printf '%s|present-not-character-device|unresolved\n' "$adsp_device" >>"$device_inventory_file"
        else
            printf '%s|missing|unresolved\n' "$adsp_device" >>"$device_inventory_file"
        fi
    done
}

log_adsp_device_correlation() {
    write_adsp_device_inventory
    log_file_with_label ADSP-DEVICE-NODES "$STATE_PREFIX.adsp_devices" 20

    if [ -s "${ADSP_DT_CHANNELS:-}" ]; then
        while IFS='|' read -r channel_path channel_compatible channel_label channel_enabled; do
            [ -n "$channel_path" ] || continue
            if [ "$channel_label" = unresolved ]; then
                log_info "[FASTRPC-UNIT-CORRELATION] channel=$channel_path compatible=${channel_compatible:-unreadable} enabled=${channel_enabled:-unknown} domain=unresolved expected_devices=unresolved; see ADSP device inventory and systemd conditions"
                continue
            fi
            for channel_device in "/dev/fastrpc-${channel_label}" "/dev/fastrpc-${channel_label}-secure"; do
                if [ -c "$channel_device" ]; then
                    channel_device_state=present-character-device
                elif [ -e "$channel_device" ]; then
                    channel_device_state=present-not-character-device
                else
                    channel_device_state=missing
                fi
                if grep -F "$channel_device" "$STATE_PREFIX.unit.conditions.raw" >/dev/null 2>&1; then
                    channel_condition_match=referenced
                else
                    channel_condition_match=not-referenced
                fi
                log_info "[FASTRPC-UNIT-CORRELATION] channel=$channel_path compatible=${channel_compatible:-unreadable} enabled=${channel_enabled:-unknown} domain=$channel_label device=$channel_device device_state=$channel_device_state unit_condition_reference=$channel_condition_match"
            done
        done <"$ADSP_DT_CHANNELS"
    fi

    for adsp_device in /dev/fastrpc-adsp /dev/fastrpc-adsp-secure; do
        if grep -F "$adsp_device" "$STATE_PREFIX.unit.conditions.raw" >/dev/null 2>&1; then
            adsp_condition_match=reported
        else
            adsp_condition_match=not-reported
        fi
        if [ -c "$adsp_device" ]; then
            adsp_device_state=present-character-device
        elif [ -e "$adsp_device" ]; then
            adsp_device_state=present-not-character-device
        else
            adsp_device_state=missing
        fi
        log_info "[ADSP-UNIT-CORRELATION] device=$adsp_device device_state=$adsp_device_state unit_condition_reference=$adsp_condition_match"
    done
}

capture_service_diagnostics() {
    capture_service_applicability_snapshot

    status_file="$STATE_PREFIX.unit.status.raw"
    BOUNDED_TIMEOUT_EXPIRED=0
    run_with_bounded_timeout 5 systemctl --no-pager --full status "$SERVICE_NAME" \
        >"$status_file" 2>&1
    status_command_rc=$?
    log_info "[SYSTEMD-UNIT-DIAGNOSTIC] status command rc=$status_command_rc timeout=${BOUNDED_TIMEOUT_EXPIRED:-0}"
    [ ! -s "$status_file" ] || log_file_with_label SYSTEMD-UNIT-STATUS "$status_file" 60

    journal_file="$STATE_PREFIX.unit.journal.raw"
    if command -v journalctl >/dev/null 2>&1; then
        BOUNDED_TIMEOUT_EXPIRED=0
        run_with_bounded_timeout 5 journalctl --no-pager -b -u "$SERVICE_NAME" -n 50 \
            >"$journal_file" 2>&1
        journal_rc=$?
        log_info "[SYSTEMD-UNIT-DIAGNOSTIC] journal command rc=$journal_rc timeout=${BOUNDED_TIMEOUT_EXPIRED:-0}"
        [ ! -s "$journal_file" ] || log_file_with_label SYSTEMD-UNIT-JOURNAL "$journal_file" 60
    else
        log_warn "journalctl is unavailable; service journal diagnostics cannot be collected"
    fi

    kernel_output_dir="$SCRIPT_DIR"
    kernel_module_regex='fastrpc|adsprpc|remoteproc.*adsp|adsp.*(firmware|probe)'
    scan_dmesg_errors "$kernel_output_dir" "$kernel_module_regex" '' || true

    kernel_snapshot="$kernel_output_dir/dmesg_snapshot.log"
    kernel_matches="$STATE_PREFIX.kernel.dsp.matches"
    kernel_display="$STATE_PREFIX.kernel.dsp.display"
    if [ "${DMESG_ACCESS_STATUS:-unavailable}" = available ]; then
        grep -Ei "$kernel_module_regex" "$kernel_snapshot" >"$kernel_matches" || true
        if [ -s "$kernel_matches" ]; then
            sed 's/<<</< < </g; s/>>>/> > >/g' "$kernel_matches" >"$kernel_display"
            log_file_with_label ADSP-KERNEL-DIAGNOSTIC "$kernel_display" 60
        else
            log_info "[ADSP-KERNEL-DIAGNOSTIC] no matching FastRPC/ADSP/remoteproc messages in retained kernel snapshot"
        fi
    else
        log_warn "Could not collect ADSP kernel diagnostics (status=${DMESG_ACCESS_STATUS:-unknown}, provider=${DMESG_ACCESS_PROVIDER:-unknown}, rc=${DMESG_ACCESS_RC:-unknown})"
        kernel_access_log="${DMESG_ACCESS_LOG:-$kernel_output_dir/dmesg_access.log}"
        [ ! -s "$kernel_access_log" ] || log_file_with_label DMESG-ACCESS "$kernel_access_log" 20
    fi

}

wait_for_adsp_service_ready() {
    readiness_started=$(get_monotonic_seconds)
    readiness_previous=""
    while :; do
        readiness_elapsed=$(( $(get_monotonic_seconds) - readiness_started ))
        readiness_remaining=$((COMMAND_TIMEOUT - readiness_elapsed))
        if [ "$readiness_remaining" -le 0 ]; then
            log_fail "Timed out waiting ${COMMAND_TIMEOUT}s for ADSP device nodes and $SERVICE_NAME active/running with no pending job"
            return 1
        fi
        if [ "$readiness_remaining" -lt 5 ]; then
            readiness_query_timeout=$readiness_remaining
        else
            readiness_query_timeout=5
        fi
        write_adsp_device_inventory
        if systemd_unit_read_properties "$STATE_PREFIX.readiness" "$readiness_query_timeout" \
            "Id,ActiveState,SubState,Result,Job,LoadState" "$SERVICE_NAME"; then
            readiness_state=$(cat "$STATE_PREFIX.readiness")
            if [ "$readiness_state" != "$readiness_previous" ]; then
                log_info "[ADSP-READINESS] state=$readiness_state devices=$ADSP_DEVICE_COUNT/2"
                readiness_previous="$readiness_state"
            fi
            readiness_active=$(systemd_unit_property_value "$STATE_PREFIX.readiness.raw" ActiveState 2>/dev/null || true)
            readiness_result=$(systemd_unit_property_value "$STATE_PREFIX.readiness.raw" Result 2>/dev/null || true)
            if [ "$readiness_active" = failed ] ||
               { [ -n "$readiness_result" ] && [ "$readiness_result" != success ]; }; then
                log_fail "$SERVICE_NAME reported ActiveState=${readiness_active:-unknown}, Result=${readiness_result:-unknown} during readiness"
                return 1
            fi
            if [ "$ADSP_DEVICE_COUNT" -gt 0 ] &&
               systemd_unit_rows_match_state "$STATE_PREFIX.readiness" active running "$SERVICE_NAME"; then
                log_file_with_label SYSTEMD-UNIT-STATE "$STATE_PREFIX.readiness.raw" 40
                log_adsp_device_correlation
                return 0
            fi
        else
            log_warn "Could not query $SERVICE_NAME while waiting for ADSP readiness (status=${SYSTEMD_UNIT_QUERY_STATUS:-unknown}, timeout=${SYSTEMD_UNIT_QUERY_TIMED_OUT:-unknown})"
        fi

        readiness_elapsed=$(( $(get_monotonic_seconds) - readiness_started ))
        if [ "$readiness_elapsed" -ge "$COMMAND_TIMEOUT" ]; then
            log_fail "Timed out waiting ${COMMAND_TIMEOUT}s for ADSP device nodes and $SERVICE_NAME active/running with no pending job"
            return 1
        fi
        sleep 1
    done
}

cleanup_service_state() {
    if ! bounded_timeout_cancel; then
        log_fail "Cannot safely restore $SERVICE_NAME because its command did not stop"
        return 1
    fi

    [ "${SERVICE_RESTORE_REQUIRED:-0}" -eq 1 ] || return 0

    if systemd_unit_restore_active "$STATE_PREFIX" "$COMMAND_TIMEOUT" \
        read_service_unit "$SERVICE_NAME"; then
        SERVICE_RESTORE_REQUIRED=0
        log_info "$SERVICE_NAME is active/running with no pending job after cleanup"
        return 0
    fi
    log_fail "Could not restore $SERVICE_NAME to active/running with no pending job"
    log_file_with_label SYSTEMD-UNIT-JOB "$STATE_PREFIX.current" 32
    return 1
}

handle_signal() {
    signal_name="$1"
    trap '' HUP INT TERM

    test_result_finish FAIL "Test interrupted by $signal_name"
}

trap 'handle_signal HUP' HUP
trap 'handle_signal INT' INT
trap 'handle_signal TERM' TERM

if ! command -v systemctl >/dev/null 2>&1; then
    test_result_record FAIL "systemctl command not found on the DUT"
    test_result_finish
fi

log_info "Starting $TEST_NAME"
log_info "Testing stop/start behavior for $SERVICE_NAME locally on the DUT"

discover_adsp_channel
adsp_applicability_status=$?
case "$adsp_applicability_status" in
    0)
        ;;
    1)
        log_info "[ADSP-APPLICABILITY] ADSP is optional and no enabled ADSP FastRPC channel is described by the complete runtime DT"
        log_file_with_label ADSP-DT-CHANNELS "$ADSP_DT_CHANNELS" 40
        log_file_with_label FASTRPC-DT-NODES "$ADSP_DT_NODES" 60
        capture_service_diagnostics
        test_result_finish SKIP "No enabled ADSP FastRPC channel is described by the runtime device tree"
        ;;
    *)
        log_file_with_label ADSP-DT-CHANNELS "$STATE_PREFIX.dt.fastrpc_channels" 40
        log_file_with_label FASTRPC-DT-NODES "$STATE_PREFIX.dt.fastrpc_nodes" 60
        capture_service_diagnostics
        test_result_record FAIL "Could not determine ADSP FastRPC applicability from complete runtime device-tree evidence"
        test_result_finish FAIL
        ;;
esac

log_info "[ADSP-APPLICABILITY] enabled ADSP FastRPC channel found; expected runtime endpoints=/dev/fastrpc-adsp,/dev/fastrpc-adsp-secure"
capture_service_conditions
log_adsp_device_correlation

if ! read_service_unit "$STATE_PREFIX.initial" "$SERVICE_NAME"; then
    log_file_with_label SYSTEMD-UNIT-QUERY "$STATE_PREFIX.initial.raw" 40
    capture_service_diagnostics
    test_result_record FAIL "Could not query the initial state of $SERVICE_NAME (status=${SYSTEMD_UNIT_QUERY_STATUS:-unknown}, timeout=${SYSTEMD_UNIT_QUERY_TIMED_OUT:-unknown})"
    test_result_finish
fi
log_file_with_label SYSTEMD-UNIT-STATE "$STATE_PREFIX.initial.raw" 40

INITIAL_LOAD_STATE=$(systemd_unit_property_value "$STATE_PREFIX.initial.raw" LoadState) || INITIAL_LOAD_STATE=""
if [ "$INITIAL_LOAD_STATE" != "loaded" ]; then
    log_file_with_label SYSTEMD-UNIT-STATE "$STATE_PREFIX.initial.raw" 40
    capture_service_diagnostics
    test_result_record FAIL "$SERVICE_NAME is not installed on the DUT (LoadState=${INITIAL_LOAD_STATE:-unknown})"
    test_result_finish
fi

if ! wait_for_adsp_service_ready; then
    log_file_with_label SYSTEMD-UNIT-STATE "$STATE_PREFIX.initial.raw" 40
    [ ! -s "$STATE_PREFIX.readiness.raw" ] || log_file_with_label SYSTEMD-UNIT-STATE "$STATE_PREFIX.readiness.raw" 40
    capture_service_diagnostics
    test_result_record FAIL "$SERVICE_NAME did not become active/running with no pending job and an ADSP FastRPC device within ${COMMAND_TIMEOUT}s"
    test_result_finish
fi

# Shared result finalization invokes this hook on pass, failure, or signal.
SERVICE_RESTORE_REQUIRED=1
# shellcheck disable=SC2034 # Consumed by test_result_finish.
TEST_RESULT_CLEANUP=cleanup_service_state

log_info "Stopping $SERVICE_NAME"
if ! systemd_unit_transition "$STATE_PREFIX" "$COMMAND_TIMEOUT" \
    read_service_unit stop dead "$SERVICE_NAME"; then
    test_result_record FAIL "Could not stop $SERVICE_NAME and verify inactive/dead with no pending job"
    test_result_finish
fi

log_info "Starting $SERVICE_NAME"
if ! systemd_unit_transition "$STATE_PREFIX" "$COMMAND_TIMEOUT" \
    read_service_unit start running "$SERVICE_NAME"; then
    test_result_record FAIL "Could not start $SERVICE_NAME and verify active/running with no pending job"
    test_result_finish
fi

log_info "$SERVICE_NAME stop/start behavior verified"
test_result_record PASS "$SERVICE_NAME was active, stopped, and restarted successfully"
test_result_finish
