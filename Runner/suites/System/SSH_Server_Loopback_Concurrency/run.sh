#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="SSH_Server_Loopback_Concurrency"
LAVA_CASE_ID="SSH_Server_Loopback_Concurrency"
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
CLIENTS="${CLIENTS:-auto}"
HOLD_SECONDS="${HOLD_SECONDS:-3}"
MIXED_LOAD="${MIXED_LOAD:-true}"

usage() {
    cat <<USAGE
Usage: $0 [--require-sshd true|false] [--port PORT] [--timeout SECONDS] [--clients V] [--hold V] [--load V]
  --require-sshd  FAIL instead of SKIP when sshd is not installed (default: $REQUIRE_SSHD)
  --port          sshd TCP port (default: from sshd -T, else 22)
  --timeout       bound in seconds of every ssh/scp command (default: $SSHLB_TIMEOUT)
  --clients       overlapping clients (at least 2), or auto = the detected sshd session
                  capacity minus 2 (systemd MaxConnections for an Accept=yes socket, else
                  sshd -T MaxStartups start), at most 32; an explicit value is capped the
                  same way (default: $CLIENTS)
  --hold          seconds every session stays open (default: $HOLD_SECONDS)
  --load          repeat the run under CPU background load (default: $MIXED_LOAD)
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
                --clients) CLIENTS="$2" ;;
                --hold) HOLD_SECONDS="$2" ;;
                --load) MIXED_LOAD="$2" ;;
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
# A signal during a round stops the round's workers first: each one cancels
# its bounded ssh or scp client on TERM (see worker), so no client outlives
# the suite and the temporary user can be removed.
suite_cleanup() {
    for lp in $LOAD_PIDS; do
        kill "$lp" 2>/dev/null
    done
    for wp in $rr_pids; do
        kill "$wp" 2>/dev/null
    done
    for wp in $rr_pids; do
        wait "$wp" 2>/dev/null
    done
    rr_pids=""
    sshlb_cleanup
}
trap 'test_result_finish FAIL "$TESTNAME interrupted by a signal"' HUP INT TERM

REQUIRE=$(sshlb_bool "$REQUIRE_SSHD")
if ! sshlb_pos_int "$SSHLB_TIMEOUT"; then
    test_result_finish FAIL "invalid --timeout '$SSHLB_TIMEOUT', expected a positive integer without a leading zero"
fi
if [ "$CLIENTS" = auto ] || [ -z "$CLIENTS" ]; then
    CLIENTS=auto
elif ! sshlb_pos_int "$CLIENTS" || [ "$CLIENTS" -lt 2 ]; then
    test_result_finish FAIL "invalid --clients '$CLIENTS', expected auto or an integer of at least 2 without a leading zero (one client exercises no concurrency)"
fi
if ! sshlb_pos_int "$HOLD_SECONDS"; then
    test_result_finish FAIL "invalid --hold '$HOLD_SECONDS', expected a positive integer without a leading zero"
fi
# Each session logs in, holds and exits inside one --timeout bound; keep 10 s
# for the login so a long hold cannot turn every session into a timeout.
if [ $((HOLD_SECONDS + 10)) -gt "$SSHLB_TIMEOUT" ]; then
    test_result_finish FAIL "--hold $HOLD_SECONDS leaves less than 10 s for the login inside --timeout $SSHLB_TIMEOUT; raise --timeout or lower --hold"
fi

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
LOAD_PIDS=""
rr_pids=""
GLOBAL_LOST=0
sshlb_global_ip
# Capacity: derived from how sshd serves the port (see sshlb_session_capacity),
# at most CAP_BOUND sessions: a generic safety bound so a large configured
# limit does not start hundreds of background clients on a small board.
CAP_BOUND=32
sshlb_session_capacity "$CAP_BOUND"
CAP=$SSHLB_CAP
log_info "session capacity: $CAP ($SSHLB_CAP_SRC)"
if [ "$CAP" -lt 2 ]; then
    test_result_finish SKIP "the sshd connection policy leaves room for fewer than 2 overlapping sessions ($SSHLB_CAP_SRC), concurrency cannot be exercised"
fi
if [ "$CLIENTS" = auto ]; then
    CLIENTS=$CAP
    log_info "clients: auto -> $CLIENTS (detected capacity)"
elif [ "$CLIENTS" -gt "$CAP" ]; then
    log_info "clients: --clients $CLIENTS reduced to the detected capacity $CAP"
    CLIENTS=$CAP
else
    log_info "clients: $CLIENTS (set by --clients, capacity $CAP)"
fi
if [ -n "$SCP_BIN" ]; then
    sshlb_scp_probe
fi
NCPU=$(nproc 2>/dev/null || echo 1)
# let the sessions of the login check and scp probe close before the baseline
sleep 1
BASE_SSHD=$(sshlb_sshd_count)
log_info "clients=$CLIENTS hold=${HOLD_SECONDS}s cpus=$NCPU sshd processes before=$BASE_SSHD scp=${SCP_BIN:-none}"

worker() {
    trap 'bounded_timeout_cancel; exit 143' TERM
    w_i="$1"
    w_dir="$2"
    w_host="$3"
    w_tok="TOKEN-$$-$w_i"
    w_t0=$(get_monotonic_ms)
    sshlb_exec "$w_dir/w$w_i.out" "$w_host" "echo \$\$; sleep $HOLD_SECONDS; echo $w_tok"
    w_rc=$?
    printf '%s %s\n' "$w_t0" "$(get_monotonic_ms)" >"$w_dir/w$w_i.span"
    w_pid=$(sed -n 1p "$w_dir/w$w_i.out")
    w_got=$(sed -n 2p "$w_dir/w$w_i.out")
    w_sum="-"
    w_scp=skip
    if [ -n "$SCP_BIN" ]; then
        w_sum=$(sshlb_make_file "$w_dir/f$w_i" 256)
        sshlb_scp "$w_dir/f$w_i" "$SSHLB_USER@$w_host:$R/r$w_i" >"$w_dir/w$w_i.scp" 2>&1 &&
            sshlb_scp "$SSHLB_USER@$w_host:$R/r$w_i" "$w_dir/b$w_i" >>"$w_dir/w$w_i.scp" 2>&1
        w_scp=$?
        w_back=$(sha256sum "$w_dir/b$w_i" 2>/dev/null | awk '{ print $1 }')
        if [ "$w_scp" -eq 0 ] && [ "$w_back" != "$w_sum" ]; then
            w_scp=sum
        fi
    fi
    printf '%s %s %s %s %s\n' "$w_rc" "$w_pid" "$w_got" "$w_tok" "$w_scp" >"$w_dir/w$w_i.res"
}

run_round() {
    rr_label="$1"
    rr_dir="$T/$rr_label"
    mkdir -p "$rr_dir"
    rr_pids=""
    rr_start=$(get_monotonic_ms)
    rr_i=1
    while [ "$rr_i" -le "$CLIENTS" ]; do
        rr_host=127.0.0.1
        if [ -n "$SSHLB_GLOBAL_IP" ] && [ $((rr_i % 2)) -eq 0 ]; then
            rr_host="$SSHLB_GLOBAL_IP"
        fi
        worker "$rr_i" "$rr_dir" "$rr_host" &
        rr_pids="$rr_pids $!"
        rr_i=$((rr_i + 1))
    done
    sleep 1
    rr_peak=$(sshlb_sshd_count)
    for rr_p in $rr_pids; do
        wait "$rr_p"
    done
    rr_pids=""
    rr_ms=$(($(get_monotonic_ms) - rr_start))
    log_info "round $rr_label: $CLIENTS clients finished in ${rr_ms} ms, sshd processes mid-flight=$rr_peak"
    # The global-address clients depend on the interface that holds the
    # address, which another component owns. A lost address is a WARN; only
    # global-address failures that look like network loss (unreachable, timeout,
    # no route) are discarded. Token, checksum and pid failures still count.
    rr_lost=0
    if [ -n "$SSHLB_GLOBAL_IP" ] && ! sshlb_global_ip_present; then
        rr_lost=1
        GLOBAL_LOST=1
        sshlb_global_ip_lost_report "round $rr_label"
        log_warn "round $rr_label: global address $SSHLB_GLOBAL_IP on ${SSHLB_GLOBAL_IF:-its interface} disappeared during the round (not an sshd verdict)"
    fi
    rr_bad=0
    rr_seen=""
    rr_i=1
    while [ "$rr_i" -le "$CLIENTS" ]; do
        if [ -s "$rr_dir/w$rr_i.res" ]; then
            read -r f_rc f_pid f_got f_tok f_scp <"$rr_dir/w$rr_i.res"
        else
            f_rc=missing; f_pid=""; f_got=""; f_tok=""; f_scp=missing
        fi
        log_info "  client $rr_i rc=$f_rc remote_pid=$f_pid token=$f_got expected=$f_tok scp=$f_scp"
        rr_netloss=0
        if [ "$f_rc" != 0 ] || [ "$f_got" != "$f_tok" ] || { [ "$f_scp" != 0 ] && [ "$f_scp" != skip ]; }; then
            sshlb_show "client $rr_i stderr" "$rr_dir/w$rr_i.out.err" 4
            sshlb_show "client $rr_i scp" "$rr_dir/w$rr_i.scp" 4
            if [ "$rr_lost" -eq 1 ] && [ $((rr_i % 2)) -eq 0 ] && [ "$f_rc" != 0 ] &&
                cat "$rr_dir/w$rr_i.out.err" "$rr_dir/w$rr_i.scp" 2>/dev/null |
                grep -qiE 'unreachable|timed out|timeout|no route|network is down|connection refused|connection closed|broken pipe'; then
                rr_netloss=1
                log_info "  client $rr_i failed with a network-loss error on the lost global address, not counted as an sshd problem"
            else
                rr_bad=$((rr_bad + 1))
            fi
        fi
        if [ "$rr_netloss" -eq 0 ] && [ -n "$f_pid" ]; then
            case " $rr_seen " in
                *" $f_pid "*) rr_bad=$((rr_bad + 1)); log_info "  remote pid $f_pid reused between clients" ;;
            esac
            rr_seen="$rr_seen $f_pid"
        fi
        rr_i=$((rr_i + 1))
    done
    if [ "$rr_bad" -gt 0 ]; then
        test_result_record FAIL "round $rr_label: $rr_bad client problem(s) (rc, token, scp sha256 or pid isolation), see client lines above"
    else
        test_result_record PASS "round $rr_label: $CLIENTS clients got their own token, distinct remote pid and matching scp sha256"
    fi
    if [ "$CLIENTS" -ge 2 ] && [ "$rr_lost" -eq 1 ]; then
        log_info "round $rr_label: overlap not judged, the global-address sessions hung on the lost address"
    elif [ "$CLIENTS" -ge 2 ]; then
        # overlap is judged on the remote-command phase only (login + hold),
        # first start to last end, so the scp transfers that follow do not
        # count against it
        rr_min=""
        rr_max=""
        rr_i=1
        while [ "$rr_i" -le "$CLIENTS" ]; do
            if [ -s "$rr_dir/w$rr_i.span" ]; then
                read -r sp_a sp_b <"$rr_dir/w$rr_i.span"
                if [ -z "$rr_min" ] || [ "$sp_a" -lt "$rr_min" ]; then rr_min=$sp_a; fi
                if [ -z "$rr_max" ] || [ "$sp_b" -gt "$rr_max" ]; then rr_max=$sp_b; fi
            fi
            rr_i=$((rr_i + 1))
        done
        if [ -n "$rr_min" ]; then
            rr_ms=$((rr_max - rr_min))
        fi
        # a worker sees its ssh end at the next bounded-timeout poll, so the
        # last end is late by up to one poll interval; that is not judged
        rr_judged=$((rr_ms - RES_MS))
        [ "$rr_judged" -ge 0 ] || rr_judged=0
        log_info "round $rr_label: remote-command span ${rr_ms} ms, ${rr_judged} ms after the ${RES_MS} ms poll resolution (whole round incl. scp was logged above)"
        rr_serial=$((CLIENTS * HOLD_SECONDS * 1000))
        rr_limit=$((rr_serial * 3 / 4))
        if [ "$rr_judged" -lt "$rr_limit" ]; then
            test_result_record PASS "round $rr_label: remote-command span ${rr_judged} ms (measured ${rr_ms}, poll ${RES_MS} ms) is below 75% of the serial ${rr_serial} ms, sessions overlapped"
        else
            test_result_record FAIL "round $rr_label: remote-command span ${rr_judged} ms (measured ${rr_ms}, poll ${RES_MS} ms) is not below 75% of the serial ${rr_serial} ms, sessions did not overlap"
        fi
    fi
}

# run_with_bounded_timeout polls its child every second by default, which
# makes each worker see its session end up to 1 s late. Poll every 100 ms
# during the rounds (restored after them); a sleep without fractions keeps the
# 1 s poll. The overlap verdict discounts one poll interval.
POLL_SAVED=${BOUNDED_TIMEOUT_POLL_INTERVAL:-}
BOUNDED_TIMEOUT_POLL_INTERVAL=0.1
if sleep 0.1 2>/dev/null; then
    RES_MS=100
    log_info "timing resolution: ${RES_MS} ms (bounded-timeout poll interval $BOUNDED_TIMEOUT_POLL_INTERVAL s, monotonic clock)"
else
    RES_MS=1000
    log_warn "timing resolution: 1000 ms, sleep rejects fractions so the bounded-timeout poll stays at 1 s"
fi
run_round plain
if [ "$(sshlb_bool "$MIXED_LOAD")" -eq 1 ]; then
    n=0
    while [ "$n" -lt "$NCPU" ]; do
        ( while :; do :; done ) &
        LOAD_PIDS="$LOAD_PIDS $!"
        n=$((n + 1))
    done
    log_info "background load: $NCPU busy loops (pids$LOAD_PIDS)"
    run_round loaded
    for p in $LOAD_PIDS; do
        kill "$p" 2>/dev/null
        wait "$p" 2>/dev/null
    done
    LOAD_PIDS=""
fi
BOUNDED_TIMEOUT_POLL_INTERVAL=$POLL_SAVED

DRAIN_NOTE=""
if [ "$GLOBAL_LOST" -eq 1 ]; then
    DRAIN_NOTE="sessions to the lost global address $SSHLB_GLOBAL_IP may still be open (the lost address was reported as WARN)"
fi
sshlb_sshd_drain "sshd drain" "$BASE_SSHD" "$DRAIN_NOTE"
sshlb_kernel_check "ssh concurrency"
test_result_finish
