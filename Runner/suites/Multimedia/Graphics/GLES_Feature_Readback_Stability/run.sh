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
TESTNAME="GLES_Feature_Readback_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

EXPECTED_NODE=""
TIMEOUT="300"
SCENES=""
LOOP_FRAMES="300"
ITERATIONS="5"
MAX_RSS_GROWTH_KB=""

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
  --iterations <value>  Passes of the scene matrix inside one client process
  --max-rss-growth-kb <value>  Optional RSS growth goal over the first pass, unset only logs RSS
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
            --iterations)
                ITERATIONS="$2"
                ;;
            --max-rss-growth-kb)
                MAX_RSS_GROWTH_KB="$2"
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

if ! printf '%s\n' "$ITERATIONS" | grep -Eq '^[1-9][0-9]{0,3}$'; then
    test_result_finish FAIL "--iterations must be a positive integer of at most four digits"
fi
if [ -n "$MAX_RSS_GROWTH_KB" ] && ! printf '%s\n' "$MAX_RSS_GROWTH_KB" | grep -Eq '^[0-9]{1,9}$'; then
    test_result_finish FAIL "--max-rss-growth-kb must be a non-negative integer"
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
set -- "$@" --iterations "$ITERATIONS"
if [ -n "$SCENES" ]; then
    set -- "$@" --scenes "$SCENES"
fi
log_info "GPU path=$GPU_PATH command=$*"
if ! log_mark=$(kernel_log_mark); then
    test_result_finish SKIP "GPU health validation needs a readable kernel log (dmesg) around the render"
fi
# shellcheck disable=SC2034 # Shared finish invokes the owned-child cleanup.
TEST_RESULT_CLEANUP=bounded_timeout_cancel
trap 'test_result_finish FAIL "GLES stability validation interrupted"' HUP INT TERM
run_with_bounded_timeout "$TIMEOUT" "$@" >"$OUT_DIR/scenes.log" 2>&1
helper_status=$?
log_file_with_label GLES-stability "$OUT_DIR/scenes.log"
fault_window
if [ "$helper_status" -eq 2 ]; then
    reason=$(sed -n 's/^gles-scenes: SKIP //p' "$OUT_DIR/scenes.log" | head -n 1)
    test_result_finish_skip_unless_failed "GLES scene prerequisite unavailable: ${reason:-see $OUT_DIR/scenes.log}"
fi
if [ "$helper_status" -gt 2 ]; then
    test_result_finish FAIL "GLES scene client exited status=$helper_status (124 timeout $TIMEOUT s), inspect $OUT_DIR/scenes.log"
fi
if why=$(check_identity "$OUT_DIR/scenes.log"); then
    :
else
    test_result_finish FAIL "Identity check failed: $why, inspect $OUT_DIR/scenes.log"
fi
grep '^iteration ' "$OUT_DIR/scenes.log" >"$OUT_DIR/iterations.tsv" || true
done_iterations=$(grep -c . "$OUT_DIR/iterations.tsv" || true)
failed_scenes=$(grep -c '^scene .* FAIL ' "$OUT_DIR/scenes.log" || true)
if [ "${failed_scenes:-0}" -ne 0 ]; then
    first=$(grep -m 1 '^scene .* FAIL ' "$OUT_DIR/scenes.log")
    test_result_record FAIL "$failed_scenes scene run(s) failed, first: $first"
fi
if [ "${done_iterations:-0}" -ne "$ITERATIONS" ]; then
    test_result_record FAIL "Client completed $done_iterations of $ITERATIONS iterations, inspect $OUT_DIR/scenes.log"
fi
passes=$(grep -c '^scene .* PASS ' "$OUT_DIR/scenes.log" || true)
if [ "${passes:-0}" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "No scene could run in any iteration"
fi
# The open fd count after the first pass (lazy driver state is set up) is the
# baseline, any later pass holding more descriptors is a leak.
base_fds=$(awk 'NR == 1 {sub(/fds=/, "", $3); print $3}' "$OUT_DIR/iterations.tsv")
base_rss=$(awk 'NR == 1 {sub(/rss_kb=/, "", $4); print $4}' "$OUT_DIR/iterations.tsv")
while read -r tag number fdfield rssfield rest; do
    [ "$tag" = iteration ] || continue
    fds=${fdfield#fds=}
    rss=${rssfield#rss_kb=}
    log_info "iteration $number fds=$fds (baseline ${base_fds:-?}) rss_kb=$rss (baseline ${base_rss:-?}) $rest"
    if [ -n "$base_fds" ] && [ "$fds" -gt "$base_fds" ]; then
        test_result_record FAIL "iteration $number holds $fds descriptors, baseline after iteration 1 is $base_fds"
    fi
    if [ -n "$MAX_RSS_GROWTH_KB" ] && [ -n "$base_rss" ] && [ "$rss" -gt $((base_rss + MAX_RSS_GROWTH_KB)) ]; then
        test_result_record FAIL "iteration $number RSS ${rss} kB exceeds baseline ${base_rss} kB by more than $MAX_RSS_GROWTH_KB kB"
    fi
done <"$OUT_DIR/iterations.tsv"
if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_record PASS "$ITERATIONS iterations, $passes scene passes, no scene failure, no descriptor growth, no GPU fault"
fi
test_result_finish
