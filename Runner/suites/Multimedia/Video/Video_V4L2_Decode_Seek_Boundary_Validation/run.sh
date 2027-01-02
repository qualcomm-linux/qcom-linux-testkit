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

TESTNAME="Video_V4L2_Decode_Seek_Boundary_Validation"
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
    end=$((VS_FRAMES - 1))
    # First second: the earliest input frame whose seek back to frame 0 is
    # visible past the input buffers in flight, at most frame 30.
    early=$((VS_INFLIGHT + 2))
    [ "$early" -le 30 ] || early=30
    [ "$early" -le "$end" ] || early=$end
    mid=$((VS_FRAMES / 2))
    [ "$mid" -ge $((VS_INFLIGHT + 2)) ] || mid=$((VS_INFLIGHT + 2))
    for bcase in "first_second $early first idr" "last_gop $end last idr" "first_frame $mid zero idr" \
        "random_at_last_frame $end app random"; do
        # shellcheck disable=SC2086 # bcase holds four fixed words.
        set -- $bcase
        case "$3" in
            zero|app)
                # RandomSeek takes its target from the app, the value is unused.
                target=0
                ;;
            *)
                if ! target=$(python3 "$VSEEK_TOOL" target --at "$2" --idr "$VS_IDR" --inflight "$VS_INFLIGHT" --prefer "$3"); then
                    test_result_record FAIL "[$VS_CODEC] $1: $target"
                    continue
                fi
                ;;
        esac
        if [ "$4" = idr ]; then
            line="IDRSeek $2 $target"
        else
            line="RandomSeek $2 $target"
        fi
        printf '%s\n' "$line" >"$VS_DIR/$1.plan"
        if vseek_seek_case "$1" "$4" "$VS_DIR/$1.plan"; then
            test_result_record PASS "[$VS_CODEC] $1 ($line) verified"
        else
            test_result_record FAIL "[$VS_CODEC] $1 ($line): $VS_WHY"
        fi
    done
    # A target past EOS must be refused or ignored in bounded time, never hang.
    printf 'IDRSeek %s %s\n' "$mid" "$((VS_FRAMES + 100))" >"$VS_DIR/beyond_eos.plan"
    if ! vseek_stage beyond_eos "$VS_DIR/beyond_eos.plan" "$VS_DIR/beyond_eos.yuv"; then
        test_result_record FAIL "[$VS_CODEC] cannot stage beyond_eos"
        continue
    fi
    rc=0
    log_info "[$VS_CODEC] beyond_eos: $VIDEO_APP --config $VS_DIR/beyond_eos.json --loglevel ${LOGLEVEL:-15} (IDRSeek at $mid to $((VS_FRAMES + 100)), timeout ${TIMEOUT}s)"
    run_with_timeout "$TIMEOUT" "$VIDEO_APP" --config "$VS_DIR/beyond_eos.json" --loglevel "${LOGLEVEL:-15}" >"$VS_DIR/beyond_eos.log" 2>&1 || rc=$?
    log_info "[$VS_CODEC] beyond_eos app rc=$rc"
    log_file_tail_with_label "APP-$VS_CODEC-beyond_eos" "$VS_DIR/beyond_eos.log" 10
    if [ "$rc" -eq 124 ]; then
        test_result_record FAIL "[$VS_CODEC] seek target beyond EOS hung past ${TIMEOUT}s"
    else
        test_result_record PASS "[$VS_CODEC] seek target beyond EOS returned in bounded time rc=$rc"
    fi
    vseek_drop beyond_eos.yuv
    # The decoder must still work after the refused seek.
    if vseek_stage after "" "$VS_DIR/after.yuv"; then
        vseek_run after || true
    fi
    after_md5=$(md5sum 2>/dev/null <"$VS_DIR/after.yuv" | cut -d' ' -f1)
    base_md5=$(md5sum <"$VS_DIR/base.yuv" | cut -d' ' -f1)
    after_bytes=$(wc -c 2>/dev/null <"$VS_DIR/after.yuv" || echo 0)
    if [ -s "$VS_DIR/after.yuv" ] && [ "$after_md5" = "$base_md5" ]; then
        test_result_record PASS "[$VS_CODEC] plain decode after the refused seek still matches the baseline MD5"
    else
        vseek_app_evidence after
        test_result_record FAIL "[$VS_CODEC] plain decode after the refused seek: $after_bytes bytes md5=${after_md5:-none}, baseline $(wc -c <"$VS_DIR/base.yuv") bytes md5=$base_md5"
    fi
    vseek_drop after.yuv
done
[ "$ran" -gt 0 ] || test_result_finish_skip_unless_failed "No codec of [$CODECS] could be prepared, see the per-codec SKIP lines"
vseek_kernel_gate boundary
test_result_finish
