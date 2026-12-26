#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Shared helpers for the OpenCV per-module gtest suites. Requires
# functestlib.sh to be sourced first.
# shellcheck disable=SC2034 # variables are the contract with the callers

# Modules whose gtests read images, videos or models from opencv_extra (a run
# without OPENCV_TEST_DATA_PATH fails them on "Can't find required data file"). The list is a
# default for OCV_DATA_MODULES, callers may override it. core and imgproc are
# deliberately absent: most of their gtests need no external data, so they run
# without it (OCV_MIXED_MODULES). When such a module fails without testdata and
# every FAILED test is accounted for by a "Can't find required data file" or
# imread "can't open/read file" message in its own block, it is a SKIP; any other failure stays a FAIL.
OCV_DEFAULT_MODULES="core imgproc imgcodecs highgui videoio video videostab calib3d features2d flann ml photo stitching gapi bgsegm bioinspired fuzzy img_hash intensity_transform line_descriptor optflow phase_unwrapping quality rapid reg rgbd saliency sfm shape stereo structured_light tracking xfeatures2d ximgproc xphoto"
OCV_DEFAULT_DATA_MODULES="imgcodecs videoio video calib3d features2d photo stitching gapi ml bgsegm bioinspired fuzzy intensity_transform line_descriptor optflow quality reg rgbd sfm shape stereo structured_light tracking xfeatures2d ximgproc xphoto"
OCV_MIXED_MODULES="core imgproc"
OCV_DEFAULT_FILTER="-tracking_GOTURN.GOTURN/*"

# ocv_find_testdata <explicit-dir>
# Export OPENCV_TEST_DATA_PATH from the explicit dir, the environment or a
# well-known install location. Prints the chosen path (empty when none).
ocv_find_testdata() {
    oft_dir="$1"
    if [ -n "$oft_dir" ]; then
        if [ -d "$oft_dir" ]; then
            OPENCV_TEST_DATA_PATH="$oft_dir"
            export OPENCV_TEST_DATA_PATH
        else
            OPENCV_TEST_DATA_PATH=""
        fi
    elif [ -z "${OPENCV_TEST_DATA_PATH:-}" ] || [ ! -d "${OPENCV_TEST_DATA_PATH:-}" ]; then
        OPENCV_TEST_DATA_PATH=""
        for oft_c in /var/testdata /usr/share/opencv4/testdata /usr/share/opencv/testdata /opt/opencv_extra/testdata; do
            if [ -d "$oft_c" ]; then
                OPENCV_TEST_DATA_PATH="$oft_c"
                export OPENCV_TEST_DATA_PATH
                break
            fi
        done
    fi
    printf '%s\n' "$OPENCV_TEST_DATA_PATH"
}

# ocv_resolve_bin <name> <build-dir>
# Print the executable path of opencv_test_<name> (or the given file name).
ocv_resolve_bin() {
    orb_name="$1"
    orb_dir="$2"
    case "$orb_name" in
        */*)
            if [ -x "$orb_name" ]; then
                printf '%s\n' "$orb_name"
                return 0
            fi
            return 1
            ;;
    esac
    for orb_c in "$orb_dir/bin/$orb_name" "$orb_dir/$orb_name"; do
        if [ -f "$orb_c" ] && [ -x "$orb_c" ]; then
            printf '%s\n' "$orb_c"
            return 0
        fi
    done
    orb_p="$(command -v "$orb_name" 2>/dev/null)" || orb_p=""
    if [ -n "$orb_p" ]; then
        printf '%s\n' "$orb_p"
        return 0
    fi
    return 1
}

# ocv_module_needs_data <module> <data-module-list>
ocv_module_needs_data() {
    for omnd_m in $2; do
        if [ "$omnd_m" = "$1" ]; then
            return 0
        fi
    done
    return 1
}

# ocv_gtest_last_count <log> <awk-regex>
# Print the integer N of the last gtest line matching the regex (0 if none).
ocv_gtest_last_count() {
    awk -v re="$2" '
        $0 ~ re {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^[0-9]+$/) { n = $i; break }
            }
        }
        END { print n + 0 }
    ' "$1"
}

# Monotonic time with 10 ms resolution from /proc/uptime (whole-second fallback).
ocv_now() {
    on_up=""
    if [ -r /proc/uptime ]; then
        read -r on_up _ </proc/uptime 2>/dev/null || on_up=""
    fi
    case "$on_up" in
        ''|*[!0-9.]*) on_up="$(get_monotonic_seconds)" ;;
    esac
    printf '%s\n' "$on_up"
}

# ocv_failure_digest <module> <clean-log>
# Print, bounded, the first message lines of the first failed tests that carry no
# "Can't find required data file" text, so a FAIL is explained on the console.
ocv_failure_digest() {
    ofd_mod="$1"
    awk -v mod="$ofd_mod" '
        /^\[ +RUN +\] / { cur = $4; n = 0; missing = 0; delete msg; next }
        /Can.t find required data file/ || /imread_[(].*can.t open[/]read file/ { missing = 1 }
        /^\[ +FAILED +\] [A-Za-z_].*[(][0-9]+ ms[)]/ {
            sub(/,$/, "", $4)
            nf++
            if (!missing && shown < 20) {
                shown++
                printf "[OPENCV-DIGEST][%s] failed test %s (no data-file message):\n", mod, $4
                for (i = 1; i <= n && i <= 4; i++) printf "[OPENCV-DIGEST][%s]     %s\n", mod, substr(msg[i], 1, 200)
            }
            cur = ""; next
        }
        cur != "" && NF > 0 && $0 !~ /^\[/ { n++; msg[n] = $0 }
        END { printf "[OPENCV-DIGEST][%s] %d failed tests in total, %d shown above (bounded to 20)\n", mod, nf, shown }
    ' "$2"
}

# ocv_run_module <module> <build-dir> <cwd> <timeout> <filter> <repeat> <shuffle> <seed> <logdir> <data-dir> <data-modules> <extra-args>
# Run opencv_test_<module> once and classify it.
# Sets: OCV_STATUS (PASS|FAIL|SKIP), OCV_REASON, OCV_TESTS (executed),
# OCV_PASSED, OCV_SKIPPED, OCV_SECS, OCV_LOG. Returns 0 for PASS, 2 SKIP, 1 FAIL.
ocv_run_module() {
    orm_mod="$1"; orm_bd="$2"; orm_cwd="$3"; orm_to="$4"; orm_filter="$5"
    orm_rep="$6"; orm_shuf="$7"; orm_seed="$8"; orm_ld="$9"
    shift 9
    orm_data="$1"; orm_dmods="$2"; orm_extra="$3"
    OCV_STATUS=""; OCV_REASON=""; OCV_TESTS=0; OCV_PASSED=0; OCV_SKIPPED=0
    OCV_SECS=0; OCV_LOG=""
    orm_bin="opencv_test_$orm_mod"
    orm_path="$(ocv_resolve_bin "$orm_bin" "$orm_bd")" || orm_path=""
    if [ -z "$orm_path" ]; then
        OCV_STATUS=SKIP
        OCV_REASON="binary not installed: $orm_bin not found in $orm_bd, $orm_bd/bin or PATH"
        return 2
    fi
    if ocv_module_needs_data "$orm_mod" "$orm_dmods" && [ -z "$orm_data" ]; then
        OCV_STATUS=SKIP
        OCV_REASON="testdata missing: $orm_bin needs opencv_extra data but OPENCV_TEST_DATA_PATH is unset or not a directory"
        return 2
    fi
    OCV_LOG="$orm_ld/${orm_bin}.log"
    orm_args="--gtest_color=no --gtest_filter=$orm_filter"
    if [ -n "$orm_rep" ]; then
        orm_args="$orm_args --gtest_repeat=$orm_rep"
    fi
    if [ "$orm_shuf" = 1 ]; then
        orm_args="$orm_args --gtest_shuffle"
    fi
    if [ -n "$orm_seed" ]; then
        orm_args="$orm_args --gtest_random_seed=$orm_seed"
    fi
    if [ -n "$orm_extra" ]; then
        orm_args="$orm_args $orm_extra"
    fi
    log_info "[$orm_mod] binary=$orm_path timeout=${orm_to}s args: $orm_args"
    orm_t0="$(ocv_now)"
    (
        cd "$orm_cwd" || exit 125
        MANAGED_TIMEOUT_USE_SESSION=0 \
            run_with_managed_timeout "$orm_to" "$orm_ld" "$orm_bin" \
                sh -c "exec \"\$1\" $orm_args" sh "$orm_path"
    ) >"$OCV_LOG" 2>&1
    orm_rc=$?
    OCV_SECS="$(awk -v a="$orm_t0" -v b="$(ocv_now)" 'BEGIN {d = b - a; if (d < 0) d = 0; printf "%.2f", d}')"
    orm_clean="$OCV_LOG.clean"
    sed "s/$(printf '\033')\[[0-9;]*m//g" "$OCV_LOG" >"$orm_clean"
    OCV_PASSED="$(ocv_gtest_last_count "$orm_clean" '^[[] +PASSED +[]]')"
    OCV_SKIPPED="$(ocv_gtest_last_count "$orm_clean" '^[[] +SKIPPED +[]] +[0-9]+ test')"
    OCV_TESTS="$(ocv_gtest_last_count "$orm_clean" '^[[]=+[]] +[0-9]+ tests? from .* ran')"
    orm_ran_lines="$(grep -Ec '^[[]=+[]] +[0-9]+ tests? from .* ran' "$orm_clean")"
    orm_failed_lines="$(grep -Ec '^\[ +FAILED +\]' "$orm_clean")"
    log_info "[$orm_mod] rc=$orm_rc wall=${OCV_SECS}s tests=$OCV_TESTS passed=$OCV_PASSED skipped=$OCV_SKIPPED failed_lines=$orm_failed_lines summaries=$orm_ran_lines"
    if [ "$orm_rc" -eq 124 ] || [ "$orm_rc" -eq 137 ]; then
        OCV_STATUS=FAIL
        OCV_REASON="timeout after ${orm_to}s (rc=$orm_rc)"
    elif [ "$orm_failed_lines" -gt 0 ]; then
        OCV_STATUS=FAIL
        OCV_REASON="gtest reported FAILED tests (rc=$orm_rc, $orm_failed_lines FAILED lines)"
    elif [ "$orm_rc" -ne 0 ]; then
        OCV_STATUS=FAIL
        OCV_REASON="binary exited rc=$orm_rc without a clean gtest summary (crash or abort)"
    elif [ "$orm_ran_lines" -eq 0 ]; then
        OCV_STATUS=FAIL
        OCV_REASON="missing gtest summary line in $OCV_LOG"
    elif [ "$OCV_TESTS" -eq 0 ]; then
        OCV_STATUS=SKIP
        OCV_REASON="no tests matched filter '$orm_filter'"
    elif [ "$OCV_PASSED" -eq 0 ] && [ "$OCV_SKIPPED" -gt 0 ]; then
        OCV_STATUS=SKIP
        OCV_REASON="all $OCV_SKIPPED selected tests were skipped by gtest"
    elif [ "$OCV_PASSED" -gt 0 ]; then
        if [ -n "$orm_rep" ] && [ "$orm_rep" -gt 0 ] 2>/dev/null && [ "$orm_ran_lines" -ne "$orm_rep" ]; then
            OCV_STATUS=FAIL
            OCV_REASON="expected $orm_rep repeat summaries, found $orm_ran_lines"
        else
            OCV_STATUS=PASS
            OCV_REASON="$OCV_PASSED tests passed"
        fi
    else
        OCV_STATUS=FAIL
        OCV_REASON="no positive PASSED summary"
    fi
    if [ "$OCV_STATUS" = FAIL ] && [ -z "$orm_data" ] && [ "$orm_failed_lines" -gt 0 ] &&
        ocv_module_needs_data "$orm_mod" "$OCV_MIXED_MODULES"; then
        orm_cnt="$(awk '
            /^\[ +RUN +\] / { cur = $4; next }
            /Can.t find required data file/ || /imread_[(].*can.t open[/]read file/ { if (cur != "") miss[cur] = 1; next }
            /^\[ +FAILED +\] [A-Za-z_]/ { nm4 = $4; sub(/,$/, "", nm4); f[nm4] = 1 }
            END {
                nf = 0; nm = 0
                for (t in f) { nf++; if (t in miss) nm++ }
                print nf, nm
            }' "$orm_clean")"
        orm_nfail="${orm_cnt% *}"
        orm_nmiss="${orm_cnt#* }"
        log_info "[$orm_mod] no testdata: unique failed tests=$orm_nfail failed tests with data-file message in own block=$orm_nmiss passed=$OCV_PASSED"
        if [ "$orm_nfail" -gt 0 ] && [ "$orm_nmiss" -eq "$orm_nfail" ]; then
            OCV_STATUS=SKIP
            OCV_REASON="testdata missing: all $orm_nfail failed tests report \"Can't find required data file\" ($OCV_PASSED passed without data); set OPENCV_TEST_DATA_PATH"
        fi
    fi
    if [ "$OCV_STATUS" = FAIL ] && [ "$orm_failed_lines" -gt 0 ]; then
        ocv_failure_digest "$orm_mod" "$orm_clean"
    fi
    if [ "$OCV_STATUS" = FAIL ]; then
        log_info "[$orm_mod] last lines of $OCV_LOG:"
        tail -n 40 "$orm_clean" | while IFS= read -r orm_l; do
            printf '[OPENCV-FAIL][%s] %s\n' "$orm_mod" "$orm_l"
        done
    fi
    case "$OCV_STATUS" in
        PASS) return 0 ;;
        SKIP) return 2 ;;
    esac
    return 1
}

# ocv_normalize_modules <list>
# Print module names one per line, accepting "core" and "opencv_test_core".
# Returns 1 and prints the offender on stderr for an unsafe name.
ocv_normalize_modules() {
    for onm_m in $1; do
        onm_m="${onm_m#opencv_test_}"
        case "$onm_m" in
            ""|*[!A-Za-z0-9_]*)
                echo "invalid OpenCV module name: $onm_m" >&2
                return 1
                ;;
        esac
        printf '%s\n' "$onm_m"
    done
    return 0
}
