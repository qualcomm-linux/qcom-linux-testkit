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

TESTNAME="KVM_Kvmtool_Guest_Negative_Validation"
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

EOF
}

kvmtool_env_defaults

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;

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


# Case 1: unreadable kernel path.
nlog="$RESULT_DIR/neg-kernel.log"
if kvmtool_run_bounded "$nlog" 30 "$KT_BIN" run --name "tkkt-$$-nk" -k /nonexistent/tkkt-Image -c 1 -m "$KT_MEM"; then
    if [ "$KT_EXIT_RC" -ne 0 ]; then
        log_pass "missing kernel rejected: lkvm exit status $KT_EXIT_RC, message: $(head -n 1 "$nlog" | cut -c1-120)"
    else
        note_fail "lkvm run with a missing kernel exited 0"
    fi
else
    note_fail "lkvm run with a missing kernel did not exit within 30s (hang)"
fi

# Case 2: a kernel file that is not an Image.
junk="$RESULT_DIR/junk-Image"
dd if=/dev/urandom of="$junk" bs=1024 count=64 2>/dev/null
CLEAN_FILES="$CLEAN_FILES $junk"
nlog="$RESULT_DIR/neg-junk.log"
if kvmtool_run_bounded "$nlog" 30 "$KT_BIN" run --name "tkkt-$$-nj" -k "$junk" -c 1 -m "$KT_MEM"; then
    if [ "$KT_EXIT_RC" -ne 0 ]; then
        log_pass "non-Image kernel rejected: exit status $KT_EXIT_RC, message: $(head -n 1 "$nlog" | cut -c1-120)"
    else
        note_fail "lkvm run with a random-data kernel exited 0"
    fi
else
    note_fail "lkvm run with a random-data kernel did not exit within 30s and was killed"
    kvmtool_tail "$nlog" 20
fi

# Case 3: missing disk image.
nlog="$RESULT_DIR/neg-disk.log"
if kvmtool_run_bounded "$nlog" 30 "$KT_BIN" run --name "tkkt-$$-nd" -k "$KT_KERNEL" -c 1 -m "$KT_MEM" -d /nonexistent/tkkt-disk.img; then
    if [ "$KT_EXIT_RC" -ne 0 ]; then
        log_pass "missing disk rejected: exit status $KT_EXIT_RC, message: $(head -n 1 "$nlog" | cut -c1-120)"
    else
        note_fail "lkvm run with a missing disk image exited 0"
    fi
else
    note_fail "lkvm run with a missing disk image did not exit within 30s (hang)"
    kvmtool_tail "$nlog" 20
fi

# Case 4: stop of an unknown guest fails and does not disturb a running one.
g="tkkt-$$-ok"
glog="$RESULT_DIR/neg-sibling.log"
kvmtool_start "$g" "$glog" 1 "$KT_MEM"
CLEAN_PIDS="$CLEAN_PIDS $KT_PID"
gpid=$KT_PID
kvmtool_wait_boot "$gpid" "$glog" "$KT_BOOT_TIMEOUT"
rc=$?
if [ "$rc" -ne 0 ]; then
    note_fail "sibling guest did not boot (rc=$rc), stop-unknown case not run"
    kvmtool_tail "$glog" 40
else
    "$KT_BIN" stop --name "tkkt-$$-nonexistent" >"$RESULT_DIR/neg-stop.log" 2>&1
    src=$?
    log_info "step stop-unknown: lkvm stop rc=$src output: $(head -n 1 "$RESULT_DIR/neg-stop.log" | cut -c1-120)"
    if [ "$src" -eq 0 ]; then
        note_fail "lkvm stop of an unknown guest name returned 0"
    else
        log_pass "lkvm stop of an unknown guest failed with status $src"
    fi
    if kill -0 "$gpid" 2>/dev/null; then
        log_pass "running guest $g survived the stop of an unknown name"
    else
        note_fail "running guest $g died after lkvm stop of an unknown name"
    fi
fi
if kill -0 "$gpid" 2>/dev/null; then
    kt_t0=$(get_monotonic_ms)
    kvmtool_stop "$g" "$gpid" "$KT_STOP_TIMEOUT"
    how=$?
    log_info "step stop[$g]: how=$how lkvm_rc=$KT_EXIT_RC stop_ms=$(($(get_monotonic_ms) - kt_t0))"
    if [ "$how" -ne 0 ]; then
        note_fail "guest $g needed a signal to end (level $how)"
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
test_result_finish PASS "lkvm rejected bad kernel, junk kernel and bad disk within bounded time and stop of an unknown guest did not disturb a running one"
