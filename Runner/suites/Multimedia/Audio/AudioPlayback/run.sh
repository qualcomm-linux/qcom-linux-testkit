#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Keep test-owned artifacts under the invocation directory, not inherited TMPDIR.
AUDIO_WORK_DIR="$(pwd -P)" || exit 1
TMPDIR="$AUDIO_WORK_DIR"
export TMPDIR
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ---- Source init_env & tools ----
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
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/audio_common.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video.sh"

# audio_prepare_test_packages() in audio_common.sh reuses these helpers.
# Source the provider only when it was not already loaded by a shared library.
if ! command -v pkg_detect_os_id >/dev/null 2>&1 &&
   [ -r "$TOOLS/lib_pkg_provider.sh" ]; then
  # shellcheck disable=SC1090,SC1091
  . "$TOOLS/lib_pkg_provider.sh"
fi

SYSTEMD_AVAILABLE=0
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
  SYSTEMD_AVAILABLE=1
fi

TESTNAME="AudioPlayback"
RESULT_TESTNAME="$TESTNAME"
RES_SUFFIX="" # Optional suffix for unique result files (e.g., "Config1")
# RES_FILE and LOGDIR are resolved by the early non-consuming pre-parser

# Pre-parse the options required by privileged Audio preparation without
# consuming the original argument list. The normal parser below still receives
# the complete CLI unchanged.
AUDIO_OVERLAY_REQUESTED=0
AUDIO_EARLY_HELP_REQUESTED=0
AUDIO_EARLY_EXPECT=""

for arg in "$@"; do
  case "$AUDIO_EARLY_EXPECT" in
    res-suffix)
      RES_SUFFIX="$arg"
      AUDIO_EARLY_EXPECT=""
      continue
      ;;
    lava-testcase-id)
      RESULT_TESTNAME="$arg"
      AUDIO_EARLY_EXPECT=""
      continue
      ;;
  esac

  case "$arg" in
    --overlay)
      AUDIO_OVERLAY_REQUESTED=1
      ;;
    --res-suffix)
      AUDIO_EARLY_EXPECT="res-suffix"
      ;;
    --lava-testcase-id)
      AUDIO_EARLY_EXPECT="lava-testcase-id"
      ;;
    --help|-h)
      AUDIO_EARLY_HELP_REQUESTED=1
      ;;
  esac
done

export AUDIO_OVERLAY_REQUESTED

# ---- Assets ----
AUDIO_TAR_URL="${AUDIO_TAR_URL:-https://github.com/qualcomm-linux/qcom-linux-testkit/releases/download/AudioClips-v1.1/AudioClips.tar.gz}"
export AUDIO_TAR_URL

# ------------- Defaults / CLI -------------
AUDIO_BACKEND="${AUDIO_BACKEND:-}"
EXPECTED_DT_COMPATIBLE=""
DT_FIT_IMAGE=""
if [ "${SINK_CHOICE+x}" = x ]; then
  AUDIO_PLAYBACK_ROUTE_EXPLICIT=1
  AUDIO_PLAYBACK_ROUTE_SOURCE="environment"
else
  SINK_CHOICE="auto"
  AUDIO_PLAYBACK_ROUTE_EXPLICIT=0
  AUDIO_PLAYBACK_ROUTE_SOURCE="automatic"
fi
FORMATS="" # Will be set to default only if using legacy mode
DURATIONS="" # Will be set to default only if using legacy mode
LOOPS="${LOOPS:-1}"
TIMEOUT="${TIMEOUT:-0}" # 0 = no timeout (recommended)
REGISTRATION_TIMEOUT=90
STRICT="${STRICT:-0}"
DMESG_SCAN="${DMESG_SCAN:-1}"
VERBOSE=0
EXTRACT_AUDIO_ASSETS="${EXTRACT_AUDIO_ASSETS:-true}"
ENABLE_NETWORK_DOWNLOAD="${ENABLE_NETWORK_DOWNLOAD:-false}" # Default: no network operations
AUDIO_CLIPS_BASE_DIR="${AUDIO_CLIPS_BASE_DIR:-}" # Custom path for audio clips (CI use)

# Only the explicit --overlay option enables AudioReach package preparation.
# AUDIO_OVERLAY_REQUESTED was derived above without consuming the CLI.
AUDIO_PLAYBACK_VOLUME="${AUDIO_PLAYBACK_VOLUME:-1.0}"
export AUDIO_OVERLAY_REQUESTED AUDIO_PLAYBACK_VOLUME

AUDIO_BOOTSTRAP_MODE="${AUDIO_BOOTSTRAP_MODE:-auto}"
AUDIO_RUNTIME_DIR="${AUDIO_RUNTIME_DIR:-}"
MINIMAL_RAMDISK_MODE=0
AUDIO_STARTED_PIDS=""
AUDIO_CREATED_RUNTIME_DIR=0
AUDIO_SYSTEMD_MANAGED=0
AUDIO_ALSA_PLAYBACK_DEVICE=""
AUDIO_ALSA_PLAYBACK_PROBE_LOG=""
AUDIO_PIPEWIRE_PLAY_COMMAND=""
export AUDIO_BOOTSTRAP_MODE AUDIO_RUNTIME_DIR AUDIO_STARTED_PIDS AUDIO_CREATED_RUNTIME_DIR MINIMAL_RAMDISK_MODE AUDIO_SYSTEMD_MANAGED AUDIO_ALSA_PLAYBACK_DEVICE AUDIO_ALSA_PLAYBACK_PROBE_LOG

# New clip-based testing options
CLIP_NAMES="" # Explicit clip names to test (e.g., "play_48KHz_16b_2ch play_8KHz_8b_1ch")
CLIP_FILTER="" # Filter pattern for clips (e.g., "48KHz" or "16b")
USE_CLIP_DISCOVERY="${USE_CLIP_DISCOVERY:-auto}" # auto|true|false

# Network bring-up knobs (match video behavior)
if [ -z "${NET_STABILIZE_SLEEP:-}" ]; then
  NET_STABILIZE_SLEEP="5"
fi
if [ -z "${TOP_LEVEL_RUN:-}" ]; then
  TOP_LEVEL_RUN="1"
fi

SSID=""
PASSWORD=""

usage() {
  cat <<EOF_USAGE
Usage: $0 [options]
  --backend {pipewire|pulseaudio|alsa}
  --expected-dt-compatible TEXT  Require this exact active DT compatible
  --fit-image PATH               Verify EFI selection using the supplied boot FIT
  --sink {auto|speaker|speakers|headphone|headphones|headset|null}
  --overlay
      On Debian or CentOS, ensure the Qualcomm AudioReach package set before
      playback. Both prepare the regular-user PipeWire runtime. Without this flag,
      detect the image runtime from AudioReach modules, otherwise use base audio.
      Yocto uses image-provided components.
      Overlay selects PipeWire only and checks runtime audio-device access.
      Ubuntu reports SKIP because AudioReach is not enabled there.
  --formats "wav" # Legacy matrix mode only
  --durations "short|short medium" # Legacy matrix mode only (not recommended for new tests)
  --clip-name "play_48KHz_16b_2ch" # Test specific clip(s) by name (space-separated)
                                     # Also supports playback_config1, playback_config2, ..., playback_config30
  --clip-filter "48KHz" # Filter clips by pattern
  --res-suffix SUFFIX # Suffix for unique result file (e.g., "Config1")
                                     # Generates AudioPlayback_SUFFIX.res instead of AudioPlayback.res
  --loops N
  --timeout SECS # 0 uses clip duration plus grace in discovery mode
  --registration-timeout SECS # ALSA card/PCM deadline, default: 90 (0=check once)
  --enable-network-download
  --audio-clips-path PATH # Custom location for audio clips (CI use)
  --audio-bootstrap {auto|true|false}
  --runtime-dir PATH
  --strict
  --no-dmesg
  --no-extract-assets
  --ssid SSID
  --password PASS
  --verbose
  --help

Environment:
  AUDIO_PLAYBACK_VOLUME
       PipeWire volume applied to the dynamically discovered physical sink.
       Default: 1.0. Null sinks are not unmuted or assigned a volume.

  AUDIO_PACKAGE_PROFILE
       On Ubuntu, select package preparation profile: auto, server, or desktop.
       Auto selects desktop only when graphical.target is active.

  AUDIO_PACKAGE_UPDATE=1
       On Ubuntu, upgrade already installed packages in the selected Audio profile.

Testing Modes:
  Clip Discovery Mode (Recommended):
    - Auto-discovers clips from AudioClips directory
    - Use --clip-name or --clip-filter to select specific clips
    - Provides descriptive test case names based on audio format
    - Examples:
        $0 --clip-name "playback_config1 playback_config7"
        $0 --clip-filter "48KHz"
        $0 --clip-name "playback_config1" --res-suffix "Config1" # CI/LAVA use

  Legacy Matrix Mode:
    - Uses --formats and --durations to generate test matrix
    - Maintained for backward compatibility
    - Example:
        $0 --formats "wav" --durations "short medium"
EOF_USAGE
}

# Keep desktop service recovery inside the prepared user manager. Preserve the
# existing broad best-effort recovery only for native/Yocto execution.
audio_playback_restart_backend_best_effort() {
  aprbbe_backend="$1"

  if [ "$AUDIO_PLAYBACK_DESKTOP_ROOT_MODE" -ne 1 ]; then
    audio_restart_services_best_effort
    return $?
  fi

  case "$aprbbe_backend" in
    pipewire)
      audio_restart_pipewire_service "1/1"
      ;;
    pulseaudio)
      audio_run_as_test_user \
        --require-session \
        systemctl --user restart pulseaudio
      ;;
    *)
      return 1
      ;;
  esac
}

# On desktop user-mode systems, manual daemon bootstrap is replaced by one user-service recovery
# attempt. Native and minimal Yocto images retain their existing bootstrap path.
audio_playback_bootstrap_backend_if_needed() {
  if [ "$AUDIO_PLAYBACK_DESKTOP_ROOT_MODE" -ne 1 ]; then
    audio_bootstrap_backend_if_needed
    return $?
  fi

  case "${AUDIO_BACKEND:-pipewire}" in
    pipewire|'')
      audio_restart_pipewire_service "1/1"
      ;;
    pulseaudio)
      audio_run_as_test_user \
        --require-session \
        systemctl --user restart pulseaudio
      ;;
    *)
      return 1
      ;;
  esac
}

# --help must not install packages, change user groups, create output files, or
# start a systemd user manager.
if [ "$AUDIO_EARLY_HELP_REQUESTED" -eq 1 ]; then
  usage
  exit 0
fi

# Resolve root-owned result and log paths before privileged preparation.
if [ -n "$RES_SUFFIX" ]; then
  RES_FILE="$AUDIO_WORK_DIR/${TESTNAME}_${RES_SUFFIX}.res"
  LOGDIR="$AUDIO_WORK_DIR/results/${TESTNAME}_${RES_SUFFIX}"
  log_info "Using unique result file: $RES_FILE"
  log_info "Using unique log directory: $LOGDIR"
else
  RES_FILE="$AUDIO_WORK_DIR/${TESTNAME}.res"
  LOGDIR="$AUDIO_WORK_DIR/results/${TESTNAME}"
fi

# Clear the result file before any check, so that the publisher reads only the
# result of this run.
test_result_init "$RESULT_TESTNAME" "$RES_FILE" || exit 1

if ! LOGDIR="$(audio_create_run_directory "$LOGDIR")"; then
  log_fail "$TESTNAME FAIL - cannot create artifacts under CWD=$AUDIO_WORK_DIR"
  echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
  exit 1
fi
log_info "Run artifacts: $LOGDIR"
TMPDIR="$LOGDIR"
export TMPDIR

# Package and udev preparation remain privileged and run exactly once. The
# complete runner remains the root orchestrator on Debian and CentOS.
if ! command -v audio_prepare_test_packages >/dev/null 2>&1; then
  log_fail "$TESTNAME FAIL - required helper is unavailable: audio_prepare_test_packages"
  echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
  exit 1
fi

audio_prepare_test_packages \
  "$AUDIO_OVERLAY_REQUESTED"
audio_prepare_rc=$?

case "$audio_prepare_rc" in
  0)
    ;;
  2)
    log_skip "$TESTNAME SKIP - AudioReach kernel package changed, reboot required"
    echo "$RESULT_TESTNAME SKIP" >"$RES_FILE"
    exit 0
    ;;
  3)
    log_skip "$TESTNAME SKIP - AudioReach is not enabled for Ubuntu, rerun without --overlay to validate the base Audio stack"
    echo "$RESULT_TESTNAME SKIP" >"$RES_FILE"
    exit 0
    ;;
  *)
    log_fail "$TESTNAME FAIL - audio package preparation failed"
    echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
    exit 1
    ;;
esac

# Root owns orchestration outputs and downloaded assets.
if ! mkdir -p "$LOGDIR"; then
  log_fail "$TESTNAME FAIL - failed to create log directory: $LOGDIR"
  echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
  exit 1
fi

if ! : >"$LOGDIR/summary.txt"; then
  log_fail "$TESTNAME FAIL - failed to initialize summary file: $LOGDIR/summary.txt"
  echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
  exit 1
fi

AUDIO_ALSA_PLAYBACK_PROBE_LOG="$LOGDIR/alsa_playback_probe.log"
export AUDIO_ALSA_PLAYBACK_PROBE_LOG
if ! : >"$AUDIO_ALSA_PLAYBACK_PROBE_LOG"; then
  log_fail "$TESTNAME FAIL - failed to initialize ALSA playback probe evidence: $AUDIO_ALSA_PLAYBACK_PROBE_LOG"
  echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
  exit 1
fi

# Parse playback arguments after privileged package preparation.
parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --expected-dt-compatible|--fit-image)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        log_fail "$TESTNAME FAIL - $1 requires a value"
        return 1
      fi
      case "$1" in
        --expected-dt-compatible)
          EXPECTED_DT_COMPATIBLE="$2"
          ;;
        --fit-image)
          DT_FIT_IMAGE="$2"
          ;;
      esac
      shift 2
      ;;
    --overlay)
      AUDIO_OVERLAY_REQUESTED=1
      export AUDIO_OVERLAY_REQUESTED
      shift
      ;;
    --backend)
      AUDIO_BACKEND="$2"
      shift 2
      ;;
    --sink)
      SINK_CHOICE="$2"
      AUDIO_PLAYBACK_ROUTE_EXPLICIT=1
      AUDIO_PLAYBACK_ROUTE_SOURCE="command-line"
      shift 2
      ;;
    --formats)
      FORMATS="$2"
      USE_CLIP_DISCOVERY=false # Explicit formats = use old matrix mode
      shift 2
      ;;
    --durations)
      DURATIONS="$2"
      USE_CLIP_DISCOVERY=false # Explicit durations = use old matrix mode
      shift 2
      ;;
    --clip-name)
      CLIP_NAMES="$2"
      USE_CLIP_DISCOVERY=true
      shift 2
      ;;
    --clip-filter)
      CLIP_FILTER="$2"
      USE_CLIP_DISCOVERY=true
      shift 2
      ;;
    --res-suffix)
      RES_SUFFIX="$2"
      shift 2
      ;;
    --lava-testcase-id)
      RESULT_TESTNAME="$2"
      shift 2
      ;;
    --loops)
      LOOPS="$2"
      shift 2
      ;;
    --timeout)
      TIMEOUT="$2"
      shift 2
      ;;
    --registration-timeout)
      if [ "$#" -lt 2 ] || ! is_unsigned_number "$2" ||
         ! [ "$2" -le 3600 ] 2>/dev/null; then
        log_fail "--registration-timeout requires an integer from 0 to 3600 seconds"
        return 1
      fi
      REGISTRATION_TIMEOUT="$2"
      shift 2
      ;;
    --audio-bootstrap)
      AUDIO_BOOTSTRAP_MODE="$2"
      export AUDIO_BOOTSTRAP_MODE
      shift 2
      ;;
    --runtime-dir)
      AUDIO_RUNTIME_DIR="$2"
      export AUDIO_RUNTIME_DIR
      shift 2
      ;;
    --strict)
      case "$2" in
        --*|"")
          STRICT=1
          shift
          ;;
        *)
          STRICT="$2"
          shift 2
          ;;
      esac
      ;;
    --no-dmesg)
      DMESG_SCAN=0
      shift
      ;;
    --no-extract-assets)
      EXTRACT_AUDIO_ASSETS=false
      shift
      ;;
    --enable-network-download)
      ENABLE_NETWORK_DOWNLOAD=true
      shift
      ;;
    --audio-clips-path)
      AUDIO_CLIPS_BASE_DIR="$2"
      shift 2
      ;;
    --ssid)
      # shellcheck disable=SC2034
      SSID="$2"
      shift 2
      ;;
    --password)
      # shellcheck disable=SC2034
      PASSWORD="$2"
      shift 2
      ;;
    --verbose)
      export VERBOSE=1
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      log_warn "Unknown option: $1"
      shift
      ;;
    esac
  done
}

if ! parse_args "$@"; then
  test_result_init "$RESULT_TESTNAME" "$RES_FILE" || exit 1
  test_result_record FAIL "$TESTNAME FAIL - invalid command line"
  test_result_finish
fi

# Resolve assets against invocation CWD before any audio service preparation.
AUDIO_CLIPS_BASE_DIR="${AUDIO_CLIPS_BASE_DIR:-$AUDIO_WORK_DIR/AudioClips}"
case "$AUDIO_CLIPS_BASE_DIR" in
  /*)
    ;;
  *)
    AUDIO_CLIPS_BASE_DIR="$AUDIO_WORK_DIR/$AUDIO_CLIPS_BASE_DIR"
    ;;
esac
export AUDIO_CLIPS_BASE_DIR

if ! audio_validate_clip_selectors "$CLIP_NAMES"; then
  test_result_init "$RESULT_TESTNAME" "$RES_FILE" || exit 1
  test_result_record FAIL "$TESTNAME FAIL - malformed clip selector, see accepted syntax above"
  test_result_finish
fi

# Check for conflicting parameters (discovery vs legacy mode)
if { [ -n "$CLIP_NAMES" ] || [ -n "$CLIP_FILTER" ]; } && { [ -n "$FORMATS" ] || [ -n "$DURATIONS" ]; }; then
  log_error "Cannot mix clip discovery parameters (--clip-name, --clip-filter) with legacy matrix parameters (--formats, --durations)"
  log_error "Please use either clip discovery mode OR legacy matrix mode, not both"
  test_result_init "$RESULT_TESTNAME" "$RES_FILE" || exit 1
  test_result_record FAIL "$TESTNAME FAIL - conflicting clip discovery and legacy matrix options"
  test_result_finish
fi

# Set defaults for legacy mode parameters only if using legacy mode
if [ "$USE_CLIP_DISCOVERY" = "false" ]; then
  FORMATS="${FORMATS:-wav}"
  DURATIONS="${DURATIONS:-short}"
fi

# Determine whether to use clip discovery or legacy matrix mode
if [ "$USE_CLIP_DISCOVERY" = "auto" ]; then
  # Auto mode: use clip discovery if AudioClips directory exists with .wav files
  clips_dir="${AUDIO_CLIPS_BASE_DIR:-AudioClips}"
  if [ -d "$clips_dir" ]; then
    # Check for .wav files using shell glob pattern
    wav_found=false
    for wav_file in "$clips_dir"/*.wav; do
      if [ -f "$wav_file" ]; then
        # Found at least one .wav file
        wav_found=true
        break
      fi
    done

    if [ "$wav_found" = "true" ]; then
      USE_CLIP_DISCOVERY=true
      log_info "Auto-detected clip discovery mode (found clips in $clips_dir)"
    else
      USE_CLIP_DISCOVERY=false
      log_info "Auto-detected legacy matrix mode (no clips found in $clips_dir)"
    fi
  else
    USE_CLIP_DISCOVERY=false
    log_info "Auto-detected legacy matrix mode (no clips directory found)"
  fi
fi

# Validate CLI option conflicts
if [ -n "$CLIP_NAMES" ] && [ -n "$CLIP_FILTER" ]; then
  log_warn "Both --clip-name and --clip-filter specified"
  log_info "Using --clip-name (ignoring --clip-filter)"
  CLIP_FILTER=""
fi

# Validate numeric parameters
case "$LOOPS" in
  ''|*[!0-9]*)
    log_error "Invalid --loops value: $LOOPS (must be positive integer)"
    test_result_init "$RESULT_TESTNAME" "$RES_FILE" || exit 1
    test_result_record FAIL "$TESTNAME FAIL - invalid --loops value: $LOOPS"
    test_result_finish
    ;;
esac

if [ "$LOOPS" -le 0 ] 2>/dev/null; then
  log_error "Invalid --loops value: $LOOPS (must be positive)"
  test_result_init "$RESULT_TESTNAME" "$RES_FILE" || exit 1
  test_result_record FAIL "$TESTNAME FAIL - invalid --loops value: $LOOPS"
  test_result_finish
fi


# Preserve the existing opt-in asset-download and network policy.
if [ -n "$SSID" ] && [ -n "$PASSWORD" ]; then
  ENABLE_NETWORK_DOWNLOAD=true
fi

# --- Rootfs minimum size check (mirror video policy) ---
if [ "$TOP_LEVEL_RUN" -eq 1 ]; then
  ensure_rootfs_min_size 2
else
  log_info "Sub-run: skipping rootfs size check (already performed)."
fi

# --- Smart network gating: only connect if needed ---
if [ "$TOP_LEVEL_RUN" -eq 1 ]; then
  if [ "${EXTRACT_AUDIO_ASSETS}" = "true" ]; then
    # First check: Do we have all files we need?
    clips_ready=1
    if [ "$USE_CLIP_DISCOVERY" = "true" ]; then
      if audio_has_runnable_discovery_clips; then
        log_info "Runnable discovery clips present locally, skipping all network operations"
        clips_ready=0
      fi
    else
      if audio_check_clips_available "$FORMATS" "$DURATIONS"; then
        log_info "All required audio clips present locally, skipping all network operations"
        clips_ready=0
      fi
    fi

    if [ "$clips_ready" -ne 0 ]; then
      # Files missing - check if network download is enabled
      if [ "${ENABLE_NETWORK_DOWNLOAD}" = "true" ]; then
        log_info "Audio clips missing, network download enabled - bringing network online"
        # Now check network status and bring up if needed
        NET_RC="1"
        if command -v check_network_status_rc >/dev/null 2>&1; then
          check_network_status_rc
          NET_RC="$?"
        elif command -v check_network_status >/dev/null 2>&1; then
          check_network_status >/dev/null 2>&1
          NET_RC="$?"
        fi

        case "$NET_RC" in
          0)
            log_info "Network is already reachable, skipping interface reconfiguration"
            ;;
          2)
            log_warn "A valid IP address is already assigned, skipping Wi-Fi and DHCP reconfiguration"
            log_info "The audio asset download will validate direct HTTPS reachability"
            ;;
          *)
            video_step "" "Bring network online (Wi-Fi credentials if provided)"
            ensure_network_online || true
            sleep "${NET_STABILIZE_SLEEP}"
            ;;
        esac

        # Download and extract audio clips tarball
        log_info "Downloading audio clips from: $AUDIO_TAR_URL"
        log_info "exec: audio_fetch_assets_from_url \"$AUDIO_TAR_URL\""
        if audio_fetch_assets_from_url "$AUDIO_TAR_URL"; then
          log_info "Audio clips downloaded and extracted successfully"
        else
          log_error "Failed to download or extract audio clips from: $AUDIO_TAR_URL"
          log_skip "$TESTNAME SKIP - audio asset preparation failed, see the download or extraction diagnostics above. Provide HTTPS access, curl or wget and working gzip-tar extraction, or pre-provision clips under ${AUDIO_CLIPS_BASE_DIR:-AudioClips}"
          echo "$RESULT_TESTNAME SKIP" >"$RES_FILE"
          exit 0
        fi
      else
        log_skip "$TESTNAME SKIP - Required audio clips not found locally and network download disabled"
        log_info "To download audio clips, run with: --enable-network-download"
        log_info "Or manually download from: $AUDIO_TAR_URL"
        echo "$RESULT_TESTNAME SKIP" >"$RES_FILE"
        exit 0
      fi
    fi
  fi
else
  log_info "Sub-run: skipping initial network bring-up."
fi


if [ "$USE_CLIP_DISCOVERY" = true ]; then
  clip_selection_rc=0
  CLIPS_TO_TEST="$(discover_and_filter_clips "$CLIP_NAMES" "$CLIP_FILTER")" || clip_selection_rc=$?
  if [ "$clip_selection_rc" -ne 0 ]; then
    test_result_init "$RESULT_TESTNAME" "$RES_FILE" || exit 1
    if [ "$clip_selection_rc" -eq 3 ]; then
      test_result_record SKIP "$TESTNAME SKIP - requested clip assets are unavailable in $AUDIO_CLIPS_BASE_DIR, use the listed filenames/selectors or provision the matching WAV files"
    else
      test_result_record FAIL "$TESTNAME FAIL - clip selection or discovery failed, check selector syntax, directory access and discovery tools"
    fi
    test_result_finish
  fi
fi

if ! audio_dt_fit_preflight "$LOGDIR/dt-fit-preflight" \
    "$EXPECTED_DT_COMPATIBLE" "$DT_FIT_IMAGE"; then
  test_result_init "$RESULT_TESTNAME" "$RES_FILE" || exit 1
  test_result_record FAIL "$TESTNAME FAIL - DT/FIT preflight failed, inspect $LOGDIR/dt-fit-preflight"
  test_result_finish
fi

SINK_REQUESTED="$SINK_CHOICE"
SINK_CHOICE="$(
  audio_normalize_playback_route "$SINK_REQUESTED" 2>/dev/null
)" || {
  log_fail "$TESTNAME FAIL - invalid sink '$SINK_REQUESTED', expected auto, speaker, speakers, headphone, headphones, headset, or null"
  echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
  exit 1
}
if [ "$SINK_CHOICE" = "auto" ]; then
  AUDIO_PLAYBACK_ROUTE_EXPLICIT=0
fi
export SINK_CHOICE AUDIO_PLAYBACK_ROUTE_EXPLICIT AUDIO_PLAYBACK_ROUTE_SOURCE

# Resolve the effective runtime independently of explicit package preparation.
audio_detect_runtime_mode "$AUDIO_OVERLAY_REQUESTED"

# The ALSA backend validates base images. On runtime-detected AudioReach
# modules without --overlay, an ALSA request is not applicable.
if [ "$AUDIO_BACKEND" = "alsa" ] && [ "$AUDIO_OVERLAY_ACTIVE" -eq 1 ] &&
   [ "$AUDIO_OVERLAY_REQUESTED" -eq 0 ]; then
  test_result_init "$RESULT_TESTNAME" "$RES_FILE" || exit 1
  test_result_record SKIP "$TESTNAME SKIP - the ALSA backend applies to base images, the AudioReach runtime is active"
  test_result_finish
fi

# Preserve an explicit backend request. Automatic fallback is only appropriate
# when backend selection was left in auto mode.
AUDIO_BACKEND="$(audio_backend_for_mode "$AUDIO_BACKEND" "$AUDIO_OVERLAY_ACTIVE")" || {
  log_fail "$TESTNAME FAIL - AudioReach runtime requires --backend pipewire or automatic backend selection"
  echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
  exit 1
}
AUDIO_BACKEND_REQUESTED="$AUDIO_BACKEND"
export AUDIO_BACKEND_REQUESTED

# Prefer the dedicated PipeWire playback alias. Some distributions provide
# only pw-cat, whose explicit --playback mode is the same client capability.
if command -v pw-play >/dev/null 2>&1; then
  AUDIO_PIPEWIRE_PLAY_COMMAND="pw-play"
elif command -v pw-cat >/dev/null 2>&1 &&
     pw-cat --help 2>&1 | grep -q -- '--playback'; then
  AUDIO_PIPEWIRE_PLAY_COMMAND="pw-cat"
fi

# Prepare only the desktop user capabilities required by the selected mode.
# Explicit base ALSA playback needs group membership but no systemd user
# manager. Overlay and managed backends require the user session.
AUDIO_PLAYBACK_USER_MANAGER_REQUIRED=1
if [ "$AUDIO_OVERLAY_ACTIVE" -eq 0 ] &&
   [ "$AUDIO_BACKEND" = "alsa" ]; then
  AUDIO_PLAYBACK_USER_MANAGER_REQUIRED=0
fi

if ! command -v audio_prepare_desktop_audio_environment >/dev/null 2>&1; then
  log_fail "$TESTNAME FAIL - required helper is unavailable: audio_prepare_desktop_audio_environment"
  echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
  exit 1
fi

if ! audio_prepare_desktop_audio_environment \
    "$AUDIO_PLAYBACK_USER_MANAGER_REQUIRED"; then
  log_fail "$TESTNAME FAIL - desktop Audio environment preparation failed"
  echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
  exit 1
fi

AUDIO_PLAYBACK_DESKTOP_ROOT_MODE=0
if command -v pkg_detect_os_id >/dev/null 2>&1; then
  AUDIO_PLAYBACK_OS_ID="$(pkg_detect_os_id 2>/dev/null || echo unknown)"
else
  AUDIO_PLAYBACK_OS_ID="$(
    sed -n 's/^ID=//p' /etc/os-release 2>/dev/null |
      sed -n '1p' |
      sed 's/^"//;s/"$//' |
      tr '[:upper:]' '[:lower:]'
  )"
fi

case "$AUDIO_PLAYBACK_OS_ID" in
  debian|centos)
    AUDIO_PLAYBACK_DESKTOP_ROOT_MODE=1
    ;;
esac

# Desktop Ubuntu images run PipeWire and the PulseAudio compatibility server in
# the logged-in user's session. The test itself is often launched by root, so
# command-level backend probes and players must join that session rather than
# querying root's empty runtime directory. Headless Ubuntu Server has no such
# runtime evidence and retains direct root ALSA execution.
if ! command -v audio_configure_ubuntu_desktop_session >/dev/null 2>&1; then
  log_fail "$TESTNAME FAIL - required helper is unavailable: audio_configure_ubuntu_desktop_session"
  echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
  exit 1
fi

audio_configure_ubuntu_desktop_session "$AUDIO_PLAYBACK_OS_ID"
if [ "${AUDIO_USE_DESKTOP_SESSION:-0}" -eq 1 ]; then
  AUDIO_PLAYBACK_DESKTOP_ROOT_MODE=1
fi

export AUDIO_PLAYBACK_DESKTOP_ROOT_MODE AUDIO_USE_DESKTOP_SESSION

# Auto-enable network download if WiFi credentials provided
if [ -n "$SSID" ] && [ -n "$PASSWORD" ]; then
  log_info "WiFi credentials provided, auto-enabling network download"
  ENABLE_NETWORK_DOWNLOAD=true
fi

# A requested package transition that needs reboot must not start the DSP.
if [ "$AUDIO_OVERLAY_REQUESTED" -eq 1 ] &&
   [ "${AUDIO_OVERLAY_REBOOT_REQUIRED:-0}" -eq 1 ]; then
  test_result_init "$RESULT_TESTNAME" "$RES_FILE" || exit 1
  test_result_record SKIP "$TESTNAME SKIP - AudioReach kernel package changed, reboot required"
  test_result_finish
fi

# Start an image-provisioned audio remoteproc before backend and device
# discovery. Platforms without an applicable remoteproc continue unchanged.
audio_prepare_audio_remoteproc
audio_remoteproc_rc=$?

case "$audio_remoteproc_rc" in
  0)
    if [ "$AUDIO_OVERLAY_ACTIVE" -eq 0 ] &&
       [ "$SINK_CHOICE" != "null" ] &&
       { [ -z "$AUDIO_BACKEND" ] || [ "$AUDIO_BACKEND" = "alsa" ]; } &&
       ! audio_wait_for_alsa_registration playback "$REGISTRATION_TIMEOUT"; then
      log_fail "$TESTNAME FAIL - ${AUDIO_REMOTE_PROC_REASON:-audio remoteproc prepared but ALSA playback registration is incomplete}, inspect the diagnostic artifacts and inventory above"
      echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
      exit 1
    fi
    ;;
  2)
    log_info "Audio remoteproc preflight not applicable: ${AUDIO_REMOTE_PROC_REASON:-no matching remoteproc}"
    ;;
  *)
    audio_collect_remoteproc_diagnostics "$LOGDIR/remoteproc-preflight" || true
    log_fail "$TESTNAME FAIL - audio remoteproc preflight failed: ${AUDIO_REMOTE_PROC_REASON:-unknown remoteproc error}"
    echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
    exit 1
    ;;
esac

# Install cleanup before any overlay service reset, including early failures.
trap 'audio_cleanup_runtime' EXIT
trap 'exit 1' HUP INT TERM

# Shared readiness checks clients before service preparation for both explicit
# and runtime-detected overlays. Package opt-in remains separate.
if [ "$AUDIO_OVERLAY_ACTIVE" -eq 1 ] &&
   ! audio_validate_overlay_readiness playback "$SINK_CHOICE"; then
  audio_discovery_finish playback "AudioReach overlay readiness failed after DSP preparation"
fi

if [ "$SYSTEMD_AVAILABLE" -eq 0 ]; then
  MINIMAL_RAMDISK_MODE=1
  export MINIMAL_RAMDISK_MODE
  log_info "Detected minimal ramdisk environment (systemd unavailable)"
else
  log_info "Detected standard userspace environment (systemd available)"
fi

# Ensure we run from the testcase dir
AUDIO_CLIPS_BASE_DIR="${AUDIO_CLIPS_BASE_DIR:-$AUDIO_WORK_DIR/AudioClips}"
export AUDIO_CLIPS_BASE_DIR
test_path="$(find_test_case_by_name "$TESTNAME" 2>/dev/null || echo "$SCRIPT_DIR")"
if ! cd "$test_path"; then
  log_error "cd failed: $test_path"
  echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
  exit 1
fi

log_info "---------------- Starting $TESTNAME ----------------"
# --- Platform details (robust logging; prefer helpers) ---
if command -v detect_platform >/dev/null 2>&1; then
  detect_platform >/dev/null 2>&1 || true
  log_info "Platform Details: machine='${PLATFORM_MACHINE:-unknown}' target='${PLATFORM_TARGET:-unknown}' kernel='${PLATFORM_KERNEL:-}' arch='${PLATFORM_ARCH:-}'"
else
  log_info "Platform Details: unknown"
fi

# Export AUDIO_CLIPS_BASE_DIR for use by resolve_clip() in audio_common.sh
if [ -n "$AUDIO_CLIPS_BASE_DIR" ]; then
  export AUDIO_CLIPS_BASE_DIR
  log_info "Using custom audio clips path: $AUDIO_CLIPS_BASE_DIR"
fi

log_info "Args: backend=${AUDIO_BACKEND:-auto} sink=$SINK_CHOICE overlay=$AUDIO_OVERLAY_ACTIVE overlay_requested=$AUDIO_OVERLAY_REQUESTED volume=$AUDIO_PLAYBACK_VOLUME loops=$LOOPS timeout=$TIMEOUT formats='$FORMATS' durations='$DURATIONS' strict=$STRICT dmesg=$DMESG_SCAN extract=$EXTRACT_AUDIO_ASSETS network_download=$ENABLE_NETWORK_DOWNLOAD clips_path=${AUDIO_CLIPS_BASE_DIR:-default} bootstrap=$AUDIO_BOOTSTRAP_MODE runtime_dir=${AUDIO_RUNTIME_DIR:-auto}"
log_info "AUDIO_ROUTE_DISCOVERY scope=playback requested='$SINK_REQUESTED' request_source=$AUDIO_PLAYBACK_ROUTE_SOURCE explicit=$AUDIO_PLAYBACK_ROUTE_EXPLICIT policy=$SINK_CHOICE automatic_order='speakers headphones'"

if ! command -v audio_prepare_backend_client_packages >/dev/null 2>&1; then
  log_fail "$TESTNAME FAIL - required helper is unavailable: audio_prepare_backend_client_packages"
  echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
  exit 1
fi

if [ -n "$AUDIO_BACKEND_REQUESTED" ] &&
   ! audio_prepare_backend_client_packages "$AUDIO_BACKEND_REQUESTED"; then
  log_fail "$TESTNAME FAIL - failed to prepare $AUDIO_BACKEND_REQUESTED playback and recording clients"
  echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
  exit 1
fi

# Refresh client discovery after package preparation.
AUDIO_PIPEWIRE_PLAY_COMMAND=""
if command -v pw-play >/dev/null 2>&1; then
  AUDIO_PIPEWIRE_PLAY_COMMAND="pw-play"
elif command -v pw-cat >/dev/null 2>&1 &&
     pw-cat --help 2>&1 | grep -q -- '--playback'; then
  AUDIO_PIPEWIRE_PLAY_COMMAND="pw-cat"
fi

# Reject an unusable requested backend before network setup or clip download.
# In automatic mode, continue when any supported image-provided playback
# client is available because backend selection may fall back later.
case "${AUDIO_BACKEND_REQUESTED:-auto}" in
  pipewire)
    if [ -z "$AUDIO_PIPEWIRE_PLAY_COMMAND" ]; then
      audio_discovery_finish playback "PipeWire playback client is absent, provision the pipewire-utils image package providing pw-play or pw-cat" optional-client
    fi
    ;;
  pulseaudio)
    if ! command -v paplay >/dev/null 2>&1; then
      audio_discovery_finish playback "PulseAudio playback client paplay is absent from the image" optional-client
    fi
    ;;
  alsa)
    if ! command -v aplay >/dev/null 2>&1; then
      audio_discovery_finish playback "ALSA playback client aplay is absent from the image" optional-client
    fi
    ;;
  auto)
    if [ -z "$AUDIO_PIPEWIRE_PLAY_COMMAND" ] &&
       ! command -v paplay >/dev/null 2>&1 &&
       ! command -v aplay >/dev/null 2>&1; then
      audio_discovery_finish playback "no image-provided playback client is available, provision pipewire-utils, pulseaudio-utils, or alsa-utils" optional-client
    fi
    ;;
esac

# Resolve backend
if [ -z "$AUDIO_BACKEND" ]; then
  AUDIO_BACKEND="$(audio_run_helper_as_test_user --require-session detect_audio_backend 2>/dev/null || echo "")"
fi

AUDIO_SYSTEMD_MANAGED=0
if [ -n "$AUDIO_BACKEND" ]; then
  if audio_backend_is_systemd_managed "$AUDIO_BACKEND"; then
    AUDIO_SYSTEMD_MANAGED=1
  fi
fi
export AUDIO_SYSTEMD_MANAGED

if [ -z "$AUDIO_BACKEND" ]; then
  if audio_playback_probe_selected_alsa_with_recovery; then
    AUDIO_BACKEND="alsa"
    AUDIO_SYSTEMD_MANAGED=0
    export AUDIO_SYSTEMD_MANAGED
    log_info "Using backend: alsa (direct minimal-build fallback)"
  elif audio_playback_bootstrap_backend_if_needed; then
    AUDIO_BACKEND="$(audio_run_helper_as_test_user --require-session detect_audio_backend 2>/dev/null || echo "")"
    if [ -z "$AUDIO_BACKEND" ]; then
      if audio_playback_probe_selected_alsa_with_recovery; then
        AUDIO_BACKEND="alsa"
        AUDIO_SYSTEMD_MANAGED=0
        export AUDIO_SYSTEMD_MANAGED
        log_info "Using backend: alsa (direct minimal-build fallback)"
      else
        if [ "$AUDIO_PLAYBACK_ROUTE_EXPLICIT" -eq 1 ] ||
           [ "$audio_remoteproc_rc" -eq 0 ] 2>/dev/null; then
          log_fail "$TESTNAME FAIL - requested or applicable playback route '$SINK_REQUESTED' is unavailable, no managed backend is running and direct ALSA discovery failed: ${AUDIO_ALSA_PLAYBACK_REASON:-probe failed}"
          echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
          exit 1
        fi

        audio_discovery_finish playback "automatic playback discovery found no running managed backend or usable ALSA speakers/headphones route"
      fi
    fi
  else
    if [ "$AUDIO_PLAYBACK_ROUTE_EXPLICIT" -eq 1 ] ||
       [ "$audio_remoteproc_rc" -eq 0 ] 2>/dev/null; then
      log_fail "$TESTNAME FAIL - requested or applicable playback route '$SINK_REQUESTED' is unavailable, backend bootstrap failed and direct ALSA discovery found no matching route: ${AUDIO_ALSA_PLAYBACK_REASON:-probe failed}"
      echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
      exit 1
    fi

    audio_discovery_finish playback "automatic playback discovery found no running managed backend or usable ALSA speakers/headphones route"
  fi
fi

log_info "Using backend: $AUDIO_BACKEND"

if ! audio_prepare_backend_client_packages "$AUDIO_BACKEND"; then
  log_fail "$TESTNAME FAIL - failed to prepare $AUDIO_BACKEND playback and recording clients"
  echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
  exit 1
fi

if [ "$AUDIO_BACKEND" = "pipewire" ]; then
  AUDIO_PIPEWIRE_PLAY_COMMAND=""
  if command -v pw-play >/dev/null 2>&1; then
    AUDIO_PIPEWIRE_PLAY_COMMAND="pw-play"
  elif command -v pw-cat >/dev/null 2>&1 &&
       pw-cat --help 2>&1 | grep -q -- '--playback'; then
    AUDIO_PIPEWIRE_PLAY_COMMAND="pw-cat"
  fi
fi

backend_ok=0
if [ "$AUDIO_BACKEND" = "alsa" ]; then
  if audio_playback_probe_selected_alsa_with_recovery; then
    backend_ok=1
  fi
else
  if audio_run_helper_as_test_user --require-session audio_backend_ready "$AUDIO_BACKEND"; then
    backend_ok=1
  else
    if audio_run_helper_as_test_user --require-session check_audio_daemon "$AUDIO_BACKEND"; then
      backend_ok=1
    fi
  fi
fi

if [ "$backend_ok" -ne 1 ]; then
  if [ "$SYSTEMD_AVAILABLE" -eq 1 ] && [ "${AUDIO_SYSTEMD_MANAGED:-0}" -eq 1 ]; then
    log_warn "$TESTNAME: backend not available ($AUDIO_BACKEND) - attempting restart+retry once"
    audio_playback_restart_backend_best_effort "$AUDIO_BACKEND" >/dev/null 2>&1 || true
    audio_run_helper_as_test_user --require-session audio_wait_audio_ready 20 "$AUDIO_BACKEND" >/dev/null 2>&1 || true
    if audio_run_helper_as_test_user --require-session audio_backend_ready "$AUDIO_BACKEND"; then
      backend_ok=1
    else
      if audio_run_helper_as_test_user --require-session check_audio_daemon "$AUDIO_BACKEND"; then
        backend_ok=1
      fi
    fi
  fi
fi

if [ "$backend_ok" -ne 1 ] && [ -z "$AUDIO_BACKEND_REQUESTED" ] &&
   [ "$AUDIO_BACKEND" != "alsa" ]; then
  if [ "$AUDIO_PLAYBACK_DESKTOP_ROOT_MODE" -eq 1 ]; then
    log_warn "$TESTNAME: backend not available ($AUDIO_BACKEND) - attempting user-service recovery"
  else
    log_warn "$TESTNAME: backend not available ($AUDIO_BACKEND) - attempting manual bootstrap"
  fi
  if audio_playback_bootstrap_backend_if_needed; then
    if [ "$AUDIO_PLAYBACK_DESKTOP_ROOT_MODE" -eq 1 ]; then
      AUDIO_SYSTEMD_MANAGED=1
    else
      AUDIO_SYSTEMD_MANAGED=0
    fi
    export AUDIO_SYSTEMD_MANAGED
    if audio_run_helper_as_test_user --require-session audio_backend_ready "$AUDIO_BACKEND"; then
      backend_ok=1
    else
      if audio_run_helper_as_test_user --require-session check_audio_daemon "$AUDIO_BACKEND"; then
        backend_ok=1
      fi
    fi
  fi
fi

if [ "$backend_ok" -ne 1 ] && [ -z "$AUDIO_BACKEND_REQUESTED" ] &&
   [ "$AUDIO_BACKEND" != "alsa" ]; then
  if audio_playback_probe_selected_alsa_with_recovery; then
    log_warn "$TESTNAME: falling back to ALSA direct playback path"
    AUDIO_BACKEND="alsa"
    AUDIO_SYSTEMD_MANAGED=0
    export AUDIO_SYSTEMD_MANAGED
    backend_ok=1
  fi
fi

if [ "$backend_ok" -ne 1 ]; then
  if [ "$AUDIO_PLAYBACK_ROUTE_EXPLICIT" -eq 1 ] ||
     [ -n "$AUDIO_BACKEND_REQUESTED" ] ||
     [ "$audio_remoteproc_rc" -eq 0 ] 2>/dev/null; then
    # A requested ALSA route that the board does not have reports SKIP.
    if [ "$AUDIO_BACKEND" = "alsa" ] &&
       [ "$AUDIO_PLAYBACK_ROUTE_EXPLICIT" -eq 1 ]; then
      audio_alsa_route_absent_finish playback "$SINK_CHOICE" || true
    fi
    log_fail "$TESTNAME FAIL - requested or applicable playback route '$SINK_REQUESTED' could not be validated on backend '$AUDIO_BACKEND' or direct ALSA, reason=${AUDIO_ALSA_PLAYBACK_REASON:-backend unavailable}"
    echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
    exit 1
  fi

  audio_discovery_finish playback "automatic playback discovery found no ready backend or usable ALSA speakers/headphones route"
fi

# Dependencies per backend
# If backend readiness selected a fallback, prepare that backend's complete
# playback and recording client set before validating its commands.
if ! audio_prepare_backend_client_packages "$AUDIO_BACKEND"; then
  log_fail "$TESTNAME FAIL - failed to prepare fallback $AUDIO_BACKEND playback and recording clients"
  echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
  exit 1
fi

if [ "$AUDIO_BACKEND" = "pipewire" ]; then
  AUDIO_PIPEWIRE_PLAY_COMMAND=""
  if command -v pw-play >/dev/null 2>&1; then
    AUDIO_PIPEWIRE_PLAY_COMMAND="pw-play"
  elif command -v pw-cat >/dev/null 2>&1 &&
       pw-cat --help 2>&1 | grep -q -- '--playback'; then
    AUDIO_PIPEWIRE_PLAY_COMMAND="pw-cat"
  fi
fi

case "$AUDIO_BACKEND" in
  pipewire)
    if [ -z "$AUDIO_PIPEWIRE_PLAY_COMMAND" ]; then
      if [ -z "$AUDIO_BACKEND_REQUESTED" ] &&
         audio_playback_probe_selected_alsa_with_recovery &&
         command -v aplay >/dev/null 2>&1; then
        log_warn "$TESTNAME: PipeWire playback utility missing - falling back to ALSA"
        AUDIO_BACKEND="alsa"
        AUDIO_SYSTEMD_MANAGED=0
        export AUDIO_SYSTEMD_MANAGED
      else
        if [ "$AUDIO_PLAYBACK_ROUTE_EXPLICIT" -eq 1 ] ||
           [ -n "$AUDIO_BACKEND_REQUESTED" ]; then
          log_fail "$TESTNAME FAIL - requested sink '$SINK_REQUESTED' cannot be validated because the PipeWire playback client is absent and no matching direct ALSA route opened, provision pipewire-utils or the required ALSA/UCM route"
          echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
          exit 1
        fi

        audio_discovery_finish playback "PipeWire playback client is absent and automatic ALSA discovery found no usable speakers/headphones route, provision pipewire-utils providing pw-play or pw-cat"
      fi
    elif [ "$AUDIO_PIPEWIRE_PLAY_COMMAND" = "pw-cat" ]; then
      log_info "Using PipeWire playback client: pw-cat --playback"
    else
      log_info "Using PipeWire playback client: pw-play"
    fi
    ;;
  pulseaudio)
    if ! command -v paplay >/dev/null 2>&1; then
      if [ -z "$AUDIO_BACKEND_REQUESTED" ] &&
         audio_playback_probe_selected_alsa_with_recovery &&
         command -v aplay >/dev/null 2>&1; then
        log_warn "$TESTNAME: PulseAudio playback utility missing - falling back to ALSA"
        AUDIO_BACKEND="alsa"
        AUDIO_SYSTEMD_MANAGED=0
        export AUDIO_SYSTEMD_MANAGED
      else
        if [ "$AUDIO_PLAYBACK_ROUTE_EXPLICIT" -eq 1 ] ||
           [ -n "$AUDIO_BACKEND_REQUESTED" ]; then
          log_fail "$TESTNAME FAIL - requested sink '$SINK_REQUESTED' cannot be validated because paplay is absent and no matching direct ALSA route opened"
          echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
          exit 1
        fi

        audio_discovery_finish playback "paplay is absent and automatic ALSA discovery found no usable speakers/headphones route"
      fi
    fi
    ;;
  alsa)
    if ! command -v aplay >/dev/null 2>&1; then
      if [ "$AUDIO_PLAYBACK_ROUTE_EXPLICIT" -eq 1 ] ||
         [ -n "$AUDIO_BACKEND_REQUESTED" ]; then
        log_fail "$TESTNAME FAIL - requested sink '$SINK_REQUESTED' cannot be validated because aplay is missing from the image"
        echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
        exit 1
      fi

      audio_discovery_finish playback "automatic ALSA playback discovery requires image-provided aplay"
    fi
    ;;
  *)
    audio_discovery_finish playback "unsupported backend: $AUDIO_BACKEND"
    ;;
esac

if [ "$AUDIO_BACKEND" = "pipewire" ]; then
  if ! audio_run_helper_as_test_user --require-session audio_pw_ctl_ok 2>/dev/null; then
    if [ "$SYSTEMD_AVAILABLE" -eq 1 ] && [ "${AUDIO_SYSTEMD_MANAGED:-0}" -eq 1 ]; then
      log_warn "$TESTNAME: wpctl not responsive - attempting restart+retry once"
      audio_playback_restart_backend_best_effort "$AUDIO_BACKEND" >/dev/null 2>&1 || true
      audio_run_helper_as_test_user --require-session audio_wait_audio_ready 20 "$AUDIO_BACKEND" >/dev/null 2>&1 || true
    else
      log_warn "$TESTNAME: PipeWire control-plane not responsive - attempting ALSA fallback"
    fi

    if ! audio_run_helper_as_test_user --require-session audio_pw_ctl_ok 2>/dev/null; then
      if [ -z "$AUDIO_BACKEND_REQUESTED" ] &&
         audio_playback_probe_selected_alsa_with_recovery &&
         command -v aplay >/dev/null 2>&1; then
        log_warn "$TESTNAME: falling back to ALSA direct playback path"
        AUDIO_BACKEND="alsa"
        AUDIO_SYSTEMD_MANAGED=0
        export AUDIO_SYSTEMD_MANAGED
      else
        if [ "$AUDIO_PLAYBACK_ROUTE_EXPLICIT" -eq 1 ] ||
           [ -n "$AUDIO_BACKEND_REQUESTED" ]; then
          audio_discovery_finish playback "requested sink '$SINK_REQUESTED' cannot be validated because the PipeWire control-plane is unavailable and no matching direct ALSA route opened"
        fi

        audio_discovery_finish playback "PipeWire control-plane is unavailable and automatic ALSA discovery found no usable speakers/headphones route"
      fi
    fi
  fi
elif [ "$AUDIO_BACKEND" = "pulseaudio" ]; then
  if ! audio_run_helper_as_test_user --require-session audio_pa_ctl_ok 2>/dev/null; then
    if [ "$SYSTEMD_AVAILABLE" -eq 1 ] && [ "${AUDIO_SYSTEMD_MANAGED:-0}" -eq 1 ]; then
      log_warn "$TESTNAME: pactl not responsive - attempting restart+retry once"
      audio_playback_restart_backend_best_effort "$AUDIO_BACKEND" >/dev/null 2>&1 || true
      audio_run_helper_as_test_user --require-session audio_wait_audio_ready 20 "$AUDIO_BACKEND" >/dev/null 2>&1 || true
    else
      log_warn "$TESTNAME: PulseAudio control-plane not responsive - attempting ALSA fallback"
    fi

    if ! audio_run_helper_as_test_user --require-session audio_pa_ctl_ok 2>/dev/null; then
      if [ -z "$AUDIO_BACKEND_REQUESTED" ] &&
         audio_playback_probe_selected_alsa_with_recovery &&
         command -v aplay >/dev/null 2>&1; then
        log_warn "$TESTNAME: falling back to ALSA direct playback path"
        AUDIO_BACKEND="alsa"
        AUDIO_SYSTEMD_MANAGED=0
        export AUDIO_SYSTEMD_MANAGED
      else
        if [ "$AUDIO_PLAYBACK_ROUTE_EXPLICIT" -eq 1 ] ||
           [ -n "$AUDIO_BACKEND_REQUESTED" ]; then
          audio_discovery_finish playback "requested sink '$SINK_REQUESTED' cannot be validated because the PulseAudio control-plane is unavailable and no matching direct ALSA route opened"
        fi

        audio_discovery_finish playback "PulseAudio control-plane is unavailable and automatic ALSA discovery found no usable speakers/headphones route"
      fi
    fi
  fi
fi

# ----- Route sink (set default; player uses default sink) -----
SINK_ID=""
MANAGED_ROUTE_RECORD=""
ALSA_ROUTE_RECORD=""
ALSA_ROUTE_DEVICE=""
ALSA_ROUTE_UCM_CARD=""
ALSA_ROUTE_UCM_DEVICE=""
case "$AUDIO_BACKEND" in
  pipewire|pulseaudio)
    MANAGED_ROUTE_RECORD="$(
      audio_run_helper_as_test_user \
        --require-session \
        audio_select_managed_playback_route \
        "$AUDIO_BACKEND" "$SINK_CHOICE" 2>/dev/null || true
    )"
    if [ -n "$MANAGED_ROUTE_RECORD" ]; then
      SINK_CHOICE="$(
        printf '%s\n' "$MANAGED_ROUTE_RECORD" | cut -d'|' -f1
      )"
      SINK_ID="$(
        printf '%s\n' "$MANAGED_ROUTE_RECORD" | cut -d'|' -f2-
      )"
      export SINK_CHOICE
    fi
    ;;
  alsa)
    if [ "$SINK_CHOICE" = "null" ]; then
      SINK_ID="null"
    elif [ -z "${AUDIO_ALSA_PLAYBACK_DEVICE:-}" ] &&
         ! audio_playback_probe_selected_alsa_with_recovery; then
      SINK_ID=""
    else
      SINK_ID="$AUDIO_ALSA_PLAYBACK_DEVICE"
    fi

    if [ "$SINK_CHOICE" != "null" ]; then
      ALSA_ROUTE_RECORD="$(audio_playback_resolve_alsa_route "$SINK_CHOICE")"
      ALSA_ROUTE_DEVICE="$(printf '%s\n' "$ALSA_ROUTE_RECORD" | cut -d'|' -f1)"
      ALSA_ROUTE_UCM_CARD="$(printf '%s\n' "$ALSA_ROUTE_RECORD" | cut -d'|' -f2)"
      ALSA_ROUTE_UCM_DEVICE="$(printf '%s\n' "$ALSA_ROUTE_RECORD" | cut -d'|' -f3)"

      if [ -n "$SINK_ID" ] &&
         ! audio_playback_alsa_prepare \
            "$(audio_alsa_device_card "$SINK_ID")" \
            "$ALSA_ROUTE_UCM_CARD" "$ALSA_ROUTE_UCM_DEVICE" "$SINK_ID"; then
        log_fail "$TESTNAME FAIL - discovered ALSA $SINK_CHOICE route '$SINK_ID' but could not apply its runtime UCM or mixer configuration"
        echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
        exit 1
      fi
    fi
    ;;
esac

if [ -z "$SINK_ID" ] && [ -z "$AUDIO_BACKEND_REQUESTED" ] &&
   [ "$SINK_CHOICE" != "null" ] &&
   { [ "$AUDIO_BACKEND" = "pipewire" ] || [ "$AUDIO_BACKEND" = "pulseaudio" ]; }
then
  log_warn "$TESTNAME: no physical $AUDIO_BACKEND $SINK_CHOICE sink found, probing direct ALSA playback"

  if audio_playback_probe_selected_alsa_with_recovery; then
    AUDIO_BACKEND="alsa"
    AUDIO_SYSTEMD_MANAGED=0
    export AUDIO_SYSTEMD_MANAGED

    SINK_ID="$AUDIO_ALSA_PLAYBACK_DEVICE"
    log_warn "$TESTNAME: falling back to direct ALSA playback device: $SINK_ID"
  else
    if [ "$AUDIO_PLAYBACK_ROUTE_EXPLICIT" -eq 1 ] ||
       [ "$audio_remoteproc_rc" -eq 0 ] 2>/dev/null; then
      log_warn "$TESTNAME: ALSA playback probe evidence follows, artifact=$AUDIO_ALSA_PLAYBACK_PROBE_LOG"
      log_file_with_label \
        "ALSA-PROBE" "$AUDIO_ALSA_PLAYBACK_PROBE_LOG" 40 escape
      log_fail "$TESTNAME FAIL - requested or applicable playback route '$SINK_REQUESTED' is unavailable on $AUDIO_BACKEND and direct ALSA, reason=${AUDIO_ALSA_PLAYBACK_REASON:-probe failed}, verify sound-card registration, topology, the requested UCM device, mixer routing, and image audio packages"
      echo "$RESULT_TESTNAME FAIL" >"$RES_FILE"
      exit 1
    fi

    audio_discovery_finish playback "no physical $AUDIO_BACKEND $SINK_CHOICE sink or matching direct ALSA playback path was discovered, audio remoteproc preflight was not applicable"
  fi
fi

if [ -z "$SINK_ID" ]; then
  if [ "$AUDIO_PLAYBACK_ROUTE_EXPLICIT" -eq 1 ] ||
     [ -n "$AUDIO_BACKEND_REQUESTED" ] ||
     [ "$audio_remoteproc_rc" -eq 0 ] 2>/dev/null; then
    audio_discovery_finish playback "requested sink '$SINK_REQUESTED' is unavailable for ready backend '$AUDIO_BACKEND', discovered_route='${SINK_CHOICE:-none}', verify the selected backend route, UCM data, and image audio configuration"
  fi

  audio_discovery_finish playback "automatic playback discovery found no usable speakers or headphones route for backend '$AUDIO_BACKEND', provide --sink only when that route is physically available"
fi

if [ "$AUDIO_BACKEND" = "alsa" ] && [ "$SINK_CHOICE" != "null" ]; then
  ALSA_ROUTE_RECORD="$(
    audio_playback_resolve_alsa_route "$SINK_CHOICE" 2>/dev/null || true
  )"
  ALSA_ROUTE_DEVICE="$(
    printf '%s\n' "$ALSA_ROUTE_RECORD" | cut -d'|' -f1
  )"
  ALSA_ROUTE_UCM_CARD="$(
    printf '%s\n' "$ALSA_ROUTE_RECORD" | cut -d'|' -f2
  )"
  ALSA_ROUTE_UCM_DEVICE="$(
    printf '%s\n' "$ALSA_ROUTE_RECORD" | cut -d'|' -f3
  )"
fi

if [ "$AUDIO_BACKEND" = "pipewire" ]; then
  SINK_NAME="$(audio_run_helper_as_test_user --require-session pw_sink_name_safe "$SINK_ID")"

  # Apply volume to the discovered physical sink only. Null sinks remain
  # untouched because volume/mute state is irrelevant to null playback.
  if [ "$SINK_CHOICE" != "null" ]; then
    if ! audio_prepare_playback_volume "$SINK_ID" "$AUDIO_PLAYBACK_VOLUME"; then
      test_result_init "$RESULT_TESTNAME" "$RES_FILE" || exit 1
      test_result_record FAIL "$TESTNAME FAIL - cannot safely prepare playback volume/mute state"
      test_result_finish
    fi
  fi

  if [ -z "$SINK_NAME" ]; then
    SINK_NAME="unknown"
  fi
  log_info "Routing to sink: id=$SINK_ID name='$SINK_NAME' choice=$SINK_CHOICE"
elif [ "$AUDIO_BACKEND" = "pulseaudio" ]; then
  SINK_NAME="$(audio_run_helper_as_test_user --require-session pa_sink_name "$SINK_ID")"
  if [ -z "$SINK_NAME" ]; then
    SINK_NAME="$SINK_ID"
  fi
  log_info "Routing to sink: name='$SINK_NAME' choice=$SINK_CHOICE"
else
  SINK_NAME="$SINK_ID"
  if [ -n "$ALSA_ROUTE_UCM_CARD" ] &&
     [ -n "$ALSA_ROUTE_UCM_DEVICE" ]; then
    log_info "Routing to ALSA sink: choice=$SINK_CHOICE ucm_pcm='$ALSA_ROUTE_DEVICE' playback_target='$SINK_NAME' ucm_card='$ALSA_ROUTE_UCM_CARD' ucm_device='$ALSA_ROUTE_UCM_DEVICE'"
  else
    log_info "Routing to ALSA playback device: device='$SINK_NAME' requested_choice=$SINK_CHOICE selection=legacy-inventory-fallback"
  fi
fi
log_info "AUDIO_ROUTE scope=playback backend=$AUDIO_BACKEND requested='$SINK_REQUESTED' request_source=$AUDIO_PLAYBACK_ROUTE_SOURCE explicit=$AUDIO_PLAYBACK_ROUTE_EXPLICIT canonical=$SINK_CHOICE target='$SINK_ID' label='$SINK_NAME' ucm_card='${ALSA_ROUTE_UCM_CARD:-none}' ucm_device='${ALSA_ROUTE_UCM_DEVICE:-none}'"

# Decide minimum ok seconds if timeout>0
dur_s="$(duration_to_secs "$TIMEOUT" 2>/dev/null || echo 0)"
if [ -z "$dur_s" ]; then
  dur_s=0
fi

playback_timeout_grace=5
min_ok=0
if [ "$dur_s" -gt 0 ] 2>/dev/null; then
  min_ok=$((dur_s - 1))
  if [ "$min_ok" -lt 1 ]; then
    min_ok=1
  fi
  log_info "Watchdog/timeout: ${TIMEOUT}"
else
  log_info "Watchdog/timeout: automatic per discovered clip, duration plus ${playback_timeout_grace}s grace"
fi

# The headset state is logged for information only when --backend alsa and
# the headphones sink are requested explicitly; the test runs either way.
if [ "$AUDIO_BACKEND_REQUESTED" = "alsa" ] && [ "$AUDIO_PLAYBACK_ROUTE_EXPLICIT" -eq 1 ] &&
   [ "$SINK_CHOICE" = "headphones" ]; then
  audio_log_headset_state playback "$ALSA_ROUTE_UCM_CARD" "$ALSA_ROUTE_UCM_DEVICE"
fi

# ------------- Test Execution (Matrix or Clip Discovery) -------------
total=0
pass=0
fail=0
skip=0
suite_rc=0

if [ "$USE_CLIP_DISCOVERY" = "true" ]; then
  # ========== NEW: Clip Discovery Mode ==========
  log_info "Using clip discovery mode"

  # Discover and filter clips
  clips_dir="${AUDIO_CLIPS_BASE_DIR:-AudioClips}"

  # Reuse the complete selection validated before preparing audio services.
  # Each selected file is checked again below before execution.

  # Count clips
  clip_count=0
  for clip_file in $CLIPS_TO_TEST; do
    clip_count=$((clip_count + 1))
  done

  log_info "Discovered $clip_count clips to test"

  # Test each clip
  for clip_file in $CLIPS_TO_TEST; do
    case_name="$(generate_clip_testcase_name "$clip_file" 2>/dev/null || true)"
    if [ -z "$case_name" ]; then
      case_name="$(printf '%s' "$clip_file" | sed 's/\.[Ww][Aa][Vv]$//' | tr ' /' '__')"
      log_warn "Clip name not in expected format, using generic testcase name: $case_name"
    fi

    # Resolve full path
    clip_path="$clips_dir/$clip_file"
    total=$((total + 1))
    logf="$LOGDIR/${case_name}.log"
    : > "$logf"
    export AUDIO_LOGCTX="$logf"

    # Playback assets are test inputs. Corrupt, empty, all-zero, materially
    # short, or metadata-mismatched WAV files must not produce a playback PASS.
    if ! validate_clip_file "$clip_path"; then
      log_info \
        "AUDIO_VALIDATION scope=playback policy=basic-integrity status=FAIL reason=clip-file-unavailable-or-empty case=$case_name file=$clip_path"
      log_fail "[$case_name] invalid playback clip: $clip_path"
      echo "$case_name FAIL (invalid file)" >> "$LOGDIR/summary.txt"
      fail=$((fail + 1))
      suite_rc=1
      continue
    fi

    if ! audio_validate_playback_wav "$clip_path" "$logf"; then
      log_fail "[$case_name] playback clip failed basic-integrity validation, validation='${AUDIO_VALIDATION_SUMMARY:-unavailable}'"
      echo "$case_name FAIL (clip validation)" >> "$LOGDIR/summary.txt"
      fail=$((fail + 1))
      suite_rc=1
      continue
    fi

    # Extract clip duration for accurate timeout handling
    clip_duration="$(extract_clip_duration "$clip_file" 2>/dev/null || echo 0)"
    if [ "$clip_duration" -gt 0 ] 2>/dev/null; then
      # Use clip duration for timeout calculations
      clip_dur_s="$clip_duration"
      clip_min_ok=$((clip_duration - 1))
      if [ "$clip_min_ok" -lt 1 ]; then
        clip_min_ok=1
      fi
      log_info "[$case_name] Clip duration: ${clip_duration}s (minimum successful runtime: ${clip_min_ok}s)"
    else
      # Fallback to global timeout values if duration cannot be parsed
      clip_dur_s="$dur_s"
      clip_min_ok="$min_ok"
    fi

    CLIP_BYTES="$(file_size_bytes "$clip_path" 2>/dev/null || echo 0)"
    log_info "[$case_name] Using clip: $clip_file (${CLIP_BYTES} bytes)"

    i=1
    ok_runs=0
    last_elapsed=0

    while [ "$i" -le "$LOOPS" ]; do
      iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

      if [ "$AUDIO_BACKEND" = "pipewire" ]; then
        loop_hdr="sink=$SINK_CHOICE($SINK_ID)"
      else
        loop_hdr="sink=$SINK_CHOICE($SINK_NAME)"
      fi

      log_info "[$case_name] loop $i/$LOOPS start=$iso clip=$clip_file backend=$AUDIO_BACKEND $loop_hdr"

      # Bound automatic playback beyond the expected clip duration so normal
      # client teardown is not misclassified as a timeout.
      effective_timeout="$TIMEOUT"
      if [ "$TIMEOUT" = "0" ] || [ "$TIMEOUT" = "" ]; then
        if [ "$clip_duration" -gt 0 ] 2>/dev/null; then
          effective_timeout=$((clip_duration + playback_timeout_grace))
          log_info "[$case_name] Using automatic watchdog: timeout=${effective_timeout}s clip_duration=${clip_duration}s grace=${playback_timeout_grace}s"
        fi
      fi

      start_s="$(date +%s 2>/dev/null || echo 0)"

      if [ "$AUDIO_BACKEND" = "pipewire" ]; then
        if [ "$AUDIO_PIPEWIRE_PLAY_COMMAND" = "pw-cat" ]; then
          log_info "[$case_name] exec: pw-cat --playback -v --target '$SINK_ID' \"$clip_path\""
          audio_run_with_timeout_as_test_user --require-session "$effective_timeout" pw-cat --playback -v --target "$SINK_ID" "$clip_path" >>"$logf" 2>&1
        else
          log_info "[$case_name] exec: pw-play -v --target '$SINK_ID' \"$clip_path\""
          audio_run_with_timeout_as_test_user --require-session "$effective_timeout" pw-play -v --target "$SINK_ID" "$clip_path" >>"$logf" 2>&1
        fi
        rc=$?
      elif [ "$AUDIO_BACKEND" = "pulseaudio" ]; then
        log_info "[$case_name] exec: paplay --device=\"$SINK_NAME\" \"$clip_path\""
        audio_run_with_timeout_as_test_user --require-session "$effective_timeout" paplay --device="$SINK_NAME" "$clip_path" >>"$logf" 2>&1
        rc=$?
      else
        # aplay runs with LC_ALL=C, so its XRUN and error messages are the
        # untranslated ones that audio_alsa_output_scan matches.
        log_info "[$case_name] exec: env LC_ALL=C aplay -D \"$SINK_NAME\" \"$clip_path\""
        alsa_scan_mark="$(audio_log_size "$logf")"
        audio_run_with_timeout_as_test_user "$effective_timeout" env LC_ALL=C aplay -D "$SINK_NAME" "$clip_path" >>"$logf" 2>&1
        rc=$?
        alsa_scan_end="$(audio_log_size "$logf")"
        alsa_ok_before="$ok_runs"
      fi

      end_s="$(date +%s 2>/dev/null || echo 0)"
      last_elapsed=$((end_s - start_s))
      if [ "$last_elapsed" -lt 0 ]; then
        last_elapsed=0
      fi

      # Evidence collection
      pw_ev="$(audio_run_helper_as_test_user --require-session audio_evidence_pw_streaming || echo 0)"
      pa_ev="$(audio_run_helper_as_test_user --require-session audio_evidence_pa_streaming || echo 0)"

      # Minimal PulseAudio fallback
      if [ "$AUDIO_BACKEND" = "pulseaudio" ] && [ "$pa_ev" -eq 0 ]; then
        if [ "$rc" -eq 0 ] || { [ "$rc" -eq 124 ] && [ "$dur_s" -gt 0 ] 2>/dev/null && [ "$last_elapsed" -ge "$min_ok" ]; }; then
          pa_ev=1
        fi
      fi

      alsa_ev="$(audio_evidence_alsa_running_any || echo 0)"
      asoc_ev="$(audio_evidence_asoc_path_on || echo 0)"
      pwlog_ev="$(audio_run_helper_as_test_user --require-session audio_evidence_pw_log_seen || echo 0)"
      case "$AUDIO_BACKEND" in
        pipewire)
          pa_ev=0
          ;;
        pulseaudio)
          pw_ev=0
          pwlog_ev=0
          ;;
        alsa)
          pw_ev=0
          pa_ev=0
          pwlog_ev=0
          ;;
      esac

      # Fast teardown fallback
      if [ "$alsa_ev" -eq 0 ]; then
        if [ "$AUDIO_BACKEND" = "pipewire" ] && [ "$pw_ev" -eq 1 ]; then
          alsa_ev=1
        fi
        if [ "$AUDIO_BACKEND" = "pulseaudio" ] && [ "$pa_ev" -eq 1 ]; then
          alsa_ev=1
        fi
      fi

      if [ "$asoc_ev" -eq 0 ] && [ "$alsa_ev" -eq 1 ]; then
        asoc_ev=1
      fi

      log_info "[$case_name] post-execution snapshot: pw_streaming=$pw_ev pa_streaming=$pa_ev alsa_running=$alsa_ev asoc_path_on=$asoc_ev pw_log=$pwlog_ev (inactive now does not invalidate a completed stream)"

      # Determine result (use clip-specific timeout thresholds)
      if [ "$rc" -eq 0 ]; then
        log_info "AUDIO_VALIDATION scope=playback-runtime policy=execution-evidence status=PASS case=$case_name backend=$AUDIO_BACKEND rc=0 elapsed_s=$last_elapsed"
        log_pass "[$case_name] loop $i OK (rc=0, ${last_elapsed}s)"
        ok_runs=$((ok_runs + 1))
      elif [ "$rc" -eq 124 ] && [ "$clip_dur_s" -gt 0 ] 2>/dev/null && [ "$last_elapsed" -ge "$clip_min_ok" ]; then
        log_info "AUDIO_VALIDATION scope=playback-runtime policy=execution-evidence status=PASS case=$case_name backend=$AUDIO_BACKEND rc=$rc elapsed_s=$last_elapsed reason=expected-watchdog"
        log_info "[$case_name] Watchdog reached after sufficient playback, timeout=${effective_timeout}s elapsed=${last_elapsed}s expected=${clip_duration}s"
        ok_runs=$((ok_runs + 1))
      elif [ "$rc" -ne 0 ] && { [ "$pw_ev" -eq 1 ] || [ "$pa_ev" -eq 1 ] || [ "$alsa_ev" -eq 1 ] || [ "$asoc_ev" -eq 1 ]; }; then
        log_info "AUDIO_VALIDATION scope=playback-runtime policy=execution-evidence status=PASS case=$case_name backend=$AUDIO_BACKEND rc=$rc elapsed_s=$last_elapsed reason=runtime-stream-evidence"
        if [ "$rc" -eq 124 ] && [ "$dur_s" -gt 0 ] && [ "$last_elapsed" -ge "$min_ok" ]; then
          log_info "[$case_name] Configured playback limit reached (${TIMEOUT}), stream activity observed. Full clip completion was not required"
        else
          log_warn "[$case_name] nonzero rc=$rc but evidence indicates playback - PASS"
        fi
        ok_runs=$((ok_runs + 1))
      else
        log_info "AUDIO_VALIDATION scope=playback-runtime policy=execution-evidence status=FAIL case=$case_name backend=$AUDIO_BACKEND rc=$rc elapsed_s=$last_elapsed"
        log_fail "[$case_name] loop $i FAILED (rc=$rc, ${last_elapsed}s) - see $logf"
      fi

      # With the ALSA backend requested (--backend alsa or AUDIO_BACKEND=alsa),
      # aplay must exit 0, or stop at the watchdog of an explicit --timeout
      # after enough playback, and print no error or XRUN text. These checks
      # can only fail a loop that the checks above passed.
      if [ "$AUDIO_BACKEND_REQUESTED" = "alsa" ] && [ "$ok_runs" -gt "$alsa_ok_before" ]; then
        alsa_loop_failed=""
        if [ "$rc" -ne 0 ] &&
           ! { [ "$rc" -eq 124 ] && [ "$dur_s" -gt 0 ] 2>/dev/null && [ "$last_elapsed" -ge "$min_ok" ]; }; then
          alsa_loop_failed="aplay exit status $rc"
          log_info "AUDIO_VALIDATION scope=playback-runtime policy=alsa-explicit check=player-exit status=FAIL reason=nonzero-exit case=$case_name backend=$AUDIO_BACKEND rc=$rc elapsed_s=$last_elapsed"
        else
          log_info "AUDIO_VALIDATION scope=playback-runtime policy=alsa-explicit check=player-exit status=PASS case=$case_name backend=$AUDIO_BACKEND rc=$rc elapsed_s=$last_elapsed"
        fi
        if alsa_scan_hit="$(audio_alsa_output_scan "$logf" "$alsa_scan_mark" "$alsa_scan_end" "$clip_path")"; then
          log_info "AUDIO_VALIDATION scope=playback-runtime policy=alsa-explicit check=player-output status=PASS case=$case_name backend=$AUDIO_BACKEND"
        else
          alsa_loop_failed="${alsa_loop_failed:+$alsa_loop_failed, }aplay printed: $alsa_scan_hit"
          log_info "AUDIO_VALIDATION scope=playback-runtime policy=alsa-explicit check=player-output status=FAIL reason=error-text case=$case_name backend=$AUDIO_BACKEND"
        fi
        if [ -n "$alsa_loop_failed" ]; then
          ok_runs="$alsa_ok_before"
          log_fail "[$case_name] loop $i FAILED the ALSA player checks ($alsa_loop_failed) - see $logf"
        fi
      fi

      i=$((i + 1))
    done

    # Aggregate result for this clip
    # With the ALSA backend requested every loop must pass, as in AudioRecord;
    # with other backends one passing loop is enough.
    clip_loops_required=1
    if [ "$AUDIO_BACKEND_REQUESTED" = "alsa" ]; then
      clip_loops_required="$LOOPS"
      log_info "[$case_name] validated loops: $ok_runs/$LOOPS"
    fi
    if [ "$ok_runs" -ge "$clip_loops_required" ]; then
      pass=$((pass + 1))
      echo "$case_name PASS" >> "$LOGDIR/summary.txt"
    else
      fail=$((fail + 1))
      echo "$case_name FAIL" >> "$LOGDIR/summary.txt"
      suite_rc=1
    fi
  done

else
  # ========== LEGACY: Matrix Mode ==========

  for fmt in $FORMATS; do
    for dur in $DURATIONS; do
      clip="$(resolve_clip "$fmt" "$dur")"
      case_name="play_${fmt}_${dur}"
      total=$((total + 1))
      logf="$LOGDIR/${case_name}.log"
      : > "$logf"
      export AUDIO_LOGCTX="$logf"

      if [ -z "$clip" ]; then
        log_warn "[$case_name] No clip mapping for format=$fmt duration=$dur"
        echo "$case_name SKIP (no clip mapping)" >> "$LOGDIR/summary.txt"
        skip=$((skip + 1))
        continue
      fi

      # Check if clip is available (should have been downloaded at top level if needed)
      if [ "${EXTRACT_AUDIO_ASSETS}" = "true" ]; then
        if [ -s "$clip" ]; then
          CLIP_BYTES="$(file_size_bytes "$clip" 2>/dev/null || echo 0)"
          log_info "[$case_name] Using clip: $clip (${CLIP_BYTES} bytes)"
        else
          # Clip missing or empty - this shouldn't happen if top-level download succeeded
          log_skip "[$case_name] SKIP: Clip not available: $clip"
          if [ "${ENABLE_NETWORK_DOWNLOAD}" = "true" ]; then
            log_info "[$case_name] Hint: Clip should have been downloaded at test startup"
          else
            log_info "[$case_name] Hint: Run with --enable-network-download to download clips"
          fi
          log_info \
            "AUDIO_VALIDATION scope=playback policy=basic-integrity status=SKIP reason=clip-unavailable case=$case_name file=$clip"
          echo "$case_name SKIP (clip unavailable)" >> "$LOGDIR/summary.txt"
          skip=$((skip + 1))
          continue
        fi
      fi

      if ! validate_clip_file "$clip"; then
        log_info \
          "AUDIO_VALIDATION scope=playback policy=basic-integrity status=FAIL reason=clip-file-unavailable-or-empty case=$case_name file=$clip"
        log_fail "[$case_name] invalid playback clip: $clip"
        echo "$case_name FAIL (invalid file)" >> "$LOGDIR/summary.txt"
        fail=$((fail + 1))
        suite_rc=1
        continue
      fi

      if ! audio_validate_playback_wav "$clip" "$logf"; then
        log_fail "[$case_name] playback clip failed basic-integrity validation, validation='${AUDIO_VALIDATION_SUMMARY:-unavailable}'"
        echo "$case_name FAIL (clip validation)" >> "$LOGDIR/summary.txt"
        fail=$((fail + 1))
        suite_rc=1
        continue
      fi

      i=1
      ok_runs=0
      last_elapsed=0

      while [ "$i" -le "$LOOPS" ]; do
        iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

        if [ "$AUDIO_BACKEND" = "pipewire" ]; then
          loop_hdr="sink=$SINK_CHOICE($SINK_ID)"
        else
          loop_hdr="sink=$SINK_CHOICE($SINK_NAME)"
        fi

        log_info "[$case_name] loop $i/$LOOPS start=$iso clip=$clip backend=$AUDIO_BACKEND $loop_hdr"

        start_s="$(date +%s 2>/dev/null || echo 0)"

        if [ "$AUDIO_BACKEND" = "pipewire" ]; then
          if [ "$AUDIO_PIPEWIRE_PLAY_COMMAND" = "pw-cat" ]; then
            log_info "[$case_name] exec: pw-cat --playback -v --target '$SINK_ID' \"$clip\""
            audio_run_with_timeout_as_test_user --require-session "$TIMEOUT" pw-cat --playback -v --target "$SINK_ID" "$clip" >>"$logf" 2>&1
          else
            log_info "[$case_name] exec: pw-play -v --target '$SINK_ID' \"$clip\""
            audio_run_with_timeout_as_test_user --require-session "$TIMEOUT" pw-play -v --target "$SINK_ID" "$clip" >>"$logf" 2>&1
          fi
          rc=$?
        elif [ "$AUDIO_BACKEND" = "pulseaudio" ]; then
          log_info "[$case_name] exec: paplay --device=\"$SINK_NAME\" \"$clip\""
          audio_run_with_timeout_as_test_user --require-session "$TIMEOUT" paplay --device="$SINK_NAME" "$clip" >>"$logf" 2>&1
          rc=$?
        else
          log_info "[$case_name] exec: aplay -D \"$SINK_NAME\" \"$clip\""
          audio_run_with_timeout_as_test_user "$TIMEOUT" aplay -D "$SINK_NAME" "$clip" >>"$logf" 2>&1
          rc=$?
        fi

        end_s="$(date +%s 2>/dev/null || echo 0)"
        last_elapsed=$((end_s - start_s))
        if [ "$last_elapsed" -lt 0 ]; then
          last_elapsed=0
        fi

        # Evidence
        pw_ev="$(audio_run_helper_as_test_user --require-session audio_evidence_pw_streaming || echo 0)"
        pa_ev="$(audio_run_helper_as_test_user --require-session audio_evidence_pa_streaming || echo 0)"

        # Minimal PulseAudio fallback so pa_streaming doesn't read as 0 after teardown
        if [ "$AUDIO_BACKEND" = "pulseaudio" ] && [ "$pa_ev" -eq 0 ]; then
          if [ "$rc" -eq 0 ] || { [ "$rc" -eq 124 ] && [ "$dur_s" -gt 0 ] 2>/dev/null && [ "$last_elapsed" -ge "$min_ok" ]; }; then
            pa_ev=1
          fi
        fi

        alsa_ev="$(audio_evidence_alsa_running_any || echo 0)"
        asoc_ev="$(audio_evidence_asoc_path_on || echo 0)"
        pwlog_ev="$(audio_run_helper_as_test_user --require-session audio_evidence_pw_log_seen || echo 0)"
        case "$AUDIO_BACKEND" in
          pipewire)
            pa_ev=0
            ;;
          pulseaudio)
            pw_ev=0
            pwlog_ev=0
            ;;
          alsa)
            pw_ev=0
            pa_ev=0
            pwlog_ev=0
            ;;
        esac

        # Fast teardown fallback: if user-space stream was active, trust ALSA/ASoC too.
        if [ "$alsa_ev" -eq 0 ]; then
          if [ "$AUDIO_BACKEND" = "pipewire" ] && [ "$pw_ev" -eq 1 ]; then
            alsa_ev=1
          fi
          if [ "$AUDIO_BACKEND" = "pulseaudio" ] && [ "$pa_ev" -eq 1 ]; then
            alsa_ev=1
          fi
        fi

        if [ "$asoc_ev" -eq 0 ] && [ "$alsa_ev" -eq 1 ]; then
          asoc_ev=1
        fi

        log_info "[$case_name] post-execution snapshot: pw_streaming=$pw_ev pa_streaming=$pa_ev alsa_running=$alsa_ev asoc_path_on=$asoc_ev pw_log=$pwlog_ev (inactive now does not invalidate a completed stream)"

        if [ "$rc" -eq 0 ]; then
          log_info "AUDIO_VALIDATION scope=playback-runtime policy=execution-evidence status=PASS case=$case_name backend=$AUDIO_BACKEND rc=0 elapsed_s=$last_elapsed"
          log_pass "[$case_name] loop $i OK (rc=0, ${last_elapsed}s)"
          ok_runs=$((ok_runs + 1))
        elif [ "$rc" -eq 124 ] && [ "$dur_s" -gt 0 ] 2>/dev/null && [ "$last_elapsed" -ge "$min_ok" ]; then
          log_info "AUDIO_VALIDATION scope=playback-runtime policy=execution-evidence status=PASS case=$case_name backend=$AUDIO_BACKEND rc=$rc elapsed_s=$last_elapsed reason=expected-watchdog"
          log_info "[$case_name] Watchdog reached after sufficient playback, timeout=${TIMEOUT} elapsed=${last_elapsed}s"
          ok_runs=$((ok_runs + 1))
        elif [ "$rc" -ne 0 ] && { [ "$pw_ev" -eq 1 ] || [ "$pa_ev" -eq 1 ] || [ "$alsa_ev" -eq 1 ] || [ "$asoc_ev" -eq 1 ]; }; then
          log_info "AUDIO_VALIDATION scope=playback-runtime policy=execution-evidence status=PASS case=$case_name backend=$AUDIO_BACKEND rc=$rc elapsed_s=$last_elapsed reason=runtime-stream-evidence"
          if [ "$rc" -eq 124 ] && [ "$dur_s" -gt 0 ] && [ "$last_elapsed" -ge "$min_ok" ]; then
            log_info "[$case_name] Configured playback limit reached (${TIMEOUT}), stream activity observed. Full clip completion was not required"
          else
            log_warn "[$case_name] nonzero rc=$rc but evidence indicates playback - PASS"
          fi
          ok_runs=$((ok_runs + 1))
        else
          log_info "AUDIO_VALIDATION scope=playback-runtime policy=execution-evidence status=FAIL case=$case_name backend=$AUDIO_BACKEND rc=$rc elapsed_s=$last_elapsed"
          log_fail "[$case_name] loop $i FAILED (rc=$rc, ${last_elapsed}s) - see $logf"
        fi

        i=$((i + 1))
      done

      if [ "$ok_runs" -ge 1 ]; then
        pass=$((pass + 1))
        echo "$case_name PASS" >> "$LOGDIR/summary.txt"
      else
        fail=$((fail + 1))
        echo "$case_name FAIL" >> "$LOGDIR/summary.txt"
        suite_rc=1
      fi
    done
  done
fi

# Collect evidence once at end (not per test case)
if ! audio_restore_playback_volume; then
  if [ "$DMESG_SCAN" -eq 1 ]; then
    scan_audio_dmesg "$LOGDIR"
  fi
  test_result_init "$RESULT_TESTNAME" "$RES_FILE" || exit 1
  test_result_record FAIL "$TESTNAME FAIL - temporary playback volume/mute restoration failed, inspect $LOGDIR/playback-volume.initial"
  test_result_finish
fi

if [ "$DMESG_SCAN" -eq 1 ]; then
  scan_audio_dmesg "$LOGDIR"
  if ! audio_remoteproc_report_health "$LOGDIR"; then
    suite_rc=1
  fi
  dump_mixers "$LOGDIR/mixer_dump.txt"
fi

log_info "Summary: total=$total pass=$pass fail=$fail skip=$skip"

if [ "$total" -eq 0 ] && [ "$pass" -eq 0 ] && [ "$fail" -eq 0 ]; then
  log_skip "$TESTNAME SKIP - no runnable playback testcases"
  echo "$RESULT_TESTNAME SKIP" > "$RES_FILE"
  exit 0
fi

# --- Proper exit codes: PASS=0, FAIL=1, SKIP-only=0 ---
if [ "$pass" -eq 0 ] && [ "$fail" -eq 0 ] && [ "$skip" -gt 0 ]; then
  log_skip "$TESTNAME SKIP"
  echo "$RESULT_TESTNAME SKIP" > "$RES_FILE"
  exit 0
fi

if [ "$suite_rc" -eq 0 ]; then
  log_pass "$TESTNAME PASS"
  echo "$RESULT_TESTNAME PASS" > "$RES_FILE"
  exit 0
fi

log_fail "$TESTNAME FAIL"
echo "$RESULT_TESTNAME FAIL" > "$RES_FILE"
exit 1
