#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Error and boundary paths of the FastRPC test client: invalid options, an
# invalid and an absent DSP domain, an empty caller skeleton path prefix,
# followed by a valid run per domain and PD. Uses the image fastrpc_test (Config 2/overlay
# build).

INVOCATION_CWD="$PWD"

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

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_diag.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc_pdsession.sh"

SUITE_NAME="FastRPC_PD_Session_Control_Negative_Validation"
TESTNAME="$SUITE_NAME"
RES_FILE="$SCRIPT_DIR/${SUITE_NAME}.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$SUITE_NAME interrupted"' HUP INT TERM

fps_defaults

# usage
# Print the options. Returns 0.
usage() {
    cat <<USAGE
Usage: $0 [OPTIONS]

Drives the image fastrpc_test with invalid command lines, an invalid and an
absent DSP domain and an empty caller skeleton path prefix. Each case must end
within the timeout, without a signal, without a FastRPC or remoteproc kernel
fault and with the DSP still running, and a valid run afterwards must still
succeed. Invalid options and domains must not exit with success; the empty
prefix run must pass.

Suite options:
  --help            this text

USAGE
    fps_common_usage
    echo "  (--payload-bin, --payload-skel-dir, --payload-url and --group-flag are not used by this suite: it runs only the image fastrpc_test)"
}

# parse_args ARG...
# Parse the command line into the option globals.
# Returns 0 for valid input, 1 for invalid input, and exits after --help.
parse_args() {
    while [ "$#" -gt 0 ]; do
        fps_common_opt "$@"
        case $? in
            0)
                shift "$FPS_SHIFT"
                continue
                ;;
            2)
                return 1
                ;;
        esac
        case "$1" in
            --help|-h)
                usage
                exit 0
                ;;
            *)
                log_error "Unknown argument: $1"
                usage
                return 1
                ;;
        esac
    done
}

if ! parse_args "$@"; then
    test_result_finish FAIL "$SUITE_NAME FAIL - invalid command line, see the usage above"
fi
if ! fps_validate_common; then
    test_result_finish FAIL "$SUITE_NAME FAIL - $FPS_REASON"
fi
if [ -n "$FPS_PAYLOAD_BIN_OPT$FPS_PAYLOAD_SKEL_OPT$FPS_PAYLOAD_URL_OPT" ]; then
    log_info "Payload options are not used by this suite, it runs only the image fastrpc_test (payload-bin=${FPS_PAYLOAD_BIN_OPT:-unset} payload-skel-dir=${FPS_PAYLOAD_SKEL_OPT:-unset} payload-url=${FPS_PAYLOAD_URL_OPT:-unset})"
fi

cd "$SCRIPT_DIR" || test_result_finish FAIL "$SUITE_NAME cannot enter $SCRIPT_DIR"
if [ "$(id -u 2>/dev/null || echo 1)" -ne 0 ]; then
    test_result_finish SKIP "$SUITE_NAME SKIP - not root: FastRPC device nodes and remoteproc state are not usable"
fi
if ! fps_prepare "$SUITE_NAME"; then
    test_result_finish FAIL "$SUITE_NAME FAIL - cannot create diagnostics under CWD=$INVOCATION_CWD"
fi

# Seed the wall clock and wait, bounded, for time synchronization before the
# first step; durations stay on the monotonic clock.
fps_clock_seed "$OUT_DIR"

EMPTY_SKEL=""

# cleanup_negative
# Remove the empty skeleton directory this run created.
cleanup_negative() {
    if [ -n "$EMPTY_SKEL" ]; then
        rm -rf "$EMPTY_SKEL"
        EMPTY_SKEL=""
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup_negative

fps_discover_targets 1 "$OUT_DIR"
case $? in
    0)
        ;;
    1)
        test_result_finish SKIP "$SUITE_NAME SKIP - $FPS_REASON"
        ;;
    *)
        test_result_finish FAIL "$SUITE_NAME FAIL - $FPS_REASON"
        ;;
esac
first_target="${FPS_TARGETS%% *}"
first_dom="${first_target%%:*}"
first_pd="${first_target#*:}"
first_name="$(domain_to_name "$first_dom")"
log_info "Negative cases run against $first_name ($(fps_pd_name "$first_pd") PD); image binary $BIN_DIR/fastrpc_test"

# neg_case TAG DOMAIN MUST_FAIL ARG...
# Run fastrpc_test once with ARG... and judge only the contract: the run
# ends before TIMEOUT, is not killed by a signal, leaves no FastRPC or
# remoteproc kernel fault and no stopped DSP, and with MUST_FAIL=1 does not
# exit with success. DOMAIN is the domain whose remoteproc is checked.
neg_case() {
    nc_tag="$1"
    nc_dom="$2"
    nc_must_fail="$3"
    shift 3
    nc_log="$OUT_DIR/$nc_tag.log"
    log_info "[FPS-RUN] $nc_tag: cd $BIN_DIR && ./fastrpc_test $* (timeout ${TIMEOUT}s, must_fail=$nc_must_fail)"
    fps_window_begin
    nc_t0="$(get_monotonic_ms)"
    (
        cd "$BIN_DIR" || exit 127
        FPS_RUN_PIDFILE="$nc_log.pid"
        fps_run_bounded "$TIMEOUT" ./fastrpc_test "$@"
    ) >"$nc_log" 2>&1
    nc_rc=$?
    log_info "[FPS-RUN] $nc_tag: rc=$nc_rc elapsed_ms=$(($(get_monotonic_ms) - nc_t0))"
    # No verdict yet for a negative case: show the host library lines too.
    fps_show_log "$nc_tag" "$nc_log" 30 none
    nc_bad=""
    if [ "$nc_rc" -eq 124 ]; then
        nc_bad="hang: no completion within ${TIMEOUT}s"
    elif [ "$nc_rc" -eq 127 ]; then
        nc_bad="test binary could not be started"
    elif [ "$nc_rc" -ge 128 ] && [ "$nc_rc" -ne 255 ]; then
        nc_bad="killed by signal $((nc_rc - 128))"
    elif [ "$nc_must_fail" -eq 1 ] && [ "$nc_rc" -eq 0 ]; then
        nc_bad="exit status 0 for an invalid request, expected a non-zero status"
    fi
    if ! fps_window_check "$nc_dom" "$OUT_DIR/$nc_tag.kernel" "$nc_tag"; then
        nc_bad="${nc_bad:+$nc_bad; }$FPS_WIN_REASON"
    fi
    if [ -n "$nc_bad" ]; then
        test_result_record FAIL "$nc_tag: rc=$nc_rc $nc_bad"
    else
        test_result_record PASS "$nc_tag: rc=$nc_rc contained (must_fail=$nc_must_fail)"
    fi
}

# fastrpc_test validates -t and -a itself and rejects an unknown option
# (test/fastrpc_test.c of quic/fastrpc: "Invalid target platform",
# "Invalid architecture version", print_usage and return -1).
neg_case invalid_target "$first_dom" 1 -d "$first_dom" -t bogus_target -U "$first_pd"
neg_case invalid_arch "$first_dom" 1 -d "$first_dom" -t linux -a v99 -U "$first_pd"
neg_case unknown_option "$first_dom" 1 -Z

# A domain id the client does not know: the library rejects it ("unable to get
# domain struct", non-zero exit), the process ends cleanly and the DSP is not
# disturbed.
neg_case invalid_domain_id "$first_dom" 1 -d 99 -t linux -U "$first_pd"

# A domain of the table that this board does not offer: pick the first id
# with no runnable target and no /dev/fastrpc-* endpoint, so a DSP that is
# present but was not selected is never driven as the absent one.
absent_dom=""
for cand in 0 1 2 3 4 5 6; do
    case " $FPS_TARGETS " in
        *" $cand:"*)
            continue
            ;;
    esac
    if fastrpc_domain_endpoint_available "$cand"; then
        log_info "absent_domain: domain id $cand has no target but its /dev/fastrpc-$(domain_to_endpoint_label "$cand") endpoint exists, not used as the absent domain"
        continue
    fi
    absent_dom="$cand"
    break
done
if [ -n "$absent_dom" ]; then
    neg_case absent_domain "$first_dom" 1 -d "$absent_dom" -t linux -U "$first_pd"
else
    test_result_record SKIP "absent_domain: every domain id of the table is runnable on this board, none left to drive"
fi

# A caller skeleton search path that points to an empty directory: fastrpc_test
# appends its own test DSP directory to DSP_LIBRARY_PATH (test/fastrpc_test.c,
# main), so skeleton lookup must fall through the empty entry and the run must
# fully pass. An empty or foreign prefix must not break session setup.
EMPTY_SKEL="$(mktemp -d "$OUT_DIR/empty-skel.XXXXXX")" ||
    test_result_finish FAIL "$SUITE_NAME FAIL - cannot create an empty skeleton directory under $OUT_DIR"
nc_tag=skel_path_empty_prefix
nc_log="$OUT_DIR/$nc_tag.log"
log_info "[FPS-RUN] $nc_tag: cd $BIN_DIR && DSP_LIBRARY_PATH=$EMPTY_SKEL ADSP_LIBRARY_PATH=$EMPTY_SKEL CDSP_LIBRARY_PATH=$EMPTY_SKEL SDSP_LIBRARY_PATH=$EMPTY_SKEL ./fastrpc_test -d $first_dom -t linux -U $first_pd (timeout ${TIMEOUT}s, must pass)"
fps_window_begin
(
    cd "$BIN_DIR" || exit 127
    DSP_LIBRARY_PATH="$EMPTY_SKEL"
    ADSP_LIBRARY_PATH="$EMPTY_SKEL"
    CDSP_LIBRARY_PATH="$EMPTY_SKEL"
    SDSP_LIBRARY_PATH="$EMPTY_SKEL"
    export DSP_LIBRARY_PATH ADSP_LIBRARY_PATH CDSP_LIBRARY_PATH SDSP_LIBRARY_PATH
    # shellcheck disable=SC2034 # read by fps_run_bounded in this subshell
    FPS_RUN_PIDFILE="$nc_log.pid"
    fps_run_bounded "$TIMEOUT" ./fastrpc_test -d "$first_dom" -t linux -U "$first_pd"
) >"$nc_log" 2>&1
nc_rc=$?
fps_verdict "$nc_rc" "$nc_log" "$TIMEOUT" "$first_dom"
verdict="$FPS_VERDICT"
reason="$FPS_VERDICT_REASON"
if ! fps_window_check "$first_dom" "$OUT_DIR/$nc_tag.kernel" "$nc_tag"; then
    verdict="FAIL"
    reason="$FPS_WIN_REASON; test verdict was $FPS_VERDICT: $FPS_VERDICT_REASON"
fi
fps_show_log "$nc_tag" "$nc_log" 30 "$verdict"
fps_note_result "$first_dom:$first_pd" "$verdict"
test_result_record "$verdict" "$nc_tag: $reason"

# The negative cases must leave the session machinery usable: every target
# still completes a valid run.
for tgt in $FPS_TARGETS; do
    dom="${tgt%%:*}"
    pd="${tgt#*:}"
    tag="recovery_$(domain_to_name "$dom")_$(fps_pd_name "$pd")"
    runlog="$OUT_DIR/$tag.log"
    log_info "[FPS-LAUNCH] $tag: $(fps_workload_cmd "$dom" "$pd") (timeout ${TIMEOUT}s)"
    fps_window_begin
    fps_run_image "$runlog" "$TIMEOUT" "$dom" "$pd"
    fps_verdict "$FPS_RC" "$runlog" "$TIMEOUT" "$dom"
    verdict="$FPS_VERDICT"
    reason="$FPS_VERDICT_REASON"
    if ! fps_window_check "$dom" "$OUT_DIR/$tag.kernel" "$tag"; then
        verdict="FAIL"
        reason="$FPS_WIN_REASON; test verdict was $FPS_VERDICT: $FPS_VERDICT_REASON"
    fi
    fps_show_log "$tag" "$runlog" 30 "$verdict"
    fps_note_result "$tgt" "$verdict"
    test_result_record "$verdict" "$tag: $reason"
done

fps_finish "$SUITE_NAME" "every negative case was contained and the session machinery stayed usable on [$FPS_PASSED_TARGETS]"
