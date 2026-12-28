#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate a full arm64 multi-core boot: every CPU the device tree enables is
# possible and present, the boot log shows each secondary CPU booted on the
# hardware ID its DT node describes, SMP activated every present CPU, and no
# CPU failed to come online during boot.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"

TESTNAME="Multi_Core_Boot_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

usage() {
    cat <<EOF
Usage: $0 [--help]

Validates that the current boot brought every described CPU online. Run it on
a boot without nosmp or maxcpus=N; CPU_Boot_Online_Validation covers CPUs
that maxcpus=N leaves for a later first start.
EOF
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

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr cat sort od readlink wc; then
    test_result_finish SKIP "Image-provided utilities for multi-core boot validation are unavailable (awk grep sed tr cat sort od readlink wc)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

arch=$(uname -m 2>/dev/null || printf 'unknown\n')
case "$arch" in
    aarch64|arm64) ;;
    *) test_result_finish SKIP "Secondary CPU boot evidence is parsed from the arm64 boot messages, this target is $arch" ;;
esac

cat /proc/cmdline >"$OUT_DIR/cmdline.txt" 2>/dev/null || true
if kernel_cmdline_param nosmp >/dev/null; then
    test_result_finish SKIP "The kernel command line has nosmp, so SMP bring-up is disabled on this boot, boot without nosmp to validate multi-core boot"
fi

for mask in possible present online; do
    value=$(cat "/sys/devices/system/cpu/$mask" 2>/dev/null || true)
    kernel_cpu_list_valid "$value" ||
        test_result_finish FAIL "/sys/devices/system/cpu/$mask is unreadable or malformed ('$value')"
    printf '%s=%s\n' "$mask" "$value" >>"$OUT_DIR/cpu-masks.txt"
done
possible=$(cat /sys/devices/system/cpu/possible)
present=$(cat /sys/devices/system/cpu/present)
online=$(cat /sys/devices/system/cpu/online)
possible_count=$(expand_cpu_list "$possible" | kernel_count_lines)
present_count=$(expand_cpu_list "$present" | kernel_count_lines)
online_count=$(expand_cpu_list "$online" | kernel_count_lines)
log_info "CPU masks: possible=$possible ($possible_count) present=$present ($present_count) online=$online ($online_count)"

if maxcpus=$(kernel_cmdline_param maxcpus); then
    case "$maxcpus" in
        ''|*[!0-9]*) test_result_finish FAIL "The kernel command line has a malformed maxcpus='$maxcpus'" ;;
    esac
    if [ "$maxcpus" -eq 0 ]; then
        test_result_finish SKIP "The kernel command line has maxcpus=0, which disables SMP bring-up, boot without it to validate multi-core boot"
    fi
    if [ "$maxcpus" -lt "$present_count" ]; then
        test_result_finish SKIP "maxcpus=$maxcpus leaves CPUs for a later first start, boot without maxcpus to validate multi-core boot or run CPU_Boot_Online_Validation for this boot"
    fi
fi
nr_cpus=$(kernel_cmdline_param nr_cpus || true)
case "$nr_cpus" in
    ''|*[!0-9]*) nr_cpus="" ;;
esac

# Every CPU the kernel can use must be present: arm64 marks a possible CPU
# present only when its enable method prepared it (smp_prepare_cpus).
if [ "$possible_count" -eq "$present_count" ]; then
    test_result_record PASS "All $possible_count possible CPUs are present ($present)"
else
    test_result_record FAIL "Only $present_count of $possible_count possible CPUs are present (possible=$possible present=$present), the enable method could not prepare the others"
fi

dt_root=$(dt_runtime_root || true)
dt_count=0
if [ -n "$dt_root" ] && [ -d "$dt_root/cpus" ]; then
    dt_count=$(dt_count_enabled_cpu_nodes "$dt_root" || true)
fi
boot_log="$OUT_DIR/boot-kernel.log"
kernel_boot_log_capture "$boot_log"
boot_log_rc=$?
if [ "$dt_count" -gt 0 ]; then
    expected=$dt_count
    if [ -n "$nr_cpus" ] && [ "$nr_cpus" -lt "$expected" ]; then
        log_info "nr_cpus=$nr_cpus limits the possible CPUs below the $dt_count enabled DT CPU nodes"
        expected=$nr_cpus
    fi
    if [ "$present_count" -eq "$expected" ]; then
        test_result_record PASS "The device tree enables $dt_count CPU nodes and $present_count CPUs are present"
    else
        clip=$(grep -m 1 -E 'Number of cores \([0-9]+\) exceeds configured maximum' "$boot_log" 2>/dev/null | sed 's/^.*Number of cores/Number of cores/' || true)
        test_result_record FAIL "The device tree enables $dt_count CPU nodes${nr_cpus:+ (nr_cpus=$nr_cpus)} but $present_count CPUs are present${clip:+: $clip, raise CONFIG_NR_CPUS}"
    fi
else
    log_warn "No enabled CPU nodes in the runtime device tree, the present CPUs are compared with the boot log only"
fi

if [ "$boot_log_rc" -ne 0 ]; then
    if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
        test_result_finish
    fi
    test_result_finish SKIP "The kernel log no longer covers early boot (no journalctl boot log and the dmesg ring buffer has wrapped), so secondary CPU bring-up cannot be checked, run the suite early after boot or keep the journal"
fi

# Bring-up ends with smp_cpus_done(); later CPU messages belong to hotplug.
window="$OUT_DIR/boot-smp-window.log"
sed -n '1,/SMP: Total of [0-9]* processors activated/p' "$boot_log" >"$window"
activated=$(sed -n 's/^.*SMP: Total of \([0-9]*\) processors activated.*$/\1/p' "$window" | head -n 1)
if [ -z "$activated" ]; then
    test_result_record FAIL "The boot log has no 'SMP: Total of N processors activated' line, SMP bring-up did not complete, see boot-kernel.log"
    activated=0
elif [ "$activated" -eq "$present_count" ]; then
    test_result_record PASS "SMP activated all $activated present CPUs at boot"
else
    test_result_record FAIL "SMP activated $activated of the $present_count present CPUs at boot"
fi

# Messages of __cpu_up(), cpu_die_early(), cpufeature conflict checks and
# smp_init_cpus() that mean a CPU failed or was dropped before SMP was done.
fail_re='CPU[0-9]+: failed to boot|failed to boot CPU[0-9]+|CPU[0-9]+: failed to come online|CPU[0-9]+: failed in unknown state|CPU[0-9]+: will not boot|CPU[0-9]+: is stuck in kernel|CPU[0-9]+: died during early boot|CPU[0-9]+ failed to report alive state|CPU[0-9]+: Detected conflict for capability|CPU[0-9]+: missing HWCAP|CPUs started in inconsistent modes|duplicate (boot )?cpu reg|missing boot CPU MPIDR|skipping CPU entry with invalid MPIDR'
grep -E "$fail_re" "$window" >"$OUT_DIR/boot-cpu-failures.log" 2>/dev/null || true
if [ -s "$OUT_DIR/boot-cpu-failures.log" ]; then
    test_result_record FAIL "The kernel reported CPU bring-up failures at boot: $(head -n 1 "$OUT_DIR/boot-cpu-failures.log" | sed 's/^\[[^]]*\] *//')"
else
    test_result_record PASS "No CPU bring-up failure was logged before SMP completed"
fi
if grep -E 'SANITY CHECK: Unexpected variation' "$window" >"$OUT_DIR/boot-cpu-sanity.log" 2>/dev/null; then
    log_warn "CPU ID register variation between cores ($(wc -l <"$OUT_DIR/boot-cpu-sanity.log" | tr -d '[:space:]') lines), the kernel sanitised it: $(head -n 1 "$OUT_DIR/boot-cpu-sanity.log" | sed 's/^.*SANITY/SANITY/')"
fi

booted="$OUT_DIR/boot-cpus.txt"
arm64_boot_log_cpus "$window" >"$booted" || true
log_info "Boot CPU records (cpu mpidr midr seconds): $(tr '\n' ';' <"$booted")"
missing=""
hwid_bad=""
midr_bad=""
for cpu in $(expand_cpu_list "$present"); do
    rec=$(awk -v c="$cpu" '$1 == c { print; exit }' "$booted")
    if [ -z "$rec" ]; then
        missing="$missing CPU$cpu"
        continue
    fi
    # shellcheck disable=SC2086 # Split the "cpu mpidr midr seconds" record.
    set -- $rec
    rec_mpidr=$2
    rec_midr=$3
    node=$(readlink -f "/sys/devices/system/cpu/cpu$cpu/of_node" 2>/dev/null || true)
    if [ -n "$node" ] && dt_hwid=$(dt_cpu_node_hwid "$node"); then
        [ "$dt_hwid" = "$rec_mpidr" ] || hwid_bad="$hwid_bad CPU$cpu(booted $rec_mpidr, DT ${node##*/} reg $dt_hwid)"
        method=$(dt_property_text "$node" enable-method 2>/dev/null || true)
        printf 'cpu%s %s %s enable-method=%s\n' "$cpu" "${node##*/}" "$dt_hwid" "${method:-none}" >>"$OUT_DIR/cpu-dt-nodes.txt"
    fi
    if sys_midr=$(cpu_midr_el1 "$cpu"); then
        [ "$sys_midr" = "$rec_midr" ] || midr_bad="$midr_bad CPU$cpu(boot log $rec_midr, sysfs $sys_midr)"
    fi
done
if [ -n "$missing" ]; then
    test_result_record FAIL "No boot message shows these present CPUs starting:$missing, see boot-smp-window.log"
else
    test_result_record PASS "Every present CPU has a boot record, the boot CPU and $((present_count - 1)) secondary CPUs"
fi
if [ -n "$hwid_bad" ]; then
    test_result_record FAIL "CPUs booted with a hardware ID other than their DT node reg:$hwid_bad"
elif [ -s "$OUT_DIR/cpu-dt-nodes.txt" ]; then
    test_result_record PASS "Each CPU booted on the MPIDR its DT node describes"
else
    log_warn "No CPU has a device-tree of_node, the MPIDR to DT mapping was not checked"
fi
if [ -n "$midr_bad" ]; then
    test_result_record FAIL "The MIDR logged at boot differs from midr_el1 in sysfs:$midr_bad"
fi
log_info "Core types (midr: cpus): $(awk '{ c[$3] = c[$3] (c[$3] == "" ? "" : ",") $1 } END { for (m in c) printf "%s: %s; ", m, c[m] }' "$booted")"

if [ "$online_count" -lt "$present_count" ]; then
    log_warn "Now only $online_count of $present_count present CPUs are online ($online), they were offlined after boot (hotplug, thermal or power management), see cpu-masks.txt"
fi

test_result_finish
