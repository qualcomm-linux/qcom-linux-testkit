#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Functional validation of the IOMMU group sysfs ABI: group membership links
# in both directions, group types, reserved regions, IOMMU unit links and
# SMMU kernel faults.

SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"
INIT_ENV=""
SEARCH="$SCRIPT_DIR"
while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH")
done
if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    exit 1
fi
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"


TESTNAME="smmu_group_abi"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
IOMMU_LOG_REGEX='.*(arm-smmu|smmu|iommu).*'
# The boot-time policy line contains "invalidation", anchor it to the exact line.
IOMMU_LOG_EXCLUDE='dummy regulator|supply [^ ]+ not found|using dummy regulator|^(\[[^]]+\][[:space:]]*)*iommu: DMA domain TLB invalidation policy: (strict|lazy) mode[[:space:]]*$'
# Before the walk, wait up to SETTLE_TIMEOUT seconds for the IOMMU group
# state to stay unchanged over SETTLE_WINDOW seconds with no remote
# processor crashed or deleted, so the walk does not start while groups are
# still being added or removed.
SETTLE_TIMEOUT=60
SETTLE_WINDOW=3

usage() {
    cat <<EOF2
Usage: $0 [--help]

Validates /sys/kernel/iommu_groups against the kernel IOMMU group ABI and the
enabled DT IOMMU providers. Read-only, no options are needed. The groups are
walked once their state is unchanged over ${SETTLE_WINDOW}s with no remoteproc
crashed or deleted, waiting at most ${SETTLE_TIMEOUT}s.
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep find readlink sort uniq cut tr wc; then
    test_result_finish SKIP "Image-provided utilities for IOMMU group validation are unavailable (awk grep find readlink sort uniq cut tr wc)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence directory under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "kernel: $(uname -r 2>/dev/null)"

# Enabled DT IOMMU providers decide whether missing groups are a FAIL.
iommu_dt_provider_nodes >"$OUT_DIR/dt_providers.txt"
case $? in
    0|1) ;;
    *) test_result_finish FAIL "The runtime device tree cannot be searched for #iommu-cells providers" ;;
esac
n_prov=$(grep -c . "$OUT_DIR/dt_providers.txt" || true)
log_info "Enabled DT IOMMU providers (#iommu-cells): $n_prov"
log_file_with_label DT-IOMMU "$OUT_DIR/dt_providers.txt" 40

log_info "Waiting up to ${SETTLE_TIMEOUT}s for the IOMMU group state to be unchanged over ${SETTLE_WINDOW}s with no remoteproc crashed or deleted (remoteproc: $(remoteproc_state_summary))"
iommu_group_state_settle "$OUT_DIR/settle.tsv" "$SETTLE_TIMEOUT" "$SETTLE_WINDOW"
settle_rc=$?
log_file_with_label SETTLE "$OUT_DIR/settle.tsv.log" 60
case "$settle_rc" in
    0) log_info "IOMMU group state settled after ${IOMMU_SETTLE_WAITED_S}s, $IOMMU_SETTLE_CHANGES polls saw it change (remoteproc: $(remoteproc_state_summary))" ;;
    1) log_warn "IOMMU group state did not settle within ${SETTLE_TIMEOUT}s ($IOMMU_SETTLE_CHANGES polls changed, remoteproc transitional: ${IOMMU_SETTLE_RPROC:-none}), validating the current state" ;;
    *) test_result_finish FAIL "Cannot write the IOMMU group settle snapshot $OUT_DIR/settle.tsv" ;;
esac

iommu_class_units >"$OUT_DIR/units.txt" || true
log_file_with_label IOMMU-UNITS "$OUT_DIR/units.txt" 40
n_units=$(grep -c . "$OUT_DIR/units.txt" || true)
n_bound=$(awk -F '|' '$2 != "unbound"' "$OUT_DIR/units.txt" | grep -c . || true)

n_groups=0
for g in /sys/kernel/iommu_groups/*; do
    [ -d "$g" ] && n_groups=$((n_groups + 1))
done
if [ "$n_groups" -eq 0 ]; then
    if [ "$n_prov" -gt 0 ]; then
        test_result_finish FAIL "The DT enables $n_prov IOMMU providers but /sys/kernel/iommu_groups has no group ($n_bound of $n_units IOMMU units bound), check the SMMU driver probe and image config"
    fi
    test_result_finish SKIP "No enabled DT IOMMU provider and no IOMMU group, the target has no IOMMU"
fi

# Walk every group once and keep one row per member for the checks below.
MEMBERS="$OUT_DIR/members.tsv"
: >"$MEMBERS"
: >"$OUT_DIR/types.txt"
: >"$OUT_DIR/resv_problems.txt"
: >"$OUT_DIR/reserved_regions.txt"
link_bad=0
type_bad=0
empty_groups=""
for g in /sys/kernel/iommu_groups/*; do
    [ -d "$g" ] || continue
    gid=${g##*/}
    gtype=""
    if [ ! -r "$g/type" ]; then
        gtype="<missing>"
    elif ! IFS= read -r gtype <"$g/type" || [ -z "$gtype" ]; then
        gtype="<empty>"
    fi
    gname=""
    [ -r "$g/name" ] && IFS= read -r gname <"$g/name"
    api=0
    msi=0
    ndev=0
    for d in "$g"/devices/*; do
        [ -e "$d" ] || continue
        ndev=$((ndev + 1))
        dn=${d##*/}
        real=$(readlink -f "$d" 2>/dev/null)
        if [ -z "$real" ] || [ ! -d "$real" ]; then
            log_fail "group $gid member $dn does not resolve to a device"
            link_bad=$((link_bad + 1))
            continue
        fi
        back="<none>"
        [ -L "$real/iommu_group" ] && back=$(readlink -f "$real/iommu_group" 2>/dev/null)
        if [ "$back" != "$(readlink -f "$g")" ]; then
            log_fail "group $gid member $dn: iommu_group backlink is '$back'"
            link_bad=$((link_bad + 1))
        fi
        unit=$(iommu_device_unit "$real")
        urc=$?
        driver="-"
        case "$urc" in
            0)
                api=1
                driver=$(awk -F '|' -v u="$unit" '$1 == u { print $2; exit }' "$OUT_DIR/units.txt")
                case "$driver" in
                    arm-smmu|arm-smmu-v3) msi=1 ;;
                esac
                ;;
            1)
                unit="<none>"
                ;;
            *)
                log_fail "group $gid member $dn: iommu link to unit '${unit:-unresolved}' has no matching devices/$dn link back"
                link_bad=$((link_bad + 1))
                unit="${unit:-<unresolved>}"
                ;;
        esac
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$gid" "$gtype" "$dn" "$real" "$unit" "${driver:-unbound}" >>"$MEMBERS"
    done
    # A member without an iommu link is only valid in a non-API group, which
    # VFIO names vfio-noiommu, the IOMMU core links every device it probes.
    if [ "$gname" != vfio-noiommu ]; then
        missing=$(awk -F '\t' -v g="$gid" '$1 == g && $5 == "<none>" { print $3 }' "$MEMBERS" | tr '\n' ' ')
        if [ -n "$missing" ]; then
            log_fail "group $gid members without an iommu unit link: $missing"
            link_bad=$((link_bad + 1))
        fi
    fi
    printf '%s %s\n' "$gid" "$gtype" >>"$OUT_DIR/types.txt"
    case "$gtype" in
        DMA|DMA-FQ|identity|blocked|unmanaged) ;;
        unknown)
            # No default domain: only expected for a non-API group.
            if [ "$api" -eq 1 ]; then
                log_fail "group $gid type is 'unknown', the group has no default domain"
                type_bad=$((type_bad + 1))
            fi
            ;;
        *)
            log_fail "group $gid type is '$gtype', not one of DMA DMA-FQ identity blocked unmanaged"
            type_bad=$((type_bad + 1))
            ;;
    esac
    [ "$ndev" -gt 0 ] || empty_groups="$empty_groups $gid"
    {
        printf '# group %s type=%s members=%s msi-required=%s\n' "$gid" "$gtype" "$ndev" "$msi"
        cat "$g/reserved_regions" 2>/dev/null
    } >>"$OUT_DIR/reserved_regions.txt"
    if ! iommu_group_resv_regions_check "$g" "$msi" >"$OUT_DIR/resv.tmp"; then
        sed "s/^/group $gid: /" "$OUT_DIR/resv.tmp" >>"$OUT_DIR/resv_problems.txt"
    fi
done
rm -f "$OUT_DIR/resv.tmp"
n_members=$(grep -c . "$MEMBERS" || true)
log_file_with_label IOMMU-GROUPS "$MEMBERS" 120
log_file_with_label RESERVED-REGIONS "$OUT_DIR/reserved_regions.txt" 200

# 1 group enumeration
if [ -z "$empty_groups" ]; then
    test_result_record PASS "$n_groups IOMMU groups with $n_members members enumerated ($n_prov enabled DT IOMMU providers)"
else
    test_result_record FAIL "IOMMU groups without members:$empty_groups"
fi

# 2 group type attribute, counted per group
if [ "$type_bad" -eq 0 ]; then
    test_result_record PASS "Group types per group: $(cut -d' ' -f2 "$OUT_DIR/types.txt" | sort | uniq -c | awk '{ printf "%s%s %s", sep, $1, $2; sep = ", " }')"
else
    test_result_record FAIL "$type_bad groups have a missing, unreadable or invalid type attribute, see $OUT_DIR/types.txt"
fi

# 3 forward membership: member links, iommu_group backlinks, iommu unit link pairs
if [ "$link_bad" -eq 0 ]; then
    test_result_record PASS "Every group member resolves, links back to its group and has the iommu unit link pair"
else
    test_result_record FAIL "$link_bad group membership or iommu unit link inconsistencies, see $MEMBERS"
fi

# 4 reverse membership: every device with an iommu_group is listed by that group
: >"$OUT_DIR/reverse_bad.txt"
n_rev=0
for l in /sys/bus/*/devices/*/iommu_group; do
    [ -L "$l" ] || continue
    dev=$(readlink -f "${l%/iommu_group}" 2>/dev/null) || continue
    grp=$(readlink -f "$l" 2>/dev/null)
    n_rev=$((n_rev + 1))
    if ! iommu_group_lists_device "$grp" "$dev"; then
        printf '%s -> %s\n' "$dev" "$grp" >>"$OUT_DIR/reverse_bad.txt"
    fi
done
if [ -s "$OUT_DIR/reverse_bad.txt" ]; then
    log_file_with_label REVERSE "$OUT_DIR/reverse_bad.txt" 20
    test_result_record FAIL "$(grep -c . "$OUT_DIR/reverse_bad.txt") devices link to an IOMMU group that does not list them, first: $(head -n 1 "$OUT_DIR/reverse_bad.txt")"
elif [ "$n_rev" -eq 0 ]; then
    test_result_record FAIL "The groups list $n_members members but no device under /sys/bus/*/devices has an iommu_group link"
else
    test_result_record PASS "All $n_rev bus devices with an iommu_group link are listed by that group"
fi

# 5 one group per device
dups=$(cut -f4 "$MEMBERS" | sort | uniq -d)
if [ -z "$dups" ]; then
    test_result_record PASS "No device is a member of more than one group"
else
    printf '%s\n' "$dups" >"$OUT_DIR/dups.txt"
    test_result_record FAIL "Devices in multiple groups: $(printf '%s\n' "$dups" | head -n 3 | tr '\n' ' ')"
fi

# 6 IOMMU units: every enabled DT provider has to end up as a bound unit
used_units=$(awk -F '\t' '$5 !~ /^</ { print $5 }' "$MEMBERS" | sort -u)
unbound_used=""
for u in $used_units; do
    drv=$(awk -F '|' -v u="$u" '$1 == u { print $2; exit }' "$OUT_DIR/units.txt")
    [ -n "$drv" ] && [ "$drv" != unbound ] || unbound_used="$unbound_used $u"
done
unit_summary=$(awk -F '|' '{ n[$2]++ } END { for (d in n) printf "%s%s %s", sep, n[d], d; sep = ", " }' "$OUT_DIR/units.txt")
if [ -n "$unbound_used" ]; then
    test_result_record FAIL "Group members link to IOMMU units without a bound driver:$unbound_used"
elif [ "$n_prov" -gt 0 ] && [ "$n_bound" -eq 0 ]; then
    test_result_record FAIL "The DT enables $n_prov IOMMU providers but no /sys/class/iommu unit has a bound driver, units: ${unit_summary:-none}"
elif [ -z "$used_units" ]; then
    test_result_record FAIL "No group member links to an IOMMU unit, units: ${unit_summary:-none}"
else
    test_result_record PASS "$n_bound of $n_units IOMMU units have a bound driver ($unit_summary), group members use $(printf '%s\n' "$used_units" | grep -c .)"
fi
# A provider node without a registered unit is diagnostic only, some
# providers (for example an unused GPU SMMU) may legitimately probe late.
while IFS= read -r node; do
    [ -n "$node" ] || continue
    pdev=$(find_platform_device_for_dt_node "$node") || pdev=""
    if [ -z "$pdev" ]; then
        log_warn "DT IOMMU provider $node has no platform device"
    elif ! awk -F '|' -v d="$(readlink -f "$pdev")" '$3 == d { found = 1 } END { exit !found }' "$OUT_DIR/units.txt"; then
        log_warn "DT IOMMU provider $node ($pdev, driver $(platform_device_driver_name "$pdev" || echo unbound)) registered no /sys/class/iommu unit"
    fi
done <"$OUT_DIR/dt_providers.txt"

# 7 reserved_regions format and the arm-smmu software MSI window
n_resv=$(grep -vc '^#' "$OUT_DIR/reserved_regions.txt" || true)
if [ ! -s "$OUT_DIR/resv_problems.txt" ]; then
    test_result_record PASS "reserved_regions of all $n_groups groups are well formed ($n_resv entries), arm-smmu groups reserve the software MSI window"
else
    log_file_with_label RESV-PROBLEMS "$OUT_DIR/resv_problems.txt" 40
    test_result_record FAIL "$(grep -c . "$OUT_DIR/resv_problems.txt") reserved_regions problems, first: $(head -n 1 "$OUT_DIR/resv_problems.txt")"
fi

# 8 kernel log since boot: generic IOMMU errors and SMMU fault wording
scan_dmesg_errors "$OUT_DIR" "$IOMMU_LOG_REGEX" "$IOMMU_LOG_EXCLUDE" >/dev/null 2>&1 || true
if [ "${DMESG_ACCESS_STATUS:-unavailable}" != "available" ]; then
    test_result_record SKIP "Kernel log access unavailable, inspect $OUT_DIR/dmesg_access.log"
else
    if smmu_kernel_fault_lines "$OUT_DIR/dmesg_snapshot.log" "$OUT_DIR/dmesg_errors.log" >"$OUT_DIR/smmu_faults.log"; then
        cat "$OUT_DIR/smmu_faults.log" >>"$OUT_DIR/dmesg_errors.log"
    fi
    if [ -s "$OUT_DIR/dmesg_errors.log" ]; then
        log_file_with_label SMMU-ERR "$OUT_DIR/dmesg_errors.log" 60
        test_result_record FAIL "SMMU/IOMMU kernel errors or faults since boot, first: $(head -n 1 "$OUT_DIR/dmesg_errors.log")"
    else
        test_result_record PASS "No SMMU/IOMMU kernel errors or faults since boot"
    fi
fi
test_result_finish
