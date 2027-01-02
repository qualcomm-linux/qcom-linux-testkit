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
. "$TOOLS/lib_kvmtool.sh"

TESTNAME="KVM_Kvmtool_Guest_KPI"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM
CLEAN_PIDS=""

cleanup() {
    for cl_p in $CLEAN_PIDS; do
        if kill -0 "$cl_p" 2>/dev/null; then
            kill -TERM "$cl_p" 2>/dev/null || true
            sleep 1
            kill -KILL "$cl_p" 2>/dev/null || true
        fi
    done
    for cl_f in $CLEAN_FILES; do
        rm -f "$cl_f" 2>/dev/null || true
    done
}
CLEAN_FILES=""
trap cleanup EXIT

usage() {
    cat <<EOF
Usage: $0 [options]
  --lkvm PATH          lkvm binary (default: staged APP_FALLBACK_DIR/lkvm, then PATH)
  --kernel FILE        guest kernel Image (default: image paths, host /boot)
  --initrd FILE        optional guest initramfs
  --cmdline STR        guest kernel command line (default: $KT_CMDLINE)
  --cpus N             guest vCPUs (default: $KT_CPUS)
  --mem-mb N           guest memory in MiB, min 64 (default: $KT_MEM)
  --boot-timeout S     seconds to reach the guest boot marker (default: $KT_BOOT_TIMEOUT)
  --stop-timeout S     seconds for lkvm stop to end the guest (default: $KT_STOP_TIMEOUT)
  --samples N          measured boots after one warm-up (default: 5)
  --max-boot-ms N      median boot goal, 0 = none (default: 0)
  --max-stop-ms N      median stop goal, 0 = none (default: 0)
EOF
}

kvmtool_env_defaults
SAMPLES=5
MAX_BOOT_MS=0
MAX_STOP_MS=0
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --samples)
            [ $# -ge 2 ] || test_result_finish FAIL "Missing value for --samples"
            SAMPLES="$2"
            shift 2
            ;;
        --max-boot-ms)
            [ $# -ge 2 ] || test_result_finish FAIL "Missing value for --max-boot-ms"
            MAX_BOOT_MS="$2"
            shift 2
            ;;
        --max-stop-ms)
            [ $# -ge 2 ] || test_result_finish FAIL "Missing value for --max-stop-ms"
            MAX_STOP_MS="$2"
            shift 2
            ;;
        *)
            kvmtool_common_opt "$@"
            kt_orc=$?
            if [ "$kt_orc" -eq 0 ]; then
                shift "$KT_SHIFT"
                continue
            fi
            if [ "$kt_orc" -eq 2 ]; then
                usage >&2
                test_result_finish FAIL "Invalid or missing value for option $1"
            fi
            usage >&2
            test_result_finish FAIL "Unknown option: $1"
            ;;
    esac
done

ensure_reasonable_clock || true
wait_for_time_sync || true
kvmtool_prereq "$KT_BIN_OPT"
RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence directory"
KMARK=$(kernel_log_mark 2>/dev/null || true)
FAILS=0
FIRST_FAIL=""

note_fail() {
    FAILS=$((FAILS + 1))
    log_fail "$*"
    if [ -z "$FIRST_FAIL" ]; then
        FIRST_FAIL="$*"
    fi
}


# boot_guest <name> <cpus> <log> [extra lkvm args]: start and wait for the boot
# marker. Returns 0 booted, 1 exited early, 2 timeout. KT_PID is the guest.
boot_guest() {
    bg_name=$1
    bg_cpus=$2
    bg_log=$3
    shift 3
    kvmtool_start "$bg_name" "$bg_log" "$bg_cpus" "$KT_MEM" "$@"
    CLEAN_PIDS="$CLEAN_PIDS $KT_PID"
    kvmtool_wait_boot "$KT_PID" "$bg_log" "$KT_BOOT_TIMEOUT"
    bg_rc=$?
    log_info "step boot[$bg_name]: rc=$bg_rc boot_ms=$KT_BOOT_MS"
    return "$bg_rc"
}

# end_guest <name> <pid> <log>: lkvm stop must end the guest without a signal.
end_guest() {
    eg_t0=$(get_monotonic_ms)
    kvmtool_stop "$1" "$2" "$KT_STOP_TIMEOUT"
    eg_how=$?
    KT_STOP_MS=$(($(get_monotonic_ms) - eg_t0))
    log_info "step stop[$1]: how=$eg_how (0 stop, 1 TERM, 2 KILL) lkvm_rc=$KT_EXIT_RC stop_ms=$KT_STOP_MS"
    if [ "$eg_how" -ne 0 ]; then
        note_fail "guest $1 did not end with lkvm stop within ${KT_STOP_TIMEOUT}s (needed signal level $eg_how)"
        return 1
    fi
    eg_left=$(kvmtool_count "$1")
    if [ "$eg_left" -ne 0 ]; then
        note_fail "guest $1: $eg_left lkvm process(es) left after stop"
        return 1
    fi
    return 0
}

# check_boot <name> <rc> <log>: print the verdict evidence for a boot result.
check_boot() {
    case "$2" in
        0) return 0 ;;
        1) note_fail "guest $1: lkvm exited before the guest reached the kernel boot marker (exit status in console below)" ;;
        *) note_fail "guest $1: no boot marker within ${KT_BOOT_TIMEOUT}s" ;;
    esac
    kvmtool_tail "$3" 40
    return 1
}

kvmtool_min_uint "$SAMPLES" 1 || test_result_finish FAIL "Invalid --samples: $SAMPLES"
kvmtool_is_uint "$MAX_BOOT_MS" || test_result_finish FAIL "Invalid --max-boot-ms: $MAX_BOOT_MS"
kvmtool_is_uint "$MAX_STOP_MS" || test_result_finish FAIL "Invalid --max-stop-ms: $MAX_STOP_MS"
if sleep 0.1 2>/dev/null; then
    KT_POLL=0.1
    export KT_POLL
fi
log_info "KPI: workload=kvmtool direct-boot of $KT_KERNEL, cpus=$KT_CPUS mem=${KT_MEM}MiB, 1 warm-up + $SAMPLES samples, poll=$(kvmtool_poll_interval)s (stop/boot resolution), goals boot=${MAX_BOOT_MS} stop=${MAX_STOP_MS} (0 = none)"
boots=""
stops=""
k=0
while [ "$k" -le "$SAMPLES" ]; do
    g="tkkt-$$-k"
    glog="$RESULT_DIR/guest-$k.log"
    boot_guest "$g" "$KT_CPUS" "$glog"
    rc=$?
    b=$KT_BOOT_MS
    if ! check_boot "$g" "$rc" "$glog"; then
        end_guest "$g" "$KT_PID" "$glog" || true
        break
    fi
    end_guest "$g" "$KT_PID" "$glog" || true
    s=$KT_STOP_MS
    if [ "$k" -eq 0 ]; then
        log_info "sample warm-up: boot_ms=$b stop_ms=$s (discarded)"
    else
        log_info "sample $k: boot_ms=$b stop_ms=$s"
        boots="$boots $b"
        stops="$stops $s"
    fi
    k=$((k + 1))
done
if [ "$FAILS" -eq 0 ]; then
    read -r bmin bmed bmax <<EOF
$(kvmtool_stats "$boots")
EOF
    read -r smin smed smax <<EOF
$(kvmtool_stats "$stops")
EOF
    {
        printf 'metric,unit,samples,min,median,max\n'
        printf 'guest_kernel_boot,ms,%s,%s,%s,%s\n' "$SAMPLES" "$bmin" "$bmed" "$bmax"
        printf 'guest_stop,ms,%s,%s,%s,%s\n' "$SAMPLES" "$smin" "$smed" "$smax"
    } >"$RESULT_DIR/kpi.csv"
    log_info "KPI table (build: $(uname -r), guest kernel $KT_KERNEL, ${KT_CPUS} vCPU, ${KT_MEM} MiB):"
    cat "$RESULT_DIR/kpi.csv"
    if [ "$MAX_BOOT_MS" -gt 0 ] && [ "$bmed" -gt "$MAX_BOOT_MS" ]; then
        note_fail "median guest boot ${bmed}ms exceeds goal ${MAX_BOOT_MS}ms"
    fi
    if [ "$MAX_STOP_MS" -gt 0 ] && [ "$smed" -gt "$MAX_STOP_MS" ]; then
        note_fail "median guest stop ${smed}ms exceeds goal ${MAX_STOP_MS}ms"
    fi
    if [ "$bmed" -le 0 ]; then
        note_fail "invalid measurement: median boot time ${bmed}ms"
    fi
fi

if [ -n "$KMARK" ]; then
    if kvmtool_kernel_faults "$KMARK" "$RESULT_DIR"; then
        note_fail "KVM fault in the kernel log during the run: ${KT_FAULT_FIRST:-see $RESULT_DIR/kvm-faults.log}"
    fi
fi
if [ "$FAILS" -gt 0 ]; then
    test_result_finish FAIL "$FAILS check(s) failed, first: $FIRST_FAIL"
fi
test_result_finish PASS "guest kernel-boot and stop latency were measured and met the goals when supplied"
