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
. "$TOOLS/lib_kvm.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_libvirt.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kvm_vnc.sh"

TESTNAME="KVM_Guest_VNC_Console_Concurrency"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=kvnc_cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

GUEST_KERNEL="${GUEST_KERNEL:-}"
GUEST_ROOTFS="${GUEST_ROOTFS:-}"
GUEST_CMDLINE="${GUEST_CMDLINE:-}"
GUEST_MEM_MB="${GUEST_MEM_MB:-256}"
GUEST_VCPUS="${GUEST_VCPUS:-1}"
GUEST_BOOT_TIMEOUT="${GUEST_BOOT_TIMEOUT:-90}"
SHUTDOWN_TIMEOUT="${SHUTDOWN_TIMEOUT:-8}"
UPDATE_TIMEOUT="${UPDATE_TIMEOUT:-30}"
CLIENTS="${CLIENTS:-}"
HOLD_SEC="${HOLD_SEC:-12}"
LOAD_WORKERS="${LOAD_WORKERS:-}"

usage() {
    echo "Usage: $0 [options]"
    echo "Overlapping VNC clients on one KVM guest console under the QEMU share policies."
    echo "  --clients N             overlapping clients (default min(8, max(3, 2 x online CPUs)))"
    echo "  --hold-sec SEC          session hold time (default $HOLD_SEC)"
    echo "  --load-workers N        host CPU load workers, 0 for none (default: half the online CPUs, at least 1)"
    kvnc_common_usage
    echo "  -h, --help"
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --clients|--hold-sec|--load-workers)
            [ $# -ge 2 ] || { usage; test_result_finish FAIL "missing value for option $1"; }
            case "$1" in
                --clients) lv_min_uint "$2" 3 || { usage; test_result_finish FAIL "invalid value for $1: $2"; }; CLIENTS="$2" ;;
                --hold-sec) lv_min_uint "$2" 2 || { usage; test_result_finish FAIL "invalid value for $1: $2"; }; HOLD_SEC="$2" ;;
                --load-workers) lv_is_uint "$2" || { usage; test_result_finish FAIL "invalid value for $1: $2"; }; LOAD_WORKERS="$2" ;;
            esac
            shift 2
            ;;
        *)
            kvnc_common_opt "$@"
            kvnc_opt_rc=$?
            if [ "$kvnc_opt_rc" -eq 0 ]; then
                shift "$KVNC_SHIFT"
                continue
            fi
            usage
            if [ "$kvnc_opt_rc" -eq 2 ]; then
                test_result_finish FAIL "missing or invalid value for option $1"
            fi
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

kvnc_client_init "$TOOLS"
log_info "== $TESTNAME start: kernel=$(uname -r) arch=$(uname -m)"
kvnc_gate_finish
# Seed the clock before the evidence directory is named after the time.
kvnc_clock_prepare
RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "cannot create evidence directory under $PWD/results"
# shellcheck disable=SC2034 # Consumed by lib_kvm_vnc.sh.
KVNC_EVID="$RESULT_DIR"
log_info "evidence directory: $RESULT_DIR"
lv_dmesg_mark
cpus=$(nproc 2>/dev/null || echo 2)
if [ -z "$CLIENTS" ]; then
    CLIENTS=$((cpus * 2))
    if [ "$CLIENTS" -gt 8 ]; then CLIENTS=8; fi
    if [ "$CLIENTS" -lt 3 ]; then CLIENTS=3; fi
    log_info "clients: $CLIENTS (detected: 2 x $cpus online CPUs, bounded to 3..8; --clients overrides)"
fi
if [ -z "$LOAD_WORKERS" ]; then
    LOAD_WORKERS=$((cpus / 2))
    if [ "$LOAD_WORKERS" -lt 1 ]; then LOAD_WORKERS=1; fi
    log_info "load workers: $LOAD_WORKERS (detected: half of $cpus online CPUs; --load-workers overrides)"
fi
log_info "clients=$CLIENTS hold=${HOLD_SEC}s churn_workers=1 load_workers=$LOAD_WORKERS"

# ui/vnc.c protocol_client_init() share policies:
#   force-shared     a client asking for exclusive access is disconnected,
#                    the shared clients are kept;
#   allow-exclusive  an exclusive client disconnects every other client;
#   ignore           the shared flag is ignored: the client is served and
#                    nobody is disconnected.

# Phase A: share=force-shared, CLIENTS-1 shared clients overlap with churn and
# load; one extra client asks for exclusive access and must be refused.
# QEMU's VNC server accepts 32 connections unless told otherwise (ui/vnc.c
# vnc_display_open "connections"); size it for the hold, churn, exclusive
# and follow-up clients so --clients above 31 is not cut at that default.
VNC_CONNS=$((CLIENTS + 4))
log_info "VNC server options: share=force-shared,connections=$VNC_CONNS"
kvnc_start_or_finish shared ",share=force-shared,connections=$VNC_CONNS"
kvnc_boot_or_finish
PIDS=""
# The clients connect one after another: QEMU listens with a backlog of 1
# (ui/vnc.c qio_net_listener_open_sync(..., 1, ...)), so a burst of
# simultaneous connects overflows the kernel accept queue and a connection can
# wait out its timeout in SYN-ACK retransmits. Once every client has its first
# update, the go file starts all holds together.
GO="$RESULT_DIR/hold.go"
GO_WAIT=$((CLIENTS * 20 + 10))
log_info "hold clients 1..$((CLIENTS - 1)), started one at a time: python3 $KVNC_CLIENT fetch --port $KVNC_PORT --timeout 15 --shared 1 --hold $HOLD_SEC --go-file $GO --go-wait $GO_WAIT"
i=1
while [ "$i" -lt "$CLIENTS" ]; do
    python3 "$KVNC_CLIENT" fetch --port "$KVNC_PORT" --timeout 15 --shared 1 --hold "$HOLD_SEC" --go-file "$GO" --go-wait "$GO_WAIT" >"$RESULT_DIR/client$i.out" 2>&1 &
    PIDS="$PIDS $!"
    if ! kvnc_wait_key "$RESULT_DIR/client$i.out" first_update_ms "$!" 20; then
        sed -n '1,12p' "$RESULT_DIR/client$i.out" | sed "s/^/    [client $i] /"
        test_result_record FAIL "hold client $i got no first update within 20s, so it cannot overlap the others: $(kvnc_val "$RESULT_DIR/client$i.out" error)"
    fi
    i=$((i + 1))
done
: >"$GO"
log_info "all $((CLIENTS - 1)) hold clients connected, holds started"
if [ "$LOAD_WORKERS" -gt 0 ]; then
    lv_start_load "$LOAD_WORKERS"
fi
# Churn worker: connect and drop clients for the whole hold window.
log_info "churn worker for ${HOLD_SEC}s: python3 $KVNC_CLIENT fetch --port $KVNC_PORT --timeout 8 --abort-after-request (repeated)"
# With --abort-after-request, rc 0 means the client reached ServerInit and
# sent its update request; the counts are judged after the overlap.
(
    end=$(($(get_monotonic_seconds) + HOLD_SEC))
    runs=0
    ok=0
    while [ "$(get_monotonic_seconds)" -lt "$end" ]; do
        runs=$((runs + 1))
        if python3 "$KVNC_CLIENT" fetch --port "$KVNC_PORT" --timeout 8 --abort-after-request >"$RESULT_DIR/churn_last.out" 2>&1; then
            ok=$((ok + 1))
        else
            cp "$RESULT_DIR/churn_last.out" "$RESULT_DIR/churn_failed.out"
        fi
    done
    printf 'churn_runs=%s\nchurn_ok=%s\n' "$runs" "$ok" >"$RESULT_DIR/churn.out"
) &
CHURN_PID=$!
sleep 2
# Positive control: a new shared client is served during the overlap, so a
# refused exclusive request below is the share policy, not a server that
# refuses every new client.
kvnc_rfb "$RESULT_DIR/shared_during.out" fetch --port "$KVNC_PORT" --timeout 15 --shared 1
if kvnc_fb_check "$RESULT_DIR/shared_during.out"; then
    test_result_record PASS "share=force-shared: a new shared client was served during the overlap ($KVNC_FB_MSG)"
else
    test_result_record FAIL "share=force-shared: a new shared client was not served during the overlap: $KVNC_FB_MSG $(kvnc_val "$RESULT_DIR/shared_during.out" error)"
fi
kvnc_rfb "$RESULT_DIR/exclusive_forced.out" fetch --port "$KVNC_PORT" --timeout 10 --shared 0
excl_rc=$KVNC_RC
if [ "$excl_rc" -eq 6 ] && [ -z "$(kvnc_val "$RESULT_DIR/exclusive_forced.out" width)" ]; then
    test_result_record PASS "share=force-shared: the client asking for exclusive access was disconnected before ServerInit"
else
    test_result_record FAIL "share=force-shared: the exclusive request was not refused: rc=$excl_rc width=$(kvnc_val "$RESULT_DIR/exclusive_forced.out" width) $(kvnc_val "$RESULT_DIR/exclusive_forced.out" error)"
fi
i=1
bad=0
for p in $PIDS; do
    wait "$p"
    rc=$?
    f="$RESULT_DIR/client$i.out"
    closed=$(kvnc_val "$f" closed_by_server)
    log_info "client $i pid=$p rc=$rc $(kvnc_val "$f" width)x$(kvnc_val "$f" height) updates=$(kvnc_val "$f" updates) rects=$(kvnc_val "$f" rects) fb_changes=$(kvnc_val "$f" fb_changes) closed_by_server=${closed:-?} hash=$(kvnc_val "$f" hash | cut -c1-12)"
    if [ "$rc" -ne 0 ] || [ "$closed" != "0" ]; then
        bad=$((bad + 1))
        sed -n '1,12p' "$f" | sed "s/^/    [client $i] /"
    fi
    i=$((i + 1))
done
wait "$CHURN_PID" 2>/dev/null
lv_stop_load
churn_runs=$(kvnc_val "$RESULT_DIR/churn.out" churn_runs)
churn_ok=$(kvnc_val "$RESULT_DIR/churn.out" churn_ok)
log_info "churn: ${churn_ok:-?} of ${churn_runs:-?} connect/ServerInit/request/drop cycles reached ServerInit"
if lv_is_uint "$churn_ok" && [ "$churn_ok" -gt 0 ]; then
    test_result_record PASS "churn: $churn_ok of $churn_runs connect and drop cycles were served during the overlap"
else
    sed -n '1,12p' "$RESULT_DIR/churn_failed.out" 2>/dev/null | sed 's/^/    [churn] /'
    test_result_record FAIL "churn: no connect and drop cycle was served during the overlap (runs=${churn_runs:-?}): $(kvnc_val "$RESULT_DIR/churn_failed.out" error)"
fi
shared_n=$((CLIENTS - 1))
if [ "$bad" -eq 0 ]; then
    test_result_record PASS "$shared_n overlapping shared clients each held a session ${HOLD_SEC}s under churn and load, none closed by the server (also not by the refused exclusive request)"
else
    test_result_record FAIL "$bad of $shared_n overlapping shared clients failed or were closed by the server"
fi
dims=$(i=1; while [ "$i" -lt "$CLIENTS" ]; do printf '%sx%s\n' "$(kvnc_val "$RESULT_DIR/client$i.out" width)" "$(kvnc_val "$RESULT_DIR/client$i.out" height)"; i=$((i + 1)); done | sort -u)
if [ "$(printf '%s\n' "$dims" | wc -l | tr -d ' ')" = "1" ]; then
    test_result_record PASS "all shared clients agree on the framebuffer size ($dims)"
else
    test_result_record FAIL "shared clients disagree on the framebuffer size: $(printf '%s' "$dims" | tr '\n' ' ')"
fi
kvnc_rfb "$RESULT_DIR/after_shared.out" fetch --port "$KVNC_PORT" --timeout 15
if kvnc_fb_check "$RESULT_DIR/after_shared.out" && kvnc_alive; then
    test_result_record PASS "server still serves a fresh client after the overlap and churn ($KVNC_FB_MSG)"
else
    test_result_record FAIL "server or qemu unhealthy after the overlap: $KVNC_FB_MSG"
fi
if kvnc_stop; then
    test_result_record PASS "force-shared guest stopped cleanly via $KVNC_STOP_HOW"
else
    test_result_record FAIL "force-shared guest did not stop cleanly: how=$KVNC_STOP_HOW rc=$KVNC_STOP_RC"
fi

# exclusive_phase <tag> <share-option> <expect: evict|keep>
# A shared client holds a session; an exclusive client connects during it.
exclusive_phase() {
    kvnc_start_or_finish "$1" ",share=$2"
    kvnc_boot_or_finish
    log_info "share=$2 shared client: python3 $KVNC_CLIENT fetch --port $KVNC_PORT --timeout 15 --shared 1 --hold $((HOLD_SEC / 2 + 4))"
    python3 "$KVNC_CLIENT" fetch --port "$KVNC_PORT" --timeout 15 --shared 1 --hold "$((HOLD_SEC / 2 + 4))" >"$RESULT_DIR/$1_victim.out" 2>&1 &
    ep_victim=$!
    if ! kvnc_wait_key "$RESULT_DIR/$1_victim.out" first_update_ms "$ep_victim" 20; then
        sed -n '1,12p' "$RESULT_DIR/$1_victim.out" | sed "s/^/    [$1 shared] /"
        test_result_record FAIL "share=$2: the shared client got no first update within 20s, before the exclusive request: $(kvnc_val "$RESULT_DIR/$1_victim.out" error)"
    fi
    kvnc_rfb "$RESULT_DIR/$1_exclusive.out" fetch --port "$KVNC_PORT" --timeout 15 --shared 0
    ep_rc=$KVNC_RC
    wait "$ep_victim"
    ep_vrc=$?
    ep_closed=$(kvnc_val "$RESULT_DIR/$1_victim.out" closed_by_server)
    log_info "share=$2: exclusive rc=$ep_rc, shared client rc=$ep_vrc closed_by_server=${ep_closed:-?} $(kvnc_val "$RESULT_DIR/$1_victim.out" error)"
    if kvnc_fb_check "$RESULT_DIR/$1_exclusive.out"; then
        test_result_record PASS "share=$2: the exclusive client was served ($KVNC_FB_MSG)"
    else
        test_result_record FAIL "share=$2: the exclusive client was not served: rc=$ep_rc $(kvnc_val "$RESULT_DIR/$1_exclusive.out" error)"
    fi
    if [ "$3" = evict ]; then
        if [ "$ep_vrc" -eq 6 ] && [ "$ep_closed" = "1" ]; then
            test_result_record PASS "share=$2: the shared client was disconnected when the exclusive client connected"
        else
            test_result_record FAIL "share=$2: the shared client was not disconnected by the exclusive client: rc=$ep_vrc $(kvnc_val "$RESULT_DIR/$1_victim.out" error)"
        fi
    elif [ "$ep_vrc" -eq 0 ] && [ "$ep_closed" = "0" ]; then
        test_result_record PASS "share=$2: the shared client kept its session while the exclusive request was served"
    else
        test_result_record FAIL "share=$2: the shared client lost its session: rc=$ep_vrc $(kvnc_val "$RESULT_DIR/$1_victim.out" error)"
    fi
    if kvnc_stop; then
        test_result_record PASS "share=$2 guest stopped cleanly via $KVNC_STOP_HOW"
    else
        test_result_record FAIL "share=$2 guest did not stop cleanly: how=$KVNC_STOP_HOW rc=$KVNC_STOP_RC"
    fi
}

# Phase B: the default policy allow-exclusive, Phase C: ignore.
exclusive_phase exclusive allow-exclusive evict
exclusive_phase ignore ignore keep
kvnc_dmesg_record "$RESULT_DIR"
test_result_finish
