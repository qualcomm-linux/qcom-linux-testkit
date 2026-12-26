#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Debug build validation of the TPDM sysfs ABI error and boundary paths:
# reset_dataset and integration_test accept only their documented values,
# dsb_mode and cmb_mode reject out-of-mask values without changing state, and
# integration_test is refused while the TPDM is disabled. The enabled-state
# checks run on the TPDMs that feed a TPDA input, through the sink their path
# reaches, chosen from the topology without trial enables. Each attribute is
# restored afterwards.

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
. "$TOOLS/coresight_helper.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/coresight_common.sh"

TESTNAME="TPDM-Attribute-Negative"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
mkdir -p "$OUT_DIR" || test_result_finish FAIL "Cannot create $OUT_DIR"
CS_DEVICES="${CS_BASE:-/sys/bus/coresight/devices}"

usage() {
    cat <<EOT
Usage: $0 [--help]

Debug build validation of TPDM sysfs negative and boundary paths. Takes no
options. SKIPs when no TPDM with enable_source exists.
EOT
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

RESTORE_FILE="$OUT_DIR/restore.list"
: >"$RESTORE_FILE"

# shellcheck disable=SC2317 # Invoked through TEST_RESULT_CLEANUP and the EXIT trap.
cleanup() {
    reset_devices
    # Restore attributes in recorded order: "<file> <value>" per line.
    cleanup_rc=0
    while read -r rf rv; do
        [ -n "$rf" ] || continue
        if ! printf '%s\n' "$rv" >"$rf" 2>/dev/null; then
            log_warn "Could not restore $rf to $rv"
            cleanup_rc=1
        fi
    done <"$RESTORE_FILE"
    coresight_module_unload || log_warn "The coresight-tpda module loaded by this test is still in use"
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "TPDM attribute negative test interrupted"' HUP INT TERM

# expect_reject <file> <value> <label>: the write must fail.
expect_reject() {
    er_file=$1
    er_val=$2
    er_label=$3
    if printf '%s\n' "$er_val" 2>"$OUT_DIR/werr.txt" >"$er_file"; then
        test_result_record FAIL "$er_label: write '$er_val' to $er_file was accepted, expected rejection (EINVAL)"
        return 1
    fi
    log_info "  $er_label: write '$er_val' rejected as expected ($(tr '\n' ' ' <"$OUT_DIR/werr.txt"))"
    return 0
}

# expect_accept <file> <value> <label>: write must succeed and read back equal.
expect_accept() {
    ea_file=$1
    ea_val=$2
    ea_label=$3
    ea_expect=${4:-$ea_val}
    if ! printf '%s\n' "$ea_val" 2>"$OUT_DIR/werr.txt" >"$ea_file"; then
        test_result_record FAIL "$ea_label: valid write '$ea_val' to $ea_file failed ($(tr '\n' ' ' <"$OUT_DIR/werr.txt"))"
        return 1
    fi
    ea_back=$(cat "$ea_file" 2>/dev/null)
    log_info "  $ea_label: wrote '$ea_val' readback '$ea_back'"
    if [ "$ea_back" != "$ea_expect" ]; then
        test_result_record FAIL "$ea_label: readback '$ea_back' differs from expected '$ea_expect' after writing '$ea_val' in $ea_file"
        return 1
    fi
    return 0
}

# The mode attributes print their value in hex without a prefix while the
# store parses base 0, so the original is restored as 0x<readback>.
CM_PRESENT=0
# check_mode_attr <tpdm-dir> <attr> <valid-value> <invalid-value...>
# CM_EXTRA lists additional "written:expected-readback" accepted pairs.
check_mode_attr() {
    cm_dir=$1
    cm_attr=$2
    cm_valid=$3
    shift 3
    cm_file="$cm_dir/$cm_attr"
    cm_name=$(basename "$cm_dir")
    cm_ok=1
    if [ ! -f "$cm_file" ]; then
        log_info "  $cm_name/$cm_attr not present, skipped"
        return 0
    fi
    CM_PRESENT=$((CM_PRESENT + 1))
    cm_orig=$(cat "$cm_file" 2>/dev/null)
    if [ -z "$cm_orig" ]; then
        log_warn "$cm_name/$cm_attr: original value unreadable, attribute skipped (cannot restore)"
        CM_PRESENT=$((CM_PRESENT - 1))
        return 0
    fi
    printf '%s 0x%s\n' "$cm_file" "$cm_orig" >>"$RESTORE_FILE"
    expect_accept "$cm_file" "$cm_valid" "$cm_name/$cm_attr" || cm_ok=0
    for cm_pair in ${CM_EXTRA:-}; do
        expect_accept "$cm_file" "${cm_pair%%:*}" "$cm_name/$cm_attr" "${cm_pair#*:}" || cm_ok=0
        printf '%s\n' "$cm_valid" >"$cm_file" 2>/dev/null
    done
    for cm_bad in "$@"; do
        expect_reject "$cm_file" "$cm_bad" "$cm_name/$cm_attr" || cm_ok=0
        cm_now=$(cat "$cm_file" 2>/dev/null)
        if [ "$cm_now" != "$cm_valid" ]; then
            test_result_record FAIL "$cm_name/$cm_attr: rejected write '$cm_bad' changed value from '$cm_valid' to '$cm_now'"
            cm_ok=0
        fi
    done
    if ! printf '0x%s\n' "$cm_orig" >"$cm_file" 2>/dev/null; then
        test_result_record FAIL "$cm_name/$cm_attr: could not restore original '$cm_orig'"
        cm_ok=0
    fi
    if [ "$cm_ok" -eq 1 ]; then
        test_result_record PASS "$cm_name/$cm_attr: valid value accepted, invalid values rejected with state unchanged"
    fi
}

log_info "Selection: CoreSight devices under $CS_DEVICES"
[ -d "$CS_DEVICES" ] || test_result_finish SKIP "No CoreSight bus at $CS_DEVICES; CONFIG_CORESIGHT not enabled or driver absent"

tpdm_list=""
for p in "$CS_DEVICES"/tpdm* "$CS_DEVICES"/coresight-tpdm*; do
    [ -d "$p" ] || continue
    case "$(basename "$p")" in
        *tpdm-turing-llm*) continue ;;
    esac
    [ -f "$p/enable_source" ] || continue
    tpdm_list="$tpdm_list $p"
done
[ -n "$tpdm_list" ] || test_result_finish SKIP "No TPDM device with enable_source under $CS_DEVICES; TPDM absent from DT or driver not enabled"
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "The TPDM sysfs attribute checks write CoreSight controls and need root"
log_info "TPDMs:$tpdm_list"

# A TPDM enables only when its output connection reaches the activated sink.
# The TPDA driver is a module that debug images do not autoload, so it is
# loaded first; the TPDMs and sink come from the topology, not from enabling
# every TPDM through every sink. Only TPDMs feeding a TPDA input with no
# TraceNoC downstream are enabled: enabling TPDMs routed through a TraceNoC
# one after another has reset glymur and sm8750.
prep_rc=0
coresight_tpdm_enable_prepare "$CS_DEVICES" /dev "$OUT_DIR" || prep_rc=$?
[ -z "$CORESIGHT_TPDM_NOTE" ] || log_info "TPDA driver: $CORESIGHT_TPDM_NOTE"
log_file_with_label tpdm-routes "$OUT_DIR/tpdm-routes.txt" 64
log_file_with_label tpdm-excluded "$OUT_DIR/tpdm-excluded.txt" 64
# Without an enabled TPDM the enabled-state checks cannot run; a missing TPDA
# device or sink path is a FAIL after the disabled-state checks.

DMESG_DIR="$OUT_DIR/dmesg"
scan_dmesg_errors "$DMESG_DIR" 'tpdm|coresight' || true
base_err=0
[ -f "$DMESG_ERRORS" ] && base_err=$(wc -l <"$DMESG_ERRORS" | tr -d ' ')
log_info "Baseline tpdm/coresight kernel error lines: $base_err (dmesg access: ${DMESG_ACCESS_STATUS:-unknown})"

TPDM_OK_LIST=""
have_sink=0
sink=""
sink_name=""
if [ "$prep_rc" -eq 0 ]; then
    sink=$CORESIGHT_TPDM_SINK
    sink_name=${sink##*/}
    have_sink=1
    while read -r rt_tpdm _rt_rest; do
        TPDM_OK_LIST="$TPDM_OK_LIST $CS_DEVICES/$rt_tpdm"
    done <"$OUT_DIR/tpdm-routes.txt"
    log_info "Selected sink: $sink_name at $sink, reached by$TPDM_OK_LIST"
else
    log_info "$CORESIGHT_TPDM_REASON (see tpdm-excluded above); running the disabled-state checks only"
fi
reset_devices
if [ "$have_sink" -eq 1 ]; then
    if ! set_sink_state "$sink" "$sink_name" 1; then
        test_result_finish FAIL "Cannot enable $sink_name sink before the TPDM attribute checks"
    fi
    printf '%s 0\n' "$sink/enable_sink" >>"$RESTORE_FILE"
fi

nopath=0
for tp in $tpdm_list; do
    tn=$(basename "$tp")
    log_info "--- $tn ---"
    # The device must be disabled at start.
    reset_devices
    if [ "$have_sink" -eq 1 ]; then
        set_sink_state "$sink" "$sink_name" 1 || true
    fi

    # Disabled state: integration_test needs an enabled TPDM (-EINVAL).
    if [ -f "$tp/integration_test" ]; then
        if printf '1\n' >"$tp/integration_test" 2>/dev/null; then
            test_result_record FAIL "$tn/integration_test: write '1' accepted while TPDM disabled, driver returns EINVAL when not enabled"
        else
            test_result_record PASS "$tn/integration_test: refused while disabled"
        fi
    fi

    # Saved so the reset_dataset step below, which clears the datasets, can be undone.
    dsb_save=$(cat "$tp/dsb_mode" 2>/dev/null)
    cmb_save=$(cat "$tp/cmb_mode" 2>/dev/null)

    # Mode attributes: dsb_mode mask is a small bit field, cmb_mode is 1 bit.
    check_mode_attr "$tp" cmb_mode 1 2 3 abc -1 0x10
    check_mode_attr "$tp" cmb_mode 0 2 xyz
    CM_EXTRA="5:5 0x1ff:1ff 511:1ff"
    check_mode_attr "$tp" dsb_mode 0 0x200 0xffffffff abc -1
    CM_EXTRA=""

    # Enabled state: integration_test accepts only 1 and 2. Only TPDMs whose
    # TPDA path reaches the selected sink are enabled; the others are listed
    # with the topology reason.
    case " $TPDM_OK_LIST " in
        *" $tp "*) ;;
        *)
            nopath=$((nopath + 1))
            log_info "$tn: enabled-state checks not run, $(grep "^$tn:" "$OUT_DIR/tpdm-excluded.txt" | head -n 1)"
            continue
            ;;
    esac
    if ! echo 1 2>"$OUT_DIR/werr.txt" >"$tp/enable_source" || [ "$(cat "$tp/enable_source" 2>/dev/null)" != "1" ]; then
        test_result_record FAIL "$tn: enable_source did not read back 1 after enabling with $sink_name sink ($(cat "$OUT_DIR/werr.txt"))"
        continue
    fi
    if [ -f "$tp/integration_test" ]; then
        it_ok=1
        for v in 1 2; do
            if ! printf '%s\n' "$v" 2>"$OUT_DIR/werr.txt" >"$tp/integration_test"; then
                test_result_record FAIL "$tn/integration_test: valid value $v rejected while enabled ($(cat "$OUT_DIR/werr.txt"))"
                it_ok=0
            fi
        done
        for v in 0 3 abc -1 ""; do
            expect_reject "$tp/integration_test" "$v" "$tn/integration_test" || it_ok=0
        done
        [ "$it_ok" -eq 1 ] && test_result_record PASS "$tn/integration_test: only 1 and 2 accepted while enabled"
    fi
    if [ -f "$tp/reset_dataset" ]; then
        rd_ok=1
        for v in 0 2 abc -1; do
            expect_reject "$tp/reset_dataset" "$v" "$tn/reset_dataset" || rd_ok=0
        done
        if ! printf '1\n' 2>"$OUT_DIR/werr.txt" >"$tp/reset_dataset"; then
            test_result_record FAIL "$tn/reset_dataset: valid value 1 rejected ($(cat "$OUT_DIR/werr.txt"))"
            rd_ok=0
        fi
        [ "$rd_ok" -eq 1 ] && test_result_record PASS "$tn/reset_dataset: only 1 accepted"
        # reset_dataset clears the DSB/CMB configuration: put the saved modes back.
        for rs in dsb_mode:"$dsb_save" cmb_mode:"$cmb_save"; do
            if [ -n "${rs#*:}" ] && [ -f "$tp/${rs%%:*}" ]; then
                if ! printf '0x%s\n' "${rs#*:}" >"$tp/${rs%%:*}" 2>/dev/null; then
                    test_result_record FAIL "$tn/${rs%%:*}: could not restore '${rs#*:}' after reset_dataset"
                fi
            fi
        done
    fi
    echo 0 >"$tp/enable_source" 2>/dev/null
    state=$(cat "$tp/enable_source" 2>/dev/null)
    if [ "$state" = "1" ]; then
        test_result_record FAIL "$tn: enable_source still 1 after disable"
    fi
done

if [ "$prep_rc" -eq 1 ]; then
    test_result_record SKIP "$CORESIGHT_TPDM_REASON, see tpdm-excluded above; integration_test/reset_dataset enabled-state checks not run"
elif [ "$prep_rc" -ne 0 ]; then
    test_result_record FAIL "$CORESIGHT_TPDM_REASON, see tpdm-excluded above; integration_test/reset_dataset enabled-state checks could not run"
elif [ "$nopath" -gt 0 ]; then
    log_info "Enabled-state checks ran on $(printf '%s\n' "$TPDM_OK_LIST" | wc -w | tr -d ' ') TPDM(s); $nopath TPDM(s) are not enabled by this test (see tpdm-excluded above)"
fi
if [ "$CM_PRESENT" -eq 0 ]; then
    test_result_record SKIP "No TPDM exposes dsb_mode or cmb_mode; mode-attribute checks not covered"
else
    log_info "Mode attributes checked: $CM_PRESENT"
fi

scan_dmesg_errors "$DMESG_DIR" 'tpdm|coresight' || true
end_err=0
[ -f "$DMESG_ERRORS" ] && end_err=$(wc -l <"$DMESG_ERRORS" | tr -d ' ')
log_info "Final tpdm/coresight kernel error lines: $end_err (baseline $base_err, dmesg access: ${DMESG_ACCESS_STATUS:-unknown})"
if [ "$end_err" -gt "$base_err" ]; then
    log_info "Kernel errors (last 20 lines):"
    tail -n 20 "$DMESG_ERRORS"
    test_result_record FAIL "Kernel log gained $((end_err - base_err)) tpdm/coresight error lines during the run, see $DMESG_ERRORS"
fi

test_result_finalize
rc=$?
exit "$rc"
