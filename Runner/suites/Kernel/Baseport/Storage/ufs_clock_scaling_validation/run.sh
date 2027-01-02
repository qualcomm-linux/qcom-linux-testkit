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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"

TESTNAME="ufs_clock_scaling_validation"
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

DEFAULT_ATTEMPTS=5
DEFAULT_SIZE_MB=1024
DEFAULT_IDLE_TIMEOUT=30
DEFAULT_IO_TIMEOUT=300
ATTEMPTS=$DEFAULT_ATTEMPTS
SIZE_MB=$DEFAULT_SIZE_MB
IDLE_TIMEOUT=$DEFAULT_IDLE_TIMEOUT
IO_TIMEOUT=$DEFAULT_IO_TIMEOUT
WORK_DIR=""

# usage
# Print the supported options and their defaults to stderr.
usage() {
    echo "Usage: $0 [--attempts N] [--size-mb MB] [--idle-timeout SEC] [--io-timeout SEC] [--work-dir DIR]" >&2
    echo " --attempts N        Maximum tries, the test passes on the first good one (default: $DEFAULT_ATTEMPTS)" >&2
    echo " --size-mb MB        Data written per attempt to generate load (default: $DEFAULT_SIZE_MB)" >&2
    echo " --idle-timeout SEC  Time allowed for the clock to return to its minimum after the load (default: $DEFAULT_IDLE_TIMEOUT)" >&2
    echo " --io-timeout SEC    Time allowed for each load write (default: $DEFAULT_IO_TIMEOUT)" >&2
    echo " --work-dir DIR      UFS-backed directory for the scratch file (default: current directory)" >&2
}

# check_uint <option> <value> <min> <max>
# Fail the run unless the value is a decimal integer within the range.
check_uint() {
    if ! is_decimal_in_range "$2" "$3" "$4"; then
        log_fail "$1 must be a decimal integer from $3 to $4 without leading zeros, got '$2'"
        usage
        test_result_finish FAIL "$TESTNAME prerequisite or argument check failed, see preceding diagnostic"
    fi
}

# parse_args <arguments...>
# Parse and validate the command line before any state on the device changes.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            --attempts)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                shift
                ATTEMPTS="$1"
                ;;
            --size-mb)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                shift
                SIZE_MB="$1"
                ;;
            --idle-timeout)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                shift
                IDLE_TIMEOUT="$1"
                ;;
            --io-timeout)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                shift
                IO_TIMEOUT="$1"
                ;;
            --work-dir)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                shift
                WORK_DIR="$1"
                ;;
            *)
                log_warn "Unknown option: $1"
                usage
                test_result_finish FAIL "$TESTNAME prerequisite or argument check failed, see preceding diagnostic"
                ;;
        esac
        shift
    done

    check_uint --attempts "$ATTEMPTS" 1 100
    check_uint --size-mb "$SIZE_MB" 1 65536
    check_uint --idle-timeout "$IDLE_TIMEOUT" 1 3600
    check_uint --io-timeout "$IO_TIMEOUT" 1 86400
}

parse_args "$@"

if ! CHECK_DEPS_RECOVER=0 CHECK_DEPS_NO_EXIT=1 \
    check_dependencies dd readlink awk mktemp wc cat grep tr df sync sleep kill date rm; then
    test_result_finish SKIP "Image lacks utilities required to generate UFS load and read devfreq"
fi

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"
SCRATCH_DIR=""
STORAGE_LOAD_PID=""

# Applicability: a bound UFS host must exist. Runtime driver binding decides
# this, not the filesystem type that happens to hold the root partition.
log_info "Looking for a block device beneath a bound UFS host"
block_dev=$(detect_ufs_partition_block)
if [ -z "$block_dev" ]; then
    # A UFS host that failed to probe also leaves no block device, so a kernel
    # UFS error here is a failure and not proof that the device is not UFS.
    if storage_ufs_no_device_errors "$OUT_DIR"; then
        test_result_finish FAIL "No UFS block device registered and UFS kernel errors were captured in $OUT_DIR/dmesg-no-ufs"
    fi
    test_result_finish SKIP "No block device with a bound UFS host found in sysfs"
fi

if ! ufs_host=$(storage_ufs_host_node "/sys/class/block/${block_dev##*/}"); then
    test_result_finish FAIL "Cannot resolve the UFS host controller for $block_dev"
fi
log_info "UFS block device: $block_dev, host controller: $ufs_host"
storage_ufs_log_hosts "$ufs_host" "$block_dev"

# The clock only scales when the host driver enables clock scaling.
if cs_val=$(sysfs_attr_read "$ufs_host/capabilities/clock_scaling"); then
    if [ "$cs_val" = 0 ]; then
        test_result_finish SKIP "The host does not enable clock scaling (capabilities/clock_scaling is 0)"
    fi
else
    cs_val=""
    log_warn "Cannot read $ufs_host/capabilities/clock_scaling, continuing without the clock scaling check"
fi

# Userspace can switch scaling off at run time through clkscale_enable. The
# driver then suspends devfreq and holds the clock at its maximum, so the clock
# can never come back down and that is a setting, not a defect.
if cse_val=$(sysfs_attr_read "$ufs_host/clkscale_enable"); then
    if [ "$cse_val" = 0 ]; then
        test_result_finish SKIP "Clock scaling is switched off ($ufs_host/clkscale_enable is 0), so the clock is held at its maximum"
    fi
else
    cse_val=""
    log_warn "Cannot read $ufs_host/clkscale_enable, continuing without the check"
fi

DEVFREQ_DIR=""
for ucs_dir in "$ufs_host"/devfreq/*; do
    if [ -r "$ucs_dir/cur_freq" ] && [ -r "$ucs_dir/min_freq" ] && [ -r "$ucs_dir/max_freq" ]; then
        DEVFREQ_DIR="$ucs_dir"
        break
    fi
done
if [ -z "$DEVFREQ_DIR" ]; then
    if [ -n "$cs_val" ]; then
        test_result_finish FAIL "Clock scaling is enabled but $ufs_host/devfreq has no node with cur_freq, min_freq and max_freq"
    fi
    test_result_finish SKIP "Unable to verify clock scaling: no devfreq node with cur_freq, min_freq and max_freq under $ufs_host"
fi

MIN_FREQ=$(sysfs_attr_read "$DEVFREQ_DIR/min_freq") || MIN_FREQ=""
MAX_FREQ=$(sysfs_attr_read "$DEVFREQ_DIR/max_freq") || MAX_FREQ=""
GOVERNOR=$(sysfs_attr_read "$DEVFREQ_DIR/governor") || GOVERNOR="unreadable"
if ! is_unsigned_number "$MIN_FREQ" || ! is_unsigned_number "$MAX_FREQ"; then
    test_result_finish FAIL "Cannot read numeric min_freq and max_freq under $DEVFREQ_DIR"
fi
log_info "devfreq: $DEVFREQ_DIR, min_freq=$MIN_FREQ, max_freq=$MAX_FREQ, governor=$GOVERNOR, clkscale_enable=${cse_val:-unreadable}, cur_freq=$(sysfs_attr_read "$DEVFREQ_DIR/cur_freq")"

# The clock can only be seen scaling when it is free to move with the load.
if [ "$MIN_FREQ" -ge "$MAX_FREQ" ]; then
    test_result_finish SKIP "The devfreq range is pinned (min_freq=$MIN_FREQ, max_freq=$MAX_FREQ), so the clock cannot scale"
fi
case "$GOVERNOR" in
    performance|powersave|userspace)
        test_result_finish SKIP "The devfreq governor is $GOVERNOR, which does not scale the clock with the load"
        ;;
esac

if [ -z "$WORK_DIR" ]; then
    WORK_DIR="$PWD"
fi
storage_ufs_workdir_check "$WORK_DIR" "$SIZE_MB"
case "$?" in
    0)
        ;;
    2|4)
        test_result_finish FAIL "$STORAGE_WORKDIR_REASON"
        ;;
    *)
        test_result_finish SKIP "$STORAGE_WORKDIR_REASON, use --work-dir"
        ;;
esac

SCRATCH_DIR=$(mktemp -d "$WORK_DIR/ufs-clock-scaling-data.XXXXXX") ||
    test_result_finish FAIL "Cannot create the scratch directory under $WORK_DIR"

# ufs_clock_scaling_cleanup
# Stop a still-running load writer and remove only the scratch directory this run created.
ufs_clock_scaling_cleanup() {
    if [ -n "$STORAGE_LOAD_PID" ]; then
        kill "$STORAGE_LOAD_PID" 2>/dev/null
        wait "$STORAGE_LOAD_PID" 2>/dev/null
    fi
    if [ -n "$SCRATCH_DIR" ]; then
        rm -rf "$SCRATCH_DIR"
    fi
}
trap ufs_clock_scaling_cleanup 0
trap 'test_result_finish FAIL "UFS clock scaling validation interrupted"' HUP INT TERM

# ufs_clock_scaling_cur_freq
# Print the current devfreq frequency. It is the cached value, so reading it
# does not send a query to the UFS device.
ufs_clock_scaling_cur_freq() {
    sysfs_attr_read "$DEVFREQ_DIR/cur_freq"
}

# ufs_clock_scaling_load_ok <frequency>
# Accept a frequency above the minimum, which means the clock scaled up.
ufs_clock_scaling_load_ok() {
    is_unsigned_number "$1" && [ "$1" -gt "$MIN_FREQ" ]
}

# ufs_clock_scaling_idle_ok <frequency>
# Accept the minimum frequency, which means the clock scaled back down.
ufs_clock_scaling_idle_ok() {
    [ "$1" = "$MIN_FREQ" ]
}

DD_FLAG=$(storage_dd_write_flag "$SCRATCH_DIR")
log_info "Load writer: $SIZE_MB MiB per attempt, dd flag $DD_FLAG, scratch $SCRATCH_DIR"

# Kernel errors are judged as the difference between a scan before and after the
# run, so UFS messages from earlier boot activity do not fail this test.
storage_ufs_dmesg_before "$OUT_DIR"

# One passing attempt is enough. A failed attempt is tried again until ATTEMPTS
# tries are used, and the first attempt that passes ends the run, so there is no
# failure tolerance.
passed_attempt=0
attempt_no=1
while [ "$attempt_no" -le "$ATTEMPTS" ]; do
    log_info "Attempt $attempt_no of $ATTEMPTS"
    # shellcheck disable=SC2034 # read by storage_load_idle_attempt in functestlib.sh
    STORAGE_LOAD_LOG="$OUT_DIR/dd-$attempt_no.log"
    if storage_load_idle_attempt "Attempt $attempt_no" "$SCRATCH_DIR/load.img" "$SIZE_MB" \
        "$DD_FLAG" "$IO_TIMEOUT" "$IDLE_TIMEOUT" \
        ufs_clock_scaling_cur_freq ufs_clock_scaling_load_ok ufs_clock_scaling_idle_ok; then
        passed_attempt="$attempt_no"
        break
    fi
    attempt_no=$((attempt_no + 1))
done

if [ "$passed_attempt" -gt 0 ]; then
    test_result_record PASS "UFS clock scaled up to $STORAGE_LOAD_HIT_VALUE Hz under load and back to $MIN_FREQ Hz when idle, attempt $passed_attempt of $ATTEMPTS"
else
    test_result_record FAIL "All $ATTEMPTS attempts failed (min_freq=$MIN_FREQ, max_freq=$MAX_FREQ, governor=$GOVERNOR, last under load ${STORAGE_LOAD_LAST:-none}, last when idle ${STORAGE_IDLE_LAST:-none})"
fi

storage_ufs_dmesg_after "$OUT_DIR"
case "$?" in
    0)
        ;;
    2)
        test_result_record FAIL "Kernel log unavailable, UFS errors during the run could not be checked"
        ;;
    *)
        test_result_record FAIL "New UFS kernel errors appeared during the run, see $OUT_DIR/dmesg_new_errors.log"
        ;;
esac

test_result_finish
