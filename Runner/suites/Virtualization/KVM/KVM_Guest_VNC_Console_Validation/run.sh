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

TESTNAME="KVM_Guest_VNC_Console_Validation"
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

usage() {
    echo "Usage: $0 [options]"
    echo "VNC console of a KVM guest: handshake, ServerInit, update, guest output drawn, clean stop."
    kvnc_common_usage
    echo "  -h, --help"
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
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
kvnc_start_or_finish sanity
OUT1="$RESULT_DIR/fetch_early.out"
log_info "step 1: RFB 003.008 handshake, security None, ServerInit, first FramebufferUpdate (guest paused, nothing printed yet)"
kvnc_rfb "$OUT1" fetch --port "$KVNC_PORT" --version 8 --timeout 15
if [ "$KVNC_RC" -eq 2 ] || [ "$KVNC_RC" -eq 5 ]; then
    test_result_record FAIL "VNC handshake failed rc=$KVNC_RC: $(kvnc_val "$OUT1" error)"
    test_result_finish FAIL
fi
sec=$(kvnc_val "$OUT1" sectypes)
secres=$(kvnc_val "$OUT1" security_result)
case ",$sec," in
    *,1,*) test_result_record PASS "security type None offered (types: $sec), SecurityResult=$secres" ;;
    *) test_result_record FAIL "security type None (1) not offered, types: ${sec:-none}" ;;
esac
if [ "$KVNC_RC" -eq 3 ]; then
    test_result_record FAIL "empty framebuffer: $(kvnc_val "$OUT1" error)"
    test_result_finish FAIL
fi
if kvnc_fb_check "$OUT1"; then
    test_result_record PASS "ServerInit and first update: $KVNC_FB_MSG name='$(kvnc_val "$OUT1" desktop_name)'"
else
    test_result_record FAIL "ServerInit/first update failed: $KVNC_FB_MSG error=$(kvnc_val "$OUT1" error)"
    test_result_finish FAIL
fi
LIT1=$(kvnc_val "$OUT1" lit_pixels)
if ! lv_is_uint "$LIT1"; then
    test_result_record FAIL "first update gave no non-background pixel count (lit_pixels='$LIT1'), the guest output check has no baseline"
    test_result_finish FAIL
fi

log_info "step 2: run the guest; it prints '$KVNC_MARKER_LINE' on its serial console"
kvnc_boot_or_finish

# Each printed character is an 8x16 glyph on the QEMU text console, so the
# guest line must add at least 8 non-background pixels per character. The
# text cursor blinking (one 8x16 cell) cannot reach that.
chars=${#KVNC_MARKER_LINE}
want=$((LIT1 + chars * 8))
log_info "step 3: the framebuffer must show the guest output: at least $want non-background pixels (early screen $LIT1 + 8 x $chars characters)"
OUT2="$RESULT_DIR/fetch_after.out"
kvnc_rfb "$OUT2" fetch --port "$KVNC_PORT" --version 8 --timeout 15 --until-lit "$want" --wait "$UPDATE_TIMEOUT" --interval 1
if [ "$KVNC_RC" -eq 0 ]; then
    test_result_record PASS "VNC framebuffer shows the guest console output: $(kvnc_val "$OUT2" lit_pixels) non-background pixels (was $LIT1, needed $want), hash $(kvnc_val "$OUT2" hash | cut -c1-16) != $(kvnc_val "$OUT1" hash | cut -c1-16)"
else
    kvnc_serial_tail 5
    test_result_record FAIL "VNC framebuffer did not show the guest console output within ${UPDATE_TIMEOUT}s although the serial log has the marker (rc=$KVNC_RC: $(kvnc_val "$OUT2" error))"
fi

log_info "step 4: guest stop requested by the test"
if kvnc_stop; then
    test_result_record PASS "guest stopped cleanly via $KVNC_STOP_HOW, qemu exit status $KVNC_STOP_RC"
else
    test_result_record FAIL "guest did not stop cleanly: how=$KVNC_STOP_HOW qemu rc=$KVNC_STOP_RC"
fi
kvnc_dmesg_record "$RESULT_DIR"
test_result_finish
