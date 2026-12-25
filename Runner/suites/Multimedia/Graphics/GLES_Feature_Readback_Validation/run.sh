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
TESTNAME="GLES_Feature_Readback_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

EXPECTED_NODE=""
TIMEOUT="300"
SCENES=""
LOOP_FRAMES="300"

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Validate GLES feature scenes through off-screen rendering and expected-pixel readback.
  --expected-node <value>  Optional exact render-node expectation for the helper-selected device
  --timeout <value>  Maximum scene-client runtime in seconds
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
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

pkg_apply_runtime_dependency_policy
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat awk grep sed tr uname mkdir mktemp date; then
    test_result_finish SKIP "Required shell tools remain unavailable after permitted dependency recovery"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"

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
log_info "GPU path=$GPU_PATH expected scenes=${expected_scenes:-0} command=$*"
# Attribute kernel faults to this render only.
if ! log_mark=$(kernel_log_mark); then
    test_result_finish SKIP "GPU health validation needs a readable kernel log (dmesg) around the render"
fi
# shellcheck disable=SC2034 # Shared finish invokes the owned-child cleanup.
TEST_RESULT_CLEANUP=bounded_timeout_cancel
trap 'test_result_finish FAIL "GLES scene validation interrupted"' HUP INT TERM
run_with_bounded_timeout "$TIMEOUT" "$@" >"$OUT_DIR/scenes.log" 2>&1
helper_status=$?
log_file_with_label GLES-scenes "$OUT_DIR/scenes.log"
if ! kernel_log_since "$log_mark" "$OUT_DIR/kernel-window.log"; then
    test_result_record FAIL "GPU kernel evidence became unavailable after rendering"
else
    gpu_kernel_log_faults "$OUT_DIR/kernel-window.log" >"$OUT_DIR/gpu-faults.log"
    if [ -s "$OUT_DIR/gpu-faults.log" ]; then
        log_file_with_label GPU-faults "$OUT_DIR/gpu-faults.log"
        test_result_record FAIL "GPU rendering produced kernel GPU faults, inspect $OUT_DIR/gpu-faults.log"
    fi
fi
if [ "$helper_status" -eq 2 ]; then
    reason=$(sed -n 's/^gles-scenes: SKIP //p' "$OUT_DIR/scenes.log" | head -n 1)
    test_result_finish_skip_unless_failed "GLES scene prerequisite unavailable: ${reason:-see $OUT_DIR/scenes.log}"
fi
if [ "$helper_status" -gt 2 ]; then
    test_result_finish FAIL "GLES scene client exited status=$helper_status (125 invalid, 124 timeout $TIMEOUT s), inspect $OUT_DIR/scenes.log"
fi
if [ "$GPU_PATH" = kgsl ]; then
    selected=$(awk '$1 ~ /^\/dev\/dri\/card[0-9]+:$/ && $2 == "msm-kms" {sub(/:$/, "", $1); print $1}' "$OUT_DIR/scenes.log")
    if [ -z "$selected" ] || [ "$(printf '%s\n' "$selected" | awk 'END {print NR}')" -ne 1 ]; then
        test_result_finish FAIL "Scene client did not identify one msm-kms KMS card node on the KGSL path, inspect $OUT_DIR/scenes.log"
    fi
    if ! grep -qx 'gpu-device-fd /dev/kgsl-3d0' "$OUT_DIR/scenes.log"; then
        test_result_finish FAIL "The render did not hold /dev/kgsl-3d0 open, the KGSL GPU path is unproven, inspect $OUT_DIR/scenes.log"
    fi
    if ! grep -Eiq '^GL_RENDERER .*adreno' "$OUT_DIR/scenes.log"; then
        test_result_finish FAIL "The KGSL path renderer is not the Adreno driver, inspect $OUT_DIR/scenes.log"
    fi
else
    selected=$(awk '$1 ~ /^\/dev\/dri\/renderD[0-9]+:$/ && $2 == "msm" {sub(/:$/, "", $1); print $1}' "$OUT_DIR/scenes.log")
    if [ -z "$selected" ] || ! awk -v selected="$selected" '$1 == selected {found=1} END {exit !found}' "$OUT_DIR/render-nodes.tsv"; then
        test_result_finish FAIL "Scene client did not identify one discovered MSM render node, inspect $OUT_DIR/scenes.log"
    fi
fi
if [ -n "$EXPECTED_NODE" ] && [ "$GPU_PATH" = msm ] && [ "$selected" != "$EXPECTED_NODE" ]; then
    test_result_finish FAIL "Scenes rendered on node=$selected instead of expected=$EXPECTED_NODE"
fi
if ! awk '
    /^GL_RENDERER / {
        renderer++
        value=tolower($0)
        if (NF < 2 || value ~ /llvmpipe|softpipe|swrast|swiftshader|lavapipe|software rasterizer/) bad=1
    }
    END { exit (bad || renderer != 1) }
' "$OUT_DIR/scenes.log"; then
    test_result_finish FAIL "Renderer line is missing or names a software renderer, inspect $OUT_DIR/scenes.log"
fi
renderer=$(sed -n 's/^GL_RENDERER //p' "$OUT_DIR/scenes.log")
version=$(sed -n 's/^GL_VERSION //p' "$OUT_DIR/scenes.log")
log_info "path=$GPU_PATH node=$selected renderer=$renderer version=$version"
grep '^scene ' "$OUT_DIR/scenes.log" >"$OUT_DIR/scenes.tsv" || true
found_scenes=$(grep -c . "$OUT_DIR/scenes.tsv" || true)
while read -r tag scene_name scene_status scene_detail; do
    [ "$tag" = scene ] || continue
    case "$scene_status" in
        PASS|FAIL|SKIP)
            test_result_record "$scene_status" "scene $scene_name: ${scene_detail:-no detail}"
            ;;
        *)
            test_result_record FAIL "scene $scene_name reported unknown status=$scene_status"
            ;;
    esac
done <"$OUT_DIR/scenes.tsv"
if [ "${found_scenes:-0}" -ne "${expected_scenes:-0}" ]; then
    test_result_record FAIL "Scene client reported $found_scenes scene lines, expected ${expected_scenes:-0}, inspect $OUT_DIR/scenes.log"
fi
if [ "$helper_status" -ne 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_record FAIL "Scene client exited status=$helper_status without a failing scene, inspect $OUT_DIR/scenes.log"
fi
if ! grep -qx 'gles-scenes: PASS' "$OUT_DIR/scenes.log" && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_record FAIL "Scene client did not print its final PASS line, inspect $OUT_DIR/scenes.log"
fi
log_info "scene summary passed=$TEST_RESULT_PASS_COUNT failed=$TEST_RESULT_FAIL_COUNT skipped=$TEST_RESULT_SKIP_COUNT, table $OUT_DIR/scenes.tsv"

test_result_finish
