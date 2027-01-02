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

TESTNAME="KVM_Kvmtool_Guest_Concurrency"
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
  --guests N           concurrent guests (default: min(4, nproc), at least 2)
  --churn N            restarts of guest 1 while the others run (default: 2)
EOF
}

kvmtool_env_defaults
GUESTS=""
CHURN=2
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --guests)
            [ $# -ge 2 ] || test_result_finish FAIL "Missing value for --guests"
            GUESTS="$2"
            shift 2
            ;;
        --churn)
            [ $# -ge 2 ] || test_result_finish FAIL "Missing value for --churn"
            kvmtool_is_uint "$2" || test_result_finish FAIL "Invalid --churn: $2"
            CHURN="$2"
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

if [ -z "$GUESTS" ]; then
    GUESTS=$(nproc 2>/dev/null || echo 2)
    if [ "$GUESTS" -gt 4 ]; then
        GUESTS=4
    fi
    if [ "$GUESTS" -lt 2 ]; then
        GUESTS=2
    fi
fi
kvmtool_min_uint "$GUESTS" 2 || test_result_finish FAIL "Invalid --guests: $GUESTS"
log_info "concurrency: guests=$GUESTS churn=$CHURN (each guest 1-2 vCPUs, ${KT_MEM}MiB, distinct names)"
i=1
while [ "$i" -le "$GUESTS" ]; do
    cpus=$((1 + i % 2))
    kvmtool_start "tkkt-$$-g$i" "$RESULT_DIR/guest-$i.log" "$cpus" "$KT_MEM"
    CLEAN_PIDS="$CLEAN_PIDS $KT_PID"
    printf '%s %s\n' "$KT_PID" "$cpus" >"$RESULT_DIR/guest-$i.pid"
    i=$((i + 1))
done
i=1
while [ "$i" -le "$GUESTS" ]; do
    read -r pid cpus <"$RESULT_DIR/guest-$i.pid"
    glog="$RESULT_DIR/guest-$i.log"
    kvmtool_wait_boot "$pid" "$glog" "$KT_BOOT_TIMEOUT"
    rc=$?
    log_info "step boot[g$i]: rc=$rc boot_ms=$KT_BOOT_MS pid=$pid"
    if check_boot "g$i" "$rc" "$glog"; then
        got=$(kvmtool_vcpus "$glog")
        banners=$(grep -c 'Linux version' "$glog")
        if [ "$got" = "$cpus" ] && [ "$banners" -eq 1 ]; then
            log_pass "guest g$i: $got vCPU(s) as requested, one private console banner"
        else
            note_fail "guest g$i: vCPUs '${got:-none}' (want $cpus), banners $banners (want 1): consoles are mixed or the guest is wrong"
        fi
    fi
    i=$((i + 1))
done

# Churn: restart guest 1 while the others keep running.
c=1
while [ "$c" -le "$CHURN" ]; do
    read -r pid cpus <"$RESULT_DIR/guest-1.pid"
    end_guest "tkkt-$$-g1" "$pid" "$RESULT_DIR/guest-1.log" || true
    i=2
    alive=0
    while [ "$i" -le "$GUESTS" ]; do
        read -r opid _ <"$RESULT_DIR/guest-$i.pid"
        if kill -0 "$opid" 2>/dev/null; then
            alive=$((alive + 1))
        fi
        i=$((i + 1))
    done
    if [ "$alive" -ne $((GUESTS - 1)) ]; then
        note_fail "churn $c: only $alive of $((GUESTS - 1)) sibling guests still run after restarting g1"
    fi
    glog="$RESULT_DIR/guest-1-churn$c.log"
    kvmtool_start "tkkt-$$-g1" "$glog" "$cpus" "$KT_MEM"
    CLEAN_PIDS="$CLEAN_PIDS $KT_PID"
    printf '%s %s\n' "$KT_PID" "$cpus" >"$RESULT_DIR/guest-1.pid"
    kvmtool_wait_boot "$KT_PID" "$glog" "$KT_BOOT_TIMEOUT"
    rc=$?
    log_info "step churn[$c]: rc=$rc boot_ms=$KT_BOOT_MS alive_siblings=$alive"
    check_boot "g1-churn$c" "$rc" "$glog" || true
    c=$((c + 1))
done

i=1
while [ "$i" -le "$GUESTS" ]; do
    read -r pid cpus <"$RESULT_DIR/guest-$i.pid"
    end_guest "tkkt-$$-g$i" "$pid" "$RESULT_DIR/guest-$i.log" || true
    i=$((i + 1))
done

if [ -n "$KMARK" ]; then
    if kvmtool_kernel_faults "$KMARK" "$RESULT_DIR"; then
        note_fail "KVM fault in the kernel log during the run: ${KT_FAULT_FIRST:-see $RESULT_DIR/kvm-faults.log}"
    fi
fi
if [ "$FAILS" -gt 0 ]; then
    test_result_finish FAIL "$FAILS check(s) failed, first: $FIRST_FAIL"
fi
test_result_finish PASS "concurrent guests booted with private consoles and matching vCPUs, survived restart churn and ended cleanly"
