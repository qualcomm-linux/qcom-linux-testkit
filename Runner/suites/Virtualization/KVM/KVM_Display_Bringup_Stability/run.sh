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
. "$TOOLS/lib_kvm.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_display.sh"

TESTNAME="KVM_Display_Bringup_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

ITERATIONS=5
GUEST_SECONDS=20
STALL_SECONDS=10
CONNECTOR=""
VAL_DIR="$SCRIPT_DIR/../KVM_Display_Bringup_Validation"

usage() {
    echo "Usage: $0 [--iterations N] [--guest-seconds N] [--stall-seconds N] [--connector NAME]"
}

while [ "$#" -gt 0 ]; do
    if [ "$1" = --help ]; then
        usage
        test_result_finish SKIP "Help requested, no test executed"
    fi
    if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        test_result_finish FAIL "Missing value for $1"
    fi
    case "$1" in
        --iterations) ITERATIONS="$2" ;;
        --guest-seconds) GUEST_SECONDS="$2" ;;
        --stall-seconds) STALL_SECONDS="$2" ;;
        --connector) CONNECTOR="$2" ;;
        *) test_result_finish FAIL "Unknown option=$1" ;;
    esac
    shift 2
done
case "$ITERATIONS$GUEST_SECONDS$STALL_SECONDS" in
    *[!0-9]*) test_result_finish FAIL "--iterations, --guest-seconds and --stall-seconds must be decimal numbers" ;;
esac
if [ "$ITERATIONS" -lt 1 ] || [ "$ITERATIONS" -gt 1000 ]; then
    test_result_finish FAIL "--iterations must be 1..1000, got $ITERATIONS"
fi
if [ ! -f "$VAL_DIR/run.sh" ]; then
    test_result_finish FAIL "Functional suite not found at $VAL_DIR"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"
ensure_reasonable_clock || log_warn "System clock still looks invalid; log timestamps may be wrong"
wait_for_time_sync || log_info "Clock not synchronized; only monotonic time is used for durations"
log_info "Target: $(uname -a)"
log_info "Options: iterations=$ITERATIONS guest=${GUEST_SECONDS}s stall=${STALL_SECONDS}s connector=${CONNECTOR:-auto}"

mem_avail() { awk '/^MemAvailable:/ {print $2}' /proc/meminfo; }
proc_count() {
    pc_n=0
    for pc_d in /proc/[0-9]*; do
        [ -d "$pc_d" ] && pc_n=$((pc_n + 1))
    done
    echo "$pc_n"
}

mem0=$(mem_avail)
procs0=$(proc_count)
irq0=$(display_irq_sum)
fd_count() {
    fc_n=0
    for fc_f in "/proc/$$"/fd/*; do
        [ -e "$fc_f" ] && fc_n=$((fc_n + 1))
    done
    echo "$fc_n"
}
guest_clients() {
    gc_n=0
    for gc_d in /proc/[0-9]*; do
        if tr '\0' ' ' <"$gc_d/cmdline" 2>/dev/null | grep -q 'kvm_vcpu_exit\.py'; then
            gc_n=$((gc_n + 1))
        fi
    done
    echo "$gc_n"
}
fds0=$(fd_count)
clients0=$(guest_clients)
passes=0
log_info "Start fds=$fds0 leftover_guest_clients=$clients0"
log_info "Start MemAvailable=${mem0}kB processes=$procs0 display_irq=$irq0"
log_info "iter verdict mem_kB procs duration_s"
i=1
bad=""
skips=0
while [ "$i" -le "$ITERATIONS" ]; do
    t0=$(get_monotonic_seconds)
    set -- --guest-seconds "$GUEST_SECONDS" --stall-seconds "$STALL_SECONDS"
    [ -n "$CONNECTOR" ] && set -- "$@" --connector "$CONNECTOR"
    log_info "Run: sh $VAL_DIR/run.sh $*"
    (cd "$OUT_DIR" && sh "$VAL_DIR/run.sh" "$@") >"$OUT_DIR/iter-$i.log" 2>&1
    verdict=$(awk '{print $2}' "$OUT_DIR/KVM_Display_Bringup_Validation.res" 2>/dev/null)
    t1=$(get_monotonic_seconds)
    log_info "$i ${verdict:-none} $(mem_avail) $(proc_count) $((t1 - t0)) reason: $(tail -n 1 "$OUT_DIR/iter-$i.log" | cut -c1-200)"
    case "$verdict" in
        PASS) passes=$((passes + 1)) ;;
        SKIP)
            skips=$((skips + 1))
            if [ "$passes" -gt 0 ]; then
                log_file_with_label "iter-$i" "$OUT_DIR/iter-$i.log" 2>/dev/null || true
                bad="iteration $i verdict 'SKIP' after $passes passing iteration(s), the display or guest prerequisite vanished mid-run: $(tail -n 1 "$OUT_DIR/iter-$i.log" | cut -c1-200)"
            else
                log_info "Iteration $i SKIPped before any PASS, prerequisite absent, stopping the loop"
            fi
            break
            ;;
        *)
            log_file_with_label "iter-$i" "$OUT_DIR/iter-$i.log" 2>/dev/null || true
            bad="iteration $i verdict '${verdict:-none}'"
            break
            ;;
    esac
    i=$((i + 1))
done
mem1=$(mem_avail)
procs1=$(proc_count)
log_info "End MemAvailable=${mem1}kB (start ${mem0}kB) processes=$procs1 (start $procs0) display_irq=$(display_irq_sum)"

if [ -n "$bad" ]; then
    test_result_finish FAIL "Display did not stay healthy: $bad, log $OUT_DIR/iter-$i.log"
fi
fds1=$(fd_count)
clients1=$(guest_clients)
log_info "End fds=$fds1 (start $fds0) leftover_guest_clients=$clients1 (start $clients0) passes=$passes skips=$skips of $ITERATIONS"
if [ "$passes" -lt 1 ]; then
    test_result_finish SKIP "No iteration executed a PASS (skips=$skips of $ITERATIONS), display presenting was not judged, first reason: $(tail -n 1 "$OUT_DIR/iter-1.log" | cut -c1-200)"
fi
if [ "$clients1" -gt "$clients0" ]; then
    test_result_finish FAIL "KVM guest client processes leaked: $clients0 before, $clients1 after $ITERATIONS iterations"
fi
if [ "$fds1" -gt "$fds0" ]; then
    test_result_finish FAIL "Suite open file descriptors grew from $fds0 to $fds1 over $ITERATIONS iterations"
fi
test_result_finish PASS "$passes of $ITERATIONS guest/display iterations passed ($skips skipped), guest clients $clients0 -> $clients1, fds $fds0 -> $fds1, processes $procs0 -> $procs1, MemAvailable ${mem0} -> ${mem1} kB (reported, system-wide)"
