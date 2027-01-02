#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure pointer authentication cost on each CPU cluster: a dependent
# PACIA+AUTIA pair against a NOP pair, and a call of a pac-ret leaf
# (PACIASP/AUTIASP) against a plain leaf. Reports the median, minimum and
# maximum nanoseconds per pair or call after a warm-up and the derived
# overheads, with build and workload provenance.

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

TESTNAME="PAuth_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

SAMPLES=15
WARMUP=3
KPI_ITERATIONS=1000000
MAX_SIGN_AUTH_NS=""
MAX_PACRET_CALL_NS=""

usage() {
    cat <<EOF
Usage: $0 [options]

  --samples N              Measured samples per metric and cluster (default $SAMPLES)
  --warmup N               Unmeasured warm-up samples (default $WARMUP)
  --kpi-iterations N       Pairs or calls per sample (default $KPI_ITERATIONS)
  --max-sign-auth-ns N     Optional goal for the PACIA+AUTIA pair overhead over a NOP pair
  --max-pacret-call-ns N   Optional goal for the pac-ret call overhead over a plain call
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --samples|--warmup|--kpi-iterations|--max-sign-auth-ns|--max-pacret-call-ns)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --samples) SAMPLES=$2 ;;
                    --warmup) WARMUP=$2 ;;
                    --kpi-iterations) KPI_ITERATIONS=$2 ;;
                    --max-sign-auth-ns) MAX_SIGN_AUTH_NS=$2 ;;
                    --max-pacret-call-ns) MAX_PACRET_CALL_NS=$2 ;;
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
            "max-sign-auth-ns:${MAX_SIGN_AUTH_NS:-1}:1" "max-pacret-call-ns:${MAX_PACRET_CALL_NS:-1}:1"; do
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
    test_result_finish SKIP "Image-provided utilities for pointer authentication KPI measurement are unavailable (awk grep sed tr cat uname)"
fi
[ "$(uname -m)" = "aarch64" ] ||
    test_result_finish SKIP "Pointer authentication KPI measurement applies to arm64 kernels, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
hardening_native_ready "$OUT_DIR" || test_result_finish SKIP "$HARDENING_REASON"
log_info "Client probe: $HARDENING_PROBE"
if [ "$(hardening_kv "$HARDENING_PROBE" paca)" != 1 ]; then
    hardening_feature_absence pauth || true
    test_result_finish SKIP "No Armv8.3 address authentication for user space (no paca hwcap): $HARDENING_REASON. There is no pointer authentication cost to measure"
fi

hardening_cpu_cluster_leaders >"$OUT_DIR/clusters.txt"
[ -s "$OUT_DIR/clusters.txt" ] || test_result_finish FAIL "No online CPU was found to measure on"
{
    printf 'kernel\t%s\n' "$(uname -r)"
    printf 'machine\t%s\n' "$(tr -d '\0' 2>/dev/null </proc/device-tree/model || printf 'unknown')"
    printf 'image\t%s\n' "$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d '"')"
    printf 'python\t%s\n' "$(python3 -c 'import sys; print(sys.version.split()[0])' 2>/dev/null)"
    printf 'pauth_level\t%s (%s)\n' "$(hardening_kv "$HARDENING_PROBE" pauth_level)" "$(hardening_kv "$HARDENING_PROBE" pauth_field)"
    for policy in /sys/devices/system/cpu/cpufreq/policy*; do
        [ -r "$policy/scaling_governor" ] || continue
        printf 'cpufreq_%s\t%s %s kHz\n' "${policy##*/}" "$(cat "$policy/scaling_governor")" "$(cat "$policy/scaling_cur_freq" 2>/dev/null)"
    done
    printf 'workload\t%s warm-up and %s measured samples of %s dependent pairs or calls in native code, one pinned process per cluster leader\n' \
        "$WARMUP" "$SAMPLES" "$KPI_ITERATIONS"
} >"$OUT_DIR/provenance.tsv"
while IFS="$(printf '\t')" read -r k v; do log_info "[provenance] $k: $v"; done <"$OUT_DIR/provenance.tsv"

KPI_TSV="$OUT_DIR/kpi.tsv"
printf 'cpu\tpart\tmetric\tsamples\tns_median\tns_min\tns_max\n' >"$KPI_TSV"
LOG_MARK=$(kernel_log_mark || printf '0\n')
while read -r cpu part; do
    out="$OUT_DIR/kpi-cpu$cpu.log"
    if ! hardening_native pac-kpi --workdir "$OUT_DIR" --cpu "$cpu" --iterations "$KPI_ITERATIONS" \
            --samples "$SAMPLES" --warmup "$WARMUP" >"$out" 2>&1; then
        test_result_record FAIL "CPU$cpu ($part): measurement failed: $(tail -n 1 "$out")"
        continue
    fi
    awk -v c="$cpu" -v p="$part" '$1 == "kpi" {
        for (i = 2; i <= NF; i++) { split($i, kv, "="); f[kv[1]] = kv[2] }
        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", c, p, f["metric"], f["samples"], f["ns_median"], f["ns_min"], f["ns_max"]
    }' "$out" >>"$KPI_TSV"
    over=$(grep '^overhead ' "$out")
    pair=$(hardening_kv "$over" sign_auth_pair_ns)
    call=$(hardening_kv "$over" pacret_call_ns)
    if [ -z "$pair" ] || [ -z "$call" ]; then
        test_result_record FAIL "CPU$cpu ($part): the client reported no overhead, see $out"
        continue
    fi
    test_result_record PASS "CPU$cpu ($part): a PACIA+AUTIA pair costs $pair ns over a NOP pair and a pac-ret call $call ns over a plain call (medians)"
    hardening_kpi_goal "CPU$cpu ($part) PACIA+AUTIA overhead" "$pair" "$MAX_SIGN_AUTH_NS" ns
    hardening_kpi_goal "CPU$cpu ($part) pac-ret call overhead" "$call" "$MAX_PACRET_CALL_NS" ns
done <"$OUT_DIR/clusters.txt"
log_info "KPI table (nanoseconds per pair or call), also in $KPI_TSV:"
while IFS= read -r row; do
    log_info "  $(printf '%s\n' "$row" | tr '\t' ' ')"
done <"$KPI_TSV"

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if hardening_scan_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log"; then
        test_result_record FAIL "Kernel logged faults in pointer authentication, signal or user fault handling during the measurement, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, messages during the measurement were not checked"
fi

test_result_finish
