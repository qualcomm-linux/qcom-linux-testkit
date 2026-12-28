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

TESTNAME="ufs_link_state_validation"
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

ATTEMPTS=5
SIZE_MB=1024
IDLE_TIMEOUT=30
IO_TIMEOUT=300
WORK_DIR=""

# usage
# Print the supported options and their defaults to stderr.
usage() {
    echo "Usage: $0 [--attempts N] [--size-mb MB] [--idle-timeout SEC] [--io-timeout SEC] [--work-dir DIR]" >&2
    echo " --attempts N        Maximum tries, the test passes on the first good one (default: $ATTEMPTS)" >&2
    echo " --size-mb MB        Data written per attempt to generate load (default: $SIZE_MB)" >&2
    echo " --idle-timeout SEC  Time allowed for the link to reach HIBERN8 after the load (default: $IDLE_TIMEOUT)" >&2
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
    test_result_finish SKIP "Image lacks utilities required to generate UFS load and read power_info"
fi

RESULT_DIR=$(mktemp -d "$PWD/ufs-link-state.XXXXXX") ||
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

# ufs_link_state_host_dir <block-device>
# Print the sysfs directory of the UFS host that owns a block device.
# Walks up the resolved device path to the nearest directory that holds
# power_info/link_state, which is the UFS host controller.
# Returns: 0 with the path on stdout, 1 when no such directory is found.
ufs_link_state_host_dir() {
    ulshd_dir=$(readlink -f "/sys/class/block/${1##*/}") || return 1
    while [ -n "$ulshd_dir" ] && [ "$ulshd_dir" != / ]; do
        ulshd_dir=${ulshd_dir%/*}
        if [ -r "$ulshd_dir/power_info/link_state" ]; then
            printf '%s\n' "$ulshd_dir"
            return 0
        fi
    done
    return 1
}

if ! ufs_host=$(ufs_link_state_host_dir "$block_dev"); then
    test_result_finish FAIL "Cannot resolve the UFS host controller with power_info/link_state for $block_dev"
fi
log_info "UFS block device: $block_dev, host controller: $ufs_host"

# Only one host is tested. List every UFS host so a second one is never ignored silently.
ufs_hosts=""
for ulsb in /sys/class/block/*; do
    [ -e "$ulsb" ] || continue
    storage_is_ufs "$ulsb" || continue
    ulsh=$(ufs_link_state_host_dir "${ulsb##*/}") || continue
    case " $ufs_hosts " in
        *" $ulsh "*)
            ;;
        *)
            ufs_hosts="$ufs_hosts $ulsh"
            ;;
    esac
done
ufs_host_count=0
for ulsh in $ufs_hosts; do
    ufs_host_count=$((ufs_host_count + 1))
done
if [ "$ufs_host_count" -gt 1 ]; then
    log_warn "Found $ufs_host_count UFS hosts:$ufs_hosts. Only $ufs_host is tested, it owns $block_dev, the first UFS block device in sysfs order. The other hosts are not tested"
else
    log_info "One UFS host found, $ufs_host is the one tested"
fi

LINK_STATE_NODE="$ufs_host/power_info/link_state"

# ufs_link_state_host_attr <path-below-host>
# Print a value from the UFS host directory with whitespace removed.
# These nodes report driver state, they do not send a query to the device.
# Returns: 0 with the value on stdout, 1 when it is unreadable or empty.
ufs_link_state_host_attr() {
    ulsha_val=$(cat "$ufs_host/$1" 2>/dev/null) || return 1
    ulsha_val=$(printf '%s' "$ulsha_val" | tr -d '[:space:]')
    [ -n "$ulsha_val" ] || return 1
    printf '%s\n' "$ulsha_val"
}

# ufs_link_state_read
# Print the UFS link state with whitespace removed.
# Returns: 0 with the state on stdout, 1 when the node is unreadable or empty.
ufs_link_state_read() {
    ufs_link_state_host_attr power_info/link_state
}

# power_info/link_state only reads HIBERN8 when runtime PM suspends the host and
# the configured runtime PM level targets a HIBERN8 link. A healthy host with a
# lower level, or with runtime PM held on, never idles to HIBERN8, so the idle
# target is checked before any load is generated.
RPM_TARGET=$(ufs_link_state_host_attr rpm_target_link_state) || RPM_TARGET=""
RPM_LVL=$(ufs_link_state_host_attr rpm_lvl) || RPM_LVL=""
PM_CONTROL=$(ufs_link_state_host_attr power/control) || PM_CONTROL=""
PM_NOTE="rpm_target_link_state=${RPM_TARGET:-unreadable}, rpm_lvl=${RPM_LVL:-unreadable}, power/control=${PM_CONTROL:-unreadable}"
log_info "Runtime PM: $PM_NOTE"
if [ -n "$RPM_TARGET" ] && [ "$RPM_TARGET" != HIBERN8 ]; then
    test_result_finish SKIP "HIBERN8 is not the configured idle target ($PM_NOTE), so the link is not expected to reach it"
fi
if [ "$PM_CONTROL" = on ]; then
    test_result_finish SKIP "Runtime PM is held on ($PM_NOTE), so the host cannot suspend and the link is not expected to reach HIBERN8"
fi
if [ -z "$RPM_TARGET" ] || [ -z "$PM_CONTROL" ]; then
    log_warn "Cannot confirm the idle target, a FAIL at the idle step may be caused by the runtime PM setting"
fi

if ! initial_state=$(ufs_link_state_read); then
    test_result_finish FAIL "Cannot read $LINK_STATE_NODE"
fi
log_info "Initial power_info/link_state = $initial_state"
log_info "Expected link state: ACTIVE under load, HIBERN8 when idle"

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

SCRATCH_DIR=$(mktemp -d "$WORK_DIR/ufs-link-state-data.XXXXXX") ||
    test_result_finish FAIL "Cannot create the scratch directory under $WORK_DIR"

# ufs_link_state_cleanup
# Stop a still-running load writer and remove only the scratch directory this run created.
ufs_link_state_cleanup() {
    if [ -n "$DD_PID" ]; then
        kill "$DD_PID" 2>/dev/null
        wait "$DD_PID" 2>/dev/null
    fi
    if [ -n "$SCRATCH_DIR" ]; then
        rm -rf "$SCRATCH_DIR"
    fi
}
trap ufs_link_state_cleanup 0
trap 'test_result_finish FAIL "UFS link state validation interrupted"' HUP INT TERM

# ufs_link_state_pid_running <pid>
# Return 0 while the process is alive. A finished but unreaped child counts as stopped.
ufs_link_state_pid_running() {
    [ -r "/proc/$1/status" ] || return 1
    ! grep -q '^State:[[:space:]]*Z' "/proc/$1/status"
}

# ufs_link_state_dd_flags
# Print the dd flag that makes the write reach the device. Direct I/O is used when
# dd and the filesystem accept it, otherwise the data is flushed with fsync at the end.
ufs_link_state_dd_flags() {
    if dd if=/dev/zero of="$SCRATCH_DIR/probe.img" bs=4096 count=1 oflag=direct >/dev/null 2>&1; then
        printf 'oflag=direct\n'
    else
        printf 'conv=fsync\n'
    fi
    rm -f "$SCRATCH_DIR/probe.img"
}

# ufs_link_state_attempt <number>
# One attempt: write SIZE_MB of data while sampling link_state, then wait for HIBERN8.
# Returns: 0 when the link was ACTIVE under load and reached HIBERN8 when idle, 1 otherwise.
ufs_link_state_attempt() {
    ulsa_try="$1"
    ulsa_file="$SCRATCH_DIR/load.img"
    ulsa_log="$RESULT_DIR/dd-$ulsa_try.log"
    ulsa_ok=1
    ulsa_hit=0
    ulsa_last=""
    ulsa_timed_out=0

    rm -f "$ulsa_file"
    dd if=/dev/zero of="$ulsa_file" bs=1048576 count="$SIZE_MB" "$DD_FLAGS" >"$ulsa_log" 2>&1 &
    DD_PID=$!
    ulsa_start=$(date +%s)
    while ufs_link_state_pid_running "$DD_PID"; do
        ulsa_state=$(ufs_link_state_read) || ulsa_state=""
        ulsa_last="$ulsa_state"
        case "$ulsa_state" in
            *ACTIVE*)
                ulsa_hit=1
                ;;
        esac
        ulsa_elapsed=$(($(date +%s) - ulsa_start))
        if [ "$ulsa_elapsed" -ge "$IO_TIMEOUT" ]; then
            ulsa_timed_out=1
            kill "$DD_PID" 2>/dev/null
            break
        fi
    done
    wait "$DD_PID"
    ulsa_rc=$?
    DD_PID=""

    if [ "$ulsa_timed_out" -eq 1 ]; then
        log_fail "Attempt $ulsa_try: load write exceeded ${IO_TIMEOUT}s"
        ulsa_ok=0
    elif [ "$ulsa_rc" -ne 0 ] || [ "$(wc -c <"$ulsa_file")" -ne $((SIZE_MB * 1048576)) ]; then
        log_fail "Attempt $ulsa_try: load write failed (rc=$ulsa_rc), see $ulsa_log"
        ulsa_ok=0
    fi

    if [ "$ulsa_hit" -eq 1 ]; then
        log_info "Attempt $ulsa_try: link state was ACTIVE under load"
    else
        log_fail "Attempt $ulsa_try: link state never ACTIVE under load (last state '$ulsa_last')"
        ulsa_ok=0
    fi

    if ! run_with_timeout 60 sync; then
        log_fail "Attempt $ulsa_try: sync failed or timed out"
        ulsa_ok=0
    fi
    rm -f "$ulsa_file"

    ulsa_waited=0
    ulsa_idle_state=""
    while :; do
        ulsa_idle_state=$(ufs_link_state_read) || ulsa_idle_state=""
        case "$ulsa_idle_state" in
            *HIBERN8*)
                log_info "Attempt $ulsa_try: link state $ulsa_idle_state after ${ulsa_waited}s idle"
                break
                ;;
        esac
        if [ "$ulsa_waited" -ge "$IDLE_TIMEOUT" ]; then
            log_fail "Attempt $ulsa_try: link state is '$ulsa_idle_state' after ${IDLE_TIMEOUT}s idle, expected HIBERN8 ($PM_NOTE)"
            ulsa_ok=0
            break
        fi
        sleep 1
        ulsa_waited=$((ulsa_waited + 1))
    done

    [ "$ulsa_ok" -eq 1 ]
}

DD_FLAGS=$(ufs_link_state_dd_flags)
log_info "Load writer: $SIZE_MB MiB per attempt, dd flag $DD_FLAGS, scratch $SCRATCH_DIR, evidence $RESULT_DIR"

# Kernel errors are judged as the delta between a scan before and after the run,
# so UFS messages from earlier boot activity do not fail this test.
scan_dmesg_errors "$RESULT_DIR/dmesg-before" 'ufs[a-z0-9_-]*' 'deferred probe|EPROBE_DEFER' || true

# One passing attempt is enough. A failed attempt is tried again until ATTEMPTS
# tries are used, and the first attempt that passes ends the run, so there is no
# failure tolerance.
max_attempts="$ATTEMPTS"
passed_attempt=0
attempt_no=1
while [ "$attempt_no" -le "$max_attempts" ]; do
    log_info "Attempt $attempt_no of $max_attempts"
    if ufs_link_state_attempt "$attempt_no"; then
        passed_attempt="$attempt_no"
        break
    fi
    attempt_no=$((attempt_no + 1))
done

if [ "$passed_attempt" -gt 0 ]; then
    test_result_record PASS "UFS link was ACTIVE under load and reached HIBERN8 when idle, attempt $passed_attempt of $max_attempts"
else
    test_result_record FAIL "All $max_attempts attempts failed"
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
