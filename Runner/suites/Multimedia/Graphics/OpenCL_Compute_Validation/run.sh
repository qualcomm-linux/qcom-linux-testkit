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
# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_display.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_opencl.sh"

TESTNAME="OpenCL_Compute_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

ALL_CASES="enumerate matmul_fp32 matmul_fp16 image_matmul_float image_matmul_half fft_1d_radix32 svm_coarse svm_fine buffer_copy"
CASES="$ALL_CASES"
SIZE=128
TIMEOUT=300
COPY_MAX=67108864
FP16_TOL="0.001"
FFT_TOL="0.001"
ICD=""
LOADER="libOpenCL.so.1"

usage() {
    cat <<EOF2
Usage: $0 [options]
Run OpenCL compute kernels (matmul, image matmul, FFT, SVM, buffer copy) on the Adreno GPU.
  --cases <list>     Space or comma separated subset of: $ALL_CASES
  --size <n>         Matmul dimension, multiple of 4 (default 128)
  --timeout <sec>    Per-case timeout (default 300)
  --copy-max <bytes> Largest buffer-copy size (default 67108864)
  --fp16-tol <f>     Relative tolerance for fp16 results (default 0.001)
  --fft-tol <f>      FFT error relative to peak (default 0.001)
  --icd <path>       OpenCL ICD library, default libOpenCL_adreno.so.1
  --loader <lib>     OpenCL loader, default libOpenCL.so.1
EOF2
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$1" in
            --cases) CASES=$(printf '%s' "$2" | tr ',' ' ') ;;
            --size) SIZE="$2" ;;
            --timeout) TIMEOUT="$2" ;;
            --copy-max) COPY_MAX="$2" ;;
            --fp16-tol) FP16_TOL="$2" ;;
            --fft-tol) FFT_TOL="$2" ;;
            --icd) ICD="$2" ;;
            --loader) LOADER="$2" ;;
            *) test_result_finish FAIL "Unknown option=$1" ;;
        esac
        shift 2
    done
}

parse_args "$@"

for ov_num in "$SIZE" "$TIMEOUT" "$COPY_MAX"; do
    case "$ov_num" in
        ''|*[!0-9]*) test_result_finish FAIL "Numeric option has invalid value=$ov_num" ;;
    esac
done
if [ "$SIZE" -lt 4 ] || [ $((SIZE % 4)) -ne 0 ]; then
    test_result_finish FAIL "--size=$SIZE must be a positive multiple of 4"
fi
if [ "$COPY_MAX" -lt 4096 ]; then
    test_result_finish FAIL "--copy-max=$COPY_MAX must be at least 4096"
fi
for ov_case in $CASES; do
    case " $ALL_CASES " in
        *" $ov_case "*) ;;
        *) test_result_finish FAIL "Unknown case=$ov_case, valid: $ALL_CASES" ;;
    esac
done
for ov_f in "$FP16_TOL" "$FFT_TOL"; do
    if ! printf '%s\n' "$ov_f" | grep -Eq '^[0-9]+(\.[0-9]+)?$'; then
        test_result_finish FAIL "Tolerance value=$ov_f is not a decimal number"
    fi
done

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"

opencl_prepare "$LOADER" "$ICD"
case $? in
    0) ;;
    2) test_result_finish FAIL "$OPENCL_SKIP_REASON" ;;
    *) test_result_finish SKIP "$OPENCL_SKIP_REASON" ;;
esac
log_info "[OPENCL] loader=$OPENCL_LOADER_PATH icd=$OPENCL_ICD_PATH source=$OPENCL_ICD_SRC size=$SIZE copy_max=$COPY_MAX cases=$CASES"

KMARK=$(kernel_log_mark 2>/dev/null) || KMARK=""

run_case() {
    rc_name="$1"
    rc_log="$OUT_DIR/$rc_name.log"
    rc_res=$(opencl_client_case "$TIMEOUT" "$rc_log" "$rc_name" --size "$SIZE" \
        --copy-max "$COPY_MAX" --fp16-tol "$FP16_TOL" --fft-tol "$FFT_TOL")
    rc_line=$(grep "^CASE $rc_name " "$rc_log" | tail -n 1)
    if [ -z "$rc_line" ]; then
        opencl_no_verdict_evidence "$rc_name" "$rc_log"
        test_result_record FAIL "$rc_name: $rc_res (client log and GPU kernel lines above)"
        return 0
    fi
    log_file_with_label "$rc_name" "$rc_log" 60
    rc_verdict=$(printf '%s\n' "$rc_line" | awk '{print $3}')
    rc_detail=$(printf '%s\n' "$rc_line" | cut -d' ' -f4-)
    case "$rc_verdict" in
        PASS|FAIL|SKIP) test_result_record "$rc_verdict" "$rc_name: $rc_detail" ;;
        *) test_result_record FAIL "$rc_name: unparsable verdict line '$rc_line'" ;;
    esac
    printf '%s\n' "$rc_verdict" >"$OUT_DIR/$rc_name.verdict"
}

for c in $CASES; do
    run_case "$c"
    if [ "$c" = enumerate ] && [ "$(cat "$OUT_DIR/enumerate.verdict" 2>/dev/null)" != PASS ]; then
        test_result_finish_skip_unless_failed "No usable Adreno OpenCL GPU device, later cases not run"
    fi
done

if [ -n "$KMARK" ] && kernel_log_since "$KMARK" "$OUT_DIR/kernel-window.log"; then
    faults=$(gpu_kernel_log_faults "$OUT_DIR/kernel-window.log")
    if [ -n "$faults" ]; then
        printf '%s\n' "$faults" | head -n 20
        test_result_record FAIL "GPU kernel faults logged during OpenCL run, see $OUT_DIR/kernel-window.log"
    else
        test_result_record PASS "No GPU/KGSL fault in the kernel log window of the run"
    fi
else
    log_info "[OPENCL] kernel log window unavailable, fault scan not performed"
fi

test_result_finish
