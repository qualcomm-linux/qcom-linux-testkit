#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# kgsl_run_case <name> [client-args...]
# Run one kgsl_uapi_client.py case with its own kernel log window and record
# one result. Needs OUT_DIR, CLIENT, DEVICE and CASE_TIMEOUT from the caller.
# Per-case evidence: <name>.log, <name>.kernel.log, <name>.faults.log.
kgsl_run_case() {
    krc_name="$1"
    shift
    krc_log="$OUT_DIR/$krc_name.log"
    krc_win="$OUT_DIR/$krc_name.kernel.log"
    if ! krc_mark=$(kernel_log_mark); then
        test_result_record SKIP "$krc_name: GPU health validation needs a readable kernel log (dmesg)"
        return 0
    fi
    # Cap the case timeout at the remaining total budget when the caller
    # keeps one (TOTAL_BUDGET and START_TS), so the budget is a hard bound.
    krc_to="$CASE_TIMEOUT"
    if [ -n "${TOTAL_BUDGET:-}" ] && [ -n "${START_TS:-}" ]; then
        krc_left=$((TOTAL_BUDGET - ($(get_monotonic_seconds) - START_TS)))
        if [ "$krc_left" -lt 1 ]; then
            krc_left=1
        fi
        if [ "$krc_left" -lt "$krc_to" ]; then
            krc_to="$krc_left"
            log_info "$krc_name: case timeout capped to ${krc_to}s by the remaining total budget"
        fi
    fi
    if [ -n "${BOUNDED_TIMEOUT_PID:-}" ]; then
        test_result_record FAIL "$krc_name: not run, an earlier client pid=$BOUNDED_TIMEOUT_PID survived TERM/KILL and still owns the bounded-timeout slot"
        return 0
    fi
    krc_t0=$(get_monotonic_seconds)
    log_info "Run ($krc_name, bound ${krc_to}s): python3 $CLIENT --device $DEVICE --case $krc_name --results-dir $OUT_DIR --timeout $krc_to $*"
    krc_wait="$OUT_DIR/$krc_name.wait-state"
    run_with_bounded_timeout_capture "$krc_to" "$krc_wait" python3 "$CLIENT" --device "$DEVICE" --case "$krc_name" --results-dir "$OUT_DIR" --timeout "$krc_to" "$@" >"$krc_log" 2>&1
    krc_status=$?
    krc_expired=${BOUNDED_TIMEOUT_EXPIRED:-0}
    log_info "$krc_name: elapsed=$(($(get_monotonic_seconds) - krc_t0))s timeout=${krc_to}s exit=$krc_status"
    log_file_with_label "$krc_name" "$krc_log" 60
    krc_result=$(sed -n 's/^kgsl-uapi: RESULT //p' "$krc_log" | tail -n 1)
    krc_reason=${krc_result#* }
    if ! kernel_log_since "$krc_mark" "$krc_win"; then
        test_result_record FAIL "$krc_name: kernel log became unavailable after the case"
        return 0
    fi
    gpu_kernel_log_faults "$krc_win" >"$OUT_DIR/$krc_name.faults.log"
    kgsl_report_fault_scan "$krc_name" "$krc_mark" "$krc_win" "$OUT_DIR/$krc_name.faults.log"
    if [ "$KGSL_FAULTS_COUNTED" -gt 0 ]; then
        test_result_record FAIL "$krc_name: kernel faults logged during the case, $KGSL_FAULTS_COUNTED KGSL/GPU kernel fault line(s), first: $KGSL_FIRST_FAULT"
        return 0
    fi
    if [ "$krc_status" -eq 125 ] && [ "$krc_expired" -ne 1 ]; then
        test_result_record FAIL "$krc_name: client not started, run_with_bounded_timeout refused the launch (status 125, timeout '${krc_to}', owner pid '${BOUNDED_TIMEOUT_PID:-none}')"
        return 0
    fi
    if [ "$krc_expired" -eq 1 ] && { [ "$krc_status" -eq 124 ] || [ "$krc_status" -eq 125 ]; }; then
        # Name where the client was waiting in the kernel (State, wchan, stack).
        bounded_timeout_log_wait_state "$krc_name-wait-state" "$krc_wait"
        krc_state=$(sed -n 's/^State:[[:space:]]*//p' "$krc_wait" 2>/dev/null | head -n 1)
        krc_wchan=$(awk '/\/wchan ---$/ { getline; print; exit }' "$krc_wait" 2>/dev/null)
        if [ "$krc_status" -eq 125 ]; then
            test_result_record FAIL "$krc_name: client hung for ${krc_to}s and survived TERM/KILL (State: ${krc_state:-unknown} wchan=${krc_wchan:-unknown}), no result"
        else
            test_result_record FAIL "$krc_name: client hung, no result within ${krc_to}s (State: ${krc_state:-unknown} wchan=${krc_wchan:-unknown})"
        fi
        return 0
    fi
    case "$krc_status:$krc_result" in
        0:PASS\ *)
            test_result_record PASS "$krc_name: $krc_reason"
            ;;
        1:FAIL\ *)
            test_result_record FAIL "$krc_name: $krc_reason"
            ;;
        2:SKIP\ *)
            test_result_record SKIP "$krc_name: $krc_reason"
            ;;
        *)
            test_result_record FAIL "$krc_name: client exit=$krc_status without a matching RESULT line (result='$krc_result'), inspect $krc_log"
            ;;
    esac
}

# KGSL's own GMU/RGMU error report, which gpu_kernel_log_faults does not
# match: the "[ GMU error ]" / "[ RGMU error ]" banner, its "Timeout waiting
# for lowest idle level ..." line (adreno_gen7_gmu.c, adreno_a6xx_gmu.c,
# adreno_a6xx_rgmu.c) and the "snapshot created at pa ..." line that follows a
# GMU or GPU snapshot. Also any GPU, GMU or RGMU device line (device names
# ending in gpu, gmu or rgmu, e.g. 3d6a000.gmu, 506a000.rgmu, x.qcom,rgmu)
# naming a timeout or a failure in either case, and an RGMU line naming an
# error ("RGMU oob irq error", adreno_a6xx_rgmu.c).
KGSL_GMU_REPORT_ERE='\[ R?GMU error \]|[^ ]+ [0-9a-f]+\.[a-z,-]*(gpu|gmu): .*([Tt]imeout|[Tt]imed out|[Ff]ail)|[^ ]+ [0-9a-f]+\.[a-z,-]*rgmu: .*[Ee]rror|kgsl kgsl-3d0: .*snapshot created'

# kgsl_report_fault_scan <case> <mark> <window> <faults-file>
# Print the kernel fault scan of one case: its parameters and window, the
# benign rule set (none: no kgsl message for a refused request matches a
# fault rule, so every collected line counts), every counted line with the
# rule class that matched it, and the collected/benign/counted summary.
# Adds the KGSL_GMU_REPORT_ERE lines of <window> to <faults-file>, rewrites it
# to the counted lines in kernel log order, each line once, and sets
# KGSL_FAULTS_COUNTED and KGSL_FIRST_FAULT (the earliest counted line).
kgsl_report_fault_scan() {
    krfs_name=$1
    krfs_faults=$4
    krfs_read=$(wc -l <"$3" 2>/dev/null | tr -d '[:space:]')
    case "$2" in
        '' | *[!0-9]*)
            if dmesg 2>/dev/null | grep -qF -- "$2"; then
                krfs_win="after marker '$2'"
            else
                krfs_win="whole retained log (marker '$2' rotated out of the ring buffer)"
            fi
            ;;
        *)
            krfs_win="after kernel log line $2 (line-count mark, approximate once the ring buffer wraps)"
            ;;
    esac
    log_info "Kernel fault scan ($krfs_name): source=dmesg window=$krfs_win lines_read=${krfs_read:-0} rules=gpu_kernel_log_faults (msm GPU/GMU fault, hang and device errors; KGSL page fault, hang, timeout and kgsl-3d0 errors; oops/WARN blocks in msm GPU or KGSL code) + KGSL GMU report ($KGSL_GMU_REPORT_ERE)"
    log_info "Kernel fault scan ($krfs_name) benign rules: none, every collected line is counted"
    grep -E "$KGSL_GMU_REPORT_ERE" "$3" >>"$krfs_faults" 2>/dev/null || :
    # Window order, one entry per line: the three gpu_kernel_log_faults
    # passes append their matches rule by rule and may repeat a line.
    awk 'NR == FNR { want[$0] = 1; next } ($0 in want) && !seen[$0]++ { print }' \
        "$krfs_faults" "$3" >"$krfs_faults.ordered" 2>/dev/null || : >"$krfs_faults.ordered"
    cp "$krfs_faults.ordered" "$krfs_faults"
    KGSL_FAULTS_COUNTED=$(wc -l <"$krfs_faults" 2>/dev/null | tr -d '[:space:]')
    KGSL_FAULTS_COUNTED=${KGSL_FAULTS_COUNTED:-0}
    KGSL_FIRST_FAULT=$(head -n 1 "$krfs_faults" 2>/dev/null)
    if [ "$KGSL_FAULTS_COUNTED" -gt 0 ]; then
        # ENVIRON, not -v: awk -v would unescape the regex backslashes.
        KRFS_GMU_ERE=$KGSL_GMU_REPORT_ERE awk '
            $0 ~ ENVIRON["KRFS_GMU_ERE"] { print "[kgsl-gmu-report] " $0; next }
            /\*\*\* gpu fault|gpu fault ring [0-9]|hangcheck (detected gpu lockup|recover)|[^ ]+ [0-9a-f]+\.(gpu|gmu): / { print "[msm-gpu-fault] " $0; next }
            /(GPU|LPAC) PAGE FAULT|GPU hang detected|gpu timeout ctx [0-9]|Fault id:[0-9]+|Fault in global memory|fault and GX is|kgsl kgsl-3d0: / { print "[kgsl-fault] " $0; next }
            { print "[gpu-oops-block] " $0 }
        ' "$krfs_faults" >"$krfs_faults.rules"
        log_file_with_label "$krfs_name-fault-counted" "$krfs_faults.rules" 40
    fi
    log_info "Kernel fault scan ($krfs_name) summary: collected=$KGSL_FAULTS_COUNTED benign=0 counted=$KGSL_FAULTS_COUNTED${KGSL_FIRST_FAULT:+ first_counted=$KGSL_FIRST_FAULT}"
}

# kgsl_require_uint <option> <value> <minimum> [maximum]
# Finish the suite with FAIL unless <value> is a decimal integer without
# leading zeros from <minimum> to [maximum] (default 999999999), naming the
# option, the accepted range and the value.
kgsl_require_uint() {
    if ! is_decimal_in_range "$2" "$3" "${4:-999999999}"; then
        test_result_finish FAIL "$1 must be a decimal integer from $3 to ${4:-999999999}, got=$2"
    fi
}

# kgsl_device_absent_finish <device>
# Finish the test when the KGSL device node is absent. SKIP only when the
# running kernel has no msm_kgsl module (the image does not ship kgsl-dlkm,
# as on the base image); when the module is installed or loaded the overlay
# component is shipped but unusable. One bounded modprobe is tried first and
# the function returns when the node then appears. Otherwise FAIL with the module state, the GPU
# node's bound driver and the KGSL probe lines of the kernel log.
kgsl_device_absent_finish() {
    kdaf_mod=$(find_kernel_module msm_kgsl running 2>/dev/null)
    kdaf_loaded=no
    is_module_loaded msm_kgsl && kdaf_loaded=yes
    kdaf_drv=""
    for kdaf_n in /sys/bus/platform/devices/*.gpu /sys/bus/platform/devices/*.qcom,kgsl-3d0; do
        [ -e "$kdaf_n" ] || continue
        kdaf_drv="$kdaf_drv ${kdaf_n##*/}=$(basename "$(readlink -f "$kdaf_n/driver" 2>/dev/null)" 2>/dev/null)"
    done
    log_info "KGSL device $1 absent: msm_kgsl module file='${kdaf_mod:-none}' loaded=$kdaf_loaded GPU node driver(s):${kdaf_drv:- none found}"
    if [ -z "$kdaf_mod" ] && [ "$kdaf_loaded" = no ]; then
        test_result_finish SKIP "KGSL device $1 is absent and the running kernel has no msm_kgsl module: the image does not ship kgsl-dlkm (Config 2/overlay image only, qcom-multimedia-proprietary-image)"
    fi
    if [ "$kdaf_loaded" = no ] && command -v modprobe >/dev/null 2>&1; then
        log_info "KGSL device $1 absent, msm_kgsl not loaded: one bounded modprobe msm_kgsl"
        kdaf_out=$(modprobe msm_kgsl 2>&1)
        kdaf_rc=$?
        log_info "modprobe msm_kgsl rc=$kdaf_rc output='${kdaf_out:-none}'"
        kdaf_i=0
        while [ "$kdaf_i" -lt 5 ] && [ ! -c "$1" ]; do
            sleep 1
            kdaf_i=$((kdaf_i + 1))
        done
        if [ -c "$1" ]; then
            log_info "KGSL device $1 present after modprobe msm_kgsl, continuing"
            return 0
        fi
        kdaf_loaded=no
        if is_module_loaded msm_kgsl; then kdaf_loaded=yes; fi
        log_info "KGSL device $1 still absent after modprobe rc=$kdaf_rc loaded=$kdaf_loaded"
        case "$kdaf_drv" in
            *=msm*|*=adreno*)
                if [ "$kdaf_rc" -ne 0 ]; then
                    test_result_finish SKIP "KGSL device $1 absent: modprobe msm_kgsl failed rc=$kdaf_rc '${kdaf_out:-none}' and the GPU node is bound to the msm DRM driver (${kdaf_drv# }), overlay DTB or kgsl-dlkm precondition not met"
                fi
                ;;
        esac
    fi
    dmesg 2>/dev/null | grep -iE 'kgsl|adreno' | tail -n 20 >"$PWD/kgsl-probe.$$" 2>/dev/null
    log_file_with_label KGSL-PROBE "$PWD/kgsl-probe.$$" 20
    rm -f "$PWD/kgsl-probe.$$"
    test_result_finish FAIL "KGSL device $1 is absent although msm_kgsl is shipped (module='${kdaf_mod:-none}' loaded=$kdaf_loaded, GPU node driver(s):${kdaf_drv:- none}): the overlay component did not create its device"
}
