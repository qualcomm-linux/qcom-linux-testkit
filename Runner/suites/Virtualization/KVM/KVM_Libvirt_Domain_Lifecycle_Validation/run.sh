#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# ---------- Repo env + helpers ----------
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
. "$TOOLS/lib_libvirt.sh"

TESTNAME="KVM_Libvirt_Domain_Lifecycle_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=lv_cleanup_all
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

GUEST_KERNEL="${GUEST_KERNEL:-}"
GUEST_ROOTFS="${GUEST_ROOTFS:-}"
GUEST_CMDLINE="${GUEST_CMDLINE:-}"
GUEST_MEM_MB="${GUEST_MEM_MB:-256}"
GUEST_VCPUS="${GUEST_VCPUS:-1}"
RUNNING_TIMEOUT="${RUNNING_TIMEOUT:-30}"
HOLD_SEC="${HOLD_SEC:-3}"

usage() {
    cat <<EOF
Usage: $0 [options]
  --uri URI               libvirt connection (default $LV_URI)
  --kernel FILE           guest kernel image (default: image search paths)
  --rootfs FILE           guest rootfs: cpio/initrd or raw disk image
  --cmdline STRING        guest kernel command line
  --mem-mb N              guest memory in MiB (default $GUEST_MEM_MB)
  --vcpus N               guest vCPUs (default $GUEST_VCPUS)
  --running-timeout SEC   wait for state transitions (default $RUNNING_TIMEOUT)
  --hold-sec SEC          time a started guest must stay running (default $HOLD_SEC)
  -h, --help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        *)
            lv_common_opt "$@"
            lv_opt_rc=$?
            if [ "$lv_opt_rc" -eq 0 ]; then
                shift "$LV_SHIFT"
                continue
            fi
            if [ "$lv_opt_rc" -eq 2 ]; then
                usage
                test_result_finish FAIL "missing or invalid value for option $1"
            fi
            usage
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "cannot create evidence directory under $PWD/results"
# shellcheck disable=SC2034 # Consumed by lib_libvirt.sh.
LV_EVID="$RESULT_DIR"
log_info "== $TESTNAME start: kernel=$(uname -r) arch=$(uname -m) evidence=$RESULT_DIR"
lv_gate
lv_dmesg_mark

DOM=$(lv_new_name func)
DOM_UUID=$(lv_uuid) || test_result_finish SKIP "kernel does not provide /proc/sys/kernel/random/uuid"
XML="$RESULT_DIR/$DOM.xml"
lv_write_xml "$XML" "$DOM" "$DOM_UUID"
lv_track "$DOM"
log_info "domain=$DOM uuid=$DOM_UUID xml=$XML"
LINK=$(lv_autostart_link "$DOM")
CHECK_LINK=0
if [ "$LV_URI" = "qemu:///system" ]; then
    CHECK_LINK=1
fi

# Case 1: define, domuuid must equal the XML uuid
if lv_step define lv_virsh define "$XML"; then
    test_result_record PASS "define $DOM succeeded"
else
    test_result_record FAIL "virsh define $DOM failed rc=$LV_RC: $(head -n 1 "$RESULT_DIR/define.log")"
    test_result_finish FAIL
fi
got=$(lv_virsh domuuid "$DOM" 2>/dev/null | tr -d '[:space:]')
if [ "$got" = "$DOM_UUID" ]; then
    test_result_record PASS "domuuid '$got' matches XML uuid"
else
    test_result_record FAIL "domuuid '$got' differs from XML uuid '$DOM_UUID'"
fi

# Case 2: dominfo of a defined, inactive domain
info_name=$(lv_field "$DOM" Name)
info_uuid=$(lv_field "$DOM" UUID)
info_state=$(lv_field "$DOM" State)
info_auto=$(lv_field "$DOM" Autostart)
info_pers=$(lv_field "$DOM" Persistent)
log_info "dominfo after define: Name=$info_name UUID=$info_uuid State=$info_state Autostart=$info_auto Persistent=$info_pers"
if [ "$info_name" = "$DOM" ] && [ "$info_uuid" = "$DOM_UUID" ] &&
   [ "$info_state" = "shut off" ] && [ "$info_auto" = "disable" ] && [ "$info_pers" = "yes" ]; then
    test_result_record PASS "dominfo reports the defined domain: shut off, autostart disable, persistent"
else
    test_result_record FAIL "dominfo after define unexpected: Name=$info_name UUID=$info_uuid State=$info_state Autostart=$info_auto Persistent=$info_pers"
fi

# Case 3: redefining the same XML is idempotent and keeps the uuid
if lv_step redefine lv_virsh define "$XML" &&
   [ "$(lv_virsh domuuid "$DOM" 2>/dev/null | tr -d '[:space:]')" = "$DOM_UUID" ]; then
    test_result_record PASS "redefine with identical XML succeeded and kept the uuid"
else
    test_result_record FAIL "redefine with identical XML failed or changed the uuid (rc=$LV_RC)"
fi

# Case 4: same name with another uuid must be rejected, original untouched
OTHER_UUID=$(lv_uuid)
XML2="$RESULT_DIR/$DOM-dup.xml"
lv_write_xml "$XML2" "$DOM" "$OTHER_UUID"
if lv_step define_dup_uuid lv_virsh define "$XML2"; then
    test_result_record FAIL "define of $DOM with a different uuid was accepted"
elif [ "$(lv_virsh domuuid "$DOM" 2>/dev/null | tr -d '[:space:]')" = "$DOM_UUID" ]; then
    test_result_record PASS "define with a conflicting uuid rejected (rc=$LV_RC), original uuid kept"
else
    test_result_record FAIL "conflicting define was rejected but the original uuid changed"
fi

# Case 5: start -> running and stays running
if lv_step start lv_virsh start "$DOM" && lv_wait_state "$DOM" running "$RUNNING_TIMEOUT"; then
    domid=$(lv_virsh domid "$DOM" 2>/dev/null | tr -d '[:space:]')
    info_state=$(lv_field "$DOM" State)
    sleep "$HOLD_SEC"
    held=$(lv_state "$DOM")
    log_info "after start: domid=$domid dominfo State=$info_state domstate after ${HOLD_SEC}s=$held"
    if lv_is_uint "$domid" && [ "$info_state" = "running" ] && [ "$held" = "running" ]; then
        test_result_record PASS "start -> running (domid $domid), still running after ${HOLD_SEC}s"
    else
        test_result_record FAIL "started domain not stable: domid='$domid' dominfo='$info_state' after hold='$held' (guest or qemu exited early)"
    fi
else
    test_result_record FAIL "start failed or domain not running within ${RUNNING_TIMEOUT}s: rc=$LV_RC state=$(lv_state "$DOM") $(head -n 1 "$RESULT_DIR/start.log")"
fi

# Case 6: starting a running domain is an error and must not disturb it
if lv_step start_again lv_virsh start "$DOM"; then
    test_result_record FAIL "start of an already running domain returned success"
elif [ "$(lv_state "$DOM")" = "running" ]; then
    test_result_record PASS "second start rejected (rc=$LV_RC), domain still running"
else
    test_result_record FAIL "second start rejected but the domain left running (state=$(lv_state "$DOM"))"
fi

# Case 7: autostart on flips dominfo and the libvirt link
lv_step autostart_on lv_virsh autostart "$DOM"
on_rc=$LV_RC
info_auto=$(lv_field "$DOM" Autostart)
if [ "$on_rc" -eq 0 ] && [ "$info_auto" = "enable" ]; then
    if [ "$CHECK_LINK" -eq 1 ]; then
        if [ -L "$LINK" ] || [ -e "$LINK" ]; then
            test_result_record PASS "autostart on: dominfo enable and link $LINK present"
        else
            test_result_record FAIL "autostart on: dominfo enable but link $LINK is missing"
        fi
    else
        test_result_record PASS "autostart on: dominfo enable (link check only for qemu:///system)"
    fi
else
    test_result_record FAIL "autostart on failed: rc=$on_rc dominfo Autostart='$info_auto'"
fi

# Case 8: autostart off
lv_step autostart_off lv_virsh autostart --disable "$DOM"
off_rc=$LV_RC
info_auto=$(lv_field "$DOM" Autostart)
if [ "$off_rc" -eq 0 ] && [ "$info_auto" = "disable" ] &&
   { [ "$CHECK_LINK" -eq 0 ] || { [ ! -L "$LINK" ] && [ ! -e "$LINK" ]; }; }; then
    test_result_record PASS "autostart off: dominfo disable and link removed"
else
    test_result_record FAIL "autostart off failed: rc=$off_rc dominfo Autostart='$info_auto' link_present=$([ -e "$LINK" ] && echo yes || echo no)"
fi

# Case 9: destroy -> shut off
if lv_step destroy lv_virsh destroy "$DOM" && lv_wait_state "$DOM" "shut off" "$RUNNING_TIMEOUT"; then
    info_id=$(lv_field "$DOM" Id)
    if [ "$info_id" = "-" ]; then
        test_result_record PASS "destroy -> shut off, dominfo Id '-'"
    else
        test_result_record FAIL "destroyed domain still reports Id '$info_id'"
    fi
else
    test_result_record FAIL "destroy failed or domain not shut off: rc=$LV_RC state=$(lv_state "$DOM")"
fi

# Case 10: destroy of an inactive domain must fail
if lv_step destroy_again lv_virsh destroy "$DOM"; then
    test_result_record FAIL "destroy of a shut off domain returned success"
else
    test_result_record PASS "destroy of a shut off domain rejected (rc=$LV_RC)"
fi

# Case 11: the defined domain restarts after destroy (no stale qemu state)
if lv_step restart lv_virsh start "$DOM" && lv_wait_state "$DOM" running "$RUNNING_TIMEOUT"; then
    test_result_record PASS "start after destroy -> running"
    lv_virsh destroy "$DOM" >/dev/null 2>&1 || true
    lv_wait_state "$DOM" "shut off" "$RUNNING_TIMEOUT" || true
else
    test_result_record FAIL "restart after destroy failed: rc=$LV_RC state=$(lv_state "$DOM") $(head -n 1 "$RESULT_DIR/restart.log")"
fi

# Case 12: undefine -> domain absent everywhere
if lv_step undefine lv_virsh undefine "$DOM"; then
    listed=$(lv_virsh list --all --name 2>/dev/null | grep -Fx "$DOM" || true)
    if ! lv_exists "$DOM" && [ -z "$listed" ] && [ -z "$(lv_state "$DOM")" ]; then
        test_result_record PASS "undefine -> dominfo fails, absent from list --all"
    else
        test_result_record FAIL "domain still visible after undefine: dominfo=$(lv_exists "$DOM" && echo present || echo absent) listed='$listed'"
    fi
else
    test_result_record FAIL "undefine failed: rc=$LV_RC $(head -n 1 "$RESULT_DIR/undefine.log")"
fi

# Case 13: commands on a missing domain fail
missing_bad=""
for sub in dominfo domuuid start destroy undefine "autostart"; do
    if lv_step "missing_$sub" lv_virsh "$sub" "$DOM"; then
        missing_bad="$missing_bad $sub"
    fi
done
if [ -z "$missing_bad" ]; then
    test_result_record PASS "dominfo, domuuid, start, destroy, undefine, autostart on an absent domain all fail"
else
    test_result_record FAIL "commands succeeded on an absent domain:$missing_bad"
fi

# Case 14: clean kernel log for KVM, vGIC and EL2
lv_dmesg_check "$RESULT_DIR/dmesg"
dm_rc=$?
if [ "$dm_rc" -eq 0 ]; then
    test_result_record PASS "no KVM/vGIC/EL2 faults in kernel log lines added during the test"
elif [ "$dm_rc" -eq 1 ]; then
    test_result_record FAIL "KVM/vGIC/EL2 fault lines in dmesg during the lifecycle, see $RESULT_DIR/dmesg/dmesg_faults.log"
else
    test_result_record SKIP "kernel log unreadable, KVM fault scan not performed"
fi

test_result_finish
