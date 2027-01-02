#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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
TESTNAME="KGSL_User_Memory_Import_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

COUNT="200"
CASE=stability
CLIENT="${KGSL_CLIENT:-$TOOLS/kgsl_uapi_client.py}"
KGSL_NODE="${KGSL_NODE:-/dev/kgsl-3d0}"
TIMEOUT="120"

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOT
Usage: $0 [options]
Repeat import/get-info/free of one pinned host range.
  --iterations <n>  Import/free iterations (default 200)
  --timeout <value> Base seconds for the client run, extended by 1 s per 5 iterations
EOT
}

# parse_args <arguments>...
# Parse explicit values before accessing runtime evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$2" in
            --*)
                test_result_finish FAIL "Missing value for $1 before option=$2"
                ;;
        esac
        case "$1" in
            --iterations)
                COUNT="$2"
                ;;
            --timeout)
                TIMEOUT="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

if ! printf '%s\n' "$TIMEOUT" | grep -Eq '^[1-9][0-9]{0,5}$'; then
    test_result_finish FAIL "--timeout must be a positive decimal integer, got=$TIMEOUT"
fi
if ! printf '%s\n' "$COUNT" | grep -Eq '^[1-9][0-9]{0,5}$'; then
    test_result_finish FAIL "--iterations must be a positive decimal integer, got=$COUNT"
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies grep sed tr awk mkdir mktemp; then
    test_result_finish SKIP "Required shell tools are unavailable"
fi
# Seed the clock (the boards boot at 1970 or the build date) before the
# first step; durations stay on the monotonic helpers.
ensure_reasonable_clock || log_warn "clock could not be seeded, log timestamps may read 1970 or the build date"
wait_for_time_sync || log_info "clock not synchronized yet, durations use the monotonic clock"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"

if [ ! -c "$KGSL_NODE" ]; then
    test_result_finish SKIP "$KGSL_NODE absent: KGSL does not own the GPU on this image (Config 2/overlay build required, base image uses msm DRM)"
fi
if ! command -v python3 >/dev/null 2>&1; then
    test_result_finish SKIP "python3 is not available, the bundled KGSL UAPI client cannot run"
fi
if [ ! -r "$CLIENT" ]; then
    test_result_finish FAIL "KGSL client $CLIENT is missing or unreadable"
fi
TIMEOUT=$((TIMEOUT + COUNT / 5))
log_info "KGSL node=$KGSL_NODE client=$CLIENT case=$CASE iterations=$COUNT timeout=${TIMEOUT}s kernel=$(uname -r)"
if [ -r /sys/class/kgsl/kgsl/page_alloc ]; then
    log_info "KGSL page_alloc before=$(cat /sys/class/kgsl/kgsl/page_alloc 2>/dev/null) (system-wide, informational)"
fi
if ! log_mark=$(kernel_log_mark); then
    test_result_finish SKIP "Fault attribution needs a readable kernel log (dmesg)"
fi
log_info "kernel log mark: $log_mark (the GPU fault scan reads the lines after it)"
tail_pid=""
trap '[ -z "$tail_pid" ] || kill "$tail_pid" 2>/dev/null; test_result_finish FAIL "KGSL user-memory import validation interrupted"' HUP INT TERM

for c in $CASE; do
    log_info "sub-case $c"
    : >"$OUT_DIR/$c.log"
    # Stream the unbuffered client progress to the console while it runs, so a
    # hard reset of the board still leaves the last iteration in the job log.
    tail -n +1 -f "$OUT_DIR/$c.log" 2>/dev/null &
    tail_pid=$!
    log_info "run: python3 -u $CLIENT case $c $COUNT (bound ${TIMEOUT}s)"
    run_with_bounded_timeout "$TIMEOUT" python3 -u "$CLIENT" case "$c" "$COUNT" >"$OUT_DIR/$c.log" 2>&1
    rc=$?
    sleep 1
    kill "$tail_pid" 2>/dev/null
    wait "$tail_pid" 2>/dev/null
    tail_pid=""
    line=$(grep -a '^CASE	' "$OUT_DIR/$c.log" | tail -n 1)
    # Streaming may lag or be unsupported; on a missing or non-PASS verdict
    # reprint the client log tail so the deciding evidence is always on console.
    case "$line" in
        "CASE	"*"	PASS	"*) ;;
        *) log_file_tail_with_label "$c-client-log" "$OUT_DIR/$c.log" 80 ;;
    esac
    if [ -z "$line" ]; then
        test_result_record FAIL "$c: client exited status=$rc (124 means the ${TIMEOUT}s bound for $COUNT iterations expired) without a verdict, last progress: $(grep -a "iter=" "$OUT_DIR/$c.log" | tail -n 1), inspect $OUT_DIR/$c.log"
        continue
    fi
    status=$(printf '%s\n' "$line" | awk -F'\t' '{print $3}')
    reason=$(printf '%s\n' "$line" | awk -F'\t' '{print $4}')
    case "$status" in
        PASS|FAIL|SKIP) test_result_record "$status" "$c: $reason" ;;
        *) test_result_record FAIL "$c: malformed verdict line: $line" ;;
    esac
done

if [ -r /sys/class/kgsl/kgsl/page_alloc ]; then
    log_info "KGSL page_alloc after=$(cat /sys/class/kgsl/kgsl/page_alloc 2>/dev/null) (system-wide, informational)"
fi
if ! kernel_log_since "$log_mark" "$OUT_DIR/kernel-window.log"; then
    test_result_record FAIL "Kernel log became unavailable after the import sub-cases"
else
    gpu_kernel_fault_scan "$OUT_DIR/kernel-window.log" "$OUT_DIR/gpu-faults.log"
    case $? in
        0) test_result_record FAIL "KGSL/GPU fault during user-memory import, first counted line: $GPU_FAULT_FIRST ($GPU_FAULT_COUNT counted line(s) above)" ;;
        1) test_result_record PASS "No KGSL/GPU fault lines in the kernel log window" ;;
        *) test_result_record FAIL "GPU fault scan could not run: $GPU_FAULT_ERROR" ;;
    esac
fi

test_result_finish
