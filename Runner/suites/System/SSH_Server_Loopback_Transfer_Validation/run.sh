#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="SSH_Server_Loopback_Transfer_Validation"
LAVA_CASE_ID="SSH_Server_Loopback_Transfer_Validation"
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
SIZE_KIB="${SIZE_KIB:-1024}"
REQUIRE_GLOBAL_IP="${REQUIRE_GLOBAL_IP:-false}"

usage() {
    cat <<USAGE
Usage: $0 [--require-sshd true|false] [--port PORT] [--timeout SECONDS] [--size-kib V] [--require-global-ip V]
  --require-sshd  FAIL instead of SKIP when sshd is not installed (default: $REQUIRE_SSHD)
  --port          sshd TCP port (default: from sshd -T, else 22)
  --timeout       bound in seconds of every ssh/scp command (default: $SSHLB_TIMEOUT)
  --size-kib      size in KiB of the random payload (default: $SIZE_KIB)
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
                --size-kib) SIZE_KIB="$2" ;;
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
sshlb_global_ip
if [ -z "$SCP_BIN" ]; then
    test_result_finish SKIP "scp is not installed, install openssh-scp to run the transfer checks"
fi
sshlb_scp_probe
FSUM_ONE=$(printf 'x' | sha256sum | awk '{ print $1 }')
FSUM_ZERO=$(: | sha256sum | awk '{ print $1 }')

roundtrip() {
    rt_host="$1"
    rt_name="$2"
    rt_kib="$3"
    rt_loc="$T/up.$rt_name"
    rt_rem="$R/rem.$rt_name"
    rt_back="$T/back.$rt_name"
    case "$rt_kib" in
        0) : >"$rt_loc"; rt_sum="$FSUM_ZERO" ;;
        b1) printf 'x' >"$rt_loc"; rt_sum="$FSUM_ONE" ;;
        *) rt_sum=$(sshlb_make_file "$rt_loc" "$rt_kib") ;;
    esac
    log_info "step: scp $rt_name ($rt_kib KiB, sha256 $rt_sum) to $SSHLB_USER@$rt_host:$rt_rem"
    sshlb_scp "$rt_loc" "$SSHLB_USER@$rt_host:$rt_rem" >"$T/scp.out" 2>&1
    rt_rc=$?
    if [ "$rt_rc" -ne 0 ]; then
        sshlb_show "scp upload" "$T/scp.out" 8
        test_result_record FAIL "scp upload of $rt_name to $rt_host failed rc=$rt_rc (124 is a timeout)"
        return 0
    fi
    sshlb_step "remote sha256 of $rt_name" "$rt_host" "sha256sum $rt_rem"
    sshlb_exec "$T/rsum.out" "$rt_host" "sha256sum $rt_rem"
    rs_rc=$?
    rt_rs=$(awk '{ print $1 }' "$T/rsum.out")
    log_info "remote copy sha256=$rt_rs rc=$rs_rc"
    if [ "$rs_rc" -ne 0 ]; then
        sshlb_show "remote sha256sum stderr" "$T/rsum.out.err" 6
        test_result_record FAIL "remote sha256sum of $rt_name over $rt_host failed rc=$rs_rc (124 is a timeout)"
        return 0
    fi
    if [ "$rt_rs" != "$rt_sum" ]; then
        sshlb_show "remote sha256sum stderr" "$T/rsum.out.err" 6
        test_result_record FAIL "remote copy of $rt_name over $rt_host has sha256 '$rt_rs', sent '$rt_sum'"
        return 0
    fi
    sshlb_scp "$SSHLB_USER@$rt_host:$rt_rem" "$rt_back" >"$T/scp.out" 2>&1
    rt_rc=$?
    if [ "$rt_rc" -ne 0 ]; then
        sshlb_show "scp download" "$T/scp.out" 8
        test_result_record FAIL "scp download of $rt_name from $rt_host failed rc=$rt_rc"
        return 0
    fi
    rt_bs=$(sha256sum "$rt_back" | awk '{ print $1 }')
    log_info "returned copy sha256=$rt_bs"
    if [ "$rt_bs" = "$rt_sum" ]; then
        test_result_record PASS "scp $rt_name both ways over $rt_host, sha256 $rt_sum matches"
    else
        test_result_record FAIL "returned copy of $rt_name over $rt_host has sha256 '$rt_bs', original '$rt_sum'"
    fi
    rm -f "$rt_loc" "$rt_rem" "$rt_back"
}

if ! sshlb_pos_int "$SIZE_KIB"; then
    test_result_finish FAIL "invalid --size-kib '$SIZE_KIB', expected a positive integer without a leading zero"
fi
roundtrip 127.0.0.1 payload_lo "$SIZE_KIB"
roundtrip 127.0.0.1 empty_lo 0
roundtrip 127.0.0.1 onebyte_lo b1
if [ -n "$SSHLB_GLOBAL_IP" ]; then
    roundtrip "$SSHLB_GLOBAL_IP" payload_ip "$SIZE_KIB"
    if ! sshlb_global_ip_present; then
        sshlb_global_ip_lost_report "scp over the global address"
        log_warn "global address $SSHLB_GLOBAL_IP on ${SSHLB_GLOBAL_IF:-its interface} disappeared during the scp round trip (interface removed) (not an sshd verdict)"
    fi
elif [ "$(sshlb_bool "$REQUIRE_GLOBAL_IP")" -eq 1 ]; then
    test_result_record FAIL "REQUIRE_GLOBAL_IP is set but the device has no global IPv4 address served by sshd"
fi

SFTP_SRV=$(sshlb_find_sftp_server)
if [ -z "$SFTP_BIN" ] || [ -z "$SFTP_SRV" ]; then
    log_info "sftp not exercised: client=${SFTP_BIN:-none} sftp-server=${SFTP_SRV:-none}"
else
    sf_sum=$(sshlb_make_file "$T/sftp.src" "$SIZE_KIB")
    printf 'put %s %s\nget %s %s\n' "$T/sftp.src" "$R/sftp.rem" "$R/sftp.rem" "$T/sftp.back" >"$T/sftp.batch"
    log_info "step: sftp -b batch (put then get) sha256 $sf_sum, server $SFTP_SRV: timeout ${SSHLB_TIMEOUT}s: $SFTP_BIN -F /dev/null -b $T/sftp.batch -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o IdentitiesOnly=yes -o PasswordAuthentication=no -o ConnectTimeout=10 -i $SSHLB_KEY -P $SSHLB_PORT $SSHLB_USER@127.0.0.1 </dev/null"
    sed 's/^/[sftp.batch] /' "$T/sftp.batch"
    run_with_bounded_timeout "$SSHLB_TIMEOUT" "$SFTP_BIN" -F /dev/null -b "$T/sftp.batch" -o BatchMode=yes \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o IdentitiesOnly=yes \
        -o PasswordAuthentication=no -o ConnectTimeout=10 -i "$SSHLB_KEY" -P "$SSHLB_PORT" \
        "$SSHLB_USER@127.0.0.1" >"$T/sftp.out" 2>&1 </dev/null
    sf_rc=$?
    sshlb_show "sftp" "$T/sftp.out" 10
    sf_back=$(sha256sum "$T/sftp.back" 2>/dev/null | awk '{ print $1 }')
    sf_rem=$(sha256sum "$R/sftp.rem" 2>/dev/null | awk '{ print $1 }')
    log_info "sftp rc=$sf_rc remote sha256=$sf_rem returned sha256=$sf_back"
    if [ "$sf_rc" -eq 0 ] && [ "$sf_back" = "$sf_sum" ] && [ "$sf_rem" = "$sf_sum" ]; then
        test_result_record PASS "sftp put and get over 127.0.0.1, sha256 $sf_sum matches"
    else
        test_result_record FAIL "sftp put/get failed rc=$sf_rc remote='$sf_rem' returned='$sf_back' expected='$sf_sum'"
    fi
fi
sshlb_kernel_check "ssh transfer validation"
test_result_finish
