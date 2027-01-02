#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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
. "$TOOLS/lib_khronos_cts.sh"
KHR_API=vulkan
khr_prev=""
for khr_arg in "$@"; do
    if [ "$khr_prev" = "--api" ]; then
        KHR_API="$khr_arg"
    fi
    khr_prev="$khr_arg"
done
case "$KHR_API" in
    gles) TESTNAME="Khronos_CTS_Mustpass_GLES" ;;
    *) TESTNAME="Khronos_CTS_Mustpass_Vulkan" ;;
esac
RES_FILE="$PWD/$TESTNAME.res"
RESULT_DIR="$PWD/results/$TESTNAME/run-$(date '+%Y%m%d-%H%M%S')-$$"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted by a signal"' HUP INT TERM
khr_init_defaults

usage() {
    cat <<EOF2
Usage: $0 [options]
  --api vulkan|gles      CTS flavour (default vulkan: deqp-vk, gles: glcts)
  --deqp-bin FILE        deqp-vk or glcts binary (default: the one of the CTS tree)
  --cts-dir DIR          VK-GL-CTS tree pushed to the target (deqp-vk, glcts,
                         vulkan-data/, gl_cts/, mustpass/)
  --app-dir DIR          CTS tree staged by the CI controller (APP_FALLBACK_DIR),
                         used when --cts-dir is not given; else PATH
  --caselist FILE        caselist path, or a list below <tree>/mustpass/ (a
                         mustpass index such as vk-default.txt is expanded)
  --cases LIST           comma separated case globs: filter the caselist, or
                         --deqp-case patterns when no caselist is given
  --surface-type TYPE    auto|pbuffer|window|fbo|screen (default auto)
  --wsi NAME             --deqp-wsi value (Vulkan WSI cases, for example wayland)
  --timeout SEC          bound of one CTS run (default 840)
  --budget-s SEC         bound of all CTS runs of this suite (default 840)
  --required 0|1         1 turns a missing fixture or hardware stack into FAIL
  -h, --help             show this help
EOF2
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --api)
            [ $# -ge 2 ] || test_result_finish FAIL "option --api needs a value"
            [ -z "$2" ] || KHR_API="$2"
            shift 2
            ;;
        *)
            khr_common_opt "$@"
            khr_n=$?
            if [ "$khr_n" -eq 0 ]; then
                usage >&2
                test_result_finish FAIL "unknown option or missing value: $1"
            fi
            shift "$khr_n"
            ;;
    esac
done
case "$KHR_API" in
    vulkan|gles) ;;
    *) test_result_finish FAIL "invalid --api '$KHR_API' (vulkan|gles)" ;;
esac
case "$KHR_REQUIRED" in
    0|1) ;;
    *) test_result_finish FAIL "invalid --required '$KHR_REQUIRED' (0|1)" ;;
esac

mkdir -p "$RESULT_DIR" || test_result_finish FAIL "cannot create $RESULT_DIR"
log_info "[KHR-SELECTION] test=$TESTNAME api=$KHR_API bin=${KHR_BIN:-auto} cts_dir=${KHR_CTS_DIR:-none} app_dir=${KHR_APP_DIR:-none} caselist=${KHR_CASELIST:-none} cases=${KHR_CASES:-none} surface=$KHR_SURFACE wsi=${KHR_WSI:-none} timeout=${KHR_TIMEOUT}s budget=${KHR_BUDGET}s iterations=$KHR_ITERATIONS required=$KHR_REQUIRED"

khr_setup "$RESULT_DIR"
khr_rc=$?
if [ "$khr_rc" -eq 2 ]; then
    test_result_finish FAIL "$KHR_REASON"
elif [ "$khr_rc" -eq 1 ]; then
    test_result_finish_unavailable "$KHR_REQUIRED" "$KHR_REASON"
fi
log_info "[KHR-ENV] surface=$KHR_SURFACE bin=$KHR_BIN device=\"$KHR_DEVICE_DESC\" kernel=$(uname -r)"
khr_mark=$(kernel_log_mark 2>/dev/null || true)
if khr_run_once "$RESULT_DIR/run"; then
    test_result_record PASS "CTS $KHR_API completed on \"$KHR_DEVICE_DESC\": total=$KHR_TOTAL pass=$KHR_PASS notsupported=$KHR_NOTSUP warnings=$KHR_WARN fail=0"
else
    test_result_record FAIL "$KHR_REASON"
fi
khr_gpu_fault_check "$khr_mark" "$RESULT_DIR"
khr_frc=$?
if [ "$khr_frc" -eq 1 ]; then
    test_result_record FAIL "GPU driver fault block logged during the CTS run, artifact=$RESULT_DIR/kernel-faults.log"
fi
test_result_finish
