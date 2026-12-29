#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# ADSP_Remoteproc_Sysfs_ABI: functional validation of the remoteproc sysfs ABI
# of every ADSP instance (drivers/remoteproc/remoteproc_sysfs.c). Never stops,
# starts or crashes the DSP; every attribute it changes is restored.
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
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_adsp_rproc.sh"

TESTNAME="ADSP_Remoteproc_Sysfs_ABI"
RES_FILE="${RES_FILE:-$SCRIPT_DIR/$TESTNAME.res}"
OUT_BASE="${OUT_BASE:-$SCRIPT_DIR/results}"
REQUIRE="${REQUIRE:-0}"
READ_REPEAT="${READ_REPEAT:-20}"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

usage() {
    echo "Usage: $0 [--require 0|1] [--read-repeat N]"
    echo "  --require 1   FAIL instead of SKIP when no ADSP remoteproc exists"
    echo "  --read-repeat N  repeated reads per attribute (default $READ_REPEAT, 1-1000)"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --require)
            [ $# -ge 2 ] || test_result_finish FAIL "--require needs a value"
            REQUIRE="$2"
            shift 2
            ;;
        --read-repeat)
            [ $# -ge 2 ] || test_result_finish FAIL "--read-repeat needs a value"
            READ_REPEAT="$2"
            shift 2
            ;;
        -h|--help)
            usage
            test_result_finish SKIP "help requested, no test run"
            ;;
        *)
            usage
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done
case "$REQUIRE" in
    0|1) ;;
    *) test_result_finish FAIL "--require must be 0 or 1, got '$REQUIRE'" ;;
esac
case "$READ_REPEAT" in
    ''|*[!0-9]*|0|0[0-9]*) test_result_finish FAIL "--read-repeat must be a positive decimal, got '$READ_REPEAT'" ;;
esac
if [ "$READ_REPEAT" -gt 1000 ]; then
    test_result_finish FAIL "--read-repeat must not exceed 1000, got $READ_REPEAT"
fi

trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

OUT_DIR=$(test_create_run_directory "$OUT_BASE/$TESTNAME") ||
    test_result_finish FAIL "cannot create evidence directory under $OUT_BASE"
# shellcheck disable=SC2034 # read by lib_adsp_rproc.sh
ARP_TMPDIR="$OUT_DIR"
LIST="$OUT_DIR/instances.txt"
log_info "Selection: require=$REQUIRE read_repeat=$READ_REPEAT evidence=$OUT_DIR"

arp_discover "$LIST"
disc_rc=$?
if [ "$disc_rc" -ne 0 ]; then
    if [ "$disc_rc" -eq 1 ] || [ ! -d "${ADSP_RPROC_ROOT:-/sys/class/remoteproc}" ]; then
        dt_has_remoteproc_fw adsp
        dt_rc=$?
        case "$dt_rc" in
            0) test_result_finish FAIL "ADSP is enabled in DT but no ADSP remoteproc is exposed in ${ADSP_RPROC_ROOT:-/sys/class/remoteproc}" ;;
            1) test_result_finish_unavailable "$REQUIRE" "no ADSP remoteproc in sysfs and no enabled ADSP in DT" ;;
            *) test_result_finish FAIL "no ADSP remoteproc in sysfs and the runtime DT could not be scanned (rc=$dt_rc)" ;;
        esac
    fi
    test_result_finish FAIL "ADSP discovery failed (rc=$disc_rc)"
fi
log_info "Discovered ADSP instances (path|name|firmware|state):"
while IFS= read -r l; do
    log_info "  $l"
done <"$LIST"

scan_dmesg_errors "$OUT_DIR/dmesg_before" "remoteproc[0-9]*|adsp|rproc" "dummy regulator"
log_info "dmesg baseline: status=${DMESG_ACCESS_STATUS:-unknown}"
BASE_STATUS="${DMESG_ACCESS_STATUS:-unknown}"

# Restore state recorded per instance. Stored in files so cleanup also works
# after an interrupt.
RESTORE="$OUT_DIR/restore.txt"
: >"$RESTORE"
cleanup() {
    rc=0
    while IFS='|' read -r rp attr val; do
        [ -n "$rp" ] || continue
        cur=$(arp_read "$rp" "$attr")
        if [ "$cur" != "$val" ]; then
            if ! arp_write "$rp" "$attr" "$val" || [ "$(arp_read "$rp" "$attr")" != "$val" ]; then
                log_fail "restore $rp/$attr to '$val' failed (now '$(arp_read "$rp" "$attr")', err=$ARP_ERR)"
                rc=1
            fi
        fi
    done <"$RESTORE"
    return "$rc"
}
# shellcheck disable=SC2034 # consumed by test_result_finalize
TEST_RESULT_CLEANUP=cleanup

# expect_rejected <inst> <path> <attr> <value> <errno> <what>
expect_rejected() {
    er_before=$(arp_read "$2" "$3")
    arp_write "$2" "$3" "$4"
    er_rc=$?
    er_after=$(arp_read "$2" "$3")
    log_info "$1: write '$4' to $3: rc=$er_rc err='$ARP_ERR' before='$er_before' after='$er_after'"
    if [ "$er_rc" -eq 0 ]; then
        test_result_record FAIL "$1: $6: write '$4' to $3 was accepted (expected $5)"
    elif ! arp_err_is "$5" ; then
        test_result_record FAIL "$1: $6: write '$4' to $3 failed with '$ARP_ERR', expected $5"
    elif [ "$er_before" != "$er_after" ]; then
        test_result_record FAIL "$1: $6: $3 changed '$er_before' -> '$er_after' despite rejected write"
    else
        test_result_record PASS "$1: $6: $3 rejects '$4' with $5, value unchanged ('$er_after')"
    fi
}

check_instance() {
    ci_path="$1"; ci_id="${1##*/}"
    ci_name=$(arp_read "$ci_path" name)
    ci_fw=$(arp_read "$ci_path" firmware)
    ci_state=$(arp_read "$ci_path" state)
    ci_rec=$(arp_read "$ci_path" recovery)
    ci_core=$(arp_read "$ci_path" coredump)
    log_info "$ci_id: name='$ci_name' firmware='$ci_fw' state='$ci_state' recovery='$ci_rec' coredump='$ci_core'"

    case "$(printf '%s' "$ci_name" | tr '[:upper:]' '[:lower:]')$(printf '%s' "$ci_fw" | tr '[:upper:]' '[:lower:]')" in
        *adsp*) test_result_record PASS "$ci_id: name/firmware identify ADSP" ;;
        *) test_result_record FAIL "$ci_id: neither name '$ci_name' nor firmware '$ci_fw' names ADSP" ;;
    esac
    if [ -n "$ci_name" ]; then
        test_result_record PASS "$ci_id: name is non-empty ('$ci_name')"
    else
        test_result_record FAIL "$ci_id: name attribute empty or unreadable"
    fi
    if [ -n "$ci_fw" ]; then
        test_result_record PASS "$ci_id: firmware is non-empty ('$ci_fw')"
    else
        test_result_record FAIL "$ci_id: firmware attribute empty or unreadable"
    fi
    if arp_state_valid "$ci_state"; then
        test_result_record PASS "$ci_id: state '$ci_state' is a defined rproc_state_string"
    else
        test_result_record FAIL "$ci_id: state '$ci_state' not in the remoteproc state table"
    fi
    case "$ci_rec" in
        enabled|disabled) test_result_record PASS "$ci_id: recovery '$ci_rec' valid" ;;
        *) test_result_record FAIL "$ci_id: recovery '$ci_rec' is neither enabled nor disabled" ;;
    esac
    case "$ci_core" in
        disabled|enabled|inline) test_result_record PASS "$ci_id: coredump '$ci_core' valid" ;;
        *) test_result_record FAIL "$ci_id: coredump '$ci_core' not in disabled|enabled|inline" ;;
    esac

    # Repeated reads must return identical name and firmware (constant while the
    # processor is not restarted) and always a valid state.
    ci_i=0; ci_bad=""
    while [ "$ci_i" -lt "$READ_REPEAT" ]; do
        ci_i=$((ci_i + 1))
        n2=$(arp_read "$ci_path" name); f2=$(arp_read "$ci_path" firmware); s2=$(arp_read "$ci_path" state)
        if [ "$n2" != "$ci_name" ] || [ "$f2" != "$ci_fw" ] || ! arp_state_valid "$s2"; then
            ci_bad="read $ci_i: name='$n2' firmware='$f2' state='$s2'"
            break
        fi
    done
    if [ -z "$ci_bad" ]; then
        test_result_record PASS "$ci_id: $READ_REPEAT repeated reads consistent"
    else
        test_result_record FAIL "$ci_id: repeated read inconsistent ($ci_bad; baseline name='$ci_name' firmware='$ci_fw')"
    fi

    if ! arp_owner_writable "$ci_path" state; then
        test_result_record SKIP "$ci_id: attributes are read-only (sysfs_read_only), write-path cases skipped"
        return
    fi

    expect_rejected "$ci_id" "$ci_path" state bogus einval "invalid state command"
    expect_rejected "$ci_id" "$ci_path" recovery bogus einval "invalid recovery command"
    if [ "$ci_state" = crashed ]; then
        test_result_record SKIP "$ci_id: coredump cases skipped, remoteproc is crashed (kernel returns EBUSY)"
    else
        expect_rejected "$ci_id" "$ci_path" coredump bogus einval "invalid coredump command"
        printf '%s|coredump|%s\n' "$ci_path" "$ci_core" >>"$RESTORE"
        ci_cbad=""
        for m in inline enabled disabled "$ci_core"; do
            arp_write "$ci_path" coredump "$m"
            ci_rb=$(arp_read "$ci_path" coredump)
            log_info "$ci_id: coredump write '$m' rc=$ARP_RC err='$ARP_ERR' readback='$ci_rb'"
            if [ "$ARP_RC" -ne 0 ] || [ "$ci_rb" != "$m" ]; then
                ci_cbad="$ci_cbad $m->'$ci_rb'(rc=$ARP_RC)"
            fi
        done
        if [ -z "$ci_cbad" ]; then
            test_result_record PASS "$ci_id: coredump round trip inline/enabled/disabled/original ('$ci_core')"
        else
            test_result_record FAIL "$ci_id: coredump round trip mismatch:$ci_cbad"
        fi
    fi

    if [ "$ci_state" = running ]; then
        printf '%s|recovery|%s\n' "$ci_path" "$ci_rec" >>"$RESTORE"
        ci_rbad=""
        for m in disabled enabled "$ci_rec"; do
            arp_write "$ci_path" recovery "$m"
            ci_rb=$(arp_read "$ci_path" recovery)
            log_info "$ci_id: recovery write '$m' rc=$ARP_RC err='$ARP_ERR' readback='$ci_rb'"
            if [ "$ARP_RC" -ne 0 ] || [ "$ci_rb" != "$m" ]; then
                ci_rbad="$ci_rbad $m->'$ci_rb'(rc=$ARP_RC)"
            fi
        done
        if [ -z "$ci_rbad" ]; then
            test_result_record PASS "$ci_id: recovery round trip disabled/enabled/original ('$ci_rec')"
        else
            test_result_record FAIL "$ci_id: recovery round trip mismatch:$ci_rbad"
        fi
        # Firmware cannot be renamed while the processor is not offline.
        printf '%s|firmware|%s\n' "$ci_path" "$ci_fw" >>"$RESTORE"
        expect_rejected "$ci_id" "$ci_path" firmware "$ci_fw-abi-probe" ebusy "firmware rename while running"
    else
        test_result_record SKIP "$ci_id: recovery round trip and firmware-busy cases need state running (state '$ci_state')"
    fi

    ci_nb=$(arp_read "$ci_path" name)
    arp_write "$ci_path" name "$ci_name-x"
    ci_nrc=$ARP_RC
    ci_na=$(arp_read "$ci_path" name)
    log_info "$ci_id: name write rc=$ci_nrc err='$ARP_ERR' before='$ci_nb' after='$ci_na'"
    if [ "$ci_nrc" -ne 0 ] && [ "$ci_nb" = "$ci_na" ]; then
        test_result_record PASS "$ci_id: name is read-only and unchanged"
    else
        test_result_record FAIL "$ci_id: name write rc=$ci_nrc, name '$ci_nb' -> '$ci_na' (must be read-only)"
    fi
    ci_sa=$(arp_read "$ci_path" state)
    if [ "$ci_sa" = "$ci_state" ]; then
        test_result_record PASS "$ci_id: state still '$ci_sa' after ABI exercise"
    else
        test_result_record FAIL "$ci_id: state changed '$ci_state' -> '$ci_sa' during the non-disruptive ABI exercise"
    fi
}

while IFS='|' read -r p _n _f _s; do
    check_instance "$p"
done <"$LIST"

scan_dmesg_errors "$OUT_DIR/dmesg_after" "remoteproc[0-9]*|adsp|rproc" "dummy regulator|Unrecognised option|Invalid coredump configuration|can.t change firmware|can.t change coredump"
AFTER_STATUS="${DMESG_ACCESS_STATUS:-unknown}"
if [ "$BASE_STATUS" != available ] || [ "$AFTER_STATUS" != available ]; then
    test_result_record SKIP "kernel log unavailable (before=$BASE_STATUS after=$AFTER_STATUS), cannot prove a clean log"
else
    new="$OUT_DIR/new_errors.log"
    grep -vxFf "$OUT_DIR/dmesg_before/dmesg_errors.log" "$OUT_DIR/dmesg_after/dmesg_errors.log" >"$new" 2>/dev/null || true
    if [ -s "$new" ]; then
        log_file_with_label_escaped KERNEL-FAULT "$new"
        test_result_record FAIL "new remoteproc/ADSP kernel errors appeared during the ABI exercise ($(wc -l <"$new" | tr -d ' ') lines)"
    else
        test_result_record PASS "no new remoteproc/ADSP kernel errors in dmesg"
    fi
fi

test_result_finish
