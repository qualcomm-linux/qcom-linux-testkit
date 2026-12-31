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

TESTNAME="Video_V4L2_Max_Sessions_Concurrency"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# suite_cleanup
# Stop workers and remove the large generated media. Logs stay under results.
suite_cleanup() {
    vsess_kill_workers
    if [ -n "${VSESS_DIR:-}" ] && [ -d "$VSESS_DIR" ]; then
        rm -f "$VSESS_DIR"/*.yuv "$VSESS_DIR"/*.bit "$VSESS_DIR"/*.h264 "$VSESS_DIR"/*.hevc \
            "$VSESS_DIR"/*/*.yuv "$VSESS_DIR"/*/*.bit "$VSESS_DIR"/*/*/*.yuv "$VSESS_DIR"/*/*/*.bit 2>/dev/null
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=suite_cleanup
trap 'test_result_finish FAIL "Video_V4L2_Max_Sessions_Concurrency interrupted"' HUP INT TERM

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Run the mixed decode and encode set at the session limit of the real streams and require a clean refusal of the next session while they run.
EOF
    vsess_usage_common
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
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"
vsess_validate_common
vsess_bootstrap

vsess_limit_or_finish
mark=$(kernel_log_mark) || test_result_finish SKIP "Session validation requires a readable kernel log"
attempt=1
while :; do
    vsess_prepare "$VSESS_LIMIT"
    log_info "Attempt $attempt: starting $VSESS_LIMIT concurrent real sessions, then more client sessions while they run (decoder frames=$VSESS_HD_FRAMES encoder frames=$VSESS_FRAMES)"
    set_rc=0
    vsess_settle_set "$VSESS_DIR/set" 1 || set_rc=$?
    [ "$set_rc" -eq 3 ] || break
    log_info "Attempt $attempt inconclusive: $VSESS_PROBE_INFO"
    if [ "$attempt" -ge 3 ]; then
        break
    fi
    VSESS_FRAMES=$((VSESS_FRAMES * 2))
    VSESS_HD_FRAMES=$((VSESS_HD_FRAMES * 2))
    attempt=$((attempt + 1))
done
if [ "$VSESS_PROBE_EXTRA" -gt 0 ]; then
    with_clients=" and $VSESS_PROBE_EXTRA client sessions"
else
    with_clients=""
fi
case "$VSESS_PROBE" in
    refused)
        test_result_record PASS "Session $VSESS_PROBE_INDEX was refused while $VSESS_LIMIT real sessions$with_clients ran (set round $VSESS_SET_ROUNDS, discovery limit $VSESS_IDLE_LIMIT): $VSESS_PROBE_INFO"
        ;;
    accepted)
        test_result_record FAIL "Session $((VSESS_LIMIT + 1)) was accepted at open beyond the instance cap of $VSESS_LIMIT while all of them ran: $VSESS_PROBE_INFO"
        ;;
    no_refusal)
        probe_inconclusive="$VSESS_PROBE_INFO"
        ;;
    session_failed)
        test_result_record FAIL "A session of the $VSESS_LIMIT real ones failed, so the over-limit refusal was not judged: $VSESS_PROBE_INFO"
        ;;
    inconclusive)
        probe_inconclusive="$VSESS_PROBE_INFO after $attempt attempts up to $VSESS_HD_FRAMES decoder frames, raise --hd-frames and --frames"
        ;;
    *)
        test_result_record FAIL "The over-limit session attempt failed to run: $VSESS_PROBE_INFO"
        ;;
esac
vsess_verify_set "$VSESS_LIMIT" "$VSESS_SET_DIR" set || true
if [ "$VSESS_SET_FAILED" -eq 0 ]; then
    log_info "All $VSESS_LIMIT sessions finished with verified output"
fi
vsess_kernel_check "$mark" concurrency || true
# The refusal and the finished set must leave the capacity unchanged: the
# idle discovery is run again and compared with its first result.
real_limit=$VSESS_LIMIT
vsess_discover || true
if [ "$VSESS_LIMIT" -ne "$VSESS_IDLE_LIMIT" ]; then
    test_result_record FAIL "The discovery limit changed from $VSESS_IDLE_LIMIT to $VSESS_LIMIT after the concurrent run"
else
    test_result_record PASS "The discovery limit is still $VSESS_LIMIT after the concurrent run"
fi
VSESS_LIMIT=$real_limit
if [ -n "${probe_inconclusive:-}" ]; then
    test_result_finish_skip_unless_failed "The over-limit refusal could not be proven, $probe_inconclusive"
fi
test_result_finish
