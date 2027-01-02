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
. "$TOOLS/lib_hypervisor_mode.sh"

TESTNAME="Hypervisor_Mode_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

SAMPLES="${SAMPLES:-10}"
OPENS="${OPENS:-1000}"
WARMUP=2
MAX_OPEN_US="${MAX_OPEN_US:-}"
DEV_ROOT="/dev"

while [ $# -gt 0 ]; do
    case "$1" in
        --samples) SAMPLES="${2:-}"; shift 2 ;;
        --opens) OPENS="${2:-}"; shift 2 ;;
        --max-open-us) MAX_OPEN_US="${2:-}"; shift 2 ;;
        --dev-root) DEV_ROOT="${2:-}"; shift 2 ;;
        *)
            log_fail "$TESTNAME FAIL - unknown option: $1 (use --samples, --opens, --max-open-us, --dev-root)"
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

for v in "$SAMPLES" "$OPENS"; do
    case "$v" in
        ''|*[!0-9]*|0)
            log_fail "$TESTNAME FAIL - '$v' is not a positive integer"
            test_result_finish FAIL "invalid numeric option"
            ;;
    esac
done
case "$MAX_OPEN_US" in
    ''|*[!0-9]*)
        if [ -n "$MAX_OPEN_US" ]; then
            log_fail "$TESTNAME FAIL - --max-open-us '$MAX_OPEN_US' is not an integer"
            test_result_finish FAIL "invalid goal"
        fi
        ;;
esac

log_info "-------------------Starting $TESTNAME Testcase----------------------------"
ensure_reasonable_clock || log_warn "System clock still looks invalid; log timestamps may be wrong"
wait_for_time_sync || log_warn "System clock is not synchronized after the bounded wait; latencies use the monotonic clock"
RESDIR="$PWD/results/$TESTNAME"
mkdir -p "$RESDIR" 2>/dev/null
hvmode_detect "$DEV_ROOT"
# shellcheck disable=SC2153 # set by hvmode_detect
log_info "kernel='$(uname -r 2>/dev/null)' mode=$HVMODE node=${HVNODE:-<none>} samples=$SAMPLES opens/sample=$OPENS warmup=$WARMUP goal_us=${MAX_OPEN_US:-<none>}"
if [ "$HVMODE" = "both" ]; then
    log_fail "$TESTNAME FAIL - both $DEV_ROOT/kvm and $DEV_ROOT/gunyah are char devices: the booted hypervisor mode is ambiguous"
    test_result_finish FAIL "both hypervisor nodes present"
fi
if [ -z "$HVNODE" ]; then
    HV_KLOG="$RESDIR/kernel.log"
    hvmode_kernel_log "$HV_KLOG" || true
    hvmode_no_node_verdict "$HV_KLOG" "$DEV_ROOT"
    if [ "$HV_VERDICT" = "FAIL" ]; then
        log_fail "$TESTNAME FAIL - $HV_REASON"
        test_result_finish FAIL "EL2 boot without /dev/kvm"
    fi
    log_skip "$TESTNAME SKIP - $HV_REASON"
    test_result_finish SKIP "no hypervisor node: boot EL $HV_BOOT_EL"
fi

one_sample() {
    os_start=$(get_monotonic_ms)
    os_n=0
    while [ "$os_n" -lt "$OPENS" ]; do
        if ! hvmode_open_close "$HVNODE"; then
            return 1
        fi
        os_n=$((os_n + 1))
    done
    os_end=$(get_monotonic_ms)
    # microseconds per open
    echo $(((os_end - os_start) * 1000 / OPENS))
}

log_info "run: $WARMUP warm-up + $SAMPLES sample(s) of $OPENS x hvmode_open_close $HVNODE (shell exec 9<$HVNODE in a subshell), timed with get_monotonic_ms"
w=0
while [ "$w" -lt "$WARMUP" ]; do
    if ! one_sample >/dev/null; then
        log_fail "$TESTNAME FAIL - warm-up open of $HVNODE failed"
        test_result_finish FAIL "open failed in warm-up"
    fi
    w=$((w + 1))
done

TABLE="$RESDIR/open_latency.txt"
: > "$TABLE"
n=1
while [ "$n" -le "$SAMPLES" ]; do
    if ! us=$(one_sample); then
        log_fail "$TESTNAME FAIL - sample $n: open of $HVNODE failed"
        test_result_finish FAIL "open failed in sample $n"
    fi
    echo "$us" >> "$TABLE"
    log_info "sample $n/$SAMPLES open+close=${us} us (mode=$HVMODE)"
    n=$((n + 1))
done

sorted=$(sort -n "$TABLE")
min=$(printf '%s\n' "$sorted" | head -n 1)
max=$(printf '%s\n' "$sorted" | tail -n 1)
median=$(printf '%s\n' "$sorted" | awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}')
log_info "KPI open+close latency on $HVNODE (shell fd open, ${OPENS} opens/sample): median=${median} us min=${min} us max=${max} us samples=$SAMPLES table=$TABLE"

if [ -z "$median" ] || [ "$median" -le 0 ]; then
    log_fail "$TESTNAME FAIL - invalid measurement: median='${median:-<empty>}' us from $OPENS opens/sample (clock resolution 1 ms); raise --opens"
    test_result_finish FAIL "invalid measurement median ${median:-empty}"
fi
if [ -n "$MAX_OPEN_US" ] && [ "$median" -gt "$MAX_OPEN_US" ]; then
    log_fail "$TESTNAME FAIL - median open latency ${median} us exceeds goal ${MAX_OPEN_US} us"
    test_result_finish FAIL "median ${median}us over goal ${MAX_OPEN_US}us"
fi
if [ -n "$MAX_OPEN_US" ]; then
    goal_txt="within goal ${MAX_OPEN_US} us"
else
    goal_txt="measured, no goal (pass --max-open-us to enforce one)"
fi
log_pass "$TESTNAME PASS - workload shell fd open+close of $HVNODE on kernel $(uname -r 2>/dev/null): $SAMPLES samples, median ${median} us, min ${min} us, max ${max} us, $goal_txt"
test_result_finish PASS "median ${median}us mode=$HVMODE"
