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
# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kvm.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_display.sh"

TESTNAME="KVM_Display_Bringup_KPI"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

SAMPLES=5
WINDOW_SECONDS=4
MIN_RATIO_PCT=""

usage() {
    echo "Usage: $0 [--samples N] [--window-seconds N] [--min-ratio-pct N]"
    echo "  --min-ratio-pct  optional goal: guest median IRQ rate >= N percent of the idle median"
}

while [ "$#" -gt 0 ]; do
    if [ "$1" = --help ]; then
        usage
        test_result_finish SKIP "Help requested, no test executed"
    fi
    if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        test_result_finish FAIL "Missing value for $1"
    fi
    case "$1" in
        --samples) SAMPLES="$2" ;;
        --window-seconds) WINDOW_SECONDS="$2" ;;
        --min-ratio-pct) MIN_RATIO_PCT="$2" ;;
        *) test_result_finish FAIL "Unknown option=$1" ;;
    esac
    shift 2
done
case "$SAMPLES$WINDOW_SECONDS$MIN_RATIO_PCT" in
    *[!0-9]*) test_result_finish FAIL "--samples, --window-seconds and --min-ratio-pct must be decimal numbers" ;;
esac
if [ "$SAMPLES" -lt 3 ] || [ "$SAMPLES" -gt 100 ] || [ "$WINDOW_SECONDS" -lt 1 ] || [ "$WINDOW_SECONDS" -gt 60 ]; then
    test_result_finish FAIL "--samples must be 3..100 and --window-seconds 1..60"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"
ensure_reasonable_clock || log_warn "System clock still looks invalid; log timestamps may be wrong"
wait_for_time_sync || log_info "Clock not synchronized; only monotonic time is used for durations"
case "$(uname -m)" in
    aarch64|arm64) ;;
    *) test_result_finish SKIP "The bundled guest code is AArch64 (uname -m=$(uname -m))" ;;
esac
if [ "$(display_connected_summary 2>/dev/null)" = "none" ]; then
    log_info "DRM connectors (/sys/class/drm/card*-*/status; name status enabled type modes first-mode current):"
    display_list_connectors 2>/dev/null | while IFS= read -r kpi_c; do log_info "  $kpi_c"; done
    test_result_finish SKIP "No connected DRM connector (every /sys/class/drm/card*-*/status listed above reads other than connected), display interrupt rate has no display to measure"
fi
if [ "$(display_irq_sum)" = "none" ]; then
    test_result_finish SKIP "No dpu/mdss/mdp/drm line in /proc/interrupts, display interrupt rate is not observable"
fi
kvm_check_host_ready "$OUT_DIR/before"
case "$?" in
    0) ;;
    2) test_result_finish SKIP "$KVM_HOST_REASON" ;;
    *) test_result_finish FAIL "$KVM_HOST_REASON" ;;
esac
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3 || [ ! -r "$TOOLS/kvm_vcpu_exit.py" ]; then
    test_result_finish SKIP "The KVM guest needs python3 and $TOOLS/kvm_vcpu_exit.py"
fi
log_info "Target: $(uname -a)"
log_info "Workload: display interrupts (/proc/interrupts dpu|mdss|mdp|drm) per second, idle vs KVM guest loop, samples=$SAMPLES window=${WINDOW_SECONDS}s warm-up=1 window"

STOP="$OUT_DIR/guest.stop"
guest_pid=""
KPI_CONN=$(display_select_primary_connector 2>/dev/null) || KPI_CONN=""
kpi_mode=""
if [ -n "$KPI_CONN" ]; then
    kpi_mode=$(display_connector_cur_mode "$KPI_CONN" 2>/dev/null)
fi
frame_started=0
if [ -n "$KPI_CONN" ] && kvm_display_frame_source_start "$KPI_CONN" "$OUT_DIR/frame-source.log" "$kpi_mode"; then
    frame_started=1
    log_info "Frame source running pid=$KVM_FRAME_PID: $KVM_FRAME_DESC (connector $KPI_CONN chosen by display_select_primary_connector, same helper as the validation suite; mode '$kpi_mode')"
else
    log_warn "No frame source started (connector '$KPI_CONN'): $KVM_FRAME_DESC"
fi
guest_cleanup() {
    kvm_display_frame_source_stop
    : >"$STOP" 2>/dev/null
    if [ -n "$guest_pid" ]; then
        kill "$guest_pid" >/dev/null 2>&1
        wait "$guest_pid" >/dev/null 2>&1
        guest_pid=""
    fi
    if [ -s "$OUT_DIR/guest.pypid" ]; then
        gc_py=$(cat "$OUT_DIR/guest.pypid" 2>/dev/null)
        gc_n=0
        while [ -n "$gc_py" ] && kill -0 "$gc_py" >/dev/null 2>&1 && [ "$gc_n" -lt 50 ]; do
            kill "$gc_py" >/dev/null 2>&1
            sleep 0.1 2>/dev/null || sleep 1
            gc_n=$((gc_n + 1))
        done
        : >"$OUT_DIR/guest.pypid"
    fi
}
# shellcheck disable=SC2034 # Shared finish invokes the cleanup.
TEST_RESULT_CLEANUP=guest_cleanup
trap 'guest_cleanup; test_result_finish FAIL "KVM display KPI interrupted"' HUP INT TERM

# Append SAMPLES rates (IRQ per 1000 s scaled x1000 to stay integer) to file $1.
measure() {
    m_n=0
    sleep "$WINDOW_SECONDS"
    while [ "$m_n" -lt "$SAMPLES" ]; do
        m_a=$(display_irq_sum)
        m_t0=$(get_monotonic_ms)
        sleep "$WINDOW_SECONDS"
        m_b=$(display_irq_sum)
        m_t1=$(get_monotonic_ms)
        m_ms=$((m_t1 - m_t0))
        [ "$m_ms" -lt 1 ] && m_ms=1
        m_rate=$(((m_b - m_a) * 1000 / m_ms))
        echo "$m_rate" >>"$1"
        log_info "sample $((m_n + 1)) irq=$m_a->$m_b window_ms=$m_ms rate=${m_rate}/s"
        m_n=$((m_n + 1))
    done
}
stats() {
    sort -n "$1" | awk '{v[NR]=$1} END {printf "median=%d min=%d max=%d", v[int((NR+1)/2)], v[1], v[NR]}'
}
median() { sort -n "$1" | awk '{v[NR]=$1} END {print v[int((NR+1)/2)]}'; }

: >"$OUT_DIR/idle.txt"
: >"$OUT_DIR/guest.txt"
log_info "Phase idle (no guest)"
measure "$OUT_DIR/idle.txt"
rm -f "$STOP"
guest_loop() {
    while [ ! -e "$STOP" ]; do
        python3 "$TOOLS/kvm_vcpu_exit.py" --timeout 20 >>"$OUT_DIR/guest.log" 2>&1 &
        echo "$!" >"$OUT_DIR/guest.pypid"
        wait "$!"
    done
}
log_info "Phase guest: python3 $TOOLS/kvm_vcpu_exit.py --timeout 20 looped in background"
guest_loop &
guest_pid=$!
measure "$OUT_DIR/guest.txt"
if [ "$frame_started" -eq 1 ] && ! kvm_display_frame_source_alive "$OUT_DIR/frame-source.log"; then
    frame_started=0
    log_warn "Frame source died during the measurement: $KVM_FRAME_DIED"
fi
guest_cleanup

idle_med=$(median "$OUT_DIR/idle.txt")
guest_med=$(median "$OUT_DIR/guest.txt")
{
    echo "phase   $(stats "$OUT_DIR/idle.txt" | sed 's/^/idle   /') unit=irq/s"
    echo "phase   $(stats "$OUT_DIR/guest.txt" | sed 's/^/guest  /') unit=irq/s"
} | tee "$OUT_DIR/kpi-table.txt" | while IFS= read -r line; do log_info "[KPI] $line"; done

if [ "${guest_med:-0}" -le 0 ] && [ "${idle_med:-0}" -le 0 ] && [ "$frame_started" -eq 1 ]; then
    test_result_finish FAIL "Display interrupt rate is 0 idle and with a guest although frame source '$KVM_FRAME_DESC' ran on $KPI_CONN"
fi
if [ "${guest_med:-0}" -le 0 ] && [ "${idle_med:-0}" -le 0 ]; then
    test_result_finish SKIP "Display interrupt rate is 0 idle and with a guest (no live frame source: ${KVM_FRAME_DIED:-$KVM_FRAME_DESC}), nothing to measure"
fi
if [ "${guest_med:-0}" -le 0 ]; then
    test_result_finish FAIL "Display interrupts stopped with a guest running: idle median ${idle_med}/s, guest median ${guest_med}/s"
fi
if [ -n "$MIN_RATIO_PCT" ]; then
    need=$((idle_med * MIN_RATIO_PCT / 100))
    if [ "$guest_med" -lt "$need" ]; then
        test_result_finish FAIL "Guest display IRQ median ${guest_med}/s below goal ${need}/s (${MIN_RATIO_PCT}% of idle ${idle_med}/s)"
    fi
fi
test_result_finish PASS "Display IRQ rate median idle ${idle_med}/s, with guest ${guest_med}/s (goal ${MIN_RATIO_PCT:-none})"
