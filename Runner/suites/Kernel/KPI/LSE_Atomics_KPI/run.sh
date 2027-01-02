#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure atomic increment cost per worker count: LSE LDADDAL, LSE CASAL and
# LL/SC LDAXR/STLXR on one shared counter with 1, 2, 4 ... and all online
# CPUs, plus LDADDAL on per-worker cache lines with all CPUs. Reports the
# median, minimum and maximum nanoseconds per increment and the aggregate
# million increments per second after a warm-up, and checks every sample's
# total.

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
. "$TOOLS/lib_kernel_hardening.sh"

TESTNAME="LSE_Atomics_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

SAMPLES=7
WARMUP=1
KPI_ITERATIONS=200000
MAX_UNCONTENDED_NS=""
MAX_CONTENDED_NS=""

usage() {
    cat <<EOF
Usage: $0 [options]

  --samples N              Measured samples per operation and worker count (default $SAMPLES)
  --warmup N               Unmeasured warm-up samples (default $WARMUP)
  --kpi-iterations N       Increments per worker and sample (default $KPI_ITERATIONS)
  --max-uncontended-ns N   Optional goal for the median LDADDAL cost of one worker
  --max-contended-ns N     Optional goal for the median LDADDAL cost per worker
                           with every online CPU on the shared counter
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --samples|--warmup|--kpi-iterations|--max-uncontended-ns|--max-contended-ns)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --samples) SAMPLES=$2 ;;
                    --warmup) WARMUP=$2 ;;
                    --kpi-iterations) KPI_ITERATIONS=$2 ;;
                    --max-uncontended-ns) MAX_UNCONTENDED_NS=$2 ;;
                    --max-contended-ns) MAX_CONTENDED_NS=$2 ;;
                esac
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
}

parse_args "$@"

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

for spec in "samples:$SAMPLES:3" "warmup:$WARMUP:0" "kpi-iterations:$KPI_ITERATIONS:1000" \
            "max-uncontended-ns:${MAX_UNCONTENDED_NS:-1}:1" "max-contended-ns:${MAX_CONTENDED_NS:-1}:1"; do
    name=${spec%%:*}
    val=${spec#*:}
    min=${val#*:}
    val=${val%:*}
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "--$name must be a number, got '$val'" ;;
    esac
    [ "$val" -ge "$min" ] || test_result_finish FAIL "--$name must be at least $min, got $val"
done

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr cat uname; then
    test_result_finish SKIP "Image-provided utilities for atomics KPI measurement are unavailable (awk grep sed tr cat uname)"
fi
[ "$(uname -m)" = "aarch64" ] ||
    test_result_finish SKIP "Atomics KPI measurement applies to arm64 kernels, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
hardening_native_ready "$OUT_DIR" || test_result_finish SKIP "$HARDENING_REASON"
log_info "Client probe: $HARDENING_PROBE"
if [ "$(hardening_kv "$HARDENING_PROBE" atomics)" != 1 ]; then
    hardening_feature_absence lse || true
    test_result_finish SKIP "No Armv8.1 LSE atomics for user space (no atomics hwcap): $HARDENING_REASON. LSE atomics cost cannot be measured"
fi
OPS="ldadd cas llsc"

CPUS=$(hardening_online_cpus)
NCPU=$(printf '%s\n' "$CPUS" | tr ',' '\n' | grep -c .)
COUNTS=""
n=1
while [ "$n" -lt "$NCPU" ]; do
    COUNTS="$COUNTS $n"
    n=$((n * 2))
done
COUNTS="$COUNTS $NCPU"

# Workload and build provenance.
{
    printf 'kernel\t%s\n' "$(uname -r)"
    printf 'machine\t%s\n' "$(tr -d '\0' 2>/dev/null </proc/device-tree/model || printf 'unknown')"
    printf 'image\t%s\n' "$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d '"')"
    printf 'python\t%s\n' "$(python3 -c 'import sys; print(sys.version.split()[0])' 2>/dev/null)"
    printf 'cpus\t%s\n' "$CPUS"
    printf 'cpu_parts\t%s\n' "$(hardening_cpu_cluster_leaders | tr '\n' ' ')"
    for policy in /sys/devices/system/cpu/cpufreq/policy*; do
        [ -r "$policy/scaling_governor" ] || continue
        printf 'cpufreq_%s\t%s %s kHz\n' "${policy##*/}" "$(cat "$policy/scaling_governor")" "$(cat "$policy/scaling_cur_freq" 2>/dev/null)"
    done
    printf 'workload\t%s warm-up and %s measured samples, %s increments per worker, workers pinned to the first N online CPUs and released together, one 64-bit counter (shared) or one 128-byte line per worker (private)\n' \
        "$WARMUP" "$SAMPLES" "$KPI_ITERATIONS"
} >"$OUT_DIR/provenance.tsv"
while IFS="$(printf '\t')" read -r k v; do log_info "[provenance] $k: $v"; done <"$OUT_DIR/provenance.tsv"

KPI_TSV="$OUT_DIR/kpi.tsv"
printf 'operation\tworkers\tsamples\tns_per_op_median\tns_per_op_min\tns_per_op_max\tmops_median\tmops_min\tmops_max\n' >"$KPI_TSV"
LOG_MARK=$(kernel_log_mark || printf '0\n')
RUNS=""
for op in $OPS; do
    for n in $COUNTS; do
        RUNS="$RUNS $op:$n"
    done
done
RUNS="$RUNS ldadd-private:$NCPU"
for run in $RUNS; do
    op=${run%:*}
    n=${run#*:}
    out="$OUT_DIR/kpi-$op-$n.log"
    if ! hardening_native atomic-kpi --workdir "$OUT_DIR" --op "$op" --workers "$n" --cpus "$CPUS" \
            --iterations "$KPI_ITERATIONS" --samples "$SAMPLES" --warmup "$WARMUP" >"$out" 2>&1; then
        test_result_record FAIL "$op with $n workers: measurement failed: $(grep -m 1 '^FAIL\|^arm64_hardening_client' "$out" || tail -n 1 "$out")"
        continue
    fi
    line=$(grep '^kpi ' "$out")
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$op" "$n" "$(hardening_kv "$line" samples)" \
        "$(hardening_kv "$line" ns_per_op_median)" "$(hardening_kv "$line" ns_per_op_min)" "$(hardening_kv "$line" ns_per_op_max)" \
        "$(hardening_kv "$line" mops_median)" "$(hardening_kv "$line" mops_min)" "$(hardening_kv "$line" mops_max)" >>"$KPI_TSV"
done

log_info "KPI table (nanoseconds per increment per worker, million increments per second in total), also in $KPI_TSV:"
while IFS= read -r row; do
    log_info "  $(printf '%s\n' "$row" | tr '\t' ' ')"
done <"$KPI_TSV"
for op in $OPS ldadd-private; do
    summary=$(awk -F '\t' -v o="$op" '$1 == o { printf "%s workers %s ns (%s Mops/s), ", $2, $4, $7 }' "$KPI_TSV")
    [ -n "$summary" ] && test_result_record PASS "$op median cost: ${summary%, }"
done
one=$(awk -F '\t' '$1 == "ldadd" && $2 == 1 { print $4 }' "$KPI_TSV")
all=$(awk -F '\t' -v n="$NCPU" '$1 == "ldadd" && $2 == n { print $4 }' "$KPI_TSV")
[ -n "$one" ] && hardening_kpi_goal "Uncontended LDADDAL" "$one" "$MAX_UNCONTENDED_NS" "ns per increment"
[ -n "$all" ] && hardening_kpi_goal "LDADDAL with $NCPU workers on one counter" "$all" "$MAX_CONTENDED_NS" "ns per increment"
lse=$(awk -F '\t' -v n="$NCPU" '$1 == "ldadd" && $2 == n { print $7 }' "$KPI_TSV")
llsc=$(awk -F '\t' -v n="$NCPU" '$1 == "llsc" && $2 == n { print $7 }' "$KPI_TSV")
if [ -n "$lse" ] && [ -n "$llsc" ]; then
    log_info "With $NCPU workers on one counter LDADDAL reached $lse and LL/SC $llsc million increments per second"
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if hardening_scan_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log"; then
        test_result_record FAIL "Kernel logged faults in futex code, user fault signal generation or frame setup, or CPU feature or hotplug code during the measurement, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, messages during the measurement were not checked"
fi

test_result_finish
