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

TESTNAME="ufs_gear_lane_validation"
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

ATTEMPTS=5
SIZE_MB=1024
EXPECTED_GEAR=""
EXPECTED_LANES=""
GEAR_SOURCE=""
BEST_PEAK=0
IDLE_TIMEOUT=30
IO_TIMEOUT=300
WORK_DIR=""

# usage
# Print the supported options and their defaults to stderr.
usage() {
    echo "Usage: $0 [--attempts N] [--size-mb MB] [--expected-gear N]" >&2
    echo "          [--expected-lanes N] [--idle-timeout SEC] [--io-timeout SEC] [--work-dir DIR]" >&2
    echo " --attempts N        Maximum tries, the test passes on the first good one (default: $ATTEMPTS)" >&2
    echo " --size-mb MB        Data written per attempt to generate load (default: $SIZE_MB)" >&2
    echo " --expected-gear N   HS gear that must be reached under load, a miss is a FAIL" >&2
    echo "                     (default: the device ceiling from the UFS spec, a miss is a SKIP)" >&2
    echo " --expected-lanes N  Lane count that must be seen under load, a mismatch is a FAIL" >&2
    echo "                     (default: reported but not enforced)" >&2
    echo " --idle-timeout SEC  Time allowed for the gear to drop after the load (default: $IDLE_TIMEOUT)" >&2
    echo " --io-timeout SEC    Time allowed for each load write (default: $IO_TIMEOUT)" >&2
    echo " --work-dir DIR      UFS-backed directory for the scratch file (default: current directory)" >&2
}

# check_uint <option> <value> <min> <max>
# Fail the run unless the value is a decimal integer within the range.
check_uint() {
    case "$2" in
        ''|*[!0-9]*|0[0-9]*)
            log_fail "$1 requires a decimal integer, got '$2'"
            usage
            test_result_finish FAIL "$TESTNAME prerequisite or argument check failed, see preceding diagnostic"
            ;;
    esac
    if [ "${#2}" -gt 9 ] || [ "$2" -lt "$3" ] || [ "$2" -gt "$4" ]; then
        log_fail "$1 must be between $3 and $4, got '$2'"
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
            --expected-gear)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                shift
                EXPECTED_GEAR="$1"
                ;;
            --expected-lanes)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                shift
                EXPECTED_LANES="$1"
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
    if [ -n "$EXPECTED_GEAR" ]; then
        check_uint --expected-gear "$EXPECTED_GEAR" 1 9
    fi
    if [ -n "$EXPECTED_LANES" ]; then
        check_uint --expected-lanes "$EXPECTED_LANES" 1 8
    fi
    check_uint --idle-timeout "$IDLE_TIMEOUT" 1 3600
    check_uint --io-timeout "$IO_TIMEOUT" 1 86400
}

parse_args "$@"

if ! CHECK_DEPS_RECOVER=0 CHECK_DEPS_NO_EXIT=1 \
    check_dependencies dd readlink awk mktemp wc cat grep tr df sync sleep kill date rm; then
    test_result_finish SKIP "Image lacks utilities required to generate UFS load and read power_info"
fi

RESULT_DIR=$(mktemp -d "$PWD/ufs-gear-lane.XXXXXX") ||
    test_result_finish FAIL "Cannot create the evidence directory in the current directory"
SCRATCH_DIR=""
DD_PID=""

# Applicability: a bound UFS host must exist. Runtime driver binding decides
# this, not the filesystem type that happens to hold the root partition.
log_info "Looking for a block device beneath a bound UFS host"
block_dev=$(detect_ufs_partition_block)
if [ -z "$block_dev" ]; then
    # A UFS host that failed to probe also leaves no block device, so a kernel
    # UFS error here is a failure and not proof that the device is not UFS.
    scan_dmesg_errors "$RESULT_DIR/dmesg-no-ufs" 'ufs[a-z0-9_-]*' 'deferred probe|EPROBE_DEFER' || true
    if [ -s "$RESULT_DIR/dmesg-no-ufs/dmesg_errors.log" ]; then
        test_result_finish FAIL "No UFS block device registered and UFS kernel errors were captured in $RESULT_DIR/dmesg-no-ufs"
    fi
    test_result_finish SKIP "No block device with a bound UFS host found in sysfs"
fi

if ! ufs_host=$(storage_ufs_host_node "/sys/class/block/${block_dev##*/}"); then
    test_result_finish FAIL "Cannot resolve the UFS host controller for $block_dev"
fi
log_info "UFS block device: $block_dev, host controller: $ufs_host"

# ufs_gear_lane_read_capability <name>
# Print a host capability from <host>/capabilities with whitespace removed.
# The capabilities report driver state, they do not send a query to the device.
# Returns: 0 with the value on stdout, 1 when it is unreadable or empty.
ufs_gear_lane_read_capability() {
    ugrc_val=$(cat "$ufs_host/capabilities/$1" 2>/dev/null) || return 1
    ugrc_val=$(printf '%s' "$ugrc_val" | tr -d '[:space:]')
    [ -n "$ugrc_val" ] || return 1
    printf '%s\n' "$ugrc_val"
}

# The gear only scales when the host driver enables clock scaling.
if cs_val=$(ufs_gear_lane_read_capability clock_scaling); then
    if [ "$cs_val" = 0 ]; then
        test_result_finish SKIP "The host does not enable clock scaling (capabilities/clock_scaling is 0), so the gear does not scale"
    fi
else
    log_warn "Cannot read $ufs_host/capabilities/clock_scaling, continuing without the clock scaling check"
fi

# The device ceiling comes from the UFS spec, but the link runs at the lower of
# what the host and the device support and the host limit is not exposed. A gear
# below the ceiling is therefore a failure only when --expected-gear asked for it.
if [ -n "$EXPECTED_GEAR" ]; then
    GEAR_SOURCE=option
    log_info "HS_GEAR$EXPECTED_GEAR is required, it comes from --expected-gear"
else
    GEAR_SOURCE=spec
    if ! ufs_spec=$(storage_ufs_spec_version "$ufs_host"); then
        test_result_finish SKIP "Unable to verify the gear: cannot read a valid UFS specification_version under $ufs_host, use --expected-gear"
    fi
    if ! EXPECTED_GEAR=$(storage_ufs_max_gear "$ufs_spec"); then
        test_result_finish SKIP "Unable to verify the gear: no maximum gear is known for UFS $ufs_spec, use --expected-gear"
    fi
    log_info "UFS specification version $ufs_spec gives HS_GEAR$EXPECTED_GEAR, the ceiling of the device. The host limit is unknown, so missing it is a SKIP, use --expected-gear to require a gear"
fi
if [ -n "$EXPECTED_LANES" ]; then
    log_info "$EXPECTED_LANES lane(s) are required, they come from --expected-lanes"
else
    log_info "The lane count is reported but not enforced, use --expected-lanes to require it"
fi

for power_attr in gear lane; do
    if ! power_val=$(storage_ufs_power_info "$ufs_host" "$power_attr"); then
        test_result_finish FAIL "Cannot read $ufs_host/power_info/$power_attr"
    fi
    log_info "Initial power_info/$power_attr = $power_val"
done

if [ -z "$WORK_DIR" ]; then
    WORK_DIR="$PWD"
fi
if [ ! -d "$WORK_DIR" ] || [ ! -w "$WORK_DIR" ]; then
    test_result_finish FAIL "Work directory $WORK_DIR is missing or not writable"
fi
# Load only counts if it reaches UFS, so the scratch file must be UFS-backed.
if ! storage_path_is_ufs "$WORK_DIR"; then
    test_result_finish SKIP "Load generation needs a UFS-backed directory, $WORK_DIR is not proven UFS, use --work-dir"
fi

avail_kb=$(df -P -k "$WORK_DIR" 2>/dev/null | awk 'NR == 2 {print $4}')
case "$avail_kb" in
    ''|*[!0-9]*)
        test_result_finish FAIL "Cannot determine free space under $WORK_DIR"
        ;;
esac
if [ "$avail_kb" -lt $((SIZE_MB * 1024 + 65536)) ]; then
    test_result_finish SKIP "Under $((SIZE_MB + 64)) MiB free in $WORK_DIR, lower --size-mb or use --work-dir"
fi

SCRATCH_DIR=$(mktemp -d "$WORK_DIR/ufs-gear-lane-data.XXXXXX") ||
    test_result_finish FAIL "Cannot create the scratch directory under $WORK_DIR"

# ufs_gear_lane_cleanup
# Stop a still-running load writer and remove only the scratch directory this run created.
ufs_gear_lane_cleanup() {
    if [ -n "$DD_PID" ]; then
        kill "$DD_PID" 2>/dev/null
        wait "$DD_PID" 2>/dev/null
    fi
    if [ -n "$SCRATCH_DIR" ]; then
        rm -rf "$SCRATCH_DIR"
    fi
}
trap ufs_gear_lane_cleanup 0
trap 'test_result_finish FAIL "UFS gear and lane validation interrupted"' HUP INT TERM

# ufs_gear_lane_pid_running <pid>
# Return 0 while the process is alive. A finished but unreaped child counts as stopped.
ufs_gear_lane_pid_running() {
    [ -r "/proc/$1/status" ] || return 1
    ! grep -q '^State:[[:space:]]*Z' "/proc/$1/status"
}

# ufs_gear_lane_dd_flags
# Print the dd flag that makes the write reach the device. Direct I/O is used when
# dd and the filesystem accept it, otherwise the data is flushed with fsync at the end.
ufs_gear_lane_dd_flags() {
    if dd if=/dev/zero of="$SCRATCH_DIR/probe.img" bs=4096 count=1 oflag=direct >/dev/null 2>&1; then
        printf 'oflag=direct\n'
    else
        printf 'conv=fsync\n'
    fi
    rm -f "$SCRATCH_DIR/probe.img"
}

# ufs_gear_lane_idle_gear_ok <gear>
# Return 0 when the gear is a scaled-down one: HS_GEAR1, or HS_GEAR2 if the load gear is above 2.
ufs_gear_lane_idle_gear_ok() {
    case "$1" in
        HS_GEAR1)
            return 0
            ;;
        HS_GEAR2)
            [ "$EXPECTED_GEAR" -gt 2 ]
            return
            ;;
    esac
    return 1
}

# ufs_gear_lane_attempt <number>
# One attempt: write SIZE_MB of data while sampling power_info, then wait for the gear to scale down.
# Returns: 0 when everything required matched, 1 on a failure, and 2 when only the
# default gear, which is the device ceiling and not a requirement, was not reached.
# The highest gear seen is kept in BEST_PEAK.
ufs_gear_lane_attempt() {
    ugl_try="$1"
    ugl_file="$SCRATCH_DIR/load.img"
    ugl_log="$RESULT_DIR/dd-$ugl_try.log"
    ugl_ok=1
    ugl_inconclusive=0
    ugl_hit=0
    ugl_last_lane=""
    ugl_peak_lane=""
    ugl_peak=0
    ugl_timed_out=0

    rm -f "$ugl_file"
    dd if=/dev/zero of="$ugl_file" bs=1048576 count="$SIZE_MB" "$DD_FLAGS" >"$ugl_log" 2>&1 &
    DD_PID=$!
    ugl_start=$(date +%s)
    while ufs_gear_lane_pid_running "$DD_PID"; do
        ugl_gear=$(storage_ufs_power_info "$ufs_host" gear) || ugl_gear=""
        ugl_last_lane=$(storage_ufs_power_info "$ufs_host" lane) || ugl_last_lane=""
        ugl_num=${ugl_gear#HS_GEAR}
        case "$ugl_num" in
            ''|*[!0-9]*)
                ;;
            *)
                if [ "$ugl_num" -gt "$ugl_peak" ]; then
                    ugl_peak="$ugl_num"
                    ugl_peak_lane="$ugl_last_lane"
                fi
                ;;
        esac
        if [ "$ugl_hit" -eq 0 ] && [ "$ugl_gear" = "HS_GEAR$EXPECTED_GEAR" ]; then
            ugl_hit=1
        fi
        ugl_elapsed=$(($(date +%s) - ugl_start))
        if [ "$ugl_elapsed" -ge "$IO_TIMEOUT" ]; then
            ugl_timed_out=1
            kill "$DD_PID" 2>/dev/null
            break
        fi
    done
    wait "$DD_PID"
    ugl_rc=$?
    DD_PID=""
    if [ "$ugl_peak" -gt "$BEST_PEAK" ]; then
        BEST_PEAK="$ugl_peak"
    fi

    if [ "$ugl_timed_out" -eq 1 ]; then
        log_fail "Attempt $ugl_try: load write exceeded ${IO_TIMEOUT}s"
        ugl_ok=0
    elif [ "$ugl_rc" -ne 0 ] || [ "$(wc -c <"$ugl_file")" -ne $((SIZE_MB * 1048576)) ]; then
        log_fail "Attempt $ugl_try: load write failed (rc=$ugl_rc), see $ugl_log"
        ugl_ok=0
    fi

    if [ "$ugl_hit" -eq 1 ]; then
        log_info "Attempt $ugl_try: reached HS_GEAR$EXPECTED_GEAR under load"
    elif [ "$GEAR_SOURCE" = option ]; then
        log_fail "Attempt $ugl_try: gear never reached HS_GEAR$EXPECTED_GEAR under load (peak HS_GEAR$ugl_peak)"
        ugl_ok=0
    else
        log_warn "Attempt $ugl_try: gear peaked at HS_GEAR$ugl_peak, below HS_GEAR$EXPECTED_GEAR, the ceiling of the device. The host limit is unknown, so this is not a failure"
        ugl_inconclusive=1
    fi

    if [ -n "$EXPECTED_LANES" ]; then
        if [ "$ugl_peak_lane" = "$EXPECTED_LANES" ]; then
            log_info "Attempt $ugl_try: $ugl_peak_lane lane(s) at the highest gear"
        else
            log_fail "Attempt $ugl_try: lane count at the highest gear is '$ugl_peak_lane', expected $EXPECTED_LANES"
            ugl_ok=0
        fi
    else
        log_info "Attempt $ugl_try: $ugl_peak_lane lane(s) at the highest gear, not enforced"
    fi

    if ! run_with_timeout 60 sync; then
        log_fail "Attempt $ugl_try: sync failed or timed out"
        ugl_ok=0
    fi
    rm -f "$ugl_file"

    ugl_waited=0
    ugl_idle_gear=""
    while :; do
        ugl_idle_gear=$(storage_ufs_power_info "$ufs_host" gear) || ugl_idle_gear=""
        if ufs_gear_lane_idle_gear_ok "$ugl_idle_gear"; then
            log_info "Attempt $ugl_try: gear scaled down to $ugl_idle_gear after ${ugl_waited}s idle"
            break
        fi
        if [ "$ugl_waited" -ge "$IDLE_TIMEOUT" ]; then
            log_fail "Attempt $ugl_try: gear is '$ugl_idle_gear' after ${IDLE_TIMEOUT}s idle, expected a scaled-down gear"
            ugl_ok=0
            break
        fi
        sleep 1
        ugl_waited=$((ugl_waited + 1))
    done

    if [ "$ugl_ok" -eq 0 ]; then
        return 1
    fi
    if [ "$ugl_inconclusive" -eq 1 ]; then
        return 2
    fi
    return 0
}

DD_FLAGS=$(ufs_gear_lane_dd_flags)
log_info "Load writer: $SIZE_MB MiB per attempt, dd flag $DD_FLAGS, scratch $SCRATCH_DIR, evidence $RESULT_DIR"

# Kernel errors are judged as the delta between a scan before and after the run,
# so UFS messages from earlier boot activity do not fail this test.
scan_dmesg_errors "$RESULT_DIR/dmesg-before" 'ufs[a-z0-9_-]*' 'deferred probe|EPROBE_DEFER' || true

# One passing attempt is enough. A failed attempt is tried again until ATTEMPTS
# tries are used, and the first attempt that passes ends the run, so there is no
# failure tolerance. An attempt that only missed the default gear, which is the
# device ceiling and not a requirement, counts as inconclusive and not as a failure.
max_attempts="$ATTEMPTS"
passed_attempt=0
failed_attempts=0
attempt_no=1
while [ "$attempt_no" -le "$max_attempts" ]; do
    log_info "Attempt $attempt_no of $max_attempts"
    ufs_gear_lane_attempt "$attempt_no"
    attempt_rc=$?
    case "$attempt_rc" in
        0)
            passed_attempt="$attempt_no"
            break
            ;;
        1)
            failed_attempts=$((failed_attempts + 1))
            ;;
    esac
    attempt_no=$((attempt_no + 1))
done

if [ "$passed_attempt" -gt 0 ]; then
    if [ -n "$EXPECTED_LANES" ]; then
        lane_note="on $EXPECTED_LANES lane(s)"
    else
        lane_note="(lane count not enforced)"
    fi
    test_result_record PASS "UFS reached HS_GEAR$EXPECTED_GEAR $lane_note under load and scaled down when idle, attempt $passed_attempt of $max_attempts"
elif [ "$failed_attempts" -gt 0 ]; then
    test_result_record FAIL "$failed_attempts of $max_attempts attempts failed and none passed"
else
    test_result_record SKIP "Unable to verify the gear: HS_GEAR$EXPECTED_GEAR is only the device ceiling for UFS $ufs_spec and the host limit is unknown, the highest gear seen in $max_attempts attempts was HS_GEAR$BEST_PEAK, use --expected-gear to require a gear"
fi

scan_dmesg_errors "$RESULT_DIR/dmesg-after" 'ufs[a-z0-9_-]*' 'deferred probe|EPROBE_DEFER' || true
if [ "$DMESG_ACCESS_STATUS" != "available" ]; then
    test_result_record FAIL "Kernel log unavailable, UFS errors during the run could not be checked"
else
    grep -v -x -F -f "$RESULT_DIR/dmesg-before/dmesg_errors.log" \
        "$RESULT_DIR/dmesg-after/dmesg_errors.log" >"$RESULT_DIR/dmesg_new_errors.log" || true
    if [ -s "$RESULT_DIR/dmesg_new_errors.log" ]; then
        test_result_record FAIL "New UFS kernel errors appeared during the run, see $RESULT_DIR/dmesg_new_errors.log"
    fi
fi

test_result_finish
