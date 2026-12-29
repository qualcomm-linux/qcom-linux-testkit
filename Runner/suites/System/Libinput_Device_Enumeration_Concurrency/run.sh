#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Libinput_Device_Enumeration_Concurrency"
LAVA_CASE_ID="libinput_device_enumeration_concurrency"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"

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
    echo "[ERROR] Could not find init_env, starting at $SCRIPT_DIR" >&2
    echo "$LAVA_CASE_ID FAIL" > "$RES_FILE"
    exit 0
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_libinput.sh"

REQUIRE_LIBINPUT="${REQUIRE_LIBINPUT:-false}"
LIBINPUT_TIMEOUT="${LIBINPUT_TIMEOUT:-60}"
export LIBINPUT_TIMEOUT
WORKERS="${WORKERS:-4}"
PASSES="${PASSES:-5}"
LOAD_WORKERS="${LOAD_WORKERS:-1}"
LOAD_PIDS=""

cleanup_load() {
    for lp in $LOAD_PIDS; do
        kill "$lp" 2>/dev/null || true
        wait "$lp" 2>/dev/null || true
    done
    LOAD_PIDS=""
}

usage() {
    cat <<USAGE
Usage: $0 [--require-libinput true|false] [--workers N] [--passes N]
          [--load-workers N] [--timeout SECONDS]
  N overlapping libinput clients (default $WORKERS, bounded by 2 x CPUs)
  enumerate every tagged event node at the same time, each context doing
  $PASSES create/add/unref passes, first idle, then beside CPU load workers.
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --require-libinput) REQUIRE_LIBINPUT="$2"; shift 2 ;;
        --workers) WORKERS="$2"; shift 2 ;;
        --passes) PASSES="$2"; shift 2 ;;
        --load-workers) LOAD_WORKERS="$2"; shift 2 ;;
        --timeout) LIBINPUT_TIMEOUT="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *)
            usage >&2
            test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
trap 'cleanup_load; test_result_finish FAIL "$TESTNAME interrupted by a signal"' HUP INT TERM

case "$REQUIRE_LIBINPUT" in
    true|1|yes) REQUIRE=1 ;;
    *) REQUIRE=0 ;;
esac
libinput_check_uint WORKERS "$WORKERS"
libinput_check_uint PASSES "$PASSES"
libinput_check_uint LOAD_WORKERS "$LOAD_WORKERS"
libinput_check_uint LIBINPUT_TIMEOUT "$LIBINPUT_TIMEOUT"
if [ "$WORKERS" -lt 2 ] || [ "$PASSES" -lt 1 ]; then
    test_result_finish FAIL "WORKERS must be at least 2 and PASSES at least 1 (got $WORKERS and $PASSES)"
fi
NCPU=$(nproc 2>/dev/null || echo 1)
if [ "$WORKERS" -gt $((NCPU * 2)) ]; then
    log_info "WORKERS=$WORKERS limited to $((NCPU * 2)) (2 x $NCPU CPUs)"
    WORKERS=$((NCPU * 2))
fi

OUT="$SCRIPT_DIR/results/$TESTNAME"
rm -rf "$OUT"
mkdir -p "$OUT" || test_result_finish FAIL "cannot create $OUT"

log_info "Starting $TESTNAME on $(uname -n) kernel $(uname -r), workers=$WORKERS passes=$PASSES load=$LOAD_WORKERS"
libinput_prepare "$REQUIRE" 0
if [ "$LI_HAVE_PY" -ne 1 ]; then
    test_result_finish SKIP "python3 is not installed, the concurrent clients are ctypes clients"
fi
NREQ=$(libinput_count_nodes)
KBASE=$(libinput_kernel_baseline)

# run_phase <label>: start WORKERS clients together, wait for each pid.
run_phase() {
    rp_label="$1"
    rp_pids=""
    rp_i=1
    while [ "$rp_i" -le "$WORKERS" ]; do
        # shellcheck disable=SC2086
        libinput_client_run "$LI_LIB" "$OUT/$rp_label-w$rp_i.txt" --repeat "$PASSES" $LI_REQ_NODES &
        rp_pids="$rp_pids $rp_i:$!"
        rp_i=$((rp_i + 1))
    done
    log_info "[$rp_label] started workers (idx:pid):$rp_pids"
    rp_bad=0
    for rp_e in $rp_pids; do
        rp_idx=${rp_e%%:*}
        rp_pid=${rp_e#*:}
        wait "$rp_pid"
        rp_rc=$?
        rp_f="$OUT/$rp_label-w$rp_idx.txt"
        rp_ok=$(grep -c "^ITER [0-9]* created=1 added=$NREQ failed=0 " "$rp_f")
        rp_dev=$(grep -c "^DEV " "$rp_f")
        rp_mis=$(grep "^DEV " "$rp_f" | awk -v want="$NREQ" '{ n = $3; sub(".*/", "", n); if ($4 != "sysname=" n) bad++ } END { print bad + 0 }')
        log_info "[$rp_label] worker $rp_idx rc=$rp_rc good_passes=$rp_ok/$PASSES devices=$rp_dev sysname_mismatch=$rp_mis"
        if [ "$rp_rc" -ne 0 ] || [ "$rp_ok" -ne "$PASSES" ] || [ "$rp_mis" -ne 0 ]; then
            log_file_tail_with_label "LIBINPUT-$rp_label-w$rp_idx" "$rp_f" 30
            test_result_record FAIL "[$rp_label] worker $rp_idx: exit $rp_rc, $rp_ok of $PASSES passes enumerated all $NREQ nodes, $rp_mis sysname mismatches"
            rp_bad=1
        fi
    done
    if [ "$rp_bad" -eq 0 ]; then
        test_result_record PASS "[$rp_label] $WORKERS overlapping clients each enumerated all $NREQ nodes in $PASSES of $PASSES passes with matching sysnames"
    fi
}

run_phase idle

if [ "$LOAD_WORKERS" -gt 0 ]; then
    i=0
    while [ "$i" -lt "$LOAD_WORKERS" ]; do
        ( while :; do :; done ) &
        LOAD_PIDS="$LOAD_PIDS $!"
        i=$((i + 1))
    done
    log_info "CPU load workers started:$LOAD_PIDS"
    run_phase loaded
    cleanup_load
fi

errs=$(libinput_new_kernel_errors "$KBASE")
if [ -n "$errs" ]; then
    printf '%s\n' "$errs" | head -n 20
    test_result_record FAIL "new input/evdev kernel errors during the concurrent run"
else
    test_result_record PASS "no new input/evdev kernel errors during the concurrent run"
fi
test_result_finish
