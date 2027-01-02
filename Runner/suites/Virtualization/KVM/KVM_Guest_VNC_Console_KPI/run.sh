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

TESTNAME="KVM_Guest_VNC_Console_KPI"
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
COUNT="${COUNT:-20}"
WARMUP="${WARMUP:-3}"
MAX_CONNECT_MS="${MAX_CONNECT_MS:-}"
MAX_FETCH_MS="${MAX_FETCH_MS:-}"
MIN_FB_MBPS="${MIN_FB_MBPS:-}"
BUDGET="${BUDGET:-900}"

usage() {
    echo "Usage: $0 [options]"
    echo "Connect, handshake and full-frame fetch time and rate of the VNC console of a KVM guest."
    echo "  --count N               measured samples, at least 3 (default $COUNT)"
    echo "  --warmup N              discarded warm-up samples (default $WARMUP)"
    echo "  --max-connect-ms N      optional goal, median connect+handshake ms"
    echo "  --max-fetch-ms N        optional goal, median full-frame fetch ms"
    echo "  --min-fb-mbps N         optional goal, median MiB/s"
    echo "  --budget SEC            run time budget: no new sample starts after it (default $BUDGET)"
    kvnc_common_usage
    echo "  -h, --help"
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --count|--warmup|--max-connect-ms|--max-fetch-ms|--min-fb-mbps|--budget)
            [ $# -ge 2 ] || { usage; test_result_finish FAIL "missing value for option $1"; }
            case "$1" in
                --count) lv_min_uint "$2" 3 || { usage; test_result_finish FAIL "invalid value for $1: $2"; }; COUNT="$2" ;;
                --warmup) lv_is_uint "$2" || { usage; test_result_finish FAIL "invalid value for $1: $2"; }; WARMUP="$2" ;;
                --max-connect-ms) lv_min_uint "$2" 1 || { usage; test_result_finish FAIL "invalid value for $1: $2"; }; MAX_CONNECT_MS="$2" ;;
                --max-fetch-ms) lv_min_uint "$2" 1 || { usage; test_result_finish FAIL "invalid value for $1: $2"; }; MAX_FETCH_MS="$2" ;;
                --min-fb-mbps) lv_min_uint "$2" 1 || { usage; test_result_finish FAIL "invalid value for $1: $2"; }; MIN_FB_MBPS="$2" ;;
                --budget) lv_min_uint "$2" 60 || { usage; test_result_finish FAIL "invalid value for $1: $2"; }; BUDGET="$2" ;;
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
KPI_DIR="$PWD/results/$TESTNAME"
mkdir -p "$KPI_DIR" || test_result_finish FAIL "cannot create $KPI_DIR"
T_START=$(get_monotonic_ms)
kvnc_start_or_finish kpi
T_READY=$(get_monotonic_ms)
kvnc_boot_or_finish
T_MARK=$(get_monotonic_ms)
log_info "workload: guest=$KVNC_GUEST ${GUEST_MEM_MB}MiB/${GUEST_VCPUS}vCPU, loopback RFB 3.8 Raw 32bpp full frames, $COUNT samples after $WARMUP warm-up, kernel $(uname -r)"
log_info "KPI vnc_ready_ms=$((T_READY - T_START)) guest_marker_ms=$((T_MARK - T_START)) (single boot, informational)"

# Run time budget (monotonic): the samples get what the guest boot left of it.
boot_ms=$((T_MARK - T_START))
time_left=$((BUDGET - boot_ms / 1000))
if [ "$time_left" -lt 30 ]; then
    time_left=30
fi
log_info "bench: $WARMUP warm-up + $COUNT samples, at most ${time_left}s of the ${BUDGET}s budget"
kvnc_rfb "$RESULT_DIR/bench.out" bench --port "$KVNC_PORT" --count "$COUNT" --warmup "$WARMUP" --timeout 20 --budget "$time_left"
bench_rc=$KVNC_RC
grep '^sample=' "$RESULT_DIR/bench.out" | sed 's/^sample=//' >"$RESULT_DIR/samples.txt"
n=$(wc -l <"$RESULT_DIR/samples.txt" | tr -d ' ')
echo "---- raw samples (index connect_ms fetch_ms mb_s bytes) ----"
sed 's/[a-z_]*=//g' "$RESULT_DIR/samples.txt"
if [ "$bench_rc" -ne 0 ] || [ "$n" -ne "$COUNT" ]; then
    bstop=$(kvnc_val "$RESULT_DIR/bench.out" budget_stop)
    if [ -n "$bstop" ]; then
        log_fail "run time budget: no sample started after ${time_left}s ($bstop)"
    fi
    kvnc_serial_tail 10
    bnote=""
    if [ -n "$bstop" ]; then
        bnote=" budget used up: $bstop;"
    fi
    test_result_record FAIL "KPI measurement invalid: bench rc=$bench_rc samples=$n expected=$COUNT;$bnote $(kvnc_val "$RESULT_DIR/bench.out" error)"
    kvnc_stop || true
    test_result_finish FAIL
fi
bytes=$(sed -n '1s/.*bytes=//p' "$RESULT_DIR/samples.txt")
if ! lv_min_uint "$bytes" 1; then
    test_result_record FAIL "KPI data invalid: framebuffer bytes='$bytes'"
    kvnc_stop || true
    test_result_finish FAIL
fi

# One file per metric (one value per line) for numeric_min_median_max.
for fld in connect_ms fetch_ms mb_s; do
    sed -n "s/.* $fld=\\([0-9.]*\\).*/\\1/p" "$RESULT_DIR/samples.txt" >"$RESULT_DIR/$fld.txt"
done
read -r _ C_MIN C_MED C_MAX <<EOF
$(numeric_min_median_max "$RESULT_DIR/connect_ms.txt")
EOF
read -r _ F_MIN F_MED F_MAX <<EOF
$(numeric_min_median_max "$RESULT_DIR/fetch_ms.txt")
EOF
read -r _ R_MIN R_MED R_MAX <<EOF
$(numeric_min_median_max "$RESULT_DIR/mb_s.txt")
EOF
{
    echo "metric,unit,median,min,max,samples"
    echo "connect_handshake,ms,$C_MED,$C_MIN,$C_MAX,$n"
    echo "full_frame_fetch,ms,$F_MED,$F_MIN,$F_MAX,$n"
    echo "framebuffer_throughput,MiB/s,$R_MED,$R_MIN,$R_MAX,$n"
} >"$KPI_DIR/kpi_results.csv"
echo "---- KPI table (guest framebuffer ${bytes} bytes, results/$TESTNAME/kpi_results.csv) ----"
cat "$KPI_DIR/kpi_results.csv"
test_result_record PASS "KPI measured $n verified full-frame samples: connect ${C_MED} ms, fetch ${F_MED} ms, ${R_MED} MiB/s (medians)"

if [ -n "$MAX_CONNECT_MS" ]; then
    if decimal_greater_than "$C_MED" "$MAX_CONNECT_MS"; then
        test_result_record FAIL "median connect+handshake ${C_MED} ms exceeds goal $MAX_CONNECT_MS ms"
    else
        test_result_record PASS "median connect+handshake ${C_MED} ms within goal $MAX_CONNECT_MS ms"
    fi
fi
if [ -n "$MAX_FETCH_MS" ]; then
    if decimal_greater_than "$F_MED" "$MAX_FETCH_MS"; then
        test_result_record FAIL "median full-frame fetch ${F_MED} ms exceeds goal $MAX_FETCH_MS ms"
    else
        test_result_record PASS "median full-frame fetch ${F_MED} ms within goal $MAX_FETCH_MS ms"
    fi
fi
if [ -n "$MIN_FB_MBPS" ]; then
    if decimal_greater_than "$MIN_FB_MBPS" "$R_MED"; then
        test_result_record FAIL "median throughput ${R_MED} MiB/s is below goal $MIN_FB_MBPS MiB/s"
    else
        test_result_record PASS "median throughput ${R_MED} MiB/s meets goal $MIN_FB_MBPS MiB/s"
    fi
fi
if kvnc_stop; then
    test_result_record PASS "guest stopped cleanly via $KVNC_STOP_HOW"
else
    test_result_record FAIL "guest did not stop cleanly: how=$KVNC_STOP_HOW rc=$KVNC_STOP_RC"
fi
kvnc_dmesg_record "$RESULT_DIR"
test_result_finish
