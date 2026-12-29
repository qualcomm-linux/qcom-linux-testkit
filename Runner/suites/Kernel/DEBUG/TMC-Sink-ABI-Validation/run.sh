#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the sysfs ABI of every CoreSight TMC (ETF, ETR, ETB): management
# registers, DEVID against the device name, RAM size against buffer_size,
# attribute value and error paths, ETR buffer mode selection and sink
# enable/disable cycling. Every attribute this test writes is restored.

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
. "$TOOLS/coresight_common.sh"

TESTNAME="TMC-Sink-ABI-Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CS_DEVICES="${CS_DEVICES:-/sys/bus/coresight/devices}"
CYCLES=5
MGMT_ATTRS="rsz sts rrp rwp trg ctl ffsr ffcr mode pscr devid dba axictl authstatus"

usage() {
    cat <<EOF2
Usage: $0 [--cycles N] [--help]

  --cycles N  enable_sink 1/0 cycles per TMC with sink control (default $CYCLES)
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --cycles)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--cycles needs a value"
            CYCLES=$2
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
case "$CYCLES" in
    ''|*[!0-9]*) test_result_finish FAIL "--cycles must be a positive integer, got '$CYCLES'" ;;
esac
[ "$CYCLES" -ge 1 ] || test_result_finish FAIL "--cycles must be at least 1, got '$CYCLES'"

[ -d "$CS_DEVICES" ] ||
    test_result_finish SKIP "No runtime CoreSight bus at $CS_DEVICES, the kernel needs CONFIG_CORESIGHT and the device tree a TMC"
[ "$(id -u)" -eq 0 ] ||
    test_result_finish SKIP "Writing TMC sysfs attributes needs root"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
RESTORE_LIST="$OUT_DIR/restore.txt"
: >"$RESTORE_LIST" || test_result_finish FAIL "Cannot write $RESTORE_LIST"
ERR="$OUT_DIR/write-error.txt"

# cleanup: restore every attribute this test changed.
# shellcheck disable=SC2317
cleanup() {
    if ! coresight_restore_attrs "$RESTORE_LIST"; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "TMC ABI validation interrupted, inspect $OUT_DIR"' HUP INT TERM

# save_attr <attribute>: remember the current value before the first change.
save_attr() {
    coresight_save_attr "$RESTORE_LIST" "$1" || log_warn "Could not save $1 for restoration"
}

# expect_accept <label> <attribute> <value> <expected-readback>
expect_accept() {
    save_attr "$2"
    if coresight_try_write "$2" "$3" "$ERR"; then
        ea_rb=$(cat "$2" 2>/dev/null)
        log_info "  write $label_dev/${2##*/}='$3' accepted, readback '$ea_rb' (expect '$4')"
        if [ "$ea_rb" = "$4" ]; then
            test_result_record PASS "$1: wrote '$3', read back '$ea_rb'"
        else
            test_result_record FAIL "$1: wrote '$3' but read back '$ea_rb', expected '$4'"
        fi
    else
        test_result_record FAIL "$1: a valid write of '$3' was rejected: $(cat "$ERR")"
    fi
}

# expect_reject <label> <attribute> <value>
expect_reject() {
    er_before=$(cat "$2" 2>/dev/null)
    save_attr "$2"
    if coresight_try_write "$2" "$3" "$ERR"; then
        test_result_record FAIL "$1: the invalid value '$3' was accepted (value before '$er_before', now '$(cat "$2" 2>/dev/null)')"
        return 0
    fi
    er_after=$(cat "$2" 2>/dev/null)
    log_info "  write $label_dev/${2##*/}='$3' rejected: $(cat "$ERR"); value '$er_before' -> '$er_after'"
    if [ "$er_before" = "$er_after" ]; then
        test_result_record PASS "$1: invalid '$3' rejected and the value stayed '$er_after'"
    else
        test_result_record FAIL "$1: invalid '$3' was rejected but the value changed from '$er_before' to '$er_after'"
    fi
}

LOG_MARK=$(kernel_log_mark || printf '0\n')

if ! coresight_tmc_devices "$CS_DEVICES" >"$OUT_DIR/tmc-devices.txt"; then
    test_result_finish SKIP "No CoreSight TMC (no */mgmt/devid) is registered under $CS_DEVICES: the device tree has no enabled TMC or CONFIG_CORESIGHT_LINK_AND_SINK_TMC is off"
fi
log_info "TMC devices: $(sed 's#.*/##' "$OUT_DIR/tmc-devices.txt" | tr '\n' ' ') cycles=$CYCLES"

n_dev=0
while IFS= read -r dev; do
    [ -n "$dev" ] || continue
    n_dev=$((n_dev + 1))
    name=${dev##*/}
    label_dev=$name
    log_info "[TMC] $name"

    # 1. Management registers: present, hex, and the DEVID type agrees
    # with the device name.
    miss=""
    n_mgmt=0
    for a in $MGMT_ATTRS; do
        n_mgmt=$((n_mgmt + 1))
        v=""
        read -r v 2>/dev/null <"$dev/mgmt/$a" || v=""
        case "$v" in
            0x[0-9a-fA-F]*) printf '  mgmt/%s=%s\n' "$a" "$v" ;;
            *) miss="$miss $a(${v:-unreadable})"; printf '  mgmt/%s=<%s>\n' "$a" "${v:-unreadable}" ;;
        esac
    done
    if [ -z "$miss" ]; then
        test_result_record PASS "$name: all $n_mgmt mgmt registers read as hex numbers"
    else
        test_result_record FAIL "$name: mgmt registers not readable as 0x hex:$miss"
    fi
    ctype=$(coresight_tmc_config_type "$dev") || ctype=""
    case "$name" in
        *etr*) want=etr ;;
        *etf*) want=etf ;;
        *etb*) want=etb ;;
        *) want="" ;;
    esac
    if [ -z "$ctype" ]; then
        test_result_record FAIL "$name: mgmt/devid is unreadable so the TMC type cannot be decoded"
    elif [ -z "$want" ]; then
        log_info "  $name has no etr/etf/etb in its name, DEVID decodes as $ctype"
    elif [ "$ctype" = "$want" ]; then
        test_result_record PASS "$name: DEVID CONFIGTYPE decodes as $ctype, matching the device name"
    else
        test_result_record FAIL "$name: DEVID CONFIGTYPE decodes as $ctype but the device name says $want"
    fi

    # 2. RAM size and buffer_size.
    rsz=$(cat "$dev/mgmt/rsz" 2>/dev/null)
    bsz=$(cat "$dev/buffer_size" 2>/dev/null)
    log_info "  rsz=$rsz words buffer_size=$bsz"
    case "$rsz" in
        0x[0-9a-fA-F]*) rsz_ok=1 ;;
        *) rsz_ok=0 ;;
    esac
    if [ "$rsz_ok" -eq 0 ] || [ $((rsz)) -le 0 ]; then
        test_result_record FAIL "$name: mgmt/rsz='$rsz' is not a positive RAM size"
    elif [ "$ctype" = etf ] || [ "$ctype" = etb ]; then
        if [ -n "$bsz" ] && [ $((bsz)) -eq $((rsz * 4)) ]; then
            test_result_record PASS "$name: buffer_size $bsz equals mgmt/rsz $rsz words x 4 bytes"
        else
            test_result_record FAIL "$name: buffer_size '$bsz' differs from mgmt/rsz $rsz words x 4 = $((rsz * 4)) bytes"
        fi
    else
        test_result_record PASS "$name: mgmt/rsz $rsz words (hardware RAM, the ETR buffer is system memory of $bsz bytes)"
    fi

    # 3. Read-only management registers reject writes.
    rsz_before=$(cat "$dev/mgmt/rsz")
    if coresight_try_write "$dev/mgmt/rsz" 0x10 "$ERR"; then
        test_result_record FAIL "$name: a write to the read-only mgmt/rsz was accepted"
    elif [ "$(cat "$dev/mgmt/rsz")" = "$rsz_before" ]; then
        test_result_record PASS "$name: write to read-only mgmt/rsz rejected ($(cat "$ERR")), value unchanged"
    else
        test_result_record FAIL "$name: mgmt/rsz changed after a rejected write"
    fi

    # 4. trigger_cntr (hex, kstrtoul base 16).
    if [ -e "$dev/trigger_cntr" ]; then
        expect_accept "$name trigger_cntr" "$dev/trigger_cntr" 0x10 0x10
        expect_accept "$name trigger_cntr" "$dev/trigger_cntr" 0 0x0
        expect_reject "$name trigger_cntr" "$dev/trigger_cntr" zz
        expect_reject "$name trigger_cntr" "$dev/trigger_cntr" -1
    else
        test_result_record FAIL "$name: trigger_cntr attribute is missing"
    fi

    # 5. stop_on_flush (u8, kstrtou8 base 0).
    if [ -e "$dev/stop_on_flush" ]; then
        expect_accept "$name stop_on_flush" "$dev/stop_on_flush" 1 0x1
        expect_accept "$name stop_on_flush" "$dev/stop_on_flush" 0 0x0
        expect_reject "$name stop_on_flush" "$dev/stop_on_flush" 300
        expect_reject "$name stop_on_flush" "$dev/stop_on_flush" abc
    else
        test_result_record FAIL "$name: stop_on_flush attribute is missing"
    fi

    # 6. buffer_size: ETR only; the ETF/ETB driver path returns -EPERM.
    if [ "$ctype" = etr ] && [ -z "$bsz" ]; then
        test_result_record FAIL "$name: ETR buffer_size is unreadable (empty)"
    elif [ "$ctype" = etr ]; then
        cur=$((bsz))
        page=$(getconf PAGESIZE 2>/dev/null || printf '4096\n')
        new=$((cur + page))
        expect_accept "$name buffer_size" "$dev/buffer_size" "$(printf '%#x' "$new")" "$(printf '%#x' "$new")"
        expect_reject "$name buffer_size" "$dev/buffer_size" "$(printf '%#x' $((new + 1)))"
        expect_reject "$name buffer_size" "$dev/buffer_size" xyz
        expect_accept "$name buffer_size restore" "$dev/buffer_size" "$bsz" "$bsz"
    elif [ -e "$dev/buffer_size" ]; then
        expect_reject "$name buffer_size ($ctype is not an ETR)" "$dev/buffer_size" "$(printf '%#x' $((bsz + 4096)))"
    fi

    # 7. ETR buffer mode selection.
    if [ -e "$dev/buf_modes_available" ]; then
        modes=$(cat "$dev/buf_modes_available")
        cur_mode=$(cat "$dev/buf_mode_preferred" 2>/dev/null)
        log_info "  buf_modes_available='$modes' buf_mode_preferred='$cur_mode'"
        case " $modes " in
            *" auto "*) has_auto=1 ;;
            *) has_auto=0 ;;
        esac
        case " $modes " in
            *" flat "*) has_flat=1 ;;
            *) has_flat=0 ;;
        esac
        if [ "$has_auto" -eq 1 ] && [ "$has_flat" -eq 1 ]; then
            test_result_record PASS "$name: buf_modes_available lists auto and flat ($modes)"
        else
            test_result_record FAIL "$name: buf_modes_available '$modes' lacks the always-supported auto and flat modes"
        fi
        if [ "$cur_mode" = resrv ]; then
            # Leaving resrv cannot be undone without invalidating the reserved
            # crash data, so no mode is written on this ETR.
            test_result_record SKIP "$name: buf_mode_preferred is resrv, mode writes not made because resrv cannot be restored without invalidating reserved crash data"
        else
            for m in $modes; do
                # resrv selection invalidates reserved crash data, not exercised.
                [ "$m" = resrv ] && continue
                expect_accept "$name buf_mode_preferred" "$dev/buf_mode_preferred" "$m" "$m"
            done
        fi
        expect_reject "$name buf_mode_preferred" "$dev/buf_mode_preferred" bogus
        for m in tmc-sg catu resrv; do
            case " $modes " in
                *" $m "*) ;;
                *) expect_reject "$name buf_mode_preferred (mode $m not offered)" "$dev/buf_mode_preferred" "$m" ;;
            esac
        done
    elif [ "$ctype" = etr ]; then
        test_result_record FAIL "$name: an ETR must export buf_modes_available"
    fi

    # 8. Sink control: invalid write rejected, enable/disable cycles.
    if [ -e "$dev/enable_sink" ]; then
        orig=$(cat "$dev/enable_sink")
        expect_reject "$name enable_sink" "$dev/enable_sink" abc
        save_attr "$dev/enable_sink"
        i=1
        bad=""
        while [ "$i" -le "$CYCLES" ]; do
            if coresight_write "$dev/enable_sink" 1 && coresight_write "$dev/enable_sink" 0; then
                :
            else
                bad="$i"
                break
            fi
            i=$((i + 1))
        done
        if [ -z "$bad" ]; then
            test_result_record PASS "$name: $CYCLES enable_sink 1/0 cycles each read back 1 then 0 (initial $orig)"
        else
            test_result_record FAIL "$name: enable_sink cycle $bad did not read back 1 then 0: $(cat "$ERR" 2>/dev/null) now '$(cat "$dev/enable_sink")'"
        fi
    else
        log_info "  $name has no enable_sink (a link-only TMC), sink control not exercised"
    fi
done <"$OUT_DIR/tmc-devices.txt"

# 9. Kernel log and driver state.
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        log_info "Kernel faults:"
        head -n 20 "$OUT_DIR/kernel-faults.log"
        test_result_record FAIL "The kernel logged CoreSight faults during the TMC attribute checks, first: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    else
        test_result_record PASS "No CoreSight fault in the kernel log during the TMC attribute checks"
    fi
else
    test_result_record SKIP "Kernel log unavailable (dmesg missing or unreadable), the CoreSight fault check was not made"
fi
still=$(coresight_tmc_devices "$CS_DEVICES" | wc -l)
if [ "$still" -eq "$n_dev" ]; then
    test_result_record PASS "All $n_dev TMC devices are still registered"
else
    test_result_record FAIL "$n_dev TMC devices before the checks, $still after"
fi

test_result_finalize || exit 1
exit 0
