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

# ocvhal_function_spec FUNCTION
# Print "<binary> <gtest filter>" for a HAL-dispatched function, return 1 for
# an unknown name. Core functions run in opencv_test_core, image functions in
# opencv_test_imgproc.
ocvhal_function_spec() {
    case "$1" in
        arithm) printf '%s\n' 'opencv_test_core *rithm*:Core_Add*:Core_Sub*:Core_Mul*:Core_Div*' ;;
        convertTo) printf '%s\n' 'opencv_test_core *onvertTo*:*onvertScale*' ;;
        resize) printf '%s\n' 'opencv_test_imgproc *esize*' ;;
        warpAffine) printf '%s\n' 'opencv_test_imgproc *arpAffine*' ;;
        GaussianBlur) printf '%s\n' 'opencv_test_imgproc *GaussianBlur*:*Gaussian*' ;;
        Sobel) printf '%s\n' 'opencv_test_imgproc *Sobel*' ;;
        threshold) printf '%s\n' 'opencv_test_imgproc *hreshold*' ;;
        remap) printf '%s\n' 'opencv_test_imgproc *emap*' ;;
        *) return 1 ;;
    esac
}

# ocvhal_gtest_verdict LOGFILE REPEAT
# Judge a gtest log. Sets OCVHAL_VERDICT (PASS|FAIL|SKIP), OCVHAL_REASON and
# OCVHAL_TESTS (tests passed per iteration) and OCVHAL_NODATA (tests that
# could not run for missing test data). Never PASSes without a positive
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
        /Can.t find required data file/ { blk = 1 }
        /\[ +FAILED +\].*\([0-9]+ ms\)[ \t]*$/ { if (blk) nd++; else rf++; blk = 0 }
        END { printf "%d %d\n", nd, rf }' "$ogv_log" 2>/dev/null)
    OCVHAL_NODATA=${ogv_split%% *}
    if [ "${OCVHAL_NODATA:-0}" -gt 0 ]; then
        printf 'Excluded for missing OpenCV test data (%s):\n' "$OCVHAL_NODATA"
        awk '
            /\[ +RUN +\]/ { blk = 0 }
            /Can.t find required data file/ { blk = 1 }
            /\[ +FAILED +\].*\([0-9]+ ms\)[ \t]*$/ { if (blk) { n = $0; sub(/.*\[ +FAILED +\] +/, "", n); sub(/ \([0-9]+ ms\).*/, "", n); print "  " n } blk = 0 }' "$ogv_log" 2>/dev/null | sed -n '1,40p'
    fi
    ogv_real=${ogv_split#* }
    if [ "${ogv_failed:-0}" -gt 0 ] && { [ "${OCVHAL_NODATA:-0}" -eq 0 ] || [ "${ogv_real:-0}" -gt 0 ]; }; then
        OCVHAL_REASON="$ogv_failed FAILED line(s) in gtest output (${ogv_real:-0} failing test(s), ${OCVHAL_NODATA:-0} excluded for missing test data)"
        return 0
    fi
    ogv_zero=$(grep -Ec 'Running 0 tests from 0 test (suites|cases)' "$ogv_log" 2>/dev/null || true)
    if [ "${ogv_zero:-0}" -gt 0 ]; then
        OCVHAL_VERDICT=SKIP
        OCVHAL_REASON="gtest filter matched no tests in this binary"
        return 0
    fi
    ogv_counts=$(sed -n 's/.*\[[[:space:]]*PASSED[[:space:]]*\][[:space:]]*\([1-9][0-9]*\) tests\{0,1\}\..*/\1/p' "$ogv_log")
    ogv_n=0
    [ -z "$ogv_counts" ] || ogv_n=$(printf '%s\n' "$ogv_counts" | wc -l | tr -d ' ')
    if [ "$ogv_n" -eq 0 ]; then
        if [ "$OCVHAL_NODATA" -gt 0 ]; then
            OCVHAL_VERDICT=SKIP
            OCVHAL_REASON="all $OCVHAL_NODATA selected gtests need OpenCV test data that is not installed (set OPENCV_TEST_DATA_PATH or --testdata)"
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
        OCVHAL_VERDICT=SKIP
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

# ocvhal_budget_timeout START DEADLINE TIMEOUT
# Print min(TIMEOUT, seconds left of the DEADLINE budget since START epoch).
# Prints 0 when the budget is used up (callers then stop and report).
ocvhal_budget_timeout() {
    obt_left=$(( $2 - ( $(date +%s) - $1 ) ))
    if [ "$obt_left" -le 5 ]; then
        printf '0\n'
    elif [ "$obt_left" -lt "$3" ]; then
        printf '%s\n' "$obt_left"
    else
        printf '%s\n' "$3"
    fi
}
