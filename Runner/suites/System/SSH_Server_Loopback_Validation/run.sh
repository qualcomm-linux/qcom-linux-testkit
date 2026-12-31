#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="SSH_Server_Loopback_Validation"
LAVA_CASE_ID="SSH_Server_Loopback_Validation"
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
REQUIRE_GLOBAL_IP="${REQUIRE_GLOBAL_IP:-false}"

usage() {
    cat <<USAGE
Usage: $0 [--require-sshd true|false] [--port PORT] [--timeout SECONDS] [--require-global-ip V]
  --require-sshd  FAIL instead of SKIP when sshd is not installed (default: $REQUIRE_SSHD)
  --port          sshd TCP port (default: from sshd -T, else 22)
  --timeout       bound in seconds of every ssh/scp command (default: $SSHLB_TIMEOUT)
  --require-global-ip FAIL when the device has no global IPv4 address served by sshd (default: $REQUIRE_GLOBAL_IP)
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
                --require-global-ip) REQUIRE_GLOBAL_IP="$2" ;;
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

log_info "target: $(uname -srm), suite $TESTNAME, build requirement: base"
# Seed a sane wall clock before the first step (the target can boot at 1970 or
# at the image build date), so the log stamps line up with the rest of the job.
if ! ensure_reasonable_clock; then
    log_warn "wall clock still looks invalid (date: $(date 2>/dev/null))"
fi
if wait_for_time_sync; then
    log_info "time sync: clock synchronized before the first step"
else
    log_info "time sync: not synchronized or no time source"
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
TOKEN="TOKEN-$$-$(get_monotonic_ms)"
LOCAL_KVER=$(uname -r)
sshlb_global_ip
if [ -z "$SSHLB_GLOBAL_IP" ] && [ "$(sshlb_bool "$REQUIRE_GLOBAL_IP")" -eq 1 ]; then
    test_result_record FAIL "REQUIRE_GLOBAL_IP is set but the device has no global IPv4 address served by sshd"
fi

check_login() {
    cl_host="$1"
    cl_out="$T/login.$cl_host"
    log_info "step: ssh $SSHLB_USER@$cl_host -p $SSHLB_PORT echo TOKEN; uname -r; id -un; SSH_CONNECTION"
    sshlb_exec "$cl_out" "$cl_host" "echo $TOKEN; uname -r; id -un; echo \$SSH_CONNECTION"
    cl_rc=$?
    log_info "ssh to $cl_host rc=$cl_rc"
    sshlb_show "stdout $cl_host" "$cl_out" 6
    sshlb_show "stderr $cl_host" "$cl_out.err" 6
    if [ "$cl_rc" -ne 0 ]; then
        test_result_record FAIL "ssh to $cl_host failed with rc=$cl_rc (124 is a timeout), see stderr lines above"
        return 0
    fi
    cl_tok=$(sed -n 1p "$cl_out")
    cl_ver=$(sed -n 2p "$cl_out")
    cl_usr=$(sed -n 3p "$cl_out")
    cl_conn=$(sed -n 4p "$cl_out")
    if [ "$cl_tok" != "$TOKEN" ]; then
        test_result_record FAIL "remote echo over $cl_host returned '$cl_tok', expected '$TOKEN'"
    elif [ "$cl_ver" != "$LOCAL_KVER" ]; then
        test_result_record FAIL "remote uname -r over $cl_host is '$cl_ver', local is '$LOCAL_KVER'"
    elif [ "$cl_usr" != "$SSHLB_USER" ]; then
        test_result_record FAIL "remote id -un over $cl_host is '$cl_usr', expected '$SSHLB_USER'"
    else
        test_result_record PASS "login and command over $cl_host: token and uname -r $cl_ver match, user $cl_usr"
    fi
    cl_srv=$(printf '%s\n' "$cl_conn" | awk '{ print $3 }')
    cl_sport=$(printf '%s\n' "$cl_conn" | awk '{ print $4 }')
    if [ "$cl_srv" = "$cl_host" ] && [ "$cl_sport" = "$SSHLB_PORT" ]; then
        test_result_record PASS "SSH_CONNECTION '$cl_conn' proves the session used $cl_host:$SSHLB_PORT"
    else
        test_result_record FAIL "SSH_CONNECTION '$cl_conn' does not name server $cl_host port $SSHLB_PORT"
    fi
}

check_login 127.0.0.1
if [ -n "$SSHLB_GLOBAL_IP" ]; then
    check_login "$SSHLB_GLOBAL_IP"
    if ! sshlb_global_ip_present; then
        sshlb_global_ip_lost_report "login over the global address"
        log_warn "global address $SSHLB_GLOBAL_IP on ${SSHLB_GLOBAL_IF:-its interface} disappeared during the login check (interface removed) (not an sshd verdict)"
    fi
fi

sshlb_step "remote exit status" 127.0.0.1 "exit 7"
sshlb_exec "$T/exit7.out" 127.0.0.1 "exit 7"
ex_rc=$?
log_info "remote 'exit 7' returned rc=$ex_rc"
if [ "$ex_rc" -eq 7 ]; then
    test_result_record PASS "remote exit status 7 propagated to the ssh client"
else
    sshlb_show "stderr" "$T/exit7.out.err" 6
    test_result_record FAIL "remote 'exit 7' returned rc=$ex_rc, expected 7"
fi

# The payload crosses the ssh channel: the remote shell streams a random file
# back and the client side checks size and sha256 of what it received.
big_exp=$(sshlb_make_file "$R/pipe.src" 512)
chmod 644 "$R/pipe.src" 2>/dev/null
sshlb_step "512 KiB stream" 127.0.0.1 "cat $R/pipe.src"
sshlb_exec "$T/big.out" 127.0.0.1 "cat $R/pipe.src"
big_rc=$?
big_sum=$(sha256sum "$T/big.out" 2>/dev/null | awk '{ print $1 }')
big_size=$(wc -c <"$T/big.out" 2>/dev/null | tr -d ' ')
log_info "streamed 512 KiB from the remote shell through the session rc=$big_rc bytes=${big_size:-0} sha256=$big_sum expected=$big_exp"
if [ "$big_rc" -eq 0 ] && [ -n "$big_exp" ] && [ "$big_size" = 524288 ] && [ "$big_sum" = "$big_exp" ]; then
    test_result_record PASS "512 KiB streamed over the ssh channel arrived intact (size and sha256 match)"
else
    sshlb_show "stderr" "$T/big.out.err" 6
    test_result_record FAIL "ssh channel stream check failed rc=$big_rc bytes=${big_size:-0} (expected 524288) sha256=$big_sum expected=$big_exp"
fi
rm -f "$R/pipe.src"
sshlb_kernel_check "ssh login validation"
test_result_finish
