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
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastcv.sh"
TESTNAME="FastCV_Simple_Deinterleave_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

BINARY=""
CLIENTS=auto
CLIENTS_SRC="cli"
DURATION=10
TIMEOUT=60
CLIENT_PIDS=""
RESULT_DIR="$SCRIPT_DIR/results/$TESTNAME/run-$(date '+%Y%m%d-%H%M%S')-$$"
KERNEL_REGEX="fastrpc|adsprpc|cdsprpc"

# usage
# Print the CLI options. Output: help text on stdout. Returns: 0.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --binary PATH        fastcv_simple_test64 to run, default: PATH lookup" \
        "  --clients N|auto     concurrent client processes, 2 to 32, default: auto (one per online CPU, at least 2, at most 32)" \
        "  --duration SECONDS   window in which every client runs the utility back to back, default: 10" \
        "  --timeout SECONDS    bound of each run, default: 60" \
        "  -h, --help"
}

# parse_args ARG...
# Parse the CLI into the suite globals. Returns: 0, or 2 for invalid input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --binary|--clients|--duration|--timeout)
                [ "$#" -ge 2 ] || { log_error "Missing value for $1"; return 2; }
                case "$1" in
                    --binary) BINARY="$2" ;;
                    --clients) CLIENTS="$2" ;;
                    --duration) DURATION="$2" ;;
                    --timeout) TIMEOUT="$2" ;;
                esac
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                log_error "Unknown argument: $1"
                return 2
                ;;
        esac
    done
}

# stop_clients
# Cleanup callback: stop client loops this run started and still running.
# Returns: 0.
stop_clients() {
    for pid in $CLIENT_PIDS; do
        kill "$pid" 2>/dev/null || true
    done
    return 0
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
if ! parse_args "$@"; then
    usage >&2
    test_result_finish FAIL "$TESTNAME FAIL: invalid command line, see the usage above"
fi
# auto: one client per online CPU, so every core runs the utility at once,
# bounded to the 2..32 range the checks below accept.
if [ "$CLIENTS" = "auto" ]; then
    fsd_cpus=$(online_cpu_count)
    CLIENTS=$fsd_cpus
    [ "$CLIENTS" -lt 2 ] && CLIENTS=2
    [ "$CLIENTS" -gt 32 ] && CLIENTS=32
    CLIENTS_SRC="auto from $fsd_cpus online CPUs"
fi
if ! is_unsigned_number "$CLIENTS" || [ "$CLIENTS" -lt 2 ] || [ "$CLIENTS" -gt 32 ] ||
   ! is_unsigned_number "$DURATION" || [ "$DURATION" -eq 0 ] ||
   ! is_unsigned_number "$TIMEOUT" || [ "$TIMEOUT" -eq 0 ]; then
    test_result_finish FAIL "$TESTNAME FAIL: --clients must be auto or 2 to 32, --duration and --timeout positive integers, clients=$CLIENTS duration=$DURATION timeout=$TIMEOUT"
fi
if ! mkdir -p "$RESULT_DIR"; then
    test_result_finish FAIL "$TESTNAME FAIL: cannot create evidence directory $RESULT_DIR"
fi

# Seed the clock before the first log line, so every result line carries a
# sane timestamp; durations stay monotonic because NTP can still step it.
ensure_reasonable_clock || log_warn "System clock is still unreasonable, durations stay monotonic"
wait_for_time_sync || log_info "Time sync not confirmed, durations stay monotonic"

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "[FASTCV-CONCURRENCY] policy clients=$CLIENTS ($CLIENTS_SRC) duration=${DURATION}s timeout=${TIMEOUT}s cpus=$(getconf _NPROCESSORS_ONLN 2>/dev/null || printf unknown) evidence=$RESULT_DIR"

fastcv_prepare_runtime_packages fastcv-runtime fastcv-utils
case $? in
    0|2)
        ;;
    *)
        test_result_finish FAIL "FastCV runtime package preparation failed, os=$(pkg_detect_os_id) sets=fastcv-runtime fastcv-utils"
        ;;
esac

fastcv_simple_select_binary "$BINARY" ""
case $? in
    0)
        ;;
    1)
        test_result_finish SKIP "$FASTCV_SIMPLE_REASON"
        ;;
    *)
        test_result_finish FAIL "$FASTCV_SIMPLE_REASON"
        ;;
esac

log_info "[FASTCV-KLOG] baseline kernel-log scan: source=dmesg modules=$KERNEL_REGEX, lines already present are not judged"
scan_dmesg_errors "$RESULT_DIR/kernel-before" "$KERNEL_REGEX" "" || true
procs_before=$(fastcv_simple_process_count)

trap 'stop_clients; test_result_finalize FAIL "$TESTNAME FAIL: interrupted"; exit 1' INT TERM
deadline_ms=$(( $(get_monotonic_ms) + DURATION * 1000 ))
client=1
while [ "$client" -le "$CLIENTS" ]; do
    (
        trap 'bounded_timeout_cancel >/dev/null 2>&1; exit 143' TERM
        fastcv_simple_client_loop "$RESULT_DIR/client-$client.records" "$deadline_ms" "$TIMEOUT" "$FASTCV_SIMPLE_BIN"
    ) &
    CLIENT_PIDS="$CLIENT_PIDS $!"
    client=$((client + 1))
done
log_info "[FASTCV-CONCURRENCY] started clients pids=${CLIENT_PIDS# } deadline_ms=$deadline_ms"
for pid in $CLIENT_PIDS; do
    wait "$pid" || true
done
CLIENT_PIDS=""
trap - INT TERM

# Per client: runs, failures, first start and last end of its runs.
runs_total=0
failures_total=0
first_failure=""
idle_clients=""
latest_start=""
earliest_end=""
client=1
while [ "$client" -le "$CLIENTS" ]; do
    records="$RESULT_DIR/client-$client.records"
    summary=$(awk '
        NR == 1 { first = $2 }
        { n++; last = $3; if ($5 != "pass") { f++; if (!bad) { bad = $1; brc = $4 } } }
        END { printf "%d %d %s %s %s %s\n", n, f, (n ? first : "-"), (n ? last : "-"), (bad ? bad : "-"), (bad ? brc : "-") }
    ' "$records")
    read -r c_runs c_failures c_first c_last c_bad c_bad_rc <<SUMMARY
${summary:-0 0 - - - -}
SUMMARY
    log_info "[FASTCV-CONCURRENCY] client=$client runs=$c_runs failures=$c_failures first_start_ms=$c_first last_end_ms=$c_last first_failed_run=$c_bad"
    if [ "$c_runs" -eq 0 ]; then
        idle_clients="${idle_clients:+$idle_clients }$client"
    else
        runs_total=$((runs_total + c_runs))
        failures_total=$((failures_total + c_failures))
        if [ "$c_failures" -gt 0 ] && [ -z "$first_failure" ]; then
            # Classify the first failed run again for its reason, the client
            # loop ran in a subshell. Its log name follows the client loop's
            # RECORDS.<run>.log contract, so a path with spaces is kept.
            c_bad_log="$records.$c_bad.log"
            fastcv_simple_classify_log "$c_bad_rc" "$c_bad_log" || true
            first_failure="client $client run $c_bad: $FASTCV_SIMPLE_REASON"
            log_file_with_label "FASTCV-OUTPUT-client$client" "$c_bad_log" 40
        fi
        if [ -z "$latest_start" ] || [ "$c_first" -gt "$latest_start" ]; then
            latest_start=$c_first
        fi
        if [ -z "$earliest_end" ] || [ "$c_last" -lt "$earliest_end" ]; then
            earliest_end=$c_last
        fi
    fi
    client=$((client + 1))
done

if [ -n "$idle_clients" ]; then
    test_result_record FAIL "Client(s) $idle_clients recorded no fastcv_simple_test64 run, see $RESULT_DIR"
fi
if [ "$failures_total" -gt 0 ]; then
    test_result_record FAIL "$failures_total of $runs_total concurrent fastcv_simple_test64 runs failed, first at $first_failure"
elif [ "$runs_total" -gt 0 ]; then
    test_result_record PASS "All $runs_total fastcv_simple_test64 runs of $CLIENTS concurrent clients reported matching deinterleave results"
fi

if [ -n "$latest_start" ]; then
    overlap_ms=$((earliest_end - latest_start))
    log_info "[FASTCV-CONCURRENCY] overlap latest_first_start_ms=$latest_start earliest_last_end_ms=$earliest_end overlap_ms=$overlap_ms"
    if [ "$overlap_ms" -le 0 ]; then
        test_result_record FAIL "The $CLIENTS clients never ran at the same time within the ${DURATION}s window (overlap_ms=$overlap_ms), a client was delayed or ended early"
    else
        test_result_record PASS "All $CLIENTS clients ran fastcv_simple_test64 concurrently for ${overlap_ms} ms"
    fi
fi

procs_after=$(fastcv_simple_process_count)
if [ "$procs_after" -gt "$procs_before" ]; then
    test_result_record FAIL "fastcv_simple_test64 processes left running after the clients ended, before=$procs_before after=$procs_after"
else
    test_result_record PASS "No fastcv_simple_test64 process was left running, before=$procs_before after=$procs_after"
fi

KERNEL_LOG_JOURNAL_FALLBACK=1
export KERNEL_LOG_JOURNAL_FALLBACK
kernel_log_record_new_errors "$RESULT_DIR/kernel-before" "$RESULT_DIR/kernel-after" \
    "$KERNEL_REGEX" "$RESULT_DIR/kernel-new-errors.log" "$CLIENTS concurrent fastcv_simple_test64 clients" || true

test_result_finish
