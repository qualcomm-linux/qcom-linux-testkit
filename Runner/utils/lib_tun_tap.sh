#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# TUN/TAP pcap replay helpers shared by the TUN_TAP_Pcap_Replay suites.
# The frames are generated at runtime by tun_tap_replay.py; nothing binary is
# committed. Callers source functestlib.sh and lib_pkg_provider.sh first and
# call test_result_init. The suites keep their sequence and verdicts in run.sh.

# Kernel log lines of the tun driver: module-prefixed lines ("tun: ...",
# matched at the line start after the timestamp) and, for fault splats, a
# tun_* stack or header symbol (compiler clones such as .isra.0 or
# .constprop.0 included), drivers/net/tun.c or the [tun] module tag.
# The fault regex is anchored on symbol boundaries, so udp_tunnel_* or
# ip_tunnel_* frames of another subsystem are not attributed to tun.
# shellcheck disable=SC2034 # read by the calling run.sh
TUNTAP_KLOG_REGEX="tun|tap"
# shellcheck disable=SC2034 # read by the calling run.sh
TUNTAP_FAULT_REGEX='(^|[^[:alnum:]_])_*tun_[[:alnum:]_.]+\+0x|drivers/net/tun\.c|\[tun\]'

# tuntap_require_device
# Make /dev/net/tun usable. CONFIG_TUN=m loads the tun module. Records SKIP and
# returns 2 when the kernel is built without TUN, FAIL and 1 when TUN is
# configured (or the configuration is unreadable) but the device is missing.
# Returns 0 when /dev/net/tun is a character device.
tuntap_require_device() {
    trd_state=$(kernel_config_state CONFIG_TUN 2>/dev/null) || trd_state="unreadable"
    log_info "CONFIG_TUN=$trd_state (kernel config: $(kernel_config_source 2>/dev/null || echo unavailable))"
    if [ ! -c /dev/net/tun ] && [ "$trd_state" = m ] && command -v modprobe >/dev/null 2>&1; then
        log_info "Loading the tun module: modprobe tun"
        modprobe tun 2>&1 | sed 's/^/  | /'
    fi
    if [ -c /dev/net/tun ]; then
        log_info "/dev/net/tun: $(ls -l /dev/net/tun 2>&1) misc dev=$(cat /sys/class/misc/tun/dev 2>/dev/null || echo none)"
        return 0
    fi
    case "$trd_state" in
        y|m)
            test_result_record FAIL "CONFIG_TUN=$trd_state but /dev/net/tun is missing (misc dev=$(cat /sys/class/misc/tun/dev 2>/dev/null || echo none))"
            return 1
            ;;
        unreadable)
            test_result_record FAIL "/dev/net/tun is missing and the kernel config cannot be read to prove TUN is not built"
            return 1
            ;;
        *)
            test_result_record SKIP "The kernel is built without TUN/TAP (CONFIG_TUN=$trd_state)"
            return 2
            ;;
    esac
}

# tuntap_select_engine <auto|tcpreplay|packet>
# Print the replay engine. auto takes tcpreplay from the image, or on Debian,
# Ubuntu and CentOS from the distro package provider, else the helper's
# PF_PACKET transmit (the injection path tcpreplay uses). Returns 1 when
# tcpreplay was requested and is not available.
tuntap_select_engine() {
    case "$1" in
        packet)
            printf '%s\n' packet
            return 0
            ;;
        auto|tcpreplay)
            ;;
        *)
            return 1
            ;;
    esac
    if ! command -v tcpreplay >/dev/null 2>&1 &&
       pkg_check_dependencies_recover_enabled 2>/dev/null &&
       [ "${CHECK_DEPS_RECOVER:-0}" = 1 ]; then
        log_info "tcpreplay is not installed, asking the package provider for it" >&2
        pkg_ensure_command tcpreplay >&2 || true
    fi
    if command -v tcpreplay >/dev/null 2>&1; then
        log_info "tcpreplay: $(command -v tcpreplay) $(tcpreplay -V 2>&1 | head -n 1)" >&2
        printf '%s\n' tcpreplay
        return 0
    fi
    if [ "$1" = tcpreplay ]; then
        return 1
    fi
    log_info "tcpreplay is not available on this image or from its package provider; replaying with the PF_PACKET engine, the transmit path tcpreplay uses" >&2
    printf '%s\n' packet
    return 0
}

# tuntap_workdir <parent-dir>
# Create and print a collision-safe scratch directory for the generated pcaps
# and helper logs below <parent-dir> (the invocation directory). The caller
# stores it in TUNTAP_TMP_DIR for tuntap_cleanup. Returns 1 when it cannot be
# created.
tuntap_workdir() {
    mktemp -d "$1/tuntap-replay.XXXXXX" 2>/dev/null
}

# tuntap_generate <work-dir> <taps>
# Build the frame sets as pcap files in <work-dir>/pcap, printing the command,
# the PCAP inventory of TAP 0 and the file count. Returns 1 when generation
# failed, after printing the helper output.
tuntap_generate() {
    tg_helper="$TOOLS/tun_tap_replay.py"
    log_info "Generating the frame sets: python3 $tg_helper generate --out $1/pcap --taps $2"
    if ! python3 "$tg_helper" generate --out "$1/pcap" --taps "$2" >"$1/generate.log" 2>&1; then
        sed 's/^/  | /' "$1/generate.log"
        return 1
    fi
    grep '^PCAP tap=0 ' "$1/generate.log"
    log_info "Generated $(grep -c '^PCAP ' "$1/generate.log") pcap files for $2 TAP(s)"
    return 0
}

# tuntap_replay <work-dir> <engine> <taps> <loops> <timeout> [sets]
# Replay the generated sets and read every frame back (tun_tap_replay.py
# replay), printing the rerunnable command and the helper output. The output
# is kept in <work-dir>/replay.log. Returns the helper exit status: 0 every
# set passed, 1 a set failed or setup failed, 2 /dev/net/tun unusable, 3 usage.
tuntap_replay() {
    tr_helper="$TOOLS/tun_tap_replay.py"
    log_info "Replay: python3 $tr_helper replay --pcap-dir $1/pcap --engine $2 --taps $3 --loops $4 --timeout $5${6:+ --sets $6}"
    python3 "$tr_helper" replay --pcap-dir "$1/pcap" --engine "$2" --taps "$3" --loops "$4" \
        --timeout "$5" ${6:+--sets "$6"} >"$1/replay.log" 2>&1
    tr_rc=$?
    cat "$1/replay.log"
    return "$tr_rc"
}

# tuntap_replay_counts <replay-log>
# Parse a replay log into TUNTAP_PASS and TUNTAP_FAIL (RESULT lines),
# TUNTAP_LEAK (TAPs still present after close), TUNTAP_SUMMARY (the SUMMARY
# line), TUNTAP_FIRST_FAIL ("<set>: <reason>" of the first failed RESULT) and
# TUNTAP_ERROR (the first ERROR line, else the last line of the log).
# shellcheck disable=SC2034 # read by the calling run.sh
tuntap_replay_counts() {
    TUNTAP_PASS=$(grep -c '^RESULT .* status=PASS' "$1")
    TUNTAP_FAIL=$(grep -c '^RESULT .* status=FAIL' "$1")
    TUNTAP_LEAK=$(grep -c '^CLEANUP .* removed=no' "$1")
    TUNTAP_SUMMARY=$(grep '^SUMMARY ' "$1" | tail -n 1)
    TUNTAP_FIRST_FAIL=$(grep '^RESULT .* status=FAIL' "$1" | head -n 1 | sed 's/.* set=\([^ ]*\) .*reason=/\1: /')
    TUNTAP_ERROR=$(grep '^ERROR ' "$1" | head -n 1)
    [ -n "$TUNTAP_ERROR" ] || TUNTAP_ERROR=$(tail -n 1 "$1")
    grep '^RESULT .* status=FAIL' "$1" | head -n 10 | while IFS= read -r tc_line; do
        log_fail "$tc_line"
    done
    return 0
}

# tuntap_failure_state
# Print the TAP interface state and the kernel log tail after a failure.
tuntap_failure_state() {
    log_info "TUN/TAP state after the failure:"
    ip -s link show 2>&1 | grep -A5 'tktap' | sed 's/^/  | /'
    dmesg 2>/dev/null | tail -n 40 | sed 's/^/  | /'
    return 0
}

# tuntap_cleanup
# Remove the generated pcaps and helper logs after a run that recorded a PASS
# and no FAIL. Otherwise (a recorded FAIL, or an exit such as a generate
# failure or a signal before any PASS) keep them, so the printed replay
# command can be rerun. test_result_finalize runs this before it applies a
# FAIL passed to test_result_finish, so the counters decide, not that FAIL.
# The TAP interfaces are not persistent and go away with the descriptors.
tuntap_cleanup() {
    if [ -n "${TUNTAP_TMP_DIR:-}" ] && [ -d "$TUNTAP_TMP_DIR" ]; then
        if [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt 0 ] || [ "${TEST_RESULT_PASS_COUNT:-0}" -eq 0 ]; then
            log_info "Keeping $TUNTAP_TMP_DIR (pcaps, replay.log, kernel-log scans) for a rerun of the failed replay"
        else
            rm -rf "$TUNTAP_TMP_DIR"
        fi
    fi
    return 0
}
