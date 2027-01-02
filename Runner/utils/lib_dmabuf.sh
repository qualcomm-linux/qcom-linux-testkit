#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# dmabuf_heap_classify <heap-name>
# Prints the public heap class for one device name. Returns 0 only for Linux
# heap names whose buffers are documented as CPU-mappable, or 1 when an exact
# product policy is required. It has no side effects or diagnostic output.
dmabuf_heap_classify() {
    dmabuf_classify_name="$1"

    case "$dmabuf_classify_name" in
        system)
            printf '%s\n' "linux-system"
            return 0
            ;;
        system_cc_shared)
            printf '%s\n' "linux-system-cc-shared"
            return 0
            ;;
        default_cma_region)
            printf '%s\n' "linux-default-cma"
            return 0
            ;;
        reserved|linux,cma|default-pool)
            printf '%s\n' "linux-legacy-default-cma"
            return 0
            ;;
        *)
            printf '%s\n' "product-policy-required"
            return 1
            ;;
    esac
}

# dmabuf_heap_capture_inventory <device-root> <output-file>
# Inventories every entry below DEVICE_ROOT into a TSV with node type, access,
# public class, and automatic-selection status. It emits no stdout, returns 0
# on success or 1 on an artifact error, and does not modify device state.
dmabuf_heap_capture_inventory() {
    dmabuf_inventory_root="$1"
    dmabuf_inventory_output="$2"

    : >"$dmabuf_inventory_output" || return 1
    printf 'name\tpath\tcharacter\treadable\twritable\tclass\tauto_safe\n' \
        >"$dmabuf_inventory_output" || return 1

    for dmabuf_inventory_path in "$dmabuf_inventory_root"/*; do
        if [ ! -e "$dmabuf_inventory_path" ] &&
           [ ! -L "$dmabuf_inventory_path" ]; then
            continue
        fi

        dmabuf_inventory_name=${dmabuf_inventory_path##*/}
        dmabuf_inventory_character=0
        dmabuf_inventory_readable=0
        dmabuf_inventory_writable=0
        dmabuf_inventory_auto_safe=0
        [ -c "$dmabuf_inventory_path" ] && dmabuf_inventory_character=1
        [ -r "$dmabuf_inventory_path" ] && dmabuf_inventory_readable=1
        [ -w "$dmabuf_inventory_path" ] && dmabuf_inventory_writable=1

        if dmabuf_inventory_class=$(
            dmabuf_heap_classify "$dmabuf_inventory_name"
        ); then
            dmabuf_inventory_auto_safe=1
        fi

        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$dmabuf_inventory_name" \
            "$dmabuf_inventory_path" \
            "$dmabuf_inventory_character" \
            "$dmabuf_inventory_readable" \
            "$dmabuf_inventory_writable" \
            "$dmabuf_inventory_class" \
            "$dmabuf_inventory_auto_safe" \
            >>"$dmabuf_inventory_output" || return 1
    done
}

# dmabuf_heap_select <inventory-file> <policy> <output-file>
# Selects automatic public CPU-mappable heaps or exact whitespace-separated
# heap names. It writes one unique name per line, exports
# DMABUF_SELECTION_REASON, returns 0 on success, 1 for an invalid or unavailable
# explicit heap, or 3 for invalid arguments, and emits no stdout.
dmabuf_heap_select() {
    dmabuf_select_inventory="$1"
    dmabuf_select_policy="$2"
    dmabuf_select_output="$3"
    dmabuf_select_requested="${dmabuf_select_output}.requested"
    dmabuf_select_unique="${dmabuf_select_output}.unique"

    DMABUF_SELECTION_REASON=""
    export DMABUF_SELECTION_REASON

    if [ ! -r "$dmabuf_select_inventory" ] ||
       [ -z "$dmabuf_select_output" ]; then
        DMABUF_SELECTION_REASON="invalid-selector-arguments"
        export DMABUF_SELECTION_REASON
        return 3
    fi

    : >"$dmabuf_select_output" || return 1
    rm -f "$dmabuf_select_requested" "$dmabuf_select_unique"

    case "$dmabuf_select_policy" in
        auto|'')
            awk -F '\t' \
                'NR > 1 && $3 == 1 && $7 == 1 { print $1 }' \
                "$dmabuf_select_inventory" \
                >"$dmabuf_select_output" || return 1
            DMABUF_SELECTION_REASON="public-cpu-mappable"
            ;;
        *)
            printf '%s\n' "$dmabuf_select_policy" |
                awk '
                    {
                        for (field_number = 1; field_number <= NF; field_number++)
                            print $field_number
                    }
                ' >"$dmabuf_select_requested" || return 1

            if [ ! -s "$dmabuf_select_requested" ]; then
                DMABUF_SELECTION_REASON="empty-explicit-policy"
                export DMABUF_SELECTION_REASON
                rm -f "$dmabuf_select_requested" "$dmabuf_select_unique"
                return 1
            fi

            dmabuf_select_rc=0
            while IFS= read -r dmabuf_select_name; do
                case "$dmabuf_select_name" in
                    ''|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789,._+@-]*)
                        DMABUF_SELECTION_REASON="invalid-heap-name-$dmabuf_select_name"
                        dmabuf_select_rc=1
                        break
                        ;;
                esac

                if ! awk -F '\t' -v heap_name="$dmabuf_select_name" '
                    NR > 1 && $1 == heap_name && $3 == 1 {
                        found = 1
                    }
                    END {
                        exit !found
                    }
                ' "$dmabuf_select_inventory"; then
                    DMABUF_SELECTION_REASON="requested-heap-unavailable-$dmabuf_select_name"
                    dmabuf_select_rc=1
                    break
                fi
            done <"$dmabuf_select_requested"

            if [ "$dmabuf_select_rc" -ne 0 ]; then
                export DMABUF_SELECTION_REASON
                rm -f "$dmabuf_select_requested" "$dmabuf_select_unique"
                return 1
            fi

            awk '!seen[$0]++' "$dmabuf_select_requested" \
                >"$dmabuf_select_unique" || return 1
            mv "$dmabuf_select_unique" "$dmabuf_select_output" || return 1
            rm -f "$dmabuf_select_requested"
            DMABUF_SELECTION_REASON="explicit-product-policy"
            ;;
    esac

    export DMABUF_SELECTION_REASON
    return 0
}

# dmabuf_heap_find_python
# Prints the image-provided Python 3 command path, returns 0 when found or 1
# when unavailable, emits no diagnostics, and does not install dependencies.
dmabuf_heap_find_python() {
    if command -v python3 >/dev/null 2>&1; then
        command -v python3
        return 0
    fi

    if command -v python >/dev/null 2>&1 &&
       python -c 'import sys; raise SystemExit(0 if sys.version_info[0] == 3 else 1)' \
            >/dev/null 2>&1; then
        command -v python
        return 0
    fi

    return 1
}

# dmabuf_heap_class_for_client <heap-name>
# Prints "system" for heaps whose allocation failure with ENOMEM is a defect,
# or "cma" for fixed-size carve-out and CMA heaps where ENOMEM is the documented
# outcome of exhausting the pool. It has no side effects.
dmabuf_heap_class_for_client() {
    case "$1" in
        system*)
            printf '%s\n' "system"
            ;;
        *)
            printf '%s\n' "cma"
            ;;
    esac
}

# dmabuf_client_record_report <heap> <report-file> <client-rc> <log-file>
# Records one PASS or FAIL per ABI case row of the client report, or one result
# for the whole heap when the report has no case rows. It reads TSV key/value
# rows, updates test_result counters and returns 0.
dmabuf_client_record_report() {
    dcrr_heap="$1"
    dcrr_report="$2"
    dcrr_rc="$3"
    dcrr_log="$4"
    dcrr_status="missing"
    dcrr_reason="client wrote no report"
    if [ -r "$dcrr_report" ]; then
        dcrr_status=$(awk -F '\t' '$1 == "status" { print $2; exit }' "$dcrr_report")
        dcrr_reason=$(awk -F '\t' '$1 == "reason" { print $2; exit }' "$dcrr_report")
        [ -n "$dcrr_status" ] || dcrr_status="missing"
    fi

    dcrr_cases=$(awk -F '\t' 'index($1, "case.") == 1 { n++ } END { print n + 0 }' \
        "$dcrr_report" 2>/dev/null)
    if [ "${dcrr_cases:-0}" -gt 0 ]; then
        dcrr_tab=$(printf '\t')
        dcrr_rows="$dcrr_report.cases"
        awk -F '\t' 'index($1, "case.") == 1 { print substr($1, 6) "\t" $2 }' \
            "$dcrr_report" >"$dcrr_rows"
        while IFS="$dcrr_tab" read -r dcrr_name dcrr_value; do
            dcrr_case_status=${dcrr_value%% *}
            dcrr_case_reason=${dcrr_value#* }
            case "$dcrr_case_status" in
                PASS)
                    test_result_record PASS "heap $dcrr_heap case $dcrr_name: $dcrr_case_reason"
                    DMABUF_PASS_COUNT=$((DMABUF_PASS_COUNT + 1))
                    ;;
                SKIP)
                    test_result_record SKIP "heap $dcrr_heap case $dcrr_name: $dcrr_case_reason"
                    ;;
                *)
                    test_result_record FAIL "heap $dcrr_heap case $dcrr_name failed: $dcrr_case_reason"
                    ;;
            esac
        done <"$dcrr_rows"
        if [ "$dcrr_status" != "PASS" ] && [ "$dcrr_status" != "FAIL" ]; then
            test_result_record FAIL "heap $dcrr_heap client ended abnormally rc=$dcrr_rc status=$dcrr_status log=$dcrr_log"
        elif [ "$dcrr_status" = "FAIL" ] &&
             ! awk -F '\t' 'index($1, "case.") == 1 && $2 ~ /^FAIL/ { f = 1 } END { exit !f }' "$dcrr_report"; then
            test_result_record FAIL "heap $dcrr_heap client failed outside the ABI cases: $dcrr_reason"
        fi
        return 0
    fi

    if [ "$dcrr_rc" -eq 0 ] && [ "$dcrr_status" = "PASS" ]; then
        test_result_record PASS "heap $dcrr_heap $dcrr_reason"
        DMABUF_PASS_COUNT=$((DMABUF_PASS_COUNT + 1))
    else
        test_result_record FAIL "heap $dcrr_heap failed, rc=$dcrr_rc status=$dcrr_status reason=$dcrr_reason log=$dcrr_log report=$dcrr_report"
    fi
    return 0
}

# dmabuf_client_log_crashes <client-log> <client-rc> <evidence-dir>
# Print the crash stack of every client process that died on a signal through
# coredump_log_backtrace: the client itself when <client-rc> is 129..192 (the
# client logs "DMABUF_CLIENT pid=N" first) and each forked worker it reported
# as "DMABUF_CRASH pid=N". Returns 0; it only logs.
dmabuf_client_log_crashes() {
    dclc_log="$1"
    dclc_rc="$2"
    dclc_dir="$3"
    dclc_pids=$(awk '
        $0 ~ /DMABUF_CRASH pid=[0-9]+/ {
            sub(/.*DMABUF_CRASH pid=/, ""); sub(/[^0-9].*/, ""); print
        }' "$dclc_log" 2>/dev/null)
    if [ "$dclc_rc" -gt 128 ] && [ "$dclc_rc" -le 192 ]; then
        dclc_main=$(awk '
            $0 ~ /DMABUF_CLIENT pid=[0-9]+/ {
                sub(/.*DMABUF_CLIENT pid=/, ""); sub(/[^0-9].*/, ""); print; exit
            }' "$dclc_log" 2>/dev/null)
        log_warn "[DMABUF-CRASH] client exited on signal $((dclc_rc - 128)) rc=$dclc_rc pid=${dclc_main:-unknown}"
        dclc_pids="${dclc_main:+$dclc_main }$dclc_pids"
    fi
    mkdir -p "$dclc_dir" 2>/dev/null || dclc_dir="$RESULT_DIR"
    for dclc_pid in $dclc_pids; do
        coredump_log_backtrace "$dclc_pid" "dmabuf-client" "$dclc_dir" 10 ||
            log_warn "[DMABUF-CRASH] no crash stack recorded for pid $dclc_pid"
    done
    return 0
}

# dmabuf_client_suite <mode> <total-budget-seconds>
# Shared sequence of the DMA-BUF client suites. Needs TESTNAME, RESULT_DIR,
# DMABUF_HEAPS, DMABUF_TIMEOUT and DMABUF_CLIENT_ARGS (word-split client options
# without spaces in values) from the caller and an initialized result file; the
# caller seeds the clock (ensure_reasonable_clock, wait_for_time_sync) first. It
# selects heaps, bounds the per-heap timeout to the total budget, picks the
# own-buffer evidence source (mounting debugfs when needed), prints each client
# command and runs it once per heap under that timeout with its output streamed
# to the console, prints the crash stack of a client process that died on a
# signal, records results, compares the annotated kernel-log scans before and
# after, and finishes through test_result_finish. It never returns.
dmabuf_client_suite() {
    dcs_mode="$1"
    dcs_total_budget="$2"
    DMABUF_PASS_COUNT=0
    DMABUF_DEVICE_ROOT="${DMABUF_DEVICE_ROOT:-/dev/dma_heap}"
    DMABUF_CLIENT="${DMABUF_CLIENT:-$TOOLS/dmabuf_heap_stress_client.py}"
    dcs_inventory="$RESULT_DIR/dmabuf_heaps.tsv"
    dcs_selected="$RESULT_DIR/selected_heaps.log"

    dcs_missing=""
    for dcs_cmd in awk cat date grep mkdir rm sed tr wc; do
        if ! command -v "$dcs_cmd" >/dev/null 2>&1; then
            dcs_missing="$dcs_missing $dcs_cmd"
        fi
    done
    if [ -n "$dcs_missing" ]; then
        test_result_finish SKIP "$TESTNAME SKIP: required image-provided commands are unavailable:$dcs_missing"
    fi
    if [ ! -r "$DMABUF_CLIENT" ]; then
        test_result_finish FAIL "$TESTNAME FAIL: repository DMA-BUF client is missing: $DMABUF_CLIENT"
    fi

    dcs_system_config=$(kernel_config_value CONFIG_DMABUF_HEAPS_SYSTEM 2>/dev/null || true)
    log_info "[DMABUF-DISCOVERY] mode=$dcs_mode device_root=$DMABUF_DEVICE_ROOT system_config=${dcs_system_config:-unknown}"
    if [ ! -d "$DMABUF_DEVICE_ROOT" ]; then
        case "$dcs_system_config" in
            CONFIG_DMABUF_HEAPS_SYSTEM=y|CONFIG_DMABUF_HEAPS_SYSTEM=m)
                test_result_finish FAIL "$TESTNAME FAIL: kernel enables the system DMA heap but $DMABUF_DEVICE_ROOT is absent"
                ;;
        esac
        test_result_finish SKIP "$TESTNAME SKIP: $DMABUF_DEVICE_ROOT is absent, DMA-BUF heaps are not exposed on this target"
    fi
    if ! dmabuf_heap_capture_inventory "$DMABUF_DEVICE_ROOT" "$dcs_inventory"; then
        test_result_finish FAIL "$TESTNAME FAIL: heap inventory could not be captured in $dcs_inventory"
    fi
    log_file_with_label "DMABUF-HEAP" "$dcs_inventory" 64
    if ! dmabuf_heap_select "$dcs_inventory" "$DMABUF_HEAPS" "$dcs_selected"; then
        test_result_finish FAIL "$TESTNAME FAIL: heap selection is invalid, reason=${DMABUF_SELECTION_REASON:-unknown}"
    fi
    dcs_count=$(wc -l <"$dcs_selected" | tr -d '[:space:]')
    if [ "$dcs_count" -eq 0 ]; then
        test_result_finish SKIP "$TESTNAME SKIP: $DMABUF_DEVICE_ROOT has no usable public CPU-mappable heap, exact vendor heap names need a product contract"
    fi
    if [ "$dcs_count" -gt 16 ]; then
        test_result_finish FAIL "$TESTNAME FAIL: selection exceeds the safe 16-heap limit, selected=$dcs_count"
    fi
    # The per-heap timeout is bounded so the whole selection fits the total
    # budget; a larger selection gets a shorter per-heap timeout, never a FAIL.
    dcs_requested_timeout=$DMABUF_TIMEOUT
    if [ $((dcs_count * DMABUF_TIMEOUT)) -gt "$dcs_total_budget" ]; then
        DMABUF_TIMEOUT=$((dcs_total_budget / dcs_count))
        log_info "[DMABUF-SELECTION] per_heap_timeout=${DMABUF_TIMEOUT}s (requested ${dcs_requested_timeout}s; ${dcs_count} heaps must fit the ${dcs_total_budget}s total budget)"
    fi
    dcs_budget=$((dcs_count * DMABUF_TIMEOUT))
    log_info "[DMABUF-SELECTION] source=$DMABUF_SELECTION_REASON count=$dcs_count per_heap_timeout=${DMABUF_TIMEOUT}s timeout_budget=${dcs_budget}s total_budget=${dcs_total_budget}s"
    log_file_with_label "DMABUF-SELECTED" "$dcs_selected" 64

    dcs_python=$(dmabuf_heap_find_python || true)
    if [ -z "$dcs_python" ]; then
        test_result_finish SKIP "$TESTNAME SKIP: image-provided Python 3 is unavailable, the DMA-BUF client cannot execute"
    fi
    log_info "[DMABUF-RUNTIME] python=$dcs_python client=$DMABUF_CLIENT args=$DMABUF_CLIENT_ARGS"
    # Own-buffer release evidence: sysfs buffer stats when the kernel has
    # them, else debugfs dma_buf/bufinfo (mounted here when absent and
    # released after the runs). The client prints the source it used.
    dcs_debugfs_root=/sys/kernel/debug
    case "$dcs_mode" in
        concurrency|stability)
            if [ -d /sys/kernel/dmabuf/buffers ]; then
                log_info "[DMABUF-EVIDENCE] own-buffer source=sysfs path=/sys/kernel/dmabuf/buffers"
            elif debugfs_root_mount_owned; then
                dcs_debugfs_root="$DEBUGFS_ROOT"
                log_info "[DMABUF-EVIDENCE] own-buffer source=debugfs path=$dcs_debugfs_root/dma_buf/bufinfo mounted_by_test=${DEBUGFS_MOUNTED_BY_TEST:-0}"
            else
                log_info "[DMABUF-EVIDENCE] own-buffer source=none: no sysfs buffer stats and debugfs is unavailable, only the fd count gates buffer release"
            fi
            ;;
    esac

    export KERNEL_LOG_JOURNAL_FALLBACK=1
    # Line prefixes of heap messages, and whole symbols that must appear in a
    # fault header or call trace. Unrelated BUG/WARNING blocks are not matched.
    dcs_regex='dma[-_]?(heap|buf)|system_heap|cma_heap'
    dcs_fault_regex='(^|[^[:alnum:]_])(dma_buf_[a-z_]+|dma_heap_[a-z_]+|system_heap_[a-z_]+|cma_heap_[a-z_]+|cma_alloc|cma_release)'
    dcs_exclude='dma_buf:.*debugfs statistics unavailable'
    log_info "[DMABUF-KSCAN] phase=baseline module_regex=$dcs_regex fault_regex=$dcs_fault_regex exclude=$dcs_exclude; lines already present now are treated as pre-existing after the run"
    scan_dmesg_errors "$RESULT_DIR/kernel_before" "$dcs_regex" "$dcs_exclude" "$dcs_fault_regex"
    dcs_before_status="${DMESG_ACCESS_STATUS:-unavailable}"
    dcs_before_provider="${DMESG_ACCESS_PROVIDER:-none}"

    dcs_index=0
    while IFS= read -r dcs_heap; do
        [ -n "$dcs_heap" ] || continue
        dcs_index=$((dcs_index + 1))
        dcs_safe=$(printf '%s' "$dcs_heap" | tr -c 'A-Za-z0-9._-' '-')
        dcs_prefix=$(printf '%02d-%s' "$dcs_index" "$dcs_safe")
        dcs_log="$RESULT_DIR/heap-$dcs_prefix.log"
        dcs_report="$RESULT_DIR/heap-$dcs_prefix.tsv"
        dcs_class=$(dmabuf_heap_class_for_client "$dcs_heap")
        dcs_enomem=0
        [ "$dcs_class" = "system" ] || dcs_enomem=1
        log_info "[DMABUF-RUN] phase=start index=$dcs_index heap=$dcs_heap class=$dcs_class timeout=${DMABUF_TIMEOUT}s"
        log_info "[DMABUF-CMD] timeout ${DMABUF_TIMEOUT}s: $dcs_python $DMABUF_CLIENT --mode $dcs_mode --heap $DMABUF_DEVICE_ROOT/$dcs_heap --report $dcs_report --workdir $RESULT_DIR/work-$dcs_prefix --debugfs-root $dcs_debugfs_root --heap-class $dcs_class --allow-enomem $dcs_enomem --timeout $DMABUF_TIMEOUT $DMABUF_CLIENT_ARGS"
        # shellcheck disable=SC2086
        run_with_timeout_stream "$DMABUF_TIMEOUT" "$dcs_log" "DMABUF-CLIENT" \
            "$dcs_python" "$DMABUF_CLIENT" \
            --mode "$dcs_mode" \
            --heap "$DMABUF_DEVICE_ROOT/$dcs_heap" \
            --report "$dcs_report" \
            --workdir "$RESULT_DIR/work-$dcs_prefix" \
            --debugfs-root "$dcs_debugfs_root" \
            --heap-class "$dcs_class" \
            --allow-enomem "$dcs_enomem" \
            --timeout "$DMABUF_TIMEOUT" \
            $DMABUF_CLIENT_ARGS </dev/null
        dcs_rc=$?
        log_info "[DMABUF-RUN] phase=end index=$dcs_index heap=$dcs_heap rc=$dcs_rc log=$dcs_log"
        dmabuf_client_log_crashes "$dcs_log" "$dcs_rc" "$RESULT_DIR/work-$dcs_prefix"
        log_file_with_label "DMABUF-REPORT" "$dcs_report" 120
        dmabuf_client_record_report "$dcs_heap" "$dcs_report" "$dcs_rc" "$dcs_log"
    done <"$dcs_selected"
    debugfs_release_owned_mount || log_warn "[DMABUF-EVIDENCE] could not unmount the debugfs mount this test created"

    log_info "[DMABUF-KSCAN] phase=after module_regex=$dcs_regex fault_regex=$dcs_fault_regex exclude=$dcs_exclude baseline=$RESULT_DIR/kernel_before/dmesg_errors.log"
    scan_dmesg_errors "$RESULT_DIR/kernel" "$dcs_regex" "$dcs_exclude" "$dcs_fault_regex"
    dcs_after_rc=$?
    if [ "${DMESG_ACCESS_STATUS:-unavailable}" != "available" ] ||
       [ "$dcs_before_status" != "available" ]; then
        test_result_record SKIP "kernel log unavailable for the DMA-BUF fault check, before=$dcs_before_status after=${DMESG_ACCESS_STATUS:-unavailable} provider=${DMESG_ACCESS_PROVIDER:-none} log=$RESULT_DIR/kernel/dmesg_access.log"
    elif [ "$dcs_before_provider" != "${DMESG_ACCESS_PROVIDER:-none}" ]; then
        test_result_record SKIP "kernel log provider changed during the run (before=$dcs_before_provider after=${DMESG_ACCESS_PROVIDER:-none}), the baseline cannot be compared, log=$RESULT_DIR/kernel/dmesg_access.log"
    elif [ "$dcs_after_rc" -eq 0 ]; then
        dcs_new="$RESULT_DIR/kernel/dmesg_new_errors.log"
        dcs_old="$RESULT_DIR/kernel/dmesg_preexisting_errors.log"
        # Multiset difference: each baseline line cancels one identical line
        # of the later scan, so a message that repeats during the run is
        # counted even when the provider prints no timestamps (journal).
        # The baseline is read in BEGIN, so an empty baseline (the normal
        # case) leaves every later line counted.
        awk -v base="$RESULT_DIR/kernel_before/dmesg_errors.log" \
            -v old="$dcs_old" -v new="$dcs_new" '
            BEGIN {
                printf "" >old; printf "" >new
                while ((getline l < base) > 0) seen[l]++
                close(base)
            }
            { if (seen[$0] > 0) { seen[$0]--; print >old } else print >new }
        ' "$RESULT_DIR/kernel/dmesg_errors.log"
        dcs_collected=$(awk 'END { print NR }' "$RESULT_DIR/kernel/dmesg_errors.log")
        dcs_old_count=$(awk 'END { print NR }' "$dcs_old")
        dcs_new_count=$(awk 'END { print NR }' "$dcs_new")
        log_file_with_label "DMABUF-KSCAN benign rule=pre-existing-in-baseline" "$dcs_old" 30
        log_file_with_label "DMABUF-KSCAN counted rule=new-since-baseline" "$dcs_new" 30
        log_info "[DMABUF-KSCAN] summary: collected=$dcs_collected benign=$dcs_old_count counted=$dcs_new_count new_errors=$dcs_new"
        if [ "$dcs_new_count" -gt 0 ]; then
            dcs_first=$(sed -n '1p' "$dcs_new" | sed 's/<LAVA_/<LAVA-/g')
            test_result_record FAIL "$dcs_new_count new DMA-BUF kernel error line(s) during the run, first: $dcs_first"
        else
            test_result_record PASS "no new DMA-BUF kernel errors during the run ($dcs_old_count pre-existing line(s) ignored)"
        fi
    else
        log_info "[DMABUF-KSCAN] summary: the after scan counted no module error or fault line, nothing to compare with the baseline (its benign lines are in the [DMESG-SCAN] summary above)"
        test_result_record PASS "no DMA-BUF kernel errors in the captured kernel log"
    fi

    if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ] && [ "$DMABUF_PASS_COUNT" -eq 0 ]; then
        test_result_finish SKIP "$TESTNAME SKIP: no selected DMA-BUF heap completed the $dcs_mode checks"
    fi
    test_result_finish
}
