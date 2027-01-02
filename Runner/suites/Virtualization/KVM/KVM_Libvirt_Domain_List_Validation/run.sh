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

TESTNAME="KVM_Libvirt_Domain_List_Validation"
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
# Seed the wall clock before the first step: LAVA boards boot at 1970 or at
# the image build date. Durations stay on the monotonic clock.
ensure_reasonable_clock || log_warn "system clock still looks invalid after ensure_reasonable_clock"
wait_for_time_sync || log_warn "time sync not confirmed, log timestamps use the seeded clock"
log_info "== $TESTNAME start: kernel=$(uname -r) arch=$(uname -m) evidence=$RESULT_DIR"
lv_gate
lv_dmesg_mark

ACT=$(lv_new_name lact)
INA=$(lv_new_name lina)
if ! lvs_start_domain "$ACT" "$GUEST_VCPUS" "$RESULT_DIR" 2>"$RESULT_DIR/start.err"; then
    test_result_finish FAIL "active domain did not reach a stable running state: $(cat "$RESULT_DIR/start.err")"
fi
ACT_UUID=$(lv_virsh domuuid "$ACT" 2>/dev/null | tr -d '[:space:]')
INA_UUID=$(lv_uuid)
lv_write_xml "$RESULT_DIR/$INA.xml" "$INA" "$INA_UUID"
lv_track "$INA"
if ! lv_step define_inactive lv_virsh define "$RESULT_DIR/$INA.xml"; then
    test_result_finish FAIL "define of the inactive domain failed rc=$LV_RC: $(head -n 1 "$RESULT_DIR/define_inactive.log")"
fi
log_info "active=$ACT uuid=$ACT_UUID inactive=$INA uuid=$INA_UUID"
log_info "virsh list --all:"
lv_virsh list --all 2>&1 | head -n 20 | sed 's/^/    | /'
# The list variants under test; a failing one prints its error on the console
# and its first error line goes into the FAIL of the case.
lv_cmd_line "list cases" "list [--all|--inactive|--state-running|--state-shutoff|--state-paused] [--name|--uuid]"
list_fail() {
    test_result_record FAIL "$1$(lvs_list_err_note)"
}

has() { grep -Fxq "$2" "$RESULT_DIR/$1.out"; }

# Case 1: plain list shows the active domain only
lvs_list_err_reset
lvs_list_names >"$RESULT_DIR/l_active.out"
if has l_active "$ACT" && ! has l_active "$INA"; then
    test_result_record PASS "list shows the active domain and not the shut off one"
else
    list_fail "list --name: active listed=$(has l_active "$ACT" && echo yes || echo no) inactive listed=$(has l_active "$INA" && echo yes || echo no) (expected yes/no)"
fi

# Case 2: list --all shows both
lvs_list_err_reset
lvs_list_names --all >"$RESULT_DIR/l_all.out"
if has l_all "$ACT" && has l_all "$INA"; then
    test_result_record PASS "list --all shows both the active and the shut off domain"
else
    list_fail "list --all --name misses a domain: active=$(has l_all "$ACT" && echo yes || echo no) inactive=$(has l_all "$INA" && echo yes || echo no)"
fi

# Case 3: list --all state columns match domstate
lvs_list_err_reset
a_ls=$(lvs_list_state "$ACT" --all)
i_ls=$(lvs_list_state "$INA" --all)
a_ds=$(lv_state "$ACT")
i_ds=$(lv_state "$INA")
log_info "states: list --all active='$a_ls' inactive='$i_ls'; domstate active='$a_ds' inactive='$i_ds'"
if [ "$a_ls" = running ] && [ "$i_ls" = "shut off" ] && [ "$a_ls" = "$a_ds" ] && [ "$i_ls" = "$i_ds" ]; then
    test_result_record PASS "list --all states running / shut off match domstate"
else
    list_fail "state mismatch: list --all '$a_ls'/'$i_ls' vs domstate '$a_ds'/'$i_ds' (expected running / shut off)"
fi

# Case 4: Id column is numeric for the active domain and "-" for the inactive one
lvs_list_err_reset
a_id=$(lvs_virsh_list --all | awk -v n="$ACT" '$2 == n { print $1 }')
i_id=$(lvs_virsh_list --all | awk -v n="$INA" '$2 == n { print $1 }')
if lv_is_uint "$a_id" && [ "$i_id" = "-" ] && [ "$a_id" = "$(lv_virsh domid "$ACT" 2>/dev/null | tr -d '[:space:]')" ]; then
    test_result_record PASS "list Id column: active $a_id equals domid, inactive '-'"
else
    list_fail "list Id column wrong: active '$a_id' (domid $(lv_virsh domid "$ACT" 2>/dev/null)) inactive '$i_id'"
fi

# Case 5: --inactive and --state-* filters
lvs_list_err_reset
lvs_list_names --inactive >"$RESULT_DIR/l_inact.out"
lvs_list_names --state-running >"$RESULT_DIR/l_run.out"
lvs_list_names --state-shutoff >"$RESULT_DIR/l_off.out"
if has l_inact "$INA" && ! has l_inact "$ACT" && has l_run "$ACT" && ! has l_run "$INA" && has l_off "$INA" && ! has l_off "$ACT"; then
    test_result_record PASS "--inactive, --state-running and --state-shutoff select the right domain"
else
    list_fail "list filters wrong: inactive[act=$(has l_inact "$ACT" && echo y || echo n) ina=$(has l_inact "$INA" && echo y || echo n)] running[act=$(has l_run "$ACT" && echo y || echo n) ina=$(has l_run "$INA" && echo y || echo n)] shutoff[act=$(has l_off "$ACT" && echo y || echo n) ina=$(has l_off "$INA" && echo y || echo n)]"
fi

# Case 6: --uuid output carries both uuids
lvs_list_err_reset
lvs_virsh_list --all --uuid | tr -d ' ' | sed '/^$/d' >"$RESULT_DIR/l_uuid.out"
if has l_uuid "$ACT_UUID" && has l_uuid "$INA_UUID"; then
    test_result_record PASS "list --all --uuid shows both uuids"
else
    list_fail "list --all --uuid misses a uuid: active $ACT_UUID=$(has l_uuid "$ACT_UUID" && echo yes || echo no) inactive $INA_UUID=$(has l_uuid "$INA_UUID" && echo yes || echo no)"
fi

# Case 7: a paused domain stays in the plain list as paused
lvs_list_err_reset
lv_step suspend_active lv_virsh suspend "$ACT"
s_rc=$LV_RC
lv_wait_state "$ACT" paused "$RUNNING_TIMEOUT" || true
lvs_list_names >"$RESULT_DIR/l_p.out"
lvs_list_names --state-paused >"$RESULT_DIR/l_pp.out"
lvs_list_names --state-running >"$RESULT_DIR/l_pr.out"
p_ls=$(lvs_list_state "$ACT")
if [ "$s_rc" -ne 0 ] || [ "$(lv_state "$ACT")" != paused ]; then
    list_fail "paused-domain listing not checked: virsh suspend rc=$s_rc $(head -n 1 "$RESULT_DIR/suspend_active.log"), domstate '$(lv_state "$ACT")'"
elif [ "$p_ls" = paused ] && has l_p "$ACT" && has l_pp "$ACT" && ! has l_pr "$ACT"; then
    test_result_record PASS "paused domain: plain list shows it as paused, --state-paused selects it, --state-running does not"
else
    list_fail "paused domain listing wrong: state '$p_ls' plain=$(has l_p "$ACT" && echo y || echo n) state-paused=$(has l_pp "$ACT" && echo y || echo n) state-running=$(has l_pr "$ACT" && echo y || echo n)"
fi
lv_step resume_active lv_virsh resume "$ACT"
lv_wait_state "$ACT" running "$RUNNING_TIMEOUT" || true

# Case 8: destroy moves the domain from list to list --all only
lvs_list_err_reset
lv_step destroy_active lv_virsh destroy "$ACT"
d_rc=$LV_RC
lv_wait_state "$ACT" "shut off" "$RUNNING_TIMEOUT" || true
lvs_list_names >"$RESULT_DIR/l_d1.out"
d_ls=$(lvs_list_state "$ACT" --all)
if [ "$d_rc" -ne 0 ]; then
    list_fail "virsh destroy of the active domain failed rc=$d_rc: $(head -n 1 "$RESULT_DIR/destroy_active.log"), list --all state '$d_ls'"
elif ! has l_d1 "$ACT" && [ "$d_ls" = "shut off" ]; then
    test_result_record PASS "destroyed domain left the plain list and shows shut off in list --all"
else
    list_fail "after destroy: plain list has it=$(has l_d1 "$ACT" && echo yes || echo no) list --all state '$d_ls'"
fi

# Case 9: starting the defined domain moves it into the plain list
lvs_list_err_reset
if lv_step start_inactive lv_virsh start "$INA" && lv_wait_state "$INA" running "$RUNNING_TIMEOUT"; then
    lvs_list_names >"$RESULT_DIR/l_s1.out"
    if has l_s1 "$INA" && [ "$(lvs_list_state "$INA")" = running ]; then
        test_result_record PASS "started domain appears in the plain list as running"
    else
        list_fail "started $INA missing from the plain list or not running there: '$(lvs_list_state "$INA")'"
    fi
else
    list_fail "start of the defined domain failed: rc=$LV_RC $(head -n 1 "$RESULT_DIR/start_inactive.log")"
fi

# Case 10: undefine removes the name everywhere
lvs_list_err_reset
if [ "$(lv_state "$INA")" != "shut off" ]; then
    lv_step destroy_inactive lv_virsh destroy "$INA"
    lv_wait_state "$INA" "shut off" "$RUNNING_TIMEOUT" || true
fi
lv_step undefine_inactive lv_virsh undefine "$INA"
u_rc=$LV_RC
lvs_list_names --all >"$RESULT_DIR/l_u.out"
if [ "$u_rc" -ne 0 ]; then
    list_fail "virsh undefine of $INA failed rc=$u_rc: $(head -n 1 "$RESULT_DIR/undefine_inactive.log")"
elif ! has l_u "$INA"; then
    test_result_record PASS "undefined domain is absent from list --all"
else
    list_fail "undefined $INA is still in list --all"
fi

lv_record_dmesg "$RESULT_DIR"
test_result_finish
