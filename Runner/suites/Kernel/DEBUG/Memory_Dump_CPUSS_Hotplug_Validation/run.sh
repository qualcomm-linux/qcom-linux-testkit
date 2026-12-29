#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the Memory Dump V2 CPUSS dump table across CPU hotplug: dump regions
# and SPR lists must survive offlining and onlining a CPU and the offline CPU's
# region must stay configurable. Debug build.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_memdump.sh"

TESTNAME="Memory_Dump_CPUSS_Hotplug_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

REQUIRED=0
MAX_CPUS=2
CYCLES=2

usage() {
    cat <<USG
Usage: $0 [--required 0|1] [--max-cpus N] [--cycles N] [--help]

Validates the Memory Dump V2 dump table across CPU hotplug. For up to N
hotplug-capable CPUs, CYCLES times: the SPR region list, format versions and
CPUSS register list are saved, the CPU is taken offline, the tables must be
unchanged and the offline CPU's SPR region must stay configurable, then the CPU
is brought online and the tables must hold exactly what was configured. Needs
root and a CPU other than the last online one to offline; every CPU taken
offline is restored and the SPR lists are emptied.

  --required 0|1  1 fails instead of skipping when Memory Dump V2 is not
                  enabled in this kernel (default 0)
  --max-cpus N    most CPUs cycled (default 2)
  --cycles N      offline/online cycles per CPU (default 2)
USG
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --required) [ "$#" -ge 2 ] || test_result_finish FAIL "--required needs a value"; REQUIRED=$2; shift 2 ;;
        --max-cpus) [ "$#" -ge 2 ] || test_result_finish FAIL "--max-cpus needs a value"; MAX_CPUS=$2; shift 2 ;;
        --cycles) [ "$#" -ge 2 ] || test_result_finish FAIL "--cycles needs a value"; CYCLES=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
case "$REQUIRED" in 0|1) ;; *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;; esac
for v in "$MAX_CPUS" "$CYCLES"; do
    if ! is_unsigned_number "$v" || [ "$v" -lt 1 ]; then
        test_result_finish FAIL "--max-cpus and --cycles must be positive integers, got '$v'"
    fi
done
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed cat wc cmp tr; then
    test_result_finish SKIP "Image-provided utilities for Memory Dump V2 validation are unavailable (awk grep sed cat wc cmp tr)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

memdump_prepare "$REQUIRED" any
LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
CHANGED=0
CLEANUP_ERR=""
cpu_hotplug_reset_registry

cleanup() {
    cl_rc=0
    if ! cpu_hotplug_cleanup_registered; then
        CLEANUP_ERR="a CPU taken offline could not be restored"
        cl_rc=1
    fi
    if [ "$CHANGED" -eq 1 ] && [ "$MD_HAS_SPR" -eq 1 ]; then
        CHANGED=0
        if ! memdump_spr_reset "$OUT_DIR/cleanup-reset.err"; then
            CLEANUP_ERR="sprs_register_reset rejected 1: $(cat "$OUT_DIR/cleanup-reset.err" 2>/dev/null)"
            cl_rc=1
        fi
    fi
    if [ "$cl_rc" -eq 0 ]; then
        log_info "Cleanup: all CPUs online, SPR lists emptied"
    else
        log_error "Cleanup failed: $CLEANUP_ERR"
    fi
    return "$cl_rc"
}
# shellcheck disable=SC2034 # Run by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME was interrupted"' HUP INT TERM

# snap <name>: save every table interface this suite compares.
snap() {
    s_rc=0
    if [ "$MD_HAS_SPR" -eq 1 ]; then
        memdump_spr_cpu_list "$OUT_DIR/$1-cpus.txt" || s_rc=1
        memdump_spr_entries "$OUT_DIR/$1-entries.txt" || s_rc=1
    fi
    if [ "$MD_HAS_REG" -eq 1 ]; then
        memdump_reg_snapshot "$1" || s_rc=1
    fi
    return "$s_rc"
}
# same_snap <a> <b>: print the first interface that differs, 0 when equal.
same_snap() {
    for f in cpus.txt entries.txt; do
        [ "$MD_HAS_SPR" -eq 1 ] || break
        cmp -s "$OUT_DIR/$1-$f" "$OUT_DIR/$2-$f" || { printf 'SPR %s differs\n' "$f"; return 1; }
    done
    if [ "$MD_HAS_REG" -eq 1 ]; then
        for f in entries num ver; do
            cmp -s "$OUT_DIR/reg-$1.$f" "$OUT_DIR/reg-$2.$f" || { printf 'CPUSS register %s differs\n' "$f"; return 1; }
        done
    fi
    return 0
}
wait_state() {
    ws_end=$(($(get_monotonic_seconds) + 10))
    while [ "$(cpu_hotplug_read_state "$1")" != "$2" ]; do
        [ "$(get_monotonic_seconds)" -lt "$ws_end" ] || return 1
        sleep 1
    done
}

if [ "$MD_HAS_REG" -eq 1 ] && ! memdump_reg_is_default && ! memdump_reg_is_pristine; then
    log_warn "The CPUSS register list is not at its default; it is only compared, not changed"
fi
if [ "$MD_HAS_SPR" -eq 1 ]; then
    snap base || test_result_finish FAIL "The dump table interfaces are unreadable before hotplug"
    if [ -s "$OUT_DIR/base-entries.txt" ]; then
        memdump_finish_skip_keep_fail "SPR dump collection is already configured, hotplug checks were skipped and the lists left unchanged"
    fi
fi

cand=""
for c in $(cpu_hotplug_capable_cpus 2>/dev/null | sort -rn); do
    if [ "$MD_HAS_SPR" -eq 1 ] && ! awk -v c="$c" '$1 == c { f = 1 } END { exit !f }' "$OUT_DIR/base-cpus.txt"; then
        continue
    fi
    cand="$cand $c"
done
sel=""
n=0
for c in $cand; do
    [ "$n" -lt "$MAX_CPUS" ] || break
    sel="$sel $c"
    n=$((n + 1))
done
log_info "Hotplug candidates (writable online control, with SPR region):$cand; selected:${sel:- none}"
if [ -z "$sel" ]; then
    memdump_finish_skip_keep_fail "No CPU with a writable online control and a dump region to cycle (online: $(read_first_line /sys/devices/system/cpu/online), candidates:${cand:- none})"
fi
if [ "$(online_cpu_count)" -lt 2 ]; then
    memdump_finish_skip_keep_fail "Only one CPU is online, nothing can be taken offline"
fi

CHANGED=1
for c in $sel; do
    cy=1
    while [ "$cy" -le "$CYCLES" ]; do
        tag="cpu$c-cycle$cy"
        log_info "== $tag =="
        if [ "$MD_HAS_SPR" -eq 1 ]; then
            memdump_spr_reset "$OUT_DIR/$tag-reset.err" || test_result_finish FAIL "sprs_register_reset rejected 1: $(cat "$OUT_DIR/$tag-reset.err")"
            if ! sysfs_attr_write "$MD_DEV/spr_config" "$((3000 + c)) $c" "$OUT_DIR/$tag-add.err"; then
                test_result_record FAIL "$tag: spr_config rejected an SPR for the online CPU$c: $(cat "$OUT_DIR/$tag-add.err")"
                break 2
            fi
        fi
        snap "$tag-before" || { test_result_record FAIL "$tag: table interfaces unreadable before offline"; break 2; }
        cpu_hotplug_try_offline_with_retry "$c" 3 1 "$OUT_DIR" >"$OUT_DIR/$tag-offline.log" 2>&1
        rc=$?
        if [ "$rc" -ne 0 ]; then
            log_file_with_label "$tag offline" "$OUT_DIR/$tag-offline.log" 20
            test_result_record SKIP "$tag: CPU$c could not be taken offline (rc=$rc), no hotplug interaction was exercised"
            break
        fi
        cpu_hotplug_record_offlined_cpu "$c"
        wait_state "$c" 0 || test_result_record FAIL "$tag: cpu$c/online still reads '$(cpu_hotplug_read_state "$c")' after offline"
        log_info "$tag: CPU$c offline, online mask: $(read_first_line /sys/devices/system/cpu/online)"
        snap "$tag-offline" || test_result_record FAIL "$tag: table interfaces unreadable while CPU$c is offline"
        if diff_msg=$(same_snap "$tag-before" "$tag-offline"); then
            test_result_record PASS "$tag: dump regions, SPR lists and CPUSS register list are unchanged while CPU$c is offline"
        else
            test_result_record FAIL "$tag: taking CPU$c offline changed the dump table: $diff_msg"
        fi
        if [ "$MD_HAS_SPR" -eq 1 ]; then
            if sysfs_attr_write "$MD_DEV/spr_config" "$((3500 + c)) $c" "$OUT_DIR/$tag-off-add.err"; then
                memdump_spr_entries "$OUT_DIR/$tag-off-entries.txt" || true
                if [ "$(awk -v c="$c" '$1 == c { printf "%s;", $2 }' "$OUT_DIR/$tag-off-entries.txt")" = "$((3000 + c));$((3500 + c));" ]; then
                    test_result_record PASS "$tag: the SPR region of offline CPU$c stays configurable and lists its two SPRs in order"
                else
                    test_result_record FAIL "$tag: SPR region of offline CPU$c lists '$(awk -v c="$c" '$1 == c { printf "%s;", $2 }' "$OUT_DIR/$tag-off-entries.txt")', expected $((3000 + c));$((3500 + c));"
                fi
            else
                test_result_record FAIL "$tag: spr_config rejected an SPR for the offline CPU$c: $(cat "$OUT_DIR/$tag-off-add.err"); the region exists and a later crash dump of that CPU needs it"
            fi
        fi
        if ! cpu_hotplug_write_state "$c" 1 "online_$tag" "$OUT_DIR" >"$OUT_DIR/$tag-online.log" 2>&1 || ! wait_state "$c" 1; then
            test_result_record FAIL "$tag: CPU$c did not come back online: $(cat "$OUT_DIR/$tag-online.log" 2>/dev/null)"
            break 2
        fi
        log_info "$tag: CPU$c online again, online mask: $(read_first_line /sys/devices/system/cpu/online)"
        snap "$tag-after" || test_result_record FAIL "$tag: table interfaces unreadable after CPU$c came online"
        if [ "$MD_HAS_SPR" -eq 1 ]; then
            cp "$OUT_DIR/$tag-off-entries.txt" "$OUT_DIR/$tag-expect-entries.txt" 2>/dev/null || cp "$OUT_DIR/$tag-before-entries.txt" "$OUT_DIR/$tag-expect-entries.txt"
            if cmp -s "$OUT_DIR/$tag-expect-entries.txt" "$OUT_DIR/$tag-after-entries.txt" && cmp -s "$OUT_DIR/$tag-before-cpus.txt" "$OUT_DIR/$tag-after-cpus.txt"; then
                test_result_record PASS "$tag: after CPU$c is online again every SPR list and region version is as configured"
            else
                test_result_record FAIL "$tag: onlining CPU$c changed the SPR lists or region versions, see $tag-expect-entries.txt and $tag-after-entries.txt"
                log_file_with_label "$tag expected" "$OUT_DIR/$tag-expect-entries.txt" 20
                log_file_with_label "$tag actual" "$OUT_DIR/$tag-after-entries.txt" 20
            fi
        fi
        if [ "$MD_HAS_REG" -eq 1 ]; then
            cmp -s "$OUT_DIR/reg-$tag-before.entries" "$OUT_DIR/reg-$tag-after.entries" ||
                test_result_record FAIL "$tag: the CPUSS register list changed across the CPU$c hotplug cycle"
        fi
        cy=$((cy + 1))
    done
done

rc=0
memdump_kernel_faults "$LOG_MARK" run || rc=$?
case "$rc" in
    0) log_info "The kernel logged no memory dump fault during the test" ;;
    1) test_result_record FAIL "CPU hotplug with the dump table faulted the kernel: $(head -n 1 "$OUT_DIR/kernel-faults-run.log")" ;;
    *) log_warn "Kernel log is unavailable, faults during the test were not checked" ;;
esac
test_result_finish
