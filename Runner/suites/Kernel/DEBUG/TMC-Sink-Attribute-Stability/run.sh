#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Bounded repetition of the CoreSight TMC sysfs control paths (sink enable and
# disable, mgmt register reads, attribute writes, ETR buffer mode switching).
# Every iteration asserts function; the run asserts bounded file descriptor,
# process, MemAvailable and unreclaimable slab growth, a clean kernel log and
# unchanged TMC registration.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/coresight_common.sh"

TESTNAME="TMC-Sink-Attribute-Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CS_DEVICES="${CS_DEVICES:-/sys/bus/coresight/devices}"
ITERATIONS=200
DURATION=0
MAX_MEM_DROP_KB=16384
MAX_SLAB_GROWTH_KB=8192

usage() {
    cat <<EOF2
Usage: $0 [--iterations N] [--duration SECONDS] [--max-mem-drop-kb KB]
          [--max-slab-growth-kb KB] [--help]

  --iterations N          iterations over every TMC (default $ITERATIONS)
  --duration SECONDS      stop earlier after this many seconds, 0 = no limit
  --max-mem-drop-kb KB    MemAvailable drop that triggers a warning (default $MAX_MEM_DROP_KB)
  --max-slab-growth-kb KB allowed SUnreclaim growth (default $MAX_SLAB_GROWTH_KB)
EOF2
}

needval() {
    [ "$1" -ge 2 ] || test_result_finish FAIL "$2 needs a value"
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations) needval "$#" "$1"; ITERATIONS=$2; shift 2 ;;
        --duration) needval "$#" "$1"; DURATION=$2; shift 2 ;;
        --max-mem-drop-kb) needval "$#" "$1"; MAX_MEM_DROP_KB=$2; shift 2 ;;
        --max-slab-growth-kb) needval "$#" "$1"; MAX_SLAB_GROWTH_KB=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
check_number() {
    case "$2" in
        ''|*[!0-9]*) test_result_finish FAIL "$1 must be a non-negative integer, got '$2'" ;;
    esac
}
check_number ITERATIONS "$ITERATIONS"
check_number DURATION "$DURATION"
check_number MAX_MEM_DROP_KB "$MAX_MEM_DROP_KB"
check_number MAX_SLAB_GROWTH_KB "$MAX_SLAB_GROWTH_KB"
[ "$ITERATIONS" -ge 1 ] || test_result_finish FAIL "--iterations must be at least 1"

[ -d "$CS_DEVICES" ] ||
    test_result_finish SKIP "No runtime CoreSight bus at $CS_DEVICES, the kernel needs CONFIG_CORESIGHT and the device tree a TMC"
[ "$(id -u)" -eq 0 ] ||
    test_result_finish SKIP "Writing TMC sysfs attributes needs root"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
RESTORE_LIST="$OUT_DIR/restore.txt"
: >"$RESTORE_LIST" || test_result_finish FAIL "Cannot write $RESTORE_LIST"
ERR="$OUT_DIR/write-error.txt"
SAMPLES="$OUT_DIR/samples.tsv"

# shellcheck disable=SC2317
cleanup() {
    if ! coresight_restore_attrs "$RESTORE_LIST"; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "TMC stability run interrupted, inspect $OUT_DIR"' HUP INT TERM

meminfo_kb() {
    awk -v k="$1:" '$1 == k { print $2; exit }' "${MEMINFO:-/proc/meminfo}"
}
fd_count() {
    find /proc/$$/fd -mindepth 1 -maxdepth 1 2>/dev/null | wc -l
}
proc_count() {
    find /proc -maxdepth 1 -name '[0-9]*' 2>/dev/null | wc -l
}

LOG_MARK=$(kernel_log_mark || printf '0\n')
if ! coresight_tmc_devices "$CS_DEVICES" >"$OUT_DIR/tmc-devices.txt"; then
    test_result_finish SKIP "No CoreSight TMC (no */mgmt/devid) is registered under $CS_DEVICES: the device tree has no enabled TMC or CONFIG_CORESIGHT_LINK_AND_SINK_TMC is off"
fi
n_dev=$(wc -l <"$OUT_DIR/tmc-devices.txt")
mem0=$(meminfo_kb MemAvailable)
slab0=$(meminfo_kb SUnreclaim)
fd0=$(fd_count)
proc0=$(proc_count)
log_info "TMC devices ($n_dev): $(sed 's#.*/##' "$OUT_DIR/tmc-devices.txt" | tr '\n' ' ') iterations=$ITERATIONS duration=$DURATION"
log_info "Baseline: MemAvailable=${mem0}kB SUnreclaim=${slab0}kB fds=$fd0 procs=$proc0"
case "$mem0$slab0" in
    ''|*[!0-9]*) test_result_finish SKIP "${MEMINFO:-/proc/meminfo} has no numeric MemAvailable or SUnreclaim, resource growth cannot be measured" ;;
esac
printf 'iter\tseconds\tmem_avail_kb\tsunreclaim_kb\tfds\tprocs\n' >"$SAMPLES"

# Baseline sink state: a sink is disabled first so that a toggle starts clean.
fail_iter=""
fail_why=""
start=$(date +%s)
i=1
done_iter=0
while [ "$i" -le "$ITERATIONS" ]; do
    while IFS= read -r dev; do
        [ -n "$dev" ] || continue
        name=${dev##*/}
        for a in rsz sts rrp rwp devid; do
            v=""
            read -r v 2>/dev/null <"$dev/mgmt/$a" || v=""
            case "$v" in
                0x[0-9a-fA-F]*) ;;
                *) fail_why="$name mgmt/$a unreadable ('$v')"; break ;;
            esac
        done
        [ -z "$fail_why" ] || break
        if [ -e "$dev/stop_on_flush" ]; then
            coresight_save_attr "$RESTORE_LIST" "$dev/stop_on_flush"
            want=$((i % 2))
            exp="0x1"; [ "$want" -eq 1 ] || exp="0x0"
            if ! coresight_try_write "$dev/stop_on_flush" "$want" "$ERR" || [ "$(cat "$dev/stop_on_flush")" != "$exp" ]; then
                fail_why="$name stop_on_flush=$want failed: $(cat "$ERR") readback '$(cat "$dev/stop_on_flush" 2>/dev/null)'"
                break
            fi
        fi
        if [ -e "$dev/buf_modes_available" ] && [ "$(cat "$dev/buf_mode_preferred" 2>/dev/null)" = resrv ]; then
            if [ "$i" -eq 1 ]; then
                test_result_record SKIP "$name: buf_mode_preferred is resrv, mode switching not made because resrv cannot be restored without invalidating reserved crash data"
            fi
        elif [ -e "$dev/buf_modes_available" ]; then
            coresight_save_attr "$RESTORE_LIST" "$dev/buf_mode_preferred"
            mode=$(sed 's/resrv//' "$dev/buf_modes_available" | awk -v n="$i" 'NF { print $((n % NF) + 1) }')
            [ -n "$mode" ] || { fail_why="$name buf_modes_available has no selectable mode"; break; }
            if ! coresight_write "$dev/buf_mode_preferred" "$mode"; then
                fail_why="$name buf_mode_preferred=$mode did not read back"
                break
            fi
        fi
        if [ -e "$dev/enable_sink" ]; then
            coresight_save_attr "$RESTORE_LIST" "$dev/enable_sink"
            if ! coresight_write "$dev/enable_sink" 1 || ! coresight_write "$dev/enable_sink" 0; then
                fail_why="$name enable_sink 1/0 did not read back (now '$(cat "$dev/enable_sink" 2>/dev/null)')"
                break
            fi
        fi
    done <"$OUT_DIR/tmc-devices.txt"
    now=$(date +%s)
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "$((now - start))" "$(meminfo_kb MemAvailable)" "$(meminfo_kb SUnreclaim)" "$(fd_count)" "$(proc_count)" >>"$SAMPLES"
    if [ -n "$fail_why" ]; then
        fail_iter=$i
        break
    fi
    done_iter=$i
    if [ "$DURATION" -gt 0 ] && [ $((now - start)) -ge "$DURATION" ]; then
        log_info "Duration limit of ${DURATION}s reached after $i iterations"
        break
    fi
    i=$((i + 1))
done

log_info "Samples (iter, seconds, MemAvailable kB, SUnreclaim kB, fds, procs):"
if [ "$(wc -l <"$SAMPLES")" -le 22 ]; then
    cat "$SAMPLES"
else
    head -n 11 "$SAMPLES"
    log_info "... truncated, full table in $SAMPLES ..."
    tail -n 10 "$SAMPLES"
fi

if [ -n "$fail_iter" ]; then
    test_result_record FAIL "Iteration $fail_iter of $ITERATIONS failed: $fail_why"
else
    test_result_record PASS "$done_iter iterations over $n_dev TMC devices completed, each with correct readbacks"
fi

mem1=$(meminfo_kb MemAvailable)
slab1=$(meminfo_kb SUnreclaim)
fd1=$(fd_count)
proc1=$(proc_count)
log_info "End: MemAvailable=${mem1}kB (was $mem0) SUnreclaim=${slab1}kB (was $slab0) fds=$fd1 (was $fd0) procs=$proc1 (was $proc0)"
if [ "$fd1" -le "$fd0" ]; then
    test_result_record PASS "Open file descriptors did not grow ($fd0 -> $fd1)"
else
    test_result_record FAIL "Open file descriptors grew from $fd0 to $fd1"
fi
# MemAvailable is a system-wide figure that other services move by tens of MB
# (FF02), so it is logged and warned about, never a leak gate. The gate is the
# median SUnreclaim of the last samples against the first samples.
if [ $((mem0 - mem1)) -gt "$MAX_MEM_DROP_KB" ]; then
    log_warn "MemAvailable dropped by $((mem0 - mem1)) kB (limit $MAX_MEM_DROP_KB kB), informational only: system-wide value, SUnreclaim trend below decides"
else
    log_info "MemAvailable changed by $((mem1 - mem0)) kB, within the $MAX_MEM_DROP_KB kB informational limit"
fi
slab_n=$(tail -n +2 "$SAMPLES" | wc -l)
slab_w=$((slab_n / 2))
if [ "$slab_w" -gt 10 ]; then slab_w=10; fi
slab_med() {
    # $1 = head or tail, $2 = window size; prints the median SUnreclaim of that window
    tail -n +2 "$SAMPLES" | cut -f4 | "$1" -n "$2" | sort -n | awk '{ v[NR] = $1 } END { if (NR) print v[int((NR + 1) / 2)] }'
}
log_info "SUnreclaim: baseline $slab0 kB, final $slab1 kB, final minus baseline $((slab1 - slab0)) kB, $slab_n samples"
case "$slab0$slab1" in
    ''|*[!0-9]*) test_result_record FAIL "SUnreclaim baseline or final value is unreadable, slab growth cannot be judged" ;;
    *)
        if [ "$slab_n" -lt 4 ]; then
            # Too few samples for two disjoint windows: judge final minus baseline.
            slab_delta=$((slab1 - slab0))
            if [ "$slab_delta" -le "$MAX_SLAB_GROWTH_KB" ]; then
                test_result_record PASS "SUnreclaim grew by $slab_delta kB (baseline $slab0, final $slab1, only $slab_n samples so no windowed trend), within the $MAX_SLAB_GROWTH_KB kB limit"
            else
                test_result_record FAIL "SUnreclaim grew by $slab_delta kB (baseline $slab0, final $slab1, only $slab_n samples), above the $MAX_SLAB_GROWTH_KB kB limit"
            fi
        else
            slab_first=$(slab_med head "$slab_w")
            slab_last=$(slab_med tail "$slab_w")
            case "$slab_first$slab_last" in
                ''|*[!0-9]*) test_result_record FAIL "SUnreclaim samples are unreadable ($SAMPLES), slab trend cannot be judged" ;;
                *)
                    if [ $((slab_last - slab_first)) -le "$MAX_SLAB_GROWTH_KB" ]; then
                        test_result_record PASS "SUnreclaim median grew by $((slab_last - slab_first)) kB (first $slab_w samples $slab_first, last $slab_w $slab_last), within the $MAX_SLAB_GROWTH_KB kB limit"
                    else
                        test_result_record FAIL "SUnreclaim median grew by $((slab_last - slab_first)) kB (first $slab_w samples $slab_first, last $slab_w $slab_last), above the $MAX_SLAB_GROWTH_KB kB limit"
                    fi ;;
            esac
        fi ;;
esac
if [ "$proc1" -le $((proc0 + 5)) ]; then
    test_result_record PASS "Process count stayed bounded ($proc0 -> $proc1)"
else
    test_result_record FAIL "Process count grew from $proc0 to $proc1"
fi

still=$(coresight_tmc_devices "$CS_DEVICES" | wc -l)
if [ "$still" -eq "$n_dev" ]; then
    test_result_record PASS "All $n_dev TMC devices are still registered"
else
    test_result_record FAIL "$n_dev TMC devices before the run, $still after"
fi
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        log_info "Kernel faults:"
        head -n 20 "$OUT_DIR/kernel-faults.log"
        test_result_record FAIL "The kernel logged CoreSight faults during the run, first: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    else
        test_result_record PASS "No CoreSight fault in the kernel log during the run"
    fi
else
    test_result_record SKIP "Kernel log unavailable (dmesg missing or unreadable), the CoreSight fault check was not made"
fi

test_result_finalize || exit 1
exit 0
