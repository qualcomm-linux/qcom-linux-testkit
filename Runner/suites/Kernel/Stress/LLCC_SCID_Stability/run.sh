#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_llcc.sh"

TESTNAME="LLCC_SCID_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/llcc-stab.XXXXXX") || test_result_finish "FAIL" "$TESTNAME: cannot create a work directory"
cleanup() {
    rm -rf "$WORK_DIR"
}
trap 'cleanup; test_result_finish "FAIL" "$TESTNAME interrupted by a signal"' HUP INT TERM

ITERATIONS=60
DURATION=0
INTERVAL_MS=200

usage() {
    cat <<USAGE
Usage: $0 [--iterations N] [--duration S] [--interval-ms N] [--help]

  --iterations N   Checks of every LLCC node, 1 to 100000 (default $ITERATIONS)
  --duration S     When > 0, run for S seconds instead of a fixed count (default $DURATION)
  --interval-ms N  Pause between iterations, 0 to 10000 (default $INTERVAL_MS)
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--duration|--interval-ms)
            [ "$#" -ge 2 ] || test_result_finish "FAIL" "$TESTNAME: $1 needs a value"
            case "$1" in
                --iterations) ITERATIONS="$2" ;;
                --duration) DURATION="$2" ;;
                --interval-ms) INTERVAL_MS="$2" ;;
            esac
            shift 2
            ;;
        --help|-h)
            usage
            test_result_finish "SKIP" "$TESTNAME: usage printed"
            ;;
        *)
            usage
            test_result_finish "FAIL" "$TESTNAME: unknown option: $1"
            ;;
    esac
done
for v in "$ITERATIONS" "$DURATION" "$INTERVAL_MS"; do
    if ! is_unsigned_number "$v"; then
        test_result_finish "FAIL" "$TESTNAME: option values must be unsigned integers, got '$v'"
    fi
done
if [ "$ITERATIONS" -lt 1 ] || [ "$ITERATIONS" -gt 100000 ] || [ "$INTERVAL_MS" -gt 10000 ]; then
    test_result_finish "FAIL" "$TESTNAME: --iterations must be 1..100000 and --interval-ms 0..10000"
fi

ensure_reasonable_clock || true
wait_for_time_sync || true
log_info "Starting $TESTNAME: iterations=$ITERATIONS duration=${DURATION}s interval=${INTERVAL_MS}ms (Yocto base and overlay)"

nodes_file="$WORK_DIR/nodes"
if ! llcc_discover_nodes "$nodes_file"; then
    cleanup
    test_result_finish "SKIP" "$TESTNAME SKIP: no enabled qcom,*-llcc node in the runtime device tree"
fi

state_now() {
    : >"$1"
    while IFS= read -r sn_node; do
        [ -n "$sn_node" ] || continue
        llcc_state_line "$sn_node" >>"$1"
    done <"$nodes_file"
}

fd_count() {
    set -- /proc/$$/fd/*
    printf '%s\n' "$#"
}

mem_avail() {
    awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null
}

state_now "$WORK_DIR/baseline"
log_info "[LLCC-BASELINE] $(tr '\n' '|' <"$WORK_DIR/baseline")"
if grep -q 'driver=unbound' "$WORK_DIR/baseline"; then
    test_result_record "FAIL" "LLCC provider is unbound at start: $(grep 'driver=unbound' "$WORK_DIR/baseline" | head -n 1)"
    cleanup
    test_result_finish
fi

edac_counters_snapshot "$WORK_DIR/edac.before" || log_info "[LLCC-EDAC] no EDAC counters exposed"
fd0=$(fd_count)
mem0=$(mem_avail)
t0=$(get_monotonic_seconds)
iter=0
bad_iter=0
first_bad=""
while :; do
    iter=$((iter + 1))
    state_now "$WORK_DIR/cur"
    if cmp -s "$WORK_DIR/cur" "$WORK_DIR/baseline"; then
        verdict=same
    else
        verdict=CHANGED
        bad_iter=$((bad_iter + 1))
        if [ -z "$first_bad" ]; then
            first_bad="iteration $iter: $(tr '\n' '|' <"$WORK_DIR/cur") expected $(tr '\n' '|' <"$WORK_DIR/baseline")"
        fi
    fi
    if [ "$iter" -le 5 ] || [ $((iter % 20)) -eq 0 ] || [ "$verdict" = CHANGED ]; then
        log_info "[LLCC-ITER] $iter state=$verdict fds=$(fd_count) memavail_kb=$(mem_avail)"
    fi
    if [ "$DURATION" -gt 0 ]; then
        [ $(( $(get_monotonic_seconds) - t0 )) -lt "$DURATION" ] || break
    else
        [ "$iter" -lt "$ITERATIONS" ] || break
    fi
    if [ "$INTERVAL_MS" -gt 0 ]; then
        sleep "$(awk -v ms="$INTERVAL_MS" 'BEGIN { printf "%.3f", ms / 1000 }')"
    fi
done
fd1=$(fd_count)
mem1=$(mem_avail)
log_info "[LLCC-SUMMARY] iterations=$iter changed=$bad_iter fds=$fd0->$fd1 memavail_kb=$mem0->$mem1 elapsed=$(( $(get_monotonic_seconds) - t0 ))s"

if [ "$bad_iter" -gt 0 ]; then
    test_result_record "FAIL" "LLCC state changed in $bad_iter of $iter iteration(s), first: $first_bad"
else
    test_result_record "PASS" "LLCC provider state and register layout were stable in all $iter iteration(s)"
fi
if [ "$fd1" -gt "$fd0" ]; then
    test_result_record "FAIL" "open file descriptors of the test grew from $fd0 to $fd1 over $iter iteration(s)"
fi

if [ -s "$WORK_DIR/edac.before" ]; then
    edac_counters_snapshot "$WORK_DIR/edac.after" || true
    edac_counters_new_errors "$WORK_DIR/edac.before" "$WORK_DIR/edac.after" "$WORK_DIR/edac.new" || true
    log_info "[LLCC-EDAC] new CE=$EDAC_NEW_CE new UE=$EDAC_NEW_UE gone=$EDAC_GONE"
    if [ "$EDAC_NEW_UE" -gt 0 ] || [ "$EDAC_GONE" -gt 0 ]; then
        test_result_record "FAIL" "EDAC counters changed: new UE=$EDAC_NEW_UE gone=$EDAC_GONE: $(cat "$WORK_DIR/edac.new" "$WORK_DIR/edac.new.gone" 2>/dev/null | head -n 2 | tr '\n' '|')"
    elif [ "$EDAC_NEW_CE" -gt 0 ]; then
        log_warn "correctable EDAC errors grew by $EDAC_NEW_CE"
    fi
fi

scan_dmesg_errors "$SCRIPT_DIR" "qcom-llcc|llcc" "EDAC device registered|polling mode|-517|EPROBE_DEFER|deferred probe" || true
if [ -s "$SCRIPT_DIR/dmesg_errors.log" ]; then
    test_result_record "FAIL" "LLCC errors in the kernel log: $(head -n 1 "$SCRIPT_DIR/dmesg_errors.log")"
fi

cleanup
test_result_finish
