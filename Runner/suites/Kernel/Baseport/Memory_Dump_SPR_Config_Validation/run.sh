#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate runtime configuration of the per-CPU SPR dump lists in the
# Qualcomm Memory Dump V2 driver (drivers/firmware/qcom/memory_dump_v2.c):
# spr_config adds the SPRs firmware saves for a CPU after a crash,
# sprs_register_reset empties every CPU's list, invalid requests are rejected
# and each CPU's list is bounded by its dump region.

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

TESTNAME="Memory_Dump_SPR_Config_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

REQUIRED=0
FILL_LIMIT=4096
DEV=${MEMDUMP_DEVICE:-/sys/bus/platform/devices/msm_mem_dump}
# The driver supports CPU numbers 0..MAX_CORE_NUM-1 (12 cores).
MAX_CORE_NUM=12

usage() {
    cat <<EOF
Usage: $0 [--required 0|1] [--fill-limit N] [--help]

Validates runtime configuration of per-CPU SPR dump collection on the
msm_mem_dump device: SPRs added through spr_config are listed for their CPU in
order, sprs_register_reset empties every list, invalid requests are rejected
and each list stops at its dump region with ENOMEM. The list must be empty
at start; it is left empty.

  --required 0|1   1 fails instead of skipping when Memory Dump V2 is not
                   enabled in this kernel (default 0)
  --fill-limit N   most entries written to one CPU while checking that its
                   list is bounded (default 4096)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --required)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--required needs a value"
            REQUIRED=$2
            shift 2
            ;;
        --fill-limit)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--fill-limit needs a value"
            FILL_LIMIT=$2
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
case "$REQUIRED" in
    0|1) ;;
    *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;;
esac
if ! is_unsigned_number "$FILL_LIMIT" || [ "$FILL_LIMIT" -lt 1 ]; then
    test_result_finish FAIL "--fill-limit must be a positive integer, got '$FILL_LIMIT'"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed cat head wc readlink cmp; then
    test_result_finish SKIP "Image-provided utilities for Memory Dump V2 validation are unavailable (awk grep sed cat head wc readlink cmp)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

if [ "$(id -u 2>/dev/null)" != 0 ]; then
    test_result_finish SKIP "Configuring SPR dump collection needs root"
fi

v2=$(kernel_config_state CONFIG_QCOM_MEMORY_DUMP_V2 2>/dev/null || printf 'unknown\n')
devstub=$(kernel_config_state CONFIG_QCOM_MEMORY_DUMP_DEV 2>/dev/null || printf 'unknown\n')
log_info "CONFIG_QCOM_MEMORY_DUMP_V2=$v2 CONFIG_QCOM_MEMORY_DUMP_DEV=$devstub"
if [ ! -d "$DEV" ]; then
    if ! kernel_config_is_enabled CONFIG_QCOM_MEMORY_DUMP_V2 ||
       ! kernel_config_is_enabled CONFIG_QCOM_MEMORY_DUMP_DEV; then
        reason="Memory Dump V2 is not enabled in this kernel (CONFIG_QCOM_MEMORY_DUMP_V2=$v2, CONFIG_QCOM_MEMORY_DUMP_DEV=$devstub); the debug distribution enables both through qcom_debug.config"
        [ "$REQUIRED" -eq 1 ] && test_result_finish FAIL "$reason"
        test_result_finish SKIP "$reason"
    fi
    test_result_finish SKIP "Memory Dump V2 is enabled but there is no msm_mem_dump device: memory_dump_dev registers it only for SoCs in its dump tables (soc_id $(cat /sys/devices/soc0/soc_id 2>/dev/null || printf 'unknown'))"
fi
drv=$(platform_device_driver_name "$DEV" || true)
if [ "$drv" != "msm_mem_dump" ]; then
    test_result_finish FAIL "msm_mem_dump is not bound to the Memory Dump V2 driver (driver: ${drv:-none}), its dump table was not set up"
fi
if [ ! -e "$DEV/spr_config" ]; then
    test_result_finish SKIP "This SoC's dump table has no per-CPU SPR dump regions, so msm_mem_dump has no spr_config (soc_id $(cat /sys/devices/soc0/soc_id 2>/dev/null || printf 'unknown')); memory_dump_dev adds them only for selected SoCs because of their memory cost, see qualcomm-linux/kernel#1720"
fi

LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
CHANGED=0
CLEANUP_ERR=""
# cleanup
# Empty the SPR lists the test changed and confirm spr_config lists none.
# Returns 1, with the reason in CLEANUP_ERR, when the lists stay populated.
cleanup() {
    [ "$CHANGED" -eq 1 ] || return 0
    CHANGED=0
    if ! sysfs_attr_write "$DEV/sprs_register_reset" 1 "$OUT_DIR/cleanup-reset.err"; then
        CLEANUP_ERR="sprs_register_reset rejected 1: $(cat "$OUT_DIR/cleanup-reset.err" 2>/dev/null)"
    elif ! save_entries final; then
        CLEANUP_ERR="spr_config is not readable after the reset"
    elif [ -s "$OUT_DIR/entries-final.txt" ]; then
        CLEANUP_ERR="spr_config still lists $(wc -l <"$OUT_DIR/entries-final.txt" | tr -d ' ') SPRs after the reset"
        log_file_with_label "final cpu spr" "$OUT_DIR/entries-final.txt" 20
    else
        log_info "Cleanup: sprs_register_reset emptied the SPR lists, spr_config lists no SPRs"
        return 0
    fi
    log_error "Cleanup could not empty the SPR lists: $CLEANUP_ERR"
    return 1
}
# shellcheck disable=SC2034 # Run by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME was interrupted"' HUP INT TERM

# save_entries <name>
# Save spr_config and its parsed "<cpu> <spr>" entries under <name>.
save_entries() {
    cat "$DEV/spr_config" >"$OUT_DIR/spr-config-$1.txt" 2>/dev/null || return 1
    memdump_spr_config_entries "$OUT_DIR/spr-config-$1.txt" >"$OUT_DIR/entries-$1.txt" || true
}

cat "$DEV/sprs_format_version" >"$OUT_DIR/sprs-format-version.txt" 2>/dev/null || true
if ! memdump_spr_format_versions "$OUT_DIR/sprs-format-version.txt" >"$OUT_DIR/spr-cpus.txt"; then
    log_file_with_label "sprs_format_version" "$OUT_DIR/sprs-format-version.txt" 20
    test_result_finish FAIL "sprs_format_version lists no CPU with an SPR dump region although spr_config exists, see sprs-format-version.txt"
fi
cpus=$(awk '{ printf "%s%s", sep, $1; sep = " " }' "$OUT_DIR/spr-cpus.txt")
ncpus=$(wc -l <"$OUT_DIR/spr-cpus.txt" | tr -d ' ')
bad_version=$(awk '$2 != 1 { printf "cpu%s=%s ", $1, $2 }' "$OUT_DIR/spr-cpus.txt")
bad_cpu=$(awk -v max="$MAX_CORE_NUM" '$1 >= max { printf "cpu%s ", $1 }' "$OUT_DIR/spr-cpus.txt")
if [ -n "$bad_cpu" ]; then
    test_result_record FAIL "sprs_format_version lists CPUs outside the driver's 0..$((MAX_CORE_NUM - 1)) range: $bad_cpu"
elif [ -n "$bad_version" ]; then
    # The probe and sprs_register_reset both set format version 1.
    test_result_record FAIL "SPR dump regions report a format version other than 1: $bad_version"
else
    test_result_record PASS "$ncpus CPUs have SPR dump regions with format version 1 (CPUs $cpus)"
fi

save_entries initial || test_result_finish FAIL "spr_config is not readable"
if [ -s "$OUT_DIR/entries-initial.txt" ]; then
    log_file_with_label "initial cpu spr" "$OUT_DIR/entries-initial.txt" 20
    if [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt 0 ]; then
        test_result_finish FAIL "SPR dump collection is already configured and earlier checks recorded FAIL, the recorded failures are kept"
    fi
    test_result_finish SKIP "SPR dump collection is already configured ($(wc -l <"$OUT_DIR/entries-initial.txt" | tr -d ' ') entries, see spr-config-initial.txt), so the list add and reset checks were skipped and the lists were left unchanged"
fi
log_info "SPR lists are empty at start for CPUs $cpus"

# Invalid requests must not change any list.
CHANGED=1
first=${cpus%% *}
last=${cpus##* }
for case in "one-value|5" "cpu-out-of-range|5 $MAX_CORE_NUM" "negative-cpu|5 -1" "not-a-number|abc def"; do
    label=${case%%|*}
    value=${case#*|}
    if sysfs_attr_write "$DEV/spr_config" "$value" "$OUT_DIR/invalid-$label.err"; then
        test_result_record FAIL "spr_config accepted the invalid request '$value' ($label)"
    else
        test_result_record PASS "spr_config rejects '$value' ($label: $(cat "$OUT_DIR/invalid-$label.err"))"
    fi
done
save_entries after-invalid || true
if [ -s "$OUT_DIR/entries-after-invalid.txt" ]; then
    test_result_record FAIL "Rejected spr_config requests still added $(wc -l <"$OUT_DIR/entries-after-invalid.txt" | tr -d ' ') SPRs, see spr-config-after-invalid.txt"
    log_file_with_label "after-invalid cpu spr" "$OUT_DIR/entries-after-invalid.txt" 20
fi

# Enable: two SPRs on the first CPU, one on every other CPU.
: >"$OUT_DIR/expected.txt"
add_ok=1
for cpu in $cpus; do
    spr=$((1000 + cpu))
    if ! sysfs_attr_write "$DEV/spr_config" "$spr $cpu" "$OUT_DIR/add-cpu$cpu.err"; then
        test_result_record FAIL "spr_config rejected SPR $spr for CPU$cpu: $(cat "$OUT_DIR/add-cpu$cpu.err")"
        add_ok=0
        continue
    fi
    printf '%s %s\n' "$cpu" "$spr" >>"$OUT_DIR/expected.txt"
    if [ "$cpu" = "$first" ]; then
        if sysfs_attr_write "$DEV/spr_config" "2000 $cpu" "$OUT_DIR/add2-cpu$cpu.err"; then
            printf '%s 2000\n' "$cpu" >>"$OUT_DIR/expected.txt"
        else
            test_result_record FAIL "spr_config rejected a second SPR for CPU$cpu: $(cat "$OUT_DIR/add2-cpu$cpu.err")"
            add_ok=0
        fi
    fi
done
save_entries enabled || true
if [ "$add_ok" -eq 1 ]; then
    if cmp -s "$OUT_DIR/expected.txt" "$OUT_DIR/entries-enabled.txt"; then
        test_result_record PASS "spr_config lists the $(wc -l <"$OUT_DIR/expected.txt" | tr -d ' ') added SPRs for their CPU in order: 2 on CPU$first and 1 on each of the other $((ncpus - 1)) CPUs"
    else
        test_result_record FAIL "spr_config does not list the $(wc -l <"$OUT_DIR/expected.txt" | tr -d ' ') added SPRs as requested, see expected.txt and spr-config-enabled.txt"
        log_file_with_label "expected cpu spr" "$OUT_DIR/expected.txt" 20
        log_file_with_label "listed cpu spr" "$OUT_DIR/entries-enabled.txt" 20
    fi
fi

# Disable: sprs_register_reset accepts only 1 and empties every list.
if sysfs_attr_write "$DEV/sprs_register_reset" 0 "$OUT_DIR/reset-0.err"; then
    test_result_record FAIL "sprs_register_reset accepted 0"
else
    save_entries after-reset-0 || true
    if cmp -s "$OUT_DIR/entries-enabled.txt" "$OUT_DIR/entries-after-reset-0.txt"; then
        test_result_record PASS "sprs_register_reset rejects 0 and keeps the lists ($(cat "$OUT_DIR/reset-0.err"))"
    else
        test_result_record FAIL "sprs_register_reset rejected 0 but the lists changed, see spr-config-after-reset-0.txt"
        log_file_with_label "after-reset-0 cpu spr" "$OUT_DIR/entries-after-reset-0.txt" 20
    fi
fi
if sysfs_attr_write "$DEV/sprs_register_reset" 1 "$OUT_DIR/reset.err"; then
    save_entries reset || true
    cat "$DEV/sprs_format_version" >"$OUT_DIR/sprs-format-version-reset.txt" 2>/dev/null || true
    memdump_spr_format_versions "$OUT_DIR/sprs-format-version-reset.txt" >"$OUT_DIR/spr-cpus-reset.txt" || true
    if [ -s "$OUT_DIR/entries-reset.txt" ]; then
        test_result_record FAIL "sprs_register_reset left $(wc -l <"$OUT_DIR/entries-reset.txt" | tr -d ' ') SPRs in the lists, see spr-config-reset.txt"
        log_file_with_label "reset cpu spr" "$OUT_DIR/entries-reset.txt" 20
    elif ! cmp -s "$OUT_DIR/spr-cpus.txt" "$OUT_DIR/spr-cpus-reset.txt"; then
        test_result_record FAIL "sprs_register_reset changed the CPUs or format versions of the SPR dump regions, see sprs-format-version-reset.txt"
        log_file_with_label "sprs_format_version after reset" "$OUT_DIR/sprs-format-version-reset.txt" 20
    else
        test_result_record PASS "sprs_register_reset empties the SPR lists of all $ncpus CPUs and keeps format version 1"
    fi
else
    test_result_finish FAIL "sprs_register_reset rejected 1: $(cat "$OUT_DIR/reset.err")"
fi

# Bound: one CPU's list stops at its dump region with ENOMEM, and a reset
# makes the region usable again.
n=0
fill_err=""
while [ "$n" -lt "$FILL_LIMIT" ]; do
    if ! sysfs_attr_write "$DEV/spr_config" "7 $last" "$OUT_DIR/fill.err"; then
        fill_err=$(cat "$OUT_DIR/fill.err")
        break
    fi
    n=$((n + 1))
done
save_entries filled || true
listed=$(awk -v c="$last" '$1 == c' "$OUT_DIR/entries-filled.txt" | wc -l | tr -d ' ')
if [ -z "$fill_err" ]; then
    test_result_record FAIL "CPU$last accepted $n SPRs without reaching the end of its dump region (--fill-limit $FILL_LIMIT)"
elif [ "$n" -eq 0 ]; then
    test_result_record FAIL "CPU$last rejected its first SPR after a reset: $fill_err"
else
    case "$fill_err" in
        *"allocate memory"*|*ENOMEM*)
            if [ "$listed" -eq "$n" ]; then
                test_result_record PASS "CPU$last holds $n SPRs, then spr_config fails with '$fill_err' and the list keeps all $n"
            elif [ "$(wc -c <"$OUT_DIR/spr-config-filled.txt" | tr -d ' ')" -ge 4000 ]; then
                test_result_record PASS "CPU$last holds $n SPRs, then spr_config fails with '$fill_err' (spr_config output reached its page size, $listed entries shown)"
            else
                test_result_record FAIL "CPU$last accepted $n SPRs but spr_config lists $listed, see spr-config-filled.txt"
                log_file_with_label "filled cpu spr" "$OUT_DIR/entries-filled.txt" 20
            fi
            ;;
        *)
            test_result_record FAIL "CPU$last stopped accepting SPRs after $n with '$fill_err', expected ENOMEM at the end of its dump region"
            ;;
    esac
fi
if sysfs_attr_write "$DEV/sprs_register_reset" 1 "$OUT_DIR/reset-filled.err" &&
   sysfs_attr_write "$DEV/spr_config" "7 $last" "$OUT_DIR/after-fill.err"; then
    test_result_record PASS "After a reset CPU$last accepts SPRs again"
else
    test_result_record FAIL "After filling CPU$last, a reset did not make its list usable again: $(cat "$OUT_DIR/reset-filled.err" "$OUT_DIR/after-fill.err" 2>/dev/null | head -n 1)"
fi
cleanup || test_result_record FAIL "The SPR lists are not empty after the test: $CLEANUP_ERR"

if [ -n "$LOG_MARK" ] && kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    kernel_log_filter_faults "$OUT_DIR/kernel-during-test.log" 'memory_dump|spr_config|sprs_|msm_mem_dump' >"$OUT_DIR/kernel-faults.log" || true
    if [ -s "$OUT_DIR/kernel-faults.log" ]; then
        test_result_record FAIL "Configuring SPR dumps faulted the kernel: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
        log_file_with_label "kernel fault" "$OUT_DIR/kernel-faults.log" 40
    else
        log_info "The kernel logged no memory dump fault during the test"
    fi
else
    log_warn "Kernel log is unavailable, kernel faults during the test were not checked"
fi

test_result_finish
