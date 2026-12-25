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
WORKERS="4"

usage() {
    cat <<EOF
Usage: $0 [options]
Open N decoder instances at once on one 10-bit stream and check each reaches SOURCE_CHANGE with the same 10-bit formats.
  --streams <value>  Clip directory or tar archive holding the 10-bit streams
  --codec <value>  hevc, vp9 or av1
  --clip <value>  10-bit clip name or path, default the first 10-bit named clip
  --node <value>  /dev/videoN decoder node, default the first one offering the codec
  --timeout <value>  Seconds to wait for SOURCE_CHANGE per probe
  --workers <value>  Overlapping decoder clients, 1 to 64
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
v10_require_int "WORKERS" "$WORKERS" 1
v10_require_max "WORKERS" "$WORKERS" 64
if [ -z "$STREAMS" ] && [ -z "$CLIP" ]; then
    test_result_finish SKIP "No 10-bit clip source, provide --streams with a clip directory or archive, or --clip"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create results under CWD=$PWD"
CLIPS=""
V10_WHY=$(v10_check_streams "$STREAMS" "$CLIP")
case $? in
    1) test_result_finish SKIP "$V10_WHY" ;;
    2) test_result_finish FAIL "$V10_WHY" ;;
esac
if [ -n "$STREAMS" ] && [ ! -e "$STREAMS" ]; then
    STREAMS=""
fi
if [ -n "$STREAMS" ]; then
    CLIPS=$(video_prepare_stream_dir "$STREAMS" "$OUT_DIR/clips") ||
        test_result_finish FAIL "Cannot use clips --streams=$STREAMS, provide a readable directory or tar archive"
fi
if ! CLIPFILE=$(v10_find_clip "${CLIPS:-.}" "$CODEC" "$CLIP") || [ ! -s "$CLIPFILE" ]; then
    test_result_finish SKIP "No 10-bit $CODEC clip found (--clip=${CLIP:-unset}, searched ${CLIPS:-none} for 10b/main10/hdr names), provide the 10-bit stream pack"
fi
VIDEO_FAULT_MODULES='iris|venus|vidc|v4l2|videobuf|vb2'
mark=$(kernel_log_mark) || test_result_finish SKIP "Validation requires a readable kernel log"

log_info "Test=$TESTNAME kernel=$(uname -r) codec=$CODEC clip=$CLIPFILE node=${NODE:-auto} artifacts=$OUT_DIR"
v10_first_probe "$CODEC" "$CLIPFILE" "$TIMEOUT" "$NODE" "$OUT_DIR/first"
NODE=$V10_NODE
FIRST_FORMATS=$V10_FORMATS
log_info "Starting $WORKERS overlapping clients on $NODE with clip=$CLIPFILE"
i=1
pids=""
while [ "$i" -le "$WORKERS" ]; do
    v10_probe "$CODEC" "$CLIPFILE" "$TIMEOUT" "$NODE" "$OUT_DIR/w$i" &
    pids="$pids $!"
    i=$((i + 1))
done
# v10_probe stops a client stuck for --timeout + 30 seconds (status 124); the
# wait is bounded as well in case a stopped client cannot be reaped.
# shellcheck disable=SC2086
wait_pids_bounded $((TIMEOUT + 60)) "$OUT_DIR/workers.status" $pids ||
    log_warn "Clients still running $((TIMEOUT + 60))s after start were killed, see $OUT_DIR/workers.status"
i=1
ok=0
for pid in $pids; do
    w_status=$(awk -v p="$pid" '$1 == p { print $2 }' "$OUT_DIR/workers.status")
    w_status=${w_status:-124}
    w_formats=$(v10_kv "$OUT_DIR/w$i.log" capture_formats)
    w_ms=$(v10_kv "$OUT_DIR/w$i.log" source_change_ms)
    log_info "worker=$i rc=$w_status formats=[$w_formats] source_change_ms=${w_ms:-none}"
    if [ "$w_status" -ne 0 ]; then
        log_file_with_label "WORKER-$i" "$OUT_DIR/w$i.log" 20
        log_file_with_label "WORKER-$i-ERR" "$OUT_DIR/w$i.err" 20
        if [ "$w_status" -eq 124 ]; then
            test_result_record FAIL "Worker $i of $WORKERS did not exit within $((TIMEOUT + 30))s and was stopped, the decoder session hung in an ioctl"
        elif [ "$w_status" -eq 5 ]; then
            test_result_record FAIL "Worker $i of $WORKERS could not open the decoder, open errno=$(v10_kv "$OUT_DIR/w$i.log" open_errno): the driver refused a further session instead of sharing, lower --workers to the session limit"
        else
            test_result_record FAIL "Worker $i of $WORKERS failed rc=$w_status status=$(v10_kv "$OUT_DIR/w$i.log" status)"
        fi
    elif [ "$w_formats" != "$FIRST_FORMATS" ]; then
        test_result_record FAIL "Worker $i saw formats [$w_formats], single-client formats were [$FIRST_FORMATS], client state is not isolated"
    else
        ok=$((ok + 1))
    fi
    i=$((i + 1))
done
if [ "$ok" -eq "$WORKERS" ]; then
    test_result_record PASS "$WORKERS overlapping decoder clients each reached SOURCE_CHANGE with identical 10-bit capable formats [$FIRST_FORMATS]"
fi
v10_fault_gate "$mark" "$OUT_DIR/kernel.log" "$VIDEO_FAULT_MODULES" "the concurrent clients"
test_result_finish
