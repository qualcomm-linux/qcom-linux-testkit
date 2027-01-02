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

TESTNAME="Video_V4L2_Decode_Conformance_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # read by vc_setup
VC_DEFAULT_MANIFEST="$SCRIPT_DIR/../Video_V4L2_Decode_Conformance/conformance_manifest.txt"
ITERATIONS="3"

# usage: print the supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
ITERATIONS repeated decodes of one stream per codec, each bit-exact against the
reference (so every repeat gives identical MD5), with fd, driver binding and
kernel health checked after each iteration.
  --iterations <n>  Repeats per stream, 1 to 1000, default 3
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
            --iterations) ITERATIONS="$2" ;;
            *)
                if ! vc_parse_option "$1" "$2"; then
                    test_result_finish FAIL "Unknown option=$1"
                fi
                ;;
        esac
        shift 2
    done
}

# fd_count: open file descriptors of this shell.
fd_count() {
    fdc_n=0
    for fdc_f in "/proc/$$"/fd/*; do
        [ -e "$fdc_f" ] || [ -L "$fdc_f" ] || continue
        fdc_n=$((fdc_n + 1))
    done
    echo "$fdc_n"
}

# mem_available_kb: MemAvailable, logged only (system-wide, not a gate).
mem_available_kb() {
    awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null
}

# rc_handle <rc> <label>: rc 2 (no reference possible) is a SKIP record and sets
# RC_SKIPPED, any other nonzero rc is a FAIL record.
RC_SKIPPED=0
rc_handle() {
    if [ "$1" -eq 2 ]; then
        RC_SKIPPED=1
        test_result_record SKIP "$2: $VC_REASON"
    else
        test_result_record FAIL "$2: $VC_REASON"
    fi
}

parse_args "$@"
if ! vc_is_uint "$ITERATIONS" 1 1000; then
    test_result_finish FAIL "--iterations must be between 1 and 1000, got $ITERATIONS"
fi
vc_setup "$TESTNAME"
vc_prepare_rows
if [ "$VC_ROWS" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No conformance stream is runnable, see the per-stream SKIP reasons above"
fi
# One stream per codec, the first runnable of each.
awk -F'|' '!seen[$2]++' "$VC_OUT_DIR/rows.run" >"$VC_OUT_DIR/rows.stab"
n=$(wc -l <"$VC_OUT_DIR/rows.stab" | tr -d ' ')
fd0=$(fd_count)
mem0=$(mem_available_kb)
procs0=$(vc_app_proc_count)
leak0=$(vc_kmemleak_count)
log_info "Stability streams=$n iterations=$ITERATIONS fds=$fd0 app-processes=$procs0 kmemleak-codec-lines=$leak0 (- = kmemleak unavailable) MemAvailable=${mem0}kB (logged, system-wide, not gated)"
completed=0
EXECUTED=""
i=1
while [ "$i" -le "$n" ]; do
    row=$(sed -n "${i}p" "$VC_OUT_DIR/rows.stab")
    codec=$(vc_field "$row" 2)
    base=$(basename "$(vc_field "$row" 1)")
    it=1
    RC_SKIPPED=0
    stream_ok=1
    while [ "$it" -le "$ITERATIONS" ]; do
        rc=0
        vc_decode_one "$row" "st$i-it$it" eos 1 || rc=$?
        if [ "$rc" -ne 0 ]; then
            rc_handle "$rc" "$base ($codec) iteration $it of $ITERATIONS"
            stream_ok=0
            break
        fi
        completed=$((completed + 1))
        fd_now=$(fd_count)
        log_info "[$base] iteration $it/$ITERATIONS frames=$VC_FRAMES fps=$VC_FPS fds=$fd_now MemAvailable=$(mem_available_kb)kB"
        if [ "$fd_now" -gt "$fd0" ]; then
            test_result_record FAIL "$base ($codec) iteration $it: open fds grew from $fd0 to $fd_now"
            stream_ok=0
            break
        fi
        if [ -z "$VC_CODEC_DEVICE" ] && [ ! -L "$VC_DEVICE/driver" ]; then
            test_result_record FAIL "$base ($codec) iteration $it: codec device $VC_DEVICE lost its driver"
            stream_ok=0
            break
        fi
        procs_now=$(vc_app_proc_count)
        if [ "$procs_now" -gt "$procs0" ]; then
            test_result_record FAIL "$base ($codec) iteration $it: $procs_now iris_v4l2_test processes still running after the decode, baseline $procs0"
            stream_ok=0
            break
        fi
        it=$((it + 1))
    done
    if [ "$RC_SKIPPED" -ne 1 ]; then
        EXECUTED="$EXECUTED $codec"
    fi
    if [ "$stream_ok" -eq 1 ]; then
        test_result_record PASS "$base ($codec): $ITERATIONS iterations bit-exact against the same reference, fds stable at $fd0, no leftover decoder process"
    fi
    i=$((i + 1))
done
want=$((n * ITERATIONS))
log_info "Completed decodes $completed of $want"
if [ "$completed" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No stability decode completed"
fi
leak1=$(vc_kmemleak_count)
log_info "kmemleak codec-driver report lines before=$leak0 after=$leak1 MemAvailable before=${mem0}kB after=$(mem_available_kb)kB"
if [ "$leak0" != "-" ] && [ "$leak1" != "-" ] && [ "$leak1" -gt "$leak0" ]; then
    test_result_record FAIL "kmemleak reports grew from $leak0 to $leak1 lines naming iris/venus/vidc after $completed decodes, see /sys/kernel/debug/kmemleak"
fi
vc_codec_gate "$EXECUTED"
test_result_finish
