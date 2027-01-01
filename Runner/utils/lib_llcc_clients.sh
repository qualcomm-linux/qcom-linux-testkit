#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Helpers shared by the LLCC client suites: slice counter discovery and
# sampling, CPU memory client, Weston display client and phased runs.
# Callers set OUT_DIR, DURATION, MEM_MB, INTERFACE, SLICE_LIST, CPU_PID and DISP_PID.

# shellcheck disable=SC2034 # Variables are read by the sourcing suite.
CPU_PID=""
DISP_PID=""

# stop_clients
# Stop the CPU and display clients, a client that is already gone is clean.
stop_clients() {
    for sc_pid in $CPU_PID $DISP_PID; do
        [ -n "$sc_pid" ] || continue
        kill "$sc_pid" 2>/dev/null || true
        wait "$sc_pid" 2>/dev/null || true
    done
    pkill -f "llcc_cpu_client" 2>/dev/null || true
    pkill memtester 2>/dev/null || true
    pkill weston-simple-egl 2>/dev/null || true
    pkill weston-simple-shm 2>/dev/null || true
    sc_n=0
    while clients_running && [ "$sc_n" -lt 10 ]; do
        sleep 1
        sc_n=$((sc_n + 1))
    done
    CPU_PID=""
    DISP_PID=""
}

# clients_running
# Return 0 while a memtester, python memory client or Weston simple client
# process is alive.
clients_running() {
    command -v pgrep >/dev/null 2>&1 || return 1
    pgrep -x memtester >/dev/null 2>&1 && return 0
    pgrep -f llcc_cpu_client >/dev/null 2>&1 && return 0
    pgrep -f weston-simple >/dev/null 2>&1 && return 0
    return 1
}


# find_slice_files
# Print the LLCC slice status, usage or perfmon files, one per line.
find_slice_files() {
    if [ "$INTERFACE" != auto ]; then
        if [ -d "$INTERFACE" ]; then
            find "$INTERFACE" -type f 2>/dev/null
        elif [ -f "$INTERFACE" ]; then
            printf '%s\n' "$INTERFACE"
        fi
        return 0
    fi
    for fsf_root in /sys/kernel/debug /sys/devices/platform /sys/devices/system; do
        [ -d "$fsf_root" ] || continue
        find "$fsf_root" -maxdepth 6 -type f -path '*llcc*' 2>/dev/null
    done | grep -Ei '(slice|usage|status|counter|perfmon|activ|hit|miss)' |
        grep -Evi '(uevent|/power/|edac|ce_count|ue_count|/driver/)' | sort -u
}

# counter_sum <file>
# Print the sum of the decimal numbers in <file>, or nothing when it has none.
counter_sum() {
    awk '
        { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+$/) { s += $i; n++ } }
        END { if (n > 0) printf "%.0f\n", s }' "$1" 2>/dev/null
}

# snapshot <out-file>
# Write "<file> <sum>" for every slice file that is readable and numeric.
snapshot() {
    : >"$1"
    while IFS= read -r sn_f; do
        [ -n "$sn_f" ] || continue
        sn_v=$(counter_sum "$sn_f")
        [ -n "$sn_v" ] && printf '%s %s\n' "$sn_f" "$sn_v" >>"$1"
    done <"$SLICE_LIST"
}

# start_cpu_client <phase>
# Start the CPU memory client in the background. The memtester exit status is
# written to $OUT_DIR/cpu_client_<phase>.rc when it ends on its own.
start_cpu_client() {
    rm -f "$OUT_DIR/cpu_client_$1.rc"
    if command -v memtester >/dev/null 2>&1; then
        log_info "CPU client: memtester ${MEM_MB}M 1 pass, timeout $((DURATION + 5))s, log $OUT_DIR/memtester_$1.log"
        (
            memtester_run "$((DURATION + 5))" "$OUT_DIR/memtester_$1.log" "$MEM_MB"
            printf '%s\n' "$?" >"$OUT_DIR/cpu_client_$1.rc"
        ) &
    elif command -v python3 >/dev/null 2>&1; then
        log_info "CPU client: python3 memory eater llcc_cpu_client ${MEM_MB}M for $((DURATION + 5))s"
        python3 - "$MEM_MB" "$((DURATION + 5))" llcc_cpu_client >"$OUT_DIR/cpu_client_$1.log" 2>&1 <<'PYEOF' &
import sys, time
mb = int(sys.argv[1])
end = time.monotonic() + int(sys.argv[2])
buf = bytearray(mb << 20)
step = 4096
while time.monotonic() < end:
    for off in range(0, len(buf), step * 16):
        buf[off] = (buf[off] + 1) & 0xFF
        if time.monotonic() >= end:
            break
PYEOF
    else
        return 1
    fi
    CPU_PID=$!
    return 0
}

start_display_client() {
    if command -v weston-simple-egl >/dev/null 2>&1; then
        sd_bin=weston-simple-egl
    elif command -v weston-simple-shm >/dev/null 2>&1; then
        sd_bin=weston-simple-shm
    else
        return 1
    fi
    log_info "Display client: $sd_bin XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR WAYLAND_DISPLAY=$WAYLAND_DISPLAY timeout $((DURATION + 5))s"
    timeout "$((DURATION + 5))" "$sd_bin" >"$OUT_DIR/display_client.log" 2>&1 &
    DISP_PID=$!
    return 0
}

# run_phase <name> <cpu 0|1> <display 0|1>
# Run the selected clients for $DURATION seconds (none for the idle baseline)
# and write the counter growth per slice file to $OUT_DIR/growth_<name>.txt as
# "<file> <before> <after>". Returns 1 after stopping every client when a
# client cannot start.
run_phase() {
    rp_name=$1
    log_info "Phase $rp_name: cpu=$2 display=$3 duration=${DURATION}s"
    snapshot "$OUT_DIR/before_$rp_name.txt"
    if [ "$2" = 1 ]; then
        if ! start_cpu_client "$rp_name"; then
            stop_clients
            test_result_record FAIL "CPU client failed to start in phase $rp_name"
            return 1
        fi
    fi
    if [ "$3" = 1 ]; then
        if ! start_display_client; then
            stop_clients
            test_result_record FAIL "display client failed to start in phase $rp_name"
            return 1
        fi
    fi
    rp_end=$(( $(get_monotonic_seconds) + DURATION ))
    rp_cpu_early=""
    while [ "$(get_monotonic_seconds)" -lt "$rp_end" ]; do
        sleep 1
        if [ "$2" = 1 ] && [ -z "$rp_cpu_early" ] && ! kill -0 "$CPU_PID" 2>/dev/null; then
            rp_cpu_early=$(( DURATION - (rp_end - $(get_monotonic_seconds)) ))
            log_info "CPU client ended after ${rp_cpu_early}s of ${DURATION}s in phase $rp_name, the phase keeps running"
        fi
    done
    snapshot "$OUT_DIR/after_$rp_name.txt"
    rp_disp_alive=1
    if [ "$3" = 1 ]; then
        kill -0 "$DISP_PID" 2>/dev/null || rp_disp_alive=0
    fi
    stop_clients
    if [ "$3" = 1 ] && [ "$rp_disp_alive" = 0 ]; then
        test_result_record FAIL "display client exited before the end of phase $rp_name: $(tail -n 3 "$OUT_DIR/display_client.log" 2>/dev/null | tr '\n' ' ')"
    fi
    if [ "$2" = 1 ]; then
        rp_log="$OUT_DIR/memtester_$rp_name.log"
        [ -s "$rp_log" ] || rp_log="$OUT_DIR/cpu_client_$rp_name.log"
        rp_rc=$(cat "$OUT_DIR/cpu_client_$rp_name.rc" 2>/dev/null)
        log_info "CPU client phase $rp_name: exit status=${rp_rc:-none (stopped at phase end)} log tail: $(tail -n 2 "$rp_log" 2>/dev/null | tr '\n' ' ')"
        if grep -q 'FAILURE\|Traceback' "$rp_log" 2>/dev/null; then
            test_result_record FAIL "CPU client reported an error in phase $rp_name: $(grep -m 1 'FAILURE\|Traceback' "$rp_log")"
        elif [ -n "$rp_rc" ] && [ "$rp_rc" != 0 ] && [ "$rp_rc" != 124 ]; then
            test_result_record FAIL "CPU client exited with status $rp_rc in phase $rp_name${rp_cpu_early:+ after ${rp_cpu_early}s}: $(tail -n 2 "$rp_log" 2>/dev/null | tr '\n' ' ')"
        fi
    fi
    awk 'NR == FNR { b[$1] = $2; next }
         ($1 in b) { printf "%s %s %s\n", $1, b[$1], $2 }' \
        "$OUT_DIR/before_$rp_name.txt" "$OUT_DIR/after_$rp_name.txt" >"$OUT_DIR/growth_$rp_name.txt"
    log_info "Phase $rp_name counters (file before after):"
    head -n 40 "$OUT_DIR/growth_$rp_name.txt" | while IFS= read -r rp_l; do log_info "  $rp_l"; done
    return 0
}

# driven_list <phase>
# Print the files whose growth in <phase> exceeds twice their growth in the
# idle phase (growth_idle.txt, same duration and Weston, no client), so a
# counter that ticks on its own is not attributed to the client. A file with
# no idle growth counts when it grew at all. Prints each file's idle and
# phase delta to the log.
driven_list() {
    awk -v phase="$1" '
        NR == FNR { idle[$1] = $3 - $2; next }
        {
            d = $3 - $2
            i = ($1 in idle) ? idle[$1] : 0
            v = (d > 0 && d > 2 * i) ? "driven" : "not-driven"
            printf "LLCC-DELTA %s idle=%d %s=%d %s\n", $1, i, phase, d, v > "/dev/stderr"
            if (v == "driven") print $1
        }' "$OUT_DIR/growth_idle.txt" "$OUT_DIR/growth_$1.txt" 2>"$OUT_DIR/delta_$1.txt" | sort -u
    head -n 40 "$OUT_DIR/delta_$1.txt" | while IFS= read -r dl_l; do log_info "  $dl_l" >&2; done
}

# llcc_prereqs
# Check the LLCC node, slice interface, display, clients and memory, and
# resolve MEM_MB. Returns 1 with LLCC_SKIP_REASON set, and LLCC_SKIP_REQ=1
# when the missing item is one that --required turns into FAIL, else 0.
llcc_prereqs() {
    # shellcheck disable=SC2034 # Read by the sourcing suite.
    LLCC_SKIP_REQ=0
    if ! dt_list_compatible_nodes '(^|[[:space:]])qcom,[[:alnum:]_-]+-llcc([[:space:]]|$)' regex >"$OUT_DIR/llcc_nodes.txt" 2>/dev/null; then
        LLCC_SKIP_REASON="no enabled Qualcomm LLCC node in the runtime device tree"
        return 1
    fi
    # --required applies to the slice interface and the display only.
    LLCC_SKIP_REQ=$REQUIRED
    find_slice_files >"$SLICE_LIST"
    snapshot "$OUT_DIR/probe.txt"
    if [ ! -s "$OUT_DIR/probe.txt" ]; then
        log_info "LLCC slice interface search covered debugfs (/sys/kernel/debug), /sys/devices/platform and /sys/devices/system, candidates: $(wc -l <"$SLICE_LIST")"
        LLCC_SKIP_REASON="no LLCC slice status or perfmon file with numeric counters exists (upstream llcc-qcom exposes none; missing node: debugfs or sysfs *llcc* slice/usage/perfmon file)"
        return 1
    fi
    log_info "LLCC slice files with numeric counters: $(wc -l <"$OUT_DIR/probe.txt")"
    head -n 40 "$OUT_DIR/probe.txt" | while IFS= read -r pl; do log_info "  $pl"; done
    awk '{ print $1 }' "$OUT_DIR/probe.txt" >"$SLICE_LIST"
    if ! display_any_attached; then
        LLCC_SKIP_REASON="no connected display connector in /sys/class/drm"
        return 1
    fi
    log_info "Display: $(display_connected_summary 2>/dev/null)"
    if ! command -v weston-simple-egl >/dev/null 2>&1 && ! command -v weston-simple-shm >/dev/null 2>&1; then
        LLCC_SKIP_REASON="no Wayland display client (weston-simple-egl or weston-simple-shm) is installed"
        return 1
    fi
    if ! weston_pick_env_or_start "LLCC"; then
        LLCC_SKIP_REASON="no usable Weston compositor for the display client"
        return 1
    fi
    LLCC_SKIP_REQ=0
    if ! command -v memtester >/dev/null 2>&1 && ! command -v python3 >/dev/null 2>&1; then
        LLCC_SKIP_REASON="no memory client: neither memtester nor python3 is installed"
        return 1
    fi
    if [ "$MEM_MB" = auto ]; then
        llcc_kb=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null)
        if [ -z "$llcc_kb" ]; then
            LLCC_SKIP_REASON="MemAvailable is not readable in /proc/meminfo"
            return 1
        fi
        MEM_MB=$((llcc_kb / 2048))
        [ "$MEM_MB" -gt 1024 ] && MEM_MB=1024
    fi
    if [ "$MEM_MB" -lt 16 ]; then
        LLCC_SKIP_REASON="not enough free memory for the CPU client: ${MEM_MB} MB"
        return 1
    fi
    log_info "CPU client memory: ${MEM_MB} MB"
    return 0
}
