#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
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
    echo "[ERROR] Could not find init_env" >&2
    exit 1
fi

if [ -z "$__INIT_ENV_LOADED" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
fi

# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_coresight_binding.sh"

TESTNAME="CoreSight-Driver-Binding-Validation"
res_file="./$TESTNAME.res"
OUT_DIR="$PWD/results/$TESTNAME"

EXCLUDE_CSDEV='^arm,coresight-cpu-debug$'
LOAD_MODULES=1
REQUIRED=0
LOADED_MODULES=""

usage() {
    cat <<USAGE
Usage: $0 [--exclude-csdev REGEX] [--load-modules 0|1] [--required 0|1]
  --exclude-csdev REGEX  compatibles that bind a driver but register no
                         coresight-bus device (default: $EXCLUDE_CSDEV)
  --load-modules 0|1     modprobe the modalias of unbound devices, then re-check;
                         modules loaded here are removed again (default 1)
  --required 0|1         FAIL instead of SKIP when no CoreSight node exists
Debug build only. Results: $res_file and $OUT_DIR
USAGE
}

test_result_init "$TESTNAME" "$res_file" || exit 1
trap 'test_result_finalize FAIL "interrupted by signal"; exit 1' HUP INT TERM

need_val() {
    [ $# -ge 2 ] || { usage; test_result_finish FAIL "option $1 needs a value"; }
}

while [ $# -gt 0 ]; do
    case "$1" in
        --exclude-csdev) need_val "$@"; EXCLUDE_CSDEV="$2"; shift 2 ;;
        --load-modules) need_val "$@"; LOAD_MODULES="$2"; shift 2 ;;
        --required) need_val "$@"; REQUIRED="$2"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "help requested, nothing run" ;;
        *) usage; test_result_finish FAIL "unknown or incomplete option: $1" ;;
    esac
done
case "$LOAD_MODULES$REQUIRED" in
    [01][01]) ;;
    *) test_result_finish FAIL "--load-modules and --required take 0 or 1 (got '$LOAD_MODULES' '$REQUIRED')" ;;
esac

cleanup_modules() {
    cm_rc=0
    for cm_m in $LOADED_MODULES; do
        if ! rmmod "$cm_m" 2>/dev/null && grep -q "^$cm_m " /proc/modules 2>/dev/null; then
            log_warn "could not unload module $cm_m loaded by this test"
            cm_rc=1
        fi
    done
    LOADED_MODULES=""
    return $cm_rc
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup_modules

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR" || test_result_finish FAIL "cannot create evidence directory $OUT_DIR"
log_info "Selection: exclude-csdev='$EXCLUDE_CSDEV' load-modules=$LOAD_MODULES required=$REQUIRED"
log_info "Environment: kernel=$(uname -r 2>/dev/null) machine=$(tr -d '\0' </proc/device-tree/compatible 2>/dev/null | head -c 120)"

csb_precheck "$OUT_DIR" "$EXCLUDE_CSDEV"
rc=$?
case "$rc" in
    0) ;;
    1|2) test_result_finish_unavailable "$REQUIRED" "$CSB_REASON" ;;
    *) test_result_finish FAIL "$CSB_REASON" ;;
esac

# Case 1: inventory
en_count=$(awk -F '|' '$3 == 1' "$OUT_DIR/nodes.lst" | wc -l | tr -d ' ')
dis_count=$(awk -F '|' '$3 != 1' "$OUT_DIR/nodes.lst" | wc -l | tr -d ' ')
cs_count=$(wc -l <"$OUT_DIR/csdevs.lst" | tr -d ' ')
test_result_record PASS "inventory: $en_count enabled and $dis_count disabled CoreSight node(s), $cs_count coresight-bus device(s)"

# Optional recovery for modules that are not autoloaded (tpda/ctcu on debug images).
if [ "$LOAD_MODULES" -eq 1 ]; then
    before=$(awk '{ print $1 }' /proc/modules 2>/dev/null | sort)
    awk -F '|' '$1 == "UNBOUND" { print $5 "|" $4 }' "$OUT_DIR/binding.tsv" | while IFS='|' read -r bus dev; do
        alias_file="${CSB_BUS_ROOT:-/sys/bus}/$bus/devices/$dev/modalias"
        if [ ! -r "$alias_file" ]; then
            log_info "modprobe skipped for $dev: no readable modalias at $alias_file"
            continue
        fi
        mp_alias=$(cat "$alias_file")
        mp_out=$(modprobe -q "$mp_alias" 2>&1)
        mp_rc=$?
        log_info "modprobe $mp_alias ($dev) rc=$mp_rc ${mp_out:+output: $mp_out}"
    done
    after=$(awk '{ print $1 }' /proc/modules 2>/dev/null | sort)
    LOADED_MODULES=$(printf '%s\n%s\n' "$before" "$after" | sort | uniq -u | tr '\n' ' ')
    log_info "modules loaded by --load-modules: ${LOADED_MODULES:-none}; loaded modules now: $(awk '{ printf "%s ", $1 }' /proc/modules 2>/dev/null | head -c 600)"
    sleep 1
    csb_snapshot "$OUT_DIR" "$EXCLUDE_CSDEV" || test_result_record FAIL "devicetree became unreadable after module load"
fi

csb_print_table "$OUT_DIR"

# Cases 2-6: per-node state machine
cnt() { awk -F '|' -v s="$1" '$1 == s' "$OUT_DIR/binding.tsv" | wc -l | tr -d ' '; }
report_state() {
    # <state> <title> <hint>
    rs_n=$(cnt "$1")
    if [ "$rs_n" -eq 0 ]; then
        test_result_record PASS "$2: none"
        return 0
    fi
    awk -F '|' -v s="$1" '$1 == s { print $2 "|" $3 "|" $4 "|" $5 "|" $6 "|" $7 }' "$OUT_DIR/binding.tsv" |
    while IFS='|' read -r node compat dev bus drv cs; do
        printf '[FAIL] %s: node=%s compatible=%s device=%s bus=%s driver=%s coresight-device=%s\n' "$2" "$node" "$compat" "$dev" "$bus" "$drv" "$cs"
    done
    rs_list=$(awk -F '|' -v s="$1" '$1 == s { printf "%s(%s) ", $2, $3 }' "$OUT_DIR/binding.tsv" | sed 's#/[^ ]*/##g')
    test_result_record FAIL "$2: $rs_n node(s) [$rs_list] $3"
}
report_state NO_DEVICE "enabled node has no platform/AMBA device" "no device was created for the node: parent bus not probed or AMBA ID/clock failure"
report_state UNBOUND "enabled node's device has no bound driver" "driver missing in the kernel or probe failed; if the driver is a module it is not autoloaded on debug images (rerun with --load-modules 1)"
report_state NO_CSDEV "driver bound but no coresight-bus device with matching fwnode" "driver probed without coresight_register(), or registered under another parent"
report_state DISABLED_WITH_CSDEV "disabled node has a coresight-bus device" "kernel registered a device for a node the devicetree marks disabled"

dup=$(cnt DUP_CSDEV)
if [ "$dup" -gt 0 ]; then
    log_warn "$dup node(s) register more than one coresight-bus device: $(awk -F '|' '$1 == "DUP_CSDEV" { print $2 "=" $7 }' "$OUT_DIR/binding.tsv" | tr '\n' ' ')"
fi
exempt=$(cnt NOCS_EXEMPT)
[ "$exempt" -eq 0 ] || log_info "$exempt bound node(s) exempt from the coresight-device check by --exclude-csdev"
ok_n=$(awk -F '|' '$1 == "OK" || $1 == "DUP_CSDEV" || $1 == "NOCS_EXEMPT"' "$OUT_DIR/binding.tsv" | wc -l | tr -d ' ')
if [ "$ok_n" -eq "$en_count" ]; then
    test_result_record PASS "all $en_count enabled node(s) have a bound driver and a coresight-bus device with matching fwnode"
else
    log_info "$ok_n of $en_count enabled node(s) fully bound"
fi

# Case 7: coresight-bus devices not backed by an enabled CoreSight node
csb_orphans "$OUT_DIR" >"$OUT_DIR/orphans.txt"
if [ -s "$OUT_DIR/orphans.txt" ]; then
    log_warn "coresight-bus device(s) without a matching CoreSight-compatible enabled node: $(tr '\n' ';' <"$OUT_DIR/orphans.txt")"
else
    log_info "no orphan coresight-bus devices"
fi

# Case 8: deferred probe list (debugfs, optional)
deferred=""
if [ -r "${CSB_DEFERRED_FILE:-/sys/kernel/debug/devices_deferred}" ]; then
    deferred=$(cat "${CSB_DEFERRED_FILE:-/sys/kernel/debug/devices_deferred}" 2>/dev/null)
fi
dev_re=$(csb_device_regex "$OUT_DIR")
if [ -n "$dev_re" ] && [ -n "$deferred" ]; then
    printf '%s\n' "$deferred" | grep -E "^($dev_re)([[:space:]]|$)" >"$OUT_DIR/deferred.txt" || true
    if [ -s "$OUT_DIR/deferred.txt" ]; then
        cat "$OUT_DIR/deferred.txt"
        test_result_record FAIL "CoreSight device(s) still on the deferred-probe list: $(tr '\n' ';' <"$OUT_DIR/deferred.txt")"
    else
        test_result_record PASS "no CoreSight device on the deferred-probe list"
    fi
else
    log_info "deferred-probe list not readable (debugfs unmounted?) or no device names: check skipped"
fi

# Case 9: boot-log probe failures
get_kernel_log >"$OUT_DIR/kernel.log" 2>/dev/null
if [ -s "$OUT_DIR/kernel.log" ]; then
    if csb_boot_log_failures "$OUT_DIR/kernel.log" "$OUT_DIR/probe_failures.log" "$dev_re"; then
        head -n 20 "$OUT_DIR/probe_failures.log"
        test_result_record FAIL "kernel log has $(wc -l <"$OUT_DIR/probe_failures.log" | tr -d ' ') CoreSight probe failure line(s); first: $(head -n 1 "$OUT_DIR/probe_failures.log")"
    else
        test_result_record PASS "kernel log ($(wc -l <"$OUT_DIR/kernel.log" | tr -d ' ') lines) has no CoreSight probe failure"
    fi
else
    test_result_record SKIP "kernel log unreadable (dmesg_restrict or no dmesg): probe-failure scan not run"
fi

if [ "$TEST_RESULT_PASS_COUNT" -gt 1 ] || [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
    test_result_finish
fi
test_result_finish SKIP "no verifiable CoreSight binding check completed"
