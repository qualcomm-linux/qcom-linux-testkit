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
TESTNAME="GPU_Pixel_Readback_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

BINARY=""
EXPECTED_NODE=""
TIMEOUT="120"

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Validate hardware GPU rendering through expected-pixel readback without a display.
  --binary <value>  Image-provided egl-readback executable, otherwise PATH discovery
  --expected-node <value>  Optional exact render-node expectation for the helper-selected device
  --timeout <value>  Maximum render-helper runtime in seconds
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
            --binary)
                BINARY="$2"
                ;;
            --expected-node)
                EXPECTED_NODE="$2"
                ;;
            --timeout)
                TIMEOUT="$2"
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
# An explicit expectation from the job is an assertion, so its absence fails.
if [ -n "$EXPECTED_NODE" ] && ! awk -v expected="$EXPECTED_NODE" '$1 == expected {found=1} END {exit !found}' "$OUT_DIR/render-nodes.tsv"; then
    test_result_finish FAIL "Expected render device=$EXPECTED_NODE is not a driver-bound render node, inspect $OUT_DIR/render-nodes.tsv"
fi
# The msm DRM driver renders through a render node. On overlay images KGSL
# owns the GPU instead: msm binds display only as the KMS-only msm-kms card
# node and the Adreno EGL renders through /dev/kgsl-3d0.
GPU_PATH=msm
if [ ! -s "$OUT_DIR/render-nodes.tsv" ]; then
    if [ ! -c /dev/kgsl-3d0 ]; then
        test_result_finish SKIP "No driver-bound DRM render device and no KGSL device (/dev/kgsl-3d0), provide a GPU-enabled image"
    fi
    GPU_PATH=kgsl
    {
        printf 'kgsl-node /dev/kgsl-3d0\n'
        if [ -e /sys/class/kgsl/kgsl-3d0/device ]; then
            printf 'kgsl-device %s\n' "$(readlink -f /sys/class/kgsl/kgsl-3d0/device)"
        fi
        if [ -e /sys/class/kgsl/kgsl-3d0/device/driver ]; then
            printf 'kgsl-driver %s\n' "$(readlink -f /sys/class/kgsl/kgsl-3d0/device/driver)"
        fi
    } >"$OUT_DIR/kgsl-device.log"
    log_file_with_label KGSL-device "$OUT_DIR/kgsl-device.log"
fi
# Prefer the image-provided egl-readback helper on the msm path. Without it,
# and always on the KGSL path, render through the bundled GLES2 client on the
# image's libgbm/libEGL/libGLESv2, which performs the same expected-pixel and
# frame-loop checks on an explicit DRM node.
binary_status=1
if [ "$GPU_PATH" = msm ]; then
    binary_status=0
    BINARY=$(test_resolve_executable egl-readback "$BINARY") || binary_status=$?
elif [ -n "$BINARY" ]; then
    log_warn "--binary=$BINARY is not used on the KGSL path, egl-readback has no KMS card-node selection"
fi
READBACK_TOOL=egl-readback
case "$binary_status" in
    0)
        set -- "$BINARY"
        ;;
    1)
        if ! command -v python3 >/dev/null 2>&1 || [ ! -r "$TOOLS/gles_readback.py" ]; then
            test_result_finish SKIP "Neither egl-readback nor python3 with $TOOLS/gles_readback.py is available for the $GPU_PATH GPU path, provision one of them in the image or pass --binary"
        fi
        READBACK_TOOL=gles-readback
        if [ "$GPU_PATH" = kgsl ]; then
            set -- python3 "$TOOLS/gles_readback.py" --device auto --node-type card --driver msm-kms
        else
            set -- python3 "$TOOLS/gles_readback.py" --device "${EXPECTED_NODE:-auto}" --driver msm
        fi
        ;;
    *)
        test_result_finish FAIL "The explicit --binary override is invalid or cannot be made executable"
        ;;
esac
log_info "GPU path=$GPU_PATH readback tool=$READBACK_TOOL command=$*"
if dmesg >"$OUT_DIR/boot-dmesg.log" 2>/dev/null; then
    boot_faults=$(gpu_kernel_log_faults "$OUT_DIR/boot-dmesg.log" | tee "$OUT_DIR/boot-gpu-faults.log" | grep -c . || true)
    log_info "GPU fault lines logged before this test=${boot_faults:-0}, see $OUT_DIR/boot-gpu-faults.log"
fi
# Attribute kernel faults to this render only, earlier boot messages from
# other drivers or test runs are not evidence about it.
if ! log_mark=$(kernel_log_mark); then
    test_result_finish SKIP "GPU health validation needs a readable kernel log (dmesg) around the render"
fi
# The egl-readback helper selects its own MSM device and has no device CLI, so
# validate the node it actually reports instead of claiming a discovered node
# was used. An expected-node value is an assertion, not a routing parameter.
# shellcheck disable=SC2034 # Shared finish invokes the owned-child cleanup.
TEST_RESULT_CLEANUP=bounded_timeout_cancel
trap 'test_result_finish FAIL "GPU readback validation interrupted"' HUP INT TERM
run_with_bounded_timeout "$TIMEOUT" "$@" >"$OUT_DIR/readback.log" 2>&1
helper_status=$?
log_file_with_label GPU-readback "$OUT_DIR/readback.log"
if ! kernel_log_since "$log_mark" "$OUT_DIR/kernel-window.log"; then
    test_result_record FAIL "GPU kernel evidence became unavailable after rendering"
else
    gpu_kernel_log_faults "$OUT_DIR/kernel-window.log" >"$OUT_DIR/gpu-faults.log"
    if [ -s "$OUT_DIR/gpu-faults.log" ]; then
        log_file_with_label GPU-faults "$OUT_DIR/gpu-faults.log"
        test_result_record FAIL "GPU rendering produced kernel GPU faults, inspect $OUT_DIR/gpu-faults.log"
    fi
fi
if [ "$READBACK_TOOL" = gles-readback ] && [ "$helper_status" -eq 2 ]; then
    reason=$(sed -n 's/^gles-readback: SKIP //p' "$OUT_DIR/readback.log" | head -n 1)
    test_result_finish SKIP "GLES readback prerequisite unavailable: ${reason:-see $OUT_DIR/readback.log}"
fi
if [ "$helper_status" -ne 0 ]; then
    test_result_finish FAIL "GPU readback tool=$READBACK_TOOL exited status=$helper_status, inspect $OUT_DIR/readback.log"
fi
if [ "$GPU_PATH" = kgsl ]; then
    selected=$(awk '$1 ~ /^\/dev\/dri\/card[0-9]+:$/ && $2 == "msm-kms" {sub(/:$/, "", $1); print $1}' "$OUT_DIR/readback.log")
    if [ -z "$selected" ] || [ "$(printf '%s\n' "$selected" | awk 'END {print NR}')" -ne 1 ]; then
        test_result_finish FAIL "Readback tool did not identify one msm-kms KMS card node for GBM on the KGSL path, inspect $OUT_DIR/readback.log"
    fi
    # Only KGSL can have executed the render when the process held the KGSL
    # node open and no msm render node exists.
    if ! grep -qx 'gpu-device-fd /dev/kgsl-3d0' "$OUT_DIR/readback.log"; then
        test_result_finish FAIL "The render did not hold /dev/kgsl-3d0 open, the KGSL GPU path is unproven, inspect $OUT_DIR/readback.log"
    fi
    if ! grep -Eiq '^GL_RENDERER .*adreno' "$OUT_DIR/readback.log"; then
        test_result_finish FAIL "The KGSL path renderer is not the Adreno driver, inspect $OUT_DIR/readback.log"
    fi
else
    selected=$(awk '$1 ~ /^\/dev\/dri\/renderD[0-9]+:$/ && $2 == "msm" {sub(/:$/, "", $1); print $1}' "$OUT_DIR/readback.log")
    if [ -z "$selected" ] || ! awk -v selected="$selected" '$1 == selected {found=1} END {exit !found}' "$OUT_DIR/render-nodes.tsv"; then
        test_result_finish FAIL "Readback tool did not identify one discovered MSM render node, inspect $OUT_DIR/readback.log"
    fi
fi
if [ -n "$EXPECTED_NODE" ] && [ "$selected" != "$EXPECTED_NODE" ]; then
    test_result_finish FAIL "Readback rendered on node=$selected instead of expected=$EXPECTED_NODE"
fi
if ! awk '
    /^GL_RENDERER / {
        renderer++
        value=tolower($0)
        if (NF < 2 || value ~ /llvmpipe|softpipe|swrast|swiftshader|lavapipe|software rasterizer/) bad=1
    }
    /^pixel \([0-9]+,[0-9]+\) = [0-9]+ [0-9]+ [0-9]+ [0-9]+$/ {pixels[$2]=1}
    /^[1-9][0-9]* frames in [0-9.]+ s .*last pixel [0-9]+ [0-9]+ [0-9]+$/ {frames++}
    /^(egl|gles)-readback: PASS$/ {complete++}
    /(egl|gles)-readback: FAIL/ {bad=1}
    END {
        for (coordinate in pixels) count++
        exit (bad || renderer != 1 || count < 2 || frames != 1 || complete != 1)
    }
' "$OUT_DIR/readback.log"; then
    test_result_finish FAIL "Hardware renderer, distinct pixel checks or completed frame-loop evidence is missing or failed, inspect $OUT_DIR/readback.log"
fi
renderer=$(sed -n 's/^GL_RENDERER //p' "$OUT_DIR/readback.log")
loop=$(grep -E '^[1-9][0-9]* frames in ' "$OUT_DIR/readback.log")
test_result_record PASS "GPU expected-pixel readback and frame loop completed on path=$GPU_PATH node=$selected renderer=$renderer tool=$READBACK_TOOL ($loop)"

test_result_finish
