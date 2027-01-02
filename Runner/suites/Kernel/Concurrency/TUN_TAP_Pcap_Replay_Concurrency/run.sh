#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Replay generated pcap frame sets out of several kernel TAP interfaces at the same time,
# repeatedly, and require every frame back on its own TAP only: byte-exact, in order, once,
# no frame of another TAP, tx counters matching and no drops.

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
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_tun_tap.sh"

TESTNAME="TUN_TAP_Pcap_Replay_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

ENGINE="${ENGINE:-auto}"
TAPS="${TAPS:-4}"
LOOPS="${LOOPS:-10}"
SETS="${SETS:-}"
TIMEOUT_S="${TIMEOUT_S:-30}"

usage() {
    cat <<USAGE
Usage: $0 [options]
  --engine auto|tcpreplay|packet  Replay engine (default $ENGINE). auto uses tcpreplay when the
                                  image or the distro package provider has it, else PF_PACKET
  --taps N       TAP interfaces replaying at the same time, 1..16 (default $TAPS)
  --loops N      Replays of every frame set per TAP, 1..1000 (default $LOOPS)
  --sets LIST    Comma list of frame sets (default: all)
  --timeout S    Bound for one frame-set replay in seconds (default $TIMEOUT_S)
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --engine|--taps|--loops|--sets|--timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
            case "$1" in
                --engine) ENGINE=$2 ;;
                --taps) TAPS=$2 ;;
                --loops) LOOPS=$2 ;;
                --sets) SETS=$2 ;;
                --timeout) TIMEOUT_S=$2 ;;
            esac
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unknown option=$1"
            ;;
    esac
done

case "$ENGINE" in
    auto|tcpreplay|packet) ;;
    *) test_result_finish FAIL "--engine must be auto, tcpreplay or packet, got '$ENGINE'" ;;
esac
for value in "$TAPS" "$LOOPS" "$TIMEOUT_S"; do
    case "$value" in
        ''|*[!0-9]*) test_result_finish FAIL "--taps, --loops and --timeout take positive integers, got '$value'" ;;
    esac
done

# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=tuntap_cleanup
trap 'test_result_finish FAIL "TUN/TAP replay interrupted"' HUP INT TERM

log_info "----- $TESTNAME: taps=$TAPS loops=$LOOPS engine=$ENGINE sets=${SETS:-all} timeout=${TIMEOUT_S}s -----"
# Seed the clock so console timestamps are real; durations stay monotonic.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

pkg_apply_runtime_dependency_policy
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3 ip mktemp grep sed awk; then
    test_result_finish SKIP "python3 and iproute2 are required and remain unavailable after permitted dependency recovery"
fi
if [ "$(id -u 2>/dev/null)" != 0 ]; then
    test_result_finish SKIP "Creating TAP interfaces needs CAP_NET_ADMIN: uid=$(id -u 2>/dev/null), run as root"
fi

tuntap_require_device || test_result_finish

if ! REPLAY_ENGINE=$(tuntap_select_engine "$ENGINE"); then
    test_result_finish SKIP "ENGINE=$ENGINE: tcpreplay is not shipped by this image and the package provider cannot install it"
fi
log_info "Replay engine: $REPLAY_ENGINE (requested $ENGINE); python3 $(python3 -c 'import sys; print(sys.version.split()[0])' 2>&1)"

if ! WORK_DIR=$(tuntap_workdir "$PWD"); then
    test_result_finish FAIL "Cannot create a scratch directory for the generated pcaps below $PWD"
fi
# shellcheck disable=SC2034 # read by tuntap_cleanup
TUNTAP_TMP_DIR=$WORK_DIR
if ! tuntap_generate "$WORK_DIR" "$TAPS"; then
    test_result_finish FAIL "Generating the pcap frame sets failed: $(grep '^ERROR ' "$WORK_DIR/generate.log" | head -n 1 | grep . || tail -n 1 "$WORK_DIR/generate.log")"
fi

scan_dmesg_errors "$WORK_DIR/klog-before" "$TUNTAP_KLOG_REGEX" "" "$TUNTAP_FAULT_REGEX" >/dev/null 2>&1 || true
log_info "Kernel log baseline: provider=${DMESG_ACCESS_PROVIDER:-none} status=${DMESG_ACCESS_STATUS:-unknown} lines=$(wc -l <"$WORK_DIR/klog-before/dmesg_snapshot.log" 2>/dev/null | tr -d '[:space:]') module_regex='$TUNTAP_KLOG_REGEX' fault_regex='$TUNTAP_FAULT_REGEX'"

tuntap_replay "$WORK_DIR" "$REPLAY_ENGINE" "$TAPS" "$LOOPS" "$TIMEOUT_S" "$SETS"
REPLAY_RC=$?
tuntap_replay_counts "$WORK_DIR/replay.log"
case "$REPLAY_RC" in
    0)
        test_result_record PASS "Every frame came back on its own TAP byte-exact, in order and once, no late, duplicate or cross-TAP frame, counters match ($TUNTAP_SUMMARY)"
        ;;
    1)
        if [ "$TUNTAP_FAIL" -gt 0 ]; then
            test_result_record FAIL "$TUNTAP_FAIL frame-set results failed ($TUNTAP_PASS passed), first: $TUNTAP_FIRST_FAIL"
        else
            test_result_record FAIL "TAP setup or replay failed before any frame set was judged: $TUNTAP_ERROR"
        fi
        ;;
    2)
        test_result_record FAIL "The replay helper found /dev/net/tun unusable after the device check passed: $TUNTAP_ERROR"
        ;;
    *)
        test_result_record FAIL "The replay helper exited $REPLAY_RC: $TUNTAP_ERROR"
        ;;
esac
if [ "$TUNTAP_LEAK" -gt 0 ]; then
    test_result_record FAIL "$TUNTAP_LEAK TAP interface(s) still exist after their file descriptor was closed: $(grep '^CLEANUP .* removed=no' "$WORK_DIR/replay.log" | head -n 1)"
fi
[ "$REPLAY_RC" -eq 0 ] || tuntap_failure_state

kernel_log_record_new_errors "$WORK_DIR/klog-before" "$WORK_DIR/klog-after" "$TUNTAP_KLOG_REGEX" \
    "$WORK_DIR/klog-new.log" "the TAP replay" "" "$TUNTAP_FAULT_REGEX" || true
test_result_finish
