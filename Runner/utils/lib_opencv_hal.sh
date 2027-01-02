#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ocvhal_find_bin NAME [BUILD_DIR]
# Print the path of executable NAME from an explicit path, BUILD_DIR/bin,
# BUILD_DIR, or PATH. Returns 0 when found, 1 otherwise.
ocvhal_find_bin() {
    ofb_name="$1"
    ofb_dir="${2:-}"
    if [ -x "$ofb_name" ] && [ -f "$ofb_name" ]; then
        printf '%s\n' "$ofb_name"
        return 0
    fi
    if [ -n "$ofb_dir" ]; then
        for ofb_cand in "$ofb_dir/bin/$ofb_name" "$ofb_dir/$ofb_name"; do
            if [ -f "$ofb_cand" ] && [ -x "$ofb_cand" ]; then
                printf '%s\n' "$ofb_cand"
                return 0
            fi
        done
    fi
    ofb_cmd=$(command -v "$ofb_name" 2>/dev/null) || return 1
    [ -n "$ofb_cmd" ] || return 1
    printf '%s\n' "$ofb_cmd"
}

# ocvhal_collect_build_info OUTFILE BUILD_DIR
# Save the OpenCV build information ("opencv_version -v") to OUTFILE. Returns 0
# when text was captured, 1 when opencv_version is missing or printed nothing.
# A gtest "--help" text carries no build information and is never used.
ocvhal_collect_build_info() {
    ocbi_out="$1"
    ocbi_dir="$2"
    : >"$ocbi_out" || return 1
    ocbi_ver=$(ocvhal_find_bin opencv_version "$ocbi_dir") || return 1
    "$ocbi_ver" -v >"$ocbi_out" 2>&1 || true
    [ -s "$ocbi_out" ]
}

# ocvhal_info_lists_fastcv_hal INFOFILE
# Return 0 when a build-information line names FastCV as a HAL (for example
# "Custom HAL: YES (fastcv_hal ...)"), 1 otherwise.
ocvhal_info_lists_fastcv_hal() {
    grep -Eiq 'HAL.*fastcv|fastcv.*HAL' "$1" 2>/dev/null
}

# ocvhal_find_fastcv_runtime [SONAME]
# Print the path of the Qualcomm FastCV runtime library (default
# libfastcvopt.so.1). OpenCV links its FastCV HAL statically (libfastcv.a
# from opencv_3rdparty), and that wrapper dlopens this library at run time,
# so the build information lists the HAL whether or not the library is
# installed. Searched in the dynamic loader's order (find_shared_library).
# Returns 0 when found, 1 otherwise.
ocvhal_find_fastcv_runtime() {
    find_shared_library "${1:-libfastcvopt.so.1}"
}

# Function matrix. Only functions whose OpenCV 5.1.0 entry point (the
# meta-oe opencv_5.1.0.bb SRCREV) still calls a FastCV HAL hook through
# CALL_HAL are listed; the hooks are in hal/fastcv/include/fastcv_hal_core.hpp
# and fastcv_hal_imgproc.hpp. cv::multiply and cv::addWeighted run on the
# element-wise engine there and no longer call cv_hal_mul*/cv_hal_addWeighted8u;
# resize, warpAffine, remap, convertTo, cv::threshold and add/subtract have no
# FastCV hook. Accuracy (OCVHAL_DEFAULT_FUNCTIONS) lists the functions with an
# accuracy gtest that reaches the FastCV path. blur, medianBlur and
# warpPerspective are KPI only (OCVHAL_DEFAULT_PERF_FUNCTIONS): no accuracy
# gtest drives their FastCV path (box filter 8UC1 3x3/5x5 without ROI or
# anchor, median 8UC1 3x3, warpPerspective 8UC1 INTER_NEAREST with a constant
# or replicate border; Imgproc_WarpPerspective_Test draws a replicate or
# reflect border and one of five interpolations per case at random).
# shellcheck disable=SC2034 # Read by the suites.
OCVHAL_DEFAULT_FUNCTIONS="meanStdDev GaussianBlur Sobel pyrDown"
# shellcheck disable=SC2034 # Read by the KPI suite.
OCVHAL_DEFAULT_PERF_FUNCTIONS="meanStdDev GaussianBlur Sobel medianBlur blur pyrDown warpPerspective"

# ocvhal_function_spec FUNCTION
# Print "<binary> <gtest filter>" of the accuracy gtests (opencv_test_core or
# opencv_test_imgproc) for a function of OCVHAL_DEFAULT_FUNCTIONS, return 1 for
# any other name. The comment on each line names the hook and the tests that
# reach FastCV. Only tests that need no opencv_extra data are selected.
ocvhal_function_spec() {
    case "$1" in
        meanStdDev) printf '%s\n' 'opencv_test_core Core_MeanStdDev*' ;;         # cv_hal_meanStdDev: 8UC1 without mask
        GaussianBlur) printf '%s\n' 'opencv_test_imgproc Imgproc_GaussianBlur.*:GaussianBlur_Bitexact.*-GaussianBlur_Bitexact.regression_9863' ;; # cv_hal_gaussianBlurBinomial: GaussianBlur_Bitexact.Linear8U (8UC1 3x3/5x5)
        Sobel) printf '%s\n' 'opencv_test_imgproc Imgproc_Sobel.*' ;;            # cv_hal_sobel: 8U to 16S, dx+dy=1, constant/replicate border
        pyrDown) printf '%s\n' 'opencv_test_imgproc Imgproc_Pyrdown.*' ;;        # cv_hal_pyrdown: issue_12961 (8UC1)
        *) return 1 ;;
    esac
}

# ocvhal_perf_function_spec FUNCTION
# Print "<binary> <gtest filter>" of the perf cases (opencv_perf_core or
# opencv_perf_imgproc) for a function of OCVHAL_DEFAULT_PERF_FUNCTIONS. Perf
# cases are named <fixture>_<test>.<test>/N, so they need their own filters;
# return 1 for an unknown name. ocvhal_perf_case_eligible narrows each set
# to the cases the FastCV hook accepts.
ocvhal_perf_function_spec() {
    case "$1" in
        meanStdDev) printf '%s\n' 'opencv_perf_core *_meanStdDev.meanStdDev/*' ;;
        GaussianBlur) printf '%s\n' 'opencv_perf_imgproc *_gaussianBlur3x3.gaussianBlur3x3/*:*_gaussianBlur5x5.gaussianBlur5x5/*' ;;
        Sobel) printf '%s\n' 'opencv_perf_imgproc *_sobelFilter.sobelFilter/*' ;;
        medianBlur) printf '%s\n' 'opencv_perf_imgproc *_medianBlur.medianBlur/*' ;;
        blur) printf '%s\n' 'opencv_perf_imgproc *_blur3x3.blur3x3/*:*_blur5x5.blur5x5/*' ;;
        pyrDown) printf '%s\n' 'opencv_perf_imgproc *_pyrDown.pyrDown/*' ;;
        warpPerspective) printf '%s\n' 'opencv_perf_imgproc *_WarpPerspective.WarpPerspective/*' ;;
        *) return 1 ;;
    esac
}

# ocvhal_perf_case_eligible FUNCTION CASE PARAMS
# Succeed when perf case CASE (full gtest name) with GetParam() text PARAMS,
# for example "(640x480, INTER_NEAREST, BORDER_CONSTANT, 8UC1)", passes the
# checks of the FastCV hook, so its timing is a FastCV timing. The rules
# follow hal/fastcv/src/fastcv_hal_core.cpp and fastcv_hal_imgproc.cpp:
#   meanStdDev       8UC1 source, no mask
#   GaussianBlur     8UC1, 3x3 or 5x5 (both fixtures), any of their borders
#   Sobel            8U source (all cases), 16S destination, dx+dy = 1,
#                    constant or replicate border
#   medianBlur       8UC1, ksize 3
#   blur             8UC1 (3x3 and 5x5), or 32FC1 with the 5x5 kernel
#   pyrDown          8UC1
#   warpPerspective  8UC1 with INTER_NEAREST
ocvhal_perf_case_eligible() {
    case "$1" in
        meanStdDev | GaussianBlur | pyrDown)
            case "$3" in *" 8UC1"*) return 0 ;; esac
            ;;
        Sobel)
            case "$3" in *" 16SC1, (0, 1), BORDER_REPLICATE"* | *" 16SC1, (1, 0), BORDER_REPLICATE"* | \
                *" 16SC1, (0, 1), BORDER_CONSTANT"* | *" 16SC1, (1, 0), BORDER_CONSTANT"*) return 0 ;; esac
            ;;
        medianBlur)
            case "$3" in *" 8UC1, 3)") return 0 ;; esac
            ;;
        blur)
            case "$3" in *" 8UC1"*) return 0 ;; esac
            case "$2:$3" in *blur5x5*:*" 32FC1"*) return 0 ;; esac
            ;;
        warpPerspective)
            case "$3" in *"INTER_NEAREST"*" 8UC1)") return 0 ;; esac
            ;;
    esac
    return 1
}

# ocvhal_perf_list_cases LISTFILE
# Read the output of "<perf binary> --gtest_list_tests" and print
# "<case><TAB><GetParam() text>" for every case it lists. Header and case
# lines are matched on gtest name characters, so OpenCV log lines in the
# output are ignored.
ocvhal_perf_list_cases() {
    awk '
        /^[A-Za-z_][A-Za-z0-9_\/]*\.([ \t]+#.*)?[ \t]*$/ { tc = $1; next }
        /^[ \t]+[A-Za-z_][A-Za-z0-9_\/]*([ \t]|$)/ && tc != "" {
            nm = $1; p = ""
            i = index($0, "# GetParam() = ")
            if (i) p = substr($0, i + 15)
            printf "%s%s\t%s\n", tc, nm, p
        }' "$1" 2>/dev/null
}

# ocvhal_fastcv_evidence LOGFILE
# Classify a gtest or perf log run with OPENCV_LOG_LEVEL=INFO. The FastCV HAL
# creates its context (fcvSetOperationMode) in the first hook call of the
# process that passes that hook's pre-initialization checks and logs
# "FastCV Operation Mode Switched" (INFO) on success or "Failed to switch
# FastCV operation mode" (WARNING) on failure (fastcv_hal_utils.hpp). The line
# proves the FastCV runtime started in the process, not that FastCV computed a
# given call: several hooks check kernel size, depth, border or interpolation
# after initialization. Sets OCVHAL_FCV_LINE to the matching line and returns
# 0 when the runtime started, 1 when no call started it, 2 when it failed.
ocvhal_fastcv_evidence() {
    OCVHAL_FCV_LINE=$(grep -m1 'Failed to switch FastCV operation mode' "$1" 2>/dev/null)
    [ -z "$OCVHAL_FCV_LINE" ] || return 2
    OCVHAL_FCV_LINE=$(grep -m1 'FastCV Operation Mode Switched' "$1" 2>/dev/null)
    [ -n "$OCVHAL_FCV_LINE" ]
}

# ocvhal_force_info_log
# Export OPENCV_LOG_LEVEL=INFO, the level that prints the FastCV context line
# (release builds default to WARNING and strip DEBUG). A different inherited
# value is logged and replaced, since WARNING, ERROR or SILENT would hide the
# line and make every function look like the OpenCV path.
ocvhal_force_info_log() {
    case "${OPENCV_LOG_LEVEL:-}" in
        INFO | "") ;;
        *) log_info "OPENCV_LOG_LEVEL=$OPENCV_LOG_LEVEL inherited from the environment, set to INFO for the FastCV evidence" ;;
    esac
    OPENCV_LOG_LEVEL=INFO
    export OPENCV_LOG_LEVEL
}

# ocvhal_gtest_verdict LOGFILE REPEAT
# Judge a gtest log. Sets OCVHAL_VERDICT (PASS|FAIL|SKIP, SKIP only when the
# binary itself skipped every selected test), OCVHAL_REASON and
# OCVHAL_TESTS (tests passed per iteration) and OCVHAL_NODATA (tests that
# could not run for missing test data, counted in the first iteration only so
# it is comparable with the per-iteration OCVHAL_TESTS). Never PASSes without a positive
# summary, and with REPEAT>1 needs REPEAT identical summaries.
# shellcheck disable=SC2034 # Result variables are read by the caller.
ocvhal_gtest_verdict() {
    ogv_log="$1"
    ogv_repeat="${2:-1}"
    OCVHAL_VERDICT=FAIL
    OCVHAL_REASON=""
    OCVHAL_TESTS=0
    OCVHAL_NODATA=0
    if [ ! -r "$ogv_log" ]; then
        OCVHAL_REASON="gtest log $ogv_log is unreadable"
        return 0
    fi
    ogv_failed=$(grep -Ec '\[[[:space:]]*FAILED[[:space:]]*\]' "$ogv_log" 2>/dev/null || true)
    # A test whose body threw "Can't find required data file" needs the
    # opencv_extra test data, which the image may not ship. It never ran its
    # check, so it is excluded and counted; any other FAILED test still FAILs.
    ogv_split=$(awk '
        /\[ +RUN +\]/ { blk = 0 }
        / tests? from .* ran\./ { done = 1 }
        /Can.t find required data file/ { blk = 1 }
        /\[ +FAILED +\].*\([0-9]+ ms\)[ \t]*$/ { if (blk) { if (!done) nd++ } else rf++; blk = 0 }
        END { printf "%d %d\n", nd, rf }' "$ogv_log" 2>/dev/null)
    OCVHAL_NODATA=${ogv_split%% *}
    if [ "${OCVHAL_NODATA:-0}" -gt 0 ]; then
        printf 'Excluded for missing OpenCV test data (%s):\n' "$OCVHAL_NODATA"
        awk '
            /\[ +RUN +\]/ { blk = 0 }
            / tests? from .* ran\./ { done = 1 }
            /Can.t find required data file/ { blk = 1 }
            /\[ +FAILED +\].*\([0-9]+ ms\)[ \t]*$/ { if (blk && !done) { n = $0; sub(/.*\[ +FAILED +\] +/, "", n); sub(/ \([0-9]+ ms\).*/, "", n); print "  " n } blk = 0 }' "$ogv_log" 2>/dev/null | sed -n '1,40p'
    fi
    ogv_real=${ogv_split#* }
    if [ "${ogv_failed:-0}" -gt 0 ] && { [ "${OCVHAL_NODATA:-0}" -eq 0 ] || [ "${ogv_real:-0}" -gt 0 ]; }; then
        OCVHAL_REASON="$ogv_failed FAILED line(s) in gtest output (${ogv_real:-0} failing test(s), ${OCVHAL_NODATA:-0} excluded for missing test data)"
        return 0
    fi
    ogv_zero=$(grep -Ec 'Running 0 tests from 0 test (suites|cases)' "$ogv_log" 2>/dev/null || true)
    if [ "${ogv_zero:-0}" -gt 0 ]; then
        # The filters are fixed per function in this library: no match means
        # the filter does not fit this OpenCV build, a test defect.
        OCVHAL_REASON="gtest filter matched no tests in this binary"
        return 0
    fi
    ogv_counts=$(sed -n 's/.*\[[[:space:]]*PASSED[[:space:]]*\][[:space:]]*\([1-9][0-9]*\) tests\{0,1\}\..*/\1/p' "$ogv_log")
    ogv_n=0
    [ -z "$ogv_counts" ] || ogv_n=$(printf '%s\n' "$ogv_counts" | wc -l | tr -d ' ')
    if [ "$ogv_n" -eq 0 ]; then
        if [ "$OCVHAL_NODATA" -gt 0 ]; then
            OCVHAL_REASON="all $OCVHAL_NODATA selected gtests need OpenCV test data that is not installed, nothing was checked (set OPENCV_TEST_DATA_PATH or --testdata)"
        elif grep -Eq '\[[[:space:]]*SKIPPED[[:space:]]*\][[:space:]]+[1-9][0-9]* test' "$ogv_log"; then
            OCVHAL_VERDICT=SKIP
            OCVHAL_REASON="all selected gtests were skipped by the binary"
        else
            OCVHAL_REASON="no positive gtest PASSED summary, run is incomplete"
        fi
        return 0
    fi
    if [ "$ogv_n" -lt "$ogv_repeat" ]; then
        OCVHAL_REASON="only $ogv_n of $ogv_repeat repeat iterations reported a PASSED summary"
        return 0
    fi
    ogv_uniq=$(printf '%s\n' "$ogv_counts" | sort -u | wc -l | tr -d ' ')
    OCVHAL_TESTS=$(printf '%s\n' "$ogv_counts" | sed -n '1p')
    if [ "$ogv_uniq" -ne 1 ]; then
        OCVHAL_REASON="PASS sets differ between repeat iterations: $(printf '%s' "$ogv_counts" | tr '\n' ' ')"
        return 0
    fi
    if [ "$OCVHAL_NODATA" -gt "$OCVHAL_TESTS" ]; then
        OCVHAL_REASON="$OCVHAL_NODATA of $((OCVHAL_NODATA + OCVHAL_TESTS)) selected gtests need OpenCV test data that is not installed, only $OCVHAL_TESTS executed (set OPENCV_TEST_DATA_PATH or --testdata)"
        return 0
    fi
    OCVHAL_VERDICT=PASS
    OCVHAL_REASON="$OCVHAL_TESTS tests passed in each of $ogv_n iteration(s)"
    if [ "$OCVHAL_NODATA" -gt 0 ]; then
        OCVHAL_REASON="$OCVHAL_REASON; $OCVHAL_NODATA test(s) excluded because OpenCV test data is not installed"
    fi
    return 0
}

# ocvhal_meminfo_kb KEY
# Print the /proc/meminfo value (kB) of KEY (for example MemAvailable), or 0.
ocvhal_meminfo_kb() {
    omk_val=$(awk -v k="$1:" '$1 == k {print $2; exit}' /proc/meminfo 2>/dev/null)
    printf '%s\n' "${omk_val:-0}"
}

# ocvhal_perf_medians LOGFILE
# Print every PERFSTAT median value (OpenCV perf output, milliseconds), one per
# line. Prints nothing when the log has no PERFSTAT line.
ocvhal_perf_medians() {
    sed -n 's/.*PERFSTAT.*median=\([0-9][0-9.]*\).*/\1/p' "$1" 2>/dev/null
}

# ocvhal_stats
# Read numbers on stdin; print "n median min max" (median of the sorted list,
# mean of the two middle values for an even count). Prints "0 0 0 0" when empty.
ocvhal_stats() {
    sort -n | awk '{v[NR]=$1} END {
        if (NR == 0) { print "0 0 0 0"; exit }
        m = (NR % 2) ? v[(NR+1)/2] : (v[NR/2] + v[NR/2+1]) / 2
        printf "%d %.4f %.4f %.4f\n", NR, m, v[1], v[NR]
    }'
}

# ocvhal_perf_cases LOGFILE
# Print "<test name><TAB><median ms>" for every PERFSTAT line, the name taken
# from the preceding "[ RUN ]" line (case<N> when none was printed).
ocvhal_perf_cases() {
    awk '
        /\[ RUN +\]/ { n = $0; sub(/.*\[ RUN +\][ \t]*/, "", n); next }
        /PERFSTAT/ && match($0, /median=[0-9][0-9.]*/) {
            c++
            nm = (n == "") ? "case" c : n
            printf "%s\t%s\n", nm, substr($0, RSTART + 7, RLENGTH - 7)
            n = ""
        }' "$1" 2>/dev/null
}

# ocvhal_rc_ok RC
# Return 0 when gtest exit status RC is acceptable for the verdict just judged:
# 0, or 1 when the only failures were tests excluded for missing test data.
ocvhal_rc_ok() {
    [ "$1" -eq 0 ] && return 0
    if [ "$1" -eq 1 ] && [ "${OCVHAL_NODATA:-0}" -gt 0 ]; then
        # PASS, or SKIP when every failure was a test excluded for missing data
        # (any other FAILED test already made the verdict FAIL).
        case "$OCVHAL_VERDICT" in
            PASS | SKIP) return 0 ;;
        esac
    fi
    return 1
}

# ocvhal_log_failures LABEL LOGFILE
# Print the failing test names and the diagnostic lines before the first one,
# bounded, so a FAIL is debuggable from the console alone.
ocvhal_log_failures() {
    printf '%s: failing tests (first 20):\n' "$1"
    grep -E '\[[[:space:]]*FAILED[[:space:]]*\].*\([0-9]+ ms\)[[:space:]]*$' "$2" 2>/dev/null | sed -n '1,20p'
    printf '%s: first failure context:\n' "$1"
    grep -E -B6 -m1 '\[[[:space:]]*FAILED[[:space:]]*\].*\([0-9]+ ms\)[[:space:]]*$' "$2" 2>/dev/null | cut -c1-300
}

# ocvhal_log_hung LABEL LOGFILE RC
# After a timeout exit (124, 137, 143) print the gtest case that was running
# when the process was stopped (the last "[ RUN ]" line without a result) and
# the count of finished cases, so a hang is attributed from the console alone.
ocvhal_log_hung() {
    case "$3" in
        124 | 137 | 143) ;;
        *) return 0 ;;
    esac
    awk -v l="$1" '
        /\[ +RUN +\]/ { run = $0; sub(/.*\[ +RUN +\] */, "", run); open = 1; next }
        /\[ +(OK|FAILED) +\]/ { open = 0; done++ }
        END {
            if (open) printf "%s: timeout while running %s (%d cases finished before it)\n", l, run, done
            else printf "%s: timeout between cases (%d cases finished, none running)\n", l, done
        }' "$2" 2>/dev/null
}

# ocvhal_budget_timeout START DEADLINE TIMEOUT
# Print min(TIMEOUT, seconds left of the DEADLINE budget since START, both from
# get_monotonic_seconds so a boot-time clock step cannot shrink the budget).
# Prints 0 when the budget is used up (callers then stop and report).
ocvhal_budget_timeout() {
    obt_left=$(( $2 - ( $(get_monotonic_seconds) - $1 ) ))
    if [ "$obt_left" -le 5 ]; then
        printf '0\n'
    elif [ "$obt_left" -lt "$3" ]; then
        printf '%s\n' "$obt_left"
    else
        printf '%s\n' "$3"
    fi
}

# ocvhal_budget_cut RC TO TIMEOUT
# Succeed when a run was stopped by the shortened run budget (exit 124/137/143
# with TO below the per-run TIMEOUT): the run was cut, not hung.
ocvhal_budget_cut() {
    case "$1" in
        124 | 137 | 143) [ "$2" -lt "$3" ] ;;
        *) return 1 ;;
    esac
}
