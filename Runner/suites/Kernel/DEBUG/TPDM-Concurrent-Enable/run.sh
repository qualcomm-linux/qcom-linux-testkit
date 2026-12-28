#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Debug build validation of concurrent TPDM enable/disable: workers toggle
# distinct TPDMs at the same time (each must see its own state, idle TPDMs must
# stay disabled), then again under CPU load, then all workers contend on one
# TPDM, which must end disabled with a clean kernel log. The TPDMs are those
# feeding a TPDA input, with the sink their path reaches, chosen from the
# topology without trial enables.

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
. "$TOOLS/coresight_helper.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/coresight_common.sh"

TESTNAME="TPDM-Concurrent-Enable"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
mkdir -p "$OUT_DIR" || test_result_finish FAIL "Cannot create $OUT_DIR"
CS_DEVICES="${CS_BASE:-/sys/bus/coresight/devices}"

WORKERS=""
ITERATIONS=30
LOAD=1

usage() {
    cat <<EOT
Usage: $0 [--workers N] [--iterations N] [--load 0|1] [--help]

  --workers     concurrent workers (default: min(nproc, 8))
  --iterations  enable/disable cycles per worker and scenario (default $ITERATIONS)
  --load        1 runs the CPU-load scenario too (default $LOAD)
EOT
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --workers)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--workers needs a value"
            WORKERS=$2
            shift 2
            ;;
        --iterations)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--iterations needs a value"
            ITERATIONS=$2
            shift 2
            ;;
        --load)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--load needs a value"
            LOAD=$2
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
if [ -n "$WORKERS" ]; then
    if ! is_unsigned_number "$WORKERS" || [ "$WORKERS" -lt 2 ]; then
        test_result_finish FAIL "--workers must be an integer >= 2, got '$WORKERS'"
    fi
fi
if ! is_unsigned_number "$ITERATIONS" || [ "$ITERATIONS" -lt 1 ]; then
    test_result_finish FAIL "--iterations must be an integer >= 1, got '$ITERATIONS'"
fi
case "$LOAD" in
    0|1) ;;
    *) test_result_finish FAIL "--load must be 0 or 1, got '$LOAD'" ;;
esac

PIDS=""
LOAD_PIDS=""
sink=""
sink_name=""

stop_pids() {
    for sp in $1; do
        kill "$sp" 2>/dev/null || true
    done
    for sp in $1; do
        wait "$sp" 2>/dev/null || true
    done
}

# shellcheck disable=SC2317 # Invoked through TEST_RESULT_CLEANUP and the EXIT trap.
cleanup() {
    stop_pids "$PIDS"
    stop_pids "$LOAD_PIDS"
    PIDS=""
    LOAD_PIDS=""
    reset_devices
    cl_rc=0
    if [ -n "$sink" ]; then
        set_sink_state "$sink" "$sink_name" 0 || cl_rc=1
    fi
    coresight_module_unload || log_warn "The coresight-tpda module loaded by this test is still in use"
    return "$cl_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "TPDM concurrent enable test interrupted"' HUP INT TERM

log_info "Selection: CoreSight devices under $CS_DEVICES"
[ -d "$CS_DEVICES" ] || test_result_finish SKIP "No CoreSight bus at $CS_DEVICES; CONFIG_CORESIGHT not enabled or driver absent"

NT=0
for p in "$CS_DEVICES"/tpdm* "$CS_DEVICES"/coresight-tpdm*; do
    [ -f "$p/enable_source" ] && NT=$((NT + 1))
done
if [ "$NT" -eq 0 ]; then
    test_result_finish SKIP "No TPDM device with enable_source under $CS_DEVICES; TPDM absent from DT or driver not enabled"
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "Enabling TPDM sources needs root"

# A TPDM enables only when its output connection reaches the activated sink.
# The TPDA driver is a module that debug images do not autoload, so it is
# loaded first; the TPDMs and sink come from the topology, not from enabling
# every TPDM through every sink. Only TPDMs feeding a TPDA input with no
# TraceNoC downstream are enabled: enabling TPDMs routed through a TraceNoC
# one after another has reset glymur and sm8750.
prep_rc=0
coresight_tpdm_enable_prepare "$CS_DEVICES" /dev "$OUT_DIR" || prep_rc=$?
[ -z "$CORESIGHT_TPDM_NOTE" ] || log_info "TPDA driver: $CORESIGHT_TPDM_NOTE"
log_file_with_label tpdm-routes "$OUT_DIR/tpdm-routes.txt" 64
log_file_with_label tpdm-excluded "$OUT_DIR/tpdm-excluded.txt" 64
case "$prep_rc" in
    0) ;;
    1) test_result_finish SKIP "$CORESIGHT_TPDM_REASON, see tpdm-excluded above; this test enables only TPDMs feeding a TPDA" ;;
    *) test_result_finish FAIL "$CORESIGHT_TPDM_REASON, see tpdm-excluded above" ;;
esac
sink=$CORESIGHT_TPDM_SINK
sink_name=${sink##*/}
TPDMS=""
NT=0
while read -r rt_tpdm _rt_rest; do
    TPDMS="$TPDMS $CS_DEVICES/$rt_tpdm"
    NT=$((NT + 1))
done <"$OUT_DIR/tpdm-routes.txt"

NCPU=$(nproc 2>/dev/null || echo 2)
is_unsigned_number "$NCPU" || NCPU=2
if [ -z "$WORKERS" ]; then
    WORKERS=$NCPU
    [ "$WORKERS" -gt 8 ] && WORKERS=8
    [ "$WORKERS" -lt 2 ] && WORKERS=2
fi
log_info "Environment: nproc=$NCPU tpdm_count=$NT workers=$WORKERS iterations=$ITERATIONS load=$LOAD sink=$sink_name"
log_info "TPDMs:$TPDMS"

DMESG_DIR="$OUT_DIR/dmesg"
scan_dmesg_errors "$DMESG_DIR" 'tpdm|coresight' || true
base_err=0
[ -f "$DMESG_ERRORS" ] && base_err=$(wc -l <"$DMESG_ERRORS" | tr -d ' ')
log_info "Baseline tpdm/coresight kernel error lines: $base_err (dmesg access: ${DMESG_ACCESS_STATUS:-unknown})"

reset_devices
if ! set_sink_state "$sink" "$sink_name" 1; then
    test_result_finish FAIL "Cannot enable $sink_name sink for the concurrency test"
fi

# worker <id> <tpdm-dir> <result-file> <idle-list>
# Cycles enable/disable ITERATIONS times; writes "OK n" or "FAIL iter reason".
worker() {
    w_id=$1
    w_dev=$2
    w_out=$3
    w_idle=$4
    w_i=1
    while [ "$w_i" -le "$ITERATIONS" ]; do
        if ! echo 1 2>/dev/null >"$w_dev/enable_source"; then
            echo "FAIL $w_i enable write rejected" >"$w_out"
            return 1
        fi
        w_v=$(cat "$w_dev/enable_source" 2>/dev/null)
        if [ "$w_v" != "1" ]; then
            echo "FAIL $w_i enabled readback '$w_v'" >"$w_out"
            return 1
        fi
        for w_o in $w_idle; do
            w_v=$(cat "$w_o/enable_source" 2>/dev/null)
            if [ "$w_v" != "0" ]; then
                echo "FAIL $w_i idle $(basename "$w_o") enable_source '$w_v' while worker $w_id toggled" >"$w_out"
                return 1
            fi
        done
        if ! echo 0 2>/dev/null >"$w_dev/enable_source"; then
            echo "FAIL $w_i disable write rejected" >"$w_out"
            return 1
        fi
        w_v=$(cat "$w_dev/enable_source" 2>/dev/null)
        if [ "$w_v" != "0" ]; then
            echo "FAIL $w_i disabled readback '$w_v'" >"$w_out"
            return 1
        fi
        w_i=$((w_i + 1))
    done
    echo "OK $ITERATIONS" >"$w_out"
    return 0
}

# contender <tpdm-dir> <result-file>: same device, no readback assertion.
contender() {
    c_i=1
    c_wr=0
    while [ "$c_i" -le "$ITERATIONS" ]; do
        if echo 1 2>/dev/null >"$1/enable_source"; then
            c_wr=$((c_wr + 1))
        fi
        if echo 0 2>/dev/null >"$1/enable_source"; then
            c_wr=$((c_wr + 1))
        fi
        c_i=$((c_i + 1))
    done
    echo "OK $c_wr" >"$2"
}

# wait_all: wait for the workers in PIDS, bounded so a write that never
# returns still ends in a verdict (wait_pids_bounded stops the late ones).
# One enable/disable pair takes milliseconds; the bound allows 2 s each.
wait_all() {
    wa_rc=0
    wa_limit=$((ITERATIONS * 2 + 60))
    # shellcheck disable=SC2086 # PIDS is a list of pids.
    if ! wait_pids_bounded "$wa_limit" "$OUT_DIR/wait.status" $PIDS; then
        log_fail "Workers still running at the ${wa_limit}s bound were stopped: $(awk '$2 == 124 { printf "%s ", $1 }' "$OUT_DIR/wait.status")"
        wa_rc=1
    fi
    awk '$2 != 0 { bad = 1 } END { exit bad }' "$OUT_DIR/wait.status" || wa_rc=1
    PIDS=""
    return "$wa_rc"
}

# run_distinct <label>: one worker per TPDM (capped by WORKERS).
run_distinct() {
    rd_label=$1
    rd_n=$NT
    [ "$rd_n" -gt "$WORKERS" ] && rd_n=$WORKERS
    if [ "$rd_n" -lt 2 ]; then
        test_result_record SKIP "$rd_label: only $NT TPDM present, distinct-device concurrency needs at least 2"
        return 0
    fi
    rd_devs=""
    rd_idle=""
    rd_k=0
    for d in $TPDMS; do
        rd_k=$((rd_k + 1))
        if [ "$rd_k" -le "$rd_n" ]; then
            rd_devs="$rd_devs $d"
        else
            rd_idle="$rd_idle $d"
        fi
    done
    rd_k=0
    PIDS=""
    for d in $rd_devs; do
        rd_k=$((rd_k + 1))
        : >"$OUT_DIR/$rd_label.w$rd_k"
        worker "$rd_k" "$d" "$OUT_DIR/$rd_label.w$rd_k" "$rd_idle" &
        PIDS="$PIDS $!"
        log_info "$rd_label: worker $rd_k pid $! -> $(basename "$d")"
    done
    wait_all || true
    rd_bad=0
    rd_k=0
    for d in $rd_devs; do
        rd_k=$((rd_k + 1))
        rd_res=$(cat "$OUT_DIR/$rd_label.w$rd_k" 2>/dev/null)
        log_info "$rd_label: worker $rd_k $(basename "$d"): ${rd_res:-no result}"
        if [ "$rd_res" != "OK $ITERATIONS" ]; then
            rd_bad=1
            test_result_record FAIL "$rd_label: worker $rd_k on $(basename "$d") reported '${rd_res:-no result}', expected 'OK $ITERATIONS'"
        fi
    done
    for d in $TPDMS; do
        rd_v=$(cat "$d/enable_source" 2>/dev/null)
        if [ "$rd_v" != "0" ]; then
            rd_bad=1
            test_result_record FAIL "$rd_label: $(basename "$d") enable_source '$rd_v' after all workers finished, expected 0"
        fi
    done
    if [ "$rd_bad" -eq 0 ]; then
        test_result_record PASS "$rd_label: $rd_n workers x $ITERATIONS cycles on distinct TPDMs, all consistent, $NT TPDMs disabled at end"
    fi
}

run_distinct distinct

if [ "$LOAD" = "1" ]; then
    li=0
    while [ "$li" -lt "$NCPU" ]; do
        ( while :; do :; done ) &
        LOAD_PIDS="$LOAD_PIDS $!"
        li=$((li + 1))
    done
    log_info "loaded: started $NCPU CPU busy loops:$LOAD_PIDS"
    run_distinct loaded
    stop_pids "$LOAD_PIDS"
    LOAD_PIDS=""
else
    log_info "loaded scenario disabled by --load 0"
fi

# Contention: every worker hammers the first TPDM.
first=""
for d in $TPDMS; do
    first=$d
    break
done
k=0
PIDS=""
while [ "$k" -lt "$WORKERS" ]; do
    k=$((k + 1))
    : >"$OUT_DIR/contend.w$k"
    contender "$first" "$OUT_DIR/contend.w$k" &
    PIDS="$PIDS $!"
done
log_info "contend: $WORKERS workers on $(basename "$first"), pids$PIDS"
cw_bad=0
wait_all || cw_bad=1
k=0
while [ "$k" -lt "$WORKERS" ]; do
    k=$((k + 1))
    cr=$(cat "$OUT_DIR/contend.w$k" 2>/dev/null)
    log_info "contend: worker $k: ${cr:-no result}"
    case "$cr" in
        OK\ *) ;;
        *) cw_bad=1 ;;
    esac
done
drain=0
st=$(cat "$first/enable_source" 2>/dev/null)
while [ "$st" != "0" ] && [ "$drain" -lt 8 ]; do
    echo 0 2>/dev/null >"$first/enable_source"
    drain=$((drain + 1))
    st=$(cat "$first/enable_source" 2>/dev/null)
done
log_info "contend: final state '$st' after $drain extra disable writes"
if [ "$cw_bad" -ne 0 ]; then
    test_result_record FAIL "contend: a contender crashed or reported no result"
elif [ "$drain" -gt 0 ]; then
    # Every contender ends with a disable write, and the kernel keeps no
    # enable count for a TPDM (only software sources are counted), so the
    # last disable must leave it disabled. An enabled TPDM here is a kernel
    # state defect.
    echo "drain_writes=$drain device=$(basename "$first") final_state=$st" >"$OUT_DIR/contend.drain"
    if [ "$st" != "0" ]; then
        test_result_record FAIL "contend: $(basename "$first") stuck enabled after the contenders and $drain extra disables"
    else
        test_result_record FAIL "contend: $(basename "$first") was still enabled after every contender ended with a disable, $drain extra disable writes were needed"
    fi
else
    test_result_record PASS "contend: $WORKERS workers on one TPDM completed, the device is disabled after the last contender disable"
fi

# Device must still work after contention.
if echo 1 2>/dev/null >"$first/enable_source" && [ "$(cat "$first/enable_source" 2>/dev/null)" = "1" ] &&
    echo 0 2>/dev/null >"$first/enable_source" && [ "$(cat "$first/enable_source" 2>/dev/null)" = "0" ]; then
    test_result_record PASS "post-contention: $(basename "$first") still toggles"
else
    test_result_record FAIL "post-contention: $(basename "$first") no longer toggles cleanly"
fi

scan_dmesg_errors "$DMESG_DIR" 'tpdm|coresight' || true
end_err=0
[ -f "$DMESG_ERRORS" ] && end_err=$(wc -l <"$DMESG_ERRORS" | tr -d ' ')
log_info "Final tpdm/coresight kernel error lines: $end_err (baseline $base_err, dmesg access: ${DMESG_ACCESS_STATUS:-unknown})"
if [ "$end_err" -gt "$base_err" ]; then
    log_info "Kernel errors (last 20 lines):"
    tail -n 20 "$DMESG_ERRORS"
    test_result_record FAIL "Kernel log gained $((end_err - base_err)) tpdm/coresight error lines during the run, see $DMESG_ERRORS"
fi

test_result_finalize
rc=$?
exit "$rc"
