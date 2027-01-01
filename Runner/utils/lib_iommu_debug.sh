#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Helpers for the downstream iommu-debug test nodes under
# <debugfs>/iommu/tests/<client>/ : attach, secure_attach, map, unmap, atos.
# The nodes are carried by the downstream (FROMLIST/vendor) iommu-debug driver and
# are absent from the mainline and qcom-next kernels, callers SKIP naming them.
# Source after functestlib.sh.
# shellcheck disable=SC2034 # Globals are read by the suites that source this file.

IOMMU_DBG_TESTS=""
IOMMU_DBG_WHY=""
IOMMU_DBG_ERRF=""
IOMMU_DBG_LAST_ERR=""
IOMMU_DBG_USE_TIMEOUT=0
IOMMU_DBG_IOVA_BASE=""
IOMMU_DBG_PHYS_BASE=""
IOMMU_DBG_HAS_ATOS=0
IOMMU_DBG_ATTACHED=""

# iommu_dbg_locate
# Find <debugfs>/iommu/tests. Returns 2 (reason in IOMMU_DBG_WHY) when the nodes
# are absent. Call without command substitution: debugfs ownership is kept.
iommu_dbg_locate() {
    IOMMU_DBG_TESTS=""
    if [ -n "${IOMMU_DBG_TESTS_DIR:-}" ]; then
        # Fixture directory for host tests, standalone runs use debugfs.
        if [ ! -d "$IOMMU_DBG_TESTS_DIR" ]; then
            IOMMU_DBG_WHY="$IOMMU_DBG_TESTS_DIR is not a directory"
            return 2
        fi
        IOMMU_DBG_TESTS="$IOMMU_DBG_TESTS_DIR"
        return 0
    fi
    if ! debugfs_root_mount_owned; then
        IOMMU_DBG_WHY="debugfs is not mounted and cannot be mounted at /sys/kernel/debug"
        return 2
    fi
    if [ ! -d "$DEBUGFS_ROOT/iommu/tests" ]; then
        IOMMU_DBG_WHY="$DEBUGFS_ROOT/iommu/tests is absent: the downstream iommu-debug test nodes (attach/map/unmap) are not in this kernel"
        return 2
    fi
    IOMMU_DBG_TESTS="$DEBUGFS_ROOT/iommu/tests"
    if command -v timeout >/dev/null 2>&1; then
        IOMMU_DBG_USE_TIMEOUT=1
    fi
    return 0
}

# iommu_dbg_set_errdir <dir>
# Keep the kernel error text of failed writes in <dir>.
iommu_dbg_set_errdir() {
    IOMMU_DBG_ERRF="$1/write.err"
}

# iommu_dbg_disable_atos
# Skip the ATOS round trip for the current client (secure context banks).
iommu_dbg_disable_atos() {
    IOMMU_DBG_HAS_ATOS=0
}

# iommu_dbg_clients <node>
# Print the client names whose directory holds <node>, one per line.
iommu_dbg_clients() {
    for idc_d in "$IOMMU_DBG_TESTS"/*; do
        [ -d "$idc_d" ] || continue
        [ -e "$idc_d/$1" ] || continue
        basename "$idc_d"
    done
}

# iommu_dbg_match_client <node> <ERE>
# Print the first client with <node> whose name matches the case-insensitive ERE.
iommu_dbg_match_client() {
    iommu_dbg_clients "$1" | grep -i -E -m 1 "$2"
}

# iommu_dbg_put <client> <node> <value>
# Write one value to a node. The kernel error text is kept in IOMMU_DBG_LAST_ERR.
iommu_dbg_put() {
    idp_f="$IOMMU_DBG_TESTS/$1/$2"
    IOMMU_DBG_LAST_ERR=""
    if [ ! -e "$idp_f" ]; then
        IOMMU_DBG_LAST_ERR="$idp_f does not exist"
        return 3
    fi
    idp_errf=${IOMMU_DBG_ERRF:-${TMPDIR:-/tmp}/iommu_dbg.err.$$}
    if [ "$IOMMU_DBG_USE_TIMEOUT" -eq 1 ]; then
        # shellcheck disable=SC2016 # The script text is expanded by the inner shell.
        timeout 30 sh -c 'printf "%s\n" "$1" >"$2"' iommu_dbg_put "$3" "$idp_f" 2>"$idp_errf"
    else
        { printf '%s\n' "$3" >"$idp_f"; } 2>"$idp_errf"
    fi
    idp_rc=$?
    IOMMU_DBG_LAST_ERR=$(tr '\n' ' ' <"$idp_errf" 2>/dev/null | cut -c1-160)
    return "$idp_rc"
}

# iommu_dbg_step <client> <node> <value>
# Log the command and its status, then return the write status.
iommu_dbg_step() {
    iommu_dbg_put "$1" "$2" "$3"
    ids_rc=$?
    log_info "STEP echo '$3' > $1/$2 rc=$ids_rc${IOMMU_DBG_LAST_ERR:+ err=$IOMMU_DBG_LAST_ERR}"
    return "$ids_rc"
}

# iommu_dbg_attach <client> [secure]
iommu_dbg_attach() {
    ida_node=attach
    [ "${2:-}" = secure ] && ida_node=secure_attach
    iommu_dbg_step "$1" "$ida_node" 1 || return 1
    IOMMU_DBG_ATTACHED="$IOMMU_DBG_ATTACHED $1/$ida_node"
    return 0
}

# iommu_dbg_detach <client> [secure]
# Uses the detach node (secure_detach first for a secure client).
iommu_dbg_detach() {
    idd_rc=1
    for idd_n in ${2:+secure_detach} detach; do
        [ -e "$IOMMU_DBG_TESTS/$1/$idd_n" ] || continue
        iommu_dbg_step "$1" "$idd_n" 1
        idd_rc=$?
        break
    done
    return "$idd_rc"
}

# iommu_dbg_map <client> <iova> <phys> <size> [prot]
iommu_dbg_map() {
    iommu_dbg_put "$1" map "$(printf '0x%x,0x%x,0x%x,%s' "$2" "$3" "$4" "${5:-1}")"
}

# iommu_dbg_unmap <client> <iova> <size>
iommu_dbg_unmap() {
    iommu_dbg_put "$1" unmap "$(printf '0x%x,0x%x' "$2" "$3")"
}

# iommu_dbg_atos <client> <iova>
# Print the physical address the hardware translation (ATOS) gives for <iova>.
# Returns 1 when the node is absent or gives no hex value.
iommu_dbg_atos() {
    [ -e "$IOMMU_DBG_TESTS/$1/atos" ] || return 1
    iommu_dbg_put "$1" atos "$(printf '0x%x' "$2")" || return 1
    ida_v=$(grep -o -i -E '(0x)?[0-9a-f]+' "$IOMMU_DBG_TESTS/$1/atos" 2>/dev/null | head -n 1)
    [ -n "$ida_v" ] || return 1
    case "$ida_v" in
        0x*|0X*) printf '%s\n' "$ida_v" ;;
        *) printf '0x%s\n' "$ida_v" ;;
    esac
}

# iommu_dbg_roundtrip <client> <iova> <phys> <size>
# Check that ATOS of the first and the last page of the mapping equals the
# mapped physical address (skipped silently without an atos node). Returns 1 on a mismatch.
iommu_dbg_roundtrip() {
    [ "$IOMMU_DBG_HAS_ATOS" -eq 1 ] || return 0
    for idr_off in 0 $(($4 - 4096)); do
        idr_exp=$(($3 + idr_off))
        idr_got=$(iommu_dbg_atos "$1" $(($2 + idr_off))) || {
            log_info "ATOS $1 iova=$(printf '0x%x' $(($2 + idr_off))) gave no value"
            return 1
        }
        if [ "$((idr_got))" -ne "$idr_exp" ]; then
            log_info "ATOS mismatch $1 iova=$(printf '0x%x' $(($2 + idr_off))) expected phys=$(printf '0x%x' "$idr_exp") got=$idr_got"
            return 1
        fi
    done
    return 0
}

# iommu_dbg_pick_phys
# Choose a 2 MiB aligned physical address with 64 MiB of System RAM behind it
# (mappings are never accessed by a device). Sets IOMMU_DBG_PHYS_BASE.
iommu_dbg_pick_phys() {
    IOMMU_DBG_PHYS_BASE=""
    idp_iomem=${IOMMU_DBG_IOMEM:-/proc/iomem}
    [ -r "$idp_iomem" ] || return 1
    idp_best=0
    while read -r idp_r; do
        idp_s=$((0x${idp_r%%:*}))
        idp_e=$((0x${idp_r#*:}))
        idp_a=$(((idp_s + 2097151) / 2097152 * 2097152))
        idp_len=$((idp_e + 1 - idp_a))
        if [ "$idp_len" -ge 134217728 ] && [ "$idp_len" -gt "$idp_best" ]; then
            idp_best=$idp_len
            IOMMU_DBG_PHYS_BASE=$((idp_a + 67108864))
        fi
    done <<EOF_IOMEM
$(sed -n 's/^ *\([0-9a-f]*\)-\([0-9a-f]*\) : System RAM$/\1:\2/p' "$idp_iomem")
EOF_IOMEM
    [ -n "$IOMMU_DBG_PHYS_BASE" ] || return 1
    return 0
}

# iommu_dbg_probe_iova <client> [secure] [forced]
# Find an IOVA (2 MiB aligned) the attached client accepts: the forced value
# or the first of the candidate list that maps and unmaps one 2 MiB block.
# Sets IOMMU_DBG_IOVA_BASE.
iommu_dbg_probe_iova() {
    IOMMU_DBG_IOVA_BASE=""
    for idi_c in ${3:-} 0x10000000 0x40000000 0x80000000 0xA0200000 0x20000000 0x60000000 0x100000000; do
        idi_v=$((idi_c))
        if iommu_dbg_map "$1" "$idi_v" "$IOMMU_DBG_PHYS_BASE" 2097152; then
            iommu_dbg_unmap "$1" "$idi_v" 2097152 || return 1
            IOMMU_DBG_IOVA_BASE=$idi_v
            return 0
        fi
        log_info "PROBE $1 iova=$(printf '0x%x' "$idi_v") refused: $IOMMU_DBG_LAST_ERR"
    done
    return 1
}

# iommu_dbg_setup_client <client> [secure] [forced-iova]
# Attach, choose addresses and detect ATOS. Returns 1 with the reason in IOMMU_DBG_WHY.
iommu_dbg_setup_client() {
    iommu_dbg_pick_phys || {
        IOMMU_DBG_WHY="no System RAM range of 128 MiB or more in /proc/iomem to map from"
        return 1
    }
    iommu_dbg_attach "$1" "${2:-}" || {
        IOMMU_DBG_WHY="attach of $1 refused: $IOMMU_DBG_LAST_ERR"
        return 1
    }
    iommu_dbg_probe_iova "$1" "${2:-}" "${3:-}" || {
        IOMMU_DBG_WHY="no IOVA candidate accepts a 2 MiB map on $1: $IOMMU_DBG_LAST_ERR"
        return 1
    }
    IOMMU_DBG_HAS_ATOS=0
    [ -e "$IOMMU_DBG_TESTS/$1/atos" ] && IOMMU_DBG_HAS_ATOS=1
    log_info "CLIENT $1 secure=${2:-no} iova_base=$(printf '0x%x' "$IOMMU_DBG_IOVA_BASE") phys_base=$(printf '0x%x' "$IOMMU_DBG_PHYS_BASE") atos=$IOMMU_DBG_HAS_ATOS"
    return 0
}

# iommu_dbg_map_check <client> <iova> <size>
# Map, verify the round trip, unmap. Returns 1 and sets IOMMU_DBG_WHY on failure.
iommu_dbg_map_check() {
    if ! iommu_dbg_map "$1" "$2" "$IOMMU_DBG_PHYS_BASE" "$3"; then
        IOMMU_DBG_WHY="map iova=$(printf '0x%x' "$2") size=$(printf '0x%x' "$3") on $1 failed: $IOMMU_DBG_LAST_ERR"
        return 1
    fi
    idm_rc=0
    iommu_dbg_roundtrip "$1" "$2" "$IOMMU_DBG_PHYS_BASE" "$3" || idm_rc=1
    if ! iommu_dbg_unmap "$1" "$2" "$3"; then
        IOMMU_DBG_WHY="unmap iova=$(printf '0x%x' "$2") size=$(printf '0x%x' "$3") on $1 failed: $IOMMU_DBG_LAST_ERR"
        return 1
    fi
    if [ "$idm_rc" -ne 0 ]; then
        IOMMU_DBG_WHY="ATOS round trip of iova=$(printf '0x%x' "$2") size=$(printf '0x%x' "$3") on $1 differs from phys=$(printf '0x%x' "$IOMMU_DBG_PHYS_BASE")"
        return 1
    fi
    return 0
}

# iommu_dbg_release
# Detach every client attached through iommu_dbg_attach. Returns 1 on a refused detach.
iommu_dbg_release() {
    idr_bad=0
    for idr_e in $IOMMU_DBG_ATTACHED; do
        idr_c=${idr_e%%/*}
        if [ "${idr_e#*/}" = secure_attach ]; then
            iommu_dbg_detach "$idr_c" secure || idr_bad=1
        else
            iommu_dbg_detach "$idr_c" || idr_bad=1
        fi
    done
    IOMMU_DBG_ATTACHED=""
    return "$idr_bad"
}

IOMMU_DBG_BASE_ERR=0

# iommu_dbg_fault_count <out-dir>
# Print the number of IOMMU/SMMU error lines in the kernel log, or "na" when unreadable.
iommu_dbg_fault_count() {
    scan_dmesg_errors "$1" '.*(arm-smmu|smmu|iommu|io-pgtable).*' \
        'dummy regulator|supply [^ ]+ not found|DMA domain TLB invalidation policy' >/dev/null 2>&1 || true
    if [ "${DMESG_ACCESS_STATUS:-unavailable}" != "available" ]; then
        printf 'na\n'
        return 0
    fi
    idc_n=0
    if [ -f "$1/dmesg_errors.log" ]; then
        idc_n=$(grep -c . "$1/dmesg_errors.log" 2>/dev/null)
    fi
    case "$idc_n" in
        '' | *[!0-9]*) idc_n=0 ;;
    esac
    printf '%s\n' "$idc_n"
}

# iommu_dbg_fault_baseline <out-dir>
# Record the error lines already in the log, they belong to earlier boot stages.
iommu_dbg_fault_baseline() {
    IOMMU_DBG_BASE_ERR=$(iommu_dbg_fault_count "$1")
    log_info "SCAN baseline: preexisting IOMMU/SMMU error lines=$IOMMU_DBG_BASE_ERR"
}

# iommu_dbg_fault_scan <out-dir> <label>
# Return 1 when IOMMU/SMMU error lines grew since the baseline, printing them.
iommu_dbg_fault_scan() {
    idf_now=$(iommu_dbg_fault_count "$1")
    if [ "$idf_now" = na ] || [ "$IOMMU_DBG_BASE_ERR" = na ]; then
        log_info "SCAN $2: kernel log unavailable, fault check not possible"
        return 0
    fi
    log_info "SCAN $2: error_lines=$idf_now baseline=$IOMMU_DBG_BASE_ERR new=$((idf_now - IOMMU_DBG_BASE_ERR))"
    if [ "$idf_now" -gt "$IOMMU_DBG_BASE_ERR" ]; then
        log_file_with_label IOMMU-ERROR "$1/dmesg_errors.log" 40
        return 1
    fi
    return 0
}
