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

TESTNAME="Video_V4L2_Max_Sessions_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
ITERATIONS=3
WORKLOAD=1
LEAK_LIMIT_KB=65536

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
trap 'test_result_finish FAIL "Video_V4L2_Max_Sessions_Stability interrupted"' HUP INT TERM

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Repeat start and stop of the full session limit and a mixed workload, checking descriptors, memory and the kernel log.
EOF
    vsess_usage_common
    cat <<EOT
  --iterations <value>  Counted rounds after one warm-up round
  --workload <value>  1 runs the mixed encode and decode set in every round, 0 only starts and stops sessions
  --leak-limit-kb <value>  Steady kernel memory growth over the run that fails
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
            --iterations)
                ITERATIONS="$2"
                ;;
            --workload)
                WORKLOAD="$2"
                ;;
            --leak-limit-kb)
                LEAK_LIMIT_KB="$2"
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
vsess_is_uint "$ITERATIONS" 1 1000 || test_result_finish FAIL "--iterations must be 1 to 1000, got $ITERATIONS"
vsess_is_uint "$WORKLOAD" 0 1 || test_result_finish FAIL "--workload must be 0 or 1, got $WORKLOAD"
vsess_is_uint "$LEAK_LIMIT_KB" 0 4194304 || test_result_finish FAIL "--leak-limit-kb must be 0 to 4194304, got $LEAK_LIMIT_KB"
vsess_bootstrap

vsess_limit_or_finish
VSESS_IDLE_LIMIT=$VSESS_LIMIT
baseline_fds=$(vsess_count_codec_fds)
if [ "$WORKLOAD" -eq 1 ]; then
    vsess_prepare "$VSESS_LIMIT"
    vsess_settle_or_finish "$VSESS_DIR/settle"
    baseline_fds=$(vsess_count_codec_fds)
fi
series="$VSESS_OUT/resources.series"
: >"$series"
log_info "Stability: client rounds at limit=$VSESS_IDLE_LIMIT, real sets at limit=$VSESS_LIMIT iterations=$ITERATIONS (plus one warm-up) workload=$WORKLOAD codec fds before=$baseline_fds"
iter=0
# -1 until an iteration fails; iteration 0 is the warm-up and can fail too.
failed_iter=-1
while [ "$iter" -le "$ITERATIONS" ]; do
    mark=$(kernel_log_mark) || test_result_finish SKIP "Session validation requires a readable kernel log"
    cl_rc=0
    vsess_sessions_client "$VSESS_OUT/round-$iter.log" --count "$VSESS_IDLE_LIMIT" --over 1 \
        --dec-size "$VSESS_DEC_SIZE" --enc-size "$VSESS_ENC_SIZE" || cl_rc=$?
    if [ "$cl_rc" -ne 0 ] || ! grep -q '^RESULT status=ok' "$VSESS_OUT/round-$iter.log"; then
        log_file_with_label "ROUND-$iter" "$VSESS_OUT/round-$iter.log" 40
        test_result_record FAIL "Iteration $iter: starting $VSESS_IDLE_LIMIT client sessions and refusing one more failed, client rc=$cl_rc: $(grep '^RESULT' "$VSESS_OUT/round-$iter.log" | tail -n 1)"
        failed_iter=$iter
    else
        log_info "Iteration $iter: $(grep '^RESULT' "$VSESS_OUT/round-$iter.log" | tail -n 1)"
    fi
    if [ "$failed_iter" -lt 0 ] && [ "$WORKLOAD" -eq 1 ]; then
        vsess_run_set "$VSESS_LIMIT" "$VSESS_DIR/it$iter" 0 ||
            test_result_finish FAIL "Cannot prepare the working directory of iteration $iter"
        vsess_verify_set "$VSESS_LIMIT" "$VSESS_DIR/it$iter" "it$iter" || failed_iter=$iter
        rm -f "$VSESS_DIR/it$iter"/*.yuv "$VSESS_DIR/it$iter"/*.bit
    fi
    open_fds=$(vsess_count_codec_fds)
    if [ "$open_fds" -ne "$baseline_fds" ]; then
        test_result_record FAIL "Iteration $iter left $open_fds codec node descriptors open, $baseline_fds before the test"
        failed_iter=$iter
    fi
    vsess_kernel_check "$mark" "iteration-$iter" || failed_iter=$iter
    snap=$(system_resource_snapshot)
    log_info "Iteration $iter resources: $snap"
    if [ "$iter" -ge 1 ]; then
        printf '%s %s\n' "$iter" "$snap" >>"$series"
    fi
    if [ "$failed_iter" -ge 0 ]; then
        log_info "First failing iteration: $failed_iter, stopping"
        break
    fi
    iter=$((iter + 1))
done
if [ "$failed_iter" -lt 0 ]; then
    if [ "$WORKLOAD" -eq 1 ]; then
        stab_what="$VSESS_IDLE_LIMIT client sessions and $VSESS_LIMIT real sessions"
    else
        stab_what="$VSESS_IDLE_LIMIT client sessions"
    fi
    test_result_record PASS "$ITERATIONS counted iterations (plus warm-up) of $stab_what passed with no descriptor leak"
    for counter in kernel_kb sunreclaim_kb; do
        trend_rc=0
        trend=$(system_resource_trend_growth "$counter" "$series" "$LEAK_LIMIT_KB" iteration) || trend_rc=$?
        case "$trend_rc" in
            0)
                log_info "$counter trend: $trend (limit ${LEAK_LIMIT_KB} kB)"
                test_result_record PASS "$counter shows no steady growth over $ITERATIONS iterations: $trend"
                ;;
            1)
                test_result_record FAIL "$counter grows steadily across iterations: $trend, limit ${LEAK_LIMIT_KB} kB, series $series"
                ;;
            *)
                log_info "$counter trend not judged (rc=$trend_rc), at least 3 counted iterations give two increments"
                ;;
        esac
    done
    head -n 40 "$series" | while read -r line; do log_info "[SERIES] $line"; done
fi
test_result_finish
