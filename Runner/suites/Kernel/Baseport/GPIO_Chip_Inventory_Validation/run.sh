#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate that every enabled device-tree GPIO controller registers a gpiochip
# with a character device, at least the lines its gpio-ranges declare, and
# gpio-reserved-ranges lines reported as unavailable.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_gpio.sh"

TESTNAME="GPIO_Chip_Inventory_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

IGNORE_COMPATIBLE=""

usage() {
    cat <<EOF
Usage: $0 [--ignore-compatible REGEX] [--help]

  --ignore-compatible  Extended regex of DT compatible strings whose GPIO
                       controllers are reported but not required, for
                       controllers intentionally left without a driver.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --ignore-compatible)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--ignore-compatible needs a value"
            IGNORE_COMPATIBLE=$2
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

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr readlink od find grep sort; then
    test_result_finish SKIP "Image-provided utilities for GPIO inventory are unavailable (awk sed tr readlink od find grep sort)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

DT_ROOT=$(dt_runtime_root) ||
    test_result_finish SKIP "No runtime device tree is exposed, GPIO controllers are not described by DT on this target"
NODES_FILE="$OUT_DIR/dt-gpio-controllers.txt"
if ! dt_list_enabled_property_nodes "$DT_ROOT" gpio-controller >"$NODES_FILE"; then
    test_result_finish SKIP "The runtime device tree declares no enabled gpio-controller node"
fi
CHIPS_FILE="$OUT_DIR/gpiochips.txt"
gpio_chip_list >"$CHIPS_FILE" || : >"$CHIPS_FILE"
log_file_with_label GPIOCHIP "$CHIPS_FILE"

if gpio_tool_probe; then
    log_info "GPIO line request adapter: $GPIO_TOOL_API"
    gpio_chips_detect "$OUT_DIR/gpiodetect.log" || true
else
    log_warn "$GPIO_REASON, line info and reserved-line checks are skipped"
fi
CDEV_STATE=$(kernel_config_state CONFIG_GPIO_CDEV 2>/dev/null || printf 'unknown\n')
count_skipped=0

while IFS= read -r node; do
    [ -n "$node" ] || continue
    rel=${node#"$DT_ROOT"}
    compat=$(dt_property_text "$node" compatible 2>/dev/null || printf 'none\n')
    if [ -n "$IGNORE_COMPATIBLE" ] && printf '%s\n' "$compat" | grep -Eq -- "$IGNORE_COMPATIBLE"; then
        log_info "[GPIO-DT] $rel compatible=$compat ignored by --ignore-compatible"
        continue
    fi
    chips=$(gpio_chip_for_dt_node "$CHIPS_FILE" "$node" | tr '\n' ' ')
    if [ -z "$chips" ]; then
        # Classify from the device created for the node, on any bus: a bound
        # driver without a gpiochip, or a matching driver that did not bind,
        # is a failure. A node the kernel has no driver for, or whose bus
        # never created a device (an absent PCIe or I2C device), has no
        # gpiochip to check.
        devs=$(find_device_for_dt_node "$node" 2>/dev/null || true)
        dev=""
        for d in $devs; do
            [ -e "$d/driver" ] && { dev=$d; break; }
        done
        if [ -n "$dev" ]; then
            drv=$(basename "$(readlink -f "$dev/driver")")
            test_result_record FAIL "DT GPIO controller $rel (compatible $compat) is bound to driver $drv as ${dev##*/} but registered no gpiochip"
            continue
        fi
        if [ -z "$devs" ]; then
            log_warn "[GPIO-DT] $rel compatible=$compat has no device in sysfs, its parent bus did not create one"
            test_result_record SKIP "DT GPIO controller $rel (compatible $compat) has no device: its parent bus did not enumerate it, so it has no gpiochip to check"
            continue
        fi
        dev=$(printf '%s\n' "$devs" | head -n 1)
        modalias=$(cat "$dev/modalias" 2>/dev/null || true)
        mods=$(kernel_modules_for_modalias "$modalias" 2>/dev/null)
        mods_rc=$?
        defer=""
        for droot in /sys/kernel/debug /debug; do
            if [ -r "$droot/devices_deferred" ]; then
                # deferred_devs_show lists "<device>\t<reason>", match the
                # name whole so that 12-0008 is not taken for 2-0008.
                defer=$(awk -F '\t' -v d="${dev##*/}" '$1 == d { print; exit }' "$droot/devices_deferred" 2>/dev/null)
                break
            fi
        done
        # An empty alias lookup also comes from BusyBox modprobe without -R,
        # CONFIG_MODULES=n or a missing modules.builtin.alias, so it is not
        # proof that no driver exists. A built-in driver whose probe failed
        # logs "probe with driver X failed with error -N" or its own error.
        probe_msg=$(kernel_log_probe_error 0 "$(kernel_log_device_pattern "${dev##*/}" 'probe|fail|error')" "$OUT_DIR" || true)
        if [ "$mods_rc" -eq 1 ] && [ -z "$defer" ] && [ -z "$probe_msg" ]; then
            log_warn "[GPIO-DT] $rel compatible=$compat device ${dev##*/} is unbound, no driver matches modalias $modalias and the kernel log has no probe error for it"
            test_result_record SKIP "DT GPIO controller $rel (compatible $compat) is not supported by this kernel: no driver matches ${dev##*/} (modalias $modalias) and the kernel log has no probe error for it"
            continue
        fi
        detail="device ${dev##*/} is unbound"
        [ "$mods_rc" -eq 0 ] && detail="$detail although $(printf '%s' "$mods" | tr '\n' ' ')matches modalias $modalias"
        [ -n "$defer" ] && detail="$detail, probe deferred: $defer"
        [ -n "$probe_msg" ] && detail="$detail, its probe failed: $probe_msg"
        test_result_record FAIL "DT GPIO controller $rel (compatible $compat) registered no gpiochip: $detail"
        continue
    fi
    for chip in $chips; do
        problems=""
        if [ -c "/dev/$chip" ]; then
            cdev="cdev ok"
        else
            case "$CDEV_STATE" in
                n)
                    cdev="cdev disabled (CONFIG_GPIO_CDEV=n)"
                    ;;
                *)
                    cdev="cdev missing"
                    problems="$problems; /dev/$chip character device is missing (CONFIG_GPIO_CDEV=$CDEV_STATE)"
                    ;;
            esac
        fi
        lines=$(gpio_chip_line_count "$chip" || true)
        span=$(gpio_dt_ranges_span "$node" 2>/dev/null || true)
        if [ -z "$lines" ]; then
            count_skipped=1
            lines_msg="line count unavailable"
        else
            lines_msg="$lines lines"
            if [ -n "$span" ] && [ "$lines" -lt "$span" ]; then
                problems="$problems; exposes $lines lines but DT gpio-ranges declares $span"
            fi
        fi
        [ -n "$span" ] && lines_msg="$lines_msg, DT gpio-ranges span $span"
        reserved=$(gpio_dt_reserved_lines "$node" 2>/dev/null | tr '\n' ' ')
        res_msg=""
        if [ -n "$reserved" ] && [ -n "$GPIO_TOOL_API" ]; then
            unprotected=""
            for off in $reserved; do
                info=$(gpio_line_info "$chip" "$off" || true)
                case "$info" in
                    *used=1*) ;;
                    *) unprotected="$unprotected $off" ;;
                esac
            done
            if [ -n "$unprotected" ]; then
                problems="$problems; gpio-reserved-ranges lines not reported as used:$unprotected"
            fi
            res_msg=", $(printf '%s\n' "$reserved" | wc -w | tr -d ' ') reserved lines protected"
        fi
        if [ -n "$GPIO_TOOL_API" ] && [ -c "/dev/$chip" ] && [ -n "$lines" ]; then
            listed=$(gpio_chip_info_dump "$chip" "$OUT_DIR/gpioinfo-$chip.log")
            if [ "$listed" != "$lines" ]; then
                problems="$problems; line info listed $listed of $lines lines"
            fi
        fi
        if [ -n "$problems" ]; then
            test_result_record FAIL "$rel -> $chip:${problems#;}"
        else
            test_result_record PASS "$rel ($compat) -> $chip: $lines_msg, $cdev$res_msg"
        fi
    done
done <"$NODES_FILE"

if [ "$count_skipped" -eq 1 ]; then
    log_warn "Line counts need libgpiod gpiodetect, python3 for the bundled character-device client, or readable gpiolib debugfs (/sys/kernel/debug/gpio), the gpio-ranges comparison was skipped for some chips"
fi
test_result_finish
