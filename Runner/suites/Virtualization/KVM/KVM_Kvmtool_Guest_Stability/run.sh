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

TESTNAME="KVM_Kvmtool_Guest_Stability"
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
  --iterations N       boot/stop cycles (default: 5)
  --duration S         run for S seconds instead (default: 0)
  --fd-slack N         allowed lkvm fd growth over warm-up (default: 16)
  --mem-leak-kb N      MemAvailable drop gate, 0 = report only (default: 0)
EOF
}

kvmtool_env_defaults
ITERATIONS=5
DURATION=0
FD_SLACK=16
MEM_LEAK_KB=0
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --iterations)
            [ $# -ge 2 ] || test_result_finish FAIL "Missing value for --iterations"
            ITERATIONS="$2"
            shift 2
            ;;
        --duration)
            [ $# -ge 2 ] || test_result_finish FAIL "Missing value for --duration"
            DURATION="$2"
            shift 2
            ;;
        --fd-slack)
            [ $# -ge 2 ] || test_result_finish FAIL "Missing value for --fd-slack"
            kvmtool_is_uint "$2" || test_result_finish FAIL "Invalid --fd-slack: $2"
            FD_SLACK="$2"
            shift 2
            ;;
        --mem-leak-kb)
            [ $# -ge 2 ] || test_result_finish FAIL "Missing value for --mem-leak-kb"
            kvmtool_is_uint "$2" || test_result_finish FAIL "Invalid --mem-leak-kb: $2"
            MEM_LEAK_KB="$2"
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

kvmtool_min_uint "$ITERATIONS" 1 || test_result_finish FAIL "Invalid --iterations: $ITERATIONS"
kvmtool_is_uint "$DURATION" || test_result_finish FAIL "Invalid --duration: $DURATION"
avail_kb() { awk '/^MemAvailable:/ {print $2}' /proc/meminfo; }
log_info "stability: iterations=$ITERATIONS duration=${DURATION}s cpus=$KT_CPUS fd_slack=$FD_SLACK mem_leak_kb=$MEM_LEAK_KB"
t_start=$(get_monotonic_seconds)
it=1
base_fd=""
base_mem=""
while :; do
    g="tkkt-$$-s"
    glog="$RESULT_DIR/guest-$it.log"
    got=""
    fds=""
    boot_guest "$g" "$KT_CPUS" "$glog"
    rc=$?
    if check_boot "$g" "$rc" "$glog"; then
        got=$(kvmtool_vcpus "$glog")
        fds=$(kvmtool_fdcount "$KT_PID")
        if [ "$got" != "$KT_CPUS" ]; then
            note_fail "iteration $it: guest reports '${got:-none}' vCPU(s), want $KT_CPUS"
        fi
        if [ -z "$base_fd" ]; then
            base_fd=$fds
        elif [ "$fds" -gt $((base_fd + FD_SLACK)) ]; then
            note_fail "iteration $it: lkvm holds $fds fds, warm-up baseline $base_fd, slack $FD_SLACK"
        fi
    fi
    end_guest "$g" "$KT_PID" "$glog" || true
    mem=$(avail_kb)
    if [ -z "$base_mem" ]; then
        base_mem=$mem
    fi
    log_info "iteration $it: boot rc=$rc vcpus=${got:-n/a} lkvm_fds=${fds:-n/a} MemAvailable=${mem}kB (baseline ${base_mem}kB) failures=$FAILS"
    if [ "$FAILS" -gt 0 ]; then
        log_fail "stopping at the first failing iteration $it"
        break
    fi
    if ! kvm_check_device_node >/dev/null 2>&1; then
        note_fail "iteration $it: /dev/kvm no longer usable"
        break
    fi
    it=$((it + 1))
    if [ "$DURATION" -gt 0 ]; then
        if [ $(($(get_monotonic_seconds) - t_start)) -ge "$DURATION" ]; then
            break
        fi
    elif [ "$it" -gt "$ITERATIONS" ]; then
        break
    fi
done
drop=$((base_mem - $(avail_kb)))
log_info "summary: iterations_run=$((it - 1)) MemAvailable_drop=${drop}kB (gate ${MEM_LEAK_KB}kB, 0 = report only) elapsed=$(($(get_monotonic_seconds) - t_start))s"
if [ "$MEM_LEAK_KB" -gt 0 ] && [ "$drop" -gt "$MEM_LEAK_KB" ]; then
    note_fail "MemAvailable dropped ${drop}kB over the run, gate ${MEM_LEAK_KB}kB"
fi

if [ -n "$KMARK" ]; then
    if kvmtool_kernel_faults "$KMARK" "$RESULT_DIR"; then
        note_fail "KVM fault in the kernel log during the run: ${KT_FAULT_FIRST:-see $RESULT_DIR/kvm-faults.log}"
    fi
fi
if [ "$FAILS" -gt 0 ]; then
    test_result_finish FAIL "$FAILS check(s) failed, first: $FIRST_FAIL"
fi
test_result_finish PASS "repeated guest boot and stop stayed correct with stable fds, no leftover process and no KVM fault"
