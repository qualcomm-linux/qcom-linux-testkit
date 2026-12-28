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

TESTNAME="KVM_Libvirt_Domain_Lifecycle_Concurrency"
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
CLIENTS="${CLIENTS:-0}"
LOAD_WORKERS="${LOAD_WORKERS:-0}"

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
  --clients N              concurrent domains, 0 = min(4,nproc) (default $CLIENTS)
  --load-workers N         busy host CPU workers for the loaded round, 0 = nproc (default $LOAD_WORKERS)
  -h, --help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --clients)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--clients needs a numeric value"
            fi
            CLIENTS="$2"
            shift 2
            ;;
        --load-workers)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--load-workers needs a numeric value"
            fi
            LOAD_WORKERS="$2"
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
log_info "== $TESTNAME start: kernel=$(uname -r) arch=$(uname -m) evidence=$RESULT_DIR"
lv_gate
lv_dmesg_mark

NPROC=$(nproc 2>/dev/null || echo 1)
if [ "$CLIENTS" -eq 0 ]; then
    CLIENTS=4
    if [ "$NPROC" -lt "$CLIENTS" ]; then
        CLIENTS="$NPROC"
    fi
fi
if [ "$CLIENTS" -lt 2 ]; then
    test_result_finish SKIP "need at least 2 concurrent clients, nproc=$NPROC clients=$CLIENTS"
fi
if [ "$LOAD_WORKERS" -eq 0 ]; then
    LOAD_WORKERS="$NPROC"
fi
log_info "clients=$CLIENTS nproc=$NPROC load_workers=$LOAD_WORKERS rounds=1 idle + 1 loaded"

dname() { printf '%s-c%s\n' "$BASE" "$1"; }
BASE=$(lv_new_name conc)

# par <label> <function>: run function once per client at the same time and
# wait for every PID. PAR_FAILS lists the clients whose function failed.
par() {
    par_label="$1"
    par_fn="$2"
    par_pids=""
    par_i=1
    while [ "$par_i" -le "$CLIENTS" ]; do
        ( "$par_fn" "$par_i" >"$RESULT_DIR/$par_label.$par_i.log" 2>&1; echo "$?" >"$RESULT_DIR/$par_label.$par_i.rc" ) &
        par_pids="$par_pids $!"
        par_i=$((par_i + 1))
    done
    for par_p in $par_pids; do
        wait "$par_p"
    done
    PAR_FAILS=""
    PAR_NFAIL=0
    par_i=1
    while [ "$par_i" -le "$CLIENTS" ]; do
        par_rc=$(cat "$RESULT_DIR/$par_label.$par_i.rc" 2>/dev/null)
        if [ "$par_rc" != 0 ]; then
            PAR_FAILS="$PAR_FAILS $par_i(rc=${par_rc:-none})"
            PAR_NFAIL=$((PAR_NFAIL + 1))
        fi
        par_i=$((par_i + 1))
    done
    log_info "phase $par_label: clients=$CLIENTS failed:${PAR_FAILS:- none}"
}

w_define() { lv_virsh define "$RESULT_DIR/$(dname "$1").xml"; }
w_start() { lv_virsh start "$(dname "$1")" && lv_wait_state "$(dname "$1")" running "$RUNNING_TIMEOUT"; }
w_auto_on() { lv_virsh autostart "$(dname "$1")"; }
w_auto_off() { lv_virsh autostart --disable "$(dname "$1")"; }
w_destroy() { lv_virsh destroy "$(dname "$1")" && lv_wait_state "$(dname "$1")" "shut off" "$RUNNING_TIMEOUT"; }
w_undefine() { lv_virsh undefine "$(dname "$1")"; }
w_race_start() { lv_virsh start "$RACE"; }

expect_phase() {
    if [ -z "$PAR_FAILS" ]; then
        test_result_record PASS "$1: all $CLIENTS clients succeeded"
    else
        test_result_record FAIL "$1: client(s) failed:$PAR_FAILS"
    fi
}

round() {
    rd="$1"
    log_info "== round $rd"
    : >"$RESULT_DIR/uuids.$rd"
    i=1
    while [ "$i" -le "$CLIENTS" ]; do
        u=$(lv_uuid)
        echo "$u" >>"$RESULT_DIR/uuids.$rd"
        lv_write_xml "$RESULT_DIR/$(dname "$i").xml" "$(dname "$i")" "$u"
        lv_track "$(dname "$i")"
        i=$((i + 1))
    done
    par "$rd.define" w_define
    expect_phase "$rd define"
    i=1
    bad=""
    while [ "$i" -le "$CLIENTS" ]; do
        want=$(sed -n "${i}p" "$RESULT_DIR/uuids.$rd")
        got=$(lv_virsh domuuid "$(dname "$i")" 2>/dev/null | tr -d '[:space:]')
        [ "$got" = "$want" ] || bad="$bad c$i(got=$got want=$want)"
        i=$((i + 1))
    done
    if [ -z "$bad" ]; then
        test_result_record PASS "$rd each concurrently defined domain kept its own uuid"
    else
        test_result_record FAIL "$rd uuid mismatch after concurrent define:$bad"
    fi

    par "$rd.start" w_start
    expect_phase "$rd start"
    : >"$RESULT_DIR/ids.$rd"
    i=1
    bad=""
    while [ "$i" -le "$CLIENTS" ]; do
        st=$(lv_state "$(dname "$i")")
        id=$(lv_virsh domid "$(dname "$i")" 2>/dev/null | tr -d '[:space:]')
        echo "$id" >>"$RESULT_DIR/ids.$rd"
        log_info "$rd c$i state='$st' domid='$id'"
        [ "$st" = running ] || bad="$bad c$i(state=$st)"
        i=$((i + 1))
    done
    ids=$(sort "$RESULT_DIR/ids.$rd" | uniq | wc -l | tr -d '[:space:]')
    if [ -z "$bad" ] && [ "$ids" -eq "$CLIENTS" ]; then
        test_result_record PASS "$rd $CLIENTS guests running with $ids distinct domain ids"
    else
        test_result_record FAIL "$rd running/isolation check failed:$bad distinct_ids=$ids expected=$CLIENTS"
    fi

    par "$rd.auto_on" w_auto_on
    expect_phase "$rd autostart enable"
    bad=""
    i=1
    while [ "$i" -le "$CLIENTS" ]; do
        [ "$(lv_field "$(dname "$i")" Autostart)" = enable ] || bad="$bad c$i"
        i=$((i + 1))
    done
    if [ -z "$bad" ]; then
        test_result_record PASS "$rd autostart enabled on every domain"
    else
        test_result_record FAIL "$rd dominfo Autostart not enable for:$bad"
    fi
    par "$rd.auto_off" w_auto_off
    expect_phase "$rd autostart disable"

    # isolation: stopping one guest leaves the others running
    if lv_virsh destroy "$(dname 1)" >/dev/null 2>&1 && lv_wait_state "$(dname 1)" "shut off" "$RUNNING_TIMEOUT"; then
        bad=""
        i=2
        while [ "$i" -le "$CLIENTS" ]; do
            [ "$(lv_state "$(dname "$i")")" = running ] || bad="$bad c$i"
            i=$((i + 1))
        done
        if [ -z "$bad" ]; then
            test_result_record PASS "$rd destroying c1 left the other guests running"
        else
            test_result_record FAIL "$rd destroying c1 disturbed:$bad"
        fi
        lv_virsh start "$(dname 1)" >/dev/null 2>&1 || true
        lv_wait_state "$(dname 1)" running "$RUNNING_TIMEOUT" || true
    else
        test_result_record FAIL "$rd destroy of c1 failed during isolation check"
    fi

    par "$rd.destroy" w_destroy
    expect_phase "$rd destroy"
    par "$rd.undefine" w_undefine
    expect_phase "$rd undefine"
    left=""
    i=1
    while [ "$i" -le "$CLIENTS" ]; do
        if lv_exists "$(dname "$i")"; then
            left="$left c$i"
        fi
        i=$((i + 1))
    done
    if [ -z "$left" ]; then
        test_result_record PASS "$rd all domains absent after concurrent undefine"
    else
        test_result_record FAIL "$rd domains left after undefine:$left"
    fi
}

round idle

# Contention: simultaneous start of one domain, exactly one wins.
RACE="$BASE-race"
lv_write_xml "$RESULT_DIR/race.xml" "$RACE" "$(lv_uuid)"
lv_track "$RACE"
if lv_virsh define "$RESULT_DIR/race.xml" >/dev/null 2>&1; then
    par race.start w_race_start
    wins=$((CLIENTS - PAR_NFAIL))
    state=$(lv_state "$RACE")
    log_info "race: successes=$wins state=$state"
    if [ "$wins" -eq 1 ] && [ "$state" = running ]; then
        test_result_record PASS "concurrent start of one domain: exactly 1 of $CLIENTS succeeded, domain running"
    else
        test_result_record FAIL "concurrent start of one domain: $wins of $CLIENTS succeeded (want exactly 1), state=$state"
    fi
    lv_virsh destroy "$RACE" >/dev/null 2>&1 || true
    lv_virsh undefine "$RACE" >/dev/null 2>&1 || true
else
    test_result_record FAIL "cannot define the contention domain $RACE"
fi

lv_start_load "$LOAD_WORKERS"
log_info "background CPU load started: $LOAD_WORKERS busy workers"
round loaded
lv_stop_load

lv_dmesg_check "$RESULT_DIR/dmesg"
dm_rc=$?
if [ "$dm_rc" -eq 0 ]; then
    test_result_record PASS "no KVM/vGIC/EL2 faults in kernel log lines added during the test"
elif [ "$dm_rc" -eq 1 ]; then
    test_result_record FAIL "KVM/vGIC/EL2 fault lines in dmesg, see $RESULT_DIR/dmesg/dmesg_faults.log"
else
    test_result_record SKIP "kernel log unreadable, KVM fault scan not performed"
fi
test_result_finish
