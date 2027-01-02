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

TESTNAME="KVM_Display_Bringup_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

GUEST_SECONDS=20
BASE_SECONDS=4
SAMPLE_SECONDS=2
STALL_SECONDS=10
CONNECTOR=""

usage() {
    cat <<USAGE
Usage: $0 [--guest-seconds N] [--base-seconds N] [--sample-seconds N]
          [--stall-seconds N] [--connector cardN-NAME]
  --guest-seconds   seconds the KVM guest runs while the display is watched (default 20)
  --base-seconds    baseline window without a guest (default 4)
  --sample-seconds  sampling interval (default 2)
  --stall-seconds   longest allowed interval without display interrupts while the guest runs (default 10)
  --connector       connector to watch (default: preferred connected HDMI/DP/LVDS connector)
USAGE
}

is_uint() {
    case "$1" in
        ""|*[!0-9]*) return 1 ;;
    esac
    return 0
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$1" in
            --guest-seconds) GUEST_SECONDS="$2" ;;
            --base-seconds) BASE_SECONDS="$2" ;;
            --sample-seconds) SAMPLE_SECONDS="$2" ;;
            --stall-seconds) STALL_SECONDS="$2" ;;
            --connector) CONNECTOR="$2" ;;
            *) test_result_finish FAIL "Unknown option=$1" ;;
        esac
        shift 2
    done
}

parse_args "$@"

check_seconds() {
    if ! is_uint "$2" || [ "$2" -lt 1 ] || [ "$2" -gt 3600 ]; then
        test_result_finish FAIL "$1 must be a decimal number of seconds from 1 to 3600, got '$2'"
    fi
}
check_seconds GUEST_SECONDS "$GUEST_SECONDS"
check_seconds BASE_SECONDS "$BASE_SECONDS"
check_seconds SAMPLE_SECONDS "$SAMPLE_SECONDS"
check_seconds STALL_SECONDS "$STALL_SECONDS"

# Connector sampling helpers -------------------------------------------------
conn_status() { tr -d '[:space:]' <"/sys/class/drm/$CONNECTOR/status" 2>/dev/null; }
conn_enabled() { tr -d '[:space:]' <"/sys/class/drm/$CONNECTOR/enabled" 2>/dev/null; }
conn_mode() {
    cm=$(display_connector_cur_mode "$CONNECTOR" 2>/dev/null)
    if [ -z "$cm" ] || [ "$cm" = "-" ]; then
        cm=$(head -n 1 "/sys/class/drm/$CONNECTOR/modes" 2>/dev/null | tr -d '[:space:]')
        [ -n "$cm" ] && cm="sysfs:$cm"
    fi
    printf '%s\n' "$cm"
}
# Prerequisites ----------------------------------------------------------------
pkg_apply_runtime_dependency_policy 2>/dev/null || true
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat awk grep sed tr head uname mkdir sleep; then
    test_result_finish SKIP "Required shell tools remain unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"
ensure_reasonable_clock || log_warn "System clock still looks invalid; log timestamps may be wrong"
wait_for_time_sync || log_info "Clock not synchronized; only monotonic time is used for durations"

case "$(uname -m)" in
    aarch64|arm64) ;;
    *) test_result_finish SKIP "The bundled guest code is AArch64, run on an Arm64 KVM host (uname -m=$(uname -m))" ;;
esac

log_info "Target: $(uname -a)"
log_info "Options: guest=${GUEST_SECONDS}s base=${BASE_SECONDS}s sample=${SAMPLE_SECONDS}s stall=${STALL_SECONDS}s connector=${CONNECTOR:-auto}"

kvm_check_host_ready "$OUT_DIR/before"
host_status=$?
case "$host_status" in
    0) ;;
    2) test_result_finish SKIP "$KVM_HOST_REASON" ;;
    *) test_result_finish FAIL "$KVM_HOST_REASON" ;;
esac
if [ -z "$CONNECTOR" ]; then
    CONNECTOR=$(display_select_primary_connector 2>/dev/null) || CONNECTOR=""
fi
display_summary=$(display_connected_summary 2>/dev/null)
log_info "Connected displays: $display_summary"
if command -v modetest >/dev/null 2>&1; then
    if command -v timeout >/dev/null 2>&1; then
        modetest_cmd="timeout 20 modetest"
    else
        modetest_cmd="modetest"
    fi
    log_info "Running: $modetest_cmd -M msm -c"
    $modetest_cmd -M msm -c 2>&1 | sed -n '1,60p' | while IFS= read -r line; do
        log_info "[modetest] $line"
    done
else
    log_info "modetest not installed, using sysfs/debugfs connector state"
fi
if [ -z "$CONNECTOR" ] || [ "$(conn_status)" != "connected" ]; then
    test_result_finish SKIP "No connected DRM connector (connector='${CONNECTOR}', summary='$display_summary'), no display attached"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3 || [ ! -r "$TOOLS/kvm_vcpu_exit.py" ]; then
    test_result_finish SKIP "The KVM guest needs python3 and the bundled $TOOLS/kvm_vcpu_exit.py"
fi

# Step 1: display is up before any guest ------------------------------------------
base_enabled=$(conn_enabled)
base_mode=$(conn_mode)
log_info "Baseline connector=$CONNECTOR status=$(conn_status) enabled=$base_enabled mode=$base_mode"
if [ "$base_enabled" != "enabled" ]; then
    test_result_finish FAIL "Connector $CONNECTOR is connected but not enabled (enabled='$base_enabled'), the display did not come up"
fi
if [ -z "$base_mode" ]; then
    test_result_finish FAIL "Connector $CONNECTOR is connected and enabled but reports no mode (debugfs state and sysfs modes empty)"
fi
if weston_is_running >/dev/null 2>&1; then
    log_info "Compositor: weston running (pids: $(weston_pids 2>/dev/null))"
else
    log_info "Compositor: weston not running, frame progress is judged from display interrupts only"
fi

FRAME_LOG="$OUT_DIR/frame-source.log"
frame_started=0
if kvm_display_frame_source_start "$CONNECTOR" "$FRAME_LOG" "$base_mode"; then
    log_info "Frame source running pid=$KVM_FRAME_PID: $KVM_FRAME_DESC"
    frame_started=1
else
    log_warn "No frame source started: $KVM_FRAME_DESC"
fi
# shellcheck disable=SC2034 # Shared finish invokes the cleanup.
TEST_RESULT_CLEANUP=kvm_display_frame_source_stop
trap 'kvm_display_frame_source_stop; test_result_finish FAIL "KVM display bring-up interrupted"' HUP INT TERM

irq_base0=$(display_irq_sum)
log_info "Display interrupt sum start=$irq_base0 (lines matching dpu|mdss|mdp|drm in /proc/interrupts)"
sleep "$BASE_SECONDS"
irq_base1=$(display_irq_sum)
base_progress=0
if [ "$irq_base0" != "none" ] && [ "$irq_base1" != "none" ] && [ "$irq_base1" -gt "$irq_base0" ]; then
    base_progress=1
fi
log_info "Baseline window ${BASE_SECONDS}s: irq $irq_base0 -> $irq_base1 presenting=$base_progress"

# Step 2: guest ------------------------------------------------------------------
if ! log_mark=$(kernel_log_mark); then
    test_result_finish SKIP "Display health under a guest needs a readable kernel log (dmesg)"
fi
GUEST_LOG="$OUT_DIR/guest.log"
GUEST_STOP="$OUT_DIR/guest.stop"
GUEST_RC="$OUT_DIR/guest.rc"
GUEST_PYPID="$OUT_DIR/guest.pypid"
rm -f "$GUEST_STOP" "$GUEST_RC"
: >"$GUEST_RC"
: >"$GUEST_PYPID"
guest_pid=""

guest_cleanup() {
    : >"$GUEST_STOP" 2>/dev/null
    if [ -n "$guest_pid" ]; then
        kill "$guest_pid" >/dev/null 2>&1
        wait "$guest_pid" >/dev/null 2>&1
        guest_pid=""
    fi
    if [ -s "$GUEST_PYPID" ]; then
        gc_py=$(cat "$GUEST_PYPID" 2>/dev/null)
        if [ -n "$gc_py" ] && kill -0 "$gc_py" >/dev/null 2>&1; then
            log_info "Stopping in-flight KVM guest client pid=$gc_py (interrupted run, not counted)"
            kill "$gc_py" >/dev/null 2>&1
            gc_n=0
            while kill -0 "$gc_py" >/dev/null 2>&1 && [ "$gc_n" -lt 50 ]; do
                sleep 0.1 2>/dev/null || sleep 1
                gc_n=$((gc_n + 1))
            done
        fi
        : >"$GUEST_PYPID"
    fi
}
guest_all_cleanup() {
    guest_cleanup
    kvm_display_frame_source_stop
}
# shellcheck disable=SC2034 # Shared finish invokes the cleanup.
TEST_RESULT_CLEANUP=guest_all_cleanup
trap 'guest_all_cleanup; test_result_finish FAIL "KVM display bring-up interrupted"' HUP INT TERM

guest_loop() {
    while [ ! -e "$GUEST_STOP" ]; do
        python3 "$TOOLS/kvm_vcpu_exit.py" --timeout 20 >>"$GUEST_LOG" 2>&1 &
        echo "$!" >"$GUEST_PYPID"
        wait "$!"
        echo "$?" >>"$GUEST_RC"
    done
}
log_info "Launch guest: python3 $TOOLS/kvm_vcpu_exit.py --timeout 20 (looped in background for ${GUEST_SECONDS}s, log $GUEST_LOG)"
guest_loop &
guest_pid=$!

# Step 3: watch display while the guest runs -----------------------------------------
t0=$(get_monotonic_seconds)
last_irq=$(display_irq_sum)
last_move=$t0
max_stall=0
samples=0
fail_reason=""
log_info "t(s) status enabled mode irq"
while :; do
    now=$(get_monotonic_seconds)
    el=$((now - t0))
    [ "$el" -ge "$GUEST_SECONDS" ] && break
    sleep "$SAMPLE_SECONDS"
    now=$(get_monotonic_seconds)
    el=$((now - t0))
    st=$(conn_status)
    en=$(conn_enabled)
    md=$(conn_mode)
    irq=$(display_irq_sum)
    samples=$((samples + 1))
    log_info "$el $st $en $md $irq"
    if [ "$st" != "connected" ] || [ "$en" != "enabled" ]; then
        fail_reason="connector $CONNECTOR dropped while the guest ran at t=${el}s (status=$st enabled=$en)"
        break
    fi
    if [ "$md" != "$base_mode" ]; then
        fail_reason="display mode changed from '$base_mode' to '$md' at t=${el}s while the guest ran"
        break
    fi
    if [ "$irq" != "none" ] && [ "$last_irq" != "none" ] && [ "$irq" -gt "$last_irq" ]; then
        last_move=$now
    fi
    last_irq=$irq
    stall=$((now - last_move))
    [ "$stall" -gt "$max_stall" ] && max_stall=$stall
    if [ "$base_progress" -eq 1 ] && [ "$stall" -gt "$STALL_SECONDS" ]; then
        if [ "$frame_started" -eq 1 ] && ! kvm_display_frame_source_alive "$FRAME_LOG"; then
            frame_started=0
            fail_reason="frame source died (test-side, not a display fault): $KVM_FRAME_DIED; no display interrupt for ${stall}s at t=${el}s"
        else
            fail_reason="display stopped presenting: no display interrupt for ${stall}s (limit ${STALL_SECONDS}s) at t=${el}s, irq=$irq"
        fi
        break
    fi
done
guest_cleanup
log_info "Guest window done: samples=$samples max_stall=${max_stall}s base_progress=$base_progress"

if [ -s "$GUEST_LOG" ]; then
    log_file_with_label KVM-guest "$GUEST_LOG" 2>/dev/null || true
fi
guest_runs=$(grep -c . "$GUEST_RC" 2>/dev/null) || guest_runs=0
guest_bad=$(grep -vc '^0$' "$GUEST_RC" 2>/dev/null) || guest_bad=0
log_info "Guest runs completed=$guest_runs nonzero=$guest_bad"

# Step 4: display after guest --------------------------------------------------------
end_st=$(conn_status)
end_en=$(conn_enabled)
end_md=$(conn_mode)
log_info "After guest connector=$CONNECTOR status=$end_st enabled=$end_en mode=$end_md"
if [ "$frame_started" -eq 1 ] && ! kvm_display_frame_source_alive "$FRAME_LOG"; then
    frame_started=0
    log_warn "Frame source died before the window ended: $KVM_FRAME_DIED"
fi
kvm_display_frame_source_stop
if [ -z "$fail_reason" ]; then
    if [ "$end_st" != "connected" ] || [ "$end_en" != "enabled" ] || [ "$end_md" != "$base_mode" ]; then
        fail_reason="display not restored after the guest: status=$end_st enabled=$end_en mode=$end_md expected mode=$base_mode"
    fi
fi

if kernel_log_since "$log_mark" "$OUT_DIR/kernel-window.log"; then
    grep -Ei 'drm|dpu|mdss|msm_dp|hdmi|kvm' "$OUT_DIR/kernel-window.log" |
        grep -Ei '\*ERROR\*|underrun|timed out|timeout|flip_done|BUG:|Oops|WARNING:|kvm.*(fail|error)' >"$OUT_DIR/display-faults.log" 2>/dev/null
    nfault=$(grep -c . "$OUT_DIR/display-faults.log" 2>/dev/null) || nfault=0
    log_info "Kernel window scan: collected=$(grep -c . "$OUT_DIR/kernel-window.log" 2>/dev/null || echo 0) counted=$nfault"
    if [ "$nfault" -gt 0 ]; then
        log_file_with_label DISPLAY-FAULT "$OUT_DIR/display-faults.log" 2>/dev/null || true
        [ -z "$fail_reason" ] && fail_reason="$nfault display or KVM kernel error line(s) during the guest window, first: $(head -n 1 "$OUT_DIR/display-faults.log" | cut -c1-200)"
    fi
else
    log_warn "Kernel log unreadable after the guest window, fault scan not performed"
fi

if [ -z "$fail_reason" ] && [ "$guest_runs" -lt 1 ]; then
    fail_reason="the KVM guest never completed a run in ${GUEST_SECONDS}s (see $GUEST_LOG)"
fi
if [ -z "$fail_reason" ] && [ "$guest_bad" -gt 0 ]; then
    guest_skip=$(grep -c '^2$' "$GUEST_RC" 2>/dev/null) || guest_skip=0
    if [ "$guest_skip" -eq "$guest_runs" ]; then
        test_result_finish SKIP "KVM guest client reported prerequisite unavailable on every run: $(sed -n 's/^kvm-vcpu-exit: SKIP //p' "$GUEST_LOG" | head -n 1)"
    fi
    fail_reason="the KVM guest failed $guest_bad of $guest_runs run(s), rc list: $(tr '\n' ' ' <"$GUEST_RC")"
fi

if [ -n "$fail_reason" ]; then
    test_result_finish FAIL "$fail_reason"
fi
if [ "$base_progress" -eq 0 ] && [ "$frame_started" -eq 1 ]; then
    test_result_finish FAIL "Display did not present while a frame source ran: $KVM_FRAME_DESC, no display interrupt movement (irq $irq_base0 -> $irq_base1) in the ${BASE_SECONDS}s baseline on connector $CONNECTOR mode $base_mode (log $FRAME_LOG)"
fi
if [ "$base_progress" -eq 0 ]; then
    test_result_finish SKIP "Display presenting is not observable: ${KVM_FRAME_DIED:+frame source died ($KVM_FRAME_DIED); }no display interrupt movement (irq $irq_base0 -> $irq_base1) in the ${BASE_SECONDS}s baseline with frame source '$KVM_FRAME_DESC' (log $FRAME_LOG), so a stopped display could not be detected; connector $CONNECTOR stayed connected/enabled in mode $base_mode across $guest_runs guest run(s). Provide modetest or a compositor client that flips frames"
fi
test_result_finish PASS "Connector $CONNECTOR stayed connected and enabled in mode $base_mode and kept presenting (max display IRQ gap ${max_stall}s) across $guest_runs guest run(s)"
