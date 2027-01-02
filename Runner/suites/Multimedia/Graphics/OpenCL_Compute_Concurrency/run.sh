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
# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_display.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_opencl.sh"

TESTNAME="OpenCL_Compute_Concurrency"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

PROCS=2
QUEUES=4
REPS=16
SIZE=128
TIMEOUT=300
ICD=""
LOADER="libOpenCL.so.1"

usage() {
    cat <<EOF2
Usage: $0 [options]
Overlapping OpenCL clients on the Adreno GPU: PROCS processes, each with QUEUES
command queues driven by one thread each, plus one buffer-copy process.
  --procs <n>     Parallel client processes (default 2)
  --queues <n>    Command queues per process (default 4)
  --reps <n>      Kernel launches per queue (default 16)
  --size <n>      Matmul dimension, multiple of 4 (default 128)
  --timeout <s>   Per-process timeout (default 300)
  --icd <path>    OpenCL ICD library, default libOpenCL_adreno.so.1
  --loader <lib>  OpenCL loader, default libOpenCL.so.1
EOF2
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$1" in
            --procs) PROCS="$2" ;;
            --queues) QUEUES="$2" ;;
            --reps) REPS="$2" ;;
            --size) SIZE="$2" ;;
            --timeout) TIMEOUT="$2" ;;
            --icd) ICD="$2" ;;
            --loader) LOADER="$2" ;;
            *) test_result_finish FAIL "Unknown option=$1" ;;
        esac
        shift 2
    done
}

parse_args "$@"
for ov_num in "$PROCS" "$QUEUES" "$REPS" "$SIZE" "$TIMEOUT"; do
    case "$ov_num" in
        ''|*[!0-9]*) test_result_finish FAIL "Numeric option has invalid value=$ov_num" ;;
    esac
    if [ "$ov_num" -lt 1 ]; then
        test_result_finish FAIL "Numeric option value=$ov_num must be at least 1"
    fi
done
if [ $((SIZE % 4)) -ne 0 ]; then
    test_result_finish FAIL "--size=$SIZE must be a multiple of 4"
fi
if [ "$PROCS" -gt 16 ] || [ "$QUEUES" -gt 32 ]; then
    test_result_finish FAIL "--procs=$PROCS (max 16) or --queues=$QUEUES (max 32) exceeds the supported bound"
fi

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"
opencl_prepare "$LOADER" "$ICD"
case $? in
    0) ;;
    2) test_result_finish FAIL "$OPENCL_SKIP_REASON" ;;
    *) test_result_finish SKIP "$OPENCL_SKIP_REASON" ;;
esac
log_info "[OPENCL] loader=$OPENCL_LOADER_PATH icd=$OPENCL_ICD_PATH source=$OPENCL_ICD_SRC procs=$PROCS queues=$QUEUES reps=$REPS size=$SIZE"

# Single-client baseline: the device must be usable before overlap is judged.
base=$(opencl_client_case "$TIMEOUT" "$OUT_DIR/enumerate.log" enumerate)
case "$base" in
    PASS*) log_info "[OPENCL] enumerate: $base" ;;
    SKIP*) test_result_finish SKIP "enumerate: ${base#SKIP }" ;;
    *) opencl_no_verdict_evidence enumerate "$OUT_DIR/enumerate.log"
       test_result_finish FAIL "enumerate: $base (client log and GPU kernel lines above)" ;;
esac

KMARK=$(kernel_log_mark 2>/dev/null) || KMARK=""
pids=""
i=0
while [ "$i" -lt "$PROCS" ]; do
    (
        opencl_client_case "$TIMEOUT" "$OUT_DIR/proc$i.log" multi_queue_matmul \
            --size "$SIZE" --queues "$QUEUES" --reps "$REPS" \
            --ready-file "$OUT_DIR/proc$i.ready" --go-file "$OUT_DIR/go" \
            --gate-timeout "$TIMEOUT" >"$OUT_DIR/proc$i.verdict"
    ) &
    pids="$pids $!"
    i=$((i + 1))
done
(
    opencl_client_case "$TIMEOUT" "$OUT_DIR/copy.log" buffer_copy --copy-max 16777216 \
        >"$OUT_DIR/copy.verdict"
) &
pids="$pids $!"

# Start gate: every client builds its program and fills its buffers first, then
# all begin the timed launch phase when the go file appears.
waited=0
while [ "$waited" -lt "$TIMEOUT" ]; do
    nready=0
    i=0
    while [ "$i" -lt "$PROCS" ]; do
        if [ -f "$OUT_DIR/proc$i.ready" ] || [ -s "$OUT_DIR/proc$i.verdict" ]; then
            nready=$((nready + 1))
        fi
        i=$((i + 1))
    done
    [ "$nready" -ge "$PROCS" ] && break
    sleep 1
    waited=$((waited + 1))
done
log_info "[OPENCL] start gate: $nready of $PROCS clients ready after ${waited}s, releasing"
: >"$OUT_DIR/go"
for p in $pids; do
    wait "$p" || log_info "[OPENCL] worker pid=$p exited nonzero"
done

# Overlap of the timed launch windows (CLOCK_MONOTONIC seconds printed by clients).
: >"$OUT_DIR/windows.txt"
i=0
while [ "$i" -lt "$PROCS" ]; do
    w=$(grep "^INFO WINDOW " "$OUT_DIR/proc$i.log" 2>/dev/null | tail -n 1 | cut -d' ' -f3-)
    if [ -n "$w" ]; then
        printf 'proc%s %s\n' "$i" "$w" >>"$OUT_DIR/windows.txt"
    fi
    i=$((i + 1))
done
log_info "[OPENCL] timed launch windows (monotonic start end):"
cat "$OUT_DIR/windows.txt"
nwin=$(wc -l <"$OUT_DIR/windows.txt" | tr -d ' ')
overlap_ms=$(awk '{ if (NR == 1 || $2 > s) s = $2; if (NR == 1 || $3 < e) e = $3 } END { printf "%.3f", (e - s) * 1000 }' "$OUT_DIR/windows.txt")
i=0
while [ "$i" -lt "$PROCS" ]; do
    log_file_with_label "proc$i" "$OUT_DIR/proc$i.log" 40
    v=$(cat "$OUT_DIR/proc$i.verdict" 2>/dev/null)
    case "$v" in
        PASS*) test_result_record PASS "proc$i ($QUEUES queues): ${v#PASS }" ;;
        SKIP*) test_result_record SKIP "proc$i: ${v#SKIP }" ;;
        *) test_result_record FAIL "proc$i: ${v:-no verdict file}" ;;
    esac
    i=$((i + 1))
done
if [ "$PROCS" -ge 2 ]; then
    if [ "$nwin" -lt "$PROCS" ]; then
        test_result_record FAIL "only $nwin of $PROCS clients reported a timed launch window, overlap cannot be proven"
    elif awk -v o="$overlap_ms" 'BEGIN { exit !(o > 0) }'; then
        test_result_record PASS "$PROCS clients overlapped on the GPU for ${overlap_ms} ms (common part of their launch windows)"
    else
        test_result_record FAIL "client launch windows do not intersect (overlap ${overlap_ms} ms), run was sequential, raise --reps or --size"
    fi
fi
log_file_with_label copy "$OUT_DIR/copy.log" 40
v=$(cat "$OUT_DIR/copy.verdict" 2>/dev/null)
case "$v" in
    PASS*) test_result_record PASS "background buffer copy: ${v#PASS }" ;;
    SKIP*) test_result_record SKIP "background buffer copy: ${v#SKIP }" ;;
    *) test_result_record FAIL "background buffer copy: ${v:-no verdict file}" ;;
esac

if [ -n "$KMARK" ] && kernel_log_since "$KMARK" "$OUT_DIR/kernel-window.log"; then
    faults=$(gpu_kernel_log_faults "$OUT_DIR/kernel-window.log")
    if [ -n "$faults" ]; then
        printf '%s\n' "$faults" | head -n 20
        test_result_record FAIL "GPU kernel faults logged during concurrent OpenCL run, see $OUT_DIR/kernel-window.log"
    else
        test_result_record PASS "No GPU/KGSL fault in the kernel log window of the run"
    fi
else
    log_info "[OPENCL] kernel log window unavailable, fault scan not performed"
fi

test_result_finish
