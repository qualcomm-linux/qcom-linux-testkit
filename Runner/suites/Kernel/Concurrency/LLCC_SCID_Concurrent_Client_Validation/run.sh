#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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
. "$TOOLS/lib_llcc.sh"

TESTNAME="LLCC_SCID_Concurrent_Client_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/llcc-conc.XXXXXX") || test_result_finish "FAIL" "$TESTNAME: cannot create a work directory"
PIDS=""
cleanup() {
    : >"$WORK_DIR/stop" 2>/dev/null || true
    for cl_pid in $PIDS; do
        if command -v pkill >/dev/null 2>&1; then
            pkill -P "$cl_pid" 2>/dev/null || true
        fi
        kill "$cl_pid" 2>/dev/null || true
    done
    for cl_pid in $PIDS; do
        wait "$cl_pid" 2>/dev/null || true
    done
    rm -rf "$WORK_DIR"
}
trap 'cleanup; test_result_finish "FAIL" "$TESTNAME interrupted by a signal"' HUP INT TERM

WORKERS=auto
LOADERS=auto
DURATION=20
LOAD_MB=64

usage() {
    cat <<USAGE
Usage: $0 [--workers N|auto] [--loaders N|auto] [--duration S] [--load-mb MB] [--help]

  --workers N   Concurrent readers re-checking every LLCC node (auto: nproc, at most 8)
  --loaders N   Concurrent memory-copy clients of the system cache (auto: nproc/2, at most 4)
  --duration S  Seconds the overlap lasts, 1 to 600 (default $DURATION)
  --load-mb MB  MiB copied per loader pass, 1 to 1024 (default $LOAD_MB)
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --workers|--loaders|--duration|--load-mb)
            [ "$#" -ge 2 ] || test_result_finish "FAIL" "$TESTNAME: $1 needs a value"
            case "$1" in
                --workers) WORKERS="$2" ;;
                --loaders) LOADERS="$2" ;;
                --duration) DURATION="$2" ;;
                --load-mb) LOAD_MB="$2" ;;
            esac
            shift 2
            ;;
        --help|-h)
            usage
            test_result_finish "SKIP" "$TESTNAME: usage printed"
            ;;
        *)
            usage
            test_result_finish "FAIL" "$TESTNAME: unknown option: $1"
            ;;
    esac
done

NCPU=$(nproc 2>/dev/null || echo 1)
is_unsigned_number "$NCPU" || NCPU=1
case "$WORKERS" in
    auto|"") WORKERS=$NCPU; [ "$WORKERS" -le 8 ] || WORKERS=8 ;;
esac
case "$LOADERS" in
    auto|"") LOADERS=$((NCPU / 2)); [ "$LOADERS" -ge 1 ] || LOADERS=1; [ "$LOADERS" -le 4 ] || LOADERS=4 ;;
esac
for v in "$WORKERS" "$LOADERS" "$DURATION" "$LOAD_MB"; do
    if ! is_unsigned_number "$v" || [ "$v" -lt 1 ]; then
        test_result_finish "FAIL" "$TESTNAME: option values must be positive integers, got '$v'"
    fi
done
if [ "$DURATION" -gt 600 ] || [ "$LOAD_MB" -gt 1024 ]; then
    test_result_finish "FAIL" "$TESTNAME: --duration must be <= 600 and --load-mb <= 1024"
fi

ensure_reasonable_clock || true
wait_for_time_sync || true
log_info "Starting $TESTNAME: nproc=$NCPU workers=$WORKERS (source: nproc) loaders=$LOADERS duration=${DURATION}s load-mb=$LOAD_MB (Yocto base and overlay)"

nodes_file="$WORK_DIR/nodes"
if ! llcc_discover_nodes "$nodes_file"; then
    cleanup
    test_result_finish "SKIP" "$TESTNAME SKIP: no enabled qcom,*-llcc node in the runtime device tree"
fi

baseline="$WORK_DIR/baseline"
: >"$baseline"
while IFS= read -r node; do
    [ -n "$node" ] || continue
    llcc_state_line "$node" >>"$baseline"
done <"$nodes_file"
log_info "[LLCC-BASELINE] $(tr '\n' '|' <"$baseline")"
if grep -q 'driver=unbound' "$baseline"; then
    test_result_record "FAIL" "LLCC provider is unbound before the overlap: $(grep 'driver=unbound' "$baseline" | head -n 1)"
    cleanup
    test_result_finish
fi

edac_counters_snapshot "$WORK_DIR/edac.before" || log_info "[LLCC-EDAC] no EDAC counters exposed; error counters not compared"

deadline=$(( $(get_monotonic_seconds) + DURATION ))

i=1
while [ "$i" -le "$WORKERS" ]; do
    (
        n=0
        while [ ! -e "$WORK_DIR/stop" ] && [ "$(get_monotonic_seconds)" -lt "$deadline" ]; do
            cur="$WORK_DIR/cur.$i"
            : >"$cur"
            while IFS= read -r node; do
                [ -n "$node" ] || continue
                llcc_state_line "$node" >>"$cur"
            done <"$nodes_file"
            n=$((n + 1))
            if ! cmp -s "$cur" "$baseline"; then
                printf 'worker %s pass %s: %s\n' "$i" "$n" "$(tr '\n' '|' <"$cur")" >>"$WORK_DIR/mismatch"
            fi
        done
        printf '%s\n' "$n" >"$WORK_DIR/passes.$i"
    ) &
    PIDS="$PIDS $!"
    log_info "[LLCC-LAUNCH] reader $i pid=$! loop=llcc_state_line until monotonic $deadline"
    i=$((i + 1))
done
i=1
while [ "$i" -le "$LOADERS" ]; do
    (
        n=0
        bad=0
        while [ ! -e "$WORK_DIR/stop" ] && [ "$(get_monotonic_seconds)" -lt "$deadline" ]; do
            rc=$(llcc_memory_traffic "$LOAD_MB")
            [ "$rc" = 0 ] || bad=$((bad + 1))
            n=$((n + 1))
        done
        printf '%s %s\n' "$n" "$bad" >"$WORK_DIR/load.$i"
    ) &
    PIDS="$PIDS $!"
    log_info "[LLCC-LAUNCH] loader $i pid=$! cmd=dd if=/dev/zero of=/dev/null bs=1M count=$LOAD_MB"
    i=$((i + 1))
done

failed_pids=0
for p in $PIDS; do
    if wait "$p"; then
        :
    else
        log_fail "client pid $p exited with status $?"
        failed_pids=$((failed_pids + 1))
    fi
done
PIDS=""

total_passes=0
i=1
while [ "$i" -le "$WORKERS" ]; do
    n=$(cat "$WORK_DIR/passes.$i" 2>/dev/null || echo 0)
    log_info "[LLCC-WORKER] reader $i completed $n pass(es)"
    if [ "$n" -lt 1 ]; then
        test_result_record "FAIL" "reader $i completed no pass within ${DURATION}s"
    fi
    total_passes=$((total_passes + n))
    i=$((i + 1))
done
i=1
while [ "$i" -le "$LOADERS" ]; do
    read -r ln lbad <"$WORK_DIR/load.$i" 2>/dev/null || { ln=0; lbad=1; }
    log_info "[LLCC-LOADER] loader $i passes=$ln failed=$lbad"
    if [ "$lbad" -gt 0 ] || [ "$ln" -lt 1 ]; then
        test_result_record "FAIL" "memory loader $i passes=$ln failed=$lbad"
    fi
    i=$((i + 1))
done

if [ -s "$WORK_DIR/mismatch" ]; then
    head -n 5 "$WORK_DIR/mismatch" | while IFS= read -r l; do log_info "[LLCC-MISMATCH] $l"; done
    test_result_record "FAIL" "LLCC node state changed during the overlap, first: $(head -n 1 "$WORK_DIR/mismatch") baseline=$(tr '\n' '|' <"$baseline")"
else
    test_result_record "PASS" "every reader saw the baseline state in all $total_passes pass(es) while $LOADERS loader(s) ran"
fi
[ "$failed_pids" -eq 0 ] || test_result_record "FAIL" "$failed_pids client process(es) exited non-zero"

if [ -s "$WORK_DIR/edac.before" ]; then
    edac_counters_snapshot "$WORK_DIR/edac.after" || true
    edac_counters_new_errors "$WORK_DIR/edac.before" "$WORK_DIR/edac.after" "$WORK_DIR/edac.new" || true
    log_info "[LLCC-EDAC] new CE=$EDAC_NEW_CE new UE=$EDAC_NEW_UE gone=$EDAC_GONE"
    if [ "$EDAC_NEW_UE" -gt 0 ] || [ "$EDAC_GONE" -gt 0 ]; then
        test_result_record "FAIL" "EDAC counters during the overlap: new UE=$EDAC_NEW_UE gone=$EDAC_GONE: $(cat "$WORK_DIR/edac.new" "$WORK_DIR/edac.new.gone" 2>/dev/null | head -n 2 | tr '\n' '|')"
    elif [ "$EDAC_NEW_CE" -gt 0 ]; then
        log_warn "correctable EDAC errors grew by $EDAC_NEW_CE during the overlap"
    fi
fi

scan_dmesg_errors "$SCRIPT_DIR" "qcom-llcc|llcc" "EDAC device registered|polling mode|-517|EPROBE_DEFER|deferred probe" || true
if [ -s "$SCRIPT_DIR/dmesg_errors.log" ]; then
    test_result_record "FAIL" "LLCC errors in the kernel log during the overlap: $(head -n 1 "$SCRIPT_DIR/dmesg_errors.log")"
fi

cleanup
test_result_finish
