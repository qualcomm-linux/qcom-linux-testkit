#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate Armv9 Embedded Trace Extension (ETE) support: every registered
# ete<cpu> CoreSight source reports the ETE architecture in TRCDEVARCH, every
# enabled arm,embedded-trace-extension node has a source, and a sysfs capture
# from one ETE holds a framed stream for its trace ID that starts with an ETE
# alignment synchronization packet.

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
. "$TOOLS/coresight_common.sh"

TESTNAME="ETE-Trace-Capture"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"
SOURCE=""

usage() {
    cat <<EOF
Usage: $0 [--source eteN] [--help]

  --source  ETE CoreSight source to capture from, for example ete0. By
            default the first ETE on a schedulable CPU with a readable sink
            is used.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --source)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--source needs a value"
            SOURCE=$2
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
case "$SOURCE" in
    ''|ete[0-9]|ete[0-9][0-9]|ete[0-9][0-9][0-9]) ;;
    *) test_result_finish FAIL "--source must name an ETE device such as ete0, got '$SOURCE'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat readlink taskset wc sort; then
    test_result_finish SKIP "Image-provided utilities for ETE validation are unavailable (awk od cat readlink taskset wc sort)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
trap 'test_result_finish FAIL "ETE capture interrupted, inspect restoration evidence in $OUT_DIR"' HUP INT TERM

if [ ! -d "$CS_ROOT" ]; then
    reason=$(coresight_bus_absent_reason)
    case $? in
        1) test_result_finish FAIL "$reason" ;;
        *) test_result_finish SKIP "$reason" ;;
    esac
fi
LOG_MARK=$(kernel_log_mark || printf '0\n')

# ETE is identified by the registered trace unit, not by the device-tree
# compatible: the etm4x driver names a unit ete<cpu> when its TRCDEVARCH
# reports the ETE architecture, which also covers memory-mapped trace units
# described as arm,primecell (for example Glymur).
coresight_cpu_sources "$CS_ROOT" >"$OUT_DIR/cpu-sources.txt"
: >"$OUT_DIR/cpu-arch.txt"
while read -r name cpu; do
    arch=$(coresight_source_arch "$CS_ROOT/$name") || arch="unreadable -"
    printf '%s %s %s\n' "$name" "$cpu" "$arch" >>"$OUT_DIR/cpu-arch.txt"
done <"$OUT_DIR/cpu-sources.txt"
ete_count=$(awk '$1 ~ /^ete[0-9]+$/' "$OUT_DIR/cpu-arch.txt" | wc -l | tr -d ' ')
dt_list_compatible_nodes 'arm,embedded-trace-extension' fixed >"$OUT_DIR/ete-dt-nodes.txt" || true
dt_count=$(awk 'NF' "$OUT_DIR/ete-dt-nodes.txt" | wc -l | tr -d ' ')
log_info "CPU trace sources on schedulable CPUs: $(awk '{ printf "%s=%s ", $1, $3 }' "$OUT_DIR/cpu-arch.txt"), enabled arm,embedded-trace-extension DT nodes: $dt_count"

if [ "$ete_count" -eq 0 ]; then
    [ -s "$OUT_DIR/cpu-arch.txt" ] ||
        test_result_finish FAIL "The CoreSight bus has no CPU trace source on a schedulable CPU (no ete or etm device with a cpu attribute), see $CS_ROOT"
    if awk '$3 == "ete" { found = 1 } END { exit !found }' "$OUT_DIR/cpu-arch.txt"; then
        test_result_finish FAIL "No ete device is registered, but $(awk '$3 == "ete" { printf "%s ", $1 }' "$OUT_DIR/cpu-arch.txt")report the ETE architecture in TRCDEVARCH, see $OUT_DIR/cpu-arch.txt"
    fi
    if awk '$3 != "etmv4" { found = 1 } END { exit !found }' "$OUT_DIR/cpu-arch.txt"; then
        test_result_finish FAIL "No ete device is registered and the CPU trace architecture cannot be confirmed as ETMv4: $(awk '$3 != "etmv4" { printf "%s=%s %s; ", $1, $3, $4 }' "$OUT_DIR/cpu-arch.txt")see $OUT_DIR/cpu-arch.txt"
    fi
    if [ "$dt_count" -gt 0 ]; then
        test_result_finish FAIL "The device tree has $dt_count enabled arm,embedded-trace-extension nodes, but every registered CPU trace source reports ETMv4 in TRCDEVARCH, see $OUT_DIR/cpu-arch.txt"
    fi
    test_result_finish SKIP "This SoC has no ETE: all $(wc -l <"$OUT_DIR/cpu-arch.txt" | tr -d ' ') CPU trace sources are ETMv4 by TRCDEVARCH ($(awk 'NR == 1 { printf "%s %s", $1, $4 }' "$OUT_DIR/cpu-arch.txt"), ...), ETMv4 capture is covered by etm_trace"
fi

ete_devs=""
while read -r name cpu arch devarch; do
    case "$name" in
        ete[0-9]*)
            if [ "$arch" = ete ]; then
                ete_devs="$ete_devs $name"
            else
                test_result_record FAIL "$name (CPU $cpu) TRCDEVARCH $devarch does not report the ETE architecture ($arch)"
            fi
            ;;
        *)
            if [ "$arch" = ete ]; then
                test_result_record FAIL "$name (CPU $cpu) reports the ETE architecture in TRCDEVARCH $devarch, but the etm4x driver did not register it as ete$cpu"
            fi
            ;;
    esac
done <"$OUT_DIR/cpu-arch.txt"

# Supporting evidence: every enabled arm,embedded-trace-extension node must
# have registered a CoreSight source.
offline_cpus=$(cat /sys/devices/system/cpu/offline 2>/dev/null || true)
missing=0
while IFS= read -r node; do
    [ -n "$node" ] || continue
    if ! dev=$(coresight_device_for_dt_node "$CS_ROOT" "$node"); then
        missing=$((missing + 1))
        log_warn "Enabled ETE node $node has no CoreSight device"
        continue
    fi
    case "${dev##*/}" in
        ete[0-9]*) ;;
        *) test_result_record FAIL "ETE node ${node##*/} registered as ${dev##*/}, the etm4x driver did not identify it as ETE" ;;
    esac
done <"$OUT_DIR/ete-dt-nodes.txt"
if [ "$missing" -gt 0 ]; then
    if [ -n "$offline_cpus" ]; then
        log_warn "$missing ETE nodes have no CoreSight device while CPUs $offline_cpus are offline, they register when their CPU comes online"
    else
        test_result_record FAIL "$missing of $dt_count enabled ETE nodes have no CoreSight device with every CPU online, CONFIG_CORESIGHT_SOURCE_ETM4X=$(kernel_config_state CONFIG_CORESIGHT_SOURCE_ETM4X 2>/dev/null || printf 'unknown')"
    fi
fi
[ -n "$ete_devs" ] || test_result_finish FAIL "No registered ete source reports the ETE architecture in TRCDEVARCH, see $OUT_DIR/cpu-arch.txt"
test_result_record PASS "ETE sources registered with the ETE architecture by TRCDEVARCH:$ete_devs"

for name in $ete_devs; do
    if [ -e "$CS_ROOT/trbe${name#ete}" ]; then
        log_info "$name also has trbe${name#ete}, which is used only by perf and is not exercised here"
    fi
done

if [ -n "$SOURCE" ]; then
    case " $ete_devs " in
        *" $SOURCE "*) ;;
        *) test_result_finish FAIL "--source $SOURCE is not a validated ETE source (available:$ete_devs)" ;;
    esac
    candidates=$SOURCE
else
    candidates=$ete_devs
fi

capture_skip=""
# shellcheck disable=SC2086 # Space-separated device names.
coresight_capture "$CS_ROOT" /dev "$OUT_DIR" "$(printf '%s ' $candidates)" >"$OUT_DIR/capture.log" 2>&1
capture_rc=$?
cat "$OUT_DIR/capture.log"
case "$capture_rc" in
    0)
        source_path=$(cut -d'|' -f1 "$OUT_DIR/route.txt")
        source_name=${source_path##*/}
        trace_id_hex=$(cat "$OUT_DIR/traceid.txt" 2>/dev/null || true)
        if [ -z "$trace_id_hex" ]; then
            test_result_record FAIL "$source_name did not report a trace ID through mgmt/trctraceid while enabled"
        else
            trace_id=$((trace_id_hex))
            coresight_frame_id_bytes "$OUT_DIR/trace.bin" >"$OUT_DIR/trace-ids.txt"
            coresight_frame_stream "$OUT_DIR/trace.bin" "$trace_id" >"$OUT_DIR/ete-stream.txt"
            stream_bytes=$(wc -l <"$OUT_DIR/ete-stream.txt" | tr -d ' ')
            log_info "Trace IDs in capture: $(tr '\n' ';' <"$OUT_DIR/trace-ids.txt"), $source_name ID $trace_id_hex has $stream_bytes bytes"
            if [ "$stream_bytes" -eq 0 ]; then
                test_result_record FAIL "Capture from $source_name holds no data for its trace ID $trace_id_hex, see $OUT_DIR/trace.bin"
            elif coresight_stream_has_async "$OUT_DIR/ete-stream.txt"; then
                test_result_record PASS "$source_name trace ($stream_bytes bytes for ID $trace_id_hex) contains an alignment synchronization packet"
            else
                test_result_record FAIL "$source_name stream for trace ID $trace_id_hex has no alignment synchronization packet, see $OUT_DIR/ete-stream.txt"
            fi
        fi
        ;;
    4)
        capture_skip="No ETE trace was captured: $(tail -n 1 "$OUT_DIR/capture.log"), see $OUT_DIR/capture.log"
        test_result_record SKIP "$capture_skip"
        ;;
    *)
        test_result_record FAIL "ETE trace capture failed, see $OUT_DIR/capture.log"
        ;;
esac

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        test_result_record FAIL "Kernel logged CoreSight errors during the test, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
        log_file_with_label "kernel-fault" "$OUT_DIR/kernel-faults.log" 40
    fi
else
    log_warn "Kernel log is unavailable, trace driver messages during the test were not checked"
fi

# The registration PASS alone does not validate ETE trace.
[ -z "$capture_skip" ] || test_result_finish_skip_unless_failed "$capture_skip"
test_result_finish
