#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Shared runner logic of the KGSL suites that drive kgsl_uapi_client.py.
# Requires functestlib.sh and lib_display.sh to be sourced and a result
# initialised with test_result_init.

KGSL_CLIENT_PID=""
KGSL_FOLLOW_PID=""
KGSL_N_CASE=0
KGSL_SKIPALL=""
KGSL_FAILALL=""
KGSL_LOG_MARK=""

# kgsl_cleanup_client
# Stop a client that is still running. A client that is gone is already clean.
kgsl_cleanup_client() {
    if [ -n "$KGSL_CLIENT_PID" ] && kill -0 "$KGSL_CLIENT_PID" 2>/dev/null; then
        kill "$KGSL_CLIENT_PID" 2>/dev/null || true
        wait "$KGSL_CLIENT_PID" 2>/dev/null || true
    fi
    KGSL_CLIENT_PID=""
    kgsl_stop_follow
    return 0
}

# kgsl_stop_follow
# Stop the live console follower of the client output. Already gone is clean.
kgsl_stop_follow() {
    if [ -n "$KGSL_FOLLOW_PID" ]; then
        kill "$KGSL_FOLLOW_PID" 2>/dev/null || true
        wait "$KGSL_FOLLOW_PID" 2>/dev/null || true
    fi
    KGSL_FOLLOW_PID=""
    return 0
}

# kgsl_on_signal
# HUP/INT/TERM handler: stop the client and publish FAIL.
kgsl_on_signal() {
    kgsl_cleanup_client
    test_result_finalize FAIL "interrupted by a signal before the KGSL checks completed"
    exit 1
}

# kgsl_module_file
# Print the msm_kgsl module file installed for the running kernel (kgsl-dlkm),
# empty when the image does not ship it. KGSL_MODULES_DIR overrides the
# /lib/modules/<release> directory searched.
kgsl_module_file() {
    kmf_dir=${KGSL_MODULES_DIR:-/lib/modules/$(uname -r)}
    [ -d "$kmf_dir" ] || return 0
    find "$kmf_dir" -name 'msm_kgsl.ko*' 2>/dev/null | head -n 1
}

# kgsl_prepare <device> <client>
# Finish SKIP/FAIL when the KGSL node, python3 or the client are unusable and
# open the kernel log window. A missing node is a SKIP when the image does not
# ship the kgsl module (base image) and a FAIL when it does. Sets KGSL_LOG_MARK.
kgsl_prepare() {
    kp_dev=$1
    kp_client=$2
    if [ ! -c "$kp_dev" ]; then
        kp_drm=""
        for kp_c in /sys/class/drm/card[0-9]*; do
            case "${kp_c##*/}" in
                *-*) continue ;;
            esac
            [ -e "$kp_c/device/driver" ] || continue
            kp_drv=$(readlink "$kp_c/device/driver" 2>/dev/null)
            kp_drm="$kp_drm ${kp_c##*/}=${kp_drv##*/}"
        done
        kp_mod=no
        [ -d /sys/module/msm_kgsl ] && kp_mod=yes
        kp_ko=$(kgsl_module_file)
        log_info "KGSL inventory: $kp_dev absent, msm_kgsl module file=${kp_ko:-none} loaded=$kp_mod, DRM cards and drivers:${kp_drm:- none}"
        if [ -n "$kp_ko" ]; then
            log_info "KGSL kernel log lines:"
            dmesg 2>/dev/null | grep -iE 'kgsl|adreno|gmu' | tail -n 20
            test_result_finish FAIL "KGSL device $kp_dev is absent although the image ships the kgsl module ($kp_ko, from kgsl-dlkm; loaded=$kp_mod, DRM:${kp_drm:- none})"
        fi
        test_result_finish SKIP "KGSL device $kp_dev is absent and the image does not ship the kgsl module (kgsl-dlkm is installed only by meta-qcom-distro qcom-multimedia-proprietary-image.bb, the overlay image; loaded=$kp_mod, DRM:${kp_drm:- none})"
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        test_result_finish SKIP "python3 is not available, the bundled KGSL UAPI client cannot run"
    fi
    if [ ! -r "$kp_client" ]; then
        test_result_finish FAIL "KGSL UAPI client $kp_client is not readable"
    fi
    if ! KGSL_LOG_MARK=$(kernel_log_mark); then
        test_result_finish SKIP "GPU fault checking needs a readable kernel log (dmesg) around the run"
    fi
}

# kgsl_run_client <out-dir> <timeout-s> <client> <client-args...>
# Run the client, stream its INFO lines and record every CASE line. Sets
# KGSL_N_CASE, KGSL_SKIPALL and KGSL_FAILALL, finishes FAIL on FAILALL (the
# node exists but the GPU cannot be opened), SKIP on SKIPALL and records FAIL for
# a client that exited non-zero.
kgsl_run_client() {
    krc_out=$1
    krc_timeout=$2
    shift 2
    set -- python3 "$@"
    if command -v timeout >/dev/null 2>&1; then
        set -- timeout "$krc_timeout" "$@"
    fi
    log_info "Running: $*"
    # Create the output file before the client and the follower start: the
    # follower opens it at once and would race the client's own redirection.
    : >"$krc_out/client.out"
    "$@" >>"$krc_out/client.out" 2>"$krc_out/client.err" &
    KGSL_CLIENT_PID=$!
    # Stream the client output while it runs: a board that resets inside an
    # ioctl must leave the last case it started in the console log.
    # No pipeline: the follower is one subshell polling an open fd, so its
    # pid is the only process to kill (no orphan tail on interrupt).
    (
        exec 3<"$krc_out/client.out"
        while :; do
            if read -r krc_live <&3; then
                printf '[CLIENT] %s\n' "$krc_live"
            else
                sleep 1
            fi
        done
    ) &
    KGSL_FOLLOW_PID=$!
    krc_rc=0
    wait "$KGSL_CLIENT_PID" || krc_rc=$?
    KGSL_CLIENT_PID=""
    sleep 2
    kgsl_stop_follow
    log_info "Client exit status=$krc_rc, output=$krc_out/client.out"

    KGSL_N_CASE=0
    KGSL_SKIPALL=""
    KGSL_FAILALL=""
    while read -r krc_line; do
        case "$krc_line" in
            "INFO "*)
                : # already streamed live as [CLIENT]
                ;;
            "SKIPALL "*)
                KGSL_SKIPALL="${krc_line#SKIPALL }"
                ;;
            "FAILALL "*)
                KGSL_FAILALL="${krc_line#FAILALL }"
                ;;
            "CASE "*)
                krc_rest="${krc_line#CASE }"
                krc_name="${krc_rest%% *}"
                krc_rest="${krc_rest#* }"
                krc_status="${krc_rest%% *}"
                krc_detail="${krc_rest#* }"
                KGSL_N_CASE=$((KGSL_N_CASE + 1))
                case "$krc_status" in
                    PASS|FAIL|SKIP)
                        test_result_record "$krc_status" "$krc_name: $krc_detail"
                        ;;
                    *)
                        test_result_record FAIL "$krc_name: unparsable client status '$krc_status'"
                        ;;
                esac
                ;;
            *)
                log_warn "client: $krc_line"
                ;;
        esac
    done <"$krc_out/client.out"

    if [ -s "$krc_out/client.err" ]; then
        log_warn "client stderr (first 20 lines of $krc_out/client.err):"
        head -n 20 "$krc_out/client.err"
    fi
    if [ -n "$KGSL_FAILALL" ]; then
        log_info "KGSL kernel log lines:"
        dmesg 2>/dev/null | grep -iE 'kgsl|adreno|gmu' | tail -n 20
        test_result_finish FAIL "$KGSL_FAILALL"
    fi
    if [ -n "$KGSL_SKIPALL" ]; then
        test_result_finish SKIP "$KGSL_SKIPALL"
    fi
    if [ "$krc_rc" -ne 0 ]; then
        test_result_record FAIL "KGSL client exited with status=$krc_rc after $KGSL_N_CASE cases (124 means the ${krc_timeout}s timeout), see $krc_out/client.err"
    fi
    if [ "$KGSL_N_CASE" -eq 0 ]; then
        test_result_finish FAIL "KGSL client reported no case results, output=$krc_out/client.out"
    fi
}

# kgsl_finish <out-dir>
# Scan the kernel log window for GPU faults and finish the result. A run in
# which no case passed is SKIP unless a FAIL was recorded.
kgsl_finish() {
    kf_out=$1
    if kernel_log_since "$KGSL_LOG_MARK" "$kf_out/kernel-during-test.log"; then
        gpu_kernel_log_faults "$kf_out/kernel-during-test.log" >"$kf_out/gpu-faults.log" || true
        if [ -s "$kf_out/gpu-faults.log" ]; then
            log_fail "GPU or KGSL fault evidence in the run window (first 40 lines):"
            head -n 40 "$kf_out/gpu-faults.log"
            test_result_record FAIL "GPU/KGSL fault logged during the run, see $kf_out/gpu-faults.log"
        else
            log_info "kernel log clean of GPU/KGSL faults for the run window"
        fi
    else
        test_result_record SKIP "kernel log window unreadable after the run, fault check not performed"
    fi
    log_info "Summary: cases=$KGSL_N_CASE pass=$TEST_RESULT_PASS_COUNT fail=$TEST_RESULT_FAIL_COUNT skip=$TEST_RESULT_SKIP_COUNT"
    if [ "$TEST_RESULT_PASS_COUNT" -eq 0 ]; then
        test_result_finish_skip_unless_failed "No KGSL case passed, every case SKIPped (first: ${TEST_RESULT_FIRST_SKIP:-none})"
    fi
    test_result_finish
}
