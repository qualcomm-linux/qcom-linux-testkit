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

TESTNAME="Audio_DSP_Capture_Recovery_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

EXERCISE="0"
CARD_ID=""
CAPTURE_PCM=""
PROCESSOR=""
CAPTURE_MIXER=""
TIMEOUT="60"
CAPTURE_SECONDS="2"
RATE="48000"
CHANNELS="1"

# usage
# Print supported options without executing validation.
usage() {
    cat <<USAGE
Usage: $0 [options]
Validate ALSA capture before and after a synthetic crash of the DSP that owns the card.
  --exercise <value>  Explicit opt-in on an isolated target, crashes the DSP
  --card-id <value>  Optional stable ALSA card ID override, otherwise discover
  --capture-pcm <value>  Optional capture PCM number override, otherwise the UCM microphone or the only one
  --processor <value>  Optional exact remoteproc name or owner device override
  --capture-mixer <value>  Mixer settings '<control>=<value>;...' applied before every capture
  --timeout <value>  Per-operation and recovery deadline in seconds
  --capture-seconds <value>  Baseline and recovered capture duration
  --rate <value>  Capture sample rate
  --channels <value>  Capture channel count
USAGE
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
            --capture-pcm)
                CAPTURE_PCM="$2"
                ;;
            --processor)
                PROCESSOR="$2"
                ;;
            --capture-mixer)
                CAPTURE_MIXER="$2"
                ;;
            --timeout)
                TIMEOUT="$2"
                ;;
            --capture-seconds)
                CAPTURE_SECONDS="$2"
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
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat awk grep sed tr uname mkdir mktemp readlink wc od dd; then
    test_result_finish SKIP "Required shell tools remain unavailable after permitted dependency recovery"
fi

if [ "$EXERCISE" != 0 ] && [ "$EXERCISE" != 1 ]; then
    test_result_finish FAIL "--exercise must be 0 or 1"
fi
if [ "$EXERCISE" = 0 ]; then
    test_result_finish SKIP "DSP crash testing requires an isolated target and --exercise 1"
fi
for value in "timeout=$TIMEOUT" "capture-seconds=$CAPTURE_SECONDS" "rate=$RATE" "channels=$CHANNELS"; do
    if ! printf '%s\n' "${value#*=}" | grep -Eq '^[1-9][0-9]{0,5}$'; then
        test_result_finish FAIL "--${value%%=*}='${value#*=}' must be a positive integer of at most 6 digits"
    fi
done
if [ "$TIMEOUT" -gt 600 ] || [ "$CAPTURE_SECONDS" -lt 2 ] || [ "$CAPTURE_SECONDS" -ge "$TIMEOUT" ]; then
    test_result_finish FAIL "--timeout=$TIMEOUT --capture-seconds=$CAPTURE_SECONDS: use a timeout of at most 600 and a capture of at least 2 seconds, shorter than the timeout"
fi
if [ -n "$CARD_ID" ] && ! printf '%s\n' "$CARD_ID" | grep -Eq '^[A-Za-z0-9_]+$'; then
    test_result_finish FAIL "Invalid --card-id='$CARD_ID', use the ALSA card ID ([A-Za-z0-9_]+)"
fi
if [ -n "$CAPTURE_PCM" ] && ! printf '%s\n' "$CAPTURE_PCM" | grep -Eq '^[0-9]+$'; then
    test_result_finish FAIL "Invalid --capture-pcm='$CAPTURE_PCM', use a PCM number"
fi
if [ -n "$PROCESSOR" ] && {
    ! printf '%s\n' "$PROCESSOR" | grep -Eq '^[A-Za-z0-9_.:@-]+$' || [ "$PROCESSOR" = auto ];
}; then
    test_result_finish FAIL "Invalid --processor='$PROCESSOR', use a remoteproc name or owner device, omit it for discovery"
fi
if ! mixer_rows=$(audio_mixer_settings_rows "$CAPTURE_MIXER"); then
    test_result_finish FAIL "Invalid --capture-mixer=$CAPTURE_MIXER, use '<control>=<value>;...'"
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies arecord alsactl amixer readlink stat sort cmp sleep id cut; then
    test_result_finish SKIP "Audio capture recovery tools remain unavailable after permitted dependency recovery"
fi
[ "$(id -u)" = 0 ] || test_result_finish SKIP "DSP injection and mixer restoration require root"
# Seed the wall clock and let time sync settle before the first measurement:
# the recovery deadlines are monotonic, the kernel log marks are not.
ensure_reasonable_clock || log_warn "System clock is still unset, kernel log timestamps may step later"
wait_for_time_sync || true

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create results under CWD=$PWD"
log_info "Test=$TESTNAME kernel=$(uname -r) arch=$(uname -m) artifacts=$OUT_DIR"
# shellcheck disable=SC2034 # audio_common.sh helpers write under LOGDIR.
LOGDIR=$OUT_DIR
audio_detect_runtime_mode 0
if [ "$AUDIO_OVERLAY_ACTIVE" -eq 1 ]; then
    # FF04: on the AudioReach overlay (packagegroup-audioreach) PipeWire and the
    # AudioReach graph own the capture PCMs, raw ALSA capture is not the product path.
    test_result_finish SKIP "AudioReach overlay detected ($AUDIO_OVERLAY_MODE_SOURCE): PipeWire owns the capture PCMs, this suite validates the base-image ALSA capture path"
fi
# Module, symbol and path tokens, not bare "snd" or "soc": those also match
# soc@0 device paths of unrelated drivers.
AUDIO_FAULT_MODULES='remoteproc|q6v5|qcom_pas|glink|rpmsg|smp2p|apr_|gpr_|gprsvc|q6apm|q6prm|q6dsp|audioreach|snd_|sound/soc|lpass'
AUDIO_CAPTURE_ERRORS='crash detected|handling crash|fatal error|watchdog (bite|received|interrupt)|(ASoC|snd|q6|audioreach|gpr).*(failed|timed out)'
MIXER_OWNED=0

# audio_capture_recovery_cleanup
# Stop an owned bounded command, then restore the saved mixer state of the selected card.
audio_capture_recovery_cleanup() {
    acrc_status=0
    bounded_timeout_cancel || acrc_status=1
    if [ "$MIXER_OWNED" = 1 ]; then
        log_info "CMD: alsactl --no-init-fallback -f $OUT_DIR/mixer.state restore $CARD_ID (cleanup, bounded ${TIMEOUT}s)"
        if audio_alsa_restore_mixer_state "$CARD_ID" "$card_device" "$OUT_DIR/mixer.state" \
            "$TIMEOUT" "$OUT_DIR/mixer-restore.log"; then
            MIXER_OWNED=0
        else
            log_file_with_label MIXER-RESTORE "$OUT_DIR/mixer-restore.log" 20
            acrc_status=1
        fi
    fi
    return "$acrc_status"
}
# shellcheck disable=SC2034 # Run once by test_result_finalize.
TEST_RESULT_CLEANUP=audio_capture_recovery_cleanup
trap 'test_result_finish FAIL "DSP capture recovery validation interrupted"' HUP INT TERM

if ! list_remoteproc_instances "$OUT_DIR/remoteprocs.raw"; then
    test_result_finish SKIP "No remoteproc instance is registered under /sys/class/remoteproc, the image exposes no DSP to recover"
fi
log_file_with_label REMOTEPROC "$OUT_DIR/remoteprocs.raw"
log_info "Audio selectors card=${CARD_ID:-runtime-discovery} capture_PCM=${CAPTURE_PCM:-runtime-discovery} processor=${PROCESSOR:-runtime-discovery} capture_mixer=${CAPTURE_MIXER:-none}"
# The ownership pair comes from the playback-capable DSP card, the capture
# PCM is then selected on that same card.
selection_status=0
audio_alsa_recovery_selection "$OUT_DIR/remoteprocs.raw" "$CARD_ID" "" "$PROCESSOR" \
    >"$OUT_DIR/audio-selection" 2>"$OUT_DIR/audio-discovery.log" || selection_status=$?
log_file_with_label AUDIO-DISCOVERY "$OUT_DIR/audio-discovery.log"
case "$selection_status" in
    0)
        ;;
    2)
        test_result_finish FAIL "Processor selector=$PROCESSOR must identify one registered remoteproc"
        ;;
    *)
        test_result_finish SKIP "No unambiguous DSP-owned sound card, provide sysfs supplier links or enabled sound-dai DT ownership, or narrow it with --card-id and --processor"
        ;;
esac
IFS='|' read -r CARD_ID card_index card_device card_inode _pcm _ucm_card _ucm_device \
    rproc name firmware state owner <"$OUT_DIR/audio-selection"
if ! printf '%s\n' "$CARD_ID" | grep -Eq '^[A-Za-z0-9_]+$'; then
    test_result_finish FAIL "Discovered card ID '$CARD_ID' is not a supported ALSA selector ([A-Za-z0-9_]+)"
fi
capture_status=0
capture_route=$(audio_alsa_recovery_capture_pcm "$card_index" "$CAPTURE_PCM" 2>"$OUT_DIR/capture-discovery.log") ||
    capture_status=$?
log_file_with_label CAPTURE-DISCOVERY "$OUT_DIR/capture-discovery.log"
if [ "$capture_status" -ne 0 ]; then
    if [ -n "$CAPTURE_PCM" ] && [ ! -d "/proc/asound/card$card_index/pcm${CAPTURE_PCM}c" ]; then
        registered=""
        for path in /proc/asound/card"$card_index"/pcm*c; do
            [ -d "$path" ] && registered="$registered ${path##*/}"
        done
        test_result_finish FAIL "--capture-pcm=$CAPTURE_PCM is not a capture PCM of card=$CARD_ID, registered:${registered:- none}"
    fi
    if ! ls -d /proc/asound/card"$card_index"/pcm*c >/dev/null 2>&1; then
        test_result_finish SKIP "Card=$CARD_ID registers no capture PCM (/proc/asound/card$card_index has no pcm*c), the board exposes no DSP capture path"
    fi
    test_result_finish SKIP "$(tail -n 1 "$OUT_DIR/capture-discovery.log")"
fi
IFS='|' read -r CAPTURE_PCM ucm_card ucm_device <<CAPTURE_ROUTE
$capture_route
CAPTURE_ROUTE
log_info "Selected card=$CARD_ID index=$card_index capture_PCM=$CAPTURE_PCM device=$card_device UCM=${ucm_card:-none}:${ucm_device:-none}"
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
identity=$(audio_alsa_card_identity "$CARD_ID") ||
    test_result_finish FAIL "Selected card=$CARD_ID index=$card_index device=$card_device disappeared before baseline capture, /proc/asound/card$card_index no longer resolves to it"
if [ "$identity" != "$card_index|$card_device|$card_inode" ]; then
    test_result_finish FAIL "Selected card changed during discovery, expected=$card_index|$card_device|$card_inode now=$identity, no crash was injected"
fi

# audio_capture_route_prepare <card-index> <phase>
# Print and apply the UCM microphone device and the --capture-mixer list of
# this run on the selected card. Returns 1 with the evidence printed.
audio_capture_route_prepare() {
    if [ -n "$ucm_device" ]; then
        log_info "CMD: printf 'open \"$ucm_card\"\\nreset\\nset _verb HiFi\\nset _enadev \"$ucm_device\"\\nlist1 _enadevs\\n' | alsaucm -n -b - ($2)"
        if ! audio_alsa_enable_ucm_hifi_devices "$ucm_card" "$ucm_device" 2>"$OUT_DIR/ucm-enable-$2.log"; then
            log_file_with_label UCM "$OUT_DIR/ucm-enable-$2.log" 20
            AUDIO_ROUTE_ERROR="cannot enable UCM device '$ucm_device' on $ucm_card"
            return 1
        fi
    fi
    [ -n "$mixer_rows" ] || return 0
    while IFS='|' read -r acrp_control acrp_value; do
        [ -z "$acrp_control" ] || log_info "CMD: amixer -c $1 cset iface=MIXER,name='$acrp_control' '$acrp_value' ($2)"
    done <<ROWS
$mixer_rows
ROWS
    if ! audio_alsa_apply_controls "$1" required "$mixer_rows" 2>"$OUT_DIR/mixer-apply-$2.log"; then
        log_file_with_label MIXER "$OUT_DIR/mixer-apply-$2.log" 20
        AUDIO_ROUTE_ERROR="cannot apply --capture-mixer on card index $1: $(tail -n 1 "$OUT_DIR/mixer-apply-$2.log")"
        return 1
    fi
    [ ! -s "$OUT_DIR/mixer-apply-$2.log" ] || log_file_with_label MIXER "$OUT_DIR/mixer-apply-$2.log" 20
}

log_info "CMD: alsactl -f $OUT_DIR/mixer.state store $CARD_ID (bounded ${TIMEOUT}s)"
if ! run_with_bounded_timeout "$TIMEOUT" alsactl -f "$OUT_DIR/mixer.state" store "$CARD_ID" \
    >"$OUT_DIR/mixer-save.log" 2>&1 </dev/null || [ ! -s "$OUT_DIR/mixer.state" ]; then
    log_file_with_label MIXER-SAVE "$OUT_DIR/mixer-save.log" 20
    test_result_finish FAIL "Cannot save the selected card mixer state before injection"
fi
MIXER_OWNED=1
if ! audio_capture_route_prepare "$card_index" baseline; then
    test_result_finish FAIL "Baseline capture route on card=$CARD_ID: $AUDIO_ROUTE_ERROR"
fi
mark=$(kernel_log_mark) || test_result_finish FAIL "Baseline capture lacks a readable kernel log: kernel_log_mark found no dmesg or no readable kernel log"
if ! audio_alsa_validate_raw_capture "$OUT_DIR/baseline-capture.log" "$CARD_ID" "$CAPTURE_PCM" \
    "$CAPTURE_SECONDS" "$RATE" "$CHANNELS" "$TIMEOUT" "$OUT_DIR/baseline.wav"; then
    log_file_with_label BASELINE "$OUT_DIR/baseline-capture.log" 30
    test_result_finish FAIL "Baseline capture failed on card=$CARD_ID PCM=$CAPTURE_PCM ($AUDIO_CAPTURE_SUMMARY ${AUDIO_VALIDATION_SUMMARY:-}), no DSP crash was injected"
fi
log_info "Baseline ${AUDIO_VALIDATION_SUMMARY:-}"
window_status=0
kernel_log_window_error_scan KERNEL-BASELINE "$mark" "$OUT_DIR/kernel-baseline.log" "$AUDIO_FAULT_MODULES" \
    "$AUDIO_CAPTURE_ERRORS" || window_status=$?
case "$window_status" in
    0)
        test_result_finish FAIL "Baseline capture logged $KERNEL_LOG_WINDOW_COUNT kernel fault(s), first: $KERNEL_LOG_WINDOW_FIRST, no DSP crash was injected"
        ;;
    2)
        test_result_finish FAIL "Kernel evidence was lost during baseline capture"
        ;;
esac

# audio_capture_recovery_window_scan [end-mark]
# Scan the kernel log from the injection on. Only the two crash lines of the
# injected crash, the first "crash detected in <name>" and "handling crash #N
# in <name>" of the selected instance, are benign, as exact lines. Any further
# crash line of it is counted like every other error.
audio_capture_recovery_window_scan() {
    acrws_expected=""
    for acrws_text in "crash detected in $name: type watchdog" "handling crash #"; do
        acrws_line=$(grep -F " ${rproc##*/}: $acrws_text" "$OUT_DIR/kernel-recovery.log" 2>/dev/null | head -n 1)
        [ -n "$acrws_line" ] || continue
        acrws_line=$(printf '%s\n' "$acrws_line" | sed 's/[][\\.*^$+?(){}|]/\\&/g')
        acrws_expected="${acrws_expected:+$acrws_expected|}^$acrws_line\$"
    done
    acrws_status=0
    kernel_log_window_error_scan KERNEL-RECOVERY-WINDOW "$crash_mark" "$OUT_DIR/kernel-recovery-window.log" \
        "$AUDIO_FAULT_MODULES" "$AUDIO_CAPTURE_ERRORS" "$acrws_expected" "${1:-}" || acrws_status=$?
    case "$acrws_status" in
        0)
            test_result_record FAIL "The kernel logged $KERNEL_LOG_WINDOW_COUNT fault(s) while $name recovered and the card re-registered, first: $KERNEL_LOG_WINDOW_FIRST"
            ;;
        2)
            test_result_record FAIL "Kernel evidence was lost during the recovery of $name"
            ;;
    esac
    return 0
}

# One window from before the injection to the recovered capture covers the
# DSP restart and the card teardown and re-registration.
crash_mark=$(kernel_log_mark) || test_result_finish FAIL "The recovery window lacks a readable kernel log"
log_info "Injecting a watchdog crash into $name"
log_info "CMD: printf '1\\n' > $debug_dir/crash (rproc_report_crash type watchdog, recovery awaited ${TIMEOUT}s)"
recover_status=0
remoteproc_crash_recover "$rproc" "$TIMEOUT" "$OUT_DIR/kernel-recovery.log" || recover_status=$?
log_file_with_label_escaped KERNEL-RECOVERY "$OUT_DIR/kernel-recovery.log" 60
case "$recover_status" in
    0)
        log_info "Recovered $name in ${REMOTEPROC_RECOVERY_SECONDS}s"
        ;;
    1)
        if kernel_blocked_tasks "$OUT_DIR/blocked-tasks.log"; then
            log_file_with_label BLOCKED-TASK "$OUT_DIR/blocked-tasks.log" 80
        fi
        audio_capture_recovery_window_scan
        test_result_finish FAIL "$name was not recovered within ${TIMEOUT}s of the crash: $REMOTEPROC_RECOVERY_SUMMARY"
        ;;
    2)
        # The control was checked writable above: losing it now is a failure.
        audio_capture_recovery_window_scan
        test_result_finish FAIL "The crash control $debug_dir/crash of $name was writable at selection and disappeared before injection, step=$REMOTEPROC_RECOVERY_REASON"
        ;;
    *)
        audio_capture_recovery_window_scan
        test_result_finish FAIL "Crash injection into $name did not complete, step=$REMOTEPROC_RECOVERY_REASON (crash control $debug_dir/crash, kernel log via dmesg)"
        ;;
esac

# The card re-registers once the DSP services and topology are back. A new
# sysfs inode proves it was freed and created again, even between two polls.
started=$(get_monotonic_seconds)
while :; do
    identity=$(audio_alsa_card_identity "$CARD_ID" 2>/dev/null) || identity=""
    restored_inode=${identity##*|}
    restored_index=${identity%%|*}
    if [ -n "$identity" ] && [ "$restored_inode" != "$card_inode" ] &&
        [ -d "/proc/asound/card$restored_index/pcm${CAPTURE_PCM}c" ]; then
        break
    fi
    if [ "$(($(get_monotonic_seconds) - started))" -ge "$TIMEOUT" ]; then
        audio_capture_recovery_window_scan
        test_result_finish FAIL "Card=$CARD_ID with capture PCM=$CAPTURE_PCM was not re-registered within ${TIMEOUT}s of the DSP recovery, identity=${identity:-absent}"
    fi
    sleep 1
done
restored_device=$(printf '%s\n' "$identity" | cut -d'|' -f2)
log_info "Card index=$restored_index stable_id=$CARD_ID re-registered after $(($(get_monotonic_seconds) - started))s with capture PCM=$CAPTURE_PCM"
if [ "$restored_device" != "$card_device" ]; then
    audio_capture_recovery_window_scan
    test_result_finish FAIL "The selected sound card was re-registered on another runtime device=$restored_device, expected device=$card_device"
fi
if ! audio_alsa_card_uses_remoteproc "$restored_device" "$owner"; then
    audio_capture_recovery_window_scan
    test_result_finish FAIL "Restored sound card device=$restored_device lost its component link to DSP owner=$owner"
fi
# The restart recreates the card and its controls: restore and route again.
log_info "CMD: alsactl --no-init-fallback -f $OUT_DIR/mixer.state restore $CARD_ID (bounded ${TIMEOUT}s)"
if ! audio_alsa_restore_mixer_state "$CARD_ID" "$card_device" "$OUT_DIR/mixer.state" \
    "$TIMEOUT" "$OUT_DIR/mixer-restore.log"; then
    log_file_with_label MIXER-RESTORE "$OUT_DIR/mixer-restore.log" 20
    audio_capture_recovery_window_scan
    test_result_finish FAIL "Cannot restore the saved mixer state on the recovered card"
fi
# The UCM card name from alsaucm is index based (hw:<index>), the recovered
# card can come back under another index.
case "$ucm_card" in
    hw:[0-9]*)
        ucm_card="hw:$restored_index"
        ;;
esac
[ -z "$ucm_device" ] || log_info "Recovered UCM card=$ucm_card device='$ucm_device'"
if ! audio_capture_route_prepare "$restored_index" recovered; then
    audio_capture_recovery_window_scan
    test_result_finish FAIL "Recovered capture route on card=$CARD_ID: $AUDIO_ROUTE_ERROR"
fi
mark=$(kernel_log_mark) || test_result_finish FAIL "Post-recovery capture lacks a readable kernel log"
audio_capture_recovery_window_scan "$mark"
if ! audio_alsa_validate_raw_capture "$OUT_DIR/recovered-capture.log" "$CARD_ID" "$CAPTURE_PCM" \
    "$CAPTURE_SECONDS" "$RATE" "$CHANNELS" "$TIMEOUT" "$OUT_DIR/recovered.wav"; then
    log_file_with_label RECOVERED "$OUT_DIR/recovered-capture.log" 30
    test_result_record FAIL "Capture did not recover on card=$CARD_ID PCM=$CAPTURE_PCM ($AUDIO_CAPTURE_SUMMARY ${AUDIO_VALIDATION_SUMMARY:-})"
else
    log_info "Recovered ${AUDIO_VALIDATION_SUMMARY:-}"
    test_result_record PASS "$name recovered in ${REMOTEPROC_RECOVERY_SECONDS}s, card=$CARD_ID re-registered and capture PCM=$CAPTURE_PCM delivered every frame with signal before and after the crash"
fi
window_status=0
kernel_log_window_error_scan KERNEL-RECOVERED "$mark" "$OUT_DIR/kernel-recovered.log" "$AUDIO_FAULT_MODULES" \
    "$AUDIO_CAPTURE_ERRORS" || window_status=$?
case "$window_status" in
    0)
        test_result_record FAIL "Recovered capture logged $KERNEL_LOG_WINDOW_COUNT kernel fault(s), first: $KERNEL_LOG_WINDOW_FIRST"
        ;;
    2)
        test_result_record FAIL "Kernel evidence was lost during the recovered capture"
        ;;
esac
test_result_finish
