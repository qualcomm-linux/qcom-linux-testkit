#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Overlapping clients of the CoreSight TMC sysfs ABI: one worker owns each
# writable attribute of each TMC (trigger_cntr, stop_on_flush, enable_sink,
# ETR buf_mode_preferred) and must always read back its own value, while reader
# workers poll the mgmt registers of every TMC and CPU load runs alongside. A
# second phase runs two writers on the same trigger_cntr and buf_mode_preferred
# and requires every readback to be one of the two written values.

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

TESTNAME="TMC-Sink-Attribute-Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CS_DEVICES="${CS_DEVICES:-/sys/bus/coresight/devices}"
ITERATIONS=100
READERS=2
LOAD=1

usage() {
    cat <<EOF2
Usage: $0 [--iterations N] [--readers N] [--load 0|1] [--help]

  --iterations N  write/readback iterations per attribute worker (default $ITERATIONS)
  --readers N     mgmt register reader workers (default $READERS, at most 8)
  --load 0|1      run one CPU busy loop per CPU alongside (default $LOAD)
EOF2
}

needval() {
    [ "$1" -ge 2 ] || test_result_finish FAIL "$2 needs a value"
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations) needval "$#" "$1"; ITERATIONS=$2; shift 2 ;;
        --readers) needval "$#" "$1"; READERS=$2; shift 2 ;;
        --load) needval "$#" "$1"; LOAD=$2; shift 2 ;;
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
check_number READERS "$READERS"
check_number LOAD "$LOAD"
[ "$ITERATIONS" -ge 1 ] || test_result_finish FAIL "--iterations must be at least 1"
if [ "$READERS" -lt 1 ] || [ "$READERS" -gt 8 ]; then
    test_result_finish FAIL "--readers must be 1 to 8, got $READERS"
fi
[ "$LOAD" -le 1 ] || test_result_finish FAIL "--load must be 0 or 1, got $LOAD"

[ -d "$CS_DEVICES" ] ||
    test_result_finish SKIP "No runtime CoreSight bus at $CS_DEVICES, the kernel needs CONFIG_CORESIGHT and the device tree a TMC"
[ "$(id -u)" -eq 0 ] ||
    test_result_finish SKIP "Writing TMC sysfs attributes needs root"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
RESTORE_LIST="$OUT_DIR/restore.txt"
: >"$RESTORE_LIST" || test_result_finish FAIL "Cannot write $RESTORE_LIST"
PIDS=""
LOAD_PIDS=""

# shellcheck disable=SC2317
cleanup() {
    cleanup_rc=0
    for p in $PIDS $LOAD_PIDS; do
        kill "$p" 2>/dev/null || true
    done
    PIDS=""
    LOAD_PIDS=""
    if ! coresight_restore_attrs "$RESTORE_LIST"; then
        cleanup_rc=1
    fi
    if [ "$cleanup_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "TMC concurrency run interrupted, inspect $OUT_DIR"' HUP INT TERM

# attr_worker <id> <device> <attribute>: write a worker-specific value on every
# iteration and require the exact readback. Writes <id>.fail on a mismatch.
attr_worker() {
    aw_id=$1
    aw_dev=$2
    aw_attr=$3
    aw_i=1
    while [ "$aw_i" -le "$ITERATIONS" ]; do
        case "$aw_attr" in
            trigger_cntr) aw_val=$(printf '%#x' $((256 + aw_i))); aw_exp=$aw_val ;;
            stop_on_flush)
                aw_val=$((aw_i % 2))
                if [ "$aw_val" -eq 1 ]; then aw_exp=0x1; else aw_exp=0x0; fi
                ;;
            enable_sink) aw_val=$((aw_i % 2)); aw_exp=$aw_val ;;
            buf_mode_preferred)
                aw_val=$(sed 's/resrv//' "$aw_dev/buf_modes_available" | awk -v n="$aw_i" 'NF { print $((n % NF) + 1) }')
                aw_exp=$aw_val
                ;;
        esac
        if [ "$aw_attr" = enable_sink ]; then
            if ! coresight_write "$aw_dev/$aw_attr" "$aw_val"; then
                printf 'iteration %s: enable_sink=%s did not read back, now %s\n' "$aw_i" "$aw_val" "$(cat "$aw_dev/$aw_attr" 2>/dev/null)" >"$OUT_DIR/$aw_id.fail"
                return 1
            fi
        else
            if ! coresight_try_write "$aw_dev/$aw_attr" "$aw_val" "$OUT_DIR/$aw_id.err"; then
                printf 'iteration %s: write %s=%s rejected: %s\n' "$aw_i" "$aw_attr" "$aw_val" "$(cat "$OUT_DIR/$aw_id.err")" >"$OUT_DIR/$aw_id.fail"
                return 1
            fi
            aw_rb=$(cat "$aw_dev/$aw_attr" 2>/dev/null)
            if [ "$aw_rb" != "$aw_exp" ]; then
                printf 'iteration %s: wrote %s=%s, read back %s, expected %s\n' "$aw_i" "$aw_attr" "$aw_val" "$aw_rb" "$aw_exp" >"$OUT_DIR/$aw_id.fail"
                return 1
            fi
        fi
        aw_i=$((aw_i + 1))
    done
    printf 'ok %s iterations\n' "$ITERATIONS" >"$OUT_DIR/$aw_id.ok"
}

# contend_worker <id> <device> <attribute> <my-value> <allowed values>: write
# the same attribute as another worker. Every readback must be one of the
# values written by the contending workers (no torn or foreign value).
contend_worker() {
    cw_id=$1
    cw_dev=$2
    cw_attr=$3
    cw_val=$4
    cw_allowed=" $5 "
    cw_i=1
    while [ "$cw_i" -le "$ITERATIONS" ]; do
        if ! coresight_try_write "$cw_dev/$cw_attr" "$cw_val" "$OUT_DIR/$cw_id.err"; then
            printf 'iteration %s: write %s=%s rejected: %s\n' "$cw_i" "$cw_attr" "$cw_val" "$(cat "$OUT_DIR/$cw_id.err")" >"$OUT_DIR/$cw_id.fail"
            return 1
        fi
        cw_rb=$(cat "$cw_dev/$cw_attr" 2>/dev/null)
        case "$cw_allowed" in
            *" $cw_rb "*) ;;
            *)
                printf 'iteration %s: %s read back %s, only%s were written\n' "$cw_i" "$cw_attr" "$cw_rb" "$cw_allowed" >"$OUT_DIR/$cw_id.fail"
                return 1
                ;;
        esac
        cw_i=$((cw_i + 1))
    done
    printf 'ok %s iterations\n' "$ITERATIONS" >"$OUT_DIR/$cw_id.ok"
}

# start_contender <id> <device> <attribute> <value> <allowed>
start_contender() {
    contend_worker "$1" "$2" "$3" "$4" "$5" &
    PIDS="$PIDS $!"
    printf '%s %s\n' "$!" "$1" >>"$OUT_DIR/pids2.txt"
    n_cont=$((n_cont + 1))
}

# reader_worker <id>: poll the mgmt registers of every TMC; rsz and devid are
# constant and must keep the baseline value, the others must stay hex.
reader_worker() {
    rw_id=$1
    rw_i=1
    while [ "$rw_i" -le "$ITERATIONS" ]; do
        while IFS= read -r rw_dev; do
            [ -n "$rw_dev" ] || continue
            for rw_a in rsz devid sts rrp rwp; do
                rw_v=""
                read -r rw_v 2>/dev/null <"$rw_dev/mgmt/$rw_a" || rw_v=""
                case "$rw_v" in
                    0x[0-9a-fA-F]*) ;;
                    *)
                        printf 'iteration %s: %s mgmt/%s read %s\n' "$rw_i" "${rw_dev##*/}" "$rw_a" "${rw_v:-nothing}" >"$OUT_DIR/$rw_id.fail"
                        return 1
                        ;;
                esac
                case "$rw_a" in
                    rsz|devid)
                        rw_base=$(cat "$OUT_DIR/base-${rw_dev##*/}-$rw_a")
                        if [ "$rw_v" != "$rw_base" ]; then
                            printf 'iteration %s: %s mgmt/%s changed from %s to %s\n' "$rw_i" "${rw_dev##*/}" "$rw_a" "$rw_base" "$rw_v" >"$OUT_DIR/$rw_id.fail"
                            return 1
                        fi
                        ;;
                esac
            done
        done <"$OUT_DIR/tmc-devices.txt"
        rw_i=$((rw_i + 1))
    done
    printf 'ok %s iterations\n' "$ITERATIONS" >"$OUT_DIR/$rw_id.ok"
}

LOG_MARK=$(kernel_log_mark || printf '0\n')
if ! coresight_tmc_devices "$CS_DEVICES" >"$OUT_DIR/tmc-devices.txt"; then
    test_result_finish SKIP "No CoreSight TMC (no */mgmt/devid) is registered under $CS_DEVICES: the device tree has no enabled TMC or CONFIG_CORESIGHT_LINK_AND_SINK_TMC is off"
fi
n_dev=$(wc -l <"$OUT_DIR/tmc-devices.txt")
NCPU=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || printf '1\n')

# Build the task list: one owner per (device, attribute).
TASKS="$OUT_DIR/tasks.txt"
: >"$TASKS"
while IFS= read -r dev; do
    [ -n "$dev" ] || continue
    for a in rsz devid; do
        read -r v <"$dev/mgmt/$a" || v=""
        printf '%s\n' "$v" >"$OUT_DIR/base-${dev##*/}-$a"
    done
    for a in trigger_cntr stop_on_flush enable_sink buf_mode_preferred; do
        [ -e "$dev/$a" ] || continue
        if [ "$a" = buf_mode_preferred ] && [ "$(cat "$dev/$a" 2>/dev/null)" = resrv ]; then
            test_result_record SKIP "${dev##*/}: buf_mode_preferred is resrv, mode writers not started because resrv cannot be restored without invalidating reserved crash data"
            continue
        fi
        coresight_save_attr "$RESTORE_LIST" "$dev/$a" || continue
        printf '%s|%s|%s\n' "${dev##*/}.$a" "$dev" "$a" >>"$TASKS"
    done
done <"$OUT_DIR/tmc-devices.txt"
n_attr=$(wc -l <"$TASKS")
log_info "TMC devices ($n_dev): $(sed 's#.*/##' "$OUT_DIR/tmc-devices.txt" | tr '\n' ' ') attribute workers=$n_attr readers=$READERS iterations=$ITERATIONS cpus=$NCPU load=$LOAD"

if [ "$LOAD" -eq 1 ]; then
    c=0
    while [ "$c" -lt "$NCPU" ]; do
        ( while :; do :; done ) &
        LOAD_PIDS="$LOAD_PIDS $!"
        c=$((c + 1))
    done
    log_info "Started $NCPU CPU busy loops: $LOAD_PIDS"
fi

# Start every worker, then wait for each PID.
: >"$OUT_DIR/pids.txt"
while IFS='|' read -r wid wdev wattr; do
    [ -n "$wid" ] || continue
    attr_worker "$wid" "$wdev" "$wattr" &
    PIDS="$PIDS $!"
    printf '%s %s\n' "$!" "$wid" >>"$OUT_DIR/pids.txt"
done <"$TASKS"
r=1
while [ "$r" -le "$READERS" ]; do
    reader_worker "reader$r" &
    PIDS="$PIDS $!"
    printf '%s reader%s\n' "$!" "$r" >>"$OUT_DIR/pids.txt"
    r=$((r + 1))
done
log_info "Started workers (pid id): $(tr '\n' ',' <"$OUT_DIR/pids.txt")"

bad=0
while read -r wpid wid; do
    if wait "$wpid"; then
        test_result_record PASS "Worker $wid completed $ITERATIONS iterations with exact readbacks"
    else
        bad=$((bad + 1))
        test_result_record FAIL "Worker $wid failed: $(cat "$OUT_DIR/$wid.fail" 2>/dev/null || printf 'no detail recorded')"
    fi
done <"$OUT_DIR/pids.txt"
PIDS=""

# Phase 2: two writers per device on the SAME attribute, started together.
: >"$OUT_DIR/pids2.txt"
n_cont=0
while IFS= read -r dev; do
    [ -n "$dev" ] || continue
    dn=${dev##*/}
    if [ -e "$dev/trigger_cntr" ]; then
        start_contender "$dn.trigger_cntr.A" "$dev" trigger_cntr 0x111 "0x111 0x222"
        start_contender "$dn.trigger_cntr.B" "$dev" trigger_cntr 0x222 "0x111 0x222"
    fi
    if [ -e "$dev/buf_mode_preferred" ] && [ -e "$dev/buf_modes_available" ] &&
       [ "$(cat "$dev/buf_mode_preferred" 2>/dev/null)" != resrv ]; then
        modes=$(sed 's/resrv//' "$dev/buf_modes_available" | awk 'NF >= 2 { print $1, $2 }')
        if [ -n "$modes" ]; then
            m1=${modes% *}
            m2=${modes#* }
            start_contender "$dn.buf_mode_preferred.A" "$dev" buf_mode_preferred "$m1" "$m1 $m2"
            start_contender "$dn.buf_mode_preferred.B" "$dev" buf_mode_preferred "$m2" "$m1 $m2"
        fi
    fi
done <"$OUT_DIR/tmc-devices.txt"
log_info "Same-attribute contention workers ($n_cont) (pid id): $(tr '\n' ',' <"$OUT_DIR/pids2.txt")"
if [ "$n_cont" -eq 0 ]; then
    log_warn "No TMC has trigger_cntr or two selectable buffer modes, same-attribute contention not exercised"
fi
while read -r wpid wid; do
    if wait "$wpid"; then
        test_result_record PASS "Contending worker $wid completed $ITERATIONS iterations, every readback was a written value"
    else
        bad=$((bad + 1))
        test_result_record FAIL "Contending worker $wid failed: $(cat "$OUT_DIR/$wid.fail" 2>/dev/null || printf 'no detail recorded')"
    fi
done <"$OUT_DIR/pids2.txt"
PIDS=""
for p in $LOAD_PIDS; do
    kill "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
done
LOAD_PIDS=""

# Final state: no worker's value may have leaked into another attribute.
if [ "$(wc -l <"$OUT_DIR/pids.txt")" -lt $((n_attr + READERS)) ]; then
    test_result_record FAIL "Fewer workers started than planned"
fi
for a in rsz devid; do
    while IFS= read -r dev; do
        [ -n "$dev" ] || continue
        v=$(cat "$dev/mgmt/$a" 2>/dev/null)
        b=$(cat "$OUT_DIR/base-${dev##*/}-$a")
        if [ "$v" != "$b" ]; then
            test_result_record FAIL "${dev##*/} mgmt/$a is $v after the run, baseline $b"
        fi
    done <"$OUT_DIR/tmc-devices.txt"
done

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
