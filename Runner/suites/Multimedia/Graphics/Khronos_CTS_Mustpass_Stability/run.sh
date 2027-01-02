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
TESTNAME="Khronos_CTS_Mustpass_Stability"
KHR_API=vulkan
RES_FILE="$PWD/$TESTNAME.res"
RESULT_DIR="$PWD/results/$TESTNAME/run-$(date '+%Y%m%d-%H%M%S')-$$"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted by a signal"' HUP INT TERM
khr_init_defaults
KHR_ITERATIONS=3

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
  --budget-s SEC         bound of all CTS runs of this suite; no new iteration
                         starts that would not fit (default 840)
  --iterations N         iterations or measured samples (default 3)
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
khr_mem_start="$(awk '/^MemAvailable/ {print $2}' /proc/meminfo 2>/dev/null)kB"
khr_i=1
khr_bad=0
khr_cut=0
while [ "$khr_i" -le "$KHR_ITERATIONS" ]; do
    if [ "$khr_i" -gt 1 ] && ! khr_budget_allows "$KHR_WALL_S"; then
        log_warn "[KHR-ITER] run budget: $(khr_budget_left)s left of ${KHR_BUDGET}s, the last iteration took ${KHR_WALL_S}s; stopping after $((khr_i - 1)) of $KHR_ITERATIONS iterations"
        khr_cut=1
        break
    fi
    log_info "[KHR-ITER] iteration=$khr_i/$KHR_ITERATIONS $(grep -E '^MemAvailable' /proc/meminfo 2>/dev/null | tr -s ' ')"
    if ! khr_run_once "$RESULT_DIR/iter-$khr_i"; then
        test_result_record FAIL "iteration $khr_i: $KHR_REASON"
        khr_bad=1
        break
    fi
    sort "$KHR_TSV" >"$RESULT_DIR/iter-$khr_i/results.sorted"
    if [ "$khr_i" -eq 1 ]; then
        cp "$RESULT_DIR/iter-1/results.sorted" "$RESULT_DIR/baseline.sorted"
    elif ! diff "$RESULT_DIR/baseline.sorted" "$RESULT_DIR/iter-$khr_i/results.sorted" >"$RESULT_DIR/iter-$khr_i/diff.txt"; then
        head -n 30 "$RESULT_DIR/iter-$khr_i/diff.txt" | sed 's/^/[KHR-DIFF] /'
        test_result_record FAIL "iteration $khr_i differs from iteration 1 ($(grep -c '^[<>]' "$RESULT_DIR/iter-$khr_i/diff.txt") differing result lines)"
        khr_bad=1
        break
    fi
    log_info "[KHR-ITER] iteration=$khr_i identical-to-baseline total=$KHR_TOTAL pass=$KHR_PASS wall=${KHR_WALL_S}s"
    khr_i=$((khr_i + 1))
done
khr_done=$((khr_i - 1))
if [ "$khr_bad" -eq 0 ] && [ "$khr_done" -lt 2 ] && [ "$KHR_ITERATIONS" -ge 2 ]; then
    test_result_record FAIL "the ${KHR_BUDGET}s run budget fits only $khr_done iteration of the caselist (${KHR_WALL_S}s each), so no repeatability comparison is possible: the caselist and --budget-s conflict, shorten the caselist or raise --budget-s"
elif [ "$khr_bad" -eq 0 ]; then
    khr_note=""
    [ "$khr_cut" -eq 0 ] || khr_note=" (stopped at the ${KHR_BUDGET}s run budget, $KHR_ITERATIONS requested)"
    test_result_record PASS "$khr_done iteration(s) of the caselist produced identical per-case results (total=$KHR_TOTAL pass=$KHR_PASS)$khr_note"
fi
khr_stray=""
if command -v pgrep >/dev/null 2>&1; then
    khr_stray=$(pgrep -x "$(basename "$KHR_BIN")" 2>/dev/null | tr '\n' ' ')
fi
if [ -n "$khr_stray" ]; then
    test_result_record FAIL "CTS process still running after the last iteration: pid(s) $khr_stray"
fi
if [ "$KHR_API" = vulkan ]; then
    khr_dev_ok=0
    khr_vulkan_device_check "$RESULT_DIR/vulkaninfo-end.log" || khr_dev_ok=1
else
    khr_dev_ok=0
    khr_gles_device_check "$RESULT_DIR/eglinfo-end.log" || khr_dev_ok=1
fi
if [ "$khr_dev_ok" -ne 0 ]; then
    test_result_record FAIL "hardware $KHR_API device no longer reported after $khr_done iteration(s)"
fi
khr_gpu_fault_check "$khr_mark" "$RESULT_DIR"
khr_fault_rc=$?
if [ "$khr_fault_rc" -eq 1 ]; then
    test_result_record FAIL "GPU driver fault block logged during the iterations, artifact=$RESULT_DIR/kernel-faults.log"
elif [ "$khr_fault_rc" -eq 2 ]; then
    log_warn "[KHR-KERNEL] kernel log unavailable: GPU faults during the iterations could not be ruled out"
fi
log_info "[KHR-HEALTH] MemAvailable start=${khr_mem_start} end=$(awk '/^MemAvailable/ {print $2}' /proc/meminfo 2>/dev/null)kB (printed, not gated: no healthy-target data for a tolerance)"
test_result_finish
