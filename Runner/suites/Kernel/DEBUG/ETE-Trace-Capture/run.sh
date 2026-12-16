#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate Armv9 Embedded Trace Extension (ETE) support: every enabled ETE
# device-tree node registers an ete<cpu> CoreSight source that reports the ETE
# architecture, and a sysfs capture from one ETE holds a framed stream for its
# trace ID that starts with an ETE alignment synchronization packet.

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
# TRCDEVARCH architect, archid and present fields for ETE (ARCHVER 5).
ETE_DEVARCH_MASK=$((0xFFE00000 | 0x100000 | 0xFFFF))
ETE_DEVARCH_VALUE=$((0x47705A13))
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

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat readlink taskset wc; then
    test_result_finish SKIP "Image-provided utilities for ETE validation are unavailable (awk od cat readlink taskset wc)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
trap 'test_result_finish FAIL "ETE capture interrupted, inspect restoration evidence in $OUT_DIR"' HUP INT TERM

dt_list_compatible_nodes 'arm,embedded-trace-extension' fixed >"$OUT_DIR/ete-dt-nodes.txt" || true
dt_count=$(awk 'NF' "$OUT_DIR/ete-dt-nodes.txt" | wc -l | tr -d ' ')
if [ "$dt_count" -eq 0 ]; then
    test_result_finish SKIP "The runtime device tree has no enabled arm,embedded-trace-extension node, CPU trace on this SoC is ETMv4 and is covered by etm_trace"
fi
log_info "Enabled ETE DT nodes: $dt_count"
[ -d "$CS_ROOT" ] ||
    test_result_finish FAIL "ETE DT nodes exist but $CS_ROOT is missing, CONFIG_CORESIGHT_SOURCE_ETM4X=$(kernel_config_state CONFIG_CORESIGHT_SOURCE_ETM4X 2>/dev/null || printf 'unknown')"
LOG_MARK=$(kernel_log_mark || printf '0\n')

offline_cpus=$(cat /sys/devices/system/cpu/offline 2>/dev/null || true)
ete_devs=""
missing=0
while IFS= read -r node; do
    [ -n "$node" ] || continue
    if ! dev=$(coresight_device_for_dt_node "$CS_ROOT" "$node"); then
        missing=$((missing + 1))
        log_warn "Enabled ETE node $node has no CoreSight device"
        continue
    fi
    name=${dev##*/}
    case "$name" in
        ete[0-9]*) ;;
        *)
            test_result_record FAIL "ETE node ${node##*/} registered as $name, the etm4x driver did not identify it as ETE"
            continue
            ;;
    esac
    devarch=$(cat "$dev/mgmt/trcdevarch" 2>/dev/null || true)
    if [ -z "$devarch" ]; then
        test_result_record FAIL "$name does not expose a readable mgmt/trcdevarch register"
        continue
    fi
    if [ $((devarch & ETE_DEVARCH_MASK)) -ne "$ETE_DEVARCH_VALUE" ]; then
        test_result_record FAIL "$name TRCDEVARCH $devarch does not report the ETE architecture (expected $(printf '0x%x' "$ETE_DEVARCH_VALUE") under mask $(printf '0x%x' "$ETE_DEVARCH_MASK"))"
        continue
    fi
    printf '%s %s %s\n' "$name" "$devarch" "$node" >>"$OUT_DIR/ete-devices.txt"
    ete_devs="$ete_devs $name"
done <"$OUT_DIR/ete-dt-nodes.txt"

if [ "$missing" -gt 0 ]; then
    if [ -n "$offline_cpus" ]; then
        log_warn "$missing ETE nodes have no CoreSight device while CPUs $offline_cpus are offline, they register when their CPU comes online"
    else
        test_result_record FAIL "$missing of $dt_count enabled ETE nodes have no CoreSight device with every CPU online, CONFIG_CORESIGHT_SOURCE_ETM4X=$(kernel_config_state CONFIG_CORESIGHT_SOURCE_ETM4X 2>/dev/null || printf 'unknown')"
    fi
fi
[ -n "$ete_devs" ] || test_result_finish FAIL "No ETE CoreSight source reports the ETE architecture, see $OUT_DIR"
test_result_record PASS "ETE sources registered with the ETE architecture:$ete_devs"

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
        test_result_record SKIP "No idle ETE source on a schedulable CPU reaches a sysfs-readable sink, see $OUT_DIR/capture.log"
        ;;
    *)
        test_result_record FAIL "ETE trace capture failed, see $OUT_DIR/capture.log"
        ;;
esac

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    {
        grep -E 'Unable to handle kernel|Oops|BUG:' "$OUT_DIR/kernel-during-test.log"
        grep -Ei '(coresight|ete[0-9]|etm4|tmc).*(error|fail|timeout)' "$OUT_DIR/kernel-during-test.log"
    } >"$OUT_DIR/kernel-faults.log"
    if [ -s "$OUT_DIR/kernel-faults.log" ]; then
        test_result_record FAIL "Kernel logged trace errors during the test, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, trace driver messages during the test were not checked"
fi

test_result_finish
