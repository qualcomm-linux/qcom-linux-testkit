#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# TMC_Crash_Trace_Retention_Stability: debug build validation that the retained
# TMC trace device (/dev/crash_<sink>, left by a panic and registered by
# register_crash_dev_interface) stays correct under repeated open/read/close:
# every iteration returns the same bytes, and kernel slab (SUnreclaim),
# MemAvailable and the kernel log stay clean. DESTRUCTIVE phased suite: arm
# runs TMC_Crash_Trace_Retention --phase arm, the YAML's trigger step panics
# the target, verify reads in the next boot (FAIL when the triggered crash
# left no retained device, SKIP with the arm reason when nothing was armed).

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
# shellcheck disable=SC1091
. "$TOOLS/lib_tmc_crash.sh"

TESTNAME="TMC_Crash_Trace_Retention_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
DEV_DIR="/dev"
PHASE="auto"
KIND="etm"
STATE_DIR=""
CRASH_DELAY=20
RETENTION_RUN="$SCRIPT_DIR/../TMC_Crash_Trace_Retention/run.sh"
ITERATIONS=200
MEM_SLACK_KB=65536

usage() {
    cat <<EOF2
Usage: $0 [--phase arm|verify|auto] [--source-kind etm|stm] [--state-dir DIR]
          [--crash-delay SEC] [--iterations N] [--mem-slack-kb KB]
          [--dev-dir DIR] [--help]
DESTRUCTIVE phased suite: arm runs TMC_Crash_Trace_Retention --phase arm into
--state-dir, the YAML's next step runs its --phase trigger (panic), verify runs
after the reset. auto: verify after a triggered crash, else arm.
Reads every /dev/crash_tmc_* N times (default $ITERATIONS) and compares each read.
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--mem-slack-kb|--dev-dir|--phase|--source-kind|--state-dir|--crash-delay)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --mem-slack-kb) MEM_SLACK_KB=$2 ;;
                --dev-dir) DEV_DIR=$2 ;;
                --phase) PHASE=$2 ;;
                --source-kind) KIND=$2 ;;
                --state-dir) STATE_DIR=$2 ;;
                --crash-delay) CRASH_DELAY=$2 ;;
            esac
            shift 2
            ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
for v in "$ITERATIONS" "$MEM_SLACK_KB" "$CRASH_DELAY"; do
    case "$v" in
        ''|*[!0-9]*) test_result_finish FAIL "numeric options must be decimal numbers, got '$v'" ;;
    esac
done
[ "$ITERATIONS" -ge 1 ] || test_result_finish FAIL "--iterations must be at least 1"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk cksum cat; then
    test_result_finish SKIP "Image-provided utilities are unavailable (awk cksum cat ls)"
fi
case "$PHASE" in
    arm|verify|auto) ;;
    *) test_result_finish FAIL "--phase must be arm, verify or auto, got '$PHASE'" ;;
esac
case "$KIND" in
    etm|stm) ;;
    *) test_result_finish FAIL "--source-kind must be etm or stm, got '$KIND'" ;;
esac
[ -n "$STATE_DIR" ] || STATE_DIR="/var/tmp/$TESTNAME-$KIND"
[ -x "$RETENTION_RUN" ] || test_result_finish FAIL "$RETENTION_RUN is missing or not executable"
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM
# Seed the wall clock once (RTC, then the kernel build time) so log and evidence
# timestamps are usable; durations and deadlines stay monotonic.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
log_info "Test: $TESTNAME phase=$PHASE kind=$KIND state=$STATE_DIR kernel $(uname -r 2>/dev/null)"
tcr_retained_phase "$PHASE" "$KIND" "$STATE_DIR" "$CRASH_DELAY" "$RETENTION_RUN"
tcr_require_retained "$DEV_DIR"
devs=$TCR_RETAINED
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Test: $TESTNAME iterations=$ITERATIONS devices: $(printf '%s\n' "$devs" | tr '\n' ' ')"

slab_unreclaim() { awk '/^SUnreclaim:/ { print $2 }' /proc/meminfo 2>/dev/null; }
memavail() { awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null; }

for dev in $devs; do
    base=$(cksum <"$dev" 2>/dev/null) || test_result_finish FAIL "$dev: first read failed"
    size=${base#* }
    size=${size% *}
    log_info "$dev baseline '$base'"
    [ "${size:-0}" -gt 0 ] || test_result_finish FAIL "$dev: baseline read returned $size bytes"
    su0=$(slab_unreclaim)
    mem0=$(memavail)
    i=0
    while [ "$i" -lt "$ITERATIONS" ]; do
        i=$((i + 1))
        cur=$(cksum <"$dev" 2>/dev/null)
        if [ "$cur" != "$base" ]; then
            test_result_finish FAIL "$dev: iteration $i/$ITERATIONS read '$cur', baseline '$base'"
        fi
        [ $((i % 50)) -ne 0 ] || log_info "$dev iteration $i/$ITERATIONS ok"
    done
    su1=$(slab_unreclaim)
    mem1=$(memavail)
    log_info "$dev after $ITERATIONS reads: SUnreclaim $su0 -> $su1 kB, MemAvailable $mem0 -> $mem1 kB"
    if [ -n "$su0" ] && [ -n "$su1" ] && [ $((su1 - su0)) -gt "$MEM_SLACK_KB" ]; then
        test_result_finish FAIL "$dev: kernel unreclaimable slab (SUnreclaim) grew by $((su1 - su0)) kB over $ITERATIONS reads (slack $MEM_SLACK_KB kB)"
    fi
    if [ -n "$mem0" ] && [ -n "$mem1" ] && [ $((mem0 - mem1)) -gt "$MEM_SLACK_KB" ]; then
        test_result_finish FAIL "$dev: MemAvailable fell by $((mem0 - mem1)) kB over $ITERATIONS reads (slack $MEM_SLACK_KB kB)"
    fi
    test_result_record PASS "$dev: $ITERATIONS reads of $size bytes identical, SUnreclaim and MemAvailable steady"
done
dmesg >"$OUT_DIR/dmesg.log" 2>&1 || log_warn "dmesg is not readable"
if kernel_fault_report "$OUT_DIR/dmesg.log" 'coresight|tmc' "$OUT_DIR" "the retained trace reads"; then
    test_result_finish FAIL "Kernel fault block attributed to CoreSight/TMC, see KERNEL-FAULT lines"
fi
test_result_finish
