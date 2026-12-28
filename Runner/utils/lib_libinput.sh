#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Shared helpers of the Libinput_* suites: library and tool discovery, udev
# classification of /dev/input/event* nodes and the ctypes client wrapper.
# Needs functestlib.sh sourced first.
#
# Environment overrides (used by the host test and for standalone runs):
#   LIBINPUT_LIB_PATH   full path of libinput.so.10 (skips discovery)
#   LIBINPUT_INPUT_DIR  directory holding the event nodes (default /dev/input)
#   LIBINPUT_CLIENT     python client (default $TOOLS/libinput_client.py)

LIBINPUT_SONAME="${LIBINPUT_SONAME:-libinput.so.10}"
LIBINPUT_INPUT_DIR="${LIBINPUT_INPUT_DIR:-/dev/input}"

# libinput_find_lib
# Resolve LIBINPUT_SONAME through ldconfig, then the standard and multiarch lib
# directories. Prints the path. Returns 0 when found, 1 otherwise.
libinput_find_lib() {
    lfl_path=""
    if [ -n "${LIBINPUT_LIB_PATH:-}" ]; then
        if [ -e "$LIBINPUT_LIB_PATH" ]; then
            printf '%s\n' "$LIBINPUT_LIB_PATH"
            return 0
        fi
        return 1
    fi
    if command -v ldconfig >/dev/null 2>&1; then
        lfl_path=$(ldconfig -p 2>/dev/null | awk -v n="$LIBINPUT_SONAME" '$1 == n { print $NF; exit }')
        if [ -n "$lfl_path" ] && [ -e "$lfl_path" ]; then
            printf '%s\n' "$lfl_path"
            return 0
        fi
    fi
    for lfl_dir in /usr/lib /usr/lib64 /lib /lib64 /usr/local/lib \
        /usr/lib/aarch64-linux-gnu /lib/aarch64-linux-gnu /usr/lib/arm-linux-gnueabihf; do
        for lfl_f in "$lfl_dir/$LIBINPUT_SONAME" "$lfl_dir/$LIBINPUT_SONAME".*; do
            if [ -e "$lfl_f" ]; then
                printf '%s\n' "$lfl_f"
                return 0
            fi
        done
    done
    return 1
}

# libinput_event_nodes
# Print every event node, one per line, in version order.
libinput_event_nodes() {
    for len_n in "$LIBINPUT_INPUT_DIR"/event*; do
        if [ -e "$len_n" ]; then
            printf '%s\n' "$len_n"
        fi
    done | sort
}

# libinput_udev_props <node>
# Print the udev properties (KEY=VALUE) of an event node, from udevadm or the
# udev database as fallback. Empty output when udev knows nothing.
libinput_udev_props() {
    lup_base=$(basename "$1")
    if command -v udevadm >/dev/null 2>&1; then
        udevadm info -q property -n "$1" 2>/dev/null && return 0
    fi
    lup_dev=""
    if [ -r "/sys/class/input/$lup_base/dev" ]; then
        lup_dev=$(cat "/sys/class/input/$lup_base/dev" 2>/dev/null)
    fi
    if [ -n "$lup_dev" ] && [ -r "/run/udev/data/c$lup_dev" ]; then
        sed -n 's/^E://p' "/run/udev/data/c$lup_dev"
    fi
    return 0
}

# libinput_classify <node>
# Sets LI_TAGGED (ID_INPUT=1), LI_REQUIRED (libinput must list it) and LI_WHY.
# libinput's udev backend lists only seat0 devices that carry one of the
# classes it handles (key, keyboard, mouse, touchpad, touchscreen, tablet,
# tablet pad, pointing stick); accelerometers, joysticks and
# switch-only nodes (headset jacks with SW_HEADPHONE_INSERT, tagged
# ID_INPUT_SWITCH=1, which libinput's evdev backend ignores) are
# tagged ID_INPUT=1 but are not libinput devices, so they are not required.
# shellcheck disable=SC2034 # LI_* variables are read by the callers.
libinput_classify() {
    LI_TAGGED=0
    LI_REQUIRED=0
    LI_WHY=""
    lc_props=$(libinput_udev_props "$1")
    if ! printf '%s\n' "$lc_props" | grep -q '^ID_INPUT=1$'; then
        LI_WHY="not tagged ID_INPUT=1"
        return 0
    fi
    LI_TAGGED=1
    lc_seat=$(printf '%s\n' "$lc_props" | sed -n 's/^ID_SEAT=//p' | head -n 1)
    if [ -n "$lc_seat" ] && [ "$lc_seat" != "seat0" ]; then
        LI_WHY="udev seat is $lc_seat, not seat0"
        return 0
    fi
    if printf '%s\n' "$lc_props" |
        grep -q -E '^ID_INPUT_(KEY|KEYBOARD|MOUSE|TOUCHPAD|TOUCHSCREEN|TABLET|TABLET_PAD|POINTINGSTICK)=1$'; then
        LI_REQUIRED=1
        LI_WHY="tagged ID_INPUT=1 with a libinput device class"
    else
        LI_WHY="tagged ID_INPUT=1 but no class libinput handles (accelerometer, joystick or unclassified)"
    fi
    return 0
}

# libinput_class_caps <node>
# Print the libinput capabilities that the udev tags of the node imply.
libinput_class_caps() {
    lcc_props=$(libinput_udev_props "$1")
    lcc_out=""
    if printf '%s\n' "$lcc_props" | grep -q -E '^ID_INPUT_(KEY|KEYBOARD)=1$'; then
        lcc_out="$lcc_out keyboard"
    fi
    if printf '%s\n' "$lcc_props" | grep -q -E '^ID_INPUT_(MOUSE|TOUCHPAD|POINTINGSTICK)=1$'; then
        lcc_out="$lcc_out pointer"
    fi
    if printf '%s\n' "$lcc_props" | grep -q '^ID_INPUT_TOUCHSCREEN=1$'; then
        lcc_out="$lcc_out touch"
    fi
    if printf '%s\n' "$lcc_props" | grep -q '^ID_INPUT_TABLET=1$'; then
        lcc_out="$lcc_out tablet_tool"
    fi
    if printf '%s\n' "$lcc_props" | grep -q '^ID_INPUT_TABLET_PAD=1$'; then
        lcc_out="$lcc_out tablet_pad"
    fi
    printf '%s\n' "$lcc_out"
}

# libinput_tool
# Print the libinput command path when the libinput tool is installed.
libinput_tool() {
    command -v libinput 2>/dev/null
}

# libinput_tool_nodes <file>
# Write the kernel nodes that `libinput list-devices` reports into <file>.
# Returns the tool's exit status.
libinput_tool_nodes() {
    ltn_raw="$1.raw"
    timeout "${LIBINPUT_TIMEOUT:-20}" libinput list-devices >"$ltn_raw" 2>&1
    ltn_rc=$?
    sed -n 's/^Kernel:[[:space:]]*//p' "$ltn_raw" | awk '{ print $1 }' >"$1"
    return "$ltn_rc"
}

# libinput_client_run <lib> <outfile> [client args...]
# Run the ctypes client on the given nodes. Returns the client's status.
libinput_client_run() {
    lcr_lib="$1"
    lcr_out="$2"
    shift 2
    timeout "${LIBINPUT_TIMEOUT:-20}" python3 "${LIBINPUT_CLIENT:-$TOOLS/libinput_client.py}" \
        --lib "$lcr_lib" "$@" >"$lcr_out" 2>&1
}

# libinput_prepare <require 0|1> <need_tool 0|1>
# Common prerequisites. Exports LI_LIB, LI_BIN, LI_HAVE_PY, LI_NODES (all event
# nodes) and LI_REQ_NODES (the nodes libinput must enumerate), prints the
# selection and finishes SKIP (FAIL when require=1 and the library is missing)
# when the suite cannot run.
# shellcheck disable=SC2034 # exported values are read by the callers.
libinput_prepare() {
    lp_require="$1"
    lp_need_tool="$2"
    LI_LIB=$(libinput_find_lib) || LI_LIB=""
    if [ -z "$LI_LIB" ]; then
        test_result_finish_unavailable "$lp_require" \
            "$LIBINPUT_SONAME not found through ldconfig -p or the standard and multiarch lib directories (the libinput library is not on this image)"
    fi
    log_info "libinput library: $LI_LIB"
    LI_BIN=$(libinput_tool) || LI_BIN=""
    LI_HAVE_PY=0
    if command -v python3 >/dev/null 2>&1; then
        LI_HAVE_PY=1
    fi
    if [ -n "$LI_BIN" ]; then
        log_info "libinput tool: $LI_BIN ($("$LI_BIN" --version 2>&1 | head -n 1))"
    else
        log_info "libinput tool: not installed"
    fi
    log_info "python3 ctypes client: available=$LI_HAVE_PY"
    if [ "$lp_need_tool" = 1 ] && [ -z "$LI_BIN" ]; then
        test_result_finish SKIP "the libinput command line tool (libinput-tools) is not installed, this suite drives it"
    fi
    if [ -z "$LI_BIN" ] && [ "$LI_HAVE_PY" -ne 1 ]; then
        test_result_finish SKIP "neither the libinput tool nor python3 for the ctypes client is installed, nothing can enumerate devices"
    fi
    LI_NODES=$(libinput_event_nodes)
    if [ -z "$LI_NODES" ]; then
        test_result_finish SKIP "no $LIBINPUT_INPUT_DIR/event* node exists on this target"
    fi
    LI_REQ_NODES=""
    for lp_n in $LI_NODES; do
        libinput_classify "$lp_n"
        log_info "node $lp_n tagged=$LI_TAGGED required=$LI_REQUIRED ($LI_WHY)"
        if [ "$LI_REQUIRED" -eq 1 ]; then
            LI_REQ_NODES="$LI_REQ_NODES $lp_n"
        fi
    done
    if [ -z "$LI_REQ_NODES" ]; then
        lp_udev="udevd state unknown"
        if command -v systemctl >/dev/null 2>&1; then
            lp_udev="systemd-udevd $(systemctl is-active systemd-udevd 2>&1)"
        fi
        test_result_finish SKIP "no event node is tagged ID_INPUT=1 with a libinput device class ($lp_udev), nothing to enumerate"
    fi
    log_info "nodes libinput must enumerate:$LI_REQ_NODES"
}

# libinput_median <file of numbers>
# Print the median of the numbers, empty for an empty file.
libinput_median() {
    sort -n "$1" | awk '{ v[NR] = $1 } END { if (NR) printf "%.3f\n", (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2 }'
}

# libinput_new_kernel_errors <baseline-line-count>
# Print input/evdev/libinput related error lines logged after the baseline.
libinput_new_kernel_errors() {
    lnk_n=$(( $1 + 1 ))
    dmesg 2>/dev/null | tail -n "+$lnk_n" |
        grep -i -E '(evdev|libinput).*(error|fail|BUG|WARN|Oops)|(BUG|Oops):.*(evdev|input_)' || true
}

# libinput_kernel_baseline
# Print the current number of kernel log lines (0 when unreadable).
libinput_kernel_baseline() {
    dmesg 2>/dev/null | wc -l | awk '{ print $1 }'
}

# libinput_count_nodes
# Print the number of nodes in LI_REQ_NODES.
libinput_count_nodes() {
    # shellcheck disable=SC2086
    set -- $LI_REQ_NODES
    printf '%s\n' "$#"
}

# libinput_check_uint <name> <value>
# Finish FAIL when <value> is not an unsigned integer.
libinput_check_uint() {
    if ! is_unsigned_number "$2"; then
        test_result_finish FAIL "invalid value '$2' for $1, expected an unsigned integer"
    fi
}

# libinput_debug_events <seconds> <outfile> [debug-events args...]
# Run 'libinput debug-events' bounded by timeout, line-buffered when stdbuf
# exists so the output survives SIGTERM with stdout redirected to a file.
# Prints a note when the output stays empty. Returns the command status.
libinput_debug_events() {
    lde_secs=$1
    lde_out=$2
    shift 2
    if command -v stdbuf >/dev/null 2>&1; then
        timeout "$lde_secs" stdbuf -oL libinput debug-events "$@" >"$lde_out" 2>&1
    else
        timeout "$lde_secs" libinput debug-events "$@" >"$lde_out" 2>&1
    fi
    lde_rc=$?
    if [ ! -s "$lde_out" ]; then
        log_info "debug-events output is empty (stdbuf: $(command -v stdbuf 2>/dev/null || echo absent)), a missing DEVICE_ADDED may be stdio buffering"
    fi
    return "$lde_rc"
}
