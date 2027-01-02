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

TESTNAME="KVM_Guest_VNC_Protocol_Validation"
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
ABORT_CLIENTS="${ABORT_CLIENTS:-10}"

usage() {
    echo "Usage: $0 [options]"
    echo "Error and boundary paths of the QEMU VNC server of a KVM guest."
    echo "  --abort-clients N       clients that disconnect right after a request (default $ABORT_CLIENTS)"
    kvnc_common_usage
    echo "  -h, --help"
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --abort-clients)
            [ $# -ge 2 ] || { usage; test_result_finish FAIL "missing value for option $1"; }
            case "$1" in
                --abort-clients) lv_min_uint "$2" 1 || { usage; test_result_finish FAIL "invalid value for $1: $2"; }; ABORT_CLIENTS="$2" ;;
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
kvnc_start_or_finish protocol
kvnc_boot_or_finish

# survive <label> <tag>: a fresh RFB 3.8 client must still be served and qemu alive.
survive() {
    if ! kvnc_alive; then
        kvnc_serial_tail 10
        test_result_record FAIL "$1: qemu process died"
        return 1
    fi
    kvnc_rfb "$RESULT_DIR/survive_$2.out" fetch --port "$KVNC_PORT" --version 8 --timeout 15
    if kvnc_fb_check "$RESULT_DIR/survive_$2.out"; then
        return 0
    fi
    test_result_record FAIL "$1: server no longer serves a fresh client: $KVNC_FB_MSG $(kvnc_val "$RESULT_DIR/survive_$2.out" error)"
    return 1
}

for ver in 8 7 3; do
    kvnc_rfb "$RESULT_DIR/ver$ver.out" fetch --port "$KVNC_PORT" --version "$ver" --timeout 15
    if kvnc_fb_check "$RESULT_DIR/ver$ver.out"; then
        test_result_record PASS "protocol 3.$ver handshake reaches ServerInit and an update ($KVNC_FB_MSG, sectypes=$(kvnc_val "$RESULT_DIR/ver$ver.out" sectypes))"
    else
        test_result_record FAIL "protocol 3.$ver handshake failed: $KVNC_FB_MSG $(kvnc_val "$RESULT_DIR/ver$ver.out" error)"
    fi
done
# RFB 3.3 has no security negotiation: the server announces the type as a u32.
if [ "$(kvnc_val "$RESULT_DIR/ver3.out" sectypes)" = "1" ]; then
    test_result_record PASS "RFB 3.3 server-selected security type is None (1)"
else
    test_result_record FAIL "RFB 3.3 server-selected security type is '$(kvnc_val "$RESULT_DIR/ver3.out" sectypes)', expected 1"
fi

# ui/vnc.c protocol_version(): a client version the server does not implement
# gets security type 0 (invalid) and a disconnect; an unparsable string a disconnect.
n=0
for vs in 'RFB 003.999\n' 'RFB 004.000\n' 'GARBAGE00000' 'RFB 003.00x\n'; do
    n=$((n + 1))
    vs_label=${vs%\\n}
    kvnc_rfb "$RESULT_DIR/badver$n.out" fetch --port "$KVNC_PORT" --timeout 8 --version-string "$vs"
    if [ "$KVNC_RC" -eq 0 ] && [ "$(kvnc_val "$RESULT_DIR/badver$n.out" closed_by_server)" = "1" ]; then
        test_result_record PASS "server rejected client version '$vs_label' (not an RFB 3.x version it implements): connection closed (reply $(kvnc_val "$RESULT_DIR/badver$n.out" reply_hex))"
    else
        test_result_record FAIL "client version '$vs_label' not rejected: rc=$KVNC_RC $(kvnc_val "$RESULT_DIR/badver$n.out" error)"
    fi
    survive "after bad version $n" "badver$n"
done

# ui/vnc.c protocol_client_msg(): an unknown message type, and an unknown
# sub-message of the QEMU extension message (255), end in vnc_client_error().
# 255 alone is not invalid: the server waits for its sub-message byte.
for bm in "64:unknown client message type 100" "ff07:QEMU extension message 255 with unknown sub-message 7"; do
    hex=${bm%%:*}
    what=${bm#*:}
    kvnc_rfb "$RESULT_DIR/badmsg_$hex.out" fetch --port "$KVNC_PORT" --timeout 8 --bad-msg "$hex"
    if [ "$KVNC_RC" -eq 0 ] && [ "$(kvnc_val "$RESULT_DIR/badmsg_$hex.out" closed_by_server)" = "1" ]; then
        test_result_record PASS "$what (bytes $hex) closes the connection"
    else
        test_result_record FAIL "$what (bytes $hex) not rejected: rc=$KVNC_RC $(kvnc_val "$RESULT_DIR/badmsg_$hex.out" error)"
    fi
    survive "after $what" "badmsg_$hex"
done

kvnc_rfb "$RESULT_DIR/enc.out" fetch --port "$KVNC_PORT" --timeout 10 --encodings "0,99999,-999,1"
if kvnc_fb_check "$RESULT_DIR/enc.out"; then
    test_result_record PASS "unknown encodings in SetEncodings are ignored, Raw update delivered ($KVNC_FB_MSG)"
else
    test_result_record FAIL "SetEncodings with unknown encodings broke the update: $KVNC_FB_MSG $(kvnc_val "$RESULT_DIR/enc.out" error)"
fi
survive "after unknown encodings" enc

# ui/vnc.c framebuffer_update_request() clips the rectangle to the surface,
# so an out-of-range request must still be answered inside the framebuffer.
kvnc_rfb "$RESULT_DIR/rect_big.out" fetch --port "$KVNC_PORT" --timeout 8 --rect 0,0,65535,65535
if kvnc_fb_check "$RESULT_DIR/rect_big.out"; then
    test_result_record PASS "out-of-range update request 0,0 65535x65535 answered with rectangles inside the framebuffer ($KVNC_FB_MSG)"
else
    test_result_record FAIL "out-of-range update request 0,0 65535x65535 not answered inside the framebuffer: $KVNC_FB_MSG $(kvnc_val "$RESULT_DIR/rect_big.out" error)"
fi
survive "after out-of-range rectangle" rect_big
# Partial request: the centre quarter of the framebuffer size the server
# reported in ServerInit, so the rectangle lies inside any console size.
fb_w=$(kvnc_val "$RESULT_DIR/ver8.out" width)
fb_h=$(kvnc_val "$RESULT_DIR/ver8.out" height)
if lv_min_uint "$fb_w" 2 && lv_min_uint "$fb_h" 2; then
    part="$((fb_w / 4)),$((fb_h / 4)),$((fb_w / 2)),$((fb_h / 2))"
    log_info "partial update request x,y,w,h=$part inside the ${fb_w}x${fb_h} framebuffer"
    kvnc_rfb "$RESULT_DIR/rect_part.out" fetch --port "$KVNC_PORT" --timeout 10 --rect "$part"
    if kvnc_fb_check "$RESULT_DIR/rect_part.out"; then
        test_result_record PASS "partial update request $part answered with rectangles inside the framebuffer ($KVNC_FB_MSG)"
    else
        test_result_record FAIL "partial update request $part got no valid update: $KVNC_FB_MSG $(kvnc_val "$RESULT_DIR/rect_part.out" error)"
    fi
    survive "after partial rectangle" rect_part
else
    test_result_record FAIL "partial update request not possible: the RFB 3.8 ServerInit size is '${fb_w:-?}x${fb_h:-?}'"
fi

log_info "abort clients: $ABORT_CLIENTS x python3 $KVNC_CLIENT fetch --port $KVNC_PORT --timeout 8 --abort-after-request"
i=0
while [ "$i" -lt "$ABORT_CLIENTS" ]; do
    python3 "$KVNC_CLIENT" fetch --port "$KVNC_PORT" --timeout 8 --abort-after-request >"$RESULT_DIR/abort.out" 2>&1 || log_warn "abort client $i rc=$?: $(kvnc_val "$RESULT_DIR/abort.out" error)"
    i=$((i + 1))
done
log_info "$ABORT_CLIENTS clients disconnected right after a full update request"
if survive "after $ABORT_CLIENTS abrupt client disconnects" abort; then
    test_result_record PASS "server still serves a fresh client after $ABORT_CLIENTS abrupt client disconnects"
fi

if kvnc_alive; then
    test_result_record PASS "guest qemu still running after all protocol cases"
else
    test_result_record FAIL "guest qemu died during the protocol cases"
fi
if kvnc_stop; then
    test_result_record PASS "guest stopped cleanly via $KVNC_STOP_HOW rc=$KVNC_STOP_RC"
else
    test_result_record FAIL "guest did not stop cleanly: how=$KVNC_STOP_HOW rc=$KVNC_STOP_RC"
fi
kvnc_dmesg_record "$RESULT_DIR"
test_result_finish
