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
. "$TOOLS/lib_display.sh"
TESTNAME="GLES_Feature_Readback_Concurrency"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

EXPECTED_NODE=""
TIMEOUT="300"
SCENES=""
LOOP_FRAMES="300"
CONCURRENCY="4"

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
  --concurrency <value>  Number of overlapping scene-client processes (2 to 16)
  --expected-node <value>  Optional exact render-node expectation for the helper-selected device
  --timeout <value>  Maximum runtime of one scene-client process in seconds
  --scenes <value>  Comma separated scene names, default every scene
  --loop-frames <value>  Frames of the per-frame colour triangle scene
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
            --expected-node)
                EXPECTED_NODE="$2"
                ;;
            --timeout)
                TIMEOUT="$2"
                ;;
            --scenes)
                SCENES="$2"
                ;;
            --loop-frames)
                LOOP_FRAMES="$2"
                ;;
            --concurrency)
                CONCURRENCY="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

check_identity() {
    # check_identity <log>: msm/KGSL identity and hardware renderer of one client log.
    ci_log="$1"
    if [ "$GPU_PATH" = kgsl ]; then
        selected=$(awk '$1 ~ /^\/dev\/dri\/card[0-9]+:$/ && $2 == "msm-kms" {sub(/:$/, "", $1); print $1}' "$ci_log")
        if [ -z "$selected" ] || [ "$(printf '%s\n' "$selected" | awk 'END {print NR}')" -ne 1 ]; then
            echo "no single msm-kms card node"
            return 1
        fi
        if ! grep -qx 'gpu-device-fd /dev/kgsl-3d0' "$ci_log"; then
            echo "/dev/kgsl-3d0 not held open"
            return 1
        fi
        if ! grep -Eiq '^GL_RENDERER .*adreno' "$ci_log"; then
            echo "renderer is not Adreno"
            return 1
        fi
    else
        selected=$(awk '$1 ~ /^\/dev\/dri\/renderD[0-9]+:$/ && $2 == "msm" {sub(/:$/, "", $1); print $1}' "$ci_log")
        if [ -z "$selected" ] || ! awk -v selected="$selected" '$1 == selected {found=1} END {exit !found}' "$OUT_DIR/render-nodes.tsv"; then
            echo "no discovered msm render node"
            return 1
        fi
        if [ -n "$EXPECTED_NODE" ] && [ "$selected" != "$EXPECTED_NODE" ]; then
            echo "rendered on $selected instead of $EXPECTED_NODE"
            return 1
        fi
    fi
    if ! awk '
        /^GL_RENDERER / {
            renderer++
            value=tolower($0)
            if (NF < 2 || value ~ /llvmpipe|softpipe|swrast|swiftshader|lavapipe|software rasterizer/) bad=1
        }
        END { exit (bad || renderer != 1) }
    ' "$ci_log"; then
        echo "renderer line missing or software renderer"
        return 1
    fi
    return 0
}

fault_window() {
    if ! kernel_log_since "$log_mark" "$OUT_DIR/kernel-window.log"; then
        test_result_record FAIL "GPU kernel evidence became unavailable after rendering"
    else
        gpu_kernel_log_faults "$OUT_DIR/kernel-window.log" >"$OUT_DIR/gpu-faults.log"
        if [ -s "$OUT_DIR/gpu-faults.log" ]; then
            log_file_with_label GPU-faults "$OUT_DIR/gpu-faults.log"
            test_result_record FAIL "GPU rendering produced kernel GPU faults, inspect $OUT_DIR/gpu-faults.log"
        fi
    fi
}

parse_args "$@"

pkg_apply_runtime_dependency_policy
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat awk grep sed tr uname mkdir mktemp date; then
    test_result_finish SKIP "Required shell tools remain unavailable after permitted dependency recovery"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"

if ! printf '%s\n' "$CONCURRENCY" | grep -Eq '^([2-9]|1[0-6])$'; then
    test_result_finish FAIL "--concurrency must be an integer from 2 to 16 (overlap needs at least two clients)"
fi
if ! printf '%s\n' "$TIMEOUT" | grep -Eq '^[1-9][0-9]{0,8}$'; then
    test_result_finish FAIL "--timeout must be a positive decimal integer of at most nine digits"
fi
if ! printf '%s\n' "$LOOP_FRAMES" | grep -Eq '^[1-9][0-9]{0,5}$'; then
    test_result_finish FAIL "--loop-frames must be a positive decimal integer of at most six digits"
fi
if [ -n "$SCENES" ] && ! printf '%s\n' "$SCENES" | grep -Eq '^[a-z0-9_]+(,[a-z0-9_]+)*$'; then
    test_result_finish FAIL "--scenes must be a comma separated list of scene names"
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies readlink; then
    test_result_finish SKIP "Render-node identity requires image-provided readlink"
fi
if [ -n "$EXPECTED_NODE" ]; then
    case "$EXPECTED_NODE" in
        /dev/dri/renderD*)
            suffix=${EXPECTED_NODE#/dev/dri/renderD}
            case "$suffix" in
                ''|*[!0-9]*)
                    test_result_finish FAIL "--expected-node must name one /dev/dri/renderD<number> device"
                    ;;
            esac
            ;;
        *)
            test_result_finish FAIL "--expected-node must name one /dev/dri/renderD<number> device"
            ;;
    esac
fi
: >"$OUT_DIR/render-nodes.tsv"
for node in /sys/class/drm/renderD*; do
    [ -e "$node/device/driver" ] || continue
    name=${node##*/}
    [ -c "/dev/dri/$name" ] || continue
    printf '/dev/dri/%s %s\n' "$name" "$(readlink -f "$node/device/driver")" >>"$OUT_DIR/render-nodes.tsv"
done
if [ -n "$EXPECTED_NODE" ] && ! awk -v expected="$EXPECTED_NODE" '$1 == expected {found=1} END {exit !found}' "$OUT_DIR/render-nodes.tsv"; then
    test_result_finish FAIL "Expected render device=$EXPECTED_NODE is not a driver-bound render node, inspect $OUT_DIR/render-nodes.tsv"
fi
# msm render node on the base image, KGSL plus the msm-kms card node on overlay.
GPU_PATH=msm
if [ ! -s "$OUT_DIR/render-nodes.tsv" ]; then
    if [ ! -c /dev/kgsl-3d0 ]; then
        test_result_finish SKIP "No driver-bound DRM render device and no KGSL device (/dev/kgsl-3d0), provide a GPU-enabled image"
    fi
    GPU_PATH=kgsl
fi
if ! command -v python3 >/dev/null 2>&1 || [ ! -r "$TOOLS/gles_feature_scenes.py" ] || [ ! -r "$TOOLS/gles_readback.py" ]; then
    test_result_finish SKIP "python3 with $TOOLS/gles_feature_scenes.py and gles_readback.py is required for the scene client"
fi
if [ "$GPU_PATH" = kgsl ]; then
    set -- python3 "$TOOLS/gles_feature_scenes.py" --device auto --node-type card --driver msm-kms
else
    set -- python3 "$TOOLS/gles_feature_scenes.py" --device "${EXPECTED_NODE:-auto}" --driver msm
fi
set -- "$@" --loop-frames "$LOOP_FRAMES"
if [ -n "$SCENES" ]; then
    set -- "$@" --scenes "$SCENES"
    expected_scenes=$(printf '%s\n' "$SCENES" | awk -F, '{print NF}')
else
    expected_scenes=$(python3 "$TOOLS/gles_feature_scenes.py" --list 2>/dev/null | grep -c . || true)
fi
log_info "GPU path=$GPU_PATH command=$*"
if ! log_mark=$(kernel_log_mark); then
    test_result_finish SKIP "GPU health validation needs a readable kernel log (dmesg) around the render"
fi
# shellcheck disable=SC2034 # Shared finish invokes the owned-child cleanup.
TEST_RESULT_CLEANUP=conc_cleanup
CONC_PIDS=""
conc_cleanup() {
    for cc_pid in $CONC_PIDS; do
        kill "$cc_pid" 2>/dev/null || true
    done
    return 0
}
trap 'test_result_finish FAIL "GLES concurrency validation interrupted"' HUP INT TERM
if command -v timeout >/dev/null 2>&1; then
    set -- timeout "$TIMEOUT" "$@"
else
    log_warn "timeout command absent, clients run unbounded"
fi
# now_stamp: nanosecond epoch when date supports %N, else seconds.
now_stamp() {
    ns_v=$(date +%s%N 2>/dev/null)
    case "$ns_v" in
        ''|*[!0-9]*) ns_v=$(date +%s) ;;
    esac
    printf '%s\n' "$ns_v"
}
# run_worker <n> <command...>: run one client and record its start/end stamps.
run_worker() {
    rw_n="$1"
    shift
    now_stamp >"$OUT_DIR/worker-$rw_n.start"
    "$@" >"$OUT_DIR/worker-$rw_n.log" 2>&1
    rw_rc=$?
    now_stamp >"$OUT_DIR/worker-$rw_n.end"
    return "$rw_rc"
}
worker=1
while [ "$worker" -le "$CONCURRENCY" ]; do
    run_worker "$worker" "$@" &
    CONC_PIDS="$CONC_PIDS $!"
    worker=$((worker + 1))
done
log_info "started $CONCURRENCY overlapping clients pids:$CONC_PIDS"
worker=1
for cc_pid in $CONC_PIDS; do
    wait "$cc_pid"
    printf '%s %s\n' "$worker" "$?" >>"$OUT_DIR/worker-status.tsv"
    worker=$((worker + 1))
done
CONC_PIDS=""
fault_window
# Overlap proof: the latest start must precede the earliest end.
: >"$OUT_DIR/worker-times.tsv"
worker=1
while [ "$worker" -le "$CONCURRENCY" ]; do
    printf '%s %s %s\n' "$worker" "$(cat "$OUT_DIR/worker-$worker.start" 2>/dev/null)" "$(cat "$OUT_DIR/worker-$worker.end" 2>/dev/null)" >>"$OUT_DIR/worker-times.tsv"
    worker=$((worker + 1))
done
log_info "worker start/end stamps (worker start end):"
cat "$OUT_DIR/worker-times.tsv"
overlap_summary=$(awk '{ if (NR == 1 || $2 + 0 > ms) ms = $2 + 0; if (NR == 1 || $3 + 0 < me) me = $3 + 0 } END { printf "max_start=%s min_end=%s", ms, me }' "$OUT_DIR/worker-times.tsv")
if awk 'NF != 3 || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ {bad=1} END {exit !bad}' "$OUT_DIR/worker-times.tsv"; then
    test_result_record FAIL "worker start/end stamps missing, cannot prove overlap, inspect $OUT_DIR/worker-times.tsv"
elif awk '{ if (NR == 1 || $2 + 0 > ms) ms = $2 + 0; if (NR == 1 || $3 + 0 < me) me = $3 + 0; if (length($2) < 13) sec = 1 } END { if (sec) exit !(ms <= me); exit !(ms < me) }' "$OUT_DIR/worker-times.tsv"; then
    if awk '{ if (length($2) < 13) f = 1 } END { exit !f }' "$OUT_DIR/worker-times.tsv"; then
        log_warn "date has no nanosecond support, overlap judged at one-second resolution (start <= end)"
    fi
    log_info "clients overlapped: $overlap_summary"
else
    test_result_record FAIL "clients did not overlap ($overlap_summary), run was sequential, raise --loop-frames, inspect $OUT_DIR/worker-times.tsv"
fi
worker=1
while [ "$worker" -le "$CONCURRENCY" ]; do
    wlog="$OUT_DIR/worker-$worker.log"
    wstatus=$(awk -v w="$worker" '$1 == w {print $2}' "$OUT_DIR/worker-status.tsv")
    log_file_with_label "GLES-worker-$worker" "$wlog"
    if [ "$wstatus" = 2 ]; then
        reason=$(sed -n 's/^gles-scenes: SKIP //p' "$wlog" | head -n 1)
        test_result_finish_skip_unless_failed "GLES prerequisite unavailable in worker $worker: ${reason:-see $wlog}"
    fi
    if why=$(check_identity "$wlog"); then
        :
    else
        test_result_record FAIL "worker $worker identity check failed: $why, inspect $wlog"
    fi
    grep '^scene ' "$wlog" | awk '{print $2, $3}' >"$OUT_DIR/worker-$worker.scenes"
    count=$(grep -c . "$OUT_DIR/worker-$worker.scenes" || true)
    nfail=$(grep -c ' FAIL$' "$OUT_DIR/worker-$worker.scenes" || true)
    if [ "${wstatus:-x}" != 0 ] || [ "${count:-0}" -ne "$expected_scenes" ] || [ "${nfail:-0}" -ne 0 ]; then
        test_result_record FAIL "worker $worker exit=${wstatus:-none} scenes=${count:-0}/$expected_scenes failed=${nfail:-0}, inspect $wlog"
    elif [ "$worker" -eq 1 ]; then
        cp "$OUT_DIR/worker-1.scenes" "$OUT_DIR/reference.scenes"
        test_result_record PASS "worker 1 matched $count scenes"
    elif ! cmp -s "$OUT_DIR/reference.scenes" "$OUT_DIR/worker-$worker.scenes"; then
        test_result_record FAIL "worker $worker scene verdicts differ from worker 1, compare $OUT_DIR/worker-1.scenes and worker-$worker.scenes"
    else
        test_result_record PASS "worker $worker matched $count scenes, verdicts equal to worker 1"
    fi
    worker=$((worker + 1))
done
test_result_finish
