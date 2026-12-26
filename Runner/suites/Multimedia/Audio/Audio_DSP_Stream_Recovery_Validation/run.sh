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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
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
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/audio_common.sh"

TESTNAME="Audio_DSP_Stream_Recovery_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

EXERCISE="0"
CARD_ID=""
PCM=""
PROCESSOR=""
TIMEOUT="60"
PLAY_SECONDS="2"
RATE="48000"
CHANNELS="2"

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Validate stream interruption and playback after a selected DSP synthetic crash, PipeWire on overlay, ALSA on base.
  --exercise <value>  Explicit opt-in on an isolated target
  --card-id <value>  Optional stable ALSA card ID override, otherwise discover
  --pcm <value>  Optional playback PCM override, otherwise discover the route
  --processor <value>  Optional exact remoteproc name or owner device override
  --timeout <value>  Per-operation and recovery deadline in seconds
  --play-seconds <value>  Baseline and recovered playback duration
  --rate <value>  Configured sample rate
  --channels <value>  Configured ALSA channel count, overlay WAVs are stereo
EOF
}

# parse_args <arguments>...
# Parse explicit values before accessing runtime evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$2" in
            --*)
                test_result_finish FAIL "Missing value for $1 before option=$2"
                ;;
        esac
        case "$1" in
            --exercise)
                EXERCISE="$2"
                ;;
            --card-id)
                CARD_ID="$2"
                ;;
            --pcm)
                PCM="$2"
                ;;
            --processor)
                PROCESSOR="$2"
                ;;
            --timeout)
                TIMEOUT="$2"
                ;;
            --play-seconds)
                PLAY_SECONDS="$2"
                ;;
            --rate)
                RATE="$2"
                ;;
            --channels)
                CHANNELS="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

pkg_apply_runtime_dependency_policy
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat awk grep sed tr uname mkdir mktemp date readlink wc; then
    test_result_finish SKIP "Required shell tools remain unavailable after permitted dependency recovery"
fi


if [ "$EXERCISE" != 0 ] && [ "$EXERCISE" != 1 ]; then
    test_result_finish FAIL "--exercise must be 0 or 1"
fi
if [ "$EXERCISE" = 0 ]; then
    test_result_finish SKIP "DSP crash testing requires an isolated target and --exercise 1"
fi
for value in "$TIMEOUT" "$PLAY_SECONDS" "$RATE" "$CHANNELS"; do
    if ! printf '%s\n' "$value" | grep -Eq '^[1-9][0-9]{0,5}$'; then
        test_result_finish FAIL "Timeout, duration, rate and channel count must be positive integers"
    fi
done
if [ "$TIMEOUT" -gt 600 ] || [ "$PLAY_SECONDS" -lt 2 ] || [ "$PLAY_SECONDS" -ge "$TIMEOUT" ]; then
    test_result_finish FAIL "Use timeout at most 600, playback at least 2 seconds and shorter than timeout"
fi
if [ -n "$CARD_ID" ] && ! printf '%s\n' "$CARD_ID" | grep -Eq '^[A-Za-z0-9_]+$'; then
    test_result_finish FAIL "Invalid card ID override"
fi
if [ -n "$PCM" ] && ! printf '%s\n' "$PCM" | grep -Eq '^[0-9]+$'; then
    test_result_finish FAIL "Invalid PCM number override"
fi
if [ -n "$PROCESSOR" ] && {
    ! printf '%s\n' "$PROCESSOR" | grep -Eq '^[A-Za-z0-9_.:@-]+$' || [ "$PROCESSOR" = auto ];
}; then
    test_result_finish FAIL "Invalid explicit processor selector, omit --processor for discovery"
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies aplay alsactl amixer readlink stat sort cmp sleep id cut; then
    test_result_finish SKIP "Audio recovery tools remain unavailable after permitted dependency recovery"
fi
[ "$(id -u)" = 0 ] || test_result_finish SKIP "DSP injection and mixer restoration require root"

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create results under CWD=$PWD"
log_info "Test=$TESTNAME kernel=$(uname -r) arch=$(uname -m) artifacts=$OUT_DIR"
# AudioReach overlay images route playback through PipeWire, base images through ALSA.
# shellcheck disable=SC2034 # Overlay helpers in audio_common.sh write under LOGDIR.
LOGDIR=$OUT_DIR
audio_detect_runtime_mode 0
# Faults attributed to the DSP, its transports or the audio stack fail the test.
AUDIO_FAULT_MODULES='remoteproc|q6v5|qcom_pas|glink|rpmsg|smp2p|apr|gpr|q6apm|q6prm|audioreach|snd|soc|lpass'
AUDIO_PLAYBACK_ERRORS='crash detected|handling crash|fatal error|watchdog (bite|received|interrupt)|(ASoC|snd|q6|audioreach|gpr).*(failed|timed out)'
STREAM_PID=""
MIXER_OWNED=0
SINK=""

# audio_recovery_cleanup
# Stop the owned stream, then restore the saved mixer state of the selected card.
audio_recovery_cleanup() {
    arc_status=0
    bounded_timeout_cancel || arc_status=1
    if [ -n "$STREAM_PID" ]; then
        kill_process "$STREAM_PID" || arc_status=1
        wait "$STREAM_PID" 2>/dev/null || true
        STREAM_PID=""
    fi
    if [ "$AUDIO_OVERLAY_ACTIVE" -eq 1 ]; then
        audio_restore_overlay_services || arc_status=1
    fi
    if [ "$MIXER_OWNED" = 1 ]; then
        if audio_alsa_restore_mixer_state "$CARD_ID" "$card_device" "$OUT_DIR/mixer.state" \
            "$TIMEOUT" "$OUT_DIR/mixer-restore.log"; then
            MIXER_OWNED=0
        else
            log_file_with_label MIXER-RESTORE "$OUT_DIR/mixer-restore.log" 20
            arc_status=1
        fi
    fi
    return "$arc_status"
}
# shellcheck disable=SC2034 # Run once by test_result_finalize.
TEST_RESULT_CLEANUP=audio_recovery_cleanup
trap 'test_result_finish FAIL "DSP stream recovery validation interrupted"' HUP INT TERM

if ! list_remoteproc_instances "$OUT_DIR/remoteprocs.raw"; then
    test_result_finish SKIP "No remoteproc instance is registered under /sys/class/remoteproc, the image exposes no DSP to recover"
fi
log_file_with_label REMOTEPROC "$OUT_DIR/remoteprocs.raw"
log_info "Audio selectors card=${CARD_ID:-runtime-discovery} PCM=${PCM:-runtime-discovery} processor=${PROCESSOR:-runtime-discovery}"
selection_status=0
audio_alsa_recovery_selection "$OUT_DIR/remoteprocs.raw" "$CARD_ID" "$PCM" "$PROCESSOR" \
    >"$OUT_DIR/audio-selection" 2>"$OUT_DIR/audio-discovery.log" || selection_status=$?
log_file_with_label AUDIO-DISCOVERY "$OUT_DIR/audio-discovery.log"
case "$selection_status" in
    0)
        ;;
    2)
        test_result_finish FAIL "Processor selector=$PROCESSOR must identify one registered remoteproc"
        ;;
    *)
        test_result_finish SKIP "No unambiguous DSP-owned playback route, provide sysfs supplier links or enabled sound-dai DT ownership and a UCM speaker device or configured PCM, selectors only narrow discovery"
        ;;
esac
IFS='|' read -r CARD_ID card_index card_device card_inode PCM ucm_card ucm_device \
    rproc name firmware state owner <"$OUT_DIR/audio-selection"
if ! printf '%s\n' "$CARD_ID" | grep -Eq '^[A-Za-z0-9_]+$'; then
    test_result_finish FAIL "Discovered card ID is not a supported ALSA selector"
fi
log_info "Selected card=$CARD_ID index=$card_index PCM=$PCM device=$card_device UCM=${ucm_card:-none}:${ucm_device:-none}"
log_info "Selected remoteproc=$rproc name=$name firmware=$firmware owner=$owner state=$state"
[ "$state" = running ] || test_result_finish FAIL "Selected processor=$name is initially $state, a crash recovery test needs a running DSP"
if ! debug_dir=$(remoteproc_debugfs_path "$rproc") || [ ! -w "$debug_dir/crash" ]; then
    test_result_finish SKIP "No writable remoteproc crash control for $name, mount debugfs on /sys/kernel/debug with CONFIG_DEBUG_FS to inject the crash"
fi
if ! policy=$(remoteproc_policy "$rproc" recovery); then
    test_result_finish SKIP "Recovery policy of $name is unreadable in sysfs and debugfs, automatic recovery cannot be confirmed"
fi
if [ "$policy" != enabled ]; then
    test_result_finish SKIP "Recovery policy of $name is $policy, the kernel would not restart it, the policy is left unchanged"
fi
# Recheck the identity before using the discovered card, enumeration may change.
identity=$(audio_alsa_card_identity "$CARD_ID") || test_result_finish FAIL "Selected card disappeared before baseline playback"
if [ "$identity" != "$card_index|$card_device|$card_inode" ]; then
    test_result_finish FAIL "Selected card changed during discovery, no crash was injected"
fi
if ! audio_alsa_card_uses_remoteproc "$card_device" "$owner"; then
    test_result_finish FAIL "Selected card lost its DSP component link before baseline playback"
fi
if [ "$AUDIO_OVERLAY_ACTIVE" -eq 1 ]; then
    if ! audio_prepare_desktop_audio_environment 1; then
        test_result_finish FAIL "Cannot prepare the audio session for overlay PipeWire playback"
    fi
    if ! audio_validate_overlay_readiness playback speakers; then
        test_result_finish FAIL "${AUDIO_OVERLAY_FAILURE_REASON:-Overlay PipeWire speaker route is not ready}, no DSP crash was injected"
    fi
    SINK=${AUDIO_OVERLAY_READY_ROUTE#*|}
    if ! audio_generate_u8_stereo_wav "$OUT_DIR/playback.wav" "$PLAY_SECONDS" "$RATE" 2>"$OUT_DIR/wav.log"; then
        test_result_finish FAIL "Cannot generate the ${PLAY_SECONDS}s playback WAV, $(cat "$OUT_DIR/wav.log")"
    fi
    log_info "Overlay PipeWire sink=$SINK, playback uses a ${PLAY_SECONDS}s stereo WAV at ${RATE} Hz"
else
    if [ ! -d "/proc/asound/card$card_index/pcm${PCM}p" ]; then
        test_result_finish FAIL "Selected playback PCM disappeared before baseline playback"
    fi
    if ! run_with_bounded_timeout "$TIMEOUT" alsactl -f "$OUT_DIR/mixer.state" store "$CARD_ID" \
        >"$OUT_DIR/mixer-save.log" 2>&1 </dev/null || [ ! -s "$OUT_DIR/mixer.state" ]; then
        log_file_with_label MIXER-SAVE "$OUT_DIR/mixer-save.log" 20
        test_result_finish FAIL "Cannot save the selected card mixer state before injection"
    fi
    MIXER_OWNED=1
    if [ -n "$ucm_device" ] &&
        ! audio_alsa_enable_ucm_hifi_devices "$ucm_card" "$ucm_device" 2>"$OUT_DIR/ucm-enable.log"; then
        log_file_with_label UCM "$OUT_DIR/ucm-enable.log" 20
        test_result_finish FAIL "Cannot enable UCM device '$ucm_device' on $ucm_card for the baseline route"
    fi
    if ! run_with_bounded_timeout "$TIMEOUT" amixer -c "$CARD_ID" controls \
        >"$OUT_DIR/controls-before.log" 2>&1 </dev/null; then
        test_result_finish FAIL "Cannot capture selected card controls"
    fi
    sed 's/^numid=[0-9][0-9]*,//' "$OUT_DIR/controls-before.log" | sort >"$OUT_DIR/controls-before.sorted"
fi
mark=$(kernel_log_mark) || test_result_finish SKIP "Baseline playback requires a readable kernel log"
baseline_status=0
if [ "$AUDIO_OVERLAY_ACTIVE" -eq 1 ]; then
    audio_pipewire_validate_playback "$OUT_DIR/baseline-playback.log" "$SINK" "$OUT_DIR/playback.wav" \
        "$PLAY_SECONDS" "$((PLAY_SECONDS + 10))" || baseline_status=$?
else
    audio_alsa_validate_raw_playback "$OUT_DIR/baseline-playback.log" "$CARD_ID" "$PCM" \
        "$PLAY_SECONDS" "$RATE" "$CHANNELS" "$TIMEOUT" || baseline_status=$?
fi
if [ "$baseline_status" -ne 0 ]; then
    log_file_with_label BASELINE "$OUT_DIR/baseline-playback.log" 20
    test_result_finish FAIL "Baseline playback failed on card=$CARD_ID ${SINK:+sink=$SINK }PCM=$PCM, no DSP crash was injected"
fi
window_status=0
kernel_log_window_faults "$mark" "$OUT_DIR/kernel-baseline.log" "$AUDIO_FAULT_MODULES" \
    "$AUDIO_PLAYBACK_ERRORS" || window_status=$?
case "$window_status" in
    0)
        log_file_with_label_escaped KERNEL-BASELINE "$OUT_DIR/kernel-baseline.log.faults" 20
        test_result_finish FAIL "Baseline playback logged kernel faults, no DSP crash was injected"
        ;;
    2)
        test_result_finish FAIL "Kernel evidence was lost during baseline playback"
        ;;
esac

if [ "$AUDIO_OVERLAY_ACTIVE" -eq 1 ]; then
    # The stream outlasts the recovery deadline, its client is bounded on its own.
    STREAM_SECONDS=$((TIMEOUT * 2))
    STREAM_BUDGET=$((STREAM_SECONDS + TIMEOUT))
    if ! audio_generate_u8_stereo_wav "$OUT_DIR/stream.wav" "$STREAM_SECONDS" "$RATE" 2>"$OUT_DIR/wav.log"; then
        test_result_finish FAIL "Cannot generate the ${STREAM_SECONDS}s stream WAV, $(cat "$OUT_DIR/wav.log")"
    fi
    audio_pipewire_play_file "$STREAM_BUDGET" "$SINK" "$OUT_DIR/stream.wav" \
        >"$OUT_DIR/interrupted-stream.log" 2>&1 </dev/null &
    STREAM_PID=$!
    stream_started=$(get_monotonic_seconds)
    while ! grep -Eq 'paused -> streaming|stream time:' "$OUT_DIR/interrupted-stream.log"; do
        if ! kill -0 "$STREAM_PID" 2>/dev/null ||
            [ "$(($(get_monotonic_seconds) - stream_started))" -ge "$TIMEOUT" ]; then
            log_file_with_label STREAM "$OUT_DIR/interrupted-stream.log" 20
            test_result_finish FAIL "PipeWire playback to sink=$SINK did not start streaming, no DSP crash was injected"
        fi
        sleep 1
    done
    # Let the DSP render the stream before the crash.
    sleep 1
    if ! kill -0 "$STREAM_PID" 2>/dev/null; then
        log_file_with_label STREAM "$OUT_DIR/interrupted-stream.log" 20
        test_result_finish FAIL "PipeWire stream ended before the DSP crash"
    fi
    log_info "PipeWire stream of ${STREAM_SECONDS}s is streaming to sink=$SINK"
else
    # An infinite owned stream cannot finish naturally before the injection.
    aplay -D "hw:CARD=$CARD_ID,DEV=$PCM" -t raw -f S16_LE -r "$RATE" \
        -c "$CHANNELS" /dev/zero >"$OUT_DIR/interrupted-stream.log" 2>&1 </dev/null &
    STREAM_PID=$!
    started=$(get_monotonic_seconds)
    while ! audio_alsa_pcm_owned_running "$card_index" "$PCM" "$STREAM_PID"; do
        if ! kill -0 "$STREAM_PID" 2>/dev/null ||
            [ "$(($(get_monotonic_seconds) - started))" -ge "$TIMEOUT" ]; then
            log_file_with_label STREAM "$OUT_DIR/interrupted-stream.log" 20
            test_result_finish FAIL "Owned playback did not enter RUNNING, no DSP crash was injected"
        fi
        sleep 1
    done
    cat /proc/asound/card"$card_index"/pcm"$PCM"p/sub*/status >"$OUT_DIR/running-status.log" ||
        test_result_finish FAIL "Cannot retain owned PCM evidence"
fi

log_info "Injecting a watchdog crash into $name through $debug_dir/crash"
recover_status=0
remoteproc_crash_recover "$rproc" "$TIMEOUT" "$OUT_DIR/kernel-recovery.log" || recover_status=$?
log_file_with_label_escaped KERNEL-RECOVERY "$OUT_DIR/kernel-recovery.log" 60
case "$recover_status" in
    0)
        log_info "Recovered $name in ${REMOTEPROC_RECOVERY_SECONDS}s"
        ;;
    1)
        # Blocked kernel tasks locate a stalled recovery.
        if kernel_blocked_tasks "$OUT_DIR/blocked-tasks.log"; then
            log_file_with_label BLOCKED-TASK "$OUT_DIR/blocked-tasks.log" 80
        fi
        test_result_finish FAIL "$name was not recovered within ${TIMEOUT}s of the crash, state=$(get_remoteproc_state "$rproc")"
        ;;
    2)
        test_result_finish SKIP "The crash control of $name disappeared before injection"
        ;;
    *)
        test_result_finish FAIL "Crash injection into $name failed or the kernel log became unreadable"
        ;;
esac
kernel_log_filter_faults "$OUT_DIR/kernel-recovery.log" "$AUDIO_FAULT_MODULES" \
    >"$OUT_DIR/kernel-recovery.faults" 2>/dev/null || true
if [ -s "$OUT_DIR/kernel-recovery.faults" ]; then
    log_file_with_label_escaped RECOVERY-FAULT "$OUT_DIR/kernel-recovery.faults" 40
    test_result_record FAIL "The kernel logged faults while $name recovered from the crash"
fi

# wait_pids_bounded reaps the stream, and stops it at the deadline.
stream_wait_ok=1
stream_deadline=$TIMEOUT
if [ "$AUDIO_OVERLAY_ACTIVE" -eq 1 ]; then
    stream_deadline=$((STREAM_BUDGET + 5 - ($(get_monotonic_seconds) - stream_started)))
fi
wait_pids_bounded "$stream_deadline" "$OUT_DIR/stream-wait.status" "$STREAM_PID" || stream_wait_ok=0
# Already reaped, do not signal a reused PID.
STREAM_PID=""
log_file_with_label STREAM "$OUT_DIR/interrupted-stream.log" 20
stream_status=$(awk 'NR == 1 {print $2}' "$OUT_DIR/stream-wait.status")
stream_status=${stream_status:-0}
if [ "$stream_wait_ok" -eq 0 ] || [ "$stream_status" -eq 124 ]; then
    test_result_finish FAIL "The interrupted playback client hung after DSP recovery"
fi
if [ "$AUDIO_OVERLAY_ACTIVE" -eq 1 ]; then
    # PipeWire may end the client with an error or keep it running to the end.
    if [ "$stream_status" -eq 0 ]; then
        stream_outcome="completed after the recovery"
    else
        stream_outcome="ended with status=$stream_status"
    fi
    log_info "The interrupted PipeWire stream $stream_outcome"
elif [ "$stream_status" -eq 0 ] ||
    ! grep -Eq 'No such device|File descriptor in bad state|Device or resource unavailable' "$OUT_DIR/interrupted-stream.log"; then
    test_result_finish FAIL "Infinite playback did not terminate with an ALSA device-disconnect error, status=$stream_status"
else
    stream_outcome="was disconnected"
fi

# The card re-registers once the DSP services and topology are back.
started=$(get_monotonic_seconds)
while :; do
    identity=$(audio_alsa_card_identity "$CARD_ID" 2>/dev/null) || identity=""
    restored_inode=${identity##*|}
    restored_index=${identity%%|*}
    if [ -n "$identity" ] && [ "$AUDIO_OVERLAY_ACTIVE" -eq 1 ]; then
        break
    fi
    if [ -n "$identity" ] && [ "$restored_inode" != "$card_inode" ] &&
        [ -d "/proc/asound/card$restored_index/pcm${PCM}p" ]; then
        break
    fi
    if [ "$(($(get_monotonic_seconds) - started))" -ge "$TIMEOUT" ]; then
        test_result_finish FAIL "Card=$CARD_ID with PCM=$PCM was not re-registered within ${TIMEOUT}s of the DSP recovery, identity=${identity:-absent}"
    fi
    sleep 1
done
restored_device=$(printf '%s\n' "$identity" | cut -d'|' -f2)
log_info "Card index=$restored_index stable_id=$CARD_ID present after $(($(get_monotonic_seconds) - started))s, re-registered=$([ "$restored_inode" != "$card_inode" ] && echo yes || echo no)"
if [ "$restored_device" != "$card_device" ]; then
    test_result_finish FAIL "The selected sound card was re-registered on another runtime device=$restored_device"
fi
if ! audio_alsa_card_uses_remoteproc "$restored_device" "$owner"; then
    test_result_finish FAIL "Restored sound card lost its selected DSP component link"
fi
if [ "$AUDIO_OVERLAY_ACTIVE" -eq 1 ]; then
    if ! audio_wait_overlay_route playback speakers "$OUT_DIR/route-recovered" "$TIMEOUT"; then
        test_result_finish FAIL "The PipeWire speaker route did not return within ${TIMEOUT}s of the DSP recovery"
    fi
    SINK=${AUDIO_OVERLAY_READY_ROUTE#*|}
    log_info "PipeWire speaker sink=$SINK is ready after the DSP recovery"
else
    if ! audio_alsa_restore_mixer_state "$CARD_ID" "$card_device" "$OUT_DIR/mixer.state" \
        "$TIMEOUT" "$OUT_DIR/mixer-restore.log"; then
        log_file_with_label MIXER-RESTORE "$OUT_DIR/mixer-restore.log" 20
        test_result_finish FAIL "Cannot restore the saved mixer state on the recovered card"
    fi
    if [ -n "$ucm_device" ] &&
        ! audio_alsa_enable_ucm_hifi_devices "$ucm_card" "$ucm_device" 2>"$OUT_DIR/ucm-enable-recovered.log"; then
        log_file_with_label UCM "$OUT_DIR/ucm-enable-recovered.log" 20
        test_result_finish FAIL "Cannot re-enable UCM device '$ucm_device' on the recovered card"
    fi
    if ! run_with_bounded_timeout "$TIMEOUT" amixer -c "$CARD_ID" controls \
        >"$OUT_DIR/controls-after.log" 2>&1 </dev/null; then
        test_result_finish FAIL "Cannot capture recovered card controls"
    fi
    sed 's/^numid=[0-9][0-9]*,//' "$OUT_DIR/controls-after.log" | sort >"$OUT_DIR/controls-after.sorted"
    if ! cmp -s "$OUT_DIR/controls-before.sorted" "$OUT_DIR/controls-after.sorted"; then
        test_result_finish FAIL "Selected ALSA control inventory changed after DSP recovery, see $OUT_DIR/controls-*.sorted"
    fi
fi
mark=$(kernel_log_mark) || test_result_finish FAIL "Post-recovery playback lacks a readable kernel log"
recovered_status=0
if [ "$AUDIO_OVERLAY_ACTIVE" -eq 1 ]; then
    audio_pipewire_validate_playback "$OUT_DIR/recovered-playback.log" "$SINK" "$OUT_DIR/playback.wav" \
        "$PLAY_SECONDS" "$((PLAY_SECONDS + 10))" || recovered_status=$?
else
    audio_alsa_validate_raw_playback "$OUT_DIR/recovered-playback.log" "$CARD_ID" "$PCM" \
        "$PLAY_SECONDS" "$RATE" "$CHANNELS" "$TIMEOUT" || recovered_status=$?
fi
if [ "$recovered_status" -ne 0 ]; then
    log_file_with_label RECOVERED "$OUT_DIR/recovered-playback.log" 20
    test_result_record FAIL "Playback did not recover on the same card and ${SINK:+PipeWire sink=$SINK}${SINK:-PCM=$PCM}"
else
    test_result_record PASS "$name recovered in ${REMOTEPROC_RECOVERY_SECONDS}s, the interrupted stream $stream_outcome, the playback route was restored and hardware playback completed"
fi
window_status=0
kernel_log_window_faults "$mark" "$OUT_DIR/kernel-recovered.log" "$AUDIO_FAULT_MODULES" \
    "$AUDIO_PLAYBACK_ERRORS" || window_status=$?
case "$window_status" in
    0)
        log_file_with_label_escaped KERNEL-RECOVERED "$OUT_DIR/kernel-recovered.log.faults" 20
        test_result_record FAIL "Recovered playback logged kernel faults"
        ;;
    2)
        test_result_record FAIL "Kernel evidence was lost during recovered playback"
        ;;
esac
test_result_finish
