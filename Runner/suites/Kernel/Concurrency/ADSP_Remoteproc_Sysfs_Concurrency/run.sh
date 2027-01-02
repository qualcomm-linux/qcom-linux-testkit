#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# ADSP_Remoteproc_Sysfs_ABI: functional validation of the remoteproc sysfs ABI
# of every ADSP instance (drivers/remoteproc/remoteproc_sysfs.c). Never stops,
# starts or crashes the DSP; every attribute it changes is restored.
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
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_adsp_rproc.sh"

TESTNAME="ADSP_Remoteproc_Sysfs_Concurrency"
RES_FILE="${RES_FILE:-$SCRIPT_DIR/$TESTNAME.res}"
OUT_BASE="${OUT_BASE:-$SCRIPT_DIR/results}"
REQUIRE="${REQUIRE:-0}"
WORKERS="${WORKERS:-4}"
ITERATIONS="${ITERATIONS:-200}"
LOAD="${LOAD:-1}"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

usage() {
    echo "Usage: $0 [--require 0|1] [--workers N] [--iterations N] [--load 0|1]"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --require|--workers|--iterations|--load)
            [ $# -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --require) REQUIRE="$2" ;;
                --workers) WORKERS="$2" ;;
                --iterations) ITERATIONS="$2" ;;
                --load) LOAD="$2" ;;
            esac
            shift 2
            ;;
        -h|--help)
            usage
            test_result_finish SKIP "help requested, no test run"
            ;;
        *)
            usage
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

case "$REQUIRE:$LOAD" in
    [01]:[01]) ;;
    *) test_result_finish FAIL "--require and --load must be 0 or 1 (got require='$REQUIRE' load='$LOAD')" ;;
esac
for v in "$WORKERS" "$ITERATIONS"; do
    case "$v" in
        ''|*[!0-9]*|0|0[0-9]*) test_result_finish FAIL "--workers/--iterations must be positive decimals, got '$v'" ;;
    esac
    if [ "${#v}" -gt 5 ]; then
        test_result_finish FAIL "--workers/--iterations value too large: $v"
    fi
done
if [ "$ITERATIONS" -gt 100000 ]; then
    test_result_finish FAIL "--iterations must not exceed 100000"
fi

OUT_DIR=$(test_create_run_directory "$OUT_BASE/$TESTNAME") ||
    test_result_finish FAIL "cannot create evidence directory under $OUT_BASE"
# shellcheck disable=SC2034 # read by lib_adsp_rproc.sh
ARP_TMPDIR="$OUT_DIR"
LIST="$OUT_DIR/instances.txt"
PIDS=""
LOAD_PIDS=""
ORIG_CORE=""
TARGET=""

cleanup() {
    for p in $LOAD_PIDS $PIDS; do
        kill "$p" 2>/dev/null || true
        wait "$p" 2>/dev/null || true
    done
    if [ -n "$TARGET" ] && [ -n "$ORIG_CORE" ]; then
        if [ "$(arp_read "$TARGET" coredump)" != "$ORIG_CORE" ]; then
            if ! arp_write "$TARGET" coredump "$ORIG_CORE" || [ "$(arp_read "$TARGET" coredump)" != "$ORIG_CORE" ]; then
                log_fail "could not restore coredump='$ORIG_CORE' on $TARGET (err=$ARP_ERR)"
                return 1
            fi
        fi
    fi
    return 0
}
# shellcheck disable=SC2034 # consumed by test_result_finalize
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

NPROC=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
case "$NPROC" in ''|*[!0-9]*|0) NPROC=1 ;; esac
if [ "$WORKERS" -gt "$((NPROC * 2))" ]; then
    log_info "workers capped from $WORKERS to $((NPROC * 2)) (2 x nproc=$NPROC)"
    WORKERS=$((NPROC * 2))
fi
log_info "Selection: require=$REQUIRE workers=$WORKERS iterations=$ITERATIONS load=$LOAD nproc=$NPROC evidence=$OUT_DIR"

arp_discover "$LIST"
disc_rc=$?
if [ "$disc_rc" -ne 0 ]; then
    dt_has_remoteproc_fw adsp
    dt_rc=$?
    case "$dt_rc" in
        0) test_result_finish FAIL "ADSP is enabled in DT but no ADSP remoteproc is exposed" ;;
        1) test_result_finish_unavailable "$REQUIRE" "no ADSP remoteproc in sysfs and no enabled ADSP in DT" ;;
        *) test_result_finish FAIL "no ADSP remoteproc (discover rc=$disc_rc) and the runtime DT could not be scanned (rc=$dt_rc)" ;;
    esac
fi
IFS='|' read -r TARGET T_NAME T_FW T_STATE <"$LIST"
log_info "Target: $TARGET name='$T_NAME' firmware='$T_FW' state='$T_STATE'"
if [ -z "$T_NAME" ] || [ -z "$T_FW" ] || ! arp_state_valid "$T_STATE"; then
    test_result_finish FAIL "baseline invalid: name='$T_NAME' firmware='$T_FW' state='$T_STATE'"
fi
ORIG_CORE=$(arp_read "$TARGET" coredump)
case "$ORIG_CORE" in
    disabled|enabled|inline) ;;
    *) ORIG_CORE=""; test_result_finish FAIL "baseline coredump unreadable or invalid" ;;
esac
WRITABLE=0
if arp_owner_writable "$TARGET" coredump && [ "$T_STATE" != crashed ]; then
    WRITABLE=1
fi
log_info "coredump baseline='$ORIG_CORE' writable_workers=$WRITABLE"

scan_dmesg_errors "$OUT_DIR/dmesg_before" "remoteproc[0-9]*|adsp|rproc" "dummy regulator"
BASE_STATUS="${DMESG_ACCESS_STATUS:-unknown}"

# reader <id>: ITERATIONS passes over all attributes; name/firmware are
# constant while the DSP is not restarted, state/recovery/coredump must be valid.
reader() {
    rid="$1"; rbad=0; ri=0
    while [ "$ri" -lt "$ITERATIONS" ]; do
        ri=$((ri + 1))
        rn=$(arp_read "$TARGET" name); rf=$(arp_read "$TARGET" firmware)
        rs=$(arp_read "$TARGET" state); rr=$(arp_read "$TARGET" recovery)
        rc=$(arp_read "$TARGET" coredump)
        why=""
        [ "$rn" = "$T_NAME" ] || why="name='$rn'"
        [ "$rf" = "$T_FW" ] || why="$why firmware='$rf'"
        arp_state_valid "$rs" || why="$why state='$rs'"
        case "$rr" in enabled|disabled) ;; *) why="$why recovery='$rr'" ;; esac
        case "$rc" in disabled|enabled|inline) ;; *) why="$why coredump='$rc'" ;; esac
        if [ -n "$why" ]; then
            rbad=$((rbad + 1))
            [ "$rbad" -gt 5 ] || echo "worker=$rid iteration=$ri mismatch:$why" >>"$OUT_DIR/worker$rid.err"
        fi
    done
    echo "role=reader worker=$rid iterations=$ri mismatches=$rbad" >"$OUT_DIR/worker$rid.sum"
    [ "$rbad" -eq 0 ]
}

# writer <id>: cycles coredump through the three modes while others read; every
# write must succeed and the readback must be one of the valid modes (other
# writers may legitimately win the race, so only validity is asserted).
writer() {
    wid="$1"; wbad=0; wi=0
    # shellcheck disable=SC2034 # read by arp_write
    ARP_TAG="w$1"
    while [ "$wi" -lt "$ITERATIONS" ]; do
        wi=$((wi + 1))
        case $(((wi + wid) % 3)) in 0) wv=disabled ;; 1) wv=enabled ;; *) wv=inline ;; esac
        if ! arp_write "$TARGET" coredump "$wv"; then
            wbad=$((wbad + 1))
            [ "$wbad" -gt 5 ] || echo "worker=$wid iteration=$wi write '$wv' failed: $ARP_ERR" >>"$OUT_DIR/worker$wid.err"
            continue
        fi
        wr=$(arp_read "$TARGET" coredump)
        case "$wr" in
            disabled|enabled|inline) ;;
            *) wbad=$((wbad + 1)); [ "$wbad" -gt 5 ] || echo "worker=$wid iteration=$wi readback='$wr'" >>"$OUT_DIR/worker$wid.err" ;;
        esac
    done
    echo "role=writer worker=$wid iterations=$wi mismatches=$wbad" >"$OUT_DIR/worker$wid.sum"
    [ "$wbad" -eq 0 ]
}

if [ "$LOAD" -eq 1 ]; then
    li=0
    while [ "$li" -lt "$NPROC" ]; do
        ( while :; do :; done ) &
        LOAD_PIDS="$LOAD_PIDS $!"
        li=$((li + 1))
    done
    log_info "background CPU load: $NPROC busy loops ($LOAD_PIDS)"
fi

PID_IDS=""
w=0
while [ "$w" -lt "$WORKERS" ]; do
    w=$((w + 1))
    if [ "$WRITABLE" -eq 1 ] && [ $((w % 2)) -eq 0 ]; then
        writer "$w" &
    else
        reader "$w" &
    fi
    PIDS="$PIDS $!"
    PID_IDS="$PID_IDS $!:$w"
done
log_info "started $WORKERS workers (pid:id):$PID_IDS"

fails=0
for pi in $PID_IDS; do
    pid="${pi%%:*}"; id="${pi##*:}"
    if wait "$pid"; then
        test_result_record PASS "worker $id: $(cat "$OUT_DIR/worker$id.sum" 2>/dev/null)"
    else
        fails=$((fails + 1))
        test_result_record FAIL "worker $id (pid $pid) failed: $(cat "$OUT_DIR/worker$id.sum" 2>/dev/null) first: $(head -n 1 "$OUT_DIR/worker$id.err" 2>/dev/null)"
        [ ! -s "$OUT_DIR/worker$id.err" ] || log_file_with_label_escaped "WORKER$id" "$OUT_DIR/worker$id.err"
    fi
done
PIDS=""
if [ "$WRITABLE" -eq 0 ]; then
    test_result_record SKIP "coredump writers not run (read-only attributes or crashed state '$T_STATE'); readers only"
fi

for p in $LOAD_PIDS; do
    kill "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
done
LOAD_PIDS=""

end_state=$(arp_read "$TARGET" state)
if [ "$end_state" = "$T_STATE" ] && [ "$(arp_read "$TARGET" name)" = "$T_NAME" ] && [ "$(arp_read "$TARGET" firmware)" = "$T_FW" ]; then
    test_result_record PASS "instance unchanged after concurrent access (state '$end_state', firmware '$T_FW')"
else
    test_result_record FAIL "instance changed: state '$T_STATE' -> '$end_state'"
fi

scan_dmesg_errors "$OUT_DIR/dmesg_after" "remoteproc[0-9]*|adsp|rproc" "dummy regulator"
if [ "$BASE_STATUS" != available ] || [ "${DMESG_ACCESS_STATUS:-unknown}" != available ]; then
    test_result_record SKIP "kernel log unavailable (before=$BASE_STATUS after=${DMESG_ACCESS_STATUS:-unknown})"
else
    new="$OUT_DIR/new_errors.log"
    grep -vxFf "$OUT_DIR/dmesg_before/dmesg_errors.log" "$OUT_DIR/dmesg_after/dmesg_errors.log" >"$new" 2>/dev/null || true
    if [ -s "$new" ]; then
        log_file_with_label_escaped KERNEL-FAULT "$new"
        test_result_record FAIL "new remoteproc/ADSP kernel errors during concurrent access"
    else
        test_result_record PASS "no new remoteproc/ADSP kernel errors"
    fi
fi

test_result_finish
