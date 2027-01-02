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
# without it (OCV_MIXED_MODULES). When such a module runs without testdata and every
# FAILED test is data-attributed (a known data test, OCV_DATA_TESTS_RE, or a
# "Can't find required data file" / imread "can't open/read file" message in its
# own block before any "<file>:<line>: Failure"), those tests are not evaluated:
# the module PASSes on the tests that ran and names them, and SKIPs when none
# passed. Any other failure stays a FAIL.
# core and imgproc run last when they are in the list. They do not fit one 20-minute LAVA test
# definition together with the other modules: opencv_test_core needs 1204 s on 4x Cortex-A53
# (qrb2210-rb1), 1476 s on a board whose CPUs are held at their lowest OPP (sm8750-mtp) and
# 89-318 s elsewhere; opencv_test_imgproc needs up to 411 s. The other 33 modules need about
# 30 s together. The LAVA definitions therefore run imgproc alone and core in gtest shards
# (--shard K/N, OCV_SHARD), each in its own definition and time budget.
OCV_DEFAULT_MODULES="imgcodecs highgui videoio video videostab calib3d features2d flann ml photo stitching gapi bgsegm bioinspired fuzzy img_hash intensity_transform line_descriptor optflow phase_unwrapping quality rapid reg rgbd saliency sfm shape stereo structured_light tracking xfeatures2d ximgproc xphoto imgproc core"
OCV_DEFAULT_DATA_MODULES="imgcodecs videoio video calib3d features2d photo stitching gapi ml bgsegm bioinspired fuzzy intensity_transform line_descriptor optflow quality reg rgbd sfm shape stereo structured_light tracking xfeatures2d ximgproc xphoto"
OCV_MIXED_MODULES="core imgproc"
OCV_DEFAULT_FILTER="-tracking_GOTURN.GOTURN/*"
# Tests of the mixed modules that read opencv_extra through cvtest::TS::get_data_path()
# but fail on a plain assertion instead of the "Can't find required data file" text
# (core test_io.cpp filestorage_base64 reads/reference, Core_globbing lena*.* glob,
# Samples.findFile, imgproc Drawing.fromJava_getTextSize). Without OPENCV_TEST_DATA_PATH they
# cannot pass; with it they run. Drawing.fromJava_getTextSize expects the Rubik Italic width for
# FONT_ITALIC; OpenCV 5.1.0 builds without the embedded italic font (WITH_ITALICFONT=OFF) and the
# imgproc test_main.cpp registers it only from <testdata>/../highgui/drawing/, so without
# opencv_extra the upright Rubik is measured (490 instead of 494).
OCV_DATA_TESTS_RE="^Core_InputOutput[.]filestorage_base64_basic_(read|rw)_(XML|YAML|JSON)$|^Core_globbing[.]accuracy$|^Samples[.]findFile$|^Drawing[.]fromJava_getTextSize$"
# OCV_HIGHGUI_GUI: auto (default) runs Highgui_GUI.* when DISPLAY or WAYLAND_DISPLAY is set and
# excludes it, with a console notice, when there is no display; 1 always runs it; 0 always excludes it.
# A crash of Highgui_GUI.* on a display (LAVA job 759419, rc=139) is reported as FAIL, never hidden.
# The runners set it from --highgui-gui (YAML HIGHGUI_GUI); the environment value is the default.
OCV_HIGHGUI_GUI="${OCV_HIGHGUI_GUI:-auto}"
# OCV_SHARD "K/N" (empty: no sharding) runs only shard K of N of every module through gtest's
# own sharding (GTEST_TOTAL_SHARDS=N, GTEST_SHARD_INDEX=K-1: test number i runs in shard
# i mod N, so a long block of consecutive tests is spread over all shards). Only the
# caller's --shard sets it: an OCV_SHARD in the environment must not shard KPI or
# Stability runs silently.
OCV_SHARD=""

# ocv_parse_shard <K/N>
# Validate a shard spec (1 <= K <= N, N >= 1). Sets OCV_SHARD_K and OCV_SHARD_N; returns 1 when invalid.
ocv_parse_shard() {
    OCV_SHARD_K="${1%%/*}"
    OCV_SHARD_N="${1#*/}"
    case "$1" in
        */*) ;;
        *) return 1 ;;
    esac
    # Leading zeros are refused: "08" is octal in $((...)) and "01" would
    # change the testcase name.
    case "$OCV_SHARD_K:$OCV_SHARD_N" in
        *[!0-9:]*|:*|*:|0*|*:0*) return 1 ;;
    esac
    [ "$OCV_SHARD_N" -ge 1 ] && [ "$OCV_SHARD_K" -ge 1 ] && [ "$OCV_SHARD_K" -le "$OCV_SHARD_N" ]
}

# ocv_budget_timeout <timeout> <max-secs> <t-start>
# Print min(timeout, max-secs - elapsed) in whole seconds, 0 when under 5 s of budget remain.
ocv_budget_timeout() {
    awk -v t="$1" -v m="$2" -v a="$3" -v b="$(ocv_now)" 'BEGIN {
        r = int(m - (b - a))
        if (r < 5) r = 0
        else if (r > t) r = t
        print r }'
}

# ocv_kill_tree <pid>: TERM every descendant of pid (not pid itself), deepest first.
ocv_kill_tree() {
    command -v pgrep >/dev/null 2>&1 || return 0
    okt_kids="$(pgrep -P "$1" 2>/dev/null)"
    # Positional parameters are per call, so the recursion cannot clobber the loop.
    # shellcheck disable=SC2086
    set -- $okt_kids
    while [ "$#" -gt 0 ]; do
        ocv_kill_tree "$1"
        kill -TERM "$1" 2>/dev/null || true
        shift
    done
}

# ocv_find_testdata <explicit-dir>
# Choose the opencv_extra testdata dir: the explicit dir, else OPENCV_TEST_DATA_PATH
# from the environment, else a well-known install location. Prints it as an
# absolute path (empty when none). Callers run it in $(...), so they pass the
# result to ocv_run_module, which exports it to the binary.
ocv_find_testdata() {
    oft_dir="$1"
    if [ -n "$oft_dir" ]; then
        if [ -d "$oft_dir" ]; then
            # Absolute, because the binaries run after a cd into --cwd.
            OPENCV_TEST_DATA_PATH="$(cd "$oft_dir" && pwd)" || OPENCV_TEST_DATA_PATH="$oft_dir"
            export OPENCV_TEST_DATA_PATH
        else
            OPENCV_TEST_DATA_PATH=""
        fi
    elif [ -n "${OPENCV_TEST_DATA_PATH:-}" ] && [ -d "$OPENCV_TEST_DATA_PATH" ]; then
        OPENCV_TEST_DATA_PATH="$(cd "$OPENCV_TEST_DATA_PATH" && pwd)" || OPENCV_TEST_DATA_PATH=""
    else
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

# ocv_failure_digest <module> <clean-log> <attribute 0|1>
# Print, bounded to 20, the failed tests counted as real failures with their
# first message lines and the rule that counted them, then the first counted
# test and the unique counts. With <attribute> 1 (core/imgproc run without
# testdata) a test is left out as data-dependent by the same rule as the
# not-evaluated attribution in ocv_run_module: a data-file or imread message
# in its own block before any "<file>:<line>: Failure", or a known data test
# (OCV_DATA_TESTS_RE). Under --gtest_repeat each FAILED block of a test is
# judged on its own, and the test counts when any of its blocks is real. With
# 0 every failed test counts.
ocv_failure_digest() {
    awk -v mod="$1" -v attr="$3" -v dre="$OCV_DATA_TESTS_RE" '
        /^\[ +RUN +\] / { cur = $4; sub(/,$/, "", cur); n = 0; miss = 0; real = 0; had = 0; split("", msg); next }
        /^\[ +OK +\] / { cur = ""; next }
        /^\[ +FAILED +\] [A-Za-z_]/ {
            # The per-test FAILED line closes the current RUN block (with or
            # without the time suffix); summary lines after the run do not.
            t = $4; sub(/,$/, "", t)
            if (cur == "" || t != cur) { cur = ""; next }
            cur = ""
            if (!(t in seen)) { seen[t] = 1; nf++ }
            if (t in counted) next
            if (attr == 1 && (miss || t ~ dre)) next
            counted[t] = 1; nr++
            if (attr != 1) rule = "failed test (testdata set or not a mixed module)"
            else if (real && had) rule = "assertion failure before the data message"
            else rule = "no data-file message"
            if (first == "") { first = t; frule = rule }
            if (shown < 20) {
                shown++
                printf "[OPENCV-DIGEST][%s] failed test %s (rule: %s):\n", mod, t, rule
                for (i = 1; i <= n && i <= 4; i++) printf "[OPENCV-DIGEST][%s]     %s\n", mod, substr(msg[i], 1, 200)
            }
            next
        }
        cur != "" && $0 ~ /[^ ]:[0-9]+: Failure/ { if (!miss) real = 1 }
        cur != "" && (index($0, "find required data file") || (index($0, "imread_") && index($0, "open/read file"))) { had = 1; if (!real) miss = 1 }
        cur != "" && NF > 0 && $0 !~ /^\[/ { n++; msg[n] = $0 }
        END {
            if (first != "") printf "[OPENCV-DIGEST][%s] first counted failure: %s (rule: %s)\n", mod, first, frule
            printf "[OPENCV-DIGEST][%s] %d unique failed tests, %d counted as real failures, %d shown above (bounded to 20)\n", mod, nf, nr, shown
        }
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
    # The binary runs after a cd into <cwd>: a relative binary or log dir
    # would then resolve against <cwd> instead of the caller's directory.
    case "$orm_path" in
        /*) ;;
        *) orm_path="$PWD/${orm_path#./}" ;;
    esac
    case "$orm_ld" in
        /*) ;;
        *) orm_ld="$PWD/${orm_ld#./}" ;;
    esac
    if ocv_module_needs_data "$orm_mod" "$orm_dmods" && [ -z "$orm_data" ]; then
        OCV_STATUS=SKIP
        OCV_REASON="testdata missing: $orm_bin needs opencv_extra data but OPENCV_TEST_DATA_PATH is unset or not a directory"
        return 2
    fi
    OCV_LOG="$orm_ld/${orm_bin}.log"
    if [ "$orm_mod" = highgui ]; then
        orm_nogui=0
        case "$OCV_HIGHGUI_GUI" in
            1) ;;
            0) orm_nogui=1 ;;
            *)
                if [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ]; then
                    orm_nogui=1
                fi
                ;;
        esac
        if [ "$orm_nogui" -eq 1 ]; then
            case "$orm_filter" in
                *-*) orm_filter="$orm_filter:Highgui_GUI.*" ;;
                *) orm_filter="$orm_filter:-Highgui_GUI.*" ;;
            esac
            log_warn "[highgui] Highgui_GUI.* NOT RUN (OCV_HIGHGUI_GUI=$OCV_HIGHGUI_GUI, DISPLAY=${DISPLAY:-unset} WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-unset}); filter now '$orm_filter'"
        else
            log_info "[highgui] Highgui_GUI.* runs (OCV_HIGHGUI_GUI=$OCV_HIGHGUI_GUI, DISPLAY=${DISPLAY:-unset} WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-unset}); a crash is a FAIL"
        fi
    fi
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
    # The PID file lets a crash be matched to its systemd-coredump record; it
    # is opened after the cd below, so it needs an absolute path.
    orm_pidf="$OCV_LOG.pid"
    case "$orm_pidf" in
        /*) ;;
        *) orm_pidf="$PWD/$orm_pidf" ;;
    esac
    rm -f "$orm_pidf"
    # The printed command carries only the variables that are set, so it can
    # be pasted on the DUT as is.
    orm_env=""
    if [ -n "$orm_data" ]; then
        orm_env="OPENCV_TEST_DATA_PATH='$orm_data'"
    fi
    orm_sk=""; orm_sn=""
    if [ -n "$OCV_SHARD" ]; then
        if ! ocv_parse_shard "$OCV_SHARD"; then
            OCV_STATUS=FAIL
            OCV_REASON="invalid shard '$OCV_SHARD' (expected K/N with 1 <= K <= N)"
            return 1
        fi
        orm_sk=$((OCV_SHARD_K - 1)); orm_sn="$OCV_SHARD_N"
        orm_env="$orm_env GTEST_TOTAL_SHARDS=$orm_sn GTEST_SHARD_INDEX=$orm_sk"
    fi
    if [ "$orm_mod" = highgui ]; then
        [ -n "${DISPLAY:-}" ] && orm_env="$orm_env DISPLAY='$DISPLAY'"
        [ -n "${WAYLAND_DISPLAY:-}" ] && orm_env="$orm_env WAYLAND_DISPLAY='$WAYLAND_DISPLAY'"
        [ -n "${XDG_RUNTIME_DIR:-}" ] && orm_env="$orm_env XDG_RUNTIME_DIR='$XDG_RUNTIME_DIR'"
    fi
    orm_env="${orm_env# }"
    orm_qargs="$(printf '%s\n' "$orm_args" | sed "s/--gtest_filter=\([^ ]*\)/--gtest_filter='\1'/")"
    log_info "[$orm_mod] binary=$orm_path timeout=${orm_to}s args: $orm_args"
    log_info "[$orm_mod] command: (cd '$orm_cwd' && ${orm_env:+$orm_env }'$orm_path' $orm_qargs) >'$OCV_LOG' 2>&1"
    # Kernel-log marker for the OOM evidence of an rc 137 below: only lines
    # logged after it belong to this run.
    orm_dm_mark=""
    if command -v dmesg >/dev/null 2>&1; then
        orm_dm_mark="$(dmesg 2>/dev/null | tail -n 1)"
    fi
    orm_t0="$(ocv_now)"
    (
        cd "$orm_cwd" || exit 125
        # The testdata dir the caller chose is what the binary gets; none
        # means none, whatever the caller's environment holds.
        if [ -n "$orm_data" ]; then
            OPENCV_TEST_DATA_PATH="$orm_data"
            export OPENCV_TEST_DATA_PATH
        else
            unset OPENCV_TEST_DATA_PATH
        fi
        if [ -n "$orm_sn" ]; then
            GTEST_TOTAL_SHARDS="$orm_sn"
            GTEST_SHARD_INDEX="$orm_sk"
            export GTEST_TOTAL_SHARDS GTEST_SHARD_INDEX
        fi
        MANAGED_TIMEOUT_USE_SESSION=0 \
            run_with_managed_timeout "$orm_to" "$orm_ld" "$orm_bin" \
                sh -c "echo \$\$ >\"\$2\"; exec \"\$1\" $orm_args" sh "$orm_path" "$orm_pidf"
    ) >"$OCV_LOG" 2>&1
    orm_rc=$?
    # Wall time of the binary alone, before the backtrace lookup below.
    OCV_SECS="$(awk -v a="$orm_t0" -v b="$(ocv_now)" 'BEGIN {d = b - a; if (d < 0) d = 0; printf "%.2f", d}')"
    # run_with_managed_timeout reports its own deadline as 124. SIGKILL from
    # anything else (the OOM killer, an operator) leaves no coredump, so the
    # kernel log is the evidence.
    if [ "$orm_rc" -eq 137 ]; then
        log_warn "[$orm_mod] $orm_bin was killed by SIGKILL (rc=137) before its ${orm_to}s timeout"
        orm_oom_re='out of memory|oom-kill|killed process'
        orm_dm="$OCV_LOG.dmesg"
        if command -v dmesg >/dev/null 2>&1 && dmesg >"$orm_dm" 2>/dev/null && [ -s "$orm_dm" ]; then
            # Window: the lines after the last copy of the marker taken
            # before the binary started (the whole log when it was evicted).
            DM="$orm_dm_mark" awk '
                ENVIRON["DM"] != "" && $0 == ENVIRON["DM"] { n = 0; next }
                { buf[++n] = $0 }
                END { for (i = 1; i <= n; i++) print buf[i] }' "$orm_dm" >"$orm_dm.win"
            orm_dm_read="$(wc -l <"$orm_dm.win" | tr -d ' ')"
            printf '[OPENCV-OOM][%s] scan: source=dmesg window=lines after the last pre-run marker (whole log if evicted) lines_read=%s pattern=%s\n' "$orm_mod" "$orm_dm_read" "$orm_oom_re"
            orm_oom="$(grep -iE "$orm_oom_re" "$orm_dm.win" | tail -n 5)"
            if [ -n "$orm_oom" ]; then
                printf '%s\n' "$orm_oom" | while IFS= read -r orm_l; do
                    printf '[OPENCV-OOM][%s] counted (rule: %s): %s\n' "$orm_mod" "$orm_oom_re" "$orm_l"
                done
            else
                printf '[OPENCV-OOM][%s] no OOM-killer line in the window\n' "$orm_mod"
            fi
        else
            printf '[OPENCV-OOM][%s] kernel log unreadable or empty (dmesg missing, restricted or failed): no OOM evidence\n' "$orm_mod"
        fi
    elif [ "$orm_rc" -gt 128 ]; then
        # Any other signal is a crash: print the stack of the crashing thread
        # from its coredump record.
        orm_cpid=""
        if [ -r "$orm_pidf" ]; then
            read -r orm_cpid <"$orm_pidf" || orm_cpid=""
        fi
        log_warn "[$orm_mod] $orm_bin was killed by signal $((orm_rc - 128)) (rc=$orm_rc, pid ${orm_cpid:-unknown})"
        if [ -z "$orm_cpid" ]; then
            log_warn "[$orm_mod] no backtrace: the PID of $orm_bin was not recorded in $orm_pidf"
        elif command -v coredump_log_backtrace >/dev/null 2>&1; then
            coredump_log_backtrace "$orm_cpid" "$orm_bin" "$orm_ld" 10 || true
        else
            log_warn "[$orm_mod] no backtrace: coredump_log_backtrace is not in this functestlib.sh"
        fi
    fi
    orm_clean="$OCV_LOG.clean"
    sed "s/$(printf '\033')\[[0-9;]*m//g" "$OCV_LOG" >"$orm_clean"
    OCV_PASSED="$(ocv_gtest_last_count "$orm_clean" '^[[] +PASSED +[]]')"
    OCV_SKIPPED="$(ocv_gtest_last_count "$orm_clean" '^[[] +SKIPPED +[]] +[0-9]+ test')"
    OCV_TESTS="$(ocv_gtest_last_count "$orm_clean" '^[[]=+[]] +[0-9]+ tests? from .* ran')"
    orm_ran_lines="$(grep -Ec '^[[]=+[]] +[0-9]+ tests? from .* ran' "$orm_clean")"
    orm_failed_lines="$(grep -Ec '^\[ +FAILED +\]' "$orm_clean")"
    log_info "[$orm_mod] rc=$orm_rc wall=${OCV_SECS}s tests=$OCV_TESTS passed=$OCV_PASSED skipped=$OCV_SKIPPED failed_lines=$orm_failed_lines summaries=$orm_ran_lines"
    if [ "$orm_rc" -gt 128 ] || [ "$orm_rc" -eq 124 ]; then
        OCV_STATUS=FAIL
        orm_hung="$(awk '
            /^\[ +RUN +\] / { cur = $4; next }
            /^\[ +(OK|FAILED|SKIPPED) +\] / { if ($4 == cur) cur = "" }
            END { print cur }' "$orm_clean")"
        orm_ok="$(grep -Ec '^\[ +OK +\] ' "$orm_clean")"
        orm_cut="$orm_ok tests OK and $orm_failed_lines FAILED lines before the cut, test still running: ${orm_hung:-unknown}"
        if [ "$orm_rc" -eq 124 ]; then
            OCV_REASON="timeout after ${orm_to}s (rc=124), $orm_cut"
        elif [ "$orm_rc" -eq 137 ]; then
            OCV_REASON="killed by SIGKILL before the ${orm_to}s timeout (rc=137, OOM kill or external kill; see OPENCV-OOM lines), $orm_cut"
        else
            OCV_REASON="crashed with signal $((orm_rc - 128)) (rc=$orm_rc), $orm_cut"
        fi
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
    # Without opencv_extra a mixed module (core, imgproc) fails only its
    # data-dependent tests. When gtest finished normally (rc 0/1, every repeat
    # summarised) and each failed test is data-attributed, those tests are
    # not evaluated rather than failed: the module PASSes on the tests that
    # ran, naming the ones left out; it SKIPs when no test passed. A timeout,
    # crash or kill stays a FAIL whatever was logged before it.
    orm_rep_ok=1
    if [ -n "$orm_rep" ] && [ "$orm_rep" -gt 0 ] 2>/dev/null && [ "$orm_ran_lines" -ne "$orm_rep" ]; then
        orm_rep_ok=0
    fi
    if [ "$OCV_STATUS" = FAIL ] && { [ "$orm_rc" -eq 0 ] || [ "$orm_rc" -eq 1 ]; } &&
        [ "$orm_ran_lines" -gt 0 ] && [ "$orm_rep_ok" -eq 1 ] &&
        [ -z "$orm_data" ] && [ "$orm_failed_lines" -gt 0 ] &&
        ocv_module_needs_data "$orm_mod" "$OCV_MIXED_MODULES"; then
        # Each RUN..FAILED block is judged on its own (flags reset on RUN): a
        # data message attributes the block only when no "<file>:<line>:
        # Failure" came before it in that block, and a known data test
        # (OCV_DATA_TESTS_RE) is attributed by name. Any other FAILED block
        # makes its test a real failure, so under --gtest_repeat a data
        # message in one repeat cannot hide an assertion failure in another.
        # A test is not evaluated only when it has no real block. cur is
        # cleared on the OK/FAILED line, so messages between tests are not
        # attributed to the test before them.
        orm_cnt="$(awk -v dre="$OCV_DATA_TESTS_RE" '
            /^\[ +RUN +\] / { cur = $4; sub(/,$/, "", cur); bm = 0; br = 0; next }
            /^\[ +OK +\] / { cur = ""; next }
            cur != "" && $0 ~ /[^ ]:[0-9]+: Failure/ { if (!bm) br = 1; next }
            index($0, "find required data file") || (index($0, "imread_") && index($0, "open/read file")) { if (cur != "" && !br) bm = 1; next }
            /^\[ +FAILED +\] [A-Za-z_]/ {
                nm4 = $4; sub(/,$/, "", nm4); f[nm4] = 1
                if (nm4 ~ dre) att[nm4] = 1
                else if (cur != "" && nm4 == cur) { if (bm) att[nm4] = 1; else real[nm4] = 1 }
                cur = ""
            }
            END {
                nf = 0; nm = 0
                for (t in f) { nf++; if ((t in att) && !(t in real)) nm++ }
                print nf, nm
            }' "$orm_clean")"
        orm_nfail="${orm_cnt% *}"
        orm_nmiss="${orm_cnt#* }"
        log_info "[$orm_mod] no testdata: unique failed tests=$orm_nfail failed tests with data-file message in own block=$orm_nmiss passed=$OCV_PASSED"
        if [ "$orm_nfail" -gt 0 ] && [ "$orm_nmiss" -eq "$orm_nfail" ]; then
            # One line per data-dependent test left out (bounded to 30),
            # with the first data-file message of its block.
            # The evidence is the first data message of a failed block; a
            # block that ended OK (another repeat) gives none.
            awk -v mod="$orm_mod" '
                /^\[ +RUN +\] / { cur = $4; sub(/,$/, "", cur); bw = ""; next }
                /^\[ +OK +\] / { cur = ""; bw = ""; next }
                cur != "" && bw == "" && (index($0, "find required data file") || (index($0, "imread_") && index($0, "open/read file"))) { bw = substr($0, 1, 160); next }
                /^\[ +FAILED +\] [A-Za-z_]/ {
                    t = $4; sub(/,$/, "", t)
                    if (cur == "" || t != cur) { cur = ""; next }
                    cur = ""
                    if (!(t in seen)) { seen[t] = 1; order[++n] = t }
                    if (bw != "" && !(t in why)) why[t] = bw
                    bw = ""
                }
                END {
                    for (i = 1; i <= n && i <= 30; i++) printf "[OPENCV-NOT-EVALUATED][%s] %s: %s\n", mod, order[i], (order[i] in why) ? why[order[i]] : "data-dependent test (name pattern)"
                    printf "[OPENCV-NOT-EVALUATED][%s] %d data-dependent tests not evaluated, %d listed above (bounded to 30)\n", mod, n, (n < 30) ? n : 30
                }
            ' "$orm_clean"
            if [ "$OCV_PASSED" -gt 0 ]; then
                OCV_STATUS=PASS
                OCV_REASON="$OCV_PASSED tests passed; $orm_nfail data-dependent tests not evaluated (no opencv_extra testdata; each failed on a missing data file or is a known data test, see OPENCV-NOT-EVALUATED lines; set OPENCV_TEST_DATA_PATH to run them)"
            else
                OCV_STATUS=SKIP
                OCV_REASON="testdata missing: all $orm_nfail executed tests failed on missing opencv_extra data and none passed; set OPENCV_TEST_DATA_PATH"
            fi
        fi
    fi
    if [ "$OCV_STATUS" = FAIL ] && [ "$orm_failed_lines" -gt 0 ]; then
        orm_attr=0
        if [ -z "$orm_data" ] && ocv_module_needs_data "$orm_mod" "$OCV_MIXED_MODULES"; then
            orm_attr=1
        fi
        orm_dg="$(ocv_failure_digest "$orm_mod" "$orm_clean" "$orm_attr")"
        printf '%s\n' "$orm_dg"
        # Name the deciding test in the reason, with unique test counts
        # instead of raw FAILED lines (which include the gtest summary).
        case "$OCV_REASON" in
            "gtest reported FAILED tests"*)
                orm_first="$(printf '%s\n' "$orm_dg" | sed -n 's/^\[OPENCV-DIGEST\]\[[^]]*\] first counted failure: //p')"
                orm_counts="$(printf '%s\n' "$orm_dg" | sed -n 's/^\[OPENCV-DIGEST\]\[[^]]*\] \([0-9]* unique failed tests, [0-9]* counted as real failures\).*/\1/p')"
                if [ -n "$orm_first" ]; then
                    OCV_REASON="gtest reported failed tests (rc=$orm_rc, ${orm_counts:-see digest}), first: $orm_first"
                else
                    # Every failure is data-attributed, yet the module was not
                    # judged not-evaluated: gtest did not finish normally.
                    orm_want=1
                    if [ -n "$orm_rep" ] && [ "$orm_rep" -gt 0 ] 2>/dev/null; then
                        orm_want="$orm_rep"
                    fi
                    OCV_REASON="gtest did not finish normally (rc=$orm_rc, $orm_ran_lines of $orm_want summaries; the data attribution needs rc 0/1 and every summary): ${orm_counts:-failed tests}, see OPENCV-DIGEST and OPENCV-FAIL lines"
                fi
                ;;
        esac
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
