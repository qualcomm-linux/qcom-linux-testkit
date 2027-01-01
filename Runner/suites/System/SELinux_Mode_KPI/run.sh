#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    CDPATH='' cd "$(dirname "$0")" && pwd -P
)" || exit 1

INIT_ENV=""
SEARCH="$SCRIPT_DIR"
while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH") || exit 1
done

if [ -z "$INIT_ENV" ]; then
    printf '[ERROR] Could not find init_env (starting at %s)\n' "$SCRIPT_DIR" >&2
    exit 1
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV" || exit 1
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh" || exit 1
# shellcheck disable=SC1091
. "$TOOLS/lib_selinux.sh" || exit 1

TESTNAME="SELinux_Mode_KPI"
RES_FILE="$PWD/${TESTNAME}.res"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup


usage() {
    cat <<USAGE
Usage: $0 [options]
  --expected-mode MODE        auto, enforcing, permissive or disabled (default auto: the mode
                              the image declares); disabled: SKIP with no policy
                              running, FAIL when a policy is in force
  --samples N                 measured samples (default 15)
  --warmup N                  discarded warm-up samples (default 2)
  --sample-ms MS              length of one sample in milliseconds (default 300)
  --max-median-us US          goal for the selinuxfs enforce read, microseconds per
                              read (default 1000)
  --max-getenforce-median-us US
                              goal for one getenforce run, microseconds (default 50000)
  -h, --help                  show this help
USAGE
}

EXPECTED_MODE="auto"
SAMPLES=15
WARMUP=2
SAMPLE_MS=300
MAX_MEDIAN_US=1000
MAX_GETENFORCE_US=50000

while [ $# -gt 0 ]; do
    case "$1" in
        --expected-mode|--samples|--warmup|--sample-ms|--max-median-us|--max-getenforce-median-us)
            [ $# -ge 2 ] || test_result_finish FAIL "$1 requires a value"
            case "$1" in
                --expected-mode) EXPECTED_MODE=$2 ;;
                --samples) SAMPLES=$2 ;;
                --warmup) WARMUP=$2 ;;
                --sample-ms) SAMPLE_MS=$2 ;;
                --max-median-us) MAX_MEDIAN_US=$2 ;;
                --max-getenforce-median-us) MAX_GETENFORCE_US=$2 ;;
            esac
            shift 2
            ;;
        -h|--help)
            usage
            test_result_finish SKIP "help requested, nothing was run"
            ;;
        *)
            usage
            test_result_finish FAIL "Unknown option: $1"
            ;;
    esac
done

if ! sel_expected_mode_valid "$EXPECTED_MODE"; then
    test_result_finish FAIL "Invalid --expected-mode '$EXPECTED_MODE' (use auto, disabled, permissive, enforcing)"
fi
for kv in "samples:$SAMPLES" "warmup:$WARMUP" "sample-ms:$SAMPLE_MS" "max-median-us:$MAX_MEDIAN_US" "max-getenforce-median-us:$MAX_GETENFORCE_US"; do
    case "${kv#*:}" in
        ''|*[!0-9]*) test_result_finish FAIL "--${kv%%:*} must be a non-negative integer, got '${kv#*:}'" ;;
    esac
done
if [ "$SAMPLES" -lt 1 ] || [ "$SAMPLE_MS" -lt 50 ]; then
    test_result_finish FAIL "--samples must be at least 1 and --sample-ms at least 50 (the uptime clock has 10 ms resolution)"
fi
if [ "$MAX_MEDIAN_US" -lt 1 ] || [ "$MAX_GETENFORCE_US" -lt 1 ]; then
    test_result_finish FAIL "A KPI needs a goal: --max-median-us and --max-getenforce-median-us must be at least 1"
fi

# Seed the clock before the first step so the console and kernel log
# timestamps line up (the board may boot at 1970 or at the build date).
ensure_reasonable_clock || log_warn "System clock is not reasonable; log timestamps may be wrong (durations use the monotonic clock)"
wait_for_time_sync || log_info "Clock not synchronised (or no time source); durations use the monotonic clock"

RUN_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Could not create a unique diagnostics directory"
log_info "Starting $TESTNAME on $(uname -n) kernel $(uname -r) $(uname -m), diagnostics $RUN_DIR"
sel_require_enabled "$EXPECTED_MODE"
FIRST=$SEL_MODE
case "$FIRST" in
    enforcing) WANT_ENFORCE=1 ;;
    *) WANT_ENFORCE=0 ;;
esac
log_info "Reference read: mode=$FIRST ($SEL_RUNTIME_WHY), declared: $SEL_IMAGE_WHY"
ENFORCE_FILE="$SEL_ROOT/sys/fs/selinux/enforce"
TABLE="$RUN_DIR/kpi.csv"
echo "metric,sample,ops,elapsed_ms,us_per_op" >"$TABLE"
BAD=""

# op_enforce: one read of the selinuxfs enforce file with the shell's read
# builtin (no fork), the path libselinux security_getenforce() takes. selinuxfs
# prints the value without a newline, so read returns 1 at end of file after
# reading it: a read that produced a value counts as successful, and MO_RC
# keeps the status of a read that produced nothing.
op_enforce() {
    MO_OUT=""
    MO_RC=0
    { read -r MO_OUT <"$ENFORCE_FILE"; } 2>/dev/null || MO_RC=$?
    [ -z "$MO_OUT" ] || MO_RC=0
    [ "$MO_OUT" = "$WANT_ENFORCE" ]
}

# op_getenforce: one getenforce run (fork, exec, libselinux, selinuxfs read)
# and nothing else: its output is compared with WANT_GETENFORCE by the shell,
# so no parsing process runs inside the timed loop.
op_getenforce() {
    MO_RC=0
    MO_OUT=$(getenforce 2>&1) || MO_RC=$?
    [ "$MO_RC" -eq 0 ] && [ "$MO_OUT" = "$WANT_GETENFORCE" ]
}

# measure_op METRIC OPFUNC GOAL_US: run OPFUNC in batches until SAMPLE_MS has
# elapsed, WARMUP + SAMPLES times, and record microseconds per operation.
# Every operation must return the reference value. Sets KPI_MEDIAN.
measure_op() {
    mo_name=$1
    mo_op=$2
    mo_n=0
    mo_vals=""
    while [ "$mo_n" -lt $((SAMPLES + WARMUP)) ]; do
        mo_n=$((mo_n + 1))
        monotonic_ms_now
        mo_t0=$MONOTONIC_MS
        mo_ops=0
        while :; do
            mo_b=0
            while [ "$mo_b" -lt 10 ]; do
                mo_b=$((mo_b + 1))
                mo_ops=$((mo_ops + 1))
                if ! "$mo_op"; then
                    BAD="$mo_name exit $MO_RC, output '$(printf '%s' "$MO_OUT" | tr '\n' ' ')' at sample $mo_n operation $mo_ops, expected '$MO_WANT'"
                    return 1
                fi
            done
            monotonic_ms_now
            [ $((MONOTONIC_MS - mo_t0)) -lt "$SAMPLE_MS" ] || break
        done
        mo_el=$((MONOTONIC_MS - mo_t0))
        mo_us=$((mo_el * 1000 / mo_ops))
        if [ "$mo_n" -gt "$WARMUP" ]; then
            echo "$mo_name,$((mo_n - WARMUP)),$mo_ops,$mo_el,$mo_us" >>"$TABLE"
            mo_vals="$mo_vals $mo_us"
        fi
    done
    mo_sorted=$(printf '%s\n' "$mo_vals" | tr ' ' '\n' | grep . | sort -n)
    mo_min=$(printf '%s\n' "$mo_sorted" | head -n 1)
    mo_max=$(printf '%s\n' "$mo_sorted" | tail -n 1)
    KPI_MEDIAN=$(printf '%s\n' "$mo_sorted" | awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}')
    log_info "KPI $mo_name: samples=$SAMPLES sample_ms=$SAMPLE_MS median=${KPI_MEDIAN}us min=${mo_min}us max=${mo_max}us goal<=${3}us (values:$mo_vals)"
    return 0
}

# judge METRIC GOAL_US WHAT: record the KPI verdict against its goal.
judge() {
    if [ "$KPI_MEDIAN" -le "$2" ]; then
        test_result_record PASS "$1 median ${KPI_MEDIAN}us <= goal ${2}us ($3, mode $FIRST)"
    else
        test_result_record FAIL "$1 median ${KPI_MEDIAN}us exceeds goal ${2}us ($3, mode $FIRST)"
    fi
}

log_info "Workload: samples of ${SAMPLE_MS} ms, warm-up $WARMUP, samples $SAMPLES; build: $(uname -r)"
log_info "Goals are generic upper bounds, not derived from this board: selinuxfs enforce read <= ${MAX_MEDIAN_US}us, getenforce <= ${MAX_GETENFORCE_US}us (override with --max-median-us, --max-getenforce-median-us)"
log_info "Timed operation: shell read builtin of $ENFORCE_FILE (no fork), expecting '$WANT_ENFORCE'"
MO_WANT=$WANT_ENFORCE
if ! measure_op selinuxfs_enforce_read op_enforce "$MAX_MEDIAN_US"; then
    test_result_finish FAIL "$BAD"
fi
judge selinuxfs_enforce_read "$MAX_MEDIAN_US" "read of /sys/fs/selinux/enforce"
if command -v getenforce >/dev/null 2>&1; then
    sel_require_getenforce "$FIRST"
    case "$FIRST" in
        enforcing) WANT_GETENFORCE=Enforcing ;;
        *) WANT_GETENFORCE=Permissive ;;
    esac
    MO_WANT=$WANT_GETENFORCE
    log_info "Timed operation: 'getenforce' alone (fork, exec, libselinux), output compared with '$WANT_GETENFORCE' by the shell; run unbounded inside the timed loop so the deadline helper does not add to the measurement; the bounded run above returned"
    if ! measure_op getenforce op_getenforce "$MAX_GETENFORCE_US"; then
        test_result_finish FAIL "$BAD"
    fi
    judge getenforce "$MAX_GETENFORCE_US" "fork, exec, libselinux"
else
    test_result_record FAIL "getenforce not found on an image with SELinux $FIRST (libselinux-bin / libselinux-utils ships it)"
fi
log_info "Results table $TABLE:"
sed -n '1,60p' "$TABLE"

test_result_finish
