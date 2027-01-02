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

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_conformance.sh"

TESTNAME="Video_V4L2_Decode_Conformance_KPI"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # read by vc_setup
VC_DEFAULT_MANIFEST="$SCRIPT_DIR/../Video_V4L2_Decode_Conformance/conformance_manifest.txt"
SAMPLES="5"
WARMUP="1"
FPS_GOAL=""
MIN_FRAMES="30"

# usage: print the supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Decode throughput in frames per second of each runnable stream (end-to-end
iris_v4l2_test run, including its start-up), warm-up discarded, median, min and
max over the samples. Every sample is also verified bit-exact. The metric is an
end-to-end rate, so a stream shorter than --min-frames frames is skipped.
  --samples <n>  Measured decodes per stream, 3 to 100, default 5
  --warmup <n>  Discarded decodes per stream, 0 to 10, default 1
  --min-frames <n>  Shortest stream measured, 0 to 100000, default 30 (shorter ones measure start-up)
  --fps-goal <fps>  Optional goal, FAIL when a stream's median is below it, default unset
EOF
    vc_usage_common
}

# parse_args <arguments>...: explicit values are validated before any evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        vc_need_value "$1" "$#" "${2:-}"
        case "$1" in
            --samples) SAMPLES="$2" ;;
            --warmup) WARMUP="$2" ;;
            --fps-goal) FPS_GOAL="$2" ;;
            --min-frames) MIN_FRAMES="$2" ;;
            *)
                if ! vc_parse_option "$1" "$2"; then
                    test_result_finish FAIL "Unknown option=$1"
                fi
                ;;
        esac
        shift 2
    done
}

parse_args "$@"
if ! vc_is_uint "$SAMPLES" 3 100; then
    test_result_finish FAIL "--samples must be between 3 and 100, got $SAMPLES"
fi
if ! vc_is_uint "$WARMUP" 0 10; then
    test_result_finish FAIL "--warmup must be between 0 and 10, got $WARMUP"
fi
if ! vc_is_uint "$MIN_FRAMES" 0 100000; then
    test_result_finish FAIL "--min-frames must be between 0 and 100000, got $MIN_FRAMES"
fi
if [ -n "$FPS_GOAL" ] && ! printf '%s\n' "$FPS_GOAL" | grep -Eq '^[0-9]+([.][0-9]+)?$'; then
    test_result_finish FAIL "--fps-goal must be a number, got $FPS_GOAL"
fi
vc_setup "$TESTNAME"
vc_prepare_rows
if [ "$VC_ROWS" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No conformance stream is runnable, see the per-stream SKIP reasons above"
fi
TABLE="$VC_OUT_DIR/kpi.csv"
printf 'clip,codec,size,frames,samples,min_fps,median_fps,max_fps,goal_fps\n' >"$TABLE"
log_info "KPI workload=conformance streams build=$(uname -r) samples=$SAMPLES warmup=$WARMUP goal=${FPS_GOAL:-none} min-frames=$MIN_FRAMES metric=end-to-end iris_v4l2_test frames per second"
EXECUTED=""
n=$(wc -l <"$VC_OUT_DIR/rows.run" | tr -d ' ')
i=1
while [ "$i" -le "$n" ]; do
    row=$(sed -n "${i}p" "$VC_OUT_DIR/rows.run")
    codec=$(vc_field "$row" 2)
    base=$(basename "$(vc_field "$row" 1)")
    size="$(vc_field "$row" 3)x$(vc_field "$row" 4)"
    bad=""
    skip=""
    w=1
    while [ "$w" -le "$WARMUP" ]; do
        rc=0
        vc_decode_one "$row" "k$i-w$w" eos 1 || rc=$?
        if [ "$rc" -ne 0 ]; then
            bad="warm-up $w: $VC_REASON"
            if [ "$rc" -eq 2 ]; then
                skip=1
            fi
            break
        fi
        if [ "$VC_FRAMES" -lt "$MIN_FRAMES" ]; then
            skip="$VC_FRAMES frames is below --min-frames $MIN_FRAMES, the rate would measure process start-up"
            bad="too short"
            break
        fi
        w=$((w + 1))
    done
    : >"$VC_OUT_DIR/k$i.fps"
    s=1
    while [ -z "$bad" ] && [ "$s" -le "$SAMPLES" ]; do
        rc=0
        vc_decode_one "$row" "k$i-s$s" eos 1 || rc=$?
        if [ "$rc" -ne 0 ]; then
            bad="sample $s: $VC_REASON"
            if [ "$rc" -eq 2 ]; then
                skip=1
            fi
            break
        fi
        if [ "$VC_FRAMES" -lt "$MIN_FRAMES" ]; then
            skip="$VC_FRAMES frames is below --min-frames $MIN_FRAMES, the rate would measure process start-up"
            bad="too short"
            break
        fi
        if [ -z "$VC_FPS" ]; then
            bad="sample $s: elapsed time $VC_ELAPSED_CS cs gives no valid rate"
            break
        fi
        printf '%s\n' "$VC_FPS" >>"$VC_OUT_DIR/k$i.fps"
        frames=$VC_FRAMES
        s=$((s + 1))
    done
    if [ -n "$skip" ]; then
        if [ "$skip" = 1 ]; then
            skip="$bad"
        fi
        test_result_record SKIP "$base ($codec $size) not measured: $skip"
        i=$((i + 1))
        continue
    fi
    EXECUTED="$EXECUTED $codec"
    if [ -n "$bad" ]; then
        test_result_record FAIL "$base ($codec) measurement invalid, $bad"
        i=$((i + 1))
        continue
    fi
    sort -n "$VC_OUT_DIR/k$i.fps" >"$VC_OUT_DIR/k$i.sorted"
    min=$(sed -n '1p' "$VC_OUT_DIR/k$i.sorted")
    max=$(sed -n '$p' "$VC_OUT_DIR/k$i.sorted")
    median=$(sed -n "$(( (SAMPLES + 1) / 2 ))p" "$VC_OUT_DIR/k$i.sorted")
    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s\n' "$base" "$codec" "$size" "$frames" "$SAMPLES" "$min" "$median" "$max" "${FPS_GOAL:-}" >>"$TABLE"
    log_info "KPI $base $codec $size frames=$frames fps min=$min median=$median max=$max samples=$(tr '\n' ' ' <"$VC_OUT_DIR/k$i.fps")"
    if [ -n "$FPS_GOAL" ] && ! awk -v m="$median" -v g="$FPS_GOAL" 'BEGIN { exit !(m + 0 >= g + 0) }'; then
        test_result_record FAIL "$base ($codec $size) median $median fps is below the goal $FPS_GOAL fps (min $min, max $max)"
    else
        test_result_record PASS "$base ($codec $size) median $median fps (min $min, max $max, $SAMPLES samples, goal ${FPS_GOAL:-none})"
    fi
    i=$((i + 1))
done
log_info "KPI results table $TABLE"
log_file_with_label KPI-TABLE "$TABLE" 60
if [ -z "$EXECUTED" ]; then
    test_result_finish_skip_unless_failed "No stream was long enough or referenceable for a rate measurement, see the per-stream SKIP reasons above"
fi
if mkdir -p "$PWD/results"; then
    cp "$TABLE" "$PWD/results/$TESTNAME.csv" 2>/dev/null || log_warn "Cannot copy $TABLE to $PWD/results"
fi
vc_codec_gate "$EXECUTED"
test_result_finish
