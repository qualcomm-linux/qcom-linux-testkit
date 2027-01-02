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

# dmabuf_cma_heap_paths [device-root]
# Print the path of every DMA-BUF heap below DEVICE_ROOT (default
# /dev/dma_heap) that exports a CMA area: the kernel default area under its
# default_cma_region name or a legacy reserved, linux,cma or default-pool
# name, and each other CMA area, whose heap carries the area name listed in
# /sys/kernel/mm/cma or /sys/kernel/debug/cma. Returns 1 when none is a
# character device.
dmabuf_cma_heap_paths() {
    dmabuf_cma_found=1
    for dmabuf_cma_path in "${1:-/dev/dma_heap}"/*; do
        [ -c "$dmabuf_cma_path" ] || continue
        dmabuf_cma_name=${dmabuf_cma_path##*/}
        case "$(dmabuf_heap_classify "$dmabuf_cma_name")" in
            linux-default-cma|linux-legacy-default-cma) ;;
            *)
                [ -d "/sys/kernel/mm/cma/$dmabuf_cma_name" ] || [ -d "/sys/kernel/debug/cma/$dmabuf_cma_name" ] || continue
                ;;
        esac
        printf '%s\n' "$dmabuf_cma_path"
        dmabuf_cma_found=0
    done
    return "$dmabuf_cma_found"
}

# dmabuf_cma_client_count <cma-kb> <buffer-kb> [max]
# Print the number of concurrent CMA heap allocators this DUT supports: half
# of the online CPUs (at least 1, at most MAX, default 8), reduced so that
# all of them together need at most a quarter of <cma-kb> (the free CMA area) at
# <buffer-kb> each. Prints 0 when not even one such buffer fits. The caller
# logs the value and lets --cma-clients override it.
dmabuf_cma_client_count() {
    dmabuf_cc_max=${3:-8}
    dmabuf_cc_n=$(($(nproc 2>/dev/null || printf '2\n') / 2))
    [ "$dmabuf_cc_n" -ge 1 ] || dmabuf_cc_n=1
    [ "$dmabuf_cc_n" -le "$dmabuf_cc_max" ] || dmabuf_cc_n=$dmabuf_cc_max
    if [ "${2:-0}" -gt 0 ]; then
        dmabuf_cc_fit=$(($1 / 4 / $2))
        [ "$dmabuf_cc_n" -le "$dmabuf_cc_fit" ] || dmabuf_cc_n=$dmabuf_cc_fit
    fi
    printf '%s\n' "$dmabuf_cc_n"
}

# dmabuf_heap_names [device-root]
# Print the entry names below DEVICE_ROOT (default /dev/dma_heap) on one line
# for messages, or "none".
dmabuf_heap_names() {
    dmabuf_names=""
    for dmabuf_names_path in "${1:-/dev/dma_heap}"/*; do
        [ -e "$dmabuf_names_path" ] && dmabuf_names="$dmabuf_names ${dmabuf_names_path##*/}"
    done
    printf '%s\n' "${dmabuf_names# }" | sed 's/^$/none/'
}

# dmabuf_cycle_clients_start <work-dir> <python> <heap> <size-bytes> <clients>
# Start <clients> concurrent dmabuf_heap_cycle.py processes that allocate,
# verify and release <size-bytes> buffers from <heap> until
# dmabuf_cycle_clients_stop. Latencies go to <work-dir>/client-<n>.ns.
# Logs one "[RUN] cma-client <n>" line per client with the rerunnable
# command and its PID. Sets DMABUF_CYCLE_DIR and DMABUF_CYCLE_PIDS. Returns 1
# when the work directory cannot be created.
dmabuf_cycle_clients_start() {
    DMABUF_CYCLE_DIR="$1"
    DMABUF_CYCLE_PIDS=""
    rm -rf "$DMABUF_CYCLE_DIR"
    mkdir -p "$DMABUF_CYCLE_DIR" || return 1
    dmabuf_cycle_i=1
    while [ "$dmabuf_cycle_i" -le "$5" ]; do
        "$2" "$TOOLS/dmabuf_heap_cycle.py" --heap "$3" --size "$4" --id "$dmabuf_cycle_i" \
            --stop-file "$DMABUF_CYCLE_DIR/stop" --latency-out "$DMABUF_CYCLE_DIR/client-$dmabuf_cycle_i.ns" \
            --ready "$DMABUF_CYCLE_DIR/client-$dmabuf_cycle_i.ready" \
            --result "$DMABUF_CYCLE_DIR/client-$dmabuf_cycle_i.res" >"$DMABUF_CYCLE_DIR/client-$dmabuf_cycle_i.log" 2>&1 &
        DMABUF_CYCLE_PIDS="$DMABUF_CYCLE_PIDS $!"
        log_info "[RUN] cma-client $dmabuf_cycle_i pid=$! cwd=$(pwd): $2 $TOOLS/dmabuf_heap_cycle.py --heap $3 --size $4 --id $dmabuf_cycle_i --stop-file $DMABUF_CYCLE_DIR/stop --latency-out $DMABUF_CYCLE_DIR/client-$dmabuf_cycle_i.ns --ready $DMABUF_CYCLE_DIR/client-$dmabuf_cycle_i.ready --result $DMABUF_CYCLE_DIR/client-$dmabuf_cycle_i.res >$DMABUF_CYCLE_DIR/client-$dmabuf_cycle_i.log 2>&1 &"
        dmabuf_cycle_i=$((dmabuf_cycle_i + 1))
    done
    return 0
}

# dmabuf_cycle_clients_stop <timeout-seconds>
# Ask the clients to finish their current cycle, wait for each of them with
# wait_pids_bounded and print one line per client that did not report "ok"
# ("client <n>: <result or exit status>"). Sets DMABUF_CYCLE_TOTAL to the
# completed cycles of all clients. Returns 1 when any client failed or none
# completed a cycle, 0 when all succeeded or none was started.
dmabuf_cycle_clients_stop() {
    DMABUF_CYCLE_TOTAL=0
    [ -n "${DMABUF_CYCLE_PIDS:-}" ] || return 0
    : >"$DMABUF_CYCLE_DIR/stop"
    # shellcheck disable=SC2086 # One word per pid.
    wait_pids_bounded "$1" "$DMABUF_CYCLE_DIR/exit-status" $DMABUF_CYCLE_PIDS
    DMABUF_CYCLE_PIDS=""
    dmabuf_cycle_bad=0
    dmabuf_cycle_i=0
    while read -r _dmabuf_cycle_pid dmabuf_cycle_rc; do
        dmabuf_cycle_i=$((dmabuf_cycle_i + 1))
        dmabuf_cycle_res=$(cat "$DMABUF_CYCLE_DIR/client-$dmabuf_cycle_i.res" 2>/dev/null)
        case "$dmabuf_cycle_rc:$dmabuf_cycle_res" in
            "0:ok cycles="[1-9]*)
                DMABUF_CYCLE_TOTAL=$((DMABUF_CYCLE_TOTAL + ${dmabuf_cycle_res#ok cycles=}))
                ;;
            *)
                printf 'client %s: exit %s, %s\n' "$dmabuf_cycle_i" "$dmabuf_cycle_rc" "${dmabuf_cycle_res:-no result}"
                dmabuf_cycle_bad=1
                ;;
        esac
    done <"$DMABUF_CYCLE_DIR/exit-status"
    [ "$dmabuf_cycle_bad" -eq 0 ]
}
