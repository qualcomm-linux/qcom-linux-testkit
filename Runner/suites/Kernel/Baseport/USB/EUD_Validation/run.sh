#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the Qualcomm Embedded USB Debugger (EUD): qcom_eud is bound to the
# enabled qcom,eud device-tree node, its interrupt is registered, the enable
# and port controls report valid state and reject invalid input, and, when
# opted in, EUD can be enabled and disabled with the original state restored.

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

TESTNAME="EUD_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

EXERCISE=0
REQUIRED=0
EUD_MODULE_LOADED=0
EUD_CLEANUP_FAILED=0
EUD_RESTORE_VALUE=""
EUD_ENABLE_FILE=""
# Driver messages the negative checks are expected to produce.
EUD_EXPECTED_MSG='Cannot change port while EUD is enabled|Cannot enable EUD: USB port is in host mode'

usage() {
    cat <<EOF
Usage: $0 [--exercise 0|1] [--required 0|1] [--help]

  --exercise  1 enables and disables EUD through sysfs and restores the
              original state. This switches the USB PHY into the EUD hub
              path, so the USB device link can drop while it runs
              (default $EXERCISE).
  --required  1 reports FAIL instead of SKIP when the target has no EUD
              hardware node or no qcom_eud driver (default $REQUIRED).
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --exercise)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--exercise needs a value"
            EXERCISE=$2
            shift 2
            ;;
        --required)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--required needs a value"
            REQUIRED=$2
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
case "$EXERCISE" in
    0|1) ;;
    *) test_result_finish FAIL "--exercise must be 0 or 1, got '$EXERCISE'" ;;
esac
case "$REQUIRED" in
    0|1) ;;
    *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr cat grep head basename sleep; then
    test_result_finish SKIP "Image-provided utilities for EUD validation are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

# eud_set_enable <value> <label>
# Write enable, saving the error text in write-<label>.err and the value read
# back in enable-<label>.txt. Returns as sysfs_attr_write_verify.
eud_set_enable() {
    sysfs_attr_write_verify "$EUD_ENABLE_FILE" "$1" "$OUT_DIR/write-$2.err" >"$OUT_DIR/enable-$2.txt"
}

# eud_host_mode_refusal <error-file> <label>
# Return 0 when a failed enable write is the driver's host-mode refusal:
# the write failed with EBUSY and a USB role switch reports host, or the
# kernel logged the refusal. Records the roles in usb-roles-<label>.txt.
eud_host_mode_refusal() {
    grep -qi 'resource busy' "$1" 2>/dev/null || return 1
    # The driver refuses to enable EUD while its port is a host.
    usb_role_switch_host "$OUT_DIR/usb-roles-$2.txt" && return 0
    kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-$2.log" 2>/dev/null &&
        grep -q 'Cannot enable EUD: USB port is in host mode' "$OUT_DIR/kernel-$2.log"
}

# cleanup
# Restore the original enable value and unload a module loaded by the test.
cleanup() {
    if [ -n "$EUD_RESTORE_VALUE" ] && [ -n "$EUD_ENABLE_FILE" ]; then
        if sysfs_attr_write "$EUD_ENABLE_FILE" "$EUD_RESTORE_VALUE" "$OUT_DIR/write-restore.err" &&
           [ "$(sysfs_attr_read "$EUD_ENABLE_FILE" || true)" = "$EUD_RESTORE_VALUE" ]; then
            log_info "Restored EUD enable=$EUD_RESTORE_VALUE"
        elif [ "$EUD_RESTORE_VALUE" = 1 ] &&
             eud_host_mode_refusal "$OUT_DIR/write-restore.err" restore; then
            # The port entered host mode during the test; the driver refuses
            # enable until it leaves host mode, so this is not a test fault.
            log_warn "EUD enable=1 could not be restored because its USB port is now in host mode, re-enable EUD after the port leaves host mode, see usb-roles-restore.txt"
        else
            log_fail "Could not restore EUD enable=$EUD_RESTORE_VALUE: $(cat "$OUT_DIR/write-restore.err" 2>/dev/null)"
            EUD_CLEANUP_FAILED=1
        fi
        EUD_RESTORE_VALUE=""
    fi
    if [ "$EUD_MODULE_LOADED" -eq 1 ]; then
        if ! modprobe -r qcom_eud >/dev/null 2>&1; then
            log_fail "Could not unload the qcom_eud module loaded by this test"
            EUD_CLEANUP_FAILED=1
        fi
        EUD_MODULE_LOADED=0
    fi
    if [ "$EUD_CLEANUP_FAILED" -eq 1 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "EUD validation interrupted"' HUP INT TERM

LOG_MARK=$(kernel_log_mark || printf '0\n')
EUD_CONFIG=$(kernel_config_state CONFIG_USB_QCOM_EUD 2>/dev/null || printf 'unknown\n')
log_info "CONFIG_USB_QCOM_EUD=$EUD_CONFIG"

if ! eud_nodes=$(dt_list_compatible_nodes '(^|[[:space:]])qcom,eud([[:space:]]|$)' regex); then
    if eud_off=$(dt_list_disabled_compatible_nodes qcom,eud); then
        eud_off=$(printf '%s\n' "$eud_off" | sed 's#.*/##' | tr '\n' ' ')
        test_result_finish_unavailable "$REQUIRED" "The device tree describes EUD but disables it (${eud_off% }), set its status to \"okay\" in the board device tree to validate EUD (CONFIG_USB_QCOM_EUD=$EUD_CONFIG)"
    fi
    test_result_finish_unavailable "$REQUIRED" "The runtime device tree has no qcom,eud node, so this board does not describe EUD hardware (CONFIG_USB_QCOM_EUD=$EUD_CONFIG). Validating EUD needs a qcom,<soc>-eud node connected to the USB controller in the SoC device tree"
fi
printf '%s\n' "$eud_nodes" >"$OUT_DIR/eud-dt-nodes.txt"
eud_node=$(printf '%s\n' "$eud_nodes" | head -n 1)
log_info "[EUD DT] node=$eud_node"

if ! eud_dev=$(find_platform_device_for_dt_node "$eud_node"); then
    test_result_finish FAIL "Enabled qcom,eud node $eud_node has no platform device"
fi
eud_name=$(basename "$eud_dev")
eud_drv=$(platform_device_driver_name "$eud_dev" || true)
if [ -z "$eud_drv" ]; then
    kernel_module_ensure_loaded qcom_eud "$EUD_CONFIG" "$OUT_DIR/modprobe.log"
    case $? in
        0) ;;
        2) test_result_finish_unavailable "$REQUIRED" "$eud_name has no driver: $KERNEL_MODULE_REASON (CONFIG_USB_QCOM_EUD=$EUD_CONFIG)" ;;
        *) test_result_finish FAIL "$KERNEL_MODULE_REASON" ;;
    esac
    if [ "$KERNEL_MODULE_LOADED" -eq 1 ]; then
        EUD_MODULE_LOADED=1
        log_info "Loaded the qcom_eud module for this test"
        sleep 1
        eud_drv=$(platform_device_driver_name "$eud_dev" || true)
    fi
fi
if [ -z "$eud_drv" ]; then
    probe_msg=$(kernel_log_probe_error "$LOG_MARK" "qcom_eud|$eud_name" "$OUT_DIR" || true)
    # qcom_eud probe needs port@0 connected to the USB controller it monitors.
    if unwired=$(dt_graph_unconnected_ports "$eud_node"); then
        unwired=$(printf '%s\n' "$unwired" | tr '\n' ' ')
        test_result_finish FAIL "$eud_name is not bound to qcom_eud: the device tree enables ${eud_node##*/} but its graph ports ${unwired% } have no remote-endpoint, connect them to the USB controller and connector or disable the node${probe_msg:+ ($probe_msg)}"
    fi
    test_result_finish FAIL "$eud_name is not bound to qcom_eud (CONFIG_USB_QCOM_EUD=$EUD_CONFIG)${probe_msg:+: $probe_msg}"
fi
if [ "$eud_drv" != qcom_eud ]; then
    test_result_finish FAIL "$eud_name is bound to unexpected driver $eud_drv"
fi
test_result_record PASS "$eud_name is bound to qcom_eud"
# Probe parses the secondary port, port@2 of the graph, but ignores the
# result, so a board without one still logs "failed to get controller node
# for port 1" (eud_parse_dt_port in qcom_eud.c). The message is expected
# only when the device tree has no port@2 link to an enabled controller.
EUD_SECONDARY=1
if ! dt_graph_port_connected "$eud_node" port@2; then
    EUD_SECONDARY=0
    EUD_EXPECTED_MSG="$EUD_EXPECTED_MSG|failed to get controller node for port 1|EUD not supported on selected port"
    log_info "Secondary EUD port not described: ${eud_node##*/} has no port@2 link to an enabled USB controller, the probe message 'failed to get controller node for port 1' is expected"
fi

EUD_ENABLE_FILE="$eud_dev/enable"
EUD_PORT_FILE="$eud_dev/port"
if ! enable_value=$(sysfs_attr_read "$EUD_ENABLE_FILE"); then
    test_result_finish FAIL "qcom_eud is bound but $EUD_ENABLE_FILE is missing or unreadable"
fi
case "$enable_value" in
    0|1) ;;
    *) test_result_finish FAIL "$EUD_ENABLE_FILE reports '$enable_value', expected 0 or 1" ;;
esac
port_value=""
if [ -e "$EUD_PORT_FILE" ]; then
    if ! port_value=$(sysfs_attr_read "$EUD_PORT_FILE"); then
        test_result_finish FAIL "$EUD_PORT_FILE exists but is unreadable"
    fi
    case "$port_value" in
        0|1) ;;
        *) test_result_finish FAIL "$EUD_PORT_FILE reports '$port_value', expected 0 or 1" ;;
    esac
    test_result_record PASS "EUD sysfs state: enable=$enable_value port=$port_value"
else
    test_result_record PASS "EUD sysfs state: enable=$enable_value, this kernel has no port selection"
fi
printf 'enable=%s\nport=%s\n' "$enable_value" "${port_value:-absent}" >"$OUT_DIR/eud-state-initial.txt"

if [ -r /proc/interrupts ]; then
    if grep -F "$eud_name" /proc/interrupts >"$OUT_DIR/eud-interrupts.txt"; then
        test_result_record PASS "EUD interrupt is registered: $(tr -s ' ' <"$OUT_DIR/eud-interrupts.txt" | head -n 1)"
    else
        test_result_record FAIL "qcom_eud is bound but /proc/interrupts has no $eud_name interrupt"
    fi
else
    log_warn "/proc/interrupts is unreadable, the EUD interrupt was not checked"
fi

ROLE_HOST=0
usb_role_switch_host "$OUT_DIR/usb-roles.txt" && ROLE_HOST=1

if [ "$(id -u)" -ne 0 ]; then
    log_warn "Not running as root, EUD input validation and the enable exercise need write access"
    test_result_record SKIP "EUD write checks need root"
else
    # Rejected input changes no state: kstrtobool and the port range are
    # checked before the driver touches the hardware.
    if sysfs_attr_write "$EUD_ENABLE_FILE" invalid "$OUT_DIR/write-enable-invalid.err"; then
        test_result_record FAIL "$EUD_ENABLE_FILE accepted the non-boolean value 'invalid'"
    elif [ "$(sysfs_attr_read "$EUD_ENABLE_FILE" || true)" != "$enable_value" ]; then
        test_result_record FAIL "A rejected enable write changed enable from $enable_value"
    else
        test_result_record PASS "enable rejects a non-boolean value ($(head -n 1 "$OUT_DIR/write-enable-invalid.err"))"
    fi
    if [ -n "$port_value" ]; then
        if sysfs_attr_write "$EUD_PORT_FILE" 2 "$OUT_DIR/write-port-2.err"; then
            test_result_record FAIL "$EUD_PORT_FILE accepted port 2, only ports 0 and 1 exist"
            sysfs_attr_write "$EUD_PORT_FILE" "$port_value" "$OUT_DIR/write-port-restore.err" ||
                log_fail "Could not restore EUD port=$port_value"
        elif [ "$(sysfs_attr_read "$EUD_PORT_FILE" || true)" != "$port_value" ]; then
            test_result_record FAIL "A rejected port write changed port from $port_value"
        else
            test_result_record PASS "port rejects out-of-range port 2 ($(head -n 1 "$OUT_DIR/write-port-2.err"))"
        fi
        # Without a port@2 link to an enabled controller the driver has no
        # PHY for port 1, and port_store refuses it with EOPNOTSUPP before
        # touching the hardware.
        if [ "$EUD_SECONDARY" -eq 0 ]; then
            if sysfs_attr_write "$EUD_PORT_FILE" 1 "$OUT_DIR/write-port-1.err"; then
                test_result_record FAIL "$EUD_PORT_FILE accepted port 1, although ${eud_node##*/} has no port@2 link to an enabled secondary USB controller"
                sysfs_attr_write "$EUD_PORT_FILE" "$port_value" "$OUT_DIR/write-port-restore.err" ||
                    log_fail "Could not restore EUD port=$port_value"
            elif [ "$(sysfs_attr_read "$EUD_PORT_FILE" || true)" != "$port_value" ]; then
                test_result_record FAIL "A rejected port 1 write changed port from $port_value"
            else
                test_result_record PASS "port rejects port 1 without a secondary port ($(head -n 1 "$OUT_DIR/write-port-1.err"))"
            fi
        fi
    fi

    if [ "$EXERCISE" -eq 1 ] && [ "$enable_value" -eq 1 ] && [ "$ROLE_HOST" -eq 1 ]; then
        # Disabling would clear the driver's re-enable-after-host-mode state
        # and enable is refused in host mode, so the setting could not be
        # restored.
        test_result_record SKIP "EUD is enabled and a USB role switch is in host mode, the enable exercise could not restore it, see usb-roles.txt"
    elif [ "$EXERCISE" -eq 1 ]; then
        if [ "$enable_value" -eq 0 ]; then
            on_label=enabled
        else
            log_info "EUD is already enabled, exercising disable and re-enable"
            on_label=re-enabled
        fi
        EUD_RESTORE_VALUE=$enable_value
        exercise_ok=1
        if [ "$enable_value" -eq 1 ]; then
            if eud_set_enable 0 disable; then
                test_result_record PASS "EUD disabled, enable reads back 0"
            else
                test_result_record FAIL "Disabling EUD failed: $(cat "$OUT_DIR/write-disable.err" "$OUT_DIR/enable-disable.txt" 2>/dev/null | head -n 1)"
                exercise_ok=0
            fi
        fi
        if [ "$exercise_ok" -eq 1 ]; then
            eud_set_enable 1 enable
            set_rc=$?
            if [ "$set_rc" -eq 0 ]; then
                test_result_record PASS "EUD $on_label, enable reads back 1"
                if [ -n "$port_value" ]; then
                    if sysfs_attr_write "$EUD_PORT_FILE" "$port_value" "$OUT_DIR/write-port-enabled.err"; then
                        test_result_record FAIL "$EUD_PORT_FILE accepted a write while EUD was enabled"
                    else
                        test_result_record PASS "port selection is refused while EUD is enabled ($(head -n 1 "$OUT_DIR/write-port-enabled.err"))"
                    fi
                fi
                if [ "$enable_value" -eq 0 ]; then
                    if eud_set_enable 0 disable; then
                        test_result_record PASS "EUD disabled again, enable reads back 0"
                        EUD_RESTORE_VALUE=""
                    else
                        test_result_record FAIL "Disabling EUD failed: $(cat "$OUT_DIR/write-disable.err" "$OUT_DIR/enable-disable.txt" 2>/dev/null | head -n 1)"
                    fi
                else
                    EUD_RESTORE_VALUE=""
                fi
            elif [ "$set_rc" -eq 1 ] && eud_host_mode_refusal "$OUT_DIR/write-enable.err" enable; then
                test_result_record SKIP "EUD enable is refused with EBUSY because its USB port is in host mode, see usb-roles-enable.txt"
            elif [ "$set_rc" -eq 1 ]; then
                test_result_record FAIL "Enabling EUD failed: $(head -n 1 "$OUT_DIR/write-enable.err")"
            else
                test_result_record FAIL "EUD enable write succeeded but enable reads back $(cat "$OUT_DIR/enable-enable.txt")"
            fi
        fi
    else
        log_info "EUD enable exercise not requested, run with --exercise 1 to toggle EUD"
    fi
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    kernel_log_filter_faults "$OUT_DIR/kernel-during-test.log" 'qcom_eud|eud_' >"$OUT_DIR/kernel-faults.log" || true
    grep -E "qcom_eud|$eud_name" "$OUT_DIR/kernel-during-test.log" |
        grep -Ev "$EUD_EXPECTED_MSG" |
        grep -Ei 'fail|error|unable|timed out|not supported' >>"$OUT_DIR/kernel-faults.log" || true
    if [ -s "$OUT_DIR/kernel-faults.log" ]; then
        test_result_record FAIL "Kernel logged qcom_eud errors during the test: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, qcom_eud messages during the test were not checked"
fi

test_result_finish
