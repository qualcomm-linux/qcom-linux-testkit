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
. "$TOOLS/lib_video.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_sessions.sh"

TESTNAME="Video_V4L2_Max_Sessions_Functional_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
ROUNDS=2

# suite_cleanup
# Stop workers and remove the large generated media. Logs stay under results.
suite_cleanup() {
    vsess_kill_workers
    if [ -n "${VSESS_DIR:-}" ] && [ -d "$VSESS_DIR" ]; then
        rm -f "$VSESS_DIR"/*.yuv "$VSESS_DIR"/*.bit "$VSESS_DIR"/*.h264 "$VSESS_DIR"/*.hevc \
            "$VSESS_DIR"/*/*.yuv "$VSESS_DIR"/*/*.bit 2>/dev/null
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=suite_cleanup
trap 'test_result_finish FAIL "Video_V4L2_Max_Sessions_Functional_Validation interrupted"' HUP INT TERM

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Discover the combined encode and decode session limit and require a clean refusal beyond it.
EOF
    vsess_usage_common
    cat <<EOT
  --rounds <value>  Limit discovery rounds, every round must find the same limit
EOT
}

# parse_args <arguments>...
# Parse explicit values before accessing runtime evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$2" in
            --*)
                test_result_finish FAIL "Missing value for $1 before option=$2"
                ;;
        esac
        if vsess_set_option "$1" "$2"; then
            shift 2
            continue
        fi
        case "$1" in
            --rounds)
                ROUNDS="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"
vsess_validate_common
vsess_is_uint "$ROUNDS" 1 20 || test_result_finish FAIL "--rounds must be 1 to 20, got $ROUNDS"
vsess_bootstrap

baseline_fds=$(vsess_count_codec_fds)
log_info "Codec node descriptors open before the test: $baseline_fds"
first_limit=""
round=1
while [ "$round" -le "$ROUNDS" ]; do
    mark=$(kernel_log_mark) || test_result_finish SKIP "Session validation requires a readable kernel log"
    log_info "Round $round of $ROUNDS: opening mixed sessions until the driver refuses"
    vsess_limit_or_finish
    if [ -z "$first_limit" ]; then
        first_limit=$VSESS_LIMIT
        first_refusal=$VSESS_REFUSAL
    elif [ "$VSESS_LIMIT" -ne "$first_limit" ]; then
        test_result_record FAIL "Round $round found limit=$VSESS_LIMIT, round 1 found $first_limit with no other session open, capacity was not fully returned"
    else
        test_result_record PASS "Round $round found the same limit=$VSESS_LIMIT as round 1"
    fi
    if grep -q '^OVER .* state=refused' "$VSESS_OUT/discover.log" &&
       grep -q '^RESULT status=ok' "$VSESS_OUT/discover.log"; then
        test_result_record PASS "Round $round: session $VSESS_LIMIT was refused ($(sed -n 's/^OVER .* state=refused \(stage=.*\)/\1/p' "$VSESS_OUT/discover.log" | head -n 1)) while all $VSESS_LIMIT held sessions kept streaming and stopped cleanly"
    else
        test_result_record FAIL "Round $round: the refusal beyond the limit was not clean, $(grep -E '^(OVER|HELD|RESULT)' "$VSESS_OUT/discover.log" | tr '\n' ';')"
    fi
    open_fds=$(vsess_count_codec_fds)
    if [ "$open_fds" -ne "$baseline_fds" ]; then
        test_result_record FAIL "Round $round left $open_fds codec node descriptors open, $baseline_fds before the test"
    fi
    vsess_kernel_check "$mark" "round-$round" || true
    round=$((round + 1))
done
log_info "Limit=$first_limit refusal=$first_refusal after $ROUNDS rounds"

# A refilled set must be accepted whole, then refuse the next one again.
mark=$(kernel_log_mark) || test_result_finish SKIP "Session validation requires a readable kernel log"
refill_rc=0
vsess_sessions_client "$VSESS_OUT/refill.log" --count "$first_limit" --over 1 \
    --dec-size "$VSESS_DEC_SIZE" --enc-size "$VSESS_ENC_SIZE" || refill_rc=$?
log_file_with_label REFILL "$VSESS_OUT/refill.log" 40
if [ "$refill_rc" -eq 0 ] && grep -q '^RESULT status=ok' "$VSESS_OUT/refill.log"; then
    test_result_record PASS "Refilling the freed capacity accepted all $first_limit sessions and refused the next one again"
else
    test_result_record FAIL "Refilling $first_limit sessions after release failed, client rc=$refill_rc: $(grep '^RESULT' "$VSESS_OUT/refill.log" | tail -n 1)"
fi
# Half the limit is always accepted, the limit is a ceiling not a quota per role.
half=$(( (first_limit + 1) / 2 ))
half_rc=0
vsess_sessions_client "$VSESS_OUT/half.log" --count "$half" \
    --dec-size "$VSESS_DEC_SIZE" --enc-size "$VSESS_ENC_SIZE" || half_rc=$?
if [ "$half_rc" -eq 0 ]; then
    test_result_record PASS "$half sessions, half of the limit, were accepted and started"
else
    test_result_record FAIL "$half of $first_limit sessions were not accepted, $(grep '^RESULT' "$VSESS_OUT/half.log" | tail -n 1)"
fi
vsess_kernel_check "$mark" refill || true
test_result_finish
