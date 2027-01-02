#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Concurrency: N valgrind instances with different defects overlap; each reports only its own defect.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TEST_NAME="Valgrind_Memcheck_Detection_Concurrency"
RES_FILE="$SCRIPT_DIR/${TEST_NAME}.res"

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
    echo "$TEST_NAME FAIL" >"$RES_FILE"
    echo "[FAIL] Could not find init_env, starting at $SCRIPT_DIR" >&2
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
. "$TOOLS/lib_valgrind.sh"

test_result_init "$TEST_NAME" "$RES_FILE" || exit 1

VG_TIMEOUT="${VG_TIMEOUT:-300}"
VG_CLIENTS="${VG_CLIENTS:-auto}"
VG_ROUNDS="${VG_ROUNDS:-1}"
VG_LOAD_WORKERS="${VG_LOAD_WORKERS:-auto}"

usage() {
    cat <<'USAGE'
Usage: run.sh [options]
  --timeout N        seconds allowed for one valgrind run (default 300, env VG_TIMEOUT)
  --clients N|auto   overlapping valgrind clients per round, capped at nproc (default auto: one per
                     online CPU, at most one per defect mode (8), env VG_CLIENTS)
  --rounds N         rounds, each idle then under CPU background load (default 1, env VG_ROUNDS)
  --load-workers N|auto  busy-loop workers for the loaded phase (default auto, or 0: nproc/2, min 1;
                     one per online CPU was too heavy; env VG_LOAD_WORKERS)
  -h, --help         show this help
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --timeout)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "option --timeout needs a value"
            fi
            VG_TIMEOUT="$2"
            shift 2
            ;;
        --clients)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "option --clients needs a value"
            fi
            VG_CLIENTS="$2"
            shift 2
            ;;
        --rounds)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "option --rounds needs a value"
            fi
            VG_ROUNDS="$2"
            shift 2
            ;;
        --load-workers)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "option --load-workers needs a value"
            fi
            VG_LOAD_WORKERS="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

if ! is_unsigned_number "$VG_TIMEOUT"; then
    test_result_finish FAIL "--timeout must be an unsigned number, got: $VG_TIMEOUT"
fi
if [ "$VG_CLIENTS" != auto ] && ! is_unsigned_number "$VG_CLIENTS"; then
    test_result_finish FAIL "--clients must be an unsigned number, got: $VG_CLIENTS"
fi
if ! is_unsigned_number "$VG_ROUNDS"; then
    test_result_finish FAIL "--rounds must be an unsigned number, got: $VG_ROUNDS"
fi
if [ "$VG_LOAD_WORKERS" != auto ] && ! is_unsigned_number "$VG_LOAD_WORKERS"; then
    test_result_finish FAIL "--load-workers must be an unsigned number, got: $VG_LOAD_WORKERS"
fi

VG_BG_PIDS=""
VG_LOAD_PIDS=""
cleanup() {
    for cl_pid in $VG_BG_PIDS $VG_LOAD_PIDS; do
        vg_kill_tree "$cl_pid"
    done
    VG_BG_PIDS=""
    VG_LOAD_PIDS=""
    return 0
}
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finalize FAIL "interrupted"; exit 1' HUP INT TERM

# Seed the wall clock so the timestamps match the console; every duration
# below is monotonic.
ensure_reasonable_clock || log_warn "System clock is still before 2020 after seeding: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
wait_for_time_sync || true
log_info "Starting $TEST_NAME (timeout=${VG_TIMEOUT}s)"
if ! vg_prereq; then
    test_result_finish SKIP "$VG_SKIP_REASON"
fi
vg_identity
vg_init_dir "$TEST_NAME" || test_result_finish FAIL "cannot create the evidence directory below $PWD/results"
log_info "evidence: $VG_DIR"

MODES="leak invalid_read invalid_write double_free struct_overflow array_overflow array_underflow use_after_free"
NPROC=$(nproc 2>/dev/null || echo 1)
NMODES=$(printf '%s\n' "$MODES" | awk '{ print NF }')
if [ "$VG_CLIENTS" = auto ]; then
    VG_CLIENTS="$NPROC"
    [ "$VG_CLIENTS" -le "$NMODES" ] || VG_CLIENTS="$NMODES"
    log_info "clients auto: $VG_CLIENTS (online CPUs nproc=$NPROC, one client per defect mode, $NMODES modes)"
elif [ "$VG_CLIENTS" -gt "$NPROC" ]; then
    log_info "clients $VG_CLIENTS (--clients) capped at nproc=$NPROC"
    VG_CLIENTS="$NPROC"
else
    log_info "clients $VG_CLIENTS (--clients), nproc=$NPROC"
fi
log_info "MemAvailable before the rounds: $(vg_mem_available_kb) kB"
if [ "$VG_CLIENTS" -lt 2 ]; then
    test_result_finish SKIP "only $NPROC CPU(s): fewer than 2 overlapping clients are possible"
fi
if [ "$VG_LOAD_WORKERS" = auto ] || [ "$VG_LOAD_WORKERS" -eq 0 ]; then
    VG_LOAD_WORKERS=$((NPROC / 2))
    [ "$VG_LOAD_WORKERS" -ge 1 ] || VG_LOAD_WORKERS=1
    log_info "load workers auto: $VG_LOAD_WORKERS (nproc/2, min 1: leaves CPU for the $VG_CLIENTS valgrind clients so the loaded phase fits the job budget)"
fi

# client <tag> <mode>: one valgrind run in a subshell, timings in <tag>.time
vg_client() {
    vgcl_s=$(get_monotonic_ms)
    vg_run "$2" "$1" >"$VG_DIR/$1.console" 2>&1
    vgcl_e=$(get_monotonic_ms)
    printf '%s %s %s\n' "$vgcl_s" "$vgcl_e" "$VG_RC" >"$VG_DIR/$1.time"
}

start_load() {
    VG_LOAD_PIDS=""
    sl_i=0
    log_info "Running: $VG_LOAD_WORKERS busy-loop load worker(s) ( while :; do :; done ) &"
    while [ "$sl_i" -lt "$VG_LOAD_WORKERS" ]; do
        ( while :; do :; done ) &
        VG_LOAD_PIDS="$VG_LOAD_PIDS $!"
        sl_i=$((sl_i + 1))
    done
}

stop_load() {
    for sl_pid in $VG_LOAD_PIDS; do
        kill "$sl_pid" 2>/dev/null || true
        wait "$sl_pid" 2>/dev/null || true
    done
    VG_LOAD_PIDS=""
}

# run_round <phase> <round>
run_round() {
    rr_phase="$1"
    rr_round="$2"
    rr_pids=""
    rr_tags=""
    rr_modes=""
    rr_i=0
    for rr_mode in $MODES; do
        [ "$rr_i" -lt "$VG_CLIENTS" ] || break
        rr_tag="${rr_phase}${rr_round}_c${rr_i}_$rr_mode"
        vg_client "$rr_tag" "$rr_mode" &
        rr_pids="$rr_pids $!"
        VG_BG_PIDS="$VG_BG_PIDS $!"
        rr_tags="$rr_tags $rr_tag"
        rr_modes="$rr_modes $rr_mode"
        rr_i=$((rr_i + 1))
    done
    log_info "$rr_phase round $rr_round: started $rr_i clients: $rr_modes"
    rr_bad=0
    for rr_pid in $rr_pids; do
        wait "$rr_pid" || rr_bad=$((rr_bad + 1))
    done
    VG_BG_PIDS=""
    for rr_tag in $rr_tags; do
        log_info "---- console of client $rr_tag ----"
        cat "$VG_DIR/$rr_tag.console"
    done
    [ "$rr_bad" -eq 0 ] || log_warn "$rr_phase round $rr_round: $rr_bad client subshell(s) returned non-zero"

    # overlap: the latest start must precede the earliest end
    rr_max_start=0
    rr_min_end=0
    for rr_tag in $rr_tags; do
        read -r rr_s rr_e rr_rc <"$VG_DIR/$rr_tag.time" || rr_s=0
        log_info "  $rr_tag: start_ms=$rr_s end_ms=$rr_e rc=${rr_rc:-?}"
        [ "${rr_s:-0}" -gt "$rr_max_start" ] && rr_max_start="$rr_s"
        if [ "$rr_min_end" -eq 0 ] || [ "${rr_e:-0}" -lt "$rr_min_end" ]; then
            rr_min_end="${rr_e:-0}"
        fi
    done
    rr_max_end=0
    for rr_tag in $rr_tags; do
        read -r rr_s rr_e rr_rc <"$VG_DIR/$rr_tag.time" || rr_e=0
        [ "${rr_e:-0}" -le "$rr_max_end" ] || rr_max_end="$rr_e"
    done
    log_info "$rr_phase round $rr_round: slowest client ended $((rr_max_end - rr_max_start)) ms after the last start (timeout per client ${VG_TIMEOUT}s)"
    if [ "$rr_max_start" -lt "$rr_min_end" ]; then
        test_result_record PASS "$rr_phase round $rr_round: clients overlapped (last start $rr_max_start ms < first end $rr_min_end ms)"
    else
        test_result_record FAIL "$rr_phase round $rr_round: clients did not overlap (last start $rr_max_start ms >= first end $rr_min_end ms)"
    fi

    # per client: own defect reported, no other client's defect in its log
    for rr_tag in $rr_tags; do
        rr_mode=${rr_tag#*_c*_}
        VG_NORM="$VG_DIR/$rr_tag.norm.log"
        VG_OUT="$VG_DIR/$rr_tag.out.log"
        vg_expect "$rr_mode"
        if ! grep -q "WORKLOAD-DONE mode=$rr_mode" "$VG_OUT"; then
            vg_dump "$rr_tag"
            test_result_record FAIL "$rr_tag: workload did not complete (output: $(vg_out_excerpt))"
            continue
        fi
        if ! vg_block_match "$VG_NORM" "$VG_PATS"; then
            vg_dump "$rr_tag"
            test_result_record FAIL "$rr_tag: own defect not reported, expected $(printf '%s' "$VG_PATS" | sed 's/@@/ + /g')"
            continue
        fi
        rr_foreign=""
        for rr_other in $rr_modes; do
            [ "$rr_other" = "$rr_mode" ] && continue
            vg_expect "$rr_other"
            if vg_block_match "$VG_NORM" "$VG_PATS"; then
                rr_foreign="$rr_foreign $rr_other"
            fi
        done
        if [ -n "$rr_foreign" ]; then
            vg_dump "$rr_tag"
            test_result_record FAIL "$rr_tag: report contains the defect of other client(s):$rr_foreign"
        else
            test_result_record PASS "$rr_tag: own defect reported, no foreign defect in its log"
        fi
    done
}

round=1
while [ "$round" -le "$VG_ROUNDS" ]; do
    run_round idle "$round"
    start_load
    log_info "background load: $VG_LOAD_WORKERS busy-loop worker(s)"
    run_round load "$round"
    stop_load
    round=$((round + 1))
done

LEFT=$(vg_leftover_procs)
if [ "$LEFT" -gt 0 ]; then
    test_result_record FAIL "$LEFT valgrind or workload process(es) still running after all clients were waited for"
else
    test_result_record PASS "no valgrind or workload process left behind"
fi
test_result_finish
