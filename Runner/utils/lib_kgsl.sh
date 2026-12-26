#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Shared driver for the KGSL_GPU_Memory_* suites. The suites differ only in the
# client mode and defaults, the KGSL UAPI work is done by kgsl_uapi_client.py.
# Needs functestlib.sh and lib_display.sh (gpu_kernel_log_faults) sourced first.

# kgsl_usage <suite-description> <option>...
# Print the options a suite accepts, with their defaults.
kgsl_usage() {
    ku_desc=$1
    shift
    printf 'Usage: %s [options]\n%s\n' "$0" "$ku_desc"
    for ku_opt in "$@"; do
        case "$ku_opt" in
            device) printf '  --device <path>        KGSL node (default %s)\n' "$KGSL_DEVICE" ;;
            timeout) printf '  --timeout <seconds>    Bound for the whole client run (default %s)\n' "$KGSL_TIMEOUT" ;;
            iterations) printf '  --iterations <n>       Cycles (default %s)\n' "$KGSL_ITERATIONS" ;;
            duration) printf '  --duration <seconds>   Time cap, 0 = none (default %s)\n' "$KGSL_DURATION" ;;
            workers) printf '  --workers <n>          Allocator threads, 0 = one per CPU, max 16 (default %s)\n' "$KGSL_WORKERS" ;;
            samples) printf '  --samples <n>          Measured samples per size (default %s)\n' "$KGSL_SAMPLES" ;;
            warmup) printf '  --warmup <n>           Warm-up cycles per size (default %s)\n' "$KGSL_WARMUP" ;;
            max-median-us) printf '  --max-median-us <us>   Optional alloc+map median goal, 0 = report only (default %s)\n' "$KGSL_MAX_MEDIAN_US" ;;
        esac
    done
}

# kgsl_parse_args <allowed-options> -- <arguments>...
# Parse "--name value" options into KGSL_* variables. Unknown options, missing
# values and non-numeric numbers finish FAIL (the .res is published).
kgsl_parse_args() {
    kpa_allowed=$1
    shift
    kpa_usage=$1
    shift
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            # shellcheck disable=SC2086 # option names are single words
            kgsl_usage "$kpa_usage" $kpa_allowed
            test_result_finish SKIP "Help requested, no test executed"
        fi
        kpa_name=${1#--}
        case " $kpa_allowed " in
            *" $kpa_name "*) ;;
            *) test_result_finish FAIL "Unknown option=$1" ;;
        esac
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$2" in
            --*) test_result_finish FAIL "Missing value for $1 before option=$2" ;;
        esac
        case "$kpa_name" in
            device) KGSL_DEVICE=$2 ;;
            timeout|iterations|duration|workers|samples|warmup|max-median-us)
                case "$2" in
                    ''|*[!0-9]*) test_result_finish FAIL "$1 must be a non-negative decimal integer, got '$2'" ;;
                esac
                case "$kpa_name" in
                    timeout) KGSL_TIMEOUT=$2 ;;
                    iterations) KGSL_ITERATIONS=$2 ;;
                    duration) KGSL_DURATION=$2 ;;
                    workers) KGSL_WORKERS=$2 ;;
                    samples) KGSL_SAMPLES=$2 ;;
                    warmup) KGSL_WARMUP=$2 ;;
                    max-median-us) KGSL_MAX_MEDIAN_US=$2 ;;
                esac
                ;;
        esac
        shift 2
    done
    if [ "${KGSL_TIMEOUT:-0}" -lt 1 ] || [ "${KGSL_ITERATIONS:-1}" -lt 1 ] ||
       [ "${KGSL_SAMPLES:-1}" -lt 1 ]; then
        test_result_finish FAIL "--timeout, --iterations and --samples must be at least 1"
    fi
}

# kgsl_run <mode> <testname> <client-dir>
# Run the client in <mode>, record each CASE line as one testcase result, keep
# KPI rows in a table, gate on the GPU kernel log window, then finish.
kgsl_run() {
    kr_mode=$1
    kr_test=$2
    kr_client=$3/kgsl_uapi_client.py
    if ! command -v python3 >/dev/null 2>&1; then
        test_result_finish SKIP "python3 is not installed, the bundled KGSL UAPI client cannot run"
    fi
    if [ ! -r "$kr_client" ]; then
        test_result_finish FAIL "Bundled client missing: $kr_client"
    fi
    if [ ! -c "$KGSL_DEVICE" ]; then
        test_result_finish SKIP "$KGSL_DEVICE is absent, KGSL is not driving the GPU (base image: msm DRM owns it), run on the overlay image"
    fi
    OUT_DIR=$(test_create_run_directory "$PWD/results/$kr_test") ||
        test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"
    if ! kr_mark=$(kernel_log_mark); then
        test_result_finish SKIP "Kernel log is unreadable, GPU fault evidence cannot be gated"
    fi
    log_info "$kr_test: mode=$kr_mode device=$KGSL_DEVICE timeout=${KGSL_TIMEOUT}s iterations=$KGSL_ITERATIONS duration=$KGSL_DURATION workers=$KGSL_WORKERS samples=$KGSL_SAMPLES warmup=$KGSL_WARMUP goal_us=$KGSL_MAX_MEDIAN_US evidence=$OUT_DIR"
    # shellcheck disable=SC2034 # Shared finish invokes the owned-child cleanup.
    TEST_RESULT_CLEANUP=bounded_timeout_cancel
    trap 'test_result_finish FAIL "KGSL GPU memory suite interrupted"' HUP INT TERM

    # Readiness: open, KGSL_PROP_VERSION and one 4K alloc/free must return
    # within 60 s, so a client blocked in the driver costs that bound instead
    # of the whole --timeout, and its kernel wait state is shown.
    kr_probe_timeout=60
    if [ "$kr_probe_timeout" -gt "$KGSL_TIMEOUT" ]; then
        kr_probe_timeout=$KGSL_TIMEOUT
    fi
    run_with_bounded_timeout_capture "$kr_probe_timeout" "$OUT_DIR/probe-state.log" \
        python3 "$kr_client" --mode probe --device "$KGSL_DEVICE" >"$OUT_DIR/probe.log" 2>&1
    kr_status=$?
    log_file_with_label KGSL-probe "$OUT_DIR/probe.log"
    if [ "$kr_status" -ne 0 ]; then
        kr_result=$(sed -n 's/^RESULT //p' "$OUT_DIR/probe.log" | tail -n 1)
        case "$kr_result" in
            "SKIP "*) test_result_finish SKIP "${kr_result#SKIP }" ;;
        esac
        if [ "$kr_status" -eq 124 ] || [ "$kr_status" -eq 125 ]; then
            bounded_timeout_log_wait_state KGSL-probe-wait "$OUT_DIR/probe-state.log"
            kr_step=$(sed -n 's/^INFO step //p' "$OUT_DIR/probe.log" | tail -n 1)
            test_result_finish FAIL "KGSL readiness probe did not return within ${kr_probe_timeout}s, blocked at step '${kr_step:-python start}' on $KGSL_DEVICE (exit status=$kr_status); kernel wait state above, $OUT_DIR/probe-state.log"
        fi
        test_result_finish FAIL "KGSL readiness probe failed (exit status=$kr_status): ${kr_result:-no RESULT line}, see $OUT_DIR/probe.log"
    fi

    run_with_bounded_timeout_capture "$KGSL_TIMEOUT" "$OUT_DIR/client-state.log" \
        python3 "$kr_client" --mode "$kr_mode" \
        --device "$KGSL_DEVICE" --iterations "$KGSL_ITERATIONS" --duration "$KGSL_DURATION" \
        --workers "$KGSL_WORKERS" --samples "$KGSL_SAMPLES" --warmup "$KGSL_WARMUP" \
        --max-median-us "$KGSL_MAX_MEDIAN_US" >"$OUT_DIR/client.log" 2>&1
    kr_status=$?
    log_file_with_label KGSL-client "$OUT_DIR/client.log"
    if [ "$kr_status" -eq 124 ] || [ "$kr_status" -eq 125 ]; then
        bounded_timeout_log_wait_state KGSL-client-wait "$OUT_DIR/client-state.log"
    fi

    if ! kgsl_record_cases "$OUT_DIR/client.log" "$OUT_DIR/kpi.tsv"; then
        test_result_finish FAIL "Client log is unreadable: $OUT_DIR/client.log"
    fi
    kr_result=$(sed -n 's/^RESULT //p' "$OUT_DIR/client.log" | tail -n 1)
    case "$kr_result" in
        "SKIP "*)
            if [ "${TEST_RESULT_PASS_COUNT:-0}" -eq 0 ] && [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
                test_result_finish SKIP "${kr_result#SKIP }"
            fi
            ;;
    esac
    if [ -z "$kr_result" ]; then
        test_result_record FAIL "Client ended without a RESULT line (exit status=$kr_status, timeout=${KGSL_TIMEOUT}s), tail of $OUT_DIR/client.log shown above"
    fi
    if [ -s "$OUT_DIR/kpi.tsv" ]; then
        log_info "KPI table (us, $kr_test) $OUT_DIR/kpi.tsv:"
        cat "$OUT_DIR/kpi.tsv"
        mkdir -p "$PWD/results" && cp "$OUT_DIR/kpi.tsv" "$PWD/results/$kr_test.kpi.tsv"
    fi
    if ! kernel_log_since "$kr_mark" "$OUT_DIR/kernel-window.log"; then
        test_result_record FAIL "Kernel log became unreadable, GPU fault evidence cannot be gated"
    else
        gpu_kernel_log_faults "$OUT_DIR/kernel-window.log" >"$OUT_DIR/gpu-faults.all.log"
        kgsl_discount_expected_klog "$OUT_DIR/gpu-faults.all.log" "$OUT_DIR/client.log" \
            "$OUT_DIR/gpu-faults.log"
        if [ -s "$OUT_DIR/gpu-faults.log" ]; then
            log_file_with_label GPU-faults "$OUT_DIR/gpu-faults.log"
            test_result_record FAIL "KGSL/GPU kernel faults during the run window, see $OUT_DIR/gpu-faults.log"
        else
            log_info "No KGSL/GPU fault in the kernel log window ($OUT_DIR/kernel-window.log)"
        fi
    fi
    if [ "$kr_status" -ne 0 ] && [ "$kr_status" -ne 1 ] && [ "$kr_status" -ne 2 ]; then
        test_result_record FAIL "Client exited with status=$kr_status (signal or timeout), see $OUT_DIR/client.log"
    fi
    if [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt 0 ]; then
        test_result_finish FAIL
    fi
    if [ "${TEST_RESULT_PASS_COUNT:-0}" -eq 0 ]; then
        test_result_finish SKIP "No sub-case produced a PASS: ${kr_result:-no client result}"
    fi
    test_result_finish PASS
}

# kgsl_discount_expected_klog <faults-in> <client-log> <faults-out>
# The client reports "INFO expected-klog svm_ebusy=<n> pid=<pid>": n SVM mmaps
# it expected KGSL to refuse with EBUSY. kgsl_get_unmapped_area() logs each
# refusal (rate limited) as "_get_svm_area: pid <pid> ... failed error -16".
# Copy <faults-in> to <faults-out> without at most n such lines of that pid,
# and print the discounted lines. Any other line, pid or errno is kept.
kgsl_discount_expected_klog() {
    kdek_n=$(sed -n 's/^INFO expected-klog svm_ebusy=\([0-9][0-9]*\) pid=[0-9][0-9]*$/\1/p' "$2" 2>/dev/null | tail -n 1)
    kdek_pid=$(sed -n 's/^INFO expected-klog svm_ebusy=[0-9][0-9]* pid=\([0-9][0-9]*\)$/\1/p' "$2" 2>/dev/null | tail -n 1)
    if [ -z "$kdek_n" ] || [ -z "$kdek_pid" ] || [ "$kdek_n" -eq 0 ]; then
        cp "$1" "$3"
        return 0
    fi
    awk -v n="$kdek_n" -v pid="$kdek_pid" -v dropped="$3.expected" '
        BEGIN { printf "" > dropped }
        n > 0 && $0 ~ ("kgsl kgsl-3d0: _get_svm_area: pid " pid " addr [0-9a-f]+ pgoff [0-9a-f]+ len [0-9]+ failed error -16[[:space:]]*$") {
            n--
            print > dropped
            next
        }
        { print }
    ' "$1" >"$3"
    if [ -s "$3.expected" ]; then
        log_info "Expected KGSL refusal diagnostics (svm_ebusy=$kdek_n pid=$kdek_pid), not counted as faults:"
        log_file_with_label KGSL-expected "$3.expected"
    fi
}

# kgsl_record_cases <client-log> <kpi-file>
# Turn "CASE <name> <status> <detail>" into test_result_record calls and
# "KPI ..." rows into a tab-separated table. Returns 1 when unreadable.
kgsl_record_cases() {
    [ -r "$1" ] || return 1
    printf 'size_bytes\tmetric\tmedian\tmin\tmax\tunit\tsamples\n' >"$2"
    while IFS= read -r krc_line; do
        case "$krc_line" in
            "CASE "*)
                krc_rest=${krc_line#CASE }
                krc_name=${krc_rest%% *}
                krc_rest=${krc_rest#* }
                krc_status=${krc_rest%% *}
                krc_detail=${krc_rest#"$krc_status"}
                krc_detail=${krc_detail# }
                case "$krc_status" in
                    PASS|FAIL|SKIP) test_result_record "$krc_status" "$krc_name: $krc_detail" ;;
                    *) test_result_record FAIL "$krc_name: unparsable client status '$krc_status'" ;;
                esac
                ;;
        esac
    done <"$1"
    # KPI rows come from the log; an empty table stays empty (no header only)
    sed -n 's/^KPI //p' "$1" | tr ' ' '\t' >"$2.rows"
    if [ -s "$2.rows" ]; then
        cat "$2.rows" >>"$2"
    else
        : >"$2"
    fi
    rm -f "$2.rows"
    return 0
}
