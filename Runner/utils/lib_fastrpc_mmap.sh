#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# FastRPC memory-map helpers for the FastRPC_Memory_Map_* suites.
#
# The suites drive the image's FastRPC user API (libcdsprpc.so) through
# Runner/utils/fastrpc_mmap_client.py: rpcmem DMA buffers are mapped into the
# DSP user process with fastrpc_mmap(), the DSP reads them back through the
# calculator example skeleton, and fastrpc_munmap() releases them. Every run
# of the client is one step on one domain and protection domain, followed by a
# check of that step's kernel log window and of the remoteproc states.
#
# Needs functestlib.sh and lib_fastrpc.sh sourced first.

# Fault blocks attributed to these paths fail a step: the FastRPC driver, the
# SMMU that holds the mappings, the remoteproc and its glink/rpmsg transport.
FASTRPC_MMAP_FAULT_ERE='fastrpc|arm-smmu|arm_smmu|qcom_q6v5|qcom_pas|remoteproc|rpmsg|glink'
# A DSP crash or recovery during a step fails it as well.
FASTRPC_MMAP_CRASH_ERE='remoteproc[0-9]*:.*(crash detected|fatal error|recover)|[Ff]atal error received'
# The driver refusing an unmap with "map not in list" means it lost a mapping
# the client still held (the client unmaps only what it mapped). Counted in
# every mode except api, whose negative cases unmap unmapped fds on purpose.
FASTRPC_MMAP_LOST_ERE='fastrpc.*: map not in list'

# fastrpc_mmap_prepare
# Resolve python3, the client, the FastRPC system library, the calculator
# stub and its DSP skeleton, and export the FastRPC library search paths.
# The hap_example stub and skeleton are optional (FASTRPC_MMAP_HAP_LIB stays
# empty without them). Outputs FASTRPC_MMAP_CLIENT, FASTRPC_MMAP_RPC_LIB,
# FASTRPC_MMAP_CALC_LIB, FASTRPC_MMAP_HAP_LIB. Returns 0 when usable, 2 with
# the missing item in FASTRPC_MMAP_REASON.
fastrpc_mmap_prepare() {
    FASTRPC_MMAP_REASON=""
    # Seed a sane wall clock (RTC, then the kernel build time) and wait once
    # for time sync before any step is timed: log and kernel-window
    # timestamps stay readable. Durations are measured with the monotonic
    # clock, because NTP can still step the wall clock after this.
    ensure_reasonable_clock || log_warn "System clock could not be seeded, log timestamps may read 1970"
    wait_for_time_sync || log_info "Time is not synchronized yet, durations use the monotonic clock"
    FASTRPC_MMAP_HAP_LIB=""
    FASTRPC_MMAP_CLIENT="$TOOLS/fastrpc_mmap_client.py"
    if ! command -v python3 >/dev/null 2>&1; then
        FASTRPC_MMAP_REASON="python3 is not installed, the FastRPC memory-map client needs python3 with ctypes"
        return 2
    fi
    if [ ! -r "$FASTRPC_MMAP_CLIENT" ]; then
        FASTRPC_MMAP_REASON="client $FASTRPC_MMAP_CLIENT is missing from the Testkit tree"
        return 2
    fi
    if ! python3 -c 'import ctypes, fcntl' >/dev/null 2>&1; then
        FASTRPC_MMAP_REASON="python3 has no ctypes module (python3-ctypes is not in the image)"
        return 2
    fi
    fastrpc_discover_runtime_layout
    fastrpc_log_runtime_layout
    fastrpc_export_runtime_env
    log_info "LD_LIBRARY_PATH=${LD_LIBRARY_PATH:-} DSP_LIBRARY_PATH=${DSP_LIBRARY_PATH:-}"
    FASTRPC_MMAP_RPC_LIB=$(fastrpc_find_file_in_dirs "$FASTRPC_LIB_SYS_DIRS_CHECKED" 'libcdsprpc.so*') || {
        FASTRPC_MMAP_REASON="libcdsprpc.so (FastRPC user library) not found in: $FASTRPC_LIB_SYS_DIRS_CHECKED"
        return 2
    }
    FASTRPC_MMAP_CALC_LIB=$(fastrpc_find_file_in_dirs "$FASTRPC_LIB_TEST_DIRS_CHECKED" 'libcalculator.so*') || {
        FASTRPC_MMAP_REASON="calculator stub libcalculator.so (FastRPC test package) not found in: $FASTRPC_LIB_TEST_DIRS_CHECKED"
        return 2
    }
    fmp_skel=$(fastrpc_find_file_in_trees "$FASTRPC_SKEL_BASES_CHECKED" 'libcalculator_skel.so*') || {
        FASTRPC_MMAP_REASON="DSP skeleton libcalculator_skel.so (FastRPC test package) not found below: $FASTRPC_SKEL_BASES_CHECKED"
        return 2
    }
    if [ -z "${DSP_LIBRARY_PATH:-}" ]; then
        FASTRPC_MMAP_REASON="no directory holds the complete DSP skeleton set (libcalculator_skel.so found at $fmp_skel), DSP_LIBRARY_PATH cannot be set"
        return 2
    fi
    fmp_hap=$(fastrpc_find_file_in_dirs "$FASTRPC_LIB_TEST_DIRS_CHECKED" 'libhap_example.so*' || true)
    if [ -n "$fmp_hap" ] &&
       fastrpc_find_file_in_trees "$FASTRPC_SKEL_BASES_CHECKED" 'libhap_example_skel.so*' >/dev/null; then
        FASTRPC_MMAP_HAP_LIB=$fmp_hap
    fi
    log_info "[FASTRPC-MMAP] client=$FASTRPC_MMAP_CLIENT rpc_lib=$FASTRPC_MMAP_RPC_LIB calc_lib=$FASTRPC_MMAP_CALC_LIB calc_skel=$fmp_skel hap_lib=${FASTRPC_MMAP_HAP_LIB:-none}"
    return 0
}

# fastrpc_mmap_select_targets DOMAIN_NAMES PD_MODE
# Fill FASTRPC_MMAP_TARGETS with "domain_id:pd" words (pd 0 signed, 1
# unsigned) for every runnable domain and requested PD. DOMAIN_NAMES is a
# space or comma separated list, empty for discovery; PD_MODE is signed,
# unsigned or both. Every excluded domain is logged with its reason, and
# FASTRPC_MMAP_EXCLUDED collects them. Returns 1 for an unknown name or mode.
# shellcheck disable=SC2034 # PD_MODE and UNSIGNED_PD_FLAG feed lib_fastrpc.sh, the rest the caller.
fastrpc_mmap_select_targets() {
    FASTRPC_MMAP_TARGETS=""
    FASTRPC_MMAP_EXCLUDED=""
    case "$2" in
        signed) PD_MODE=signed-only ;;
        unsigned) PD_MODE=unsigned-only ;;
        both) PD_MODE=both ;;
        *) FASTRPC_MMAP_REASON="PD mode must be signed, unsigned or both, got '$2'"; return 1 ;;
    esac
    # Consumed by requested_pds in lib_fastrpc.sh.
    UNSIGNED_PD_FLAG=0
    fmst_ids=""
    if [ -n "$1" ]; then
        for fmst_name in $(printf '%s' "$1" | tr ',' ' '); do
            fmst_id=$(name_to_domain "$fmst_name")
            if [ -z "$fmst_id" ]; then
                FASTRPC_MMAP_REASON="unknown domain name '$fmst_name' (use adsp, cdsp, cdsp1, gdsp0 or gdsp1)"
                return 1
            fi
            fmst_ids=$(append_unique "$fmst_ids" "$fmst_id")
        done
    else
        # Discovery diagnostics go to stderr, so they stay on the console.
        fmst_ids=$(discover_supported_domains | tr '\n' ' ')
    fi
    for fmst_id in $fmst_ids; do
        fmst_name=$(domain_to_name "$fmst_id")
        if ! fastrpc_domain_endpoint_available "$fmst_id"; then
            fmst_why="no /dev/fastrpc-$(domain_to_endpoint_label "$fmst_id")[-secure] device node"
        elif ! fastrpc_domain_ready "$fmst_id" >/dev/null 2>&1; then
            fmst_why="remoteproc is $(fastrpc_remoteproc_domain_state "$fmst_id" | cut -d'|' -f1 | sed 's/^$/not found/')"
        else
            fmst_pds=$(effective_pds_for_domain "$fmst_id")
            if [ -z "$fmst_pds" ]; then
                fmst_why="PD mode $2 is not supported (domain supports: $(domain_supported_pds "$fmst_id" | sed 's/0/signed/;s/1/unsigned/'))"
            else
                for fmst_pd in $fmst_pds; do
                    log_info "[FASTRPC-MMAP-TARGET] domain=$fmst_name id=$fmst_id pd=$(fastrpc_mmap_pd_name "$fmst_pd") runnable=yes"
                    FASTRPC_MMAP_TARGETS=$(append_unique "$FASTRPC_MMAP_TARGETS" "$fmst_id:$fmst_pd")
                done
                continue
            fi
        fi
        log_info "[FASTRPC-MMAP-TARGET] domain=$fmst_name id=$fmst_id runnable=no reason=$fmst_why"
        FASTRPC_MMAP_EXCLUDED="${FASTRPC_MMAP_EXCLUDED:+$FASTRPC_MMAP_EXCLUDED; }$fmst_name: $fmst_why"
    done
    return 0
}

# fastrpc_mmap_pd_name PD: print signed for 0 and unsigned for 1.
fastrpc_mmap_pd_name() {
    if [ "$1" = 1 ]; then printf 'unsigned\n'; else printf 'signed\n'; fi
}

# fastrpc_mmap_session_capacity DOMAIN_ID [PROC_ROOT [DEV_DIR]]
# Count the kernel FastRPC sessions of a domain. Opening a FastRPC device
# takes one session, and the driver has one per enabled
# qcom,fastrpc-compute-cb node under the fastrpc node labelled with the
# domain, plus 4 duplicates of the last one on ADSP. Every fd link under
# PROC_ROOT (default /proc) to DEV_DIR/fastrpc-<label>[-secure] (default
# /dev) holds one, the DSP daemons included. Sets FASTRPC_MMAP_SESSIONS_TOTAL,
# FASTRPC_MMAP_SESSIONS_HELD, FASTRPC_MMAP_SESSIONS_FREE (0 when the holders
# use them all) and FASTRPC_MMAP_SESSIONS_HOLDERS ("comm(pid)xN ...").
# Returns 1 when no compute-cb node of the domain is found, so the capacity
# is unknown.
fastrpc_mmap_session_capacity() {
    fmsc_label=$(domain_to_endpoint_label "$1")
    fmsc_proc=${2:-/proc}
    fmsc_dev=${3:-/dev}/fastrpc-$fmsc_label
    FASTRPC_MMAP_SESSIONS_TOTAL=0
    FASTRPC_MMAP_SESSIONS_HELD=0
    # shellcheck disable=SC2034 # read by the suites
    FASTRPC_MMAP_SESSIONS_FREE=0
    FASTRPC_MMAP_SESSIONS_HOLDERS=""
    [ -n "$fmsc_label" ] || return 1
    fmsc_cbs=0
    for fmsc_node in $(dt_list_compatible_nodes qcom,fastrpc-compute-cb 2>/dev/null); do
        [ "$(dt_property_text "${fmsc_node%/*}" label 2>/dev/null)" = "$fmsc_label" ] || continue
        fmsc_cbs=$((fmsc_cbs + 1))
    done
    [ "$fmsc_cbs" -gt 0 ] || return 1
    FASTRPC_MMAP_SESSIONS_TOTAL=$fmsc_cbs
    [ "$fmsc_label" = adsp ] && FASTRPC_MMAP_SESSIONS_TOTAL=$((fmsc_cbs + 4))
    # One listing of every fd directory: "<dir>:" headers, then the links.
    # The fd names are numbers, and find has no portable way to print a
    # link target. A header has no blank and ends in "/<pid>/fd:"; a link
    # line can end in ":" too (a dma-buf fd points to "/dmabuf:").
    # shellcheck disable=SC2012
    fmsc_counts=$(ls -l "$fmsc_proc"/[0-9]*/fd 2>/dev/null | awk -v dev="$fmsc_dev" '
        /^[^ ]*\/[0-9]+\/fd:$/ { n = split($0, part, "/"); pid = part[n - 1]; next }
        NF >= 2 && $(NF - 1) == "->" && ($NF == dev || $NF == dev "-secure") { held[pid]++ }
        END { for (pid in held) print pid, held[pid] }')
    while read -r fmsc_pid fmsc_n; do
        case "$fmsc_pid:$fmsc_n" in
            *[!0-9:]*|:*|*:) continue ;;
        esac
        fmsc_comm=$(cat "$fmsc_proc/$fmsc_pid/comm" 2>/dev/null) || fmsc_comm=unknown
        FASTRPC_MMAP_SESSIONS_HELD=$((FASTRPC_MMAP_SESSIONS_HELD + fmsc_n))
        FASTRPC_MMAP_SESSIONS_HOLDERS="${FASTRPC_MMAP_SESSIONS_HOLDERS:+$FASTRPC_MMAP_SESSIONS_HOLDERS }${fmsc_comm}(${fmsc_pid})x$fmsc_n"
    done <<EOF_COUNTS
$fmsc_counts
EOF_COUNTS
    # shellcheck disable=SC2034 # read by the suites
    FASTRPC_MMAP_SESSIONS_FREE=$((FASTRPC_MMAP_SESSIONS_HELD < FASTRPC_MMAP_SESSIONS_TOTAL ? FASTRPC_MMAP_SESSIONS_TOTAL - FASTRPC_MMAP_SESSIONS_HELD : 0))
    return 0
}

# fastrpc_mmap_target_label TARGET: print "<DOMAIN>/<pd>" for "id:pd".
fastrpc_mmap_target_label() {
    printf '%s/%s\n' "$(domain_to_name "${1%%:*}")" "$(fastrpc_mmap_pd_name "${1##*:}")"
}

# fastrpc_mmap_step TARGET MODE TIMEOUT OUT_DIR [CLIENT_ARG...]
# Journal entries of the FastRPC user library and daemons (libadsprpc and
# libcdsprpc log the reason of a refused open there), evidence only.
FASTRPC_MMAP_JOURNAL_ERE='rpc|fastrpc|apps_std|listener|remote_|dsp'

# Print the current journal cursor, or nothing when there is no journal.
fastrpc_mmap_journal_cursor() {
    command -v journalctl >/dev/null 2>&1 || return 0
    journalctl -q -n 1 --show-cursor --no-pager 2>/dev/null | sed -n 's/^-- cursor: //p' | tail -n 1
}

# fastrpc_mmap_journal_excerpt <cursor> <out> <what>
# Log the journal lines after <cursor> that match FASTRPC_MMAP_JOURNAL_ERE
# (at most 40), with the scan parameters and counts. Never a verdict.
fastrpc_mmap_journal_excerpt() {
    if [ -z "$1" ]; then
        log_info "[FASTRPC-MMAP-JOURNAL] $3: no journal cursor (journalctl absent or empty), no library lines to show"
        return 0
    fi
    journalctl -q --no-pager -o short-monotonic --after-cursor="$1" >"$2.all" 2>/dev/null || :
    fmje_read=$(wc -l <"$2.all" 2>/dev/null | tr -d ' ')
    grep -i -E "$FASTRPC_MMAP_JOURNAL_ERE" "$2.all" >"$2" 2>/dev/null || :
    fmje_hit=$(wc -l <"$2" 2>/dev/null | tr -d ' ')
    log_info "[FASTRPC-MMAP-JOURNAL] $3: source=journal after the step cursor, lines read=${fmje_read:-0}, filter ERE '$FASTRPC_MMAP_JOURNAL_ERE' (case-insensitive), matched=${fmje_hit:-0}, showing at most 40"
    [ "${fmje_hit:-0}" -gt 0 ] && log_file_with_label_escaped FASTRPC-JOURNAL "$2" 40
    return 0
}

# fastrpc_mmap_probe_capacity <target> <bound> <timeout> <out-dir>
# Measure how many sessions the DSP accepts at once on TARGET ("id:pd"),
# holding up to <bound>, with the client's capacity mode (two rounds and a
# reopen after each release). Sets FASTRPC_MMAP_CAPACITY and
# FASTRPC_MMAP_CAPACITY_NOTE. Returns fastrpc_mmap_step's status; a failed
# probe is already recorded as FAIL.
fastrpc_mmap_probe_capacity() {
    FASTRPC_MMAP_CAPACITY=""
    FASTRPC_MMAP_CAPACITY_NOTE=""
    fastrpc_mmap_step "$1" capacity "$3" "$4" --workers "$2" --deadline $(($3 - 5))
    fmpc_rc=$?
    [ "$fmpc_rc" -eq 0 ] || return "$fmpc_rc"
    FASTRPC_MMAP_CAPACITY=$(awk -F '\t' '$1 == "kpi.capacity" { print $2; exit }' "$FASTRPC_MMAP_STEP_REPORT" 2>/dev/null)
    # shellcheck disable=SC2034 # read by the suites
    FASTRPC_MMAP_CAPACITY_NOTE=$(awk -F '\t' '$1 == "kpi.capacity_note" { print $2; exit }' "$FASTRPC_MMAP_STEP_REPORT" 2>/dev/null)
    case "$FASTRPC_MMAP_CAPACITY" in
        ""|*[!0-9]*)
            test_result_record FAIL "$(fastrpc_mmap_target_label "$1") capacity: the client reported no capacity value"
            return 1 ;;
    esac
    return 0
}

# Run the client in MODE on TARGET ("id:pd") under a TIMEOUT second bound,
# show its output, record every case of its report with test_result_record
# (prefixed with the target label) and check the step's kernel log window
# (fault blocks attributed to FASTRPC_MMAP_FAULT_ERE, DSP crash lines) and
# the remoteproc states before and after. Evidence goes to OUT_DIR/<tag>.*.
# Returns 0 when the step passed, 1 on any failure, 2 when the client
# reported SKIP. FASTRPC_MMAP_STEP_REASON holds the client's reason.
fastrpc_mmap_step() {
    fms_target=$1
    fms_mode=$2
    fms_timeout=$3
    fms_dir=$4
    shift 4
    fms_id=${fms_target%%:*}
    fms_pd=${fms_target##*:}
    fms_label=$(fastrpc_mmap_target_label "$fms_target")
    fms_tag="$(domain_to_name "$fms_id")_$(fastrpc_mmap_pd_name "$fms_pd")_$fms_mode"
    fms_log="$fms_dir/$fms_tag.log"
    fms_rep="$fms_dir/$fms_tag.tsv"
    FASTRPC_MMAP_STEP_REPORT=$fms_rep
    FASTRPC_MMAP_STEP_REASON=""
    rm -f "$fms_rep" "$fms_dir/$fms_tag-rproc-before.txt" "$fms_dir/$fms_tag-rproc-after.txt"
    list_remoteproc_instances "$fms_dir/$fms_tag-rproc-before.txt" >/dev/null 2>&1 || :
    fms_mark=$(kernel_log_mark) || fms_mark=""
    fms_cursor=$(fastrpc_mmap_journal_cursor)
    fms_uri=$(fastrpc_domain_field "$fms_id" 4)
    set -- python3 "$FASTRPC_MMAP_CLIENT" --rpc-lib "$FASTRPC_MMAP_RPC_LIB" \
        --calc-lib "$FASTRPC_MMAP_CALC_LIB" --domain "$fms_id" --uri-suffix "$fms_uri" \
        --unsigned "$fms_pd" --mode "$fms_mode" --report "$fms_rep" --label "$fms_label" "$@"
    log_info "[FASTRPC-MMAP-STEP] $fms_label mode=$fms_mode timeout=${fms_timeout}s: $*"
    run_with_timeout "$fms_timeout" "$@" >"$fms_log" 2>&1
    fms_rc=$?
    fms_lines=$(wc -l <"$fms_log" 2>/dev/null | tr -d ' ')
    log_info "----- client output $fms_tag (${fms_lines:-0} lines, rc=$fms_rc) -----"
    head -n 400 "$fms_log" 2>/dev/null
    [ "${fms_lines:-0}" -le 400 ] || log_info "... $((fms_lines - 400)) more lines in $fms_log"
    log_info "----- end of client output $fms_tag -----"
    fms_bad=0
    fms_status=$(awk -F '\t' '$1 == "status" { print $2; exit }' "$fms_rep" 2>/dev/null)
    FASTRPC_MMAP_STEP_REASON=$(awk -F '\t' '$1 == "reason" { print $2; exit }' "$fms_rep" 2>/dev/null)
    if [ -z "$fms_status" ]; then
        if [ "$fms_rc" -eq 124 ]; then
            FASTRPC_MMAP_STEP_REASON="client hung: no report within ${fms_timeout}s (FastRPC call or DSP did not return)"
        elif [ "$fms_rc" -gt 128 ]; then
            FASTRPC_MMAP_STEP_REASON="client killed by signal $((fms_rc - 128)) (rc=$fms_rc) before its report, see $fms_log"
        else
            FASTRPC_MMAP_STEP_REASON="client exited rc=$fms_rc without a report: $(tail -n 1 "$fms_log" 2>/dev/null | cut -c1-200)"
        fi
        test_result_record FAIL "$fms_label $fms_mode: $FASTRPC_MMAP_STEP_REASON"
        fms_bad=1
    else
        while IFS="$(printf '\t')" read -r fms_key fms_val; do
            case "$fms_key" in
                case.*) ;;
                *) continue ;;
            esac
            fms_cst=${fms_val%% *}
            fms_cdet=${fms_val#* }
            case "$fms_cst" in
                PASS|FAIL|SKIP) test_result_record "$fms_cst" "$fms_label $fms_mode ${fms_key#case.}: $fms_cdet" ;;
                *) test_result_record FAIL "$fms_label $fms_mode ${fms_key#case.}: malformed report value '$fms_val'" ;;
            esac
        done <"$fms_rep"
        [ "$fms_status" = FAIL ] && fms_bad=1
        if [ "$fms_rc" -eq 124 ]; then
            test_result_record FAIL "$fms_label $fms_mode: client did not exit within ${fms_timeout}s after its report"
            fms_bad=1
        fi
        if [ "$fms_status" = FAIL ] &&
           ! awk -F '\t' '$1 ~ /^case\./ && $2 ~ /^FAIL/ { found = 1 } END { exit !found }' "$fms_rep"; then
            test_result_record FAIL "$fms_label $fms_mode: $FASTRPC_MMAP_STEP_REASON"
        fi
    fi
    if [ -z "$fms_mark" ]; then
        log_warn "Kernel log unavailable, $fms_label $fms_mode ran without the kernel fault check"
    elif ! kernel_log_since "$fms_mark" "$fms_dir/$fms_tag-kernel.log"; then
        test_result_record FAIL "$fms_label $fms_mode: the kernel log window of the step could not be read, a clean kernel log cannot be claimed"
        fms_bad=1
    else
        fms_klines=$(wc -l <"$fms_dir/$fms_tag-kernel.log" 2>/dev/null | tr -d ' ')
        log_info "[FASTRPC-MMAP-SCAN] $fms_label $fms_mode: source=kernel log since the step mark, lines read=${fms_klines:-0}, fault blocks attributed by ERE '$FASTRPC_MMAP_FAULT_ERE' (other blocks reported, not counted), DSP crash ERE '$FASTRPC_MMAP_CRASH_ERE', map-lost ERE '$FASTRPC_MMAP_LOST_ERE'"
        if kernel_fault_report "$fms_dir/$fms_tag-kernel.log" "$FASTRPC_MMAP_FAULT_ERE" "$fms_dir" "$fms_label $fms_mode"; then
            test_result_record FAIL "$fms_label $fms_mode: kernel fault in FastRPC, SMMU or remoteproc paths during the step: $(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$fms_dir/kernel-faults.log" | cut -c1-200)"
            fms_bad=1
        fi
        if grep -E "$FASTRPC_MMAP_CRASH_ERE" "$fms_dir/$fms_tag-kernel.log" >"$fms_dir/$fms_tag-kernel-crash.log" 2>/dev/null; then
            log_info "[FASTRPC-MMAP-SCAN] $fms_label $fms_mode: counted by rule dsp-crash (ERE '$FASTRPC_MMAP_CRASH_ERE'):"
            log_file_with_label_escaped KERNEL-COUNTED-DSP-CRASH "$fms_dir/$fms_tag-kernel-crash.log" 20
            test_result_record FAIL "$fms_label $fms_mode: DSP crash or recovery during the step: $(head -n 1 "$fms_dir/$fms_tag-kernel-crash.log" | cut -c1-200)"
            fms_bad=1
        fi
        : >"$fms_dir/$fms_tag-kernel-lost.log"
        if [ "$fms_mode" = api ]; then
            log_info "[FASTRPC-MMAP-SCAN] $fms_label $fms_mode: rule map-lost (ERE '$FASTRPC_MMAP_LOST_ERE') not applied: the api negative cases unmap unmapped fds on purpose"
        elif grep -E "$FASTRPC_MMAP_LOST_ERE" "$fms_dir/$fms_tag-kernel.log" >"$fms_dir/$fms_tag-kernel-lost.log" 2>/dev/null; then
            log_info "[FASTRPC-MMAP-SCAN] $fms_label $fms_mode: counted by rule map-lost (ERE '$FASTRPC_MMAP_LOST_ERE'), the driver refused to unmap a mapping the client held:"
            log_file_with_label_escaped KERNEL-COUNTED-MAP-LOST "$fms_dir/$fms_tag-kernel-lost.log" 20
            test_result_record FAIL "$fms_label $fms_mode: the FastRPC driver lost a mapping during the step: $(head -n 1 "$fms_dir/$fms_tag-kernel-lost.log" | cut -c1-200)"
            fms_bad=1
        fi
        # FastRPC driver messages of the window, refused requests included,
        # are evidence for the console, not a verdict on their own.
        if grep -i 'fastrpc' "$fms_dir/$fms_tag-kernel.log" >"$fms_dir/$fms_tag-kernel-fastrpc.log" 2>/dev/null; then
            log_file_with_label_escaped KERNEL-FASTRPC "$fms_dir/$fms_tag-kernel-fastrpc.log" 30
        fi
        fms_fa=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$fms_dir/kernel-faults.log" 2>/dev/null) || fms_fa=0
        fms_fo=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$fms_dir/kernel-other-faults.log" 2>/dev/null) || fms_fo=0
        fms_cr=$(wc -l <"$fms_dir/$fms_tag-kernel-crash.log" 2>/dev/null | tr -d ' ')
        fms_lo=$(wc -l <"$fms_dir/$fms_tag-kernel-lost.log" 2>/dev/null | tr -d ' ')
        fms_fr=$(wc -l <"$fms_dir/$fms_tag-kernel-fastrpc.log" 2>/dev/null | tr -d ' ')
        log_info "[FASTRPC-MMAP-SCAN] $fms_label $fms_mode: lines read=${fms_klines:-0}, attributed fault headers=$fms_fa (counted), other fault headers=$fms_fo (not counted), DSP crash lines=${fms_cr:-0} (counted), map-lost lines=${fms_lo:-0} (counted outside api), FastRPC driver lines=${fms_fr:-0} (evidence only)"
    fi
    if list_remoteproc_instances "$fms_dir/$fms_tag-rproc-after.txt" >/dev/null 2>&1 &&
       [ -s "$fms_dir/$fms_tag-rproc-before.txt" ]; then
        if fms_chg=$(remoteproc_state_changes "$fms_dir/$fms_tag-rproc-before.txt" "$fms_dir/$fms_tag-rproc-after.txt"); then
            test_result_record FAIL "$fms_label $fms_mode: remoteproc state changed during the step: $fms_chg"
            fms_bad=1
        fi
    fi
    if [ "$fms_bad" -ne 0 ] || [ "$fms_status" = FAIL ]; then
        fastrpc_mmap_journal_excerpt "$fms_cursor" "$fms_dir/$fms_tag-journal.log" "$fms_label $fms_mode"
    fi
    [ "$fms_bad" -eq 0 ] || return 1
    [ "$fms_status" = SKIP ] && return 2
    return 0
}
