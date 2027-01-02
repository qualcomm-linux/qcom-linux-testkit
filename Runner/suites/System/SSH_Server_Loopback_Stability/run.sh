#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="SSH_Server_Loopback_Stability"
LAVA_CASE_ID="SSH_Server_Loopback_Stability"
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
ITERATIONS="${ITERATIONS:-20}"
DURATION="${DURATION:-0}"

usage() {
    cat <<USAGE
Usage: $0 [--require-sshd true|false] [--port PORT] [--timeout SECONDS] [--iterations V] [--duration V]
  --require-sshd  FAIL instead of SKIP when sshd is not installed (default: $REQUIRE_SSHD)
  --port          sshd TCP port (default: from sshd -T, else 22)
  --timeout       bound in seconds of every ssh/scp command (default: $SSHLB_TIMEOUT)
  --iterations    login and transfer cycles (ignored when --duration is set) (default: $ITERATIONS)
  --duration      seconds of sustained operation, 0 uses --iterations (default: $DURATION)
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
                --iterations) ITERATIONS="$2" ;;
                --duration) DURATION="$2" ;;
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
if ! sshlb_uint "$ITERATIONS" || ! sshlb_uint "$DURATION"; then
    test_result_finish FAIL "invalid --iterations '$ITERATIONS' or --duration '$DURATION', expected unsigned integers without a leading zero"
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
fd_count() {
    set -- /proc/$$/fd/*
    echo $#
}
if [ -n "$SCP_BIN" ]; then
    sshlb_scp_probe
fi
sleep 1
BASE_SSHD=$(sshlb_sshd_count)
BASE_FD=$(fd_count)
BASE_MEM=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)
log_info "baseline: sshd processes=$BASE_SSHD suite fds=$BASE_FD MemAvailable=${BASE_MEM} kB scp=${SCP_BIN:-none}"
START=$(get_monotonic_seconds)
it=0
fails=0
log_info "iter  login_rc  token  scp  sha  elapsed_ms"
while :; do
    it=$((it + 1))
    if [ "$DURATION" -gt 0 ]; then
        [ $(($(get_monotonic_seconds) - START)) -lt "$DURATION" ] || break
    else
        [ "$it" -le "$ITERATIONS" ] || break
    fi
    it_start=$(get_monotonic_ms)
    tok="TOKEN-$$-$it"
    sshlb_exec "$T/it.out" 127.0.0.1 "echo $tok"
    l_rc=$?
    l_ok=bad
    [ "$(cat "$T/it.out")" = "$tok" ] && l_ok=ok
    s_rc=skip
    s_ok=skip
    if [ -n "$SCP_BIN" ]; then
        it_sum=$(sshlb_make_file "$T/it.src" 64)
        sshlb_scp "$T/it.src" "$SSHLB_USER@127.0.0.1:$R/it.rem" >"$T/it.scp" 2>&1 &&
            sshlb_scp "$SSHLB_USER@127.0.0.1:$R/it.rem" "$T/it.back" >>"$T/it.scp" 2>&1
        s_rc=$?
        s_ok=bad
        [ "$(sha256sum "$T/it.back" 2>/dev/null | awk '{ print $1 }')" = "$it_sum" ] && s_ok=ok
        rm -f "$T/it.back" "$R/it.rem"
    fi
    log_info "$it  $l_rc  $l_ok  $s_rc  $s_ok  $(($(get_monotonic_ms) - it_start))"
    if [ "$l_rc" -ne 0 ] || [ "$l_ok" != ok ] || { [ "$s_rc" != skip ] && { [ "$s_rc" != 0 ] || [ "$s_ok" != ok ]; }; }; then
        sshlb_show "iteration $it ssh stderr" "$T/it.out.err" 6
        sshlb_show "iteration $it scp" "$T/it.scp" 6
        test_result_record FAIL "iteration $it failed: ssh rc=$l_rc token=$l_ok scp rc=$s_rc sha256=$s_ok"
        fails=1
        break
    fi
done
DONE=$((it - 1))
if [ "$fails" -eq 0 ]; then
    done_it=$DONE
    test_result_record PASS "$done_it iteration(s) of login plus scp round trip succeeded"
    if [ "$done_it" -eq 0 ]; then
        test_result_record FAIL "no iteration ran, check --iterations and --duration"
    fi
fi
sshlb_sshd_drain "sshd drain" "$BASE_SSHD" ""
END_FD=$(fd_count)
END_MEM=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)
log_info "after: suite fds=$END_FD (baseline $BASE_FD) MemAvailable=${END_MEM} kB (baseline ${BASE_MEM}, informational)"
if [ "$END_FD" -gt "$BASE_FD" ]; then
    test_result_record FAIL "suite file descriptors grew from $BASE_FD to $END_FD"
else
    test_result_record PASS "suite file descriptors did not grow ($BASE_FD to $END_FD)"
fi
if sshlb_port_listening "$SSHLB_PORT"; then
    test_result_record PASS "port $SSHLB_PORT still listening"
else
    test_result_record FAIL "port $SSHLB_PORT stopped listening during the run"
fi
sshlb_kernel_check "ssh stability"
test_result_finish
