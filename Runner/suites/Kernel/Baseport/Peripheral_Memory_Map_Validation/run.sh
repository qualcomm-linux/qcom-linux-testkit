#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the peripheral memory map: every /proc/iomem region a platform or
# AMBA (CoreSight) driver claimed lies inside the device-tree reg of its
# device node, translated to a CPU physical address through the parent bus
# ranges, and reading /proc/iomem does not fault the kernel.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_memory_map.sh"

TESTNAME="Peripheral_Memory_Map_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

usage() {
    cat <<EOF
Usage: $0 [--help]

Compares each /proc/iomem region claimed by a platform or AMBA device driver
with the device-tree reg of that device. Needs root, because the kernel hides
/proc/iomem addresses from other users.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed sort grep od tr cat readlink find; then
    test_result_finish SKIP "Image-provided utilities for the peripheral memory map check are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

if [ "$(id -u)" -ne 0 ]; then
    test_result_finish SKIP "The peripheral memory map check needs root: /proc/iomem shows zero addresses to other users"
fi
if ! DT_ROOT=$(dt_runtime_root); then
    test_result_finish SKIP "No runtime device tree is exposed (/sys/firmware/devicetree/base or /proc/device-tree)"
fi

LOG_MARK=$(kernel_log_mark 2>/dev/null || printf '0\n')
if ! cat /proc/iomem >"$OUT_DIR/iomem.txt" 2>"$OUT_DIR/iomem.err"; then
    test_result_finish FAIL "Reading /proc/iomem failed: $(cat "$OUT_DIR/iomem.err")"
fi
if ! iomem_addresses_visible "$OUT_DIR/iomem.txt"; then
    test_result_finish SKIP "/proc/iomem shows only zero addresses (kernel.kptr_restrict or a missing CAP_SYS_ADMIN), so claimed regions cannot be checked"
fi
iomem_entries "$OUT_DIR/iomem.txt" >"$OUT_DIR/iomem-entries.txt"

mkdir -p "$OUT_DIR/devices"
checked=0
amba_checked=0
failed=0
: >"$OUT_DIR/unverified.txt"
: >"$OUT_DIR/checked.txt"
while IFS='|' read -r _depth e_start e_end e_name; do
    tok=${e_name%% *}
    res_name=""
    [ "$tok" = "$e_name" ] || res_name=${e_name#* }
    dev=""
    for bus in platform amba; do
        if [ -e "/sys/bus/$bus/devices/$tok/of_node" ]; then
            dev="/sys/bus/$bus/devices/$tok"
            break
        fi
    done
    [ -n "$dev" ] || continue
    node=$(readlink -f "$dev/of_node" 2>/dev/null) || continue
    ranges="$OUT_DIR/devices/$tok.ranges"
    if [ ! -e "$ranges" ]; then
        if ! dt_translate_reg_ranges "$node" >"$ranges" 2>/dev/null || [ ! -s "$ranges" ]; then
            printf '%s untranslatable reg (%s)\n' "$tok" "${node#"$DT_ROOT"}" >>"$OUT_DIR/unverified.txt"
            : >"$ranges"
        else
            # of_device_make_bus_id() names the device after its translated
            # first reg address, which cross-checks the translation.
            first=$(awk 'NR == 1 { print $1; exit }' "$ranges")
            prefix=${tok%%.*}
            if [ "$(printf '%x' "$first")" != "$prefix" ]; then
                printf '%s device name does not match translated reg %s\n' "$tok" "$(memmap_hex "$first")" >>"$OUT_DIR/unverified.txt"
                : >"$ranges"
            fi
        fi
    fi
    [ -s "$ranges" ] || continue

    # A named region selects the reg entry of that name, the reg of the node
    # it names when the driver mapped another node's region, or the entry of
    # that name in an enabled child node.
    want="$ranges"
    if [ -n "$res_name" ]; then
        idx=$(dt_property_text "$node" reg-names 2>/dev/null |
            awk -v n="$res_name" '{ for (i = 1; i <= NF; i++) if ($i == n) { print i; exit } }')
        if [ -n "$idx" ]; then
            awk -v i="$idx" 'NR == i' "$ranges" >"$ranges.sel"
            want="$ranges.sel"
        elif [ "$res_name" != "${node##*/}" ] && case "$res_name" in *@*) true ;; *) false ;; esac; then
            # Several nodes can share a name on different buses; accept the
            # reg of any of them.
            : >"$ranges.other"
            find "$DT_ROOT" -type d -name "$res_name" 2>/dev/null >"$ranges.nodes"
            while IFS= read -r other; do
                dt_translate_reg_ranges "$other" >>"$ranges.other" 2>/dev/null || true
            done <"$ranges.nodes"
            if [ ! -s "$ranges.other" ]; then
                printf '%s region %s names node %s that could not be translated\n' "$tok" "$e_name" "$res_name" >>"$OUT_DIR/unverified.txt"
                continue
            fi
            want="$ranges.other"
        elif dt_child_named_reg_ranges "$node" "$res_name" >"$ranges.sel"; then
            # The driver mapped a named region of its child nodes, such as
            # the per-bus registers of a multi-bus SPMI arbiter.
            want="$ranges.sel"
        fi
    fi
    if awk -v s="$e_start" -v e="$e_end" '$1 <= s + 0 && $1 + $2 - 1 >= e + 0 { f = 1 } END { exit !f }' "$want"; then
        checked=$((checked + 1))
        case "$dev" in /sys/bus/amba/*) amba_checked=$((amba_checked + 1)) ;; esac
        printf '%s %s..%s\n' "$e_name" "$(memmap_hex "$e_start")" "$(memmap_hex "$e_end")" >>"$OUT_DIR/checked.txt"
    else
        test_result_record FAIL "$tok claims $(memmap_hex "$e_start")..$(memmap_hex "$e_end") ('$e_name') in /proc/iomem, outside its device-tree reg $(range_list_format "$want")"
        failed=$((failed + 1))
    fi
done <"$OUT_DIR/iomem-entries.txt"
rm -f "$OUT_DIR"/devices/*.sel "$OUT_DIR"/devices/*.other "$OUT_DIR"/devices/*.nodes

unverified=$(wc -l <"$OUT_DIR/unverified.txt" | tr -d ' ')
[ "$unverified" -eq 0 ] || log_warn "$unverified device regions were not checked because their device-tree address could not be translated, see unverified.txt"
log_info "Checked $checked driver-claimed regions, $amba_checked of them from AMBA (CoreSight) devices, see checked.txt"

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    # Whole symbols only: dev_attr_show or hrtimer_start are not /proc/iomem.
    # kernel_fault_report itself warns when the log cannot be checked.
    if kernel_fault_report "$OUT_DIR/kernel-during-test.log" '(^|[^[:alnum:]_])(r_show|r_start|r_next)\+|iomem' "$OUT_DIR" "the /proc/iomem reads"; then
        test_result_record FAIL "Reading /proc/iomem faulted the kernel: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, faults while reading /proc/iomem were not checked"
fi

if [ "$checked" -eq 0 ] && [ "$failed" -eq 0 ]; then
    test_result_finish SKIP "No /proc/iomem region claimed by a platform or AMBA device could be matched to a translatable device-tree reg"
fi
[ "$failed" -eq 0 ] && test_result_record PASS "All $checked driver-claimed /proc/iomem regions lie inside the device-tree reg of their device"

test_result_finish
