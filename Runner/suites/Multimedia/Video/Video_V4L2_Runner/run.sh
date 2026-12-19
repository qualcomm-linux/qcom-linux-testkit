#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause# IRIS Video V4L2 runner with stack selection via utils/lib_video.sh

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
. "$TOOLS/lib_video.sh"

if [ -r "$TOOLS/lib_pkg_provider.sh" ]; then
    # shellcheck disable=SC1090,SC1091
    . "$TOOLS/lib_pkg_provider.sh"
fi

TESTNAME="Video_V4L2_Runner"
RES_FILE="./${TESTNAME}.res"

if [ -z "${TAR_URL:-}" ]; then
    TAR_URL="https://github.com/qualcomm-linux/qcom-linux-testkit/releases/download/IRIS-Video-Files-v1.0/video_clips_iris.tar.gz"
fi

# --- Defaults / knobs ---
if [ -z "${TIMEOUT:-}" ]; then TIMEOUT="60"; fi
if [ -z "${STRICT:-}" ]; then STRICT="0"; fi
if [ -z "${DMESG_SCAN:-}" ]; then DMESG_SCAN="1"; fi
PATTERN=""
if [ -z "${MAX:-}" ]; then MAX="0"; fi
if [ -z "${STOP_ON_FAIL:-}" ]; then STOP_ON_FAIL="0"; fi
DRY="0"
if [ -z "${EXTRACT_INPUT_CLIPS:-}" ]; then EXTRACT_INPUT_CLIPS="true"; fi
if [ -z "${SUCCESS_RE:-}" ]; then SUCCESS_RE="SUCCESS"; fi
if [ -z "${LOGLEVEL:-}" ]; then LOGLEVEL="15"; fi
if [ -z "${REPEAT:-}" ]; then REPEAT="1"; fi
if [ -z "${REPEAT_DELAY:-}" ]; then REPEAT_DELAY="0"; fi
if [ -z "${REPEAT_POLICY:-}" ]; then REPEAT_POLICY="all"; fi
JUNIT_OUT=""
VERBOSE="0"

# --- Stabilizers (opt-in) ---
RETRY_ON_FAIL="0" # extra attempts after a FAIL
POST_TEST_SLEEP="0" # settle time after each case

# --- Custom module source (opt-in; default is untouched) ---
KO_DIRS="" # colon-separated list of dirs that contain .ko files
KO_TREE="" # alt root that has lib/modules/$KVER
KO_TARBALL="" # optional tarball that we unpack once
KO_PREFER_CUSTOM="0" # 1 = try custom first; default 0 = system first

# --- Opt-in: custom media bundle tar (always honored even with --dir/--config) ---
CLIPS_TAR="" # /path/to/clips.tar[.gz|.xz|.zst|.bz2|.tgz|.tbz2|.zip]
CLIPS_DEST="" # optional extraction destination; defaults to cfg/dir root or testcase dir

if [ -z "${VIDEO_STACK:-}" ]; then VIDEO_STACK="auto"; fi
if [ -z "${VIDEO_PLATFORM:-}" ]; then VIDEO_PLATFORM=""; fi
if [ -z "${VIDEO_FW_DS:-}" ]; then VIDEO_FW_DS=""; fi
if [ -z "${VIDEO_FW_BACKUP_DIR:-}" ]; then VIDEO_FW_BACKUP_DIR=""; fi
if [ -z "${VIDEO_NO_REBOOT:-}" ]; then VIDEO_NO_REBOOT="0"; fi
if [ -z "${VIDEO_FORCE:-}" ]; then VIDEO_FORCE="0"; fi
if [ -z "${VIDEO_APP:-}" ]; then VIDEO_APP="/usr/bin/iris_v4l2_test"; fi

# --- Net/DL tunables (no-op if helpers ignore them) ---
if [ -z "${NET_STABILIZE_SLEEP:-}" ]; then NET_STABILIZE_SLEEP="5"; fi
if [ -z "${WGET_TIMEOUT_SECS:-}" ]; then WGET_TIMEOUT_SECS="120"; fi
if [ -z "${WGET_TRIES:-}" ]; then WGET_TRIES="2"; fi

# --- Stability sleeps ---
if [ -z "${APP_LAUNCH_SLEEP:-}" ]; then APP_LAUNCH_SLEEP="1"; fi
if [ -z "${INTER_TEST_SLEEP:-}" ]; then INTER_TEST_SLEEP="2"; fi

# --- New: log flavor for --stack both sub-runs ---
LOG_FLAVOR=""

# --- Result identity (separate from TESTNAME to avoid changing find_test_case_by_name) ---
# --testname sets RESULT_ID only; TESTNAME stays as Video_V4L2_Runner for directory selection.
RESULT_ID=""

# --- Explicit result file destination (internal; used by --stack both for child destinations) ---
# When set, overrides the default $(pwd)/RESULT_ID.res so children write to dedicated files
# that are independent of the caller CWD and do not share state between base/overlay passes.
RESULT_FILE_OVERRIDE=""

# --- Opt-in: treat missing input media as SKIP instead of FAIL ---
# Default 0 = FAIL (existing behaviour). Set to 1 for opt-in configs that require
# manually pre-staged clips so images without those clips produce SKIP, not FAIL.
MISSING_MEDIA_SKIP="0"

usage() {
    cat <<EOF
Usage: $0 [--config path.json|/path/dir] [--dir DIR] [--pattern GLOB]
          [--timeout S] [--strict] [--no-dmesg] [--max N] [--stop-on-fail]
          [--loglevel N] [--extract-input-clips true|false]
          [--repeat N] [--repeat-delay S] [--repeat-policy all|any]
          [--junit FILE] [--dry-run] [--verbose]
          [--stack auto|upstream|downstream|base|overlay|up|down|both]
          [--platform lemans|monaco|kodiak|shikra]
          [--downstream-fw PATH] [--force]
          [--app /path/to/iris_v4l2_test]
          [--ssid SSID] [--password PASS]
          [--ko-dir DIR[:DIR2:...]] # opt-in: search these dirs for .ko on failure
          [--ko-tree ROOT] # opt-in: modprobe -d ROOT (expects lib/modules/\$(uname -r))
          [--ko-tar FILE.tar[.gz|.xz]] # opt-in: unpack once under /run/iris_mods/\$KVER, set --ko-tree/--ko-dir accordingly
          [--ko-prefer-custom] # opt-in: try custom sources before system
          [--app-launch-sleep S] [--inter-test-sleep S]
          [--log-flavor NAME] # internal: e.g. upstream or downstream (used by --stack both)
          # --- Stabilizers ---
          [--retry-on-fail N] # retry up to N times if a case ends FAIL
          [--post-test-sleep S] # sleep S seconds after each case
          # --- Media bundle (opt-in, local tar) ---
          [--clips-tar /path/to/clips.tar.gz] # extract locally even if --dir/--config is used
          [--clips-dest DIR] # extraction destination (defaults to cfg/dir root or testcase dir)
          [--testname NAME] # override result identity only (default: Video_V4L2_Runner)
                            # changes the .res filename and verdict string but does NOT
                            # affect find_test_case_by_name() or working-directory selection.
                            # NAME is validated; use alphanumeric, underscore, hyphen, dot only.
          [--result-file PATH] # internal: explicit absolute path for the result file.
                               # Used by --stack both to give each child a dedicated,
                               # pre-initialized destination independent of caller CWD.
          [--missing-media-skip] # opt-in: record SKIP (not FAIL) when required input clips
                                 # are absent. Preserves genuine codec FAILures. Default: FAIL.

Platform notes:
  shikra  Upstream-only platform (qcom_iris driver, modular or built-in).
          Downstream stack is not supported. --stack upstream (or auto) is
          the only valid choice. Level 4.0 is the maximum supported H.264/HEVC
          encode level and is automatically applied to the bundled encoder
          fixtures (base_h264Encoder.json, base_h265Encoder.json,
          overlay_h264Encoder.json, overlay_h265Encoder.json).

Environment variables:
  VIDEO_VERIFY         off (default) | on
          'on' checks what the app wrote: a decode must match an FFmpeg
          decode of the input frame for frame, an encode must decode in
          FFmpeg to one frame per input frame at VIDEO_MIN_PSNR (default
          25 dB) luma PSNR. It SKIPs without ffmpeg (VIDEO_FFMPEG).
  VIDEO_POLICY_SCOPE   bundled (default) | all
          Controls which configs receive automatic platform policy rewrites.
          'bundled' restricts rewrites to the bundled fixture configs above.
          'all' applies the policy to every config, including user-supplied ones.
  VIDEO_POLICY_EXTRA   Additional policy rows in pipe-separated format:
          platform|mode|codec|control|value  (one row per line).
          Example: VIDEO_POLICY_EXTRA="shikra|encode|h264|Profile|High"
EOF
}

CFG=""
DIR=""

while [ $# -gt 0 ]; do
    case "$1" in
        --config)
            shift
            CFG="$1"
            ;;
        --dir)
            shift
            DIR="$1"
            ;;
        --pattern)
            shift
            PATTERN="$1"
            ;;
        --timeout)
            shift
            TIMEOUT="$1"
            ;;
        --strict)
            STRICT=1
            ;;
        --no-dmesg)
            DMESG_SCAN=0
            ;;
        --max)
            shift
            MAX="$1"
            ;;
        --stop-on-fail)
            STOP_ON_FAIL=1
            ;;
        --loglevel)
            shift
            LOGLEVEL="$1"
            ;;
        --repeat)
            shift
            REPEAT="$1"
            ;;
        --repeat-delay)
            shift
            REPEAT_DELAY="$1"
            ;;
        --repeat-policy)
            shift
            REPEAT_POLICY="$1"
            ;;
        --junit)
            shift
            JUNIT_OUT="$1"
            ;;
        --dry-run)
            DRY=1
            ;;
        --extract-input-clips)
            shift
            EXTRACT_INPUT_CLIPS="$1"
            ;;
        --verbose)
            VERBOSE=1
            ;;
        --stack)
            shift
            VIDEO_STACK="$1"
            ;;
        --platform)
            shift
            VIDEO_PLATFORM="$1"
            ;;
        --downstream-fw)
            shift
            VIDEO_FW_DS="$1"
            ;;
        --force)
            VIDEO_FORCE=1
            ;;
        --app)
            shift
            VIDEO_APP="$1"
            ;;
        --ssid)
            shift
            SSID="$1"
            ;;
        --password)
            shift
            PASSWORD="$1"
            ;;
        --ko-dir)
            shift
            KO_DIRS="$1"
            ;;
        --ko-tree)
            shift
            KO_TREE="$1"
            ;;
        --ko-tar)
            shift
            KO_TARBALL="$1"
            ;;
        --ko-prefer-custom)
            KO_PREFER_CUSTOM="1"
            ;;

        --app-launch-sleep)
            shift
            APP_LAUNCH_SLEEP="$1"
            ;;
        --inter-test-sleep)
            shift
            INTER_TEST_SLEEP="$1"
            ;;
        --log-flavor)
            shift
            LOG_FLAVOR="$1"
            ;;
        # --- Stabilizers ---
        --retry-on-fail)
            shift
            RETRY_ON_FAIL="$1"
            ;;
        --post-test-sleep)
            shift
            POST_TEST_SLEEP="$1"
            ;;
        # --- Media bundle (opt-in, local tar) ---
        --clips-tar)
            shift
            CLIPS_TAR="$1"
            ;;
        --clips-dest)
            shift
            CLIPS_DEST="$1"
            ;;
        # --- Result identity override (does NOT change TESTNAME/directory selection) ---
        --testname)
            shift
            RESULT_ID="$1"
            ;;
        # --- Explicit result file destination (internal; used by --stack both) ---
        --result-file)
            shift
            RESULT_FILE_OVERRIDE="$1"
            ;;
        # --- Opt-in missing-media SKIP ---
        --missing-media-skip)
            MISSING_MEDIA_SKIP="1"
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            log_warn "Unknown arg: $1"
            ;;
    esac
    shift
done

# Resolve result identity: default to TESTNAME when --testname was not supplied.
# RESULT_ID is used ONLY for the .res filename and verdict string; TESTNAME continues
# to control find_test_case_by_name(), log headers, and re-execution paths.
if [ -z "$RESULT_ID" ]; then
    RESULT_ID="$TESTNAME"
fi

# Validate RESULT_ID: allow alphanumeric, underscore, hyphen, dot only.
# test_result_valid_name() from functestlib.sh performs the same check; call it
# when available so the validation stays in sync with the library.
if command -v test_result_valid_name >/dev/null 2>&1; then
    if ! test_result_valid_name "$RESULT_ID"; then
        echo "[ERROR] --testname '$RESULT_ID' is not a valid result identity" >&2
        exit 1
    fi
else
    case "$RESULT_ID" in
        *[!A-Za-z0-9_.:-]*)
            echo "[ERROR] --testname '$RESULT_ID' contains invalid characters (use A-Za-z0-9_.:-)" >&2
            exit 1
            ;;
    esac
fi

# Use an absolute path so all early-exit paths (before cd test_path) and the
# final PASS/FAIL path (after cd test_path) all write to the same file.
# --result-file overrides this for --stack both child processes so each child
# gets its own dedicated, pre-initialized file independent of the caller CWD.
if [ -n "$RESULT_FILE_OVERRIDE" ]; then
    RES_FILE="$RESULT_FILE_OVERRIDE"
else
    RES_FILE="$(pwd)/${RESULT_ID}.res"
fi

# Remove any stale result file left by a previous run so an early exit cannot
# reuse an old verdict. test_result_init() from functestlib.sh performs the
# same removal with name validation; call it here once both RESULT_ID and
# RES_FILE are resolved, while keeping RES_FILE as the authoritative path.
if command -v test_result_init >/dev/null 2>&1; then
    test_result_init "$RESULT_ID" "$RES_FILE" || true
else
    rm -f "$RES_FILE" 2>/dev/null || true
fi

# Export envs used by lib
export VIDEO_APP
export VIDEO_FW_DS
export VIDEO_FW_BACKUP_DIR
export VIDEO_NO_REBOOT
export VIDEO_FORCE
export LOG_DIR
export TAR_URL
export SSID
export PASSWORD

export NET_STABILIZE_SLEEP
export WGET_TIMEOUT_SECS
export WGET_TRIES

export APP_LAUNCH_SLEEP
export INTER_TEST_SLEEP

# --- EARLY dependency check (bail out fast) ---

# Ensure the app is executable if a path was provided but lacks +x
if [ -n "$VIDEO_APP" ] && [ -f "$VIDEO_APP" ] && [ ! -x "$VIDEO_APP" ]; then
    chmod +x "$VIDEO_APP" 2>/dev/null || true
    if [ ! -x "$VIDEO_APP" ]; then
        log_warn "App $VIDEO_APP is not executable and chmod failed; attempting to run anyway."
    fi
fi

# --- Optional: unpack a custom module tarball **once** (no env exports) ---
KVER="$(uname -r 2>/dev/null || printf '%s' unknown)"
if [ -n "$KO_TARBALL" ] && [ -f "$KO_TARBALL" ]; then
    DEST="/run/iris_mods/$KVER"
    if [ ! -d "$DEST" ]; then
        mkdir -p "$DEST" 2>/dev/null || true
        case "$KO_TARBALL" in
            *.tar|*.tar.gz|*.tgz|*.tar.xz|*.txz|*.tar.zst)
                if command -v tar >/dev/null 2>&1; then
                    # best-effort; keep extraction bounded to DEST
                    tar -xf "$KO_TARBALL" -C "$DEST" 2>/dev/null || true
                fi
                ;;
            *)
                :
                ;;
        esac
    fi
    if [ -d "$DEST/lib/modules/$KVER" ]; then
        KO_TREE="$DEST"
    else
        first_ko_dir="$(find "$DEST" -type f -name '*.ko*' -maxdepth 3 2>/dev/null | head -n1 | xargs -r dirname)"
        if [ -n "$first_ko_dir" ]; then
            if [ -n "$KO_DIRS" ]; then
                KO_DIRS="$first_ko_dir:$KO_DIRS"
            else
                KO_DIRS="$first_ko_dir"
            fi
        fi
    fi
    log_info "Custom module source prepared (tree='${KO_TREE:-none}', dirs='${KO_DIRS:-none}', prefer_custom=$KO_PREFER_CUSTOM)"
fi

if [ -n "$VIDEO_APP" ] && [ -f "$VIDEO_APP" ] && [ ! -x "$VIDEO_APP" ]; then
    chmod +x "$VIDEO_APP" 2>/dev/null || true
    if [ ! -x "$VIDEO_APP" ]; then
        log_warn "App $VIDEO_APP is not executable and chmod failed; attempting to run anyway."
    fi
fi

# Decide final app path: if --app given, require it; otherwise search PATH, /usr/bin, /data/vendor/iris_test_app
final_app=""

if [ -n "$VIDEO_APP" ] && [ -x "$VIDEO_APP" ]; then
    final_app="$VIDEO_APP"
else
    if command -v iris_v4l2_test >/dev/null 2>&1; then
        final_app="$(command -v iris_v4l2_test)"
    else
        if [ -x "/usr/bin/iris_v4l2_test" ]; then
            final_app="/usr/bin/iris_v4l2_test"
        else
            if [ -x "/data/vendor/iris_test_app/iris_v4l2_test" ]; then
                final_app="/data/vendor/iris_test_app/iris_v4l2_test"
            fi
        fi
    fi
fi

if [ -z "$final_app" ]; then
    log_skip "$TESTNAME SKIP - iris_v4l2_test not available (VIDEO_APP=$VIDEO_APP). Provide --app or install the binary."
    printf '%s\n' "$RESULT_ID SKIP" >"$RES_FILE"
    exit 0
fi

VIDEO_APP="$final_app"
export VIDEO_APP

# --- Resolve testcase path and cd so outputs land here ---
if ! check_dependencies grep sed awk find sort; then
    log_skip "$TESTNAME SKIP - required tools missing"
    printf '%s\n' "$RESULT_ID SKIP" >"$RES_FILE"
    exit 0
fi

if ! video_verify_settings_valid; then
    log_fail "$TESTNAME FAIL - invalid VIDEO_VERIFY='$VIDEO_VERIFY' (on, off), VIDEO_MIN_PSNR='$VIDEO_MIN_PSNR' or VIDEO_VERIFY_TIMEOUT='$VIDEO_VERIFY_TIMEOUT'"
    printf '%s\n' "$RESULT_ID FAIL" >"$RES_FILE"
    exit 0
fi
if [ "$VIDEO_VERIFY" = "on" ] && ! video_exist_cmd "$VIDEO_FFMPEG"; then
    log_skip "$TESTNAME SKIP - $VIDEO_FFMPEG not found: install FFmpeg to verify outputs, or set VIDEO_VERIFY=off"
    printf '%s\n' "$RESULT_ID SKIP" >"$RES_FILE"
    exit 0
fi
# Fill the decoder cache here: the per-case check runs in a subshell.
if video_verify_active; then
    video_ffmpeg_has_decoder h264 || true
fi

test_path="$(find_test_case_by_name "$TESTNAME" 2>/dev/null || echo "$SCRIPT_DIR")"

if ! cd "$test_path"; then
    log_error "cd failed: $test_path"
    printf '%s\n' "$RESULT_ID FAIL" >"$RES_FILE"
    exit 1
fi

# --- New: split logs by flavor, share bundle cache at root ---
LOG_ROOT="./logs_${TESTNAME}"
LOG_DIR="$LOG_ROOT"

if [ -n "$LOG_FLAVOR" ]; then
    LOG_DIR="$LOG_ROOT/$LOG_FLAVOR"
fi

mkdir -p "$LOG_DIR"
export LOG_DIR
export LOG_ROOT

# --- Detect top-level vs sub-run (when --stack both re-execs itself) ---
TOP_LEVEL_RUN="1"
if [ -n "$LOG_FLAVOR" ]; then
    TOP_LEVEL_RUN="0"
fi

# --- Opt-in local media bundle extraction (honored regardless of --config/--dir) ---
if [ -n "$CLIPS_TAR" ]; then
    # destination resolution: explicit --clips-dest > cfg dir > --dir > testcase dir
    clips_dest_resolved="$CLIPS_DEST"
    if [ -z "$clips_dest_resolved" ]; then
        if [ -n "$CFG" ] && [ -f "$CFG" ]; then
            clips_dest_resolved="$(cd "$(dirname "$CFG")" 2>/dev/null && pwd)"
        elif [ -n "$DIR" ] && [ -d "$DIR" ]; then
            clips_dest_resolved="$DIR"
        else
            clips_dest_resolved="$test_path"
        fi
    fi
    mkdir -p "$clips_dest_resolved" 2>/dev/null || true
    video_step "" "Extract custom clips tar → $clips_dest_resolved"
    case "$CLIPS_TAR" in
        *.tar|*.tar.gz|*.tgz|*.tar.xz|*.txz|*.tar.zst|*.tar.bz2|*.tbz2)
            if video_ensure_archive_extractor "$CLIPS_TAR"; then
                tar -xf "$CLIPS_TAR" -C "$clips_dest_resolved" ||
                    log_warn "Failed to extract --clips-tar $CLIPS_TAR"
            else
                log_warn "Archive tools unavailable, cannot extract --clips-tar $CLIPS_TAR"
            fi
            ;;
        *.zip)
            if command -v unzip >/dev/null 2>&1; then
                unzip -o "$CLIPS_TAR" -d "$clips_dest_resolved" >/dev/null 2>&1 || true
            else
                log_warn "unzip not available; cannot extract --clips-tar"
            fi
            ;;
        *)
            log_warn "Unrecognized archive type for --clips-tar: $CLIPS_TAR"
            ;;
    esac
fi

# Ensure rootfs meets minimum size (2GiB) BEFORE any downloads — only once
if [ "$TOP_LEVEL_RUN" -eq 1 ]; then
    ensure_rootfs_min_size 2
else
    log_info "Sub-run: skipping rootfs size check (already performed)."
fi

# If we're going to fetch, ensure network is online first — only once
if [ "$TOP_LEVEL_RUN" -eq 1 ]; then
    if [ "$EXTRACT_INPUT_CLIPS" = "true" ] && [ -z "$CFG" ] && [ -z "$DIR" ] && [ -z "$CLIPS_TAR" ]; then
        net_rc=1

        if command -v check_network_status_rc >/dev/null 2>&1; then
            check_network_status_rc
            net_rc=$?
        elif command -v check_network_status >/dev/null 2>&1; then
            check_network_status >/dev/null 2>&1
            net_rc=$?
        fi

        if [ "$net_rc" -ne 0 ]; then
            video_step "" "Bring network online (Wi-Fi credentials if provided)"
            ensure_network_online || true
            sleep "${NET_STABILIZE_SLEEP:-5}"
        else
            sleep "${NET_STABILIZE_SLEEP:-5}"
        fi
    fi
else
    log_info "Sub-run: skipping initial network bring-up."
fi

# Validate an explicitly requested Kodiak firmware override before downloads.
# Kodiak normally uses the firmware already provisioned by the image.
# --- Validate VIDEO_POLICY_SCOPE before any execution ---
# Only 'bundled' and 'all' are valid. An explicit non-empty value that is
# neither is a misconfiguration — fail fast rather than silently using bundled.
case "${VIDEO_POLICY_SCOPE:-}" in
    ""|bundled|all)
        ;;
    *)
        log_fail "$TESTNAME FAIL - invalid VIDEO_POLICY_SCOPE='${VIDEO_POLICY_SCOPE}'; accepted values: bundled, all"
        printf '%s\n' "$RESULT_ID FAIL" >"$RES_FILE"
        exit 1
        ;;
esac

early_plat="$VIDEO_PLATFORM"
if [ -z "$early_plat" ]; then
    early_plat="$(video_detect_platform)"
fi

early_stack="$(video_normalize_stack "$VIDEO_STACK")"

# Reject downstream|both on Shikra before package recovery or --stack both
# re-execution. Shikra is upstream-only; allowing the run to proceed would
# install the video overlay package set and then fail anyway.
if [ "$early_plat" = "shikra" ]; then
    case "$early_stack" in
        downstream|both)
            log_fail "$TESTNAME FAIL - Shikra is upstream-only; --stack downstream/both is not supported"
            printf '%s\n' "$RESULT_ID FAIL" >"$RES_FILE"
            exit 1
            ;;
    esac
fi

if [ "$early_plat" = "kodiak" ]; then
    case "$early_stack" in
        downstream|both)
            if [ -n "${VIDEO_FW_DS:-}" ] && [ ! -f "$VIDEO_FW_DS" ]; then
                log_fail "$TESTNAME FAIL - requested Kodiak firmware override does not exist: $VIDEO_FW_DS"
                printf '%s\n' "$RESULT_ID FAIL" >"$RES_FILE"
                exit 1
            fi

            if [ -n "${VIDEO_FW_DS:-}" ]; then
                log_info "Kodiak downstream will use the explicit firmware override: $VIDEO_FW_DS"
            else
                log_info "Kodiak downstream will use upstream image-provided firmware"
            fi
            ;;
    esac
fi

# --- Optional early fetch of bundle (best-effort, ALWAYS in LOG_ROOT) — only once
if [ "$TOP_LEVEL_RUN" -eq 1 ]; then
    if [ "$EXTRACT_INPUT_CLIPS" = "true" ] && [ -z "$CFG" ] && [ -z "$DIR" ]; then
        if [ -n "$CLIPS_TAR" ]; then
            log_info "Custom --clips-tar provided; skipping online early fetch."
        else
            video_step "" "Early bundle fetch (best-effort)"

            saved_log_dir="$LOG_DIR"
            LOG_DIR="$LOG_ROOT"
            export LOG_DIR

            if command -v check_network_status_rc >/dev/null 2>&1; then
                check_network_status_rc
                early_network_rc=$?

                case "$early_network_rc" in
                    1)
                        log_info "No configured IP route is available, skipping early media bundle fetch"
                        ;;
                    0|2)
                        if [ "$early_network_rc" -eq 2 ]; then
                            log_info "Generic reachability is inconclusive, trying the configured media endpoint"
                        fi
                        video_fetch_clip_bundle "$TAR_URL" || true
                        ;;
                esac
            else
                video_fetch_clip_bundle "$TAR_URL" || true
            fi

            LOG_DIR="$saved_log_dir"
            export LOG_DIR
        fi
    else
        log_info "Skipping early bundle fetch (explicit --config/--dir provided or EXTRACT_INPUT_CLIPS=false)."
    fi
else
    log_info "Sub-run: skipping early bundle fetch."
fi

# --- If user asked for both stacks, re-invoke ourselves for base and overlay ---
if [ "${VIDEO_STACK}" = "both" ]; then
    build_reexec_args() {
        args=""

        if [ -n "${CFG:-}" ]; then
            esc_cfg="$(printf %s "$CFG" | sed "s/'/'\\\\''/g")"
            args="$args --config '$esc_cfg'"
        fi

        if [ -n "${DIR:-}" ]; then
            esc_dir="$(printf %s "$DIR" | sed "s/'/'\\\\''/g")"
            args="$args --dir '$esc_dir'"
        fi

        if [ -n "${PATTERN:-}" ]; then
            esc_pat="$(printf %s "$PATTERN" | sed "s/'/'\\\\''/g")"
            args="$args --pattern '$esc_pat'"
        fi

        if [ -n "${TIMEOUT:-}" ]; then
            args="$args --timeout $(printf %s "$TIMEOUT")"
        fi

        if [ "${STRICT:-0}" -eq 1 ]; then
            args="$args --strict"
        fi

        if [ "${DMESG_SCAN:-1}" -eq 0 ]; then
            args="$args --no-dmesg"
        fi

        if [ -n "${MAX:-}" ] && [ "$MAX" -gt 0 ] 2>/dev/null; then
            args="$args --max $MAX"
        fi

        if [ "${STOP_ON_FAIL:-0}" -eq 1 ]; then
            args="$args --stop-on-fail"
        fi

        if [ -n "${LOGLEVEL:-}" ]; then
            args="$args --loglevel $(printf %s "$LOGLEVEL")"
        fi

        if [ -n "${REPEAT:-}" ]; then
            args="$args --repeat $(printf %s "$REPEAT")"
        fi

        if [ -n "${REPEAT_DELAY:-}" ]; then
            args="$args --repeat-delay $(printf %s "$REPEAT_DELAY")"
        fi

        if [ -n "${REPEAT_POLICY:-}" ]; then
            esc_pol="$(printf %s "$REPEAT_POLICY" | sed "s/'/'\\\\''/g")"
            args="$args --repeat-policy '$esc_pol'"
        fi

        if [ -n "${JUNIT_OUT:-}" ]; then
            esc_junit="$(printf %s "$JUNIT_OUT" | sed "s/'/'\\\\''/g")"
            args="$args --junit '$esc_junit'"
        fi

        if [ "${DRY:-0}" -eq 1 ]; then
            args="$args --dry-run"
        fi

        if [ -n "${EXTRACT_INPUT_CLIPS:-}" ] && [ "$EXTRACT_INPUT_CLIPS" != "true" ]; then
            args="$args --extract-input-clips $(printf %s "$EXTRACT_INPUT_CLIPS")"
        fi

        if [ "${VERBOSE:-0}" -eq 1 ]; then
            args="$args --verbose"
        fi

        if [ -n "${VIDEO_PLATFORM:-}" ]; then
            esc_plat="$(printf %s "$VIDEO_PLATFORM" | sed "s/'/'\\\\''/g")"
            args="$args --platform '$esc_plat'"
        fi

        if [ -n "${VIDEO_FW_DS:-}" ]; then
            esc_fw="$(printf %s "$VIDEO_FW_DS" | sed "s/'/'\\\\''/g")"
            args="$args --downstream-fw '$esc_fw'"
        fi

        if [ "${VIDEO_FORCE:-0}" -eq 1 ]; then
            args="$args --force"
        fi

        if [ -n "${VIDEO_APP:-}" ]; then
            esc_app="$(printf %s "$VIDEO_APP" | sed "s/'/'\\\\''/g")"
            args="$args --app '$esc_app'"
        fi

        if [ -n "${SSID:-}" ]; then
            esc_ssid="$(printf %s "$SSID" | sed "s/'/'\\\\''/g")"
            args="$args --ssid '$esc_ssid'"
        fi

        if [ -n "${PASSWORD:-}" ]; then
            esc_pwd="$(printf %s "$PASSWORD" | sed "s/'/'\\\\''/g")"
            args="$args --password '$esc_pwd'"
        fi

        if [ -n "${APP_LAUNCH_SLEEP:-}" ]; then
            args="$args --app-launch-sleep $(printf %s "$APP_LAUNCH_SLEEP")"
        fi

        if [ -n "${INTER_TEST_SLEEP:-}" ]; then
            args="$args --inter-test-sleep $(printf %s "$INTER_TEST_SLEEP")"
        fi

        # --- Stabilizers passthrough ---
        if [ -n "${RETRY_ON_FAIL:-}" ]; then
            args="$args --retry-on-fail $(printf %s "$RETRY_ON_FAIL")"
        fi
        if [ -n "${POST_TEST_SLEEP:-}" ]; then
            args="$args --post-test-sleep $(printf %s "$POST_TEST_SLEEP")"
        fi

        # --- Media bundle passthrough ---
        if [ -n "${CLIPS_TAR:-}" ]; then
            esc_tar="$(printf %s "$CLIPS_TAR" | sed "s/'/'\\\\''/g")"
            args="$args --clips-tar '$esc_tar'"
        fi
        if [ -n "${CLIPS_DEST:-}" ]; then
            esc_dst="$(printf %s "$CLIPS_DEST" | sed "s/'/'\\\\''/g")"
            args="$args --clips-dest '$esc_dst'"
        fi

        # --- Result identity passthrough (RESULT_ID, not TESTNAME) ---
        if [ -n "${RESULT_ID:-}" ] && [ "$RESULT_ID" != "$TESTNAME" ]; then
            esc_rid="$(printf %s "$RESULT_ID" | sed "s/'/'\\\\''/g")"
            args="$args --testname '$esc_rid'"
        fi

        # --- Missing-media SKIP passthrough ---
        if [ "${MISSING_MEDIA_SKIP:-0}" = "1" ]; then
            args="$args --missing-media-skip"
        fi

        printf "%s" "$args"
    }

    reexec_args="$(build_reexec_args)"

    # Give each child a dedicated, pre-initialized result file so they do not
    # share state and stale data from a previous run cannot be read. The files
    # are placed alongside the parent RES_FILE so they stay on the same filesystem.
    _res_dir="$(dirname "$RES_FILE")"
    _base_res="${_res_dir}/.child_base_$$.res"
    _overlay_res="${_res_dir}/.child_overlay_$$.res"
    : > "$_base_res"
    : > "$_overlay_res"

    # Escape paths for single-quote insertion in sh -c strings (same method used
    # throughout build_reexec_args) so apostrophes in directory names do not break
    # the child launch with "Unterminated quoted string".
    _esc_base_res="$(printf %s "$_base_res" | sed "s/'/'\\\\''/g")"
    _esc_overlay_res="$(printf %s "$_overlay_res" | sed "s/'/'\\\\''/g")"

    log_info "[both] starting BASE (upstream) pass"
    # shellcheck disable=SC2086
    sh -c "'$0' --stack base --log-flavor upstream --result-file '$_esc_base_res' $reexec_args"
    rc_base=$?

    log_info "[both] starting OVERLAY (downstream) pass"
    # shellcheck disable=SC2086
    sh -c "'$0' --stack overlay --log-flavor downstream --result-file '$_esc_overlay_res' $reexec_args"
    rc_overlay=$?

    # Validate each child result using the shared result_read_verdict() helper
    # from functestlib.sh. It checks field count, identity match, and verdict
    # validity, treating anything malformed or mismatched as FAIL (conservative).
    # Must be called before rm -f so the files are still readable.
    base_status="$(result_read_verdict "$_base_res" "$RESULT_ID")"
    overlay_status="$(result_read_verdict "$_overlay_res" "$RESULT_ID")"
    rm -f "$_base_res" "$_overlay_res" 2>/dev/null || true

    # A non-zero exit always overrides to FAIL regardless of .res content.
    if [ "$rc_base" -ne 0 ]; then base_status="FAIL"; fi
    if [ "$rc_overlay" -ne 0 ]; then overlay_status="FAIL"; fi

    log_info "[both] child verdicts: base=$base_status overlay=$overlay_status"

    # Aggregate verdicts. PASS requires at least one executed PASS with the
    # other being PASS or SKIP. Both SKIP means no codec ran. Everything else
    # (FAIL, invalid, missing) is FAIL.
    if [ "$base_status" = "SKIP" ] && [ "$overlay_status" = "SKIP" ]; then
        log_skip "[both] both passes SKIPped; no codec executed. Overall SKIP."
        printf '%s\n' "$RESULT_ID SKIP" >"$RES_FILE"
        exit 0
    elif { [ "$base_status" = "PASS" ] && [ "$overlay_status" = "PASS" ]; } ||
         { [ "$base_status" = "PASS" ] && [ "$overlay_status" = "SKIP" ]; } ||
         { [ "$base_status" = "SKIP" ] && [ "$overlay_status" = "PASS" ]; }; then
        if [ "$base_status" = "PASS" ] && [ "$overlay_status" = "SKIP" ]; then
            log_info "[both] upstream/base PASS; downstream/overlay SKIP. Overall PASS."
        elif [ "$base_status" = "SKIP" ] && [ "$overlay_status" = "PASS" ]; then
            log_info "[both] downstream/overlay PASS; upstream/base SKIP. Overall PASS."
        else
            log_pass "[both] both passes succeeded"
        fi
        printf '%s\n' "$RESULT_ID PASS" >"$RES_FILE"
        exit 0
    else
        log_fail "[both] child verdicts not acceptable (base=$base_status overlay=$overlay_status)"
        printf '%s\n' "$RESULT_ID FAIL" >"$RES_FILE"
        exit 1
    fi
fi

log_info "----------------------------------------------------------------------"
log_info "---------------------- Starting $TESTNAME (modular) -------------------"
log_info "STACK=$VIDEO_STACK PLATFORM=${VIDEO_PLATFORM:-auto} STRICT=$STRICT DMESG_SCAN=$DMESG_SCAN"
log_info "TIMEOUT=${TIMEOUT}s LOGLEVEL=$LOGLEVEL REPEAT=$REPEAT REPEAT_POLICY=$REPEAT_POLICY"
log_info "APP=$VIDEO_APP"
if [ -n "$VIDEO_FW_DS" ]; then
    log_info "Downstream FW override: $VIDEO_FW_DS"
fi
if [ -n "$KO_TREE$KO_DIRS$KO_TARBALL" ]; then
    if [ -n "$KO_TREE" ]; then
        log_info "Custom module tree (modprobe -d): $KO_TREE"
    fi
    if [ -n "$KO_DIRS" ]; then
        log_info "Custom ko dir(s): $KO_DIRS (prefer_custom=$KO_PREFER_CUSTOM)"
    fi
fi
if [ -n "$VIDEO_FW_BACKUP_DIR" ]; then
    log_info "FW backup override: $VIDEO_FW_BACKUP_DIR"
fi
if [ "$VERBOSE" -eq 1 ]; then
    log_info "CWD=$(pwd) | SCRIPT_DIR=$SCRIPT_DIR | test_path=$test_path"
fi
log_info "SLEEPS: app-launch=${APP_LAUNCH_SLEEP}s, inter-test=${INTER_TEST_SLEEP}s"

# Warn if not root (module/blacklist ops may fail)
video_warn_if_not_root

# --- Ensure desired video stack (hot switch best-effort) ---
plat="$VIDEO_PLATFORM"
if [ -z "$plat" ]; then
    plat=$(video_detect_platform)
fi
log_info "Detected platform: $plat"

VIDEO_STACK="$(video_normalize_stack "$VIDEO_STACK")"
pre_stack="$(video_stack_status "$plat")"
log_info "Current video stack (pre): $pre_stack"

VIDEO_OS_ID="unknown"
if command -v pkg_detect_os_id >/dev/null 2>&1; then
    VIDEO_OS_ID="$(pkg_detect_os_id 2>/dev/null || true)"
elif [ -r /etc/os-release ]; then
    VIDEO_OS_ID="$(
        sed -n 's/^ID=//p' /etc/os-release |
            sed -n '1p' |
            tr -d '"' |
            tr '[:upper:]' '[:lower:]'
    )"
fi

VIDEO_PACKAGE_MANAGED_STACK=0
VIDEO_PACKAGE_RECOVERY_APPLICABLE=0
video_package_set_ready_before=0

if [ "$VIDEO_STACK" = "downstream" ] && video_platform_has_stack_policy "$plat"; then
    case "$VIDEO_OS_ID" in
        debian|ubuntu|centos)
            VIDEO_PACKAGE_RECOVERY_APPLICABLE=1
            ;;
    esac
fi

if [ "$VIDEO_PACKAGE_RECOVERY_APPLICABLE" -eq 1 ]; then
    for required_helper in \
        pkg_provider_init \
        pkg_verify_package_set_installed \
        pkg_ensure_optional_package_set_present; do
        if ! command -v "$required_helper" >/dev/null 2>&1; then
            log_fail "$TESTNAME FAIL - required video overlay package helper is unavailable: $required_helper"
            printf '%s\n' "$RESULT_ID FAIL" >"$RES_FILE"
            exit 1
        fi
    done

    pkg_provider_init

    if pkg_verify_package_set_installed video-overlay; then
        video_package_set_ready_before=1
    fi

    if ! pkg_ensure_optional_package_set_present \
        video-overlay \
        none \
        auto \
        --overlay; then
        log_fail "$TESTNAME FAIL - failed to ensure Qualcomm video overlay package set"
        printf '%s\n' "$RESULT_ID FAIL" >"$RES_FILE"
        exit 1
    fi

    log_pass "Qualcomm video overlay package set is ready"

    if [ "$video_package_set_ready_before" -eq 0 ]; then
        VIDEO_PACKAGE_MANAGED_STACK=1
    fi
fi

# Kodiak + upstream → install backup firmware to /lib/firmware before switching
if [ "$plat" = "kodiak" ]; then
    case "$VIDEO_STACK" in
        upstream|up|base)
            video_step "" "Kodiak upstream firmware install"
            video_kodiak_install_firmware || true
            ;;
    esac
fi

# --- Optional cleanup: robust capture + normalization of post-stack value ---
video_stack_probe_mode="full"
if [ "$VIDEO_PACKAGE_MANAGED_STACK" -eq 1 ]; then
    video_stack_probe_mode="loaded-only"
fi
video_dump_stack_state "pre" "$video_stack_probe_mode"

# --- Custom .ko staging (only if user provided --ko-dir) ---
if [ -n "${KO_DIRS:-}" ]; then
    case "$(video_normalize_stack "$VIDEO_STACK")" in
        downstream|overlay|down)
            KVER="$(uname -r 2>/dev/null || printf '%s' unknown)"

            if command -v video_find_module_file >/dev/null 2>&1; then
                modpath="$(video_find_module_file iris_vpu "$KO_DIRS" 2>/dev/null | tail -n1 | tr -d '\r')"
            else
                modpath=""
            fi

            if [ -n "$modpath" ] && [ -f "$modpath" ]; then
                log_info "Using custom iris_vpu candidate: $modpath"
                if command -v video_ensure_moddir_install >/dev/null 2>&1; then
                    video_ensure_moddir_install "$modpath" "$KVER" >/dev/null 2>&1 || true
                fi
                if command -v depmod >/dev/null 2>&1; then
                    depmod -a "$KVER" >/dev/null 2>&1 || true
                fi
            else
                log_warn "KO_DIRS set, but iris_vpu.ko not found under: $KO_DIRS"
            fi
            ;;
    esac
fi

video_step "" "Apply desired stack = $VIDEO_STACK"

stack_tmp="$LOG_DIR/.ensure_stack.$$.out"
: > "$stack_tmp"

if [ "$VIDEO_PACKAGE_MANAGED_STACK" -eq 1 ]; then
    log_info "Package-managed video stack, validating module state without runner modprobe operations"
    video_stack_status "$plat" >"$stack_tmp" 2>&1 || true
else
    video_ensure_stack "$VIDEO_STACK" "$plat" >"$stack_tmp" 2>&1 || true
fi

if [ -s "$stack_tmp" ]; then
    total_lines="$(wc -l < "$stack_tmp" 2>/dev/null | tr -d ' ')"
    if [ -n "$total_lines" ] && [ "$total_lines" -gt 1 ] 2>/dev/null; then
        head -n $((total_lines - 1)) "$stack_tmp"
    fi
    post_stack="$(tail -n 1 "$stack_tmp" | tr -d '\r')"
else
    post_stack=""
fi

rm -f "$stack_tmp" 2>/dev/null || true

if [ -z "$post_stack" ] || [ "$post_stack" = "unknown" ]; then
    if video_platform_has_stack_policy "$plat"; then
        log_warn "Could not establish requested stack=$VIDEO_STACK (platform=$plat), check module and probe diagnostics"
    else
        log_warn "Could not identify a registered codec for platform=$plat, no board-specific stack switch was attempted"
    fi
    post_stack="$(video_stack_status "$plat")"
fi

log_info "Video stack (post): $post_stack"

video_dump_stack_state "post" "$video_stack_probe_mode"

# --- Custom .ko load assist (only if user provided --ko-dir) ---
if [ -n "${KO_DIRS:-}" ]; then
    case "$(video_normalize_stack "$VIDEO_STACK")" in
        downstream|overlay|down)
            if ! video_has_module_loaded iris_vpu 2>/dev/null; then
                if command -v video_find_module_file >/dev/null 2>&1; then
                    modpath2="$(video_find_module_file iris_vpu "$KO_DIRS" 2>/dev/null | tail -n1 | tr -d '\r')"
                else
                    modpath2=""
                fi

                if [ "$KO_PREFER_CUSTOM" = "1" ] && [ -n "$modpath2" ] && [ -f "$modpath2" ]; then
                    if command -v video_insmod_with_deps >/dev/null 2>&1; then
                        log_info "Prefer custom: insmod with deps: $modpath2"
                        video_insmod_with_deps "$modpath2" >/dev/null 2>&1 || true
                    fi
                fi
            fi
            ;;
    esac
fi

# Always refresh/prune device nodes (even if no switch occurred)
video_step "" "Refresh V4L device nodes (udev trigger + prune stale)"
video_clean_and_refresh_v4l || true

# --- Hard gate: if requested stack not in effect, abort immediately (platform-aware)
# Use the preparation resolver so unknown board identity is not mistaken for
# missing upstream modules. Runtime discovery must still prove codec readiness.
gate_stack="$(video_resolve_stack "$VIDEO_STACK" "$plat")"
log_info "[STACK] requested=$VIDEO_STACK resolved=$gate_stack platform=$plat"

case "$gate_stack" in
  upstream|up|base)
    if ! video_validate_upstream_loaded "$plat"; then
        case "$plat" in
            lemans|monaco)
                msg="qcom_iris not both present"
                ;;
            kodiak)
                msg="venus_core/dec/enc not all present"
                ;;
            *)
                msg="no registered upstream codec with a recognized bound driver for platform $plat"
                ;;
        esac
        log_fail "[STACK] Upstream requested but $msg; aborting."
        printf '%s\n' "$RESULT_ID FAIL" >"$RES_FILE"
        exit 1
    fi
    ;;
  downstream|overlay|down)
    if ! video_validate_downstream_loaded "$plat"; then
        case "$plat" in
            lemans|monaco)
                msg="iris_vpu missing or qcom_iris still loaded"
                ;;
            kodiak)
                msg="iris_vpu missing or venus_core still loaded"
                ;;
            *)
                msg="no registered downstream codec with a recognized bound driver for platform $plat"
                ;;
        esac
        log_fail "[STACK] Downstream requested but $msg; aborting."
        printf '%s\n' "$RESULT_ID FAIL" >"$RES_FILE"
        exit 1
    fi
    ;;
  *)
    log_fail "[STACK] Cannot validate requested stack=$VIDEO_STACK, runtime selection=$gate_stack platform=$plat"
    printf '%s\n' "$RESULT_ID FAIL" >"$RES_FILE"
    exit 1
    ;;
esac

# Per-platform module validation (informational)
case "$plat" in
    lemans|monaco)
        if [ "$post_stack" = "upstream" ]; then
            if video_has_module_loaded qcom_iris && video_has_module_loaded iris_vpu; then
                log_pass "Upstream validated: qcom_iris + iris_vpu present"
            elif video_has_module_loaded qcom_iris && ! video_has_module_loaded iris_vpu; then
                log_pass "Upstream validated: qcom_iris present (pure upstream build)"
            else
                log_warn "Upstream expected but qcom_iris not present"
            fi
        elif [ "$post_stack" = "downstream" ]; then
            if video_has_module_loaded iris_vpu && ! video_has_module_loaded qcom_iris; then
                log_pass "Downstream validated: only iris_vpu present"
            else
                log_warn "Downstream expected but qcom_iris still loaded or iris_vpu missing"
            fi
        fi
        ;;
    kodiak)
        if [ "$post_stack" = "upstream" ]; then
            if video_has_module_loaded venus_core && video_has_module_loaded venus_dec && video_has_module_loaded venus_enc; then
                log_pass "Upstream validated: venus_core/dec/enc present"
            elif video_has_module_loaded qcom_iris && ! video_has_module_loaded iris_vpu; then
                log_pass "Upstream validated: qcom_iris present (pure upstream build on Kodiak)"
            else
                log_warn "Upstream expected but neither Venus trio nor pure qcom_iris path validated"
            fi
        elif [ "$post_stack" = "downstream" ]; then
            if video_has_module_loaded iris_vpu; then
                log_pass "Downstream validated: iris_vpu present (Kodiak)"
            else
                log_warn "Downstream expected but iris_vpu not present (Kodiak)"
            fi
        fi
        ;;
    shikra)
        if [ "$post_stack" = "upstream" ]; then
            if video_qcom_iris_active; then
                log_pass "Upstream validated: qcom_iris present (Shikra)"
            else
                log_warn "Upstream expected but qcom_iris not present (Shikra)"
            fi
        fi
        ;;
    *)
        log_info "Platform has no board-specific module policy, registered runtime codec validation was used"
        ;;
esac

# Validate numeric loglevel
case "$LOGLEVEL" in
    ''|*[!0-9]* )
        log_warn "Non-numeric --loglevel '$LOGLEVEL'; using 15"
        LOGLEVEL=15
        ;;
esac

# --- Discover config list ---
CFG_LIST="$LOG_DIR/.cfgs"
: > "$CFG_LIST"

if [ -n "$CFG" ] && [ -d "$CFG" ]; then
    DIR="$CFG"
    CFG=""
fi

if [ -z "$CFG" ]; then
    if [ -n "$DIR" ]; then
        base_dir="$DIR"
        # Prune generated output directories (logs_*) before enumerating configs.
        # Using -prune rather than ! -path avoids path-spelling issues with
        # trailing slashes and relative roots (e.g. "./" vs "." vs absolute).
        if [ -n "$PATTERN" ]; then
            find "$base_dir" \
                -name "logs_*" -prune -o \
                -type f -name "$PATTERN" -print \
                2>/dev/null | sort > "$CFG_LIST"
        else
            find "$base_dir" \
                -name "logs_*" -prune -o \
                -type f -name "*.json" -print \
                2>/dev/null | sort > "$CFG_LIST"
        fi
        log_info "Using custom config directory: $base_dir"
    else
        log_info "No --config passed, searching for JSON under testcase dir: $test_path"
        find "$test_path" \
            -name "logs_*" -prune -o \
            -type f -name "*.json" -print \
            2>/dev/null | sort > "$CFG_LIST"
    fi
else
    printf '%s\n' "$CFG" > "$CFG_LIST"
fi

if [ ! -s "$CFG_LIST" ]; then
    log_skip "$TESTNAME SKIP - no JSON configs found"
    printf '%s\n' "$RESULT_ID SKIP" >"$RES_FILE"
    exit 0
fi

cfg_count="$(wc -l < "$CFG_LIST" 2>/dev/null | tr -d ' ')"
log_info "Discovered $cfg_count JSON config(s) to run"

# --- JUnit prep / results files ---
JUNIT_TMP="$LOG_DIR/.junit_cases.xml"
: > "$JUNIT_TMP"

printf '%s\n' "mode,id,result,name,elapsed,pass_runs,fail_runs" > "$LOG_DIR/results.csv"
: > "$LOG_DIR/summary.txt"

# --- Suite loop ---
total="0"
pass="0"
fail="0"
skip="0"
suite_rc="0"
first_case="1"

while IFS= read -r cfg; do
    if [ -z "$cfg" ]; then
        continue
    fi

    # Inter-test pause (skip before the very first case)
    if [ "$first_case" -eq 0 ] 2>/dev/null; then
        case "$INTER_TEST_SLEEP" in
            ''|*[!0-9]* )
                :
                ;;
            0)
                :
                ;;
            *)
                log_info "Inter-test sleep ${INTER_TEST_SLEEP}s"
                sleep "$INTER_TEST_SLEEP"
                ;;
        esac
    fi
    first_case="0"

    total=$((total + 1))

    if video_is_decode_cfg "$cfg"; then
        mode="decode"
    else
        mode="encode"
    fi

    name_and_id="$(video_pretty_name_from_cfg "$cfg")"
    pretty="$(printf '%s' "$name_and_id" | cut -d'|' -f1)"
    raw_codec="$(video_guess_codec_from_cfg "$cfg")"
    codec="$(video_canon_codec "$raw_codec")"
    safe_codec="$(printf '%s' "$codec" | tr ' /' '__')"
    base_noext="$(basename "$cfg" .json)"
    id="${mode}-${safe_codec}-${base_noext}"

    log_info "----------------------------------------------------------------------"
    log_info "[$id] START — mode=$mode codec=$codec name=\"$pretty\" cfg=\"$cfg\""

    video_step "$id" "Check /dev/video* presence"
    if ! video_devices_present; then
        log_skip "[$id] SKIP - no /dev/video* nodes"
        printf '%s\n' "$id SKIP $pretty" >> "$LOG_DIR/summary.txt"
        printf '%s\n' "$mode,$id,SKIP,$pretty,0,0,0" >> "$LOG_DIR/results.csv"
        skip=$((skip + 1))
        continue
    fi

    if video_verify_active && ! vsup=$(video_verify_cfg_supported "$cfg"); then
        log_skip "[$id] SKIP - output cannot be verified: $vsup (VIDEO_VERIFY=off runs it unverified)"
        printf '%s\n' "$id SKIP $pretty" >> "$LOG_DIR/summary.txt"
        printf '%s\n' "$mode,$id,SKIP,$pretty,0,0,0" >> "$LOG_DIR/results.csv"
        skip=$((skip + 1))
        continue
    fi

    # Fetch only when not explicitly provided a config/dir and feature enabled
    if [ "$EXTRACT_INPUT_CLIPS" = "true" ] && [ -z "$CFG" ] && [ -z "$DIR" ]; then
        if [ -n "$CLIPS_TAR" ]; then
            log_info "[$id] Custom --clips-tar provided; skipping online per-test fetch."
            ce=0
        else
            video_step "$id" "Ensure clips present or fetch"

            saved_log_dir_case="$LOG_DIR"
            LOG_DIR="$LOG_ROOT"
            export LOG_DIR

            video_ensure_clips_present_or_fetch "$cfg" "$TAR_URL"
            ce=$?

            LOG_DIR="$saved_log_dir_case"
            export LOG_DIR

            # Map generic download errors to "offline" if link just flapped
            if [ "$ce" -eq 1 ] 2>/dev/null; then
                sleep "${NET_STABILIZE_SLEEP:-5}"

                if command -v check_network_status_rc >/dev/null 2>&1; then
                    check_network_status_rc
                    case_network_rc=$?

                    if [ "$case_network_rc" -eq 1 ]; then
                        ce=2
                    fi
                elif command -v check_network_status >/dev/null 2>&1; then
                    if ! check_network_status >/dev/null 2>&1; then
                        ce=2
                    fi
                fi
            fi

            if [ "$ce" -eq 2 ] 2>/dev/null; then
                if [ "$mode" = "decode" ]; then
                    log_skip "[$id] SKIP - offline and clips missing (decode case)"
                    printf '%s\n' "$id SKIP $pretty" >> "$LOG_DIR/summary.txt"
                    printf '%s\n' "$mode,$id,SKIP,$pretty,0,0,0" >> "$LOG_DIR/results.csv"
                    skip=$((skip + 1))
                    continue
                fi
            elif [ "$ce" -eq 1 ] 2>/dev/null; then
                log_fail "[$id] FAIL - fetch/extract failed while online"
                printf '%s\n' "$id FAIL $pretty" >> "$LOG_DIR/summary.txt"
                printf '%s\n' "$mode,$id,FAIL,$pretty,0,0,0" >> "$LOG_DIR/results.csv"
                fail=$((fail + 1))
                suite_rc=1

                if [ "$STOP_ON_FAIL" -eq 1 ]; then
                    break
                fi

                continue
            fi
        fi
    else
        log_info "[$id] Fetch disabled (explicit --config/--dir)."
    fi

    # Strict clip existence check after optional fetch
    video_step "$id" "Verify required clips exist"
    missing_case="0"
    missing_first=""  # first missing clip absolute path (for diagnostics)
    clips_file="$LOG_DIR/.clips.$$"

    video_extract_input_clips "$cfg" > "$clips_file"

    if [ -s "$clips_file" ]; then
        while IFS= read -r pth; do
            if [ -z "$pth" ]; then
                continue
            fi

            case "$pth" in
                /*)
                    abs="$pth"
                    ;;
                *)
                    abs="$(cd "$(dirname "$cfg")" 2>/dev/null && pwd)/$pth"
                    ;;
            esac

            if [ ! -f "$abs" ]; then
                missing_case=1
                if [ -z "$missing_first" ]; then
                    missing_first="$abs"
                fi
            fi
        done < "$clips_file"
    fi

    rm -f "$clips_file" 2>/dev/null || true

    if [ "$missing_case" -eq 1 ] 2>/dev/null; then
        if [ "${MISSING_MEDIA_SKIP:-0}" = "1" ]; then
            # Opt-in path: missing clips on an image that never pre-staged them
            # is treated as SKIP, not FAIL, so codec-ready images are not penalised.
            log_skip "[$id] SKIP - required input clip not found: $missing_first (cfg=$cfg, clips-tar=${CLIPS_TAR:-none}, clips-dest=${CLIPS_DEST:-none})"
            printf '%s\n' "$id SKIP $missing_first (cfg=$cfg, clips-tar=${CLIPS_TAR:-none}, clips-dest=${CLIPS_DEST:-none})" >> "$LOG_DIR/summary.txt"
            printf '%s\n' "$mode,$id,SKIP,$pretty,0,0,0" >> "$LOG_DIR/results.csv"
            skip=$((skip + 1))
        else
            log_fail "[$id] Required input clip not found: $missing_first (cfg=$cfg, clips-tar=${CLIPS_TAR:-none}, clips-dest=${CLIPS_DEST:-none})"
            printf '%s\n' "$id FAIL $missing_first (cfg=$cfg, clips-tar=${CLIPS_TAR:-none}, clips-dest=${CLIPS_DEST:-none})" >> "$LOG_DIR/summary.txt"
            printf '%s\n' "$mode,$id,FAIL,$pretty,0,0,0" >> "$LOG_DIR/results.csv"
            fail=$((fail + 1))
            suite_rc=1

            if [ "$STOP_ON_FAIL" -eq 1 ]; then
                break
            fi
        fi

        continue
    fi

    # --- Platform feature-support SKIP for Shikra/Agatti ---
    # video_config_unsupported_reason() is defined in lib_video.sh; covers
    # QC08C, QC10C/HDR, AV1 codec, Rotate/Flip controls, and 4K (Width>=3840).
    # Uses video_detect_platform() — consistent with the stack-selection above.
    # Uses 'continue' (not 'exit 0') so send-to-lava.sh in the YAML still runs.
    _plat_unsup="$(video_config_unsupported_reason "$cfg")"
    if [ -n "$_plat_unsup" ]; then
        log_skip "[$id] SKIP - $_plat_unsup"
        printf '%s\n' "$id SKIP $_plat_unsup" >> "$LOG_DIR/summary.txt"
        printf '%s\n' "$mode,$id,SKIP,$_plat_unsup,0,0,0" >> "$LOG_DIR/results.csv"
        skip=$((skip + 1))
        continue
    fi

    # -----------------------------------------------------------------------
    # Stage the effective config once per test case, before the repeat loop.
    # Both normal runs and retries use the same staged path so they cannot
    # diverge. Platforms with no matching policy row use the original config
    # unchanged (no-op path through video_policy_lookup).
    #
    # Policy rewrites are restricted to the bundled fixture configs by default
    # (base_*.json and overlay_*.json) so that user-supplied configs passed via
    # --config are not silently modified. Set VIDEO_POLICY_SCOPE=all to apply
    # the policy to every config regardless of filename.
    # -----------------------------------------------------------------------
    effective_cfg="$cfg"
    vpl_policy_file="$LOG_DIR/.policy_${id}.$$.txt"
    # Resolve the config to an absolute path and compare against the actual
    # bundled fixture paths in the suite directory. A config that merely has
    # the same basename as a bundled fixture (e.g. /data/base_h264Encoder.json)
    # is treated as user-supplied and is not rewritten by default.
    vpl_cfg_resolved="$(cd "$(dirname "$cfg")" 2>/dev/null && pwd)/$(basename "$cfg")"
    vpl_apply_policy=0
    case "$vpl_cfg_resolved" in
        "$SCRIPT_DIR/base_h264Encoder.json"|\
        "$SCRIPT_DIR/base_h265Encoder.json"|\
        "$SCRIPT_DIR/overlay_h264Encoder.json"|\
        "$SCRIPT_DIR/overlay_h265Encoder.json")
            vpl_apply_policy=1
            ;;
        *)
            if [ "${VIDEO_POLICY_SCOPE:-bundled}" = "all" ]; then
                vpl_apply_policy=1
            fi
            ;;
    esac
    if [ "$vpl_apply_policy" -eq 1 ]; then
        video_policy_lookup "$plat" "$mode" "$codec" > "$vpl_policy_file" 2>/dev/null || true
    fi

    if [ -s "$vpl_policy_file" ]; then
        vpl_staged="$cfg"
        vpl_stage_ok=1
        while IFS='|' read -r vpl_ctrl vpl_val; do
            [ -z "$vpl_ctrl" ] && continue
            vpl_result="$(video_stage_control_override \
                "$vpl_staged" "$vpl_ctrl" "$vpl_val" "$LOG_DIR")"
            vpl_rc=$?
            if [ "$vpl_rc" -eq 2 ]; then
                # Policy requires this control but the config does not declare it.
                # Running the original config would silently use the platform default
                # (potentially unsupported) value — fail preparation instead.
                log_warn "[$id] Required control '$vpl_ctrl' is absent from config '$vpl_staged'; aborting preparation"
                vpl_stage_ok=0
                break
            fi
            if [ "$vpl_rc" -ne 0 ]; then
                log_warn "[$id] Config staging failed for control '$vpl_ctrl'; aborting preparation"
                vpl_stage_ok=0
                break
            fi
            if [ -n "$vpl_result" ] && [ -f "$vpl_result" ]; then
                vpl_staged="$vpl_result"
            fi
        done < "$vpl_policy_file"

        if [ "$vpl_stage_ok" -eq 0 ]; then
            rm -f "$vpl_policy_file" 2>/dev/null || true
            log_fail "[$id] FAIL - config preparation failed"
            printf '%s\n' "$id FAIL $pretty" >> "$LOG_DIR/summary.txt"
            printf '%s\n' "$mode,$id,FAIL,$pretty,0,0,0" >> "$LOG_DIR/results.csv"
            fail=$((fail + 1))
            suite_rc=1
            if [ "$STOP_ON_FAIL" -eq 1 ]; then
                break
            fi
            continue
        fi

        if [ "$vpl_staged" != "$cfg" ]; then
            effective_cfg="$vpl_staged"
            log_info "[$id] Using staged config: $effective_cfg"
        fi
    fi
    rm -f "$vpl_policy_file" 2>/dev/null || true

    # Dry-run: print the effective (post-staging) config path and move on.
    # Policy staging runs first so the displayed config reflects what a real
    # Shikra run would actually execute (e.g. Level 4.0 instead of 5.0).
    if [ "$DRY" -eq 1 ]; then
        video_step "$id" "DRY RUN - print command"
        log_info "[dry] [$id] $VIDEO_APP --config \"$effective_cfg\" --loglevel $LOGLEVEL — $pretty"
        printf '%s\n' "$id DRY-RUN $pretty" >> "$LOG_DIR/summary.txt"
        printf '%s\n' "$mode,$id,DRY-RUN,$pretty,0,0,0" >> "$LOG_DIR/results.csv"
        continue
    fi

    pass_runs="0"
    VIDEO_OUTPUT_MISMATCH=0
    fail_runs="0"
    rep="1"
    start_case="$(date +%s 2>/dev/null || printf '%s' 0)"
    logf="$LOG_DIR/${id}.log"

    while [ "$rep" -le "$REPEAT" ]; do
        if [ "$REPEAT" -gt 1 ]; then
            log_info "[$id] repeat $rep/$REPEAT — $pretty"
        fi

        video_step "$id" "Execute app"
        log_info "[$id] CMD: $VIDEO_APP --config \"$effective_cfg\" --loglevel $LOGLEVEL"

        case "$APP_LAUNCH_SLEEP" in
            ''|*[!0-9]* )
                :
                ;;
            0)
                :
                ;;
            *)
                log_info "[$id] pre-launch sleep ${APP_LAUNCH_SLEEP}s"
                sleep "$APP_LAUNCH_SLEEP"
                ;;
        esac

        if video_run_once "$effective_cfg" "$logf" "$TIMEOUT" "$SUCCESS_RE" "$LOGLEVEL"; then
            pass_runs=$((pass_runs + 1))
        else
            rc_val="$(awk -F'=' '/^END-RUN rc=/{print $2}' "$logf" 2>/dev/null | tail -n1 | tr -d ' ')"
            if [ -n "$rc_val" ] 2>/dev/null; then
                case "$rc_val" in
                    139) log_warn "[$id] App exited rc=139 (SIGSEGV)." ;;
                    134) log_warn "[$id] App exited rc=134 (SIGABRT)." ;;
                    137) log_warn "[$id] App exited rc=137 (SIGKILL/OOM?)." ;;
                    *) : ;;
                esac
            fi
            fail_runs=$((fail_runs + 1))
        fi

        # A wrong output is not a flake: stop here so its evidence stays.
        if [ "$VIDEO_OUTPUT_MISMATCH" -eq 1 ]; then
            break
        fi

        if [ "$rep" -lt "$REPEAT" ] && [ "$REPEAT_DELAY" -gt 0 ]; then
            sleep "$REPEAT_DELAY"
        fi

        rep=$((rep + 1))
    done

    end_case="$(date +%s 2>/dev/null || printf '%s' 0)"
    elapsed=$((end_case - start_case))
    if [ "$elapsed" -lt 0 ] 2>/dev/null; then
        elapsed=0
    fi

    final="FAIL"
    case "$REPEAT_POLICY" in
        any)
            if [ "$pass_runs" -ge 1 ]; then
                final="PASS"
            fi
            ;;
        all|*)
            if [ "$fail_runs" -eq 0 ]; then
                final="PASS"
            fi
            ;;
    esac
    if [ "$VIDEO_OUTPUT_MISMATCH" -eq 1 ]; then
        final="FAIL"
    fi

    video_step "$id" "DMESG triage"
    video_scan_dmesg_if_enabled "$DMESG_SCAN" "$LOG_DIR"
    dmesg_rc=$?

    if [ "$dmesg_rc" -eq 0 ]; then
        log_warn "[$id] dmesg reported errors (STRICT=$STRICT)"
        if [ "$STRICT" -eq 1 ]; then
            final="FAIL"
        fi
    fi

    # (2) Retry on final failure (extra attempts outside REPEAT loop, before recording results)
        # No retry after a wrong output.
        if [ "$final" = "FAIL" ] && [ "$RETRY_ON_FAIL" -gt 0 ] 2>/dev/null \
           && [ "$VIDEO_OUTPUT_MISMATCH" -eq 0 ]; then
        r=1
        log_info "[$id] RETRY_ON_FAIL: up to $RETRY_ON_FAIL additional attempt(s)"
        while [ "$r" -le "$RETRY_ON_FAIL" ]; do
            if [ "$REPEAT_DELAY" -gt 0 ] 2>/dev/null; then
                sleep "$REPEAT_DELAY"
            fi

            log_info "[$id] retry attempt $r/$RETRY_ON_FAIL"
            if video_run_once "$effective_cfg" "$logf" "$TIMEOUT" "$SUCCESS_RE" "$LOGLEVEL"; then
                pass_runs=$((pass_runs + 1))
                final="PASS"
                log_pass "[$id] RETRY succeeded — marking PASS"
                break
            else
                rc_val="$(awk -F'=' '/^END-RUN rc=/{print $2}' "$logf" 2>/dev/null | tail -n1 | tr -d ' ')"
                if [ -n "$rc_val" ]; then
                    case "$rc_val" in
                        139) log_warn "[$id] Retry exited rc=139 (SIGSEGV)." ;;
                        134) log_warn "[$id] Retry exited rc=134 (SIGABORT)." ;;
                        137) log_warn "[$id] Retry exited rc=137 (SIGKILL/OOM?)." ;;
                        *) : ;;
                    esac
                fi
                if [ "$VIDEO_OUTPUT_MISMATCH" -eq 1 ]; then
                    break
                fi
            fi
            r=$((r + 1))
        done
    fi

    {
        printf 'RESULT id=%s mode=%s pretty="%s" final=%s pass_runs=%s fail_runs=%s elapsed=%s\n' \
            "$id" "$mode" "$pretty" "$final" "$pass_runs" "$fail_runs" "$elapsed"
    } >> "$logf" 2>&1

    video_junit_append_case "$JUNIT_TMP" "Video.$mode" "$pretty" "$elapsed" "$final" "$logf"

    case "$final" in
        PASS)
            log_pass "[$id] PASS ($pass_runs/$REPEAT ok) — $pretty"
            ;;
        FAIL)
            log_fail "[$id] FAIL (pass=$pass_runs fail=$fail_runs) — $pretty"
            ;;
        SKIP)
            log_skip "[$id] SKIP — $pretty"
            ;;
    esac

    printf '%s\n' "$id $final $pretty" >> "$LOG_DIR/summary.txt"
    printf '%s\n' "$mode,$id,$final,$pretty,$elapsed,$pass_runs,$fail_runs" >> "$LOG_DIR/results.csv"

    if [ "$final" = "PASS" ]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        suite_rc=1

        if [ "$STOP_ON_FAIL" -eq 1 ]; then
            break
        fi
    fi

    case "$POST_TEST_SLEEP" in
        ''|*[!0-9]* )
            :
            ;;
        0) : ;;
        *) log_info "Post-test sleep ${POST_TEST_SLEEP}s"; sleep "$POST_TEST_SLEEP" ;;
    esac

    if [ "$MAX" -gt 0 ] && [ "$total" -ge "$MAX" ]; then
        log_info "Reached MAX=$MAX tests; stopping"
        break
    fi
done < "$CFG_LIST"

log_info "Summary: total=$total pass=$pass fail=$fail skip=$skip"

# --- End-of-run detailed per-test results ---
if [ -s "$LOG_DIR/summary.txt" ]; then
    log_info "----------------------------------------------------------------------"
    log_info "Per-test results (id result):"
    while IFS= read -r line; do
        id_field=$(printf '%s\n' "$line" | awk '{print $1}')
        res_field=$(printf '%s\n' "$line" | awk '{print $2}')
        if [ -n "$id_field" ] && [ -n "$res_field" ]; then
            log_info "$id_field $res_field"
        fi
    done < "$LOG_DIR/summary.txt"
fi

# --- Aggregate breakdown by mode/codec ---
if [ -s "$LOG_DIR/results.csv" ]; then
    log_info "----------------------------------------------------------------------"
    log_info "Mode/codec breakdown (total/pass/fail/skip):"
    awk -F',' 'NR>1 {
        id=$2; res=$3;
        split(id,a,"-"); mode=a[1]; codec=a[2];
        key=mode "-" codec;
        total[key]++
        if (res=="PASS") pass[key]++
        else if (res=="FAIL") fail[key]++
        else if (res=="SKIP") skip[key]++
    }
    END {
        for (k in total) {
            printf " %s: total=%d pass=%d fail=%d skip=%d\n", k, total[k], pass[k]+0, fail[k]+0, skip[k]+0
        }
    }' "$LOG_DIR/results.csv" | while IFS= read -r ln; do
        if [ -n "$ln" ]; then
            log_info "$ln"
        fi
    done
fi

# --- JUnit finalize ---
if [ -n "$JUNIT_OUT" ]; then
    tests=$((pass + fail + skip))
    failures="$fail"
    skipped="$skip"

    {
        printf '<testsuite name="%s" tests="%s" failures="%s" skipped="%s">\n' "$TESTNAME" "$tests" "$failures" "$skipped"
        cat "$JUNIT_TMP"
        printf '</testsuite>\n'
    } > "$JUNIT_OUT"

    log_info "Wrote JUnit: $JUNIT_OUT"
fi

# Overall suite result (single-stack path):
# If ALL testcases were skipped (pass=0, fail=0, skip>0) => overall SKIP.
# Otherwise: suite_rc==0 -> PASS, else FAIL.
if [ "$pass" -eq 0 ] && [ "$fail" -eq 0 ] && [ "$skip" -gt 0 ]; then
    log_skip "$TESTNAME: SKIP (all $skip test(s) skipped)"
    printf '%s\n' "$RESULT_ID SKIP" >"$RES_FILE"
    exit 0
fi

if [ "$suite_rc" -eq 0 ] 2>/dev/null; then
    log_pass "$TESTNAME: PASS"
    printf '%s\n' "$RESULT_ID PASS" >"$RES_FILE"
    exit 0
else
    log_fail "$TESTNAME: FAIL"
    printf '%s\n' "$RESULT_ID FAIL" >"$RES_FILE"
    exit 1
fi
