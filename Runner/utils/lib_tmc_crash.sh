#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Helpers for the CoreSight TMC crash-data retention suites: detect the
# crash_tmc driver, the tracedata/metadata reserved-memory regions and the
# /dev/crash_tmc_* nodes. Every root is overridable for host fixtures.

TMCCRASH_ISSUE="qualcomm-linux/kernel#1779"
TMCCRASH_DT_ROOT="${TMCCRASH_DT_ROOT:-/proc/device-tree}"
TMCCRASH_DEV_DIR="${TMCCRASH_DEV_DIR:-/dev}"
TMCCRASH_MISC_DIR="${TMCCRASH_MISC_DIR:-/sys/class/misc}"
TMCCRASH_KALLSYMS="${TMCCRASH_KALLSYMS:-/proc/kallsyms}"
TMCCRASH_IOMEM="${TMCCRASH_IOMEM:-/proc/iomem}"
TMCCRASH_CONFIG="${TMCCRASH_CONFIG:-/proc/config.gz}"

# tmccrash_nodes: print the crash_tmc character device paths, one per line.
tmccrash_nodes() {
    for tcn_p in "$TMCCRASH_DEV_DIR"/crash_tmc_*; do
        [ -e "$tcn_p" ] || continue
        printf '%s\n' "$tcn_p"
    done
}

# tmccrash_driver_evidence: print what shows the crash_tmc driver is present.
# Returns 0 when at least one evidence line was printed.
tmccrash_driver_evidence() {
    tde_found=1
    for tde_p in "$TMCCRASH_MISC_DIR"/crash_tmc_*; do
        [ -e "$tde_p" ] || continue
        printf 'misc-class:%s\n' "$tde_p"
        tde_found=0
    done
    tde_n=$(tmccrash_nodes | head -n 1)
    if [ -n "$tde_n" ]; then
        printf 'dev-node:%s\n' "$tde_n"
        tde_found=0
    fi
    if [ -r "$TMCCRASH_KALLSYMS" ]; then
        tde_s=$(grep -m 1 -i 'crash_tmc' "$TMCCRASH_KALLSYMS" 2>/dev/null)
        if [ -n "$tde_s" ]; then
            printf 'kallsyms:%s\n' "$tde_s"
            tde_found=0
        fi
    fi
    if [ -r "$TMCCRASH_CONFIG" ] && command -v zcat >/dev/null 2>&1; then
        tde_c=$(zcat "$TMCCRASH_CONFIG" 2>/dev/null | grep -m 1 -E '^CONFIG_CORESIGHT.*CRASH.*=[ym]')
        if [ -n "$tde_c" ]; then
            printf 'config:%s\n' "$tde_c"
            tde_found=0
        fi
    fi
    return "$tde_found"
}

# tmccrash_region_nodes <pattern>: print reserved-memory DT nodes whose name
# contains <pattern>.
tmccrash_region_nodes() {
    for trn_p in "$TMCCRASH_DT_ROOT"/reserved-memory/*; do
        [ -d "$trn_p" ] || continue
        case "${trn_p##*/}" in
            *"$1"*) printf '%s\n' "$trn_p" ;;
        esac
    done
}

# tmccrash_cells <node> <property> <default>: print the big-endian u32 value of
# a DT cell property of <node>, or <default> when it is absent.
tmccrash_cells() {
    tcc_h=""
    if [ -r "$1/$2" ]; then
        tcc_h=$(head -c 4 "$1/$2" 2>/dev/null | od -An -tx1 -v | tr -d ' \n')
    fi
    if [ "${#tcc_h}" -eq 8 ]; then
        printf '%s\n' "$((0x$tcc_h))"
    else
        printf '%s\n' "$3"
    fi
}

# tmccrash_region_size <node>: print "base size" (decimal) of a reserved-memory
# node. Uses the first reg entry with the parent #address-cells/#size-cells, or
# the size property of a dynamically placed node (base printed as dynamic).
# Prints nothing and returns 1 when neither can be decoded.
tmccrash_region_size() {
    tcs_par=${1%/*}
    tcs_ac=$(tmccrash_cells "$tcs_par" '#address-cells' 2)
    tcs_sc=$(tmccrash_cells "$tcs_par" '#size-cells' 2)
    if [ "$tcs_sc" -lt 1 ] || [ "$tcs_sc" -gt 2 ] || [ "$tcs_ac" -gt 2 ]; then
        return 1
    fi
    if [ -r "$1/reg" ]; then
        tcs_need=$(( (tcs_ac + tcs_sc) * 4 ))
        tcs_h=$(head -c "$tcs_need" "$1/reg" 2>/dev/null | od -An -tx1 -v | tr -d ' \n')
        if [ "${#tcs_h}" -eq $((tcs_need * 2)) ]; then
            tcs_b=0
            if [ "$tcs_ac" -ge 1 ]; then
                tcs_b=$(printf '%s' "$tcs_h" | cut -c1-$((tcs_ac * 8)))
            fi
            tcs_z=$(printf '%s' "$tcs_h" | cut -c$((tcs_ac * 8 + 1))-)
            printf '%s %s\n' "$((0x$tcs_b))" "$((0x$tcs_z))"
            return 0
        fi
    fi
    if [ -r "$1/size" ]; then
        tcs_h=$(head -c $((tcs_sc * 4)) "$1/size" 2>/dev/null | od -An -tx1 -v | tr -d ' \n')
        if [ "${#tcs_h}" -eq $((tcs_sc * 8)) ]; then
            printf 'dynamic %s\n' "$((0x$tcs_h))"
            return 0
        fi
    fi
    return 1
}

# tmccrash_regions_missing: print the region kinds (tracedata, metadata)
# that have no reserved-memory node. Returns 0 when at least one is missing.
tmccrash_regions_missing() {
    trm_missing=1
    for trm_k in tracedata metadata; do
        trm_n=$(tmccrash_region_nodes "$trm_k" | head -n 1)
        if [ -z "$trm_n" ]; then
            printf '%s\n' "$trm_k"
            trm_missing=0
        fi
    done
    return "$trm_missing"
}

# tmccrash_nonzero_bytes <file> <limit>: count the bytes of the first <limit>
# bytes that are neither 0x00 nor 0xff.
tmccrash_nonzero_bytes() {
    head -c "$2" "$1" 2>/dev/null | tr -d '\000\377' | wc -c | tr -d ' '
}

# tmccrash_report_prereqs: print the detection state and classify it.
# Sets TMCCRASH_STATE to absent, regions-missing, nodes-missing or ready and
# TMCCRASH_REASON to the deciding evidence. Returns 0.
# shellcheck disable=SC2034 # Results are consumed by the suites.
tmccrash_report_prereqs() {
    TMCCRASH_STATE=ready
    TMCCRASH_REASON=""
    trp_ev=$(tmccrash_driver_evidence)
    trp_miss=$(tmccrash_regions_missing | tr '\n' ' ')
    trp_nodes=$(tmccrash_nodes | tr '\n' ' ')
    log_info "crash_tmc driver evidence: ${trp_ev:-none}"
    log_info "reserved-memory regions missing: ${trp_miss:-none} (root $TMCCRASH_DT_ROOT/reserved-memory)"
    log_info "crash_tmc device nodes: ${trp_nodes:-none}"
    if [ -z "$trp_ev" ]; then
        TMCCRASH_STATE=absent
        TMCCRASH_REASON="no crash_tmc driver evidence (no $TMCCRASH_DEV_DIR/crash_tmc_*, misc class entry, kallsyms symbol or CONFIG_CORESIGHT*CRASH option)"
    elif [ -n "$trp_miss" ]; then
        TMCCRASH_STATE=regions-missing
        TMCCRASH_REASON="crash_tmc driver present ($trp_ev) but reserved-memory region(s) missing: $trp_miss, see $TMCCRASH_ISSUE"
    elif [ -z "$trp_nodes" ]; then
        TMCCRASH_STATE=nodes-missing
        TMCCRASH_REASON="crash_tmc driver and regions present but no $TMCCRASH_DEV_DIR/crash_tmc_* node was created"
    fi
    return 0
}
