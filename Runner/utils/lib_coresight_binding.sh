#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# CoreSight driver-binding helpers: map every enabled CoreSight devicetree node
# to its platform/AMBA device, the bound driver and the coresight-bus device.
#
# Kernel model (drivers/hwtracing/coresight/coresight-core.c,
# coresight_register()): the coresight-bus device is a child of the physical
# platform/AMBA device (csdev->dev.parent = desc->dev) and shares its fwnode, so
# <cs-device>/../of_node resolves to the same devicetree node as the physical
# device's own of_node.
#
# Path roots are overridable so a host fixture can stub them:
#   CSB_DT_ROOT      devicetree root (default: runtime root)
#   CSB_CS_BASE      coresight bus device directory
#   CSB_BUS_ROOT     directory holding platform/devices and amba/devices
# Requires functestlib.sh (dt_node_enabled, dt_runtime_root).

# shellcheck disable=SC2034 # CSB_REASON is read by the sourcing runners.

CSB_COMPAT_REGEX='^((arm|qcom),coresight-|qcom,(tpdm|tpda|tnoc|tgu|ctcu)([-,]|$))'
CSB_LOG_REGEX='coresight|tmc[-_]|tpdm|tpda|tnoc|[^a-z]tgu|ctcu|etm4x|ete[0-9]|funnel|replicator|[^a-z]cti[0-9_-]|coresight-stm'

# csb_dt_root: print the devicetree root in use, return 1 when none.
csb_dt_root() {
    if [ -n "${CSB_DT_ROOT:-}" ]; then
        [ -d "$CSB_DT_ROOT" ] || return 1
        printf '%s\n' "$CSB_DT_ROOT"
        return 0
    fi
    dt_runtime_root
}

# csb_list_nodes <out>
# Write "<resolved-node-dir>|<matched-compatible>|<1 enabled|0 disabled>" for
# every node whose compatible matches CSB_COMPAT_REGEX. Returns 1 when the
# devicetree is unreadable, 0 otherwise (an empty list is valid).
csb_list_nodes() {
    cln_out="$1"
    : >"$cln_out" || return 1
    cln_root=$(csb_dt_root) || return 1
    cln_root=$(readlink -f "$cln_root" 2>/dev/null || printf '%s' "$cln_root")
    cln_files=$(find "$cln_root" -type f -name compatible 2>/dev/null) || true
    [ -n "$cln_files" ] || return 0
    printf '%s\n' "$cln_files" | while IFS= read -r cln_f; do
        [ -n "$cln_f" ] || continue
        cln_hit=$(tr '\0' '\n' <"$cln_f" 2>/dev/null | grep -E "$CSB_COMPAT_REGEX" | head -n 1)
        [ -n "$cln_hit" ] || continue
        cln_dir=$(dirname "$cln_f")
        cln_dir=$(readlink -f "$cln_dir" 2>/dev/null || printf '%s' "$cln_dir")
        if dt_node_enabled "$cln_dir"; then
            cln_en=1
        else
            cln_en=0
        fi
        printf '%s|%s|%s\n' "$cln_dir" "$cln_hit" "$cln_en"
    done | sort >"$cln_out"
}

# csb_list_devices <out>
# Write "<resolved-of_node>|<device>|<bus>|<driver or ->" for every platform and
# AMBA device that has an of_node.
csb_list_devices() {
    cld_out="$1"
    : >"$cld_out" || return 1
    cld_root="${CSB_BUS_ROOT:-/sys/bus}"
    for cld_bus in platform amba; do
        for cld_d in "$cld_root/$cld_bus/devices"/*; do
            [ -e "$cld_d/of_node" ] || continue
            cld_n=$(readlink -f "$cld_d/of_node" 2>/dev/null) || continue
            cld_drv=-
            if [ -L "$cld_d/driver" ]; then
                cld_drv=$(basename "$(readlink -f "$cld_d/driver" 2>/dev/null)")
            fi
            printf '%s|%s|%s|%s\n' "$cld_n" "$(basename "$cld_d")" "$cld_bus" "$cld_drv"
        done
    done | sort >"$cld_out"
}

# csb_list_csdevs <out>
# Write "<resolved-of_node of the parent>|<coresight device name>" for every
# coresight-bus device ("-" as node when the parent has no of_node).
csb_list_csdevs() {
    clc_out="$1"
    : >"$clc_out" || return 1
    clc_base="${CSB_CS_BASE:-/sys/bus/coresight/devices}"
    for clc_c in "$clc_base"/*; do
        [ -e "$clc_c" ] || continue
        clc_real=$(readlink -f "$clc_c" 2>/dev/null) || continue
        clc_par=$(dirname "$clc_real")
        clc_n=-
        if [ -e "$clc_par/of_node" ]; then
            clc_n=$(readlink -f "$clc_par/of_node" 2>/dev/null || printf -)
        fi
        printf '%s|%s\n' "$clc_n" "$(basename "$clc_c")"
    done | sort >"$clc_out"
}

# csb_snapshot <dir> <exclude-regex>
# Build nodes.lst, devices.lst, csdevs.lst and binding.tsv in <dir>. binding.tsv
# has one line per matching node:
#   <state>|<node>|<compatible>|<device>|<bus>|<driver>|<csdevs>
# states: OK, DISABLED, DISABLED_WITH_CSDEV, NO_DEVICE, UNBOUND, NO_CSDEV,
#         DUP_CSDEV, NOCS_EXEMPT (bound, compatible exempt from csdev check).
# Returns 1 when the devicetree is unreadable.
csb_snapshot() {
    cs_dir="$1"
    cs_excl="${2:-^$}"
    mkdir -p "$cs_dir" || return 1
    csb_list_nodes "$cs_dir/nodes.lst" || return 1
    csb_list_devices "$cs_dir/devices.lst" || return 1
    csb_list_csdevs "$cs_dir/csdevs.lst" || return 1
    awk -F '|' -v excl="$cs_excl" '
        FILENAME == ARGV[1] { n[++nn] = $1; c[nn] = $2; e[nn] = $3; next }
        FILENAME == ARGV[2] { if (!($1 in dev)) { dev[$1] = $2; bus[$1] = $3; drv[$1] = $4 } ; next }
        { if (ncs[$1]++) cs[$1] = cs[$1] "," $2; else cs[$1] = $2 }
        END {
            for (i = 1; i <= nn; i++) {
                k = n[i]; d = (k in dev) ? dev[k] : "-"; b = (k in bus) ? bus[k] : "-"
                r = (k in drv) ? drv[k] : "-"; s = (k in cs) ? cs[k] : "-"
                if (e[i] != 1) st = (k in cs) ? "DISABLED_WITH_CSDEV" : "DISABLED"
                else if (!(k in dev)) st = "NO_DEVICE"
                else if (r == "-") st = "UNBOUND"
                else if (excl != "" && c[i] ~ excl) st = "NOCS_EXEMPT"
                else if (!(k in cs)) st = "NO_CSDEV"
                else if (ncs[k] > 1) st = "DUP_CSDEV"
                else st = "OK"
                printf "%s|%s|%s|%s|%s|%s|%s\n", st, k, c[i], d, b, r, s
            }
        }' "$cs_dir/nodes.lst" "$cs_dir/devices.lst" "$cs_dir/csdevs.lst" | sort >"$cs_dir/binding.tsv"
}

# csb_orphans <dir>
# Print coresight-bus devices whose parent matches no enabled CoreSight node.
csb_orphans() {
    awk -F '|' '
        FILENAME == ARGV[1] { if ($3 == 1) ok[$1] = 1; next }
        !($1 in ok) { print $2 " (parent of_node " $1 ")" }
    ' "$1/nodes.lst" "$1/csdevs.lst"
}

# csb_boot_log_failures <log-file> <out> [extra-device-regex]
# Extract CoreSight probe failures from a kernel log. A line counts when it is
# a probe failure report ("probe of X failed with error N", "failed to probe",
# "probe failed") naming a CoreSight driver or a discovered node's device, or an
# error/failure line carrying a CoreSight driver prefix. -EPROBE_DEFER (-517) is
# excluded: a device that is still deferred is caught by the binding check.
csb_boot_log_failures() {
    cbl_re="$CSB_LOG_REGEX"
    [ -z "${3:-}" ] || cbl_re="$cbl_re|$3"
    grep -E "$cbl_re" "$1" 2>/dev/null |
        grep -Ei 'probe of .* failed with error|failed to probe|probe (with driver .* )?failed|failed to register|unable to (register|probe|init)|can.t (register|init|allocate)|failed with error|error -[0-9]+|timed out|oops|warning:' |
        grep -Ev 'error -517|failed with error -517|EPROBE_DEFER|dummy regulator|supply [^ ]+ not found' >"$2" || true
    [ -s "$2" ]
}

# csb_device_regex <dir>
# Print an extended regex of the physical device names in binding.tsv.
csb_device_regex() {
    awk -F '|' '$4 != "-" { printf "%s%s", (n++ ? "|" : ""), $4 }' "$1/binding.tsv" | sed 's/\./\\./g'
}

# csb_fingerprint <dir>
# Print a checksum of binding.tsv so repeated snapshots can be compared.
csb_fingerprint() {
    cksum <"$1/binding.tsv" | awk '{ print $1 "-" $2 }'
}

# csb_now_ms
# Print a monotonic-ish millisecond timestamp (date %N when supported, else
# /proc/uptime at 10 ms resolution).
csb_now_ms() {
    cnm_ns=$(date +%s%N 2>/dev/null)
    case "$cnm_ns" in
        *[!0-9]*|"") ;;
        *) if [ "${#cnm_ns}" -gt 12 ]; then printf '%s\n' "$((cnm_ns / 1000000))"; return 0; fi ;;
    esac
    awk '{ printf "%d\n", $1 * 1000 }' /proc/uptime
}

# csb_print_table <dir>
# Console table of binding.tsv.
csb_print_table() {
    log_info "state | node | compatible | device | bus | driver | coresight-device(s)"
    awk -F '|' '{ printf "  %s | %s | %s | %s | %s | %s | %s\n", $1, $2, $3, $4, $5, $6, $7 }' "$1/binding.tsv"
}

# csb_config_state
# Print y/m/n for CONFIG_CORESIGHT from /proc/config.gz ("?" when unreadable).
csb_config_state() {
    ccs_val=""
    if [ -r "${CSB_CONFIG_GZ:-/proc/config.gz}" ] && command -v zcat >/dev/null 2>&1; then
        ccs_val=$(zcat "${CSB_CONFIG_GZ:-/proc/config.gz}" 2>/dev/null | sed -n 's/^CONFIG_CORESIGHT=//p' | head -n 1)
        [ -n "$ccs_val" ] || ccs_val=n
    else
        ccs_val='?'
    fi
    printf '%s\n' "$ccs_val"
}

# csb_precheck <dir> <exclude-regex>
# Take the first snapshot and decide applicability. Sets CSB_REASON.
# Returns 0 ready, 1 not applicable (SKIP: no enabled CoreSight node), 2
# devicetree unreadable (SKIP), 3 nodes are enabled but the coresight bus is
# absent, including CONFIG_CORESIGHT=n (FAIL).
csb_precheck() {
    CSB_REASON=""
    if ! csb_snapshot "$1" "$2"; then
        CSB_REASON="devicetree unreadable: no /sys/firmware/devicetree/base or /proc/device-tree (CSB_DT_ROOT=${CSB_DT_ROOT:-unset})"
        return 2
    fi
    cp_en=$(awk -F '|' '$3 == 1' "$1/nodes.lst" | wc -l | tr -d ' ')
    if [ "$cp_en" -eq 0 ]; then
        cp_all=$(wc -l <"$1/nodes.lst" | tr -d ' ')
        CSB_REASON="no enabled devicetree node with a CoreSight compatible (matching $CSB_COMPAT_REGEX); disabled matching nodes: $cp_all"
        return 1
    fi
    if [ ! -d "$(dirname "${CSB_CS_BASE:-/sys/bus/coresight/devices}")" ]; then
        cp_cfg=$(csb_config_state)
        case "$cp_cfg" in
            n)
                CSB_REASON="CONFIG_CORESIGHT is not set in this kernel while $cp_en enabled CoreSight node(s) exist: no driver can bind them (debug build must enable CoreSight)"
                return 3
                ;;
        esac
        CSB_REASON="$cp_en enabled CoreSight node(s) but no coresight bus at $(dirname "${CSB_CS_BASE:-/sys/bus/coresight/devices}") (CONFIG_CORESIGHT=$cp_cfg): the CoreSight core did not register"
        return 3
    fi
    return 0
}

# csb_window_errors <mark> <dir> [extra-device-regex]
# Check the kernel log written since kernel_log_mark printed <mark>, with the
# CoreSight module filter of csb_boot_log_failures. Evidence: window.log and
# window_failures.log in <dir>. Returns 0 clean, 1 CoreSight failure lines
# found, 2 kernel log unavailable.
csb_window_errors() {
    cwe_mark="$1"
    [ -n "$cwe_mark" ] || return 2
    kernel_log_since "$cwe_mark" "$2/window.log" 2>/dev/null || return 2
    if csb_boot_log_failures "$2/window.log" "$2/window_failures.log" "${3:-}"; then
        return 1
    fi
    return 0
}
