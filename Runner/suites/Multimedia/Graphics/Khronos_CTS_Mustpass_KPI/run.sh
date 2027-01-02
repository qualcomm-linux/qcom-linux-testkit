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
TESTNAME="Khronos_CTS_Mustpass_KPI"
KHR_API=vulkan
RES_FILE="$PWD/$TESTNAME.res"
RESULT_DIR="$PWD/results/$TESTNAME/run-$(date '+%Y%m%d-%H%M%S')-$$"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted by a signal"' HUP INT TERM
khr_init_defaults
KHR_ITERATIONS=3
KHR_WARMUP=1
KHR_MAX_WALL_S=""
KHR_MIN_PASS=""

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
  --budget-s SEC         bound of all CTS runs of this suite, warm-up included;
                         no new sample starts that would not fit (default 840)
  --iterations N         iterations or measured samples (default 3)
  --required 0|1         1 turns a missing fixture or hardware stack into FAIL
  --warmup N             discarded warm-up runs (default 1)
  --max-wall-s SEC       optional goal for the median wall time
  --min-pass N           optional goal for the lowest Pass count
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
        --warmup)
            [ $# -ge 2 ] || test_result_finish FAIL "option --warmup needs a value"
            [ -z "$2" ] || KHR_WARMUP="$2"
            shift 2
            ;;
        --max-wall-s)
            [ $# -ge 2 ] || test_result_finish FAIL "option --max-wall-s needs a value"
            [ -z "$2" ] || KHR_MAX_WALL_S="$2"
            shift 2
            ;;
        --min-pass)
            [ $# -ge 2 ] || test_result_finish FAIL "option --min-pass needs a value"
            [ -z "$2" ] || KHR_MIN_PASS="$2"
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

case "$KHR_WARMUP" in
    ''|*[!0-9]*) test_result_finish FAIL "invalid --warmup '$KHR_WARMUP' (non-negative integer)" ;;
esac
case "$KHR_MAX_WALL_S" in
    ''|*[!0-9]*) [ -z "$KHR_MAX_WALL_S" ] || test_result_finish FAIL "invalid --max-wall-s '$KHR_MAX_WALL_S' (integer seconds)" ;;
esac
case "$KHR_MIN_PASS" in
    ''|*[!0-9]*) [ -z "$KHR_MIN_PASS" ] || test_result_finish FAIL "invalid --min-pass '$KHR_MIN_PASS' (integer)" ;;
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
khr_w=0
while [ "$khr_w" -lt "$KHR_WARMUP" ]; do
    khr_w=$((khr_w + 1))
    log_info "[KHR-KPI] warm-up $khr_w/$KHR_WARMUP (discarded)"
    if ! khr_run_once "$RESULT_DIR/warmup-$khr_w"; then
        test_result_finish FAIL "warm-up run invalid, measurement not taken: $KHR_REASON"
    fi
done
mkdir -p "$PWD/results" || test_result_finish FAIL "cannot create $PWD/results"
khr_table="$PWD/results/$TESTNAME.tsv"
printf 'sample\tpass\tnotsupported\twarn\tfail\twall_s\n' >"$khr_table"
: >"$RESULT_DIR/wall.txt"
: >"$RESULT_DIR/pass.txt"
khr_i=1
while [ "$khr_i" -le "$KHR_ITERATIONS" ]; do
    if [ "$khr_i" -gt 1 ] && ! khr_budget_allows "$KHR_WALL_S"; then
        log_warn "[KHR-KPI] run budget: $(khr_budget_left)s left of ${KHR_BUDGET}s, the last sample took ${KHR_WALL_S}s; stopping after $((khr_i - 1)) of $KHR_ITERATIONS samples"
        break
    fi
    if ! khr_run_once "$RESULT_DIR/sample-$khr_i"; then
        test_result_finish FAIL "sample $khr_i invalid: $KHR_REASON"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$khr_i" "$KHR_PASS" "$KHR_NOTSUP" "$KHR_WARN" "$KHR_FAIL" "$KHR_WALL_S" >>"$khr_table"
    printf '%s\n' "$KHR_WALL_S" >>"$RESULT_DIR/wall.txt"
    printf '%s\n' "$KHR_PASS" >>"$RESULT_DIR/pass.txt"
    khr_i=$((khr_i + 1))
done
khr_samples=$((khr_i - 1))
log_info "[KHR-KPI] workload api=$KHR_API caselist=${KHR_CASELIST:-$KHR_CASES} device=\"$KHR_DEVICE_DESC\" kernel=$(uname -r) table=$khr_table"
sed 's/^/[KHR-KPI] /' "$khr_table"
khr_wmin=$(sort -n "$RESULT_DIR/wall.txt" | head -n 1)
khr_wmax=$(sort -n "$RESULT_DIR/wall.txt" | tail -n 1)
khr_wmed=$(khr_median "$RESULT_DIR/wall.txt")
khr_pmin=$(sort -n "$RESULT_DIR/pass.txt" | head -n 1)
log_info "[KHR-KPI] wall_s median=$khr_wmed min=$khr_wmin max=$khr_wmax samples=$khr_samples of $KHR_ITERATIONS pass_count min=$khr_pmin (last sample: pass=$KHR_PASS notsupported=$KHR_NOTSUP warn=$KHR_WARN fail=$KHR_FAIL)"
khr_ok=1
if [ -n "$KHR_MAX_WALL_S" ]; then
    if [ "$(awk -v m="$khr_wmed" -v g="$KHR_MAX_WALL_S" 'BEGIN { print (m + 0 > g + 0) ? 1 : 0 }')" -eq 1 ]; then
        test_result_record FAIL "median wall time ${khr_wmed}s exceeds goal ${KHR_MAX_WALL_S}s"
        khr_ok=0
    fi
fi
if [ -n "$KHR_MIN_PASS" ] && [ "$khr_pmin" -lt "$KHR_MIN_PASS" ]; then
    test_result_record FAIL "lowest Pass count $khr_pmin is below goal $KHR_MIN_PASS"
    khr_ok=0
fi
khr_gpu_fault_check "$khr_mark" "$RESULT_DIR"
if [ $? -eq 1 ]; then
    test_result_record FAIL "GPU driver fault block logged during the measurement, artifact=$RESULT_DIR/kernel-faults.log"
    khr_ok=0
fi
if [ "$khr_ok" -eq 1 ]; then
    test_result_record PASS "KPI measured: wall median=${khr_wmed}s min=${khr_wmin}s max=${khr_wmax}s, pass>=$khr_pmin over $khr_samples of $KHR_ITERATIONS sample(s) after $KHR_WARMUP warm-up"
fi
test_result_finish
