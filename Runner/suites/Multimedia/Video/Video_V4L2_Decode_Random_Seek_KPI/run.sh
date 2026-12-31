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
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_seek.sh"

TESTNAME="Video_V4L2_Decode_Random_Seek_KPI"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

vseek_defaults
vseek_parse_args "$@"
vseek_setup
# shellcheck disable=SC2034 # Read by test_result_finalize.
TEST_RESULT_CLEANUP=vseek_cleanup
trap vseek_interrupted HUP INT TERM

ran=0
for VS_CODEC in $CODECS; do
    if ! vseek_prepare_codec "$VS_CODEC"; then
        test_result_record SKIP "[$VS_CODEC] $VS_SKIP"
        continue
    fi
    if ! vseek_baseline; then
        test_result_record FAIL "[$VS_CODEC] plain decode of $VS_STREAM failed, no seek was attempted: $VS_WHY"
        continue
    fi
    ran=$((ran + 1))
    : >"$VS_DIR/kpi.base"
    : >"$VS_DIR/kpi.seek"
    why=""
    i=1
    # Sample 1 is a warm-up and is not counted.
    while [ "$i" -le $((SAMPLES + 1)) ]; do
        if ! vseek_stage kb "" "$VS_DIR/kb.yuv" || ! vseek_run kb; then
            why="KPI plain decode $i failed"
            break
        fi
        plain_ms=$VS_MS
        # A sample only counts when the plain decode wrote the whole stream.
        kb_bytes=$(wc -c 2>/dev/null <"$VS_DIR/kb.yuv" || echo 0)
        base_bytes=$(wc -c <"$VS_DIR/base.yuv")
        if [ "$kb_bytes" -ne "$base_bytes" ] || ! grep -q 'last flag for drain arrived' "$VS_DIR/kb.log"; then
            vseek_app_evidence kb
            why="KPI plain decode $i wrote $kb_bytes of $base_bytes baseline bytes or ended without the drain LAST buffer"
            break
        fi
        vseek_drop kb.yuv
        if ! vseek_plan kp idr 1 "$((SEED + i))"; then
            why="cannot build the one-seek IDR plan of sample $i"
            break
        fi
        if ! vseek_seek_case kp idr "$VS_DIR/kp.plan"; then
            why="KPI sample $i seek decode invalid: $VS_WHY"
            break
        fi
        seek_ms=$VS_MS
        warm=no
        [ "$i" -gt 1 ] || warm=yes
        log_info "[$VS_CODEC] sample $i plain=${plain_ms}ms idr_seek=${seek_ms}ms warm-up=$warm"
        if [ "$i" -gt 1 ]; then
            echo "$plain_ms" >>"$VS_DIR/kpi.base"
            echo "$seek_ms" >>"$VS_DIR/kpi.seek"
        fi
        i=$((i + 1))
    done
    if [ -n "$why" ]; then
        test_result_record FAIL "[$VS_CODEC] $why"
        continue
    fi
    table="$PWD/results/${TESTNAME}_kpi.csv"
    [ -s "$table" ] || echo "codec,build,workload,metric,unit,samples,median,min,max" >"$table"
    base_med=""
    seek_med=""
    for metric in base seek; do
        # numeric_sample_summary prints "<count> <median> <min> <max>".
        summary=$(numeric_sample_summary "$VS_DIR/kpi.$metric")
        count=${summary%% *}
        summary=${summary#* }
        med=${summary%% *}
        summary=${summary#* }
        min=${summary%% *}
        max=${summary#* }
        echo "$VS_CODEC,$(uname -r),single IDR seek decode of $VS_FRAMES frames,decode_time_$metric,ms,$count,$med,$min,$max" >>"$table"
        log_info "[KPI] codec=$VS_CODEC metric=decode_time_$metric unit=ms samples=$count median=$med min=$min max=$max"
        if [ "$metric" = base ]; then base_med=$med; else seek_med=$med; fi
    done
    # Medians of integers are integers or end in .5, compare in whole ms.
    over=$(awk -v s="$seek_med" -v b="$base_med" 'BEGIN { printf "%d", s - b }')
    log_info "[KPI] codec=$VS_CODEC metric=seek_overhead unit=ms median=$over (idr_seek median $seek_med minus plain median $base_med) workload=$VS_FRAMES frames $VS_SRC"
    if [ -n "$MAX_SEEK_OVERHEAD_MS" ] && [ "$over" -gt "$MAX_SEEK_OVERHEAD_MS" ]; then
        test_result_record FAIL "[$VS_CODEC] median seek overhead ${over}ms exceeds the goal ${MAX_SEEK_OVERHEAD_MS}ms"
    else
        test_result_record PASS "[$VS_CODEC] KPI measured with verified frames: seek overhead median ${over}ms over $SAMPLES samples"
    fi
done
[ "$ran" -gt 0 ] || test_result_finish_skip_unless_failed "No codec of [$CODECS] could be prepared, see the per-codec SKIP lines"
vseek_kernel_gate kpi
test_result_finish
