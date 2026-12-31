#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="SSH_Server_Loopback_KPI"
LAVA_CASE_ID="SSH_Server_Loopback_KPI"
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
. "$TOOLS/lib_ssh_loopback.sh"

REQUIRE_SSHD="${REQUIRE_SSHD:-false}"
SSH_PORT="${SSH_PORT:-}"
SSHLB_TIMEOUT="${SSHLB_TIMEOUT:-30}"
SAMPLES="${SAMPLES:-10}"
WARMUP="${WARMUP:-2}"
SIZE_MB="${SIZE_MB:-8}"
MAX_LOGIN_MS="${MAX_LOGIN_MS:-0}"
MIN_MBPS="${MIN_MBPS:-0}"

usage() {
    cat <<USAGE
Usage: $0 [--require-sshd true|false] [--port PORT] [--timeout SECONDS] [--samples V] [--warmup V] [--size-mb V] [--max-login-ms V] [--min-mbps V]
  --require-sshd  FAIL instead of SKIP when sshd is not installed (default: $REQUIRE_SSHD)
  --port          sshd TCP port (default: from sshd -T, else 22)
  --timeout       bound in seconds of every ssh/scp command (default: $SSHLB_TIMEOUT)
  --samples       measured samples (default: $SAMPLES)
  --warmup        discarded warm-up runs (default: $WARMUP)
  --size-mb       MiB per scp transfer (default: $SIZE_MB)
  --max-login-ms  optional goal: median login latency ceiling in ms, 0 disables (default: $MAX_LOGIN_MS)
  --min-mbps      optional goal: median scp MB/s floor, 0 disables (default: $MIN_MBPS)
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --*)
            if [ $# -lt 2 ]; then
                sshlb_bad_option "missing value for $1"
            fi
            case "$1" in
                --require-sshd) REQUIRE_SSHD="$2" ;;
                --port) SSH_PORT="$2" ;;
                --timeout) SSHLB_TIMEOUT="$2" ;;
                --samples) SAMPLES="$2" ;;
                --warmup) WARMUP="$2" ;;
                --size-mb) SIZE_MB="$2" ;;
                --max-login-ms) MAX_LOGIN_MS="$2" ;;
                --min-mbps) MIN_MBPS="$2" ;;
                *) sshlb_bad_option "unknown option: $1" ;;
            esac
            shift 2
            ;;
        *) sshlb_bad_option "unknown option: $1" ;;
    esac
done

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
# shellcheck disable=SC2034
TEST_RESULT_CLEANUP=suite_cleanup
suite_cleanup() {
    sshlb_cleanup
}
trap 'test_result_finish FAIL "$TESTNAME interrupted by a signal"' HUP INT TERM

REQUIRE=$(sshlb_bool "$REQUIRE_SSHD")
if ! sshlb_pos_int "$SSHLB_TIMEOUT"; then
    test_result_finish FAIL "invalid --timeout '$SSHLB_TIMEOUT', expected a positive integer without a leading zero"
fi
if ! sshlb_pos_int "$SAMPLES" || ! sshlb_uint "$WARMUP" || ! sshlb_pos_int "$SIZE_MB" || ! sshlb_uint "$MAX_LOGIN_MS"; then
    test_result_finish FAIL "invalid --samples '$SAMPLES', --warmup '$WARMUP', --size-mb '$SIZE_MB' or --max-login-ms '$MAX_LOGIN_MS', expected integers without a leading zero (samples and size-mb at least 1)"
fi

case "$MIN_MBPS" in
    ''|*[!0-9.]*|*.*.*|.) test_result_finish FAIL "invalid --min-mbps '$MIN_MBPS', expected a non-negative decimal" ;;
esac

log_info "target: $(uname -srm), suite $TESTNAME, build requirement: base"
# Durations below use the monotonic clock; seed a sane wall clock and let a
# pending NTP step land before the first measurement so it cannot hit mid-round.
if ! ensure_reasonable_clock; then
    log_warn "wall clock still looks invalid (date: $(date 2>/dev/null)), durations stay monotonic"
fi
if wait_for_time_sync; then
    log_info "time sync: clock synchronized before the first measurement"
else
    log_info "time sync: not synchronized or no time source, durations stay monotonic"
fi
sshlb_detect_server "$REQUIRE"
# shellcheck disable=SC2153
if ! sshlb_port_listening "$SSHLB_PORT"; then
    test_result_finish FAIL "sshd is installed ($SSHD_BIN) but nothing listens on TCP port $SSHLB_PORT"
fi
sshlb_detect_client
sshlb_setup_auth
T="$SSHLB_TMP"
R="$SSHLB_RTMP"
log_info "auth user: $SSHLB_USER, port $SSHLB_PORT, ssh timeout ${SSHLB_TIMEOUT}s"
if [ -z "$SCP_BIN" ]; then
    test_result_finish SKIP "scp is not installed, throughput cannot be measured"
fi
sshlb_scp_probe
OUTD="$SCRIPT_DIR/results/$TESTNAME"
rm -rf "$OUTD"
mkdir -p "$OUTD"
CSV="$OUTD/kpi.csv"
echo "sample,login_ms,up_mbps,down_mbps" >"$CSV"
SUM=$(sshlb_make_file "$T/kpi.src" $((SIZE_MB * 1024)))
log_info "workload: ssh echo login and ${SIZE_MB} MiB scp over 127.0.0.1, base build, warmup=$WARMUP samples=$SAMPLES, sha256 $SUM"

mbps() {
    # decimal MB/s: the payload is SIZE_MB MiB (SIZE_MB * 1048576 bytes)
    awk -v mib="$SIZE_MB" -v ms="$1" 'BEGIN { if (ms < 1) ms = 1; printf "%.2f", mib * 1048576 / (ms * 1000) }'
}
stats() {
    # stats <column>: print "median min max" of a CSV column of numbers
    tail -n +2 "$CSV" | awk -F, -v c="$1" '{ print $c }' | sort -n | awk '{ v[NR] = $1 } END { if (NR == 0) { print "0 0 0"; exit } m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2; printf "%.2f %.2f %.2f\n", m, v[1], v[NR] }'
}

# Resolution: run_with_bounded_timeout polls its child every second by default,
# which rounds every sample up to a whole second. Poll every 10 ms during the
# timed calls (restored after the loop); a sleep without fractions (BusyBox
# without FEATURE_FLOAT_SLEEP) keeps the 1 s poll, reported as the resolution.
KPI_POLL_SAVED=${BOUNDED_TIMEOUT_POLL_INTERVAL:-}
BOUNDED_TIMEOUT_POLL_INTERVAL=0.01
if sleep 0.01 2>/dev/null; then
    RES_MS=10
    log_info "timing resolution: ${RES_MS} ms (bounded-timeout poll interval $BOUNDED_TIMEOUT_POLL_INTERVAL s, monotonic clock)"
else
    RES_MS=1000
    log_warn "timing resolution: 1000 ms, sleep rejects fractions so the bounded-timeout poll stays at 1 s; samples are rounded up to whole seconds"
fi
if [ "$MAX_LOGIN_MS" -eq 0 ] && ! awk -v g="$MIN_MBPS" 'BEGIN { exit !(g > 0) }'; then
    log_info "goals: none set (--max-login-ms 0, --min-mbps 0), the KPI is report only and not judged against a target"
fi

i=0
total=$((WARMUP + SAMPLES))
bad=0
while [ "$i" -lt "$total" ]; do
    i=$((i + 1))
    t0=$(get_monotonic_ms)
    sshlb_exec "$T/k.out" 127.0.0.1 "echo ok"
    k_rc=$?
    login_ms=$(($(get_monotonic_ms) - t0))
    t0=$(get_monotonic_ms)
    sshlb_scp "$T/kpi.src" "$SSHLB_USER@127.0.0.1:$R/kpi.rem" >"$T/k.scp" 2>&1
    u_rc=$?
    up_ms=$(($(get_monotonic_ms) - t0))
    t0=$(get_monotonic_ms)
    sshlb_scp "$SSHLB_USER@127.0.0.1:$R/kpi.rem" "$T/kpi.back" >>"$T/k.scp" 2>&1
    d_rc=$?
    down_ms=$(($(get_monotonic_ms) - t0))
    back_sum=$(sha256sum "$T/kpi.back" 2>/dev/null | awk '{ print $1 }')
    rm -f "$T/kpi.back" "$R/kpi.rem"
    if [ "$k_rc" -ne 0 ] || [ "$(cat "$T/k.out")" != ok ] || [ "$u_rc" -ne 0 ] || [ "$d_rc" -ne 0 ] || [ "$back_sum" != "$SUM" ]; then
        sshlb_show "sample $i ssh stderr" "$T/k.out.err" 5
        sshlb_show "sample $i scp" "$T/k.scp" 5
        test_result_record FAIL "sample $i invalid: ssh rc=$k_rc scp up rc=$u_rc down rc=$d_rc sha256 '$back_sum' expected '$SUM'"
        bad=1
        break
    fi
    up=$(mbps "$up_ms")
    down=$(mbps "$down_ms")
    if [ "$i" -le "$WARMUP" ]; then
        log_info "warmup $i: login=${login_ms} ms up=${up} MB/s down=${down} MB/s (discarded)"
    else
        log_info "sample $((i - WARMUP)): login=${login_ms} ms up=${up} MB/s down=${down} MB/s"
        echo "$((i - WARMUP)),$login_ms,$up,$down" >>"$CSV"
    fi
done
BOUNDED_TIMEOUT_POLL_INTERVAL=$KPI_POLL_SAVED
if [ "$bad" -eq 0 ]; then
    l_st=$(stats 2)
    u_st=$(stats 3)
    d_st=$(stats 4)
    l_med=$(echo "$l_st" | awk '{ print $1 }'); l_min=$(echo "$l_st" | awk '{ print $2 }'); l_max=$(echo "$l_st" | awk '{ print $3 }')
    u_med=$(echo "$u_st" | awk '{ print $1 }'); u_min=$(echo "$u_st" | awk '{ print $2 }'); u_max=$(echo "$u_st" | awk '{ print $3 }')
    d_med=$(echo "$d_st" | awk '{ print $1 }'); d_min=$(echo "$d_st" | awk '{ print $2 }'); d_max=$(echo "$d_st" | awk '{ print $3 }')
    log_info "KPI table (build: base, workload: ${SIZE_MB} MiB scp and ssh echo over 127.0.0.1, resolution ${RES_MS} ms)"
    log_info "metric            unit   median    min       max"
    log_info "login_latency     ms     $l_med  $l_min  $l_max"
    log_info "scp_upload        MB/s   $u_med  $u_min  $u_max"
    log_info "scp_download      MB/s   $d_med  $d_min  $d_max"
    cp "$CSV" "$SCRIPT_DIR/${TESTNAME}.csv" 2>/dev/null
    if [ "$MAX_LOGIN_MS" -eq 0 ] && ! awk -v g="$MIN_MBPS" 'BEGIN { exit !(g > 0) }'; then
        kpi_judged="report only, no goal set"
    else
        kpi_judged="goals checked below"
    fi
    test_result_record PASS "measured $SAMPLES verified sample(s) at ${RES_MS} ms resolution: login median ${l_med} ms, upload median ${u_med} MB/s, download median ${d_med} MB/s ($kpi_judged)"
    if [ "$MAX_LOGIN_MS" -gt 0 ]; then
        if awk -v v="$l_med" -v g="$MAX_LOGIN_MS" 'BEGIN { exit !(v <= g) }'; then
            test_result_record PASS "median login ${l_med} ms is within the goal ${MAX_LOGIN_MS} ms"
        else
            test_result_record FAIL "median login ${l_med} ms exceeds the goal ${MAX_LOGIN_MS} ms"
        fi
    fi
    if awk -v g="$MIN_MBPS" 'BEGIN { exit !(g > 0) }'; then
        for dir_v in "upload:$u_med" "download:$d_med"; do
            dv_n=${dir_v%%:*}
            dv_v=${dir_v#*:}
            if awk -v v="$dv_v" -v g="$MIN_MBPS" 'BEGIN { exit !(v >= g) }'; then
                test_result_record PASS "median scp $dv_n ${dv_v} MB/s meets the goal ${MIN_MBPS} MB/s"
            else
                test_result_record FAIL "median scp $dv_n ${dv_v} MB/s is below the goal ${MIN_MBPS} MB/s"
            fi
        done
    fi
fi
test_result_finish
