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
. "$TOOLS/lib_video.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_10bit.sh"

TESTNAME="Video_V4L2_Decode_10bit_HDR_Output_Concurrency"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "Video_V4L2_Decode_10bit_HDR_Output_Concurrency interrupted"' HUP INT TERM

STREAMS=""
CODEC="hevc"
CLIP=""
NODE=""
TIMEOUT="30"
WORKERS="auto"

usage() {
    cat <<EOF
Usage: $0 [options]
Open N decoder instances at once on one 10-bit stream and check each reaches SOURCE_CHANGE with the same 10-bit formats.
  --streams <value>  Clip directory or tar archive holding the 10-bit streams
  --codec <value>  hevc, vp9 or av1
  --clip <value>  10-bit clip name or path, default the first 10-bit named clip
  --node <value>  /dev/videoN decoder node, default the first one offering the codec
  --timeout <value>  Seconds to wait for SOURCE_CHANGE per probe
  --workers <value>  Overlapping decoder clients, 1 to 64, or auto (default): the
                     number of decoder instances the driver lets one process open at once
EOF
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
        case "$1" in
            --streams) STREAMS="$2" ;;
            --codec) CODEC="$2" ;;
            --clip) CLIP="$2" ;;
            --node) NODE="$2" ;;
            --timeout) TIMEOUT="$2" ;;
            --workers) WORKERS="$2" ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3 grep sed find sort head tar tr awk uname; then
    test_result_finish SKIP "python3 or a core tool is unavailable, the V4L2 ioctl client needs python3"
fi
case "$CODEC" in
    hevc|vp9|av1) ;;
    *) test_result_finish FAIL "--codec must be hevc, vp9 or av1, got $CODEC" ;;
esac
v10_require_int "TIMEOUT" "$TIMEOUT" 1
case "$WORKERS" in
    auto|null|"") WORKERS=auto ;;
    *)
        v10_require_int "WORKERS" "$WORKERS" 1
        v10_require_max "WORKERS" "$WORKERS" 64
        ;;
esac
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create results under CWD=$PWD"
# Seed the wall clock before the first step so console timestamps match the
# LAVA and kernel logs; durations stay on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; console timestamps are not the real time"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
CLIPS=""
if ! V10_WHY=$(v10_check_streams "$STREAMS" "$CLIP"); then
    test_result_finish FAIL "$V10_WHY"
fi
if [ -n "$STREAMS" ] && [ ! -e "$STREAMS" ]; then
    STREAMS=""
fi
if [ -n "$STREAMS" ]; then
    CLIPS=$(video_prepare_stream_dir "$STREAMS" "$OUT_DIR/clips") ||
        test_result_finish FAIL "Cannot use clips --streams=$STREAMS, provide a readable directory or tar archive"
fi
V10_HDR=sdr
# The generated stream is 320x240 so that N held sessions stay inside the
# decoder load limit (iris_check_core_load sums every instance's macroblocks
# per frame at STREAMON); this suite checks session isolation at the session
# capacity, not the load capacity.
if ! CLIPFILE=$(v10_resolve_clip "$CLIPS" "$CODEC" "$CLIP" "$V10_HDR" "$OUT_DIR/gen" 320 240); then
    test_result_finish SKIP "No 10-bit $CODEC clip found (--clip=${CLIP:-unset}, searched ${CLIPS:-none} for 10b/main10/hdr names), only hevc has a generated fallback, pass --clip or a pack with a 10-bit stream"
fi
VIDEO_FAULT_MODULES='iris|venus|vidc|v4l2|videobuf|vb2'
mark=$(kernel_log_mark) || test_result_finish SKIP "Validation requires a readable kernel log"

log_info "Test=$TESTNAME kernel=$(uname -r) codec=$CODEC clip=$CLIPFILE node=${NODE:-auto} artifacts=$OUT_DIR"
v10_first_probe "$CODEC" "$CLIPFILE" "$TIMEOUT" "$NODE" "$OUT_DIR/first"
NODE=$V10_NODE
FIRST_FORMATS=$V10_FORMATS
FIRST_GFMT=$V10_GFMT
# Session capacity: open the selected node until the driver refuses (generic
# bound 64, the --workers maximum), with no other client of this suite open.
if ! v10_session_capacity "$NODE" 64 "$OUT_DIR/sessions"; then
    test_result_finish FAIL "Could not open $NODE even once for the session-capacity probe, see the SESSIONS lines"
fi
CAPACITY=$V10_CAPACITY
log_info "Session capacity of $NODE: $CAPACITY open instance(s) (probe stop=$V10_CAPACITY_STOP, generic bound 64)"
if [ "$WORKERS" = auto ]; then
    WORKERS=$CAPACITY
    log_info "Workers: $WORKERS, detected session capacity (--workers auto)"
elif [ "$WORKERS" -gt "$CAPACITY" ]; then
    test_result_finish SKIP "--workers $WORKERS exceeds the $CAPACITY decoder instance(s) $NODE accepts at once, pass --workers 1 to $CAPACITY or auto"
else
    log_info "Workers: $WORKERS from --workers (detected capacity $CAPACITY)"
fi
log_info "Starting $WORKERS overlapping clients on $NODE with clip=$CLIPFILE; each holds its session after SOURCE_CHANGE until all are ready"
RELEASE="$OUT_DIR/release"
rm -f "$RELEASE" "$OUT_DIR"/w*.ready "$OUT_DIR"/w*.exited
i=1
pids=""
while [ "$i" -le "$WORKERS" ]; do
    # The .exited marker tells the barrier a client is gone; an unreaped
    # child still answers kill -0.
    (
        w_rc=0
        v10_probe "$CODEC" "$CLIPFILE" "$TIMEOUT" "$NODE" "$OUT_DIR/w$i" "$OUT_DIR/w$i.ready" "$RELEASE" || w_rc=$?
        : >"$OUT_DIR/w$i.exited"
        exit "$w_rc"
    ) &
    pids="$pids $!"
    i=$((i + 1))
done
# Barrier: wait, bounded by --timeout on the monotonic clock, until every
# client holds its session past SOURCE_CHANGE or has exited, then release all.
held=0
barrier_start=$(get_monotonic_seconds)
while :; do
    held=0
    running=0
    i=1
    while [ "$i" -le "$WORKERS" ]; do
        if [ -e "$OUT_DIR/w$i.ready" ]; then
            held=$((held + 1))
        elif [ ! -e "$OUT_DIR/w$i.exited" ]; then
            running=$((running + 1))
        fi
        i=$((i + 1))
    done
    [ "$running" -gt 0 ] || break
    [ $(($(get_monotonic_seconds) - barrier_start)) -lt "$TIMEOUT" ] || break
    sleep 1
done
log_info "Sessions held at once past SOURCE_CHANGE: $held of $WORKERS (still starting: $running, barrier ${TIMEOUT}s)"
: >"$RELEASE"
# v10_probe stops a client stuck for 2 x --timeout + 30 seconds (status 124);
# the wait is bounded as well in case a stopped client cannot be reaped.
# shellcheck disable=SC2086
wait_pids_bounded $((2 * TIMEOUT + 60)) "$OUT_DIR/workers.status" $pids ||
    log_warn "Clients still running $((2 * TIMEOUT + 60))s after start were killed, see $OUT_DIR/workers.status"
i=1
ok=0
for pid in $pids; do
    wait "$pid" 2>/dev/null || true
    w_status=$(awk -v p="$pid" '$1 == p { print $2 }' "$OUT_DIR/workers.status")
    w_status=${w_status:-124}
    w_formats=$(v10_kv "$OUT_DIR/w$i.log" capture_formats)
    w_ms=$(v10_kv "$OUT_DIR/w$i.log" source_change_ms)
    w_gfmt=$(v10_kv "$OUT_DIR/w$i.log" g_fmt.pixelformat)
    w_held=$(v10_kv "$OUT_DIR/w$i.log" held_ms)
    log_info "worker=$i rc=$w_status formats=[$w_formats] negotiated=${w_gfmt:-none} source_change_ms=${w_ms:-none} hold=$(v10_kv "$OUT_DIR/w$i.log" hold) held_ms=${w_held:-unknown}"
    if [ "$w_status" -ne 0 ]; then
        log_file_with_label "WORKER-$i" "$OUT_DIR/w$i.log" 20
        log_file_with_label "WORKER-$i-ERR" "$OUT_DIR/w$i.err" 20
        if [ "$w_status" -eq 124 ]; then
            test_result_record FAIL "Worker $i of $WORKERS did not exit within $((2 * TIMEOUT + 30))s and was stopped, the decoder session hung in an ioctl"
        elif [ "$w_status" -eq 5 ]; then
            test_result_record FAIL "Worker $i of $WORKERS could not open the decoder, open errno=$(v10_kv "$OUT_DIR/w$i.log" open_errno): the driver refused a further session instead of sharing, lower --workers to the session limit"
        else
            test_result_record FAIL "Worker $i of $WORKERS failed rc=$w_status status=$(v10_kv "$OUT_DIR/w$i.log" status)"
        fi
    elif [ "$(v10_kv "$OUT_DIR/w$i.log" hold)" != released ]; then
        test_result_record FAIL "Worker $i of $WORKERS ended its hold with hold=$(v10_kv "$OUT_DIR/w$i.log" hold) after ${w_held:-unknown}ms, it closed its session before all $WORKERS clients were ready"
    elif [ "$w_formats" != "$FIRST_FORMATS" ] || [ "$w_gfmt" != "$FIRST_GFMT" ]; then
        test_result_record FAIL "Worker $i saw formats [$w_formats] negotiated ${w_gfmt:-none}, the single client saw [$FIRST_FORMATS] negotiated $FIRST_GFMT, client state is not isolated"
    else
        ok=$((ok + 1))
    fi
    i=$((i + 1))
done
if [ "$ok" -eq "$WORKERS" ] && [ "$held" -lt "$WORKERS" ]; then
    test_result_record FAIL "Only $held of $WORKERS clients held their decoder session at the same time within ${TIMEOUT}s, the overlap was not reached"
elif [ "$ok" -eq "$WORKERS" ]; then
    test_result_record PASS "$WORKERS decoder clients held their sessions at the same time, each reached SOURCE_CHANGE with identical formats [$FIRST_FORMATS] and negotiated a 10-bit format"
fi
v10_fault_gate "$mark" "$OUT_DIR/kernel.log" "$VIDEO_FAULT_MODULES" "the concurrent clients"
test_result_finish
