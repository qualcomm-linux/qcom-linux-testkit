#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
#
# Shared helpers of the KGSL_* suites. They drive Runner/utils/kgsl_fence_client.py
# and judge its CASE lines. Source after functestlib.sh and lib_display.sh.
# KGSL_CLIENT lets the host test replace the client with a fixture.

# kgslf_opt_value <option>
# Print the value variable of one command line option.
kgslf_opt_value() {
    case "$1" in
        --timeout-ms) printf '%s\n' "${KG_TIMEOUT_MS:-}" ;;
        --iterations) printf '%s\n' "${KG_ITERATIONS:-}" ;;
        --cycles) printf '%s\n' "${KG_CYCLES:-}" ;;
        --workers) printf '%s\n' "${KG_WORKERS:-}" ;;
        --rounds) printf '%s\n' "${KG_ROUNDS:-}" ;;
        --samples) printf '%s\n' "${KG_SAMPLES:-}" ;;
        --warmup) printf '%s\n' "${KG_WARMUP:-}" ;;
        --max-contexts) printf '%s\n' "${KG_MAX_CONTEXTS:-}" ;;
        --max-slab-kb) printf '%s\n' "${KG_MAX_SLAB_KB:-}" ;;
        --goal-retire-p99-us) printf '%s\n' "${KG_GOAL_RETIRE:-}" ;;
        --goal-fence-p99-us) printf '%s\n' "${KG_GOAL_FENCE:-}" ;;
    esac
}

# kgslf_usage <testname> <allowed options>
kgslf_usage() {
    printf 'Usage: %s [options]\n' "$1"
    printf 'Options (each takes one non-negative decimal value):\n'
    printf '  --wall-timeout <s>  Bound of the whole client run (default %s)\n' "$KG_WALL"
    for ku_opt in $2; do
        printf '  %s <n>  default %s\n' "$ku_opt" "$(kgslf_opt_value "$ku_opt")"
    done
}

# kgslf_parse_args <testname> <allowed options> <arguments>...
# Parse the command line. Unknown options, missing and non-numeric values FAIL
# and publish the result file.
kgslf_parse_args() {
    kpa_name=$1
    KG_ALLOWED=$2
    shift 2
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            kgslf_usage "$kpa_name" "$KG_ALLOWED"
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        if ! printf '%s\n' "$2" | grep -Eq '^[0-9]{1,9}$'; then
            test_result_finish FAIL "Option $1 needs a non-negative decimal integer of at most nine digits, got: $2"
        fi
        case "$1" in
            --wall-timeout) KG_WALL=$2 ;;
            *)
                case " $KG_ALLOWED " in
                    *" $1 "*) ;;
                    *) test_result_finish FAIL "Unknown option=$1" ;;
                esac
                case "$1" in
                    --timeout-ms) KG_TIMEOUT_MS=$2 ;;
                    --iterations) KG_ITERATIONS=$2 ;;
                    --cycles) KG_CYCLES=$2 ;;
                    --workers) KG_WORKERS=$2 ;;
                    --rounds) KG_ROUNDS=$2 ;;
                    --samples) KG_SAMPLES=$2 ;;
                    --warmup) KG_WARMUP=$2 ;;
                    --max-contexts) KG_MAX_CONTEXTS=$2 ;;
                    --max-slab-kb) KG_MAX_SLAB_KB=$2 ;;
                    --goal-retire-p99-us) KG_GOAL_RETIRE=$2 ;;
                    --goal-fence-p99-us) KG_GOAL_FENCE=$2 ;;
                    *) test_result_finish FAIL "Unknown option=$1" ;;
                esac
                ;;
        esac
        shift 2
    done
    for kpa_opt in --timeout-ms --iterations --cycles --rounds --samples --max-contexts --max-slab-kb; do
        case " $KG_ALLOWED " in
            *" $kpa_opt "*)
                if [ "$(kgslf_opt_value "$kpa_opt")" = 0 ]; then
                    test_result_finish FAIL "Option $kpa_opt must be at least 1"
                fi
                ;;
        esac
    done
    if [ "$KG_WALL" = 0 ]; then
        test_result_finish FAIL "Option --wall-timeout must be at least 1"
    fi
}

# kgslf_parse_case_line <line>
# Split "CASE <name> <STATUS> <detail>" into KG_C_NAME, KG_C_STATUS, KG_C_DETAIL.
kgslf_parse_case_line() {
    kpc_rest=${1#CASE }
    KG_C_NAME=${kpc_rest%% *}
    kpc_rest=${kpc_rest#* }
    KG_C_STATUS=${kpc_rest%% *}
    case "$kpc_rest" in
        *" "*) KG_C_DETAIL=${kpc_rest#* } ;;
        *) KG_C_DETAIL="" ;;
    esac
}

# kgslf_record_cases <client-output> <kpi-table>
# Record every CASE line, store KPI lines, return 0 when a SUMMARY was seen.
kgslf_record_cases() {
    krc_summary=1
    krc_cases=0
    : >"$2"
    while IFS= read -r krc_line; do
        case "$krc_line" in
            "CASE "*)
                kgslf_parse_case_line "$krc_line"
                krc_cases=$((krc_cases + 1))
                case "$KG_C_STATUS" in
                    PASS|FAIL|SKIP)
                        test_result_record "$KG_C_STATUS" "$KG_C_NAME: $KG_C_DETAIL"
                        ;;
                    *)
                        test_result_record FAIL "$KG_C_NAME: unparsable status in client line: $krc_line"
                        ;;
                esac
                ;;
            "KPI "*)
                printf '%s\n' "${krc_line#KPI }" >>"$2"
                ;;
            "SUMMARY "*)
                krc_summary=0
                ;;
        esac
    done <"$1"
    if [ "$krc_cases" -eq 0 ]; then
        test_result_record FAIL "KGSL client produced no CASE line"
    fi
    return "$krc_summary"
}

# Module regex gpu_kernel_log_faults (lib_display.sh) attributes fault
# blocks with; reused here to split counted blocks from other owners' blocks.
KGSLF_GPU_MODULES='msm_gpu|adreno|a[2-8]xx_|msm_gem|msm_ringbuffer|freedreno|kgsl'
# KGSL's own GMU/RGMU error report, which gpu_kernel_log_faults does not
# match: the "[ GMU error ]" / "[ RGMU error ]" banner, its "Timeout waiting
# for lowest idle level ..." line (adreno_gen7_gmu.c, adreno_a6xx_gmu.c,
# adreno_a6xx_rgmu.c) and the "snapshot created at pa ..." line that follows a
# GMU or GPU snapshot. Also any GPU, GMU or RGMU device line (device names
# ending in gpu, gmu or rgmu, e.g. 3d6a000.gmu, 506a000.rgmu, x.qcom,rgmu)
# naming a timeout or a failure in either case, and an RGMU line naming an
# error ("RGMU oob irq error", adreno_a6xx_rgmu.c).
KGSLF_GMU_REPORT_ERE='\[ R?GMU error \]|[^ ]+ [0-9a-f]+\.[a-z,-]*(gpu|gmu): .*([Tt]imeout|[Tt]imed out|[Ff]ail)|[^ ]+ [0-9a-f]+\.[a-z,-]*rgmu: .*[Ee]rror|kgsl kgsl-3d0: .*snapshot created'
# Lines worth showing as benign: they name the GPU stack or carry an error
# keyword, yet no fault rule counted them.
KGSLF_CANDIDATE_RE='kgsl|adreno|gpu|gmu|smmu|iommu|[Ee]rror|[Ff]ail|[Tt]imed? ?out|WARNING|BUG'

# kgslf_report_fault_scan <mark> <window-file> <faults-file>
# Print the kernel fault scan of one client run and set KGSL_FAULTS_COUNTED
# and KGSL_FIRST_FAULT. Parameters: source, window mark and status, lines
# read, rule set. Counted lines (those gpu_kernel_log_faults returns, plus
# the KGSLF_GMU_REPORT_ERE lines of the window) are printed once each, in
# kernel log order, tagged with the rule that matched (oops/WARN block in
# GPU code first, then the KGSL GMU report, then msm GPU/GMU, then KGSL).
# Fault blocks of other owners are printed as not counted; every other candidate
# line (GPU stack or error keyword) is printed as benign with the rule
# "no fault rule matched". The summary gives collected, benign, other and
# counted, and the earliest counted line.
kgslf_report_fault_scan() {
    krfs_win=$2
    krfs_f=$3
    krfs_read=$(wc -l <"$krfs_win" 2>/dev/null | tr -d '[:space:]')
    krfs_read=${krfs_read:-0}
    log_info "Kernel fault scan: source=dmesg window=after mark '$1' status=${KERNEL_LOG_SINCE_STATUS:-unknown} lines_read=$krfs_read rules=gpu_kernel_log_faults (oops/WARN blocks in /$KGSLF_GPU_MODULES/ code; msm GPU/GMU fault, hang and device errors; KGSL page fault, hang, timeout and kgsl-3d0 errors) + KGSL GMU report (/$KGSLF_GMU_REPORT_ERE/) candidates=/$KGSLF_CANDIDATE_RE/"
    if [ "${KERNEL_LOG_SINCE_STATUS:-exact}" != exact ]; then
        log_warn "Kernel log window status is '${KERNEL_LOG_SINCE_STATUS:-unknown}', not exact: lines of the run can be missing or older lines included"
    fi
    grep -E "$KGSLF_GMU_REPORT_ERE" "$krfs_win" >>"$krfs_f" 2>/dev/null || :
    kernel_log_split_faults "$krfs_win" "$KGSLF_GPU_MODULES" "$krfs_f.blocks" "$krfs_f.other" >/dev/null 2>&1
    # One pass over the window keeps kernel log order and counts a line once.
    # ENVIRON, not -v, for the GMU regex: awk -v would unescape its backslashes.
    KRFS_GMU_ERE=$KGSLF_GMU_REPORT_ERE awk -v blocks="$krfs_f.blocks" -v faults="$krfs_f" '
        BEGIN {
            while ((getline l < blocks) > 0) blk[l] = 1
            while ((getline l < faults) > 0) cnt[l] = 1
        }
        ($0 in cnt) && !seen[$0]++ {
            if ($0 in blk) r = "gpu-oops-block"
            else if ($0 ~ ENVIRON["KRFS_GMU_ERE"]) r = "kgsl-gmu-report"
            else if ($0 ~ /\*\*\* gpu fault|gpu fault ring [0-9]|hangcheck (detected gpu lockup|recover)|[^ ]+ [0-9a-f]+\.(gpu|gmu): /) r = "msm-gpu-fault"
            else r = "kgsl-fault"
            print "[" r "] " $0
        }' "$krfs_win" >"$krfs_f.rules" 2>/dev/null
    sed 's/^\[[a-z-]*\] //' "$krfs_f.rules" >"$krfs_f"
    KGSL_FAULTS_COUNTED=$(wc -l <"$krfs_f" 2>/dev/null | tr -d '[:space:]')
    KGSL_FAULTS_COUNTED=${KGSL_FAULTS_COUNTED:-0}
    KGSL_FIRST_FAULT=$(head -n 1 "$krfs_f" 2>/dev/null)
    [ "$KGSL_FAULTS_COUNTED" -gt 0 ] && log_file_with_label KGSL-FAULT-COUNTED "$krfs_f.rules" 40
    krfs_other=$(wc -l <"$krfs_f.other" 2>/dev/null | tr -d '[:space:]')
    krfs_other=${krfs_other:-0}
    if [ "$krfs_other" -gt 0 ]; then
        sed 's/^/[other owner, not counted] /' "$krfs_f.other" >"$krfs_f.other.rules"
        log_file_with_label KGSL-FAULT-NOT-COUNTED "$krfs_f.other.rules" 40
    fi
    awk -v faults="$krfs_f" -v other="$krfs_f.other" -v re="$KGSLF_CANDIDATE_RE" '
        BEGIN {
            while ((getline l < faults) > 0) skip[l] = 1
            while ((getline l < other) > 0) skip[l] = 1
        }
        !($0 in skip) && $0 ~ re { print "[benign: no fault rule matched] " $0 }' \
        "$krfs_win" >"$krfs_f.benign" 2>/dev/null
    krfs_benign=$(wc -l <"$krfs_f.benign" 2>/dev/null | tr -d '[:space:]')
    krfs_benign=${krfs_benign:-0}
    [ "$krfs_benign" -gt 0 ] && log_file_with_label KGSL-FAULT-BENIGN "$krfs_f.benign" 40
    log_info "Kernel fault scan summary: collected=$((KGSL_FAULTS_COUNTED + krfs_other + krfs_benign)) benign=$krfs_benign other_not_counted=$krfs_other counted=$KGSL_FAULTS_COUNTED${KGSL_FIRST_FAULT:+ first_counted=$KGSL_FIRST_FAULT}"
}

# kgslf_device_absent_finish <device>
# Finish the test when the KGSL device node is absent. SKIP only when the
# running kernel has no msm_kgsl module (the image does not ship kgsl-dlkm,
# as on the base image); when the module is installed or loaded the overlay
# component is shipped but unusable, so FAIL with the module state, the GPU
# node's bound driver and the KGSL probe lines of the kernel log.
kgslf_device_absent_finish() {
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
    dmesg 2>/dev/null | grep -iE 'kgsl|adreno' | tail -n 20 >"$PWD/kgsl-probe.$$" 2>/dev/null
    log_file_with_label KGSL-PROBE "$PWD/kgsl-probe.$$" 20
    rm -f "$PWD/kgsl-probe.$$"
    test_result_finish FAIL "KGSL device $1 is absent although msm_kgsl is shipped (module='${kdaf_mod:-none}' loaded=$kdaf_loaded, GPU node driver(s):${kdaf_drv:- none}): the overlay component did not create its device"
}

# kgslf_run_suite <testname> <mode>
# Run the client in <mode> with the options of this suite, judge it, finish.
kgslf_run_suite() {
    krs_name=$1
    krs_mode=$2
    if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3 grep awk; then
        test_result_finish SKIP "python3 is required for the KGSL UAPI client and is missing from this image"
    fi
    krs_client=${KGSL_CLIENT:-$TOOLS/kgsl_fence_client.py}
    if [ ! -r "$krs_client" ]; then
        test_result_finish FAIL "KGSL client $krs_client is missing from the checkout"
    fi
    # Seed a sane wall clock and let NTP settle once, so log timestamps are
    # meaningful; every client duration is measured on CLOCK_MONOTONIC.
    ensure_reasonable_clock || log_warn "System clock could not be seeded, log timestamps may be from 1970"
    wait_for_time_sync || log_info "Clock not synchronized (no time source or still unsynchronized), durations stay monotonic"
    OUT_DIR=$(test_create_run_directory "$PWD/results/$krs_name") ||
        test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"
    log_info "Target: $(uname -srm), image mode: KGSL (Config 2/overlay image only)"
    log_info "Client: $krs_client, python: $(python3 --version 2>&1), mode=$krs_mode"
    if [ -c /dev/kgsl-3d0 ]; then
        log_info "Device: $(ls -l /dev/kgsl-3d0 2>&1)"
    else
        kgslf_device_absent_finish /dev/kgsl-3d0
    fi
    set --
    for krs_opt in $KG_ALLOWED; do
        krs_val=$(kgslf_opt_value "$krs_opt")
        if [ -n "$krs_val" ]; then
            set -- "$@" "$krs_opt" "$krs_val"
        fi
    done
    log_info "Command: python3 $krs_client $krs_mode $* (wall timeout ${KG_WALL}s)"
    krs_nolog=""
    krs_mark=$(kernel_log_mark 2>/dev/null) || krs_mark=""
    if [ -z "$krs_mark" ]; then
        if command -v dmesg >/dev/null 2>&1; then
            # kernel_log_mark falls back to a line count without /dev/kmsg,
            # so it fails only when dmesg itself cannot be read
            krs_nolog="kernel_log_mark failed: dmesg could not be read (uid $(id -u 2>/dev/null); kernel.dmesg_restrict=$(cat /proc/sys/kernel/dmesg_restrict 2>/dev/null || echo unknown))"
        else
            krs_nolog="dmesg not found"
        fi
    fi
    run_with_timeout_log "$KG_WALL" "$OUT_DIR/client.log" python3 "$krs_client" "$krs_mode" "$@"
    krs_rc=$?
    log_file_with_label KGSL-CLIENT "$OUT_DIR/client.log" 400
    if ! kgslf_record_cases "$OUT_DIR/client.log" "$OUT_DIR/kpi.tsv"; then
        test_result_record FAIL "KGSL client ended without a SUMMARY line (exit status $krs_rc, wall timeout ${KG_WALL}s), a hang or crash, last output follows"
        log_file_tail_with_label KGSL-CLIENT-TAIL "$OUT_DIR/client.log" 20
    elif [ "$krs_rc" -ne 0 ]; then
        test_result_record FAIL "KGSL client exited with status $krs_rc after its SUMMARY line"
    fi
    if [ -s "$OUT_DIR/kpi.tsv" ]; then
        log_info "KPI results (name unit samples median/min/max/p99), build: Config 2/overlay image:"
        log_file_with_label KGSL-KPI "$OUT_DIR/kpi.tsv" 50
    fi
    if [ -n "$krs_mark" ] && ! kernel_log_since "$krs_mark" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
        krs_nolog="reading the kernel log after mark '$krs_mark' failed (window=${KERNEL_LOG_SINCE_STATUS:-unavailable})"
    fi
    if [ -z "${krs_nolog:-}" ]; then
        gpu_kernel_log_faults "$OUT_DIR/kernel-during-test.log" >"$OUT_DIR/gpu-faults.log" 2>/dev/null
        kgslf_report_fault_scan "$krs_mark" "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/gpu-faults.log"
        if [ "$KGSL_FAULTS_COUNTED" -gt 0 ]; then
            test_result_record FAIL "$KGSL_FAULTS_COUNTED GPU or KGSL fault line(s) were logged during the run, first: $(printf '%s' "$KGSL_FIRST_FAULT" | cut -c1-200)"
        else
            log_info "No GPU or KGSL fault in the kernel log window of this run"
        fi
    else
        test_result_record SKIP "kernel fault gate not run: $krs_nolog; the client results above still decide"
    fi
    test_result_finish
}
