#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="SSH_Server_Loopback_Auth_Negative_Validation"
LAVA_CASE_ID="SSH_Server_Loopback_Auth_Negative_Validation"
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

usage() {
    cat <<USAGE
Usage: $0 [--require-sshd true|false] [--port PORT] [--timeout SECONDS]
  --require-sshd  FAIL instead of SKIP when sshd is not installed (default: $REQUIRE_SSHD)
  --port          sshd TCP port (default: from sshd -T, else 22)
  --timeout       bound in seconds of every ssh/scp command (default: $SSHLB_TIMEOUT)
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
log_info "auth user: $SSHLB_USER, port $SSHLB_PORT, ssh timeout ${SSHLB_TIMEOUT}s"
expect_denied() {
    ed_label="$1"
    ed_rc="$2"
    ed_err="$3"
    log_info "$ed_label: rc=$ed_rc"
    sshlb_show "$ed_label stderr" "$ed_err" 4
    if [ "$ed_rc" -eq 255 ] && grep -qi 'permission denied' "$ed_err"; then
        test_result_record PASS "$ed_label rejected with Permission denied"
    else
        test_result_record FAIL "$ed_label expected rc=255 and Permission denied, got rc=$ed_rc"
    fi
}

# 1. a valid key that is not in authorized_keys
log_info "second key: $KEYGEN_BIN -q -t ed25519 -N '' -C $SSHLB_COMMENT-other -f $T/other"
"$KEYGEN_BIN" -q -t ed25519 -N '' -C "$SSHLB_COMMENT-other" -f "$T/other" >"$T/keygen-other.out" 2>&1
kg_rc=$?
if [ "$kg_rc" -ne 0 ] || [ ! -s "$T/other" ]; then
    sshlb_show "ssh-keygen" "$T/keygen-other.out" 5
    test_result_finish FAIL "ssh-keygen could not create the unauthorized test key (rc=$kg_rc), see the ssh-keygen lines"
fi
GOOD_KEY="$SSHLB_KEY"
SSHLB_KEY="$T/other"
sshlb_step "unauthorized key" 127.0.0.1 echo should-not-run
sshlb_exec "$T/o1" 127.0.0.1 echo should-not-run
rc1=$?
SSHLB_KEY="$GOOD_KEY"
expect_denied "unauthorized key" "$rc1" "$T/o1.err"
if [ -s "$T/o1" ]; then
    test_result_record FAIL "command output reached the client with an unauthorized key: $(cat "$T/o1")"
fi

# 2. unknown user with the good key
REAL_USER="$SSHLB_USER"
SSHLB_USER="nosuchuser-$$"
sshlb_step "unknown user" 127.0.0.1 echo should-not-run
sshlb_exec "$T/o2" 127.0.0.1 echo should-not-run
rc2=$?
SSHLB_USER="$REAL_USER"
expect_denied "unknown user $$" "$rc2" "$T/o2.err"

# 3. closed port
CP=40000
while sshlb_port_listening "$CP"; do
    CP=$((CP + 1))
done
REAL_PORT="$SSHLB_PORT"
SSHLB_PORT="$CP"
sshlb_step "closed port" 127.0.0.1 echo should-not-run
sshlb_exec "$T/o3" 127.0.0.1 echo should-not-run
rc3=$?
SSHLB_PORT="$REAL_PORT"
log_info "closed port $CP: rc=$rc3"
sshlb_show "closed port stderr" "$T/o3.err" 4
if [ "$rc3" -eq 255 ] && grep -qi 'refused' "$T/o3.err"; then
    test_result_record PASS "connection to closed port $CP refused"
else
    test_result_record FAIL "closed port $CP expected rc=255 and Connection refused, got rc=$rc3"
fi

# 4. revocation and restore
log_info "step revoked key: save $SSHLB_AK_FILE to $T/ak.saved, then rewrite it without the line with comment $SSHLB_COMMENT"
if ! cp "$SSHLB_AK_FILE" "$T/ak.saved" || [ ! -s "$T/ak.saved" ]; then
    test_result_finish FAIL "revocation step: could not save $SSHLB_AK_FILE to $T/ak.saved"
fi
grep -v -F -- "$SSHLB_COMMENT" "$T/ak.saved" >"$T/ak.rev"
if [ $? -gt 1 ]; then
    test_result_finish FAIL "revocation step: grep could not filter $T/ak.saved"
fi
if ! cat "$T/ak.rev" >"$SSHLB_AK_FILE"; then
    cat "$T/ak.saved" >"$SSHLB_AK_FILE"
    test_result_finish FAIL "revocation step: could not rewrite $SSHLB_AK_FILE without the ephemeral key line"
fi
sshlb_step "revoked key" 127.0.0.1 echo should-not-run
sshlb_exec "$T/o4" 127.0.0.1 echo should-not-run
rc4=$?
log_info "step restore key: write $T/ak.saved back to $SSHLB_AK_FILE"
if ! cat "$T/ak.saved" >"$SSHLB_AK_FILE"; then
    test_result_finish FAIL "revocation step: could not restore $SSHLB_AK_FILE from $T/ak.saved"
fi
expect_denied "revoked key" "$rc4" "$T/o4.err"
# OpenSSH >= 9.8 PerSourcePenalties may briefly refuse 127.0.0.1 after the
# three authentication failures above: retry for a bounded ~25 s.
r_try=0
while :; do
    sshlb_step "restored key" 127.0.0.1 echo restored
    sshlb_exec "$T/o5" 127.0.0.1 echo restored
    rc5=$?
    [ "$rc5" -ne 0 ] || break
    r_try=$((r_try + 1))
    [ "$r_try" -lt 9 ] || break
    log_info "restored key: attempt $r_try rc=$rc5, retrying in 3 s (PerSourcePenalties window)"
    sleep 3
done
log_info "restored key: rc=$rc5 out=$(cat "$T/o5")"
if [ "$rc5" -eq 0 ] && [ "$(cat "$T/o5")" = restored ]; then
    test_result_record PASS "login works again after the authorized_keys line is restored"
else
    sshlb_show "stderr" "$T/o5.err" 4
    log_info "sshd persourcepenalties: $(sshlb_cfg persourcepenalties 2>/dev/null) after $r_try retries"
    test_result_record FAIL "login after restoring authorized_keys failed rc=$rc5"
fi
sshlb_kernel_check "ssh negative validation"
test_result_finish
