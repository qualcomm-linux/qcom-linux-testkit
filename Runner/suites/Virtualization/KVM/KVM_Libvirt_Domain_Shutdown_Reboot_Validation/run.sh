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
# shellcheck disable=SC1091
. "$TOOLS/lib_libvirt_state.sh"

TESTNAME="KVM_Libvirt_Domain_Shutdown_Reboot_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=lv_cleanup_all
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

GUEST_KERNEL="${GUEST_KERNEL:-}"
GUEST_ROOTFS="${GUEST_ROOTFS:-}"
GUEST_CMDLINE="${GUEST_CMDLINE:-}"
GUEST_MEM_MB="${GUEST_MEM_MB:-128}"
GUEST_VCPUS="${GUEST_VCPUS:-1}"
RUNNING_TIMEOUT="${RUNNING_TIMEOUT:-30}"
HOLD_SEC="${HOLD_SEC:-2}"
GUEST_REACT_SEC="${GUEST_REACT_SEC:-20}"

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
  --guest-react-sec N     wait for the guest to react to shutdown or reboot (default $GUEST_REACT_SEC)
  -h, --help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --guest-react-sec)
            if [ $# -lt 2 ] || ! lv_min_uint "$2" 1; then
                usage
                test_result_finish FAIL "--guest-react-sec needs a numeric value >= 1"
            fi
            GUEST_REACT_SEC="$2"
            shift 2
            ;;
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
# Seed the wall clock before the first step: LAVA boards boot at 1970 or at
# the image build date. Durations stay on the monotonic clock.
ensure_reasonable_clock || log_warn "system clock still looks invalid after ensure_reasonable_clock"
wait_for_time_sync || log_warn "time sync not confirmed, log timestamps use the seeded clock"
log_info "== $TESTNAME start: kernel=$(uname -r) arch=$(uname -m) evidence=$RESULT_DIR"
# A host kernel booted as the guest without a rootfs panics at root mount and
# ends shut off by itself, which would pass for a reaction to the request:
# without an explicit --kernel or --rootfs use the built-in stub guest instead.
# shellcheck disable=SC2034 # Consumed by lib_libvirt.sh lv_find_assets.
LV_PREFER_STUB=1
lv_gate
lv_dmesg_mark

# react <verb> <domain>: ask the guest to shut down or reboot and report what happened.
# Sets REACT to reacted, not-applicable or failed.
react() {
    verb=$1
    dom=$2
    REACT=failed
    pid=$(lvs_qemu_pid "$dom")
    if lv_step "$verb" lv_virsh "$verb" "$dom"; then
        log_info "$verb accepted by libvirt, waiting up to ${GUEST_REACT_SEC}s for the guest to react (pid $pid)"
        if lv_wait_state "$dom" "shut off" "$GUEST_REACT_SEC"; then
            reason=$(lv_virsh domstate --reason "$dom" 2>/dev/null | sed -n '1p')
            w=0
            while [ "$w" -lt 10 ] && lv_is_uint "$pid" && [ -d "$LVS_PROC/$pid" ] && grep -q qemu "$LVS_PROC/$pid/comm" 2>/dev/null; do
                sleep 1
                w=$((w + 1))
            done
            if lv_is_uint "$pid" && [ -d "$LVS_PROC/$pid" ] && grep -q qemu "$LVS_PROC/$pid/comm" 2>/dev/null; then
                test_result_record FAIL "$verb: domain is shut off ($reason) but qemu $pid is still alive after 10s"
            else
                test_result_record PASS "$verb through the guest -> shut off ($reason), qemu $pid gone (domain is configured on_poweroff/on_reboot destroy)"
                REACT=reacted
            fi
            return 0
        fi
        st=$(lv_state "$dom")
        if [ "$st" = running ] && [ -n "${LV_STUB_KERNEL:-}" ] && [ "$GUEST_KERNEL" = "$LV_STUB_KERNEL" ]; then
            # The built-in stub latches the PL061 power-button edge and calls
            # PSCI SYSTEM_OFF, so no reaction is a failure, never "not applicable".
            test_result_record FAIL "$verb: the built-in stub guest (power-button edge in PL061 GPIORIS, then PSCI SYSTEM_OFF) did not shut off within ${GUEST_REACT_SEC}s, state '$st', qemu pid $pid"
            REACT=failed
        elif [ "$st" = running ]; then
            test_result_record SKIP "$verb not-applicable: accepted but guest kernel $GUEST_KERNEL did not react within ${GUEST_REACT_SEC}s (no PSCI SYSTEM_OFF or gpio-keys power-button handler in that guest); destroying"
            REACT=not-applicable
        else
            test_result_record FAIL "$verb left the domain in state '$st' (expected running without guest support, or shut off)"
        fi
    elif [ -n "${LV_STUB_KERNEL:-}" ] && [ "$GUEST_KERNEL" = "$LV_STUB_KERNEL" ]; then
        # With the built-in stub the request path itself is under test.
        test_result_record FAIL "$verb of the running built-in stub guest rejected by libvirt rc=$LV_RC: $(head -n 1 "$RESULT_DIR/$verb.log"); destroying"
        REACT=failed
    else
        test_result_record SKIP "$verb not-applicable: libvirt rejected it rc=$LV_RC: $(head -n 1 "$RESULT_DIR/$verb.log"); destroying"
        REACT=not-applicable
    fi
    return 0
}

# destroy_check <domain> <label>
destroy_check() {
    if [ "$(lv_state "$1")" = "shut off" ]; then
        return 0
    fi
    if lv_step "destroy_$2" lv_virsh destroy "$1" && lv_wait_state "$1" "shut off" "$RUNNING_TIMEOUT"; then
        test_result_record PASS "$2: destroy fallback -> shut off"
    else
        test_result_record FAIL "$2: destroy fallback failed rc=$LV_RC state=$(lv_state "$1")"
    fi
}

NOT_APPLICABLE=""
for verb in shutdown reboot; do
    DOM=$(lv_new_name "$verb")
    if ! lvs_start_domain "$DOM" "$GUEST_VCPUS" "$RESULT_DIR" 2>"$RESULT_DIR/start_$verb.err"; then
        test_result_record FAIL "$verb: guest did not reach a stable running state: $(cat "$RESULT_DIR/start_$verb.err")"
        lvs_kill_domain "$DOM"
        continue
    fi
    react "$verb" "$DOM"
    log_info "$verb outcome: $REACT"
    if [ "$REACT" = not-applicable ]; then
        NOT_APPLICABLE="$NOT_APPLICABLE $verb"
    fi
    destroy_check "$DOM" "$verb"
    if [ "$(lv_state "$DOM")" = "shut off" ]; then
        # the domain must be startable again after the guest or destroy ended it
        if lv_step "restart_$verb" lv_virsh start "$DOM" && lv_wait_state "$DOM" running "$RUNNING_TIMEOUT"; then
            test_result_record PASS "$verb: domain starts again after $REACT"
        else
            test_result_record FAIL "$verb: restart after $REACT failed rc=$LV_RC state=$(lv_state "$DOM")"
        fi
    fi
    lvs_kill_domain "$DOM"
done

# Agent mode without a guest agent channel must fail cleanly and leave the guest running
DOM=$(lv_new_name agent)
if lvs_start_domain "$DOM" "$GUEST_VCPUS" "$RESULT_DIR" 2>"$RESULT_DIR/start_agent.err"; then
    lv_step shutdown_agent lv_virsh shutdown --mode agent "$DOM"
    sleep 1
    st=$(lv_state "$DOM")
    if [ "$LV_RC" -ne 0 ] && [ "$st" = running ]; then
        test_result_record PASS "shutdown --mode agent without an agent channel rejected (rc=$LV_RC), domain still running"
    elif [ "$LV_RC" -ne 0 ]; then
        test_result_record FAIL "rejected agent shutdown changed the state to '$st'"
    else
        test_result_record FAIL "shutdown --mode agent succeeded (rc=0) although the domain defines no guest agent channel (state '$st')"
    fi
else
    test_result_record FAIL "agent case: guest did not reach a stable running state: $(cat "$RESULT_DIR/start_agent.err")"
fi
lvs_kill_domain "$DOM"

# shutdown of a shut off domain must fail
if lv_exists "$DOM"; then
    lv_virsh undefine "$DOM" >/dev/null 2>&1 || true
fi
DOM2=$(lv_new_name off)
uu=$(lv_uuid)
lv_write_xml "$RESULT_DIR/$DOM2.xml" "$DOM2" "$uu"
lv_track "$DOM2"
if ! lv_step define_off lv_virsh define "$RESULT_DIR/$DOM2.xml"; then
    test_result_record FAIL "define of the shut off domain $DOM2 failed rc=$LV_RC: $(head -n 1 "$RESULT_DIR/define_off.log")"
elif lv_step shutdown_off lv_virsh shutdown "$DOM2"; then
    test_result_record FAIL "shutdown of a shut off domain returned success"
else
    if [ "$(lv_state "$DOM2")" = "shut off" ]; then
        test_result_record PASS "shutdown of a shut off domain rejected (rc=$LV_RC)"
    else
        test_result_record FAIL "rejected shutdown changed state to '$(lv_state "$DOM2")'"
    fi
fi

lv_record_dmesg "$RESULT_DIR"
if [ -n "$NOT_APPLICABLE" ]; then
    # The guest-driven shutdown or reboot is the central check: the destroy,
    # restart and negative records alone must not turn the suite into PASS.
    test_result_finish_skip_unless_failed "guest kernel $GUEST_KERNEL did not complete virsh${NOT_APPLICABLE} (see the not-applicable records above): give --kernel a guest with a PSCI and power-button handler, or run without --kernel and --rootfs so the built-in stub guest is used"
fi
test_result_finish
