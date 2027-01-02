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

# kgsl_log_blocked_tasks <label> [proc-root]
# After a readiness probe timeout, print every task in uninterruptible sleep (D) or
# waiting in a TrustZone SCM call: pid, comm, State, wchan and up to 12 kernel stack
# lines, at most 32 tasks. Then print the restart count of the boot-time GPU client
# (weston) and of rmtfs, when systemd reports one. Sets KGSL_SCM_WAITER=1 when a task
# sleeps in qcom_scm_wait_for_wq_completion: the GPU first open then waits for the
# global SCM lock that this sleeper holds.
kgsl_log_blocked_tasks() {
    kb_label=$1
    kb_root=${2:-/proc}
    KGSL_SCM_WAITER=0
    kb_n=0
    for kb_dir in "$kb_root"/[0-9]*; do
        [ -r "$kb_dir/status" ] || continue
        kb_state=$(sed -n 's/^State:[[:space:]]*//p' "$kb_dir/status" 2>/dev/null)
        kb_wchan=$(cat "$kb_dir/wchan" 2>/dev/null)
        kb_scm=0
        case "$kb_wchan" in
            qcom_scm_wait_for_wq_completion*) kb_scm=1 ;;
        esac
        if [ "$kb_scm" -eq 0 ] && [ -r "$kb_dir/stack" ] &&
            grep -q 'qcom_scm_wait_for_wq_completion' "$kb_dir/stack" 2>/dev/null; then
            kb_scm=1
        fi
        case "$kb_state" in
            D*) ;;
            *) [ "$kb_scm" -eq 1 ] || continue ;;
        esac
        if [ "$kb_scm" -eq 1 ]; then
            KGSL_SCM_WAITER=1
        fi
        kb_n=$((kb_n + 1))
        if [ "$kb_n" -gt 32 ]; then
            log_info "[$kb_label] more than 32 blocked tasks, the rest is not printed"
            break
        fi
        log_info "[$kb_label] pid=${kb_dir##*/} comm=$(cat "$kb_dir/comm" 2>/dev/null) State: ${kb_state:-?} wchan=${kb_wchan:-?}"
        if [ -r "$kb_dir/stack" ]; then
            head -n 12 "$kb_dir/stack" 2>/dev/null | while IFS= read -r kb_line; do
                log_info "[$kb_label]   $kb_line"
            done
        fi
    done
    if [ "$kb_n" -eq 0 ]; then
        log_info "[$kb_label] no task in D state or in an SCM wait"
    fi
    if command -v systemctl >/dev/null 2>&1; then
        for kb_unit in weston.service rmtfs.service; do
            kb_restarts=$(systemctl show -p NRestarts --value "$kb_unit" 2>/dev/null)
            log_info "[$kb_label] $kb_unit NRestarts=${kb_restarts:-unknown}"
        done
    fi
    return 0
}

# Run the client in <mode>, record each CASE line as one testcase result, keep
# KPI rows in a table, gate on the GPU kernel log window, then finish.
# kgsl_run <mode> <testname> <client-dir>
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
    # Seed the wall clock before the first step so console timestamps can be
    # correlated; every duration and budget stays on the monotonic clock.
    if ! ensure_reasonable_clock; then
        log_warn "System clock could not be seeded from a local time source, console timestamps may be wrong"
    fi
    if ! wait_for_time_sync; then
        log_info "Clock not synchronized, it may still step; the suite times only with monotonic clocks"
    fi
    log_info "Clock: $(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null) uptime=$(awk '{ print $1 }' /proc/uptime 2>/dev/null)s"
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
    log_info "Run (readiness probe, bound ${kr_probe_timeout}s): python3 $kr_client --mode probe --device $KGSL_DEVICE"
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
            kgsl_log_blocked_tasks KGSL-blocked
            kr_step=$(sed -n 's/^INFO step //p' "$OUT_DIR/probe.log" | tail -n 1)
            kr_scm=""
            if [ "$KGSL_SCM_WAITER" -eq 1 ]; then
                kr_scm="; a task sleeps in a TrustZone SCM wait queue (qcom_scm_wait_for_wq_completion) holding the SCM lock that the GPU first open needs"
            fi
            test_result_finish FAIL "KGSL readiness probe did not return within ${kr_probe_timeout}s, blocked at step '${kr_step:-python start}' on $KGSL_DEVICE (exit status=$kr_status)${kr_scm}; kernel wait state and blocked tasks above, $OUT_DIR/probe-state.log"
        fi
        test_result_finish FAIL "KGSL readiness probe failed (exit status=$kr_status): ${kr_result:-no RESULT line}, see $OUT_DIR/probe.log"
    fi

    # The client stops sampling at two thirds of the bound so it still
    # publishes its verdict before run_with_bounded_timeout_capture fires.
    kr_budget=$((KGSL_TIMEOUT * 2 / 3))
    log_info "Run ($kr_mode, bound ${KGSL_TIMEOUT}s, client budget ${kr_budget}s): python3 $kr_client --mode $kr_mode --budget $kr_budget --device $KGSL_DEVICE --iterations $KGSL_ITERATIONS --duration $KGSL_DURATION --workers $KGSL_WORKERS --samples $KGSL_SAMPLES --warmup $KGSL_WARMUP --max-median-us $KGSL_MAX_MEDIAN_US"
    run_with_bounded_timeout_capture "$KGSL_TIMEOUT" "$OUT_DIR/client-state.log" \
        python3 "$kr_client" --mode "$kr_mode" \
        --device "$KGSL_DEVICE" --iterations "$KGSL_ITERATIONS" --duration "$KGSL_DURATION" \
        --budget "$kr_budget" --workers "$KGSL_WORKERS" --samples "$KGSL_SAMPLES" --warmup "$KGSL_WARMUP" \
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
        kgsl_report_fault_scan "$kr_mark" "$OUT_DIR/kernel-window.log" \
            "$OUT_DIR/gpu-faults.all.log" "$OUT_DIR/gpu-faults.log"
        if [ "$KGSL_FAULTS_COUNTED" -gt 0 ]; then
            test_result_record FAIL "KGSL/GPU kernel faults during the run window: $KGSL_FAULTS_COUNTED counted line(s), first: $KGSL_FIRST_FAULT"
        fi
    fi
    if [ "$kr_status" -ne 0 ] && [ "$kr_status" -ne 1 ] && [ "$kr_status" -ne 2 ]; then
        kr_last=$(grep -v '^[[:space:]]*$' "$OUT_DIR/client.log" 2>/dev/null | tail -n 1)
        test_result_record FAIL "Client exited with status=$kr_status (signal or timeout), last client line: ${kr_last:-<none>}"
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
    kgsl_discount_secure_warn "$1" "$2" "$3.sw"
    set -- "$3.sw" "$2" "$3"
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

# kgsl_discount_secure_warn <faults-in> <client-log> <faults-out>
# Without a secure MMU the client probes KGSL_MEMFLAGS_SECURE on purpose and
# gpumem_alloc_entry() calls check_and_warn_secured(), a one-time kernel WARN
# (LAVA job 756771, lemans-evk). The client reports
# "INFO expected-klog secure_warn=1 pid=<pid>". Copy <faults-in> to
# <faults-out> without the one WARNING block that names check_and_warn_secured
# on any of its lines and the client pid in its header or CPU line. A block is
# a header line (BUG:/WARNING:/Oops...) plus the frame and context lines that
# follow, the way kernel_log_filter_faults closes it: the next header or any
# other line ends it, so later faults are always kept. The kernel splits a
# long "Modules linked in:" list over several log lines; those wrapped
# module-name lines belong to the block until the next context line.
kgsl_discount_secure_warn() {
    kdsw_pid=$(sed -n 's/^INFO expected-klog secure_warn=1 pid=\([0-9][0-9]*\)$/\1/p' "$2" 2>/dev/null | tail -n 1)
    if [ -z "$kdsw_pid" ]; then
        cp "$1" "$3"
        return 0
    fi
    awk -v pid="$kdsw_pid" -v dropped="$3.secure" '
        function strip(l) {
            while (match(l, /^[ \t]*\[[^]]*\]/)) l = substr(l, RLENGTH + 1)
            sub(/^[ \t]+/, "", l)
            return l
        }
        function flush(   i) {
            if (nb == 0) return
            if (once && warn && hit && pidhit) {
                once = 0
                for (i = 1; i <= nb; i++) print blk[i] > dropped
            } else {
                for (i = 1; i <= nb; i++) print blk[i]
            }
            nb = 0; hit = 0; pidhit = 0; warn = 0
        }
        BEGIN { printf "" > dropped; once = 1; inmod = 0; nb = 0; hit = 0; pidhit = 0; warn = 0 }
        {
            t = strip($0)
            hdr = (t ~ /^(BUG:|WARNING:|Oops:|Oops -|Internal error:.*Oops|Kernel panic|kernel BUG at|Unable to handle|Unhandled fault|invalid opcode:)/)
            cont = (t ~ /^(Tainted:|---\[ end trace)/ || t ~ /\+0[xX]/ || t ~ /^(pc :|lr :|PC is at|LR is at|Call [Tt]race:|in_atomic\(\):|preempt_count:|RCU nest depth:|Preemption disabled at:|CPU:|Hardware name:|Modules linked in:|pstate:|sp :|x[0-9]|r[0-9]|Mem abort info:|ESR =|EC =|SET =|FSC =|ISV =|ISS =|CM =|user pgtable:|<TASK>|<\/TASK>)/)
            if (t ~ /^Modules linked in:/) {
                inmod = 1
            } else if (inmod) {
                if (hdr || t ~ /: /) inmod = 0
                else cont = 1
            }
            if (hdr || (nb > 0 && !cont)) flush()
            if (hdr) {
                nb = 1; blk[1] = $0
                if (t ~ /^WARNING:/) warn = 1
            } else if (nb > 0) {
                blk[++nb] = $0
            } else {
                print
                next
            }
            if ($0 ~ /check_and_warn_secured/) hit = 1
            if ($0 ~ ("/" pid "([^0-9]|$)") || $0 ~ ("PID: " pid "([^0-9]|$)")) pidhit = 1
        }
        END { flush() }
    ' "$1" >"$3"
    if [ -s "$3.secure" ]; then
        log_info "Expected KGSL secure-probe WARN (pid=$kdsw_pid), not counted as a fault:"
        log_file_with_label KGSL-expected "$3.secure"
    fi
}

# kgsl_report_fault_scan <mark> <window> <collected> <counted>
# Print the kernel fault scan behind the verdict: its source, window and
# rules, each counted line with the rule that matched it, and the
# collected/benign/counted summary. Lines dropped as expected were printed by
# kgsl_discount_expected_klog with their rule. Sets KGSL_FAULTS_COUNTED and
# KGSL_FIRST_FAULT (the first counted line).
kgsl_report_fault_scan() {
    krfs_read=$(wc -l <"$2" 2>/dev/null | tr -d '[:space:]')
    krfs_all=$(wc -l <"$3" 2>/dev/null | tr -d '[:space:]')
    KGSL_FAULTS_COUNTED=$(wc -l <"$4" 2>/dev/null | tr -d '[:space:]')
    KGSL_FAULTS_COUNTED=${KGSL_FAULTS_COUNTED:-0}
    krfs_benign=$(( ${krfs_all:-0} - KGSL_FAULTS_COUNTED ))
    KGSL_FIRST_FAULT=$(head -n 1 "$4" 2>/dev/null)
    log_info "Kernel fault scan: source=dmesg window=after mark '$1' lines_read=${krfs_read:-0} rules=gpu_kernel_log_faults (msm GPU/GMU fault, hang and device errors; KGSL page fault, hang, timeout and kgsl-3d0 errors; oops/WARN blocks in msm GPU or KGSL code)"
    log_info "Kernel fault scan benign rules: svm_ebusy (_get_svm_area error -16 of the client pid, at most the client's expected count), secure_warn (one check_and_warn_secured WARN block of the client pid)"
    if [ "$KGSL_FAULTS_COUNTED" -gt 0 ]; then
        awk '
            /\*\*\* gpu fault|gpu fault ring|hangcheck|\.(gpu|gmu): / { print "[msm-gpu-fault] " $0; next }
            /PAGE FAULT|GPU hang detected|gpu timeout ctx|Fault id:|Fault in global memory|fault and GX is|kgsl kgsl-3d0: / { print "[kgsl-fault] " $0; next }
            { print "[gpu-oops-block] " $0 }
        ' "$4" >"$4.rules"
        log_file_with_label GPU-fault-counted "$4.rules"
    fi
    log_info "Kernel fault scan summary: collected=${krfs_all:-0} benign=$krfs_benign counted=$KGSL_FAULTS_COUNTED${KGSL_FIRST_FAULT:+ first_counted=$KGSL_FIRST_FAULT}"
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
