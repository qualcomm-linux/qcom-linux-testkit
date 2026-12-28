#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Debug build validation of sustained TPDM enable/disable: every iteration
# enables and disables every TPDM feeding a TPDA input (chosen with its sink
# from the topology, without trial enables) and checks readback, while the
# run tracks
# MemAvailable, open file descriptors, process count and tpdm/coresight kernel
# errors. The first failing iteration is reported.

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

TESTNAME="TPDM-Enable-Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
mkdir -p "$OUT_DIR" || test_result_finish FAIL "Cannot create $OUT_DIR"
CS_DEVICES="${CS_BASE:-/sys/bus/coresight/devices}"

ITERATIONS=200
DURATION=0
MAX_SECONDS=600
MEM_GROWTH_KB=65536
MAX_FILE_HANDLE_GROWTH=256
MAX_TASK_GROWTH=32
MAX_SLAB_GROWTH_KB=16384

usage() {
    cat <<EOT
Usage: $0 [--iterations N] [--duration SECONDS] [--max-seconds SECONDS] [--mem-growth-kb KB] [--help]

  --iterations  cycles over all TPDMs (default $ITERATIONS)
  --max-seconds  deadline for the iteration count: no new iteration starts
                after it and the verdict covers the iterations that ran,
                0 disables it (default $MAX_SECONDS)
  --mem-growth-kb  allowed growth of kernel-held memory (kernel_kb of system_resource_snapshot), end versus start; MemAvailable is only logged (default $MEM_GROWTH_KB)
  --duration    when > 0, run until this many seconds elapsed instead (default 0)
EOT
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--iterations needs a value"
            ITERATIONS=$2
            shift 2
            ;;
        --duration)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--duration needs a value"
            DURATION=$2
            shift 2
            ;;
        --max-seconds)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--max-seconds needs a value"
            MAX_SECONDS=$2
            shift 2
            ;;
        --mem-growth-kb)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--mem-growth-kb needs a value"
            MEM_GROWTH_KB=$2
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
if ! is_unsigned_number "$ITERATIONS" || [ "$ITERATIONS" -lt 1 ]; then
    test_result_finish FAIL "--iterations must be an integer >= 1, got '$ITERATIONS'"
fi
if ! is_unsigned_number "$MEM_GROWTH_KB"; then
    test_result_finish FAIL "--mem-growth-kb must be an integer >= 0, got '$MEM_GROWTH_KB'"
fi
if ! is_unsigned_number "$DURATION"; then
    test_result_finish FAIL "--duration must be an integer >= 0, got '$DURATION'"
fi
if ! is_unsigned_number "$MAX_SECONDS"; then
    test_result_finish FAIL "--max-seconds must be an integer >= 0, got '$MAX_SECONDS'"
fi

sink=""
sink_name=""
# shellcheck disable=SC2317 # Invoked through TEST_RESULT_CLEANUP and the EXIT trap.
cleanup() {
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
trap 'test_result_finish FAIL "TPDM stability test interrupted"' HUP INT TERM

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

mem_kb() {
    awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null
}
fd_count() {
    fc_n=0
    for fc_f in "/proc/$$"/fd/*; do
        if [ -e "$fc_f" ] || [ -L "$fc_f" ]; then
            fc_n=$((fc_n + 1))
        fi
    done
    echo "$fc_n"
}
proc_count() {
    pc_n=0
    for pc_f in /proc/[0-9]*; do
        [ -d "$pc_f" ] && pc_n=$((pc_n + 1))
    done
    echo "$pc_n"
}

DMESG_DIR="$OUT_DIR/dmesg"
scan_dmesg_errors "$DMESG_DIR" 'tpdm|coresight' || true
base_err=0
[ -f "$DMESG_ERRORS" ] && base_err=$(wc -l <"$DMESG_ERRORS" | tr -d ' ')

mem0=$(mem_kb)
fd0=$(fd_count)
pr0=$(proc_count)
log_info "Environment: tpdm_count=$NT sink=$sink_name iterations=$ITERATIONS duration=${DURATION}s max_seconds=$MAX_SECONDS"
log_info "TPDMs:$TPDMS"
log_info "Baseline: MemAvailable=${mem0:-?}kB fds=$fd0 procs=$pr0 kernel_err_lines=$base_err (dmesg access: ${DMESG_ACCESS_STATUS:-unknown})"

reset_devices
if ! set_sink_state "$sink" "$sink_name" 1; then
    test_result_finish FAIL "Cannot enable $sink_name sink for the stability test"
fi

RES_BEFORE=$(system_resource_snapshot)
printf '0 %s\n' "$RES_BEFORE" >"$OUT_DIR/resources.log"
log_info "Resources before: $RES_BEFORE"
TABLE="$OUT_DIR/iterations.tsv"
printf 'iter\tmem_kb\tfds\tprocs\tstatus\n' >"$TABLE"
start=$(date +%s)
i=0
done_iters=0
deadline_hit=0
bad=""
while :; do
    if [ "$DURATION" -gt 0 ]; then
        [ $(($(date +%s) - start)) -ge "$DURATION" ] && break
    elif [ "$i" -ge "$ITERATIONS" ]; then
        break
    elif [ "$MAX_SECONDS" -gt 0 ] && [ $(($(date +%s) - start)) -ge "$MAX_SECONDS" ]; then
        deadline_hit=1
        break
    fi
    i=$((i + 1))
    for tp in $TPDMS; do
        if ! echo 1 2>/dev/null >"$tp/enable_source" || [ "$(cat "$tp/enable_source" 2>/dev/null)" != "1" ]; then
            bad="iteration $i: $(basename "$tp") did not read back 1 after enable"
            break
        fi
        if ! echo 0 2>/dev/null >"$tp/enable_source" || [ "$(cat "$tp/enable_source" 2>/dev/null)" != "0" ]; then
            bad="iteration $i: $(basename "$tp") did not read back 0 after disable"
            break
        fi
    done
    m=$(mem_kb)
    f=$(fd_count)
    pc=$(proc_count)
    if [ -n "$bad" ]; then
        printf '%s\t%s\t%s\t%s\tFAIL\n' "$i" "${m:-?}" "$f" "$pc" >>"$TABLE"
        break
    fi
    done_iters=$i
    printf '%s\t%s\t%s\t%s\tOK\n' "$i" "${m:-?}" "$f" "$pc" >>"$TABLE"
done
log_info "Per-iteration table (first 5 and last 5 rows of $TABLE):"
head -n 6 "$TABLE"
tail -n 5 "$TABLE"

if [ -n "$bad" ]; then
    test_result_record FAIL "$bad"
elif [ "$done_iters" -lt 1 ]; then
    test_result_record FAIL "no iteration completed"
else
    if [ "$deadline_hit" -eq 1 ]; then
        log_warn "Stopped after $done_iters of $ITERATIONS iterations at the ${MAX_SECONDS}s deadline (--max-seconds)"
        test_result_record PASS "$done_iters iterations over $NT TPDMs in the ${MAX_SECONDS}s deadline ($ITERATIONS requested), each enable/disable read back correctly"
    else
        test_result_record PASS "$done_iters iterations over $NT TPDMs, each enable/disable read back correctly"
    fi
fi

mem1=$(mem_kb)
fd1=$(fd_count)
pr1=$(proc_count)
log_info "End: MemAvailable=${mem1:-?}kB fds=$fd1 procs=$pr1"
if [ "$fd1" -gt "$fd0" ]; then
    test_result_record FAIL "open file descriptors grew from $fd0 to $fd1"
fi
# MemAvailable and the process count (kernel worker threads included) move
# with page cache and unrelated services (FF02), so they are only logged. The leak gate is the growth of file handles, tasks, slab and
# kernel-held memory between the snapshots taken around the loop.
RES_AFTER=$(system_resource_snapshot)
printf 'end %s\n' "$RES_AFTER" >>"$OUT_DIR/resources.log"
log_info "Resources after: $RES_AFTER"
log_info "MemAvailable (logged only): start=${mem0:-?}kB end=${mem1:-?}kB"
if growth=$(system_resource_growth "$RES_BEFORE" "$RES_AFTER" "$MAX_FILE_HANDLE_GROWTH" "$MAX_TASK_GROWTH" "$MAX_SLAB_GROWTH_KB" "$MEM_GROWTH_KB"); then
    log_info "Resource growth within limits: $(system_resource_summary "$RES_BEFORE" "$RES_AFTER")"
else
    test_result_record FAIL "Resources grew over $done_iters iterations: $(printf '%s' "$growth" | tr '\n' ',') see $OUT_DIR/resources.log"
fi
for tp in $TPDMS; do
    if [ "$(cat "$tp/enable_source" 2>/dev/null)" != "0" ]; then
        test_result_record FAIL "$(basename "$tp") not disabled at end of run"
    fi
done

scan_dmesg_errors "$DMESG_DIR" 'tpdm|coresight' || true
end_err=0
[ -f "$DMESG_ERRORS" ] && end_err=$(wc -l <"$DMESG_ERRORS" | tr -d ' ')
log_info "Kernel error lines: baseline $base_err, final $end_err"
if [ "$end_err" -gt "$base_err" ]; then
    tail -n 20 "$DMESG_ERRORS"
    test_result_record FAIL "Kernel log gained $((end_err - base_err)) tpdm/coresight error lines, see $DMESG_ERRORS"
fi

test_result_finalize
rc=$?
exit "$rc"
