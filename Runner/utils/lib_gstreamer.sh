#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Runner/utils/lib_gstreamer.sh
#
# GStreamer helpers.
#
# Contract:
# - run.sh sources functestlib.sh, and other required lib_* (optional), then this file.
# - run.sh decides PASS/FAIL/SKIP and writes .res (and always exits 0).
#
# POSIX only.

GSTBIN="${GSTBIN:-gst-launch-1.0}"
GSTINSPECT="${GSTINSPECT:-gst-inspect-1.0}"
GSTDISCOVER="${GSTDISCOVER:-gst-discoverer-1.0}"
GSTLAUNCHFLAGS="${GSTLAUNCHFLAGS:--e -v -m}"

# Time bounds for anything that touches the hardware codecs.
# GST_PROBE_TIMEOUT bounds introspection (gst-inspect-1.0, gst-discoverer-1.0);
# GST_KILL_GRACE is how long a process gets to react to the first signal before
# it is SIGKILLed.
#
# The probe bound is deliberately generous: gst-inspect-1.0 legitimately takes
# tens of seconds when it builds a cold plugin registry, or when a codec driver
# retries a failing firmware load before giving up (~17s observed on
# x1e80100). It only has to be short enough that a run against wedged hardware
# still fits in the CI budget, which has_element's cache below takes care of.
GST_PROBE_TIMEOUT="${GST_PROBE_TIMEOUT:-60}"
GST_KILL_GRACE="${GST_KILL_GRACE:-10}"

# Canonical gstreamer_run_bounded return codes, normalised across timeout(1)
# implementations (GNU coreutils and BusyBox report differently).
GST_RC_TIMEDOUT=124   # the command was stopped by the time bound
GST_RC_NO_TIMEOUT=125 # no usable timeout(1); the command was NOT run

# Element-probe outcomes returned by has_element(). Every non-zero value still
# means "not usable", so boolean callers keep working, but the value says WHY:
# a genuinely absent element is a legitimate SKIP, whereas a probe that had to
# be stopped, or could not be bounded at all, points at broken hardware or a
# broken environment and must not be reported as "not applicable".
GST_ELEM_OK=0
GST_ELEM_MISSING=1
GST_ELEM_TIMEOUT=2
GST_ELEM_NO_TIMEOUT=3
GST_ELEM_HW_FAULT=4

# Kernel signatures of a video codec driver that failed to come up. A driver
# that does not come up never registers its V4L2 element, so gst-inspect reports
# the element as simply absent - indistinguishable from a platform that
# genuinely has no such codec. Only the kernel log separates the two, and only
# the first is a failure. Kept deliberately narrow: hard faults that leave the
# codec unusable, not transient session errors the driver recovers from.
#
# Two distinct shapes have to be covered, because they fail at different stages:
#   - the driver binds, then cannot load or start its firmware
#     ("firmware download failed", "core init failed", "initializing firmware")
#   - the driver never binds at all ("probe with driver qcom-iris failed with
#     error -5"), so it never reaches the point of mentioning firmware
# The second shape prints no firmware wording whatsoever, so matching only the
# first silently reports a dead codec as an unsupported one.
GST_CODEC_FAULT_RE="${GST_CODEC_FAULT_RE:-(qcom-iris|qcom-venus|venus_core|video-codec).*(firmware download failed|core init failed|initializing firmware|probe with driver [^ ]+ failed|probe of [^ ]+ failed)}"

# Where has_element() remembers probe outcomes. This has to be a file, not a
# shell variable: the callers resolve elements inside command substitution
# (encoder=$(gstreamer_v4l2_encoder_for_codec ...)), which runs in a subshell,
# so any variable the probe set would be discarded on return and every
# resolution would pay the full GST_PROBE_TIMEOUT again. $$ is the invoking
# shell's PID and is stable across subshells, so one run shares one directory.
# Deliberately not read from the environment. gstreamer_reset_element_cache()
# deletes from this directory and runs from the suite's EXIT trap, so the path
# it clears has to be one this process derived, not one a caller can point
# elsewhere. Callers that want a different location get a different TMPDIR.
GST_ELEM_CACHE_DIR="${TMPDIR:-/tmp}/gst-elem-cache-$$"

# Where the codec-fault evidence is kept, and what scan_dmesg_errors() is asked
# to look at when producing it. The module pattern has to tolerate the driver
# name and the device node sharing one field ("qcom-iris aa00000.video-codec:"),
# which is why each alternative reaches up to the colon.
#
# Declared after GST_ELEM_CACHE_DIR because the default derives from it: read
# any earlier it would expand to the empty string, putting the snapshot at
# /dmesg_snapshot.log and quietly disabling fault classification.
#
# Defaults to the probe cache dir so the library is usable on its own; the suite
# points GST_CODEC_DMESG_DIR at its own dmesg directory so the snapshot and the
# filtered error log are kept with the rest of the run's artifacts.
GST_CODEC_DMESG_DIR="${GST_CODEC_DMESG_DIR:-$GST_ELEM_CACHE_DIR}"
GST_CODEC_MODULE_RE="${GST_CODEC_MODULE_RE:-qcom-iris[^:]*|qcom-venus[^:]*|venus_core[^:]*|[^ ]*video-codec}"
GST_CODEC_DMESG_EXCLUDE="${GST_CODEC_DMESG_EXCLUDE:-dummy regulator|supply [^ ]+ not found|using dummy regulator}"

# Optional env overrides (set by run.sh)
# GST_ALSA_PLAYBACK_DEVICE=hw:0,0
# GST_ALSA_CAPTURE_DEVICE=hw:0,1

# -------------------- Shared artifact directory (generic) --------------------
# gstreamer_shared_artifact_dir <env_var_name> <shared_subdir> <local_subdir> <script_dir> <outdir>
# Generic function to get shared artifact directory for any test type.
# Priority:
# 1. Environment variable if explicitly provided (e.g., VIDEO_SHARED_ENCODE_DIR, AUDIO_SHARED_RECORDED_DIR)
# 2. A job-shared path derived from the common LAVA prefix before /tests/
# 3. Fallback to <outdir>/<local_subdir> for local/manual runs
#
# Parameters:
#   env_var_name: Name of environment variable to check (e.g., "VIDEO_SHARED_ENCODE_DIR")
#   shared_subdir: Subdirectory name for shared path (e.g., "video-encode-decode", "audio-record-playback")
#   local_subdir: Subdirectory name for local fallback (e.g., "encoded", "recorded")
#   script_dir: Script directory path
#   outdir: Output directory path
#
# Example usage:
#   gstreamer_shared_artifact_dir "VIDEO_SHARED_ENCODE_DIR" "video-encode-decode" "encoded" "$SCRIPT_DIR" "$OUTDIR"
#   gstreamer_shared_artifact_dir "AUDIO_SHARED_RECORDED_DIR" "audio-record-playback" "recorded" "$SCRIPT_DIR" "$OUTDIR"
gstreamer_shared_artifact_dir() {
    env_var_name="$1"
    shared_subdir="$2"
    local_subdir="$3"
    script_dir="$4"
    outdir="$5"

    # Check if environment variable is set (using eval for dynamic variable name)
    env_value=$(eval "printf '%s' \"\${${env_var_name}:-}\"")
    if [ -n "$env_value" ]; then
        printf '%s\n' "$env_value"
        return 0
    fi

    # Check if we're in a LAVA test structure (contains /tests/)
    case "$script_dir" in
        */tests/*)
            printf '%s/shared/%s\n' "${script_dir%%/tests/*}" "$shared_subdir"
            ;;
        *)
            printf '%s/%s\n' "$outdir" "$local_subdir"
            ;;
    esac
}

# -------------------- Shared encoded-artifact directory (video) --------------------
# gstreamer_shared_encoded_dir <script_dir> <outdir>
# Prints a directory path to use for encoded video artifacts.
# This is a wrapper around gstreamer_shared_artifact_dir for backward compatibility.
# Priority:
# 1. VIDEO_SHARED_ENCODE_DIR if explicitly provided
# 2. A job-shared path derived from the common LAVA prefix before /tests/
# 3. Fallback to <outdir>/encoded for local/manual runs
gstreamer_shared_encoded_dir() {
    script_dir="$1"
    outdir="$2"

    gstreamer_shared_artifact_dir "VIDEO_SHARED_ENCODE_DIR" "video-encode-decode" "encoded" "$script_dir" "$outdir"
}

# -------------------- Shared recorded-artifact directory (audio) --------------------
# gstreamer_shared_recorded_dir <script_dir> <outdir>
# Prints a directory path to use for recorded audio artifacts.
# Priority:
# 1. AUDIO_SHARED_RECORDED_DIR if explicitly provided
# 2. A job-shared path derived from the common LAVA prefix before /tests/
# 3. Fallback to <outdir>/recorded for local/manual runs
gstreamer_shared_recorded_dir() {
    script_dir="$1"
    outdir="$2"

    gstreamer_shared_artifact_dir "AUDIO_SHARED_RECORDED_DIR" "audio-record-playback" "recorded" "$script_dir" "$outdir"
}
# -------------------- Bounded command execution --------------------
# gstreamer_signum <name|number>
# Maps a signal name to its number. timeout(1) implementations differ in which
# signal names they accept, but every one of them accepts a number.
gstreamer_signum() {
  case "$1" in
    INT|SIGINT|2)    printf '%s\n' 2 ;;
    KILL|SIGKILL|9)  printf '%s\n' 9 ;;
    TERM|SIGTERM|15) printf '%s\n' 15 ;;
    *)               printf '%s\n' 15 ;;
  esac
}

# gstreamer_timeout_supported
# True when timeout(1) exists and understands the options this library needs.
#
# Only the short options -s and -k are used: GNU coreutils accepts both short
# and long forms, BusyBox (as shipped in most Yocto images) accepts only the
# short ones and fails outright on --signal=/--kill-after=.
#
# -k is required, not a nicety. Without the SIGKILL escalation a process that
# ignores the first signal is never stopped, which is exactly the hang this
# library exists to bound, so a timeout(1) lacking -k counts as unusable.
gstreamer_timeout_supported() {
  if [ -z "${GST_TIMEOUT_OK:-}" ]; then
    if command -v timeout >/dev/null 2>&1 && timeout -s 15 -k 1 1 true >/dev/null 2>&1; then
      GST_TIMEOUT_OK=1
    else
      GST_TIMEOUT_OK=0
    fi
  fi
  [ "$GST_TIMEOUT_OK" = "1" ]
}

# gstreamer_run_bounded <secs> <signal> <cmd> [args...]
# Runs <cmd> under timeout(1), escalating to SIGKILL after GST_KILL_GRACE
# seconds if it does not react to <signal>.
#
# A process blocked in a V4L2 ioctl on a wedged hardware codec never reacts to
# the first signal. Without the escalation timeout(1) then waits for it forever,
# so the caller hangs until the CI harness times out the whole job instead of
# reporting a single failed test case.
#
# Returns the command's own exit status, GST_RC_TIMEDOUT if the bound stopped
# it, or GST_RC_NO_TIMEOUT if there is no usable timeout(1) - in which case the
# command is deliberately NOT run. Falling back to an unbounded run would
# reinstate the very hang this is here to prevent, so callers are expected to
# fail or skip instead.
#
# GST_BOUNDED_RAW_RC keeps the pre-normalisation status for diagnostics.
gstreamer_run_bounded() {
  bounded_secs="$1"
  bounded_sig="$2"
  shift 2

  if ! gstreamer_timeout_supported; then
    log_error "No timeout(1) supporting -s/-k; refusing to run '$1' unbounded"
    GST_BOUNDED_RAW_RC="$GST_RC_NO_TIMEOUT"
    return "$GST_RC_NO_TIMEOUT"
  fi

  bounded_signum=$(gstreamer_signum "$bounded_sig")

  timeout -s "$bounded_signum" -k "$GST_KILL_GRACE" "$bounded_secs" "$@"
  bounded_rc=$?
  GST_BOUNDED_RAW_RC="$bounded_rc"

  # Normalise "the bound stopped it" across implementations:
  #   GNU     reports 124 when its signal ended the command,
  #   BusyBox reports 128+signal for the signal it delivered,
  #   both    report 137 (128+SIGKILL) when the grace period had to escalate.
  bounded_killed=$((128 + bounded_signum))
  if [ "$bounded_rc" = "124" ] || [ "$bounded_rc" = "137" ] ||
     [ "$bounded_rc" = "$bounded_killed" ]; then
    bounded_rc="$GST_RC_TIMEDOUT"
  fi

  return "$bounded_rc"
}

# gstreamer_bounded_timed_out <rc>
# True when gstreamer_run_bounded had to stop the command.
gstreamer_bounded_timed_out() {
  [ "$1" = "$GST_RC_TIMEDOUT" ]
}

# gstreamer_bounded_no_timeout <rc>
# True when gstreamer_run_bounded refused to run the command because this
# system has no usable timeout(1).
gstreamer_bounded_no_timeout() {
  [ "$1" = "$GST_RC_NO_TIMEOUT" ]
}

# -------------------- Element check --------------------
# has_element <element>
# True when the GStreamer element is registered and can be introspected.
#
# gst-inspect-1.0 opens every /dev/video* node while building or validating the
# plugin registry. If a hardware codec has wedged, that open blocks in the
# kernel and gst-inspect never returns. Bound it so a dead codec surfaces as
# "element not available" (SKIP/FAIL) rather than a hung test run.
#
# The answer is cached per element. Callers probe the same element repeatedly
# (run_encode_test asks once itself and once more via
# gstreamer_build_v4l2_encode_pipeline), and against wedged hardware every one
# of those probes would otherwise cost a full GST_PROBE_TIMEOUT. Caching keeps
# the worst case proportional to the number of distinct elements.
#
# Call gstreamer_reset_element_cache after anything that changes which elements
# exist, e.g. a video_ensure_stack hot switch that reloads the codec modules.
#
# Returns GST_ELEM_OK, GST_ELEM_MISSING, GST_ELEM_TIMEOUT or GST_ELEM_NO_TIMEOUT;
# the classification is what gets cached, so a repeat probe keeps the reason.
has_element() {
  elem="$1"
  [ -n "$elem" ] || return 1
  command -v "$GSTINSPECT" >/dev/null 2>&1 || return 1

  # Element names become file names, so reduce them to a safe charset.
  has_element_key=$(printf '%s' "$elem" | tr -c 'A-Za-z0-9_' '_')
  has_element_cf="${GST_ELEM_CACHE_DIR}/${has_element_key}"
  if [ -f "$has_element_cf" ]; then
    has_element_cached=$(cat "$has_element_cf" 2>/dev/null)
    case "$has_element_cached" in
      ''|*[!0-9]*) : ;;   # unreadable or corrupt: fall through and re-probe
      *) return "$has_element_cached" ;;
    esac
  fi

  gstreamer_run_bounded "$GST_PROBE_TIMEOUT" TERM "$GSTINSPECT" "$elem" >/dev/null 2>&1
  has_element_rc=$?

  # Diagnostics go to stderr: has_element runs inside command substitution
  # (gstreamer_v4l2_encoder_for_codec and the pipeline builders capture its
  # caller's stdout), so anything written to stdout here ends up spliced into
  # the element name and, from there, into the pipeline string.
  if gstreamer_bounded_no_timeout "$has_element_rc"; then
    log_error "Cannot probe '$elem' without a usable timeout(1)" >&2
    has_element_rc="$GST_ELEM_NO_TIMEOUT"
  elif gstreamer_bounded_timed_out "$has_element_rc"; then
    log_warn "$GSTINSPECT timed out after ${GST_PROBE_TIMEOUT}s inspecting '$elem' (wedged codec device?)" >&2
    has_element_rc="$GST_ELEM_TIMEOUT"
  elif [ "$has_element_rc" -ne 0 ]; then
    has_element_rc="$GST_ELEM_MISSING"
  fi

  # Best effort: if the cache cannot be written the probe still works, it just
  # is not remembered.
  mkdir -p "$GST_ELEM_CACHE_DIR" 2>/dev/null || true
  printf '%s\n' "$has_element_rc" > "$has_element_cf" 2>/dev/null || true

  return "$has_element_rc"
}

# gstreamer_probe_unhealthy <rc>
# True when an element probe failed for a reason that indicates broken hardware
# or a broken environment rather than a genuinely absent element. Callers should
# report FAIL for these, not SKIP.
gstreamer_probe_unhealthy() {
  [ "$1" = "$GST_ELEM_TIMEOUT" ] ||
  [ "$1" = "$GST_ELEM_NO_TIMEOUT" ] ||
  [ "$1" = "$GST_ELEM_HW_FAULT" ]
}

# gstreamer_probe_reason <rc>
# Human-readable explanation of a probe outcome, for test log messages.
gstreamer_probe_reason() {
  case "$1" in
    "$GST_ELEM_OK")         printf '%s\n' "available" ;;
    "$GST_ELEM_MISSING")    printf '%s\n' "element not registered" ;;
    "$GST_ELEM_TIMEOUT")    printf '%s\n' "probe timed out, codec appears wedged" ;;
    "$GST_ELEM_NO_TIMEOUT") printf '%s\n' "no usable timeout(1), probe refused" ;;
    "$GST_ELEM_HW_FAULT")   printf '%s\n' "codec driver failed to come up (firmware, core init or probe)" ;;
    *)                      printf '%s\n' "unknown probe status $1" ;;
  esac
}

# gstreamer_codec_dmesg_snapshot
# Prints the path of the run's dmesg snapshot, capturing it once and reusing it
# thereafter. This is the single authoritative capture for the run: the codec
# probes classify against it and the suite's end-of-run check reports from the
# error log taken alongside it, so the live ring buffer is read exactly once no
# matter how many elements are probed.
#
# Goes through scan_dmesg_errors() so the snapshot and the filtered error log
# are the suite's standard artifacts rather than a private copy, which keeps the
# evidence for a classification on disk next to the run's other logs. Falls back
# to a plain capture only where that helper is unavailable.
#
# scan_dmesg_errors() logs on stdout, and the codec lookups run inside command
# substitution, so its output is sent to stderr here; letting it reach stdout
# would splice log text into the element name the caller is resolving.
gstreamer_codec_dmesg_snapshot() {
  [ -n "$GST_CODEC_DMESG_DIR" ] || return 1
  snap_file="$GST_CODEC_DMESG_DIR/dmesg_snapshot.log"
  if [ -s "$snap_file" ]; then
    printf '%s\n' "$snap_file"
    return 0
  fi
  command -v dmesg >/dev/null 2>&1 || return 1
  mkdir -p "$GST_CODEC_DMESG_DIR" 2>/dev/null || return 1
  if command -v scan_dmesg_errors >/dev/null 2>&1; then
    scan_dmesg_errors "$GST_CODEC_DMESG_DIR" "$GST_CODEC_MODULE_RE" \
      "$GST_CODEC_DMESG_EXCLUDE" >&2 2>&2 || true
  fi
  if [ ! -s "$snap_file" ]; then
    dmesg > "$snap_file" 2>/dev/null || true
  fi
  [ -s "$snap_file" ] || return 1
  printf '%s\n' "$snap_file"
}

# gstreamer_codec_hw_faulted
# True when the kernel log shows a video codec driver failing to come up,
# either by failing to load its firmware or by failing to probe at all.
# Reads the run's snapshot, so every probe classifies against the same evidence
# and that evidence outlives the run.
gstreamer_codec_hw_faulted() {
  hwf_snap=$(gstreamer_codec_dmesg_snapshot) || return 1
  grep -Eqi "$GST_CODEC_FAULT_RE" "$hwf_snap"
}

# gstreamer_refine_codec_probe <rc>
# Prints <rc>, upgraded from GST_ELEM_MISSING to GST_ELEM_HW_FAULT when the
# kernel log shows the codec driver failed to come up. Used only by the V4L2
# hardware codec lookups: for those an absent element accompanied by a driver
# fault is a broken device, not an unsupported feature, and reporting SKIP
# there hides exactly the failure the test exists to catch.
gstreamer_refine_codec_probe() {
  refine_rc="$1"
  if [ "$refine_rc" = "$GST_ELEM_MISSING" ] && gstreamer_codec_hw_faulted; then
    printf '%s\n' "$GST_ELEM_HW_FAULT"
    return 0
  fi
  printf '%s\n' "$refine_rc"
}

# The codec-wide verdict, kept next to the per-element answers. A wedged codec
# device does not wedge one element: gst-inspect hangs the same way for every
# element the driver would have registered, so probing each one costs a further
# GST_PROBE_TIMEOUT. A run resolving an encoder and two decoders pays it three
# times over, which is how the outer LAVA timeout gets consumed even though each
# probe is individually bounded. Recording the first unusable outcome lets the
# rest of the lookups answer immediately.
#
# Named so it matches the entry shape the cache reset deletes, and so it can
# never collide with a sanitised GStreamer element name.
GST_CODEC_STATE_KEY="_codec_state"

# gstreamer_codec_state
# Prints the recorded codec-wide probe status, or fails if none is recorded.
gstreamer_codec_state() {
  state_f="$GST_ELEM_CACHE_DIR/$GST_CODEC_STATE_KEY"
  [ -f "$state_f" ] || return 1
  state_v=$(cat "$state_f" 2>/dev/null)
  case "$state_v" in
    ''|*[!0-9]*) return 1 ;;
  esac
  printf '%s\n' "$state_v"
}

# gstreamer_mark_codec_state <rc>
# Records a codec-wide probe status. Best effort: if it cannot be written the
# probes still work, they are just not short-circuited.
gstreamer_mark_codec_state() {
  mkdir -p "$GST_ELEM_CACHE_DIR" 2>/dev/null || true
  printf '%s\n' "$1" > "$GST_ELEM_CACHE_DIR/$GST_CODEC_STATE_KEY" 2>/dev/null || true
}

# gstreamer_probe_codec_element <element>
# Resolves one V4L2 hardware codec element. Prints the element name when it is
# usable and nothing otherwise, returning the GST_ELEM_* classification.
#
# Answers from the codec-wide verdict when one is already recorded, so the
# second and later lookups in a run with a wedged codec cost nothing. Only
# outcomes that mean the probe could not complete are recorded that way: a
# missing element is specific to that element and says nothing about the rest.
gstreamer_probe_codec_element() {
  probe_elem="$1"
  if probe_rc=$(gstreamer_codec_state); then
    printf '%s\n' ""
    return "$probe_rc"
  fi
  has_element "$probe_elem"
  probe_rc=$?
  if [ "$probe_rc" -eq 0 ]; then
    printf '%s\n' "$probe_elem"
    return "$GST_ELEM_OK"
  fi
  if [ "$probe_rc" = "$GST_ELEM_TIMEOUT" ] || [ "$probe_rc" = "$GST_ELEM_NO_TIMEOUT" ]; then
    log_warn "Codec probe unusable ($(gstreamer_probe_reason "$probe_rc")); skipping further hardware codec probes this run" >&2
    gstreamer_mark_codec_state "$probe_rc"
  fi
  probe_rc=$(gstreamer_refine_codec_probe "$probe_rc")
  printf '%s\n' ""
  return "$probe_rc"
}

# gstreamer_reset_element_cache
# Drops every cached has_element answer. Use after reloading codec modules or
# otherwise changing which GStreamer elements are registered.
# Clears the probe answers this process cached. Refuses any path other than the
# one derived at load time: the variable is a plain shell variable that a caller
# could reassign, and this runs from the suite's EXIT trap, so a stray value
# must not turn cleanup into a delete of whatever that path names. Entries are
# matched against the shape has_element() writes, so nothing else in a shared
# TMPDIR is a candidate, and rmdir() removes the directory only if it is empty.
gstreamer_reset_element_cache() {
  reset_owned="${TMPDIR:-/tmp}/gst-elem-cache-$$"
  if [ "$GST_ELEM_CACHE_DIR" != "$reset_owned" ]; then
    log_warn "Refusing to clear '$GST_ELEM_CACHE_DIR': not this process's cache" >&2
    return 1
  fi
  [ -d "$GST_ELEM_CACHE_DIR" ] || return 0
  for reset_f in "$GST_ELEM_CACHE_DIR"/*; do
    [ -f "$reset_f" ] || continue
    case "${reset_f##*/}" in
      *[!A-Za-z0-9_]*) continue ;;
    esac
    rm -f "$reset_f" 2>/dev/null || true
  done
  rmdir "$GST_ELEM_CACHE_DIR" 2>/dev/null || true
  return 0
}

# -------------------- Pretty printing (multi-line) --------------------
gstreamer_pretty_pipeline() {
  pipe="$1"
  printf '%s\n' "$pipe" | sed 's/[[:space:]]\+![[:space:]]\+/ ! \\\n /g'
}

gstreamer_print_cmd_multiline() {
  pipe="$1"
  log_info "Final gst-launch command:"
  printf '%s \\\n' "$GSTBIN"
  printf ' %s \\\n' "$GSTLAUNCHFLAGS"
  gstreamer_pretty_pipeline "$pipe"
}

# -------------------- ALSA hw discovery (FIXED) --------------------
gstreamer_alsa_pick_playback_hw() {
  if [ -n "${GST_ALSA_PLAYBACK_DEVICE:-}" ]; then
    printf '%s\n' "$GST_ALSA_PLAYBACK_DEVICE"
    return 0
  fi

  # Prefer audio_common if present
  if command -v alsa_pick_playback >/dev/null 2>&1; then
    v="$(alsa_pick_playback 2>/dev/null || true)"
    [ -n "$v" ] && { printf '%s\n' "$v"; return 0; }
  fi

  command -v aplay >/dev/null 2>&1 || { printf '%s\n' "default"; return 0; }

  line="$(aplay -l 2>/dev/null \
    | sed -n 's/^card \([0-9][0-9]*\):.*device \([0-9][0-9]*\):.*/\1 \2/p' \
    | head -n1)"

  if [ -n "$line" ]; then
    card="$(printf '%s\n' "$line" | awk '{print $1}')"
    dev="$(printf '%s\n' "$line" | awk '{print $2}')"
    case "$card:$dev" in
      (*[!0-9]*:*|*:*[!0-9]*) : ;;
      (*) printf 'hw:%s,%s\n' "$card" "$dev"; return 0 ;;
    esac
  fi

  printf '%s\n' "default"
  return 0
}

gstreamer_alsa_pick_capture_hw() {
  if [ -n "${GST_ALSA_CAPTURE_DEVICE:-}" ]; then
    printf '%s\n' "$GST_ALSA_CAPTURE_DEVICE"
    return 0
  fi

  # Prefer audio_common's alsa_pick_capture if present
  if command -v alsa_pick_capture >/dev/null 2>&1; then
    v="$(alsa_pick_capture 2>/dev/null || true)"
    [ -n "$v" ] && { printf '%s\n' "$v"; return 0; }
  fi

  command -v arecord >/dev/null 2>&1 || { printf '%s\n' "default"; return 0; }

  line="$(arecord -l 2>/dev/null \
    | sed -n 's/^card \([0-9][0-9]*\):.*device \([0-9][0-9]*\):.*/\1 \2/p' \
    | head -n1)"

  if [ -n "$line" ]; then
    card="$(printf '%s\n' "$line" | awk '{print $1}')"
    dev="$(printf '%s\n' "$line" | awk '{print $2}')"
    case "$card:$dev" in
      (*[!0-9]*:*|*:*[!0-9]*) : ;;
      (*) printf 'hw:%s,%s\n' "$card" "$dev"; return 0 ;;
    esac
  fi

  printf '%s\n' "default"
  return 0
}

# -------------------- PipeWire/Pulse default sink selection --------------------
# gstreamer_select_default_sink <backend> <sinkSel> <useNullSink>
gstreamer_select_default_sink() {
  backend="$1"
  sinkSel="$2"
  useNullSink="$3"

  case "$backend" in
    pipewire)
      if [ "$useNullSink" = "1" ] && command -v pw_default_null >/dev/null 2>&1; then
        sid="$(pw_default_null 2>/dev/null || true)"
        if [ -n "$sid" ] && command -v pw_set_default_sink >/dev/null 2>&1; then
          pw_set_default_sink "$sid" >/dev/null 2>&1 || true
          log_info "PipeWire: set default sink to null/dummy id=$sid"
          return 0
        fi
      fi

      if [ -n "$sinkSel" ] && command -v wpctl >/dev/null 2>&1; then
        case "$sinkSel" in
          *[!0-9]*)
            blk="$(wpctl status 2>/dev/null | sed -n '/Sinks:/,/Sources:/p')"
            sid="$(printf '%s\n' "$blk" | grep -i "$sinkSel" | sed -n 's/^[^0-9]*\([0-9][0-9]*\)\..*/\1/p' | head -n1)"
            ;;
          *)
            sid="$sinkSel"
            ;;
        esac
        if [ -n "${sid:-}" ] && command -v pw_set_default_sink >/dev/null 2>&1; then
          pw_set_default_sink "$sid" >/dev/null 2>&1 || true
          log_info "PipeWire: set default sink id=$sid (from --sink '$sinkSel')"
          return 0
        fi
      fi
      return 0
      ;;

    pulseaudio)
      if [ "$useNullSink" = "1" ] && command -v pa_default_null >/dev/null 2>&1; then
        sname="$(pa_default_null 2>/dev/null || true)"
        if [ -n "$sname" ] && command -v pa_set_default_sink >/dev/null 2>&1; then
          pa_set_default_sink "$sname" >/dev/null 2>&1 || true
          log_info "PulseAudio: set default sink to null/dummy '$sname'"
          return 0
        fi
      fi

      if [ -n "$sinkSel" ] && command -v pa_sink_name >/dev/null 2>&1 && command -v pa_set_default_sink >/dev/null 2>&1; then
        sname="$(pa_sink_name "$sinkSel" 2>/dev/null || true)"
        if [ -n "$sname" ]; then
          pa_set_default_sink "$sname" >/dev/null 2>&1 || true
          log_info "PulseAudio: set default sink '$sname' (from --sink '$sinkSel')"
          return 0
        fi
      fi
      return 0
      ;;

    alsa)
      return 0
      ;;

    *)
      return 1
      ;;
  esac
}

# -------------------- Sink element picker (backend-aware) --------------------
# Prints sink element string or empty (meaning: no usable sink).
gstreamer_pick_sink_element() {
  backend="$1"
  alsadev="$2"
  [ -n "$alsadev" ] || alsadev="default"

  case "$backend" in
    pipewire)
      if has_element pipewiresink; then
        printf '%s\n' "pipewiresink"
        return 0
      fi
      if has_element pulsesink; then
        printf '%s\n' "pulsesink"
        return 0
      fi
      if has_element alsasink; then
        printf '%s\n' "alsasink device=$alsadev"
        return 0
      fi
      ;;
    pulseaudio)
      if has_element pulsesink; then
        printf '%s\n' "pulsesink"
        return 0
      fi
      ;;
    alsa)
      if has_element alsasink; then
        printf '%s\n' "alsasink device=$alsadev"
        return 0
      fi
      ;;
  esac

  printf '%s\n' ""
  return 0
}

# -------------------- Decoder chain pickers --------------------
gstreamer_pick_aac_decode_chain() {
  if has_element aacparse && has_element avdec_aac; then
    printf '%s\n' "aacparse ! avdec_aac"
    return 0
  fi
  if has_element aacparse && has_element faad; then
    printf '%s\n' "aacparse ! faad"
    return 0
  fi
  printf '%s\n' "decodebin"
  return 0
}

gstreamer_pick_mp3_decode_chain() {
  if has_element mpegaudioparse && has_element mpg123audiodec; then
    printf '%s\n' "mpegaudioparse ! mpg123audiodec"
    return 0
  fi
  if has_element mpegaudioparse && has_element mad; then
    printf '%s\n' "mpegaudioparse ! mad"
    return 0
  fi
  printf '%s\n' "decodebin"
  return 0
}

gstreamer_pick_flac_decode_chain() {
  if has_element flacparse && has_element flacdec; then
    printf '%s\n' "flacparse ! flacdec"
    return 0
  fi
  printf '%s\n' "decodebin"
  return 0
}

gstreamer_pick_wav_decode_chain() {
  if has_element wavparse; then
    printf '%s\n' "wavparse"
    return 0
  fi
  printf '%s\n' "decodebin"
  return 0
}

gstreamer_pick_decode_chain() {
  format="$1"
  case "$format" in
    aac) gstreamer_pick_aac_decode_chain ;;
    flac) gstreamer_pick_flac_decode_chain ;;
    mp3) gstreamer_pick_mp3_decode_chain ;;
    wav) gstreamer_pick_wav_decode_chain ;;
    *) printf '%s\n' "decodebin" ;;
  esac
}

# -------------------- Device-provided assets provisioning (reusable) --------------------
# gstreamer_assets_provision <assetsPath> <clipsDir> <scriptDir>
# Prints final clipsDir (or empty if none)
gstreamer_assets_provision() {
  assetsPath="$1"
  clipsDir="$2"
  scriptDir="$3"

  [ -n "$assetsPath" ] || { printf '%s\n' "${clipsDir:-}"; return 0; }

  if [ -d "$assetsPath" ]; then
    printf '%s\n' "$assetsPath"
    return 0
  fi

  if [ ! -f "$assetsPath" ]; then
    log_warn "Invalid assets path: $assetsPath"
    printf '%s\n' "${clipsDir:-}"
    return 0
  fi

  if [ -z "$clipsDir" ]; then
    clipsDir="${scriptDir:-.}/AudioClips"
  fi

  mkdir -p "$clipsDir" >/dev/null 2>&1 || true
  log_info "Extracting assets into clipsDir=$clipsDir"

  tar -xzf "$assetsPath" -C "$clipsDir" >/dev/null 2>&1 \
    || tar -xJf "$assetsPath" -C "$clipsDir" >/dev/null 2>&1 \
    || tar -xf "$assetsPath" -C "$clipsDir" >/dev/null 2>&1 \
    || log_warn "Failed to extract assets: $assetsPath"

  printf '%s\n' "$clipsDir"
  return 0
}

# -------------------- Clip metadata + caps inference (reusable) --------------------
# gstreamer_log_clip_metadata <clip> <metaLog>
gstreamer_log_clip_metadata() {
  clip="$1"
  metaLog="$2"

  [ -n "$clip" ] || return 1
  [ -n "$metaLog" ] || return 1
  command -v "$GSTDISCOVER" >/dev/null 2>&1 || return 1
  [ -f "$clip" ] || return 1

  : >"$metaLog" 2>/dev/null || true

  gstreamer_run_bounded "$GST_PROBE_TIMEOUT" TERM "$GSTDISCOVER" "$clip" >"$metaLog" 2>&1
  clipmeta_rc=$?
  if gstreamer_bounded_no_timeout "$clipmeta_rc"; then
    log_warn "Skipping $GSTDISCOVER: no timeout(1) supporting -s/-k"
    return 1
  fi
  if gstreamer_bounded_timed_out "$clipmeta_rc"; then
    log_warn "$GSTDISCOVER timed out after ${GST_PROBE_TIMEOUT}s on '$clip'"
  fi

  log_info "Clip metadata ($GSTDISCOVER):"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    log_info "$line"
  done <"$metaLog"

  return 0
}

# gstreamer_infer_audio_params_from_meta <metaLog>
# Prints: "<rate> <channels>" (either can be empty)
gstreamer_infer_audio_params_from_meta() {
  metaLog="$1"
  [ -f "$metaLog" ] || { printf '%s\n' " "; return 0; }

  rate=""
  ch=""

  # Prefer explicit keys first (avoids matching "Bitrate")
  rate="$(grep -i -m1 -E '^[[:space:]]*Sample[[:space:]]+rate[[:space:]]*[:=][[:space:]]*[0-9]+' "$metaLog" 2>/dev/null \
    | sed -n 's/.*[:=][[:space:]]*\([0-9][0-9]*\).*/\1/p')"

  ch="$(grep -i -m1 -E '^[[:space:]]*Channels[[:space:]]*[:=][[:space:]]*[0-9]+' "$metaLog" 2>/dev/null \
    | sed -n 's/.*[:=][[:space:]]*\([0-9][0-9]*\).*/\1/p')"

  # Fallback: audio/x-raw caps line
  if [ -z "$rate" ] || [ -z "$ch" ]; then
    capsLine="$(grep -m1 -E 'audio/x-raw' "$metaLog" 2>/dev/null || true)"
    if [ -z "$rate" ] && [ -n "$capsLine" ]; then
      rate="$(printf '%s' "$capsLine" | sed -n 's/.*rate[^0-9]*\([0-9][0-9]*\).*/\1/p')"
    fi
    if [ -z "$ch" ] && [ -n "$capsLine" ]; then
      ch="$(printf '%s' "$capsLine" | sed -n 's/.*channels[^0-9]*\([0-9][0-9]*\).*/\1/p')"
    fi
  fi

  printf '%s %s\n' "${rate:-}" "${ch:-}"
  return 0
}

# gstreamer_build_capsfilter_string <rate> <channels>
# Prints "audio/x-raw[,rate=...][,channels=...]" or "" if neither set.
gstreamer_build_capsfilter_string() {
  rate="$1"
  channels="$2"

  if [ -n "$rate" ]; then
    case "$rate" in *[!0-9]* ) rate="";; esac
  fi
  if [ -n "$channels" ]; then
    case "$channels" in *[!0-9]* ) channels="";; esac
  fi

  if [ -z "$rate" ] && [ -z "$channels" ]; then
    printf '%s\n' ""
    return 0
  fi

  caps="audio/x-raw"
  if [ -n "$rate" ]; then
    caps="${caps},rate=${rate}"
  fi
  if [ -n "$channels" ]; then
    caps="${caps},channels=${channels}"
  fi

  printf '%s\n' "$caps"
  return 0
}

# -------------------- Evidence (central wrapper) --------------------
gstreamer_backend_evidence() {
  backend="$1"

  case "$backend" in
    pipewire)
      command -v audio_evidence_pw_streaming >/dev/null 2>&1 && {
        v="$(audio_evidence_pw_streaming 2>/dev/null || echo 0)"
        [ "$v" -eq 1 ] 2>/dev/null && { echo 1; return; }
      }
      ;;
    pulseaudio)
      command -v audio_evidence_pa_streaming >/dev/null 2>&1 && {
        v="$(audio_evidence_pa_streaming 2>/dev/null || echo 0)"
        [ "$v" -eq 1 ] 2>/dev/null && { echo 1; return; }
      }
      ;;
    alsa)
      command -v audio_evidence_alsa_running_any >/dev/null 2>&1 && {
        v="$(audio_evidence_alsa_running_any 2>/dev/null || echo 0)"
        [ "$v" -eq 1 ] 2>/dev/null && { echo 1; return; }
      }
      ;;
  esac

  command -v audio_evidence_asoc_path_on >/dev/null 2>&1 && {
    audio_evidence_asoc_path_on
    return
  }

  echo 0
}

gstreamer_backend_evidence_sampled() {
  backend="$1"
  tries="${2:-3}"

  case "$tries" in ''|*[!0-9]*) tries=3 ;; esac

  i=0
  while [ "$i" -lt "$tries" ] 2>/dev/null; do
    v="$(gstreamer_backend_evidence "$backend")"
    [ "$v" -eq 1 ] 2>/dev/null && { echo 1; return; }
    sleep 1
    i=$((i + 1))
  done

  echo 0
}

# -------------------- Single runner: gst-launch with timeout --------------------
# gstreamer_playback_rendered <debug-log> <sink-name>
# Print 1 only when this pipeline's named sink reports rendered buffers, else 0.
# The caller enables basesink:5 and truncates the log before each invocation.
# Combine this evidence with the command status, rendering alone is not PASS.
gstreamer_playback_rendered() {
  if [ ! -r "$1" ]; then
    printf '0\n'
    return
  fi
  LC_ALL=C awk -v sink="<$2>" '
    index($0, sink) && /basesink/ && /rendered: [0-9]+, dropped:/ {
      count = $0
      sub(/^.*rendered: /, "", count)
      sub(/,.*/, "", count)
      if (count + 0 > 0) seen = 1
    }
    END { print seen + 0 }
  ' "$1"
}

# gstreamer_run_gstlaunch_timeout <secs> <pipelineString>
# Returns gst-launch rc.
#
# Sends SIGINT (not SIGTERM) to trigger proper EOS handling via -e flag.
# This ensures pipelines with muxers (mp4mux, etc.) can finalize output files.
# Enforces SIGINT grace period (GST_KILL_GRACE) followed by SIGKILL to prevent wedged V4L2 ioctls.
# REJECTS unbounded fallback when timeout command is unavailable.
#
# Uses gstreamer_run_bounded() for portable timeout handling across GNU coreutils
# and BusyBox implementations.
gstreamer_run_gstlaunch_timeout() {
  secs="$1"
  pipe="$2"

  # A non-numeric or non-positive bound is treated as invalid input and
  # replaced with the default. There is deliberately no unbounded path here.
  case "$secs" in ''|*[!0-9]*) secs=10 ;; esac
  [ "$secs" -gt 0 ] 2>/dev/null || secs=10

  command -v "$GSTBIN" >/dev/null 2>&1 || return 127

  gstreamer_print_cmd_multiline "$pipe"

  # Use gstreamer_run_bounded for portable timeout handling
  # Send SIGINT to trigger EOS via -e flag, with GST_KILL_GRACE period before SIGKILL
  # This prevents wedged V4L2 ioctls from consuming entire LAVA action timeout
  # shellcheck disable=SC2086
  gstreamer_run_bounded "$secs" INT "$GSTBIN" $GSTLAUNCHFLAGS $pipe
  gst_rc=$?

  # Check if timeout was unavailable
  if gstreamer_bounded_no_timeout "$gst_rc"; then
    log_fail "timeout command required but not available - cannot enforce bounded execution"
    return 1
  fi

  # Log raw exit status for diagnostics (especially SIGKILL escalation)
  if [ "${GST_BOUNDED_RAW_RC:-}" != "$gst_rc" ]; then
    log_info "gst-launch raw exit status: ${GST_BOUNDED_RAW_RC:-unknown} (normalized: $gst_rc)"
  fi

  return "$gst_rc"
}

# -------------------- Audio Record/Playback pipeline builders --------------------
# gstreamer_build_audio_record_pipeline <source_type> <format> <output_file> [num_buffers]
# Builds audio recording pipeline with specified source
# Parameters:
#   source_type: "audiotestsrc" or "pulsesrc"
#   format: "wav" or "flac"
#   output_file: path to output file
#   num_buffers: (optional) number of buffers for audiotestsrc (ignored for pulsesrc)
# Prints: pipeline string or empty if format/source not supported
gstreamer_build_audio_record_pipeline() {
  source_type="$1"
  fmt="$2"
  output_file="$3"
  num_buffers="${4:-}"

  # Build source element
  case "$source_type" in
    audiotestsrc)
      # num_buffers is required for audiotestsrc
      if [ -z "$num_buffers" ]; then
        printf '%s\n' ""
        return 1
      fi
      source_elem="audiotestsrc wave=sine freq=440 volume=1.0 num-buffers=${num_buffers}"
      ;;
    pulsesrc)
      # pulsesrc doesn't use num_buffers (continuous capture until timeout)
      source_elem="pulsesrc volume=10"
      ;;
    *)
      printf '%s\n' ""
      return 1
      ;;
  esac

  # Build encoder element
  case "$fmt" in
    wav)
      encoder_elem="wavenc"
      ;;
    flac)
      encoder_elem="flacenc"
      ;;
    *)
      printf '%s\n' ""
      return 1
      ;;
  esac

  # Construct complete pipeline
  printf '%s\n' "${source_elem} ! audioconvert ! audioresample ! ${encoder_elem} ! filesink location=${output_file}"
  return 0
}


# -------------------- Playback pipeline builder (backend-aware) --------------------
# gstreamer_build_playback_pipeline <backend> <format> <file> <capsStrOrEmpty> <alsadev>
gstreamer_build_playback_pipeline() {
  backend="$1"
  format="$2"
  file="$3"
  capsStr="$4"
  alsadev="$5"

  [ -n "$alsadev" ] || alsadev="default"

  dec="$(gstreamer_pick_decode_chain "$format")"
  sinkElem="$(gstreamer_pick_sink_element "$backend" "$alsadev")"
  if [ -z "$sinkElem" ]; then
    printf '%s\n' ""
    return 0
  fi

  if [ -n "$capsStr" ]; then
    printf '%s\n' "filesrc location=${file} ! ${dec} ! audioconvert ! audioresample ! ${capsStr} ! ${sinkElem}"
    return 0
  fi

  printf '%s\n' "filesrc location=${file} ! ${dec} ! audioconvert ! audioresample ! ${sinkElem}"
  return 0
}


# gstreamer_build_audio_playback_pipeline <format> <input_file>
# Builds audio playback pipeline using pulsesink
# Supports: wav, flac, ogg, mp3 formats
# Prints: pipeline string or empty if format not supported
gstreamer_build_audio_playback_pipeline() {
  _fmt="$1"
  _input_file="$2"

  case "$_fmt" in
    wav)
      printf '%s\n' "filesrc location=${_input_file} ! wavparse ! audioconvert ! pulsesink volume=10"
      return 0
      ;;
    flac)
      printf '%s\n' "filesrc location=${_input_file} ! flacparse ! flacdec ! audioconvert ! pulsesink volume=10"
      return 0
      ;;
    ogg)
      printf '%s\n' "filesrc location=${_input_file} ! oggdemux ! vorbisdec ! audioconvert ! pulsesink volume=10"
      return 0
      ;;
    mp3)
      printf '%s\n' "filesrc location=${_input_file} ! mpegaudioparse ! mpg123audiodec ! audioconvert ! pulsesink volume=10"
      return 0
      ;;
    *)
      printf '%s\n' ""
      return 1
      ;;
  esac
}

# -------------------- GStreamer error log checker --------------------
# gstreamer_check_errors <logfile>
# Returns: 0 if no critical errors found, 1 if errors found
# Checks for common GStreamer ERROR patterns that indicate failure
# Uses severity-based matching to avoid false positives on benign logs
gstreamer_check_errors() {
  logfile="$1"

  [ -f "$logfile" ] || return 0

  filtered_log="${logfile}.filtered.$$"
  check_log="$logfile"

  # Ignore known benign warnings seen on successful downstream V4L2 decode paths.
  if sed \
    -e '/gst_video_info_dma_drm_to_caps: assertion .*drm_fourcc != DRM_FORMAT_INVALID/d' \
    -e "/gst_structure_remove_field: assertion 'IS_MUTABLE (structure)' failed/d" \
    -e '/WARN.*udmabuf-allocator.*Udmabuf allocator not available.*can'\''t open \/dev\/udmabuf/d' \
    "$logfile" >"$filtered_log" 2>/dev/null; then
    check_log="$filtered_log"
  fi

  # Explicit gst-launch / GStreamer ERROR/FATAL lines.
  if grep -q -E '^ERROR:|^FATAL:|^0:[0-9]+:[0-9]+\.[0-9]+ [0-9]+ [^ ]+ (ERROR|FATAL)' "$check_log" 2>/dev/null; then
    rm -f "$filtered_log" 2>/dev/null || true
    return 1
  fi

  # Segmentation faults and signals
  if grep -q -E 'Caught SIGSEGV|Segmentation fault|SIGABRT|SIGBUS|SIGILL' "$check_log" 2>/dev/null; then
    rm -f "$filtered_log" 2>/dev/null || true
    return 1
  fi

  # Element-reported hard failures.
  if grep -q -E 'ERROR: from element|gst.*ERROR|gst.*FATAL' "$check_log" 2>/dev/null; then
    rm -f "$filtered_log" 2>/dev/null || true
    return 1
  fi

  # Known fatal streaming / negotiation failures.
  if grep -q -E 'Internal data stream error|streaming stopped, reason not-negotiated|not-negotiated' "$check_log" 2>/dev/null; then
    rm -f "$filtered_log" 2>/dev/null || true
    return 1
  fi

  # Pipeline / state transition failures.
  if grep -q -E "pipeline doesn't want to preroll|pipeline doesn't want to play|ERROR.*pipeline|ERROR.*failed to change state|ERROR.*state change failed|failed to change state|state change failed" "$check_log" 2>/dev/null; then
    rm -f "$filtered_log" 2>/dev/null || true
    return 1
  fi

  # Resource / file failures.
  if grep -q -E 'Could not open resource|No such file or directory|Failed to open|failed to open' "$check_log" 2>/dev/null; then
    rm -f "$filtered_log" 2>/dev/null || true
    return 1
  fi

  rm -f "$filtered_log" 2>/dev/null || true
  return 0
}

# -------------------- GStreamer log validation with detailed reporting --------------------
# gstreamer_validate_log <logfile> <testname>
# Returns: 0 if validation passes, 1 if errors found
# Logs detailed error information if errors are detected
gstreamer_validate_log() {
  logfile="$1"
  testname="${2:-test}"

  [ -f "$logfile" ] || {
    log_warn "$testname: Log file not found: $logfile"
    return 1
  }

  if ! gstreamer_check_errors "$logfile"; then
    log_fail "$testname: GStreamer fatal errors detected in log"

    grep -E '^ERROR:|^FATAL:|ERROR: from element|gst.*ERROR|gst.*FATAL|Internal data stream error|streaming stopped, reason not-negotiated|not-negotiated|pipeline doesn'\''t want to preroll|pipeline doesn'\''t want to play|failed to change state|state change failed|Could not open resource|No such file or directory|Failed to open|failed to open' \
      "$logfile" 2>/dev/null | head -n 5 | while IFS= read -r line; do
      [ -n "$line" ] && log_fail " $line"
    done

    if grep -q 'not-negotiated' "$logfile" 2>/dev/null; then
      log_fail " Reason: Format negotiation failed (caps mismatch)"
    fi

    if grep -q -E 'Could not open resource|Failed to open|failed to open' "$logfile" 2>/dev/null; then
      log_fail " Reason: File or device access failed"
    fi

    if grep -q 'No such file or directory' "$logfile" 2>/dev/null; then
      log_fail " Reason: File not found"
    fi

    if grep -q -E 'Caught SIGSEGV|Segmentation fault' "$logfile" 2>/dev/null; then
      log_fail " Reason: Segmentation fault (SIGSEGV) - critical crash"
    fi

    if grep -q -E 'SIGABRT|SIGBUS|SIGILL' "$logfile" 2>/dev/null; then
      log_fail " Reason: Fatal signal caught - process crashed"
    fi

    return 1
  fi

  filtered_log="${logfile}.filtered.$$"
  check_log="$logfile"

  # Ignore known benign warnings seen on successful downstream V4L2 decode paths.
  if sed \
    -e '/gst_video_info_dma_drm_to_caps: assertion .*drm_fourcc != DRM_FORMAT_INVALID/d' \
    -e "/gst_structure_remove_field: assertion 'IS_MUTABLE (structure)' failed/d" \
    -e '/WARN.*udmabuf-allocator.*Udmabuf allocator not available.*can'\''t open \/dev\/udmabuf/d' \
    "$logfile" >"$filtered_log" 2>/dev/null; then
    check_log="$filtered_log"
  fi

  # If any CRITICAL lines remain after filtering, decide using success evidence
  # instead of failing blindly on severity alone.
  if grep -q -E '(^CRITICAL:|^FATAL:|gst.*(CRITICAL|FATAL))' "$check_log" 2>/dev/null; then
    playing_seen=0
    eos_seen=0
    complete_seen=0
    caps_seen=0

    if grep -q -E 'Setting pipeline to PLAYING|new-state=\(GstState\)playing' "$logfile" 2>/dev/null; then
      playing_seen=1
    fi

    if grep -q -E 'Got EOS from element|EOS received - stopping pipeline' "$logfile" 2>/dev/null; then
      eos_seen=1
    fi

    if grep -q -E 'Execution ended after|Freeing pipeline' "$logfile" 2>/dev/null; then
      complete_seen=1
    fi

    if grep -q -E 'caps = (video|audio)/x-|caps = image/' "$logfile" 2>/dev/null; then
      caps_seen=1
    fi

    if [ "$eos_seen" -eq 1 ]; then
      complete_seen=1
    fi

    if [ "$playing_seen" -eq 1 ] && [ "$complete_seen" -eq 1 ] && [ "$caps_seen" -eq 1 ]; then
      log_warn "$testname: Non-fatal GStreamer criticals detected, but pipeline completed successfully"
      grep -E '(^CRITICAL:|^FATAL:|gst.*(CRITICAL|FATAL))' "$check_log" 2>/dev/null | head -n 5 | while IFS= read -r line; do
        [ -n "$line" ] && log_warn " $line"
      done
      rm -f "$filtered_log" 2>/dev/null || true
      return 0
    fi

    log_fail "$testname: GStreamer critical/fatal messages detected without clear success evidence"
    grep -E '(^CRITICAL:|^FATAL:|gst.*(CRITICAL|FATAL))' "$check_log" 2>/dev/null | head -n 5 | while IFS= read -r line; do
      [ -n "$line" ] && log_fail " $line"
    done
    rm -f "$filtered_log" 2>/dev/null || true
    return 1
  fi

  rm -f "$filtered_log" 2>/dev/null || true
  return 0
}
# -------------------- Video codec helpers (V4L2) --------------------
# gstreamer_resolution_to_wh <resolution>
# Converts resolution name to width and height
# Prints: "<width> <height>"
gstreamer_resolution_to_wh() {
  res="$1"
  # Validate input
  [ -z "$res" ] && {
    printf '%s %s\n' "640" "480"  # Default resolution if none provided
    return 0
  }

  # Convert to lowercase for case-insensitive matching
  res=$(printf '%s' "$res" | tr '[:upper:]' '[:lower:]')

  case "$res" in
    480p)
      printf '%s %s\n' "640" "480"
      ;;
    720p)
      printf '%s %s\n' "1280" "720"
      ;;
    1080p|fhd)
      printf '%s %s\n' "1920" "1080"
      ;;
    4k|4K|2160p|uhd)
      printf '%s %s\n' "3840" "2160"
      ;;
    # Support explicit WxH format (e.g. "1920x1080")
    *x*)
      w=$(printf '%s' "$res" | cut -d'x' -f1)
      h=$(printf '%s' "$res" | cut -d'x' -f2)
      case "$w" in
        ''|*[!0-9]*) w="640" ;; # Default if invalid
      esac
      case "$h" in
        ''|*[!0-9]*) h="480" ;; # Default if invalid
      esac
      printf '%s %s\n' "$w" "$h"
      ;;
    *)
      printf '%s %s\n' "640" "480"  # Default for unknown formats
      ;;
  esac
}

# gstreamer_v4l2_encoder_for_codec <codec>
# Returns the V4L2 encoder element for the given codec
# Supports: H.264, H.265 (VP9 is decode-only, no encoder support)
# Prints: encoder element name or empty string if not available
gstreamer_v4l2_encoder_for_codec() {
  codec="$1"
  case "$codec" in
    h264)
      gstreamer_probe_codec_element v4l2h264enc
      return $?
      ;;
    h265|hevc)
      gstreamer_probe_codec_element v4l2h265enc
      return $?
      ;;
    vp9)
      # VP9 is decode-only, no encoder support: genuinely absent, not broken.
      printf '%s\n' ""
      return "$GST_ELEM_MISSING"
      ;;
  esac
  printf '%s\n' ""
  return "$GST_ELEM_MISSING"
}

# gstreamer_v4l2_decoder_for_codec <codec>
# Returns the V4L2 decoder element for the given codec
# Prints: decoder element name or empty string if not available
gstreamer_v4l2_decoder_for_codec() {
  codec="$1"
  case "$codec" in
    h264)
      gstreamer_probe_codec_element v4l2h264dec
      return $?
      ;;
    h265|hevc)
      gstreamer_probe_codec_element v4l2h265dec
      return $?
      ;;
    vp9)
      gstreamer_probe_codec_element v4l2vp9dec
      return $?
      ;;
  esac
  printf '%s\n' ""
  return "$GST_ELEM_MISSING"
}

# gstreamer_v4l2_decoder_args <video_stack>
# Returns stack-dependent decoder arguments for V4L2 decoders
# Prints: decoder arguments string (e.g., "capture-io-mode=4 output-io-mode=4") or empty
gstreamer_v4l2_decoder_args() {
  video_stack="$1"
  case "$video_stack" in
    downstream)
      printf '%s\n' "capture-io-mode=4 output-io-mode=4"
      ;;
    *)
      printf '%s\n' ""
      ;;
  esac
}

# gstreamer_container_ext_for_codec <codec>
# Returns the default container file extension for the given video codec.
# This standardizes container format selection across encode/decode operations:
#   - H.264/H.265: mp4 container (ISO BMFF/MP4) - encode & decode supported
#   - VP9: webm container (WebM) - decode-only
#
# The encode pipeline builders (gstreamer_build_v4l2_encode_pipeline) use
# appropriate muxers (mp4mux for H.264/H.265). VP9 encoding is not supported.
# The decode pipeline builders (gstreamer_build_v4l2_decode_pipeline) use
# appropriate demuxers (qtdemux for MP4, matroskademux for WebM).
#
# Prints: file extension (without dot) - "mp4", "webm", etc.
gstreamer_container_ext_for_codec() {
  codec="$1"
  case "$codec" in
    vp9)
      # VP9 uses WebM container format (Matroska-based)
      printf '%s\n' "webm"
      ;;
    h264|h265|hevc)
      # H.264/H.265 use MP4 container format (ISO BMFF)
      printf '%s\n' "mp4"
      ;;
    *)
      # Default to MP4 for unknown codecs
      printf '%s\n' "mp4"
      ;;
  esac
}

# -------------------- Bitrate and file size helpers --------------------
# gstreamer_bitrate_for_resolution <width> <height>
# Returns recommended bitrate in bps based on resolution
# Prints: bitrate in bps
gstreamer_bitrate_for_resolution() {
  width="$1"
  height="$2"

  # Default bitrate calculation
  bitrate=8000000
  if [ "$width" -le 640 ]; then
    bitrate=1000000
  elif [ "$width" -le 1280 ]; then
    bitrate=2000000
  elif [ "$width" -le 1920 ]; then
    bitrate=4000000
  fi

  printf '%s\n' "$bitrate"
}

# gstreamer_file_size_bytes <filepath>
# Returns file size in bytes (portable across BSD/GNU stat)
# Prints: file size in bytes or 0 if file doesn't exist
gstreamer_file_size_bytes() {
  filepath="$1"

  [ -f "$filepath" ] || { printf '%s\n' "0"; return 1; }

  # Try BSD stat first, then GNU stat
  file_size=$(stat -f%z "$filepath" 2>/dev/null || stat -c%s "$filepath" 2>/dev/null || echo 0)
  printf '%s\n' "$file_size"
}

# gstreamer_v4l2_encode_source <width> <height> <frames> <framerate>
# The raw source of the encode cases; output checks regenerate it from here.
gstreamer_v4l2_encode_source() {
  printf '%s\n' "videotestsrc num-buffers=$3 pattern=smpte ! video/x-raw,width=$1,height=$2,format=NV12,framerate=$4/1"
}

# gstreamer_verify_size_ok <width> <height>: 0 when frames of this size can be
# compared with FFmpeg's: GStreamer pads I420 and NV12 rows to 4 bytes, so the
# width must be a multiple of 8 (chroma included), the height even.
gstreamer_verify_size_ok() {
  case "$1$2" in
    ''|*[!0-9]*)
      return 1
      ;;
  esac
  [ $(($1 % 8)) -eq 0 ] && [ $(($2 % 2)) -eq 0 ]
}

# gstreamer_ffmpeg_codec <h264|h265|hevc|vp9>: FFmpeg's decoder name.
gstreamer_ffmpeg_codec() {
  case "$1" in
    h265|hevc)
      echo hevc
      ;;
    *)
      echo "$1"
      ;;
  esac
}

# gstreamer_verify_encode <name> <file> <width> <height> <frames> <framerate> <outdir>
# The encoded file must decode in FFmpeg to <frames> frames at VIDEO_MIN_PSNR
# luma PSNR against the regenerated gstreamer_v4l2_encode_source.
gstreamer_verify_encode() {
  gve_name="$1"
  gve_file="$2"
  gve_w="$3"
  gve_h="$4"
  gve_frames="$5"
  gve_fr="$6"
  gve_dir="$7"

  if ! video_framemd5 "$gve_dir/${gve_name}.out.framemd5" yuv420p -1 -i "$gve_file"; then
    log_fail "$gve_name: verify: software decode of $gve_file failed"
    return 1
  fi
  gve_got=$(video_frame_count "$gve_dir/${gve_name}.out.framemd5")
  if [ "$gve_got" -ne "$gve_frames" ]; then
    log_fail "$gve_name: verify: $gve_got frames decoded, source has $gve_frames"
    return 1
  fi
  # The source streams into FFmpeg; its status comes back through a file.
  # Checked first: gstreamer_run_bounded would log into the stream.
  if ! gstreamer_timeout_supported; then
    log_fail "$gve_name: verify: no timeout(1) to bound the reference source"
    return 1
  fi
  gve_rcf="$gve_dir/${gve_name}.src.rc"
  rm -f "$gve_rcf"
  # shellcheck disable=SC2046
  gve_psnr=$({
      gstreamer_run_bounded "$VIDEO_VERIFY_TIMEOUT" TERM gst-launch-1.0 -q \
        $(gstreamer_v4l2_encode_source "$gve_w" "$gve_h" "$gve_frames" "$gve_fr") \
        ! fdsink fd=1 2>"$gve_dir/${gve_name}.src.log"
      echo "$?" >"$gve_rcf"
    } |
    video_psnr_y "$gve_dir/${gve_name}.psnr.log" -i "$gve_file" -- \
      -f rawvideo -pix_fmt nv12 -s "${gve_w}x${gve_h}" -i pipe:0)
  gve_rc=$(cat "$gve_rcf" 2>/dev/null)
  if gstreamer_bounded_timed_out "$gve_rc"; then
    log_fail "$gve_name: verify: reference source timed out after ${VIDEO_VERIFY_TIMEOUT}s"
    return 1
  fi
  if [ "$gve_rc" != 0 ]; then
    log_fail "$gve_name: verify: reference source failed (rc=${gve_rc:-unknown}, ${gve_name}.src.log)"
    return 1
  fi
  gve_cmp=$(video_psnr_frames "$gve_dir/${gve_name}.psnr.log")
  if [ "${gve_cmp:-0}" -ne "$gve_frames" ]; then
    log_fail "$gve_name: verify: PSNR compared ${gve_cmp:-0} of $gve_frames frames"
    return 1
  fi
  if ! video_psnr_ok "$gve_psnr" "$VIDEO_MIN_PSNR"; then
    log_fail "$gve_name: verify: luma PSNR ${gve_psnr:-unknown} dB below $VIDEO_MIN_PSNR dB"
    return 1
  fi
  log_info "$gve_name: verify: $gve_got frames, luma PSNR $gve_psnr dB (min $VIDEO_MIN_PSNR)"
  return 0
}

# gstreamer_verify_decode <name> <input> <gst log> <outdir>
# The md5s checksumsink logged ("<pts> <md5>" per frame) must equal an FFmpeg
# decode of <input>, frame for frame.
gstreamer_verify_decode() {
  awk '$NF ~ /^[0-9a-f]{32}$/ && NF == 2 { print $2 }' "$3" >"$4/$1.out.md5"
  if ! video_framemd5 "$4/$1.ref.framemd5" yuv420p -1 -i "$2"; then
    log_fail "$1: verify: software decode of $2 failed"
    return 1
  fi
  video_framemd5_hashes "$4/$1.ref.framemd5" >"$4/$1.ref.md5"
  video_md5_compare "$4/$1.ref.md5" "$4/$1.out.md5" "$1"
}

# -------------------- V4L2 encode pipeline builder --------------------
# gstreamer_build_v4l2_encode_pipeline <codec> <width> <height> <duration> <framerate> <bitrate> <output_file> <video_stack>
# Builds a complete V4L2 encode pipeline string
# Prints: pipeline string or empty if encoder not available
gstreamer_build_v4l2_encode_pipeline() {
  codec="$1"
  width="$2"
  height="$3"
  duration="$4"
  framerate="$5"
  bitrate="$6"
  output_file="$7"
  video_stack="${8:-upstream}"

  # Validate numeric parameters
  case "$duration" in
    ''|*[!0-9]*) duration=30 ;; # Default 30s for invalid/non-numeric duration
  esac

  case "$framerate" in
    ''|*[!0-9]*) framerate=30 ;; # Default 30fps for invalid/non-numeric framerate
  esac

  encoder=$(gstreamer_v4l2_encoder_for_codec "$codec")
  if [ -z "$encoder" ]; then
    printf '%s\n' ""
    return 1
  fi

  # Determine parser based on codec
  case "$codec" in
    h264)
      parser="h264parse"
      ;;
    h265|hevc)
      parser="h265parse"
      ;;
    *)
      parser=""
      ;;
  esac

  # Build encoder parameters
  encoder_params="extra-controls=\"controls,video_bitrate=${bitrate}\""
  if [ "$video_stack" = "downstream" ]; then
    encoder_params="${encoder_params} capture-io-mode=4 output-io-mode=4"
  fi

  # Calculate total frames with numeric safety
  total_frames=0
  if [ "$duration" -gt 0 ] 2>/dev/null && [ "$framerate" -gt 0 ] 2>/dev/null; then
    total_frames=$((duration * framerate))
  else
    total_frames=900 # Default 30s * 30fps = 900 frames
  fi

  enc_source=$(gstreamer_v4l2_encode_source "$width" "$height" "$total_frames" "$framerate")

  # Build pipeline with mp4mux for MP4 container
  if [ -n "$parser" ]; then
    printf '%s\n' "${enc_source} ! ${encoder} ${encoder_params} ! ${parser} ! mp4mux ! filesink location=${output_file}"
  else
    printf '%s\n' "${enc_source} ! ${encoder} ${encoder_params} ! mp4mux ! filesink location=${output_file}"
  fi

  return 0
}

# -------------------- V4L2 decode pipeline builder --------------------
# gstreamer_build_v4l2_decode_pipeline <codec> <input_file> <video_stack> [<sink>]
# Builds a complete V4L2 decode pipeline string ending in <sink>
# (default: videoconvert ! fakesink)
# Prints: pipeline string or empty if decoder not available
gstreamer_build_v4l2_decode_pipeline() {
  codec="$1"
  input_file="$2"
  video_stack="${3:-upstream}"
  dec_sink="${4:-videoconvert ! fakesink}"

  decoder=$(gstreamer_v4l2_decoder_for_codec "$codec")
  if [ -z "$decoder" ]; then
    printf '%s\n' ""
    return 1
  fi

  # Determine parser and container based on codec
  case "$codec" in
    h264)
      parser="h264parse"
      container="qtdemux"
      ;;
    h265|hevc)
      parser="h265parse"
      container="qtdemux"
      ;;
    vp9)
      # Try to use vp9parse if available, otherwise skip parser
      if has_element vp9parse; then
        parser="vp9parse"
      else
        parser=""
      fi
      container="matroskademux"
      ;;
  esac

  # Get stack-dependent decoder arguments
  decoder_args=$(gstreamer_v4l2_decoder_args "$video_stack")

  # Build pipeline based on parser availability
  # All supported formats (h264, h265, vp9) have containers (MP4 or WebM)
  if [ -n "$parser" ]; then
    # Use parser if available
    if [ -n "$decoder_args" ]; then
      printf '%s\n' "filesrc location=${input_file} ! ${container} ! ${parser} ! ${decoder} ${decoder_args} ! ${dec_sink}"
    else
      printf '%s\n' "filesrc location=${input_file} ! ${container} ! ${parser} ! ${decoder} ! ${dec_sink}"
    fi
  else
    # Skip parser if not available (e.g. VP9 without vp9parse)
    if [ -n "$decoder_args" ]; then
      printf '%s\n' "filesrc location=${input_file} ! ${container} ! ${decoder} ${decoder_args} ! ${dec_sink}"
    else
      printf '%s\n' "filesrc location=${input_file} ! ${container} ! ${decoder} ! ${dec_sink}"
    fi
  fi

  return 0
}

# gstreamer_provision_clip_from_local <src_path> <clip_name> <dest_path>
# Generic clip provisioning from local path (directory or archive)
# Handles any codec by matching filename patterns
# Args:
#   src_path: Local directory or archive file
#   clip_name: Requested clip filename (e.g., "h264_1080p.mp4")
#   dest_path: Destination path for the clip
# Returns: 0 if clip provisioned, 1 otherwise
gstreamer_provision_clip_from_local() {
  src_path="$1"
  clip_name="$2"
  dest_path="$3"

  [ -n "$src_path" ] || return 1
  [ -n "$clip_name" ] || return 1
  [ -n "$dest_path" ] || return 1
  [ -e "$src_path" ] || return 1

  # If destination already exists, nothing to do
  [ -f "$dest_path" ] && return 0

  # Case 1: src_path is a directory - search for exact filename match
  if [ -d "$src_path" ]; then
    if [ -f "$src_path/$clip_name" ]; then
      cp "$src_path/$clip_name" "$dest_path" 2>/dev/null || return 1
      return 0
    fi
    return 1
  fi

  # Case 2: src_path is a file - could be archive or direct clip
  if [ -f "$src_path" ]; then
    # Check if it's the clip itself (direct file match)
    src_basename=$(basename "$src_path")
    if [ "$src_basename" = "$clip_name" ]; then
      cp "$src_path" "$dest_path" 2>/dev/null || return 1
      return 0
    fi

    # Try extracting from archive
    dest_dir=$(dirname "$dest_path")
    stage="$dest_dir/local_clip_stage"
    mkdir -p "$stage" >/dev/null 2>&1 || return 1

    case "$src_path" in
      *.tar)
        tar -xf "$src_path" -C "$stage" >/dev/null 2>&1 || return 1
        ;;
      *.tar.gz|*.tgz)
        tar -xzf "$src_path" -C "$stage" >/dev/null 2>&1 || return 1
        ;;
      *.tar.xz|*.txz)
        tar -xJf "$src_path" -C "$stage" >/dev/null 2>&1 || return 1
        ;;
      *.xz)
        if command -v xz >/dev/null 2>&1; then
          base=$(basename "$src_path" .xz)
          out="$stage/$base"
          xz -dc "$src_path" >"$out" 2>/dev/null || return 1
          case "$out" in
            *.tar)
              tar -xf "$out" -C "$stage" >/dev/null 2>&1 || return 1
              ;;
          esac
        else
          return 1
        fi
        ;;
      *)
        # Unknown archive type
        return 1
        ;;
    esac

    # Search extracted content for exact filename match
    found_clip=$(find "$stage" -type f -name "$clip_name" 2>/dev/null | head -n 1 || true)
    if [ -n "$found_clip" ]; then
      cp "$found_clip" "$dest_path" 2>/dev/null || return 1
      return 0
    fi

    return 1
  fi

  return 1
}

# --------------------------------------------------------------
# download_resource
#   $1  url   – URL to download
#   $2  dest  – Either a file name or an existing directory.
#   Prints the full path of the downloaded file on stdout.
# --------------------------------------------------------------
download_resource() {
    url=$1
    dest=$2

    if [ -d "${dest}" ]; then
        filename=$(basename "${url}")
        dest="${dest%/}/${filename}"
    fi

    # Check if file already exists and is non-empty
    if [ -f "${dest}" ] && [ -s "${dest}" ]; then
        if command -v realpath >/dev/null 2>&1; then
            realpath "${dest}"
        else
            case "${dest}" in
                ./*) echo "${dest#./}" ;;
                *)   echo "${dest}" ;;
            esac
        fi
        return 0
    fi
    if command -v ensure_network_online >/dev/null 2>&1; then
        if ! ensure_network_online; then
            echo "Network offline/limited; cannot fetch assets"
            return 1
        fi
    fi

    mkdir -p "$(dirname "${dest}")"
    if command -v curl >/dev/null 2>&1; then
        curl -fkL "${url}" -o "${dest}" || { echo "Error: curl failed to download ${url}" >&2; return 1; }
    elif command -v wget >/dev/null 2>&1; then
        wget -q "${url}" -O "${dest}" || { echo "Error: wget failed to download ${url}" >&2; return 1; }
    else
        echo "Error: neither 'curl' nor 'wget' is installed." >&2
        return 1
    fi

    # Verify successful download with non-empty file
    if [ ! -s "${dest}" ]; then
        echo "Error: downloaded file is empty: ${dest}" >&2
        return 1
    fi

    if command -v realpath >/dev/null 2>&1; then
        realpath "${dest}"
    else
        case "${dest}" in
        ./*) echo "${dest#./}" ;;
        *)   echo "${dest}" ;;
        esac
    fi
}
# --------------------------------------------------------------
# extract_zip_to_dir
# --------------------------------------------------------------
extract_zip_to_dir() {
    zip_path=$1
    dest_dir=$2

    mkdir -p "${dest_dir}"
    if ! unzip -o "${zip_path}" -d "${dest_dir}" >/dev/null; then
        echo "Unzip of ${zip_path} failed" >&2
        return 1
    fi
}
# -------------------------------------------------------------------------
# check_pipeline_elements <pipeline-string>
#   Verify that every GStreamer element that appears in a gst-launch
#   pipeline is installed on the system (via `has_element`).
#   Returns:
#       0 – all elements are present
#       1 – at least one element is missing
# -------------------------------------------------------------------------
check_pipeline_elements() {
    pipeline="${1:?missing pipeline argument}"
    missing_count=0
    missing_list=""
    total_elements=0

    log_info "Checking elements in pipeline"

    # ---------------------------------------------------------
    # Normalise the pipeline string
    # ---------------------------------------------------------
    pipeline=$(printf '%s' "$pipeline" | tr -d '\\\n')
    pipeline=${pipeline#gst-launch-1.0* }
    #   Remove the literal "gst-launch-1.0" if present
    pipeline=${pipeline#gst-launch-1.0}
    #   Trim any leading whitespace left by the previous step
    pipeline=${pipeline#"${pipeline%%[![:space:]]*}"}
    #   Drop leading option tokens (e.g. "-e", "-v", "--no-fault")
    while [ "${pipeline#-}" != "$pipeline" ]; do
        #   Remove the first token (option) and any following whitespace
        pipeline=${pipeline#* }
        pipeline=${pipeline#"${pipeline%%[![:space:]]*}"}
    done

    # ---------------------------------------------------------
    # Write the token list to a temporary file
    # ---------------------------------------------------------
    tmpfile=$(mktemp)
    printf '%s' "$pipeline" | tr '!' '\n' >"$tmpfile"

    # ---------------------------------------------------------
    # Read the file line‑by‑line – this runs in the *current*
    #    shell, so variable updates survive.
    # ---------------------------------------------------------
    while IFS= read -r element_spec; do
        # ---- NEW ----
        # Strip surrounding whitespace; skip blank lines
        # element_spec=$(printf '%s' "$element_spec" | xargs)
        element_spec=$(printf '%s\n' "$element_spec" | awk '{$1=$1; print}')
        [ -z "$element_spec" ] && continue
        # --------------

        element_name=$(printf '%s' "$element_spec" | cut -d' ' -f1)

        case "$element_name" in
            *.)               log_info "Skipping element reference: $element_name" ; continue ;;
            name=*)           log_info "Skipping property assignment: $element_name" ; continue ;;
            *_::*)            log_info "Skipping property assignment: $element_name" ; continue ;;
            video/*|audio/*|application/*|text/*|image/*)
                            log_info "Skipping caps filter: $element_name" ; continue ;;
            *)
                total_elements=$(( total_elements + 1 ))
                if ! has_element "$element_name"; then
                    missing_count=$(( missing_count + 1 ))
                    missing_list="${missing_list}${element_name} "
                    log_error "Required element missing: $element_name"
                fi
                ;;
        esac
    done <"$tmpfile"
    # Clean up the temporary file
    rm -f "$tmpfile"

    if [ "$missing_count" -eq 0 ]; then
        log_pass "All $total_elements elements in pipeline are available"
        return 0
    else
        log_fail "Missing $missing_count/$total_elements elements: $missing_list"
        return 1
    fi
}
# ----------------------------------------------------------------------
#  Run a pipeline with timeout, capture console output and GST debug logs.
# ----------------------------------------------------------------------
run_pipeline_with_logs() {
    name=$1
    cmd=$2
    logdir=${3:-logs}
    TIMEOUT=${4:-60} # default 60 seconds
    test_type=${5:-}      # Optional: uvc, drc, concurrency-h264, etc. for extended validation
    expected_count=${6:-1} # Optional: For concurrency tests

    console_log="${logdir}/${name}_console.log"
    gst_debug_log="${logdir}/${name}_gst_debug.log"

    # Set GST_DEBUG level to capture caps negotiation and buffer activity
    # Level 2 (FIXME) captures caps events needed for extended validation
    export GST_DEBUG="${GST_DEBUG:-2}"
    export GST_DEBUG_FILE="${gst_debug_log}"

    log_info "Running ${name} (timeout=${TIMEOUT}s, GST_DEBUG=${GST_DEBUG})"
    gstreamer_run_gstlaunch_timeout "$TIMEOUT" "$cmd" >"$console_log" 2>&1
    rc=$?

    # Check 1: PLAYING state reached
    playing=$(grep -c "Setting pipeline to PLAYING" "$console_log" || true)
    if [ "$playing" -eq 0 ]; then
        log_fail "${name} FAIL: Pipeline never reached PLAYING state"
        return 1
    fi

    # Check 2: No ERROR messages (original check)
    error_present=$(grep -c "ERROR:" "$console_log" || true)

    # Extended validation for timeout-based tests (if test_type provided)
    if [ -n "$test_type" ]; then
        log_info "${name}: ✓ PLAYING state reached"

        # Check 2b: Negotiated video caps observed (extended check)
        # Caps from gst-launch -v go to console_log, not gst_debug_log (GST_DEBUG=2 only logs warnings/errors)
        # For DRC tests, caps validation is done in the DRC-specific logic below, so skip generic check
        if [ "$test_type" != "drc" ]; then
            # Check console_log (from -v flag) for caps evidence
            if ! grep -q "caps.*video/x-raw\|caps.*video/x-h264\|caps.*video/x-h265\|caps.*image/jpeg" "$console_log" 2>/dev/null; then
                log_fail "${name} FAIL: No video caps negotiation detected in console log"
                log_info "=== CONSOLE LOG SAMPLE (first 50 lines) ==="
                head -n 50 "$console_log" | while IFS= read -r line; do log_info "$line"; done
                log_info "=========================================="
                return 1
            fi
            log_info "${name}: ✓ Video caps negotiated"
        fi

        # Check 3: No fatal/error patterns (extended check - more comprehensive)
        # Search both console and debug logs for errors
        if grep -q "ERROR\|CRITICAL\|FATAL" "$console_log" "$gst_debug_log"; then
            log_fail "${name} FAIL: Fatal errors detected in log"
            log_info "=== ERROR DETAILS ==="
            grep -q "ERROR\|CRITICAL\|FATAL" "$console_log" "$gst_debug_log" | tail -n 20 |
                while IFS= read -r line; do log_info "$line"; done
            log_info "====================="
            return 1
        fi
        log_info "${name}: ✓ No fatal errors"

        # Check 4: Test-specific activity evidence
        case "$test_type" in
            uvc)
                # For UVC: REQUIRE positive rendered frame count or actual buffer chain event
                # Extract rendered frame count and verify it's positive, or look for buffer chain events
                # Use grep -h to suppress filename prefixes when reading multiple files
                rendered_count=$(grep -h -o "rendered [0-9][0-9]* frames" "$gst_debug_log" "$console_log" 2>/dev/null | tail -n 1 | grep -o "[0-9][0-9]*" || echo "0")
                case "$rendered_count" in ''|*[!0-9]*) rendered_count=0 ;; esac

                has_buffer_activity=0
                if grep -q "chain.*buffer" "$gst_debug_log" "$console_log" 2>/dev/null; then
                    has_buffer_activity=1
                fi

                if [ "$rendered_count" -gt 0 ] || [ "$has_buffer_activity" -eq 1 ]; then
                    log_info "${name}: ✓ Frame activity detected (rendered: $rendered_count frames, buffer chain: $has_buffer_activity)"
                else
                    log_fail "${name}: FAIL - No positive frame/buffer activity detected (rendered: $rendered_count frames)"
                    log_fail "${name}:   Expected: 'rendered N frames' (N>0) or 'chain' buffer events"
                    return 1
                fi
                ;;

            drc)
                # For DRC: REQUIRE ordered 1080p→720p caps transition and frame activity after second caps
                # Expected: 1080p (1920x1080) → 720p (1280x720) transition with frames after 720p

                # Try console_log first (from gst-launch -v), fallback to gst_debug_log
                # Use whichever log has caps information
                drc_log=""
                if grep -q "caps.*video/x-raw" "$console_log" 2>/dev/null; then
                    drc_log="$console_log"
                    log_info "${name}: Using console_log for DRC validation (caps from -v flag)"
                elif grep -q "caps.*video/x-raw" "$gst_debug_log" 2>/dev/null; then
                    drc_log="$gst_debug_log"
                    log_info "${name}: Using gst_debug_log for DRC validation (caps from GST_DEBUG)"
                else
                    log_fail "${name}: FAIL - No video caps events found in any log"
                    return 1
                fi

                # Extract all video caps lines with line numbers to preserve order
                caps_with_lines=$(grep -n "caps.*video/x-raw" "$drc_log" || true)

                if [ -z "$caps_with_lines" ]; then
                    log_fail "${name}: FAIL - No video caps events found in selected log"
                    return 1
                fi

                # Find first 1080p caps event (line number)
                first_1080p_line=$(printf '%s\n' "$caps_with_lines" | grep "width.*1920.*height.*1080\|width=1920.*height=1080\|width=(int)1920.*height=(int)1080" | head -n 1 | cut -d: -f1 || echo "0")

                # Find first 720p caps event (line number)
                first_720p_line=$(printf '%s\n' "$caps_with_lines" | grep "width.*1280.*height.*720\|width=1280.*height=720\|width=(int)1280.*height=(int)720" | head -n 1 | cut -d: -f1 || echo "0")

                # Sanitize line numbers
                case "$first_1080p_line" in ''|*[!0-9]*) first_1080p_line=0 ;; esac
                case "$first_720p_line" in ''|*[!0-9]*) first_720p_line=0 ;; esac

                log_info "${name}: DRC transition analysis:"
                log_info "${name}:   First 1080p caps at line: $first_1080p_line"
                log_info "${name}:   First 720p caps at line: $first_720p_line"

                # Verify both resolutions were detected
                if [ "$first_1080p_line" -eq 0 ]; then
                    log_fail "${name}: FAIL - No 1920x1080 caps event found"
                    return 1
                fi

                if [ "$first_720p_line" -eq 0 ]; then
                    log_fail "${name}: FAIL - No 1280x720 caps event found"
                    return 1
                fi

                # Verify ordered transition: 1080p must come before 720p
                if [ "$first_1080p_line" -ge "$first_720p_line" ]; then
                    log_fail "${name}: FAIL - Invalid transition order (1080p at line $first_1080p_line, 720p at line $first_720p_line)"
                    log_fail "${name}:   Expected: 1080p → 720p (1080p line < 720p line)"
                    return 1
                fi

                log_info "${name}: ✓ Ordered transition verified (1080p → 720p)"

                # REQUIRE frame activity after the 720p caps event (second resolution)
                # Extract all lines after the 720p caps event from THE SAME LOG we used for caps
                lines_after_720p=$(tail -n +$((first_720p_line + 1)) "$drc_log" || true)

                # Extract rendered frame count and verify it's positive, or look for buffer chain events
                rendered_count=$(printf '%s\n' "$lines_after_720p" | grep -o "rendered [0-9][0-9]* frames" | tail -n 1 | grep -o "[0-9][0-9]*" || echo "0")
                case "$rendered_count" in ''|*[!0-9]*) rendered_count=0 ;; esac

                has_buffer_activity=0
                if printf '%s\n' "$lines_after_720p" | grep -q "chain.*buffer"; then
                    has_buffer_activity=1
                fi

                if [ "$rendered_count" -gt 0 ] || [ "$has_buffer_activity" -eq 1 ]; then
                    log_info "${name}: ✓ Frame activity detected after 720p transition (rendered: $rendered_count frames, buffer chain: $has_buffer_activity)"
                else
                    log_fail "${name}: FAIL - No positive frame activity detected after 720p caps event (line $first_720p_line)"
                    log_fail "${name}:   Frame activity is required after the second resolution to verify DRC completed"
                    log_fail "${name}:   Expected: 'rendered N frames' (N>0) or 'chain' buffer events"
                    log_fail "${name}:   Found: rendered $rendered_count frames, buffer chain: $has_buffer_activity"
                    return 1
                fi
                ;;

            concurrency-*)
                # For concurrency: REQUIRE per-branch caps negotiation
                # Verify that each decoder branch negotiated caps
                codec="${test_type#concurrency-}"

                # Determine decoder element name pattern based on codec
                case "$codec" in
                    h264)
                        decoder_pattern="v4l2h264dec[0-9]\+"
                        ;;
                    h265)
                        decoder_pattern="v4l2h265dec[0-9]\+"
                        ;;
                    mjpeg)
                        decoder_pattern="jpegdec[0-2]\+"
                        ;;
                    *)
                        log_fail "${name}: FAIL - Unknown codec for concurrency test: $codec"
                        return 1
                        ;;
                esac

                # Extract all unique decoder instance names
                # Search gst_debug_log since element names appear in GST_DEBUG output during pipeline construction
                decoder_instances=$(grep -o "$decoder_pattern" "$console_log" 2>/dev/null | sort -u || true)
                decoder_count=$(printf '%s\n' "$decoder_instances" | grep -c . || echo 0)

                # Sanitize decoder_count
                case "$decoder_count" in
                    ''|*[!0-9]*) decoder_count=0 ;;
                esac

                log_info "${name}: Detected $decoder_count distinct decoder instances (expected: $expected_count)"

                # Verify correct number of decoder instances
                if [ "$decoder_count" -ne "$expected_count" ]; then
                    log_fail "${name}: FAIL - Decoder instance count mismatch (found: $decoder_count, expected: $expected_count)"
                    return 1
                fi

                log_info "${name}: ✓ Correct number of decoder instances constructed"

                # Verify per-branch caps negotiation AND buffer activity (REQUIRED for PASS)
                # Each decoder branch must:
                # 1. Negotiate caps (proves branch was constructed)
                # 2. Process buffers (proves branch actually decoded frames)
                # The pipeline builder adds identity elements (branch0, branch1, etc.) with silent=false
                # to emit reliable per-branch buffer activity evidence at all debug levels.
                log_info "${name}: Verifying per-branch caps negotiation and buffer activity..."

                failed_branches=0
                branch_idx=0
                while [ "$branch_idx" -lt "$expected_count" ]; do
                    branch_name="branch${branch_idx}"

                    # Check 1: Caps negotiation evidence
                    # Accept raw-video caps from either:
                    # A. Identity element: GstIdentity:branchN ... video/x-raw
                    # B. Corresponding qtivcomposer sink: GstVideoComposerSinkPad:sink_N: caps = video/x-raw
                    # This handles log interleaving in concurrent pipelines
                    identity_caps=$(grep -c "GstIdentity:${branch_name}.*video/x-raw" "$console_log" 2>/dev/null || echo "0")
                    composer_caps=$(grep -c "GstVideoComposerSinkPad:sink_${branch_idx}: caps = video/x-raw" "$console_log" 2>/dev/null || echo "0")

                    case "$identity_caps" in
                        ''|*[!0-9]*) identity_caps=0 ;;
                    esac

                    case "$composer_caps" in
                        ''|*[!0-9]*) composer_caps=0 ;;
                    esac

                    if [ "$identity_caps" -eq 0 ] && [ "$composer_caps" -eq 0 ]; then
                        log_fail "${name}:   ✗ ${branch_name}: No raw-video caps negotiation detected"
                        failed_branches=$((failed_branches + 1))
                        branch_idx=$((branch_idx + 1))
                        continue
                    fi

                    # Check 2: Buffer activity evidence (REQUIRED)
                    # identity elements with silent=false emit chain messages
                    # Pattern: "chain ******* (branchN:sink)" or similar identity output
                    # Verify at least one chain event exists for this specific branch
                    if ! grep -q "chain.*${branch_name}" "$console_log" 2>/dev/null; then
                        log_fail "${name}:   ✗ ${branch_name}: No buffer activity detected"
                        failed_branches=$((failed_branches + 1))
                        branch_idx=$((branch_idx + 1))
                        continue
                    fi

                    log_info "${name}:   ✓ ${branch_name}: caps negotiated, buffer activity detected"
                    branch_idx=$((branch_idx + 1))
                done

                if [ "$failed_branches" -gt 0 ]; then
                    log_fail "${name}: FAIL - $failed_branches/$expected_count branches failed validation (caps or buffer activity missing)"
                    return 1
                else
                    log_info "${name}: ✓ All $expected_count branches validated (caps + buffer activity)"
                fi
        esac

        # Check for SIGKILL escalation (137 normalized to 124)
        # A SIGKILL means the pipeline hung and had to be force-killed - this is a failure
        if [ "${GST_BOUNDED_RAW_RC:-}" = "137" ]; then
            log_fail "${name} FAIL: Pipeline hung and required SIGKILL (raw exit: 137, normalized: $rc)"
            return 1
        fi

        # Accept timeout (124) or success (0) if all extended checks passed
        if [ "$rc" -eq 124 ] || [ "$rc" -eq 0 ]; then
            log_pass "${name} PASS"
            return 0
        else
            log_fail "${name} FAIL (unexpected exit code: $rc)"
            return 1
        fi
    else
        # Original validation logic (backward compatible)

        # Check for SIGKILL escalation even in backward compatible mode
        if [ "${GST_BOUNDED_RAW_RC:-}" = "137" ]; then
            log_fail "${name} FAIL: Pipeline hung and required SIGKILL (raw exit: 137, normalized: $rc)"
            return 1
        fi

        if [ "$playing" -gt 0 ] && [ "$error_present" -eq 0 ]; then
            log_pass "${name} PASS"
            return 0
        fi

        # Special case: timeout (rc = 124) but PLAYING was already reached.
        if [ "$rc" -eq 124 ] && [ "$playing" -gt 0 ]; then
            log_pass "${name} PASS (completed before timeout)"
            return 0
        fi

        # Anything else is a failure.
        log_fail "${name} FAIL (rc=${rc})"
        log_info "=== ERROR DETAILS ==="
        if [ "$error_present" -gt 0 ]; then
            grep -A10 -B5 "ERROR:" "$console_log" | tail -n 30 |
                while IFS= read -r line; do log_info "$line"; done
        else
            tail -n 30 "$console_log" |
                while IFS= read -r line; do log_info "$line"; done
        fi
        log_info "====================="
        return 1
    fi
}
# ------------------------------------------------------------------
# Function:  check_file_size
# Purpose :  Check that a file exists and its size > 0.
# Returns :  0  → file size > 0 (success)
#            1  → file missing, unreadable, or size == 0 (failure)
# Requires:  GNU coreutils (stat -c %s)
# ------------------------------------------------------------------
check_file_size() {
  input_file_path="$1"
  expected_file_size="$2"

  if [ -z "$input_file_path" ]; then
      log_fail "No input file path provided"
      return 1
  fi
  if [ ! -e "$input_file_path" ]; then
      log_fail "Encoded video file does not exist: $input_file_path"
      return 1
  fi

    # ---- Ensure we have `stat` ------------------------------------------------
    if ! command -v stat >/dev/null 2>&1; then
        log_fail "stat command not found – cannot determine file size"
        return 1
    fi

    # ---- Get the actual size -------------------------------------------------
    size_in_bytes=$(stat -c %s "$input_file_path" 2>/dev/null || wc -c <"$input_file_path" 2>/dev/null) || {
        log_fail "Unable to read size of file: $input_file_path"
        return 1
    }

    # ---- Compare with the expected size --------------------------------------
    if [ "$size_in_bytes" -ge "$expected_file_size" ]; then
        log_pass "File OK (size ${size_in_bytes} bytes ≥ ${expected_file_size} bytes): $input_file_path"
        return 0
    else
        log_info "File too small (size ${size_in_bytes} bytes < ${expected_file_size} bytes): $input_file_path"
        return 1
    fi
}

# ==================== Camera Pipeline Builders ====================

# -------------------- Camera format helpers --------------------
# camera_bayer_format_to_gst_string <V4L2-format-name>
# Print the native GStreamer Bayer caps name for an unpacked 8-bit format.
# Packed 10/12/14-bit V4L2 formats are not equivalent to GStreamer *10le caps.
camera_bayer_format_to_gst_string() {
  case "$1" in
    SBGGR8)
      printf '%s\n' bggr
      ;;
    SGBRG8)
      printf '%s\n' gbrg
      ;;
    SGRBG8)
      printf '%s\n' grbg
      ;;
    SRGGB8)
      printf '%s\n' rggb
      ;;
    *)
      return 2
      ;;
  esac
}

# camera_format_to_gst_string <format>
# Converts camera format name to GStreamer format string
# Prints: GStreamer format string (NV12 or NV12_Q08C)
camera_format_to_gst_string() {
  format="$1"
  case "$format" in
    nv12) printf '%s\n' "NV12" ;;
    ubwc) printf '%s\n' "NV12_Q08C" ;;
    *) printf '%s\n' "" ;;
  esac
}

# -------------------- qtiqmmfsrc pipeline builders --------------------
# camera_build_qtiqmmfsrc_fakesink_pipeline <camera_id> <format> <width> <height> <framerate>
# Builds qtiqmmfsrc fakesink test pipeline (uses timeout for duration control)
# Prints: pipeline string
camera_build_qtiqmmfsrc_fakesink_pipeline() {
  camera_id="$1"
  format="$2"
  width="$3"
  height="$4"
  framerate="$5"

  gst_format=$(camera_format_to_gst_string "$format")
  [ -z "$gst_format" ] && return 1

  if [ "$format" = "ubwc" ]; then
    printf '%s\n' "qtiqmmfsrc camera=${camera_id} name=camsrc ! video/x-raw,format=${gst_format},width=${width},height=${height},framerate=${framerate}/1,interlace-mode=progressive,colorimetry=bt601 ! queue ! fakesink"
  else
    printf '%s\n' "qtiqmmfsrc camera=${camera_id} name=camsrc ! video/x-raw,format=${gst_format},width=${width},height=${height},framerate=${framerate}/1 ! fakesink"
  fi
}

# camera_build_qtiqmmfsrc_preview_pipeline <camera_id> <format> <width> <height> <framerate>
# Builds qtiqmmfsrc preview pipeline with waylandsink
# Prints: pipeline string
camera_build_qtiqmmfsrc_preview_pipeline() {
  camera_id="$1"
  format="$2"
  width="$3"
  height="$4"
  framerate="$5"

  gst_format=$(camera_format_to_gst_string "$format")
  [ -z "$gst_format" ] && return 1

  if [ "$format" = "ubwc" ]; then
    printf '%s\n' "qtiqmmfsrc camera=${camera_id} name=camsrc ! video/x-raw,format=${gst_format},width=${width},height=${height},framerate=${framerate}/1 ! waylandsink fullscreen=true async=true sync=false"
  else
    printf '%s\n' "qtiqmmfsrc camera=${camera_id} name=camsrc ! video/x-raw,format=${gst_format},width=${width},height=${height},framerate=${framerate}/1 ! waylandsink fullscreen=true async=true sync=false"
  fi
}

# camera_build_qtiqmmfsrc_encode_pipeline <camera_id> <format> <width> <height> <framerate> <output_file>
# Builds qtiqmmfsrc encode pipeline with v4l2h264enc
# Prints: pipeline string
camera_build_qtiqmmfsrc_encode_pipeline() {
  camera_id="$1"
  format="$2"
  width="$3"
  height="$4"
  framerate="$5"
  output_file="$6"

  gst_format=$(camera_format_to_gst_string "$format")
  [ -z "$gst_format" ] && return 1

  if [ "$format" = "ubwc" ]; then
    printf '%s\n' "qtiqmmfsrc camera=${camera_id} name=camsrc ! video/x-raw,format=${gst_format},width=${width},height=${height},framerate=${framerate}/1,interlace-mode=progressive,colorimetry=bt601 ! queue ! v4l2h264enc capture-io-mode=4 output-io-mode=5 ! h264parse ! mp4mux ! queue ! filesink location=${output_file}"
  else
    printf '%s\n' "qtiqmmfsrc camera=${camera_id} name=camsrc ! video/x-raw,format=${gst_format},width=${width},height=${height},framerate=${framerate}/1 ! queue ! v4l2h264enc capture-io-mode=4 output-io-mode=4 ! h264parse ! mp4mux ! queue ! filesink location=${output_file}"
  fi
}

# camera_build_qtiqmmfsrc_snapshot_pipeline <camera_id> <width> <height> <framerate> <output_location> <max_files>
# Builds qtiqmmfsrc snapshot pipeline for still image capture
# Uses NV12 format with jpegenc for JPEG output
# Parameters:
#   camera_id: Camera device ID
#   width: Image width
#   height: Image height
#   framerate: Framerate in fps
#   output_location: Output file pattern (e.g., /path/to/camera0_4k_image%d.jpg)
#   max_files: Maximum number of snapshots to capture
# Prints: pipeline string
camera_build_qtiqmmfsrc_snapshot_pipeline() {
  camera_id="$1"
  width="$2"
  height="$3"
  framerate="$4"
  output_location="$5"
  max_files="${6:-2}"

  printf '%s\n' "qtiqmmfsrc camera=${camera_id} name=camsrc ! capsfilter caps=\"video/x-raw,format=NV12,width=${width},height=${height},framerate=${framerate}/1\" ! jpegenc ! multifilesink location=\"${output_location}\" max-files=${max_files}"
}

# -------------------- libcamerasrc pipeline builders --------------------
# camera_build_libcamera_fakesink_pipeline <width> <height> <framerate>
# Builds libcamerasrc fakesink pipeline with optional resolution caps (uses timeout for duration control)
# Parameters:
#   width: Video width (0 for no caps filter)
#   height: Video height (0 for no caps filter)
#   framerate: Framerate in fps
# Prints: pipeline string
camera_build_libcamera_fakesink_pipeline() {
  width="$1"
  height="$2"
  framerate="${3:-30}"

  # If width/height are 0 or empty, build pipeline without caps filter
  if [ -z "$width" ] || [ -z "$height" ] || [ "$width" -eq 0 ] 2>/dev/null || [ "$height" -eq 0 ] 2>/dev/null; then
    printf '%s\n' "libcamerasrc ! fakesink"
  else
    printf '%s\n' "libcamerasrc ! video/x-raw,width=${width},height=${height},framerate=${framerate}/1 ! fakesink"
  fi
}

# camera_build_libcamera_preview_pipeline <width> <height> <framerate>
# Builds libcamerasrc preview pipeline with optional resolution caps (uses timeout for duration control)
# Parameters:
#   width: Video width (0 for no caps filter)
#   height: Video height (0 for no caps filter)
#   framerate: Framerate in fps
# Prints: pipeline string
camera_build_libcamera_preview_pipeline() {
  width="$1"
  height="$2"
  framerate="${3:-30}"

  # If width/height are 0 or empty, build pipeline without caps filter
  if [ -z "$width" ] || [ -z "$height" ] || [ "$width" -eq 0 ] 2>/dev/null || [ "$height" -eq 0 ] 2>/dev/null; then
    printf '%s\n' "libcamerasrc ! videoconvert ! waylandsink fullscreen=true"
  else
    printf '%s\n' "libcamerasrc ! video/x-raw,width=${width},height=${height},framerate=${framerate}/1 ! videoconvert ! waylandsink fullscreen=true"
  fi
}

# camera_build_libcamera_encode_pipeline <width> <height> <output_file> <framerate>
# Builds libcamerasrc encode pipeline with NV12 format (uses timeout for duration control)
# Parameters:
#   width: Video width
#   height: Video height
#   output_file: Output MP4 file path
#   framerate: Framerate in fps
# Prints: pipeline string
camera_build_libcamera_encode_pipeline() {
  width="$1"
  height="$2"
  output_file="$3"
  framerate="${4:-30}"

  printf '%s\n' "libcamerasrc ! videoconvert ! video/x-raw,format=NV12,width=${width},height=${height},framerate=${framerate}/1 ! v4l2h264enc capture-io-mode=4 output-io-mode=4 ! h264parse ! mp4mux ! filesink location=${output_file}"
}

# camera_build_libcamera_snapshot_pipeline <width> <height> <output_location> <max_files>
# Builds libcamerasrc snapshot pipeline for still image capture
# Uses src_1::stream-role=still-capture for high-quality still images
# Parameters:
#   width: Image width
#   height: Image height
#   output_location: Output file pattern (e.g., /path/to/snapshot%d.jpg)
#   max_files: Maximum number of snapshots to capture
# Prints: pipeline string
camera_build_libcamera_snapshot_pipeline() {
  width="$1"
  height="$2"
  output_location="$3"
  max_files="${4:-5}"

  printf '%s\n' "libcamerasrc name=camsrc src_1::stream-role=still-capture ! video/x-raw,width=${width},height=${height} ! videoconvert ! jpegenc ! multifilesink location=\"${output_location}\" max-files=${max_files}"
}

# -------------------- Wayland/Weston setup helper --------------------
# camera_setup_wayland_environment <test_name>
# Sets up Wayland/Weston environment for camera preview tests
# Sets wayland_ready=1 if successful, 0 otherwise
# Tracks whether Weston was started and registers cleanup trap
# Parameters:
#   test_name: Name of the test for logging purposes
# Returns: 0 if Wayland is ready, 1 otherwise
camera_setup_wayland_environment() {
  test_name="${1:-Camera_Test}"

  wayland_ready=0
  sock=""

  # Track initial Weston state ONLY on first call (preserve across multiple setup calls)
  # This ensures we remember the original compositor state before any test modifications
  if [ -z "${GSTREAMER_WESTON_INITIAL_STATE:-}" ]; then
    GSTREAMER_WESTON_INITIAL_STATE=0
    if command -v weston_is_running >/dev/null 2>&1; then
      if weston_is_running >/dev/null 2>&1; then
        GSTREAMER_WESTON_INITIAL_STATE=1
      fi
    elif command -v pgrep >/dev/null 2>&1; then
      if pgrep -x weston >/dev/null 2>&1; then
        GSTREAMER_WESTON_INITIAL_STATE=1
      fi
    fi
    export GSTREAMER_WESTON_INITIAL_STATE
    log_info "Captured initial Weston state: $([ "$GSTREAMER_WESTON_INITIAL_STATE" -eq 1 ] && echo 'running' || echo 'not running')"
  fi

  # Try to find existing Wayland socket
  if command -v discover_wayland_socket_anywhere >/dev/null 2>&1; then
    sock=$(discover_wayland_socket_anywhere | head -n 1 || true)
    if [ -n "$sock" ]; then
      log_info "Found existing Wayland socket: $sock"
      if command -v adopt_wayland_env_from_socket >/dev/null 2>&1; then
        if adopt_wayland_env_from_socket "$sock"; then
          wayland_ready=1
          log_info "Adopted Wayland environment from socket"
        fi
      fi
    fi
  fi

  # Try starting Weston if no socket found
  if [ "$wayland_ready" -eq 0 ] && [ -z "$sock" ]; then
    if command -v weston_pick_env_or_start >/dev/null 2>&1; then
      log_info "No Wayland socket found, attempting to start Weston..."
      if weston_pick_env_or_start "$test_name"; then
        # Track that we started Weston (for cleanup by runner)
        GSTREAMER_STARTED_WESTON=1
        export GSTREAMER_STARTED_WESTON

        # Re-discover socket after Weston start
        if command -v discover_wayland_socket_anywhere >/dev/null 2>&1; then
          sock=$(discover_wayland_socket_anywhere | head -n 1 || true)
          if [ -n "$sock" ]; then
            log_info "Weston started successfully with socket: $sock"
            if command -v adopt_wayland_env_from_socket >/dev/null 2>&1; then
              if adopt_wayland_env_from_socket "$sock"; then
                wayland_ready=1
              fi
            fi
          fi
        fi
      fi
    fi
  fi

  # Verify Wayland connection
  if [ "$wayland_ready" -eq 1 ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then
    if command -v wayland_connection_ok >/dev/null 2>&1; then
      if wayland_connection_ok; then
        wayland_ready=1
        log_info "Wayland connection verified: OK"
      else
        wayland_ready=0
        log_warn "Wayland connection test failed"
      fi
    else
      # Assume ready if WAYLAND_DISPLAY is set and no verification available
      wayland_ready=1
      log_info "Wayland environment set (WAYLAND_DISPLAY=${WAYLAND_DISPLAY})"
    fi
  fi

  # Export wayland_ready for caller
  export wayland_ready

  return $((1 - wayland_ready))
}

# gstreamer_adopt_wayland_session_only
# Adopt-only version: ONLY adopts existing Wayland sessions, never starts Weston
# Use this for tests that should not alter desktop sessions (e.g., Video_Encode_Decode)
# Returns: 0 if existing session adopted, 1 if no session available
gstreamer_adopt_wayland_session_only() {
  wayland_ready=0
  sock=""

  # Try to find existing Wayland socket
  if command -v discover_wayland_socket_anywhere >/dev/null 2>&1; then
    sock=$(discover_wayland_socket_anywhere | head -n 1 || true)
    if [ -n "$sock" ]; then
      log_info "Found existing Wayland socket: $sock"

      # Get socket owner for running client as correct user
      if [ -S "$sock" ]; then
        sock_owner=$(stat -c '%U' "$sock" 2>/dev/null || stat -f '%Su' "$sock" 2>/dev/null || echo "")
        if [ -n "$sock_owner" ]; then
          log_info "Socket owner: $sock_owner"
        fi
      fi

      if command -v adopt_wayland_env_from_socket >/dev/null 2>&1; then
        if adopt_wayland_env_from_socket "$sock"; then
          wayland_ready=1
          log_info "Adopted existing Wayland session"

          # Verify connection
          if command -v wayland_connection_ok >/dev/null 2>&1; then
            if wayland_connection_ok; then
              log_info "Wayland connection verified: OK"
            else
              wayland_ready=0
              log_warn "Wayland connection test failed"
            fi
          fi
        fi
      fi
    fi
  fi

  if [ "$wayland_ready" -eq 0 ]; then
    log_info "No active Wayland session available to adopt"
    return 1
  fi

  # Export wayland_ready for caller
  export wayland_ready
  return 0
}

# camera_cleanup_wayland_environment
# Cleanup function to restore Weston state if it was started by camera_setup_wayland_environment
# This function should be called from the runner's existing cleanup function (not via trap).
# The runner should check GSTREAMER_STARTED_WESTON and call this if needed.
camera_cleanup_wayland_environment() {
  # Only cleanup if we started Weston
  if [ "${GSTREAMER_STARTED_WESTON:-0}" -eq 1 ]; then
    log_info "Cleaning up Weston (started by camera_setup_wayland_environment)"

    # Use captured initial state to decide cleanup action
    # If Weston was not running initially, just stop it
    # If Weston was running initially, restore it using weston_restore_runtime
    # shellcheck disable=SC2153  # GSTREAMER_WESTON_INITIAL_STATE is set in camera_setup_wayland_environment
    if [ "${GSTREAMER_WESTON_INITIAL_STATE:-0}" -eq 0 ]; then
      # Weston was not running initially - just stop it
      if command -v weston_stop >/dev/null 2>&1; then
        weston_stop >/dev/null 2>&1 || true
        log_info "Stopped Weston (was not running initially)"
      fi
    else
      # Weston was running initially - restore it
      if command -v weston_restore_runtime >/dev/null 2>&1; then
        if ! weston_restore_runtime 15; then
          log_warn "Weston restoration failed"
        else
          log_info "Restored Weston (was running initially)"
        fi
      fi
    fi

    # Clear the flags
    GSTREAMER_STARTED_WESTON=0
    export GSTREAMER_STARTED_WESTON
    unset GSTREAMER_WESTON_INITIAL_STATE
  fi
}

# -------------------- Downstream-Only Test Detection --------------------
# gstreamer_is_downstream_stack
# Checks if current video stack is downstream
# Returns: 0 if downstream, 1 otherwise
gstreamer_is_downstream_stack() {
  if ! command -v video_stack_status >/dev/null 2>&1; then
    return 1
  fi
  stack=$(video_stack_status "" 2>/dev/null || echo "unknown")
  [ "$stack" = "downstream" ]
}

# -------------------- UVC Camera Detection --------------------
# gstreamer_detect_uvc_camera_with_caps
# Detects UVC camera device with capture capability and supported resolution
# Checks kernel driver via sysfs and queries supported formats with v4l2-ctl
# Prints: "device|format|width|height" or empty if not found
# Example output: "/dev/video2|YUYV|640|480" or "/dev/video2|MJPG|1920|1080"
#
# Framerate is omitted from output to let v4l2src auto-negotiate with the device.
# This avoids rounding issues where v4l2-ctl reports approximate FPS (e.g., 29.970
# for 30000/1001) that don't match the device's exact fraction, which would cause
# caps negotiation failures.
#
# Priority order for mode selection:
#   1. Resolution
#      - 1920x1080
#      - 1280x720
#      - 640x480
#      - other supported resolutions
#
#   2. Frame rate
#      - >= 30 fps
#      - >= 15 fps
#      - >= 10 fps
#      - >= 5 fps
#      - lower supported rates
#
#   3. Format preference
#      - YUYV
#      - UYVY
#      - NV12
#      - MJPG/MJPEG
#
# Supported FOURCC formats:
#   YUYV, UYVY, NV12, MJPG, MJPEG
#
# Unsupported FOURCC formats are ignored.
#
# Resolution and frame rate have higher priority than raw/compressed
# format preference, so a higher-frame-rate MJPEG mode can be selected
# over a slower raw mode at the same target resolution.
#
# Returns: 0 if camera found with supported caps, 1 otherwise
gstreamer_detect_uvc_camera_with_caps() {
  # Require v4l2-ctl for capability detection
  if ! command -v v4l2-ctl >/dev/null 2>&1; then
    log_warn "v4l2-ctl not available - cannot detect UVC camera capabilities"
    return 1
  fi

  for dev in /dev/video*; do
    [ -c "$dev" ] || continue

    # Check if device uses uvcvideo driver via sysfs
    drv=$(readlink -f "/sys/class/video4linux/${dev##*/}/device/driver" 2>/dev/null)

    if ! printf '%s\n' "$drv" | grep -q "/uvcvideo$"; then
      continue
    fi

    # Get full v4l2-ctl output for this device
    v4l2_output=$(v4l2-ctl -d "$dev" --all 2>/dev/null || true)

    if [ -z "$v4l2_output" ]; then
      log_info "UVC device $dev: v4l2-ctl query failed" >&2
      continue
    fi

    # Extract Device Caps section (device-specific capabilities)
    # v4l2-ctl --all output format:
    #   Device Caps      : 0x04200001
    #                      Video Capture
    #                      Metadata Capture
    #                      Streaming
    # Parse from "Device Caps" line until next non-indented section
    # Keep both the hex value line AND the indented capability lines
    device_caps=$(printf '%s\n' "$v4l2_output" | awk '
      /^[[:space:]]*Device Caps[[:space:]]*:/ { in_section = 1; print; next }
      in_section && /^[A-Z]/ { exit }
      in_section && /^[[:space:]]/ { print }
    ')

    # Check for video capture capability (accept both standard and multiplanar)
    if ! printf '%s\n' "$device_caps" | grep -q -E "Video Capture|Video Capture Multiplanar"; then
      log_info "UVC device $dev: not a video capture node (Device Caps: $(printf '%s' "$device_caps" | tr '\n' ' '))" >&2
      continue
    fi

    # Reject metadata-only nodes
    if printf '%s\n' "$device_caps" | grep -q "Metadata Capture" && \
       ! printf '%s\n' "$device_caps" | grep -q -E "Video Capture|Video Capture Multiplanar"; then
      log_info "UVC device $dev: metadata-only node, skipping" >&2
      continue
    fi

    # Query supported formats and find best match
    formats=$(v4l2-ctl -d "$dev" --list-formats-ext 2>/dev/null || true)

    if [ -z "$formats" ]; then
      log_info "UVC device $dev: no formats detected" >&2
      continue
    fi

    # Check if jpegdec is available for MJPEG support
    has_jpegdec=0
    if has_element jpegdec; then
      has_jpegdec=1
    fi

    # Parse formats with POSIX awk - extract format and size only
    # Output: format|width|height
    # Framerate is omitted to let v4l2src auto-negotiate (avoids rounding issues)
    # Priority: resolution match > usable framerate > format compatibility
    # Filter MJPEG formats if jpegdec is not available
    best_mode=$(printf '%s\n' "$formats" | awk -v has_jpegdec="$has_jpegdec" '
      BEGIN {
        best_priority = 999999999
        current_format = ""
      }

      # Match format line: [0]: '\''YUYV'\'' (YUYV 4:2:2) OR '\''MJPG'\'' (Motion-JPEG)
      /^[[:space:]]*\[[0-9][0-9]*\]:/ || /^[[:space:]]*'\''[A-Z0-9]+'\''/ {
        # Extract format between single quotes
        format_line = $0
        start = index(format_line, "'\''")
        if (start > 0) {
          rest = substr(format_line, start + 1)
          end = index(rest, "'\''")
          if (end > 0) {
            current_format = substr(rest, 1, end - 1)
          }
        }
      }

      # Match size line: Size: Discrete 1920x1080
      /Size:.*[0-9]+x[0-9]+/ {
        size_line = $0
        # Find position of resolution pattern
        x_pos = index(size_line, "x")
        if (x_pos > 0) {
          # Extract width: scan backwards from x to find start of number
          before_x = substr(size_line, 1, x_pos - 1)
          width = ""
          for (i = length(before_x); i >= 1; i--) {
            c = substr(before_x, i, 1)
            if (c >= "0" && c <= "9") {
              width = c width
            } else if (width != "") {
              break
            }
          }

          # Extract height: scan forwards from x to find end of number
          after_x = substr(size_line, x_pos + 1)
          height = ""
          for (i = 1; i <= length(after_x); i++) {
            c = substr(after_x, i, 1)
            if (c >= "0" && c <= "9") {
              height = height c
            } else if (height != "") {
              break
            }
          }

          current_width = width + 0
          current_height = height + 0
        }
      }

      # Match interval line: Interval: Discrete 0.133s (7.500 fps)
      /Interval:.*fps/ {
        if (current_format == "" || current_width == 0 || current_height == 0) next

        # Filter MJPEG if decoder unavailable
        if ((current_format == "MJPG" || current_format == "MJPEG") && has_jpegdec == 0) {
          next
        }

        # Only process supported formats
        # Supported: YUYV, UYVY, NV12, MJPG, MJPEG
        if (current_format != "YUYV" &&
            current_format != "UYVY" &&
            current_format != "NV12" &&
            current_format != "MJPG" &&
            current_format != "MJPEG") {
          next
        }

        # Extract FPS value for priority calculation only
        fps_line = $0
        paren_start = index(fps_line, "(")
        paren_end = index(fps_line, "fps)")
        fps_decimal = 0
        if (paren_start > 0 && paren_end > 0) {
          fps_str = substr(fps_line, paren_start + 1, paren_end - paren_start - 1)
          gsub(/ /, "", fps_str)
          fps_decimal = fps_str + 0
        }

        # Priority: resolution match > usable framerate > format compatibility
        # Resolution priority (lower is better)
        res_priority = 999
        if (current_width == 1920 && current_height == 1080) res_priority = 1
        else if (current_width == 1280 && current_height == 720) res_priority = 2
        else if (current_width == 640 && current_height == 480) res_priority = 3
        else res_priority = 4

        # Framerate priority within resolution (lower is better)
        fps_int = int(fps_decimal)
        fps_priority = 999
        if (fps_int >= 30) fps_priority = 1
        else if (fps_int >= 15) fps_priority = 2
        else if (fps_int >= 10) fps_priority = 3
        else if (fps_int >= 5) fps_priority = 4
        else fps_priority = 5

        # Format priority (lower is better)
        # Prefer raw formats when decoder available, otherwise skip MJPEG
        format_priority = 999
        if (current_format == "YUYV") format_priority = 1
        else if (current_format == "UYVY") format_priority = 2
        else if (current_format == "NV12") format_priority = 3
        else if (current_format == "MJPG" || current_format == "MJPEG") format_priority = 4

        # Combined priority: resolution > framerate > format
        combined_priority = (res_priority * 1000000) + (fps_priority * 1000) + format_priority

        if (combined_priority < best_priority) {
          best_priority = combined_priority
          best_format = current_format
          best_width = current_width
          best_height = current_height
        }
      }

      END {
        if (best_format != "") {
          print best_format "|" best_width "|" best_height
        }
      }
    ')

    if [ -n "$best_mode" ]; then
      log_info "UVC camera detected: $dev with mode: $best_mode" >&2
      printf '%s|%s\n' "$dev" "$best_mode"
      return 0
    fi
  done

  log_info "No UVC camera found with supported capture capabilities" >&2
  return 1
}

# gstreamer_detect_uvc_camera (LEGACY - simple detection without caps check)
# Detects UVC camera device by checking kernel driver via sysfs
# Prints: device path (e.g., /dev/video2) or empty if not found
# NOTE: This function does NOT check supported capture modes.
#       Use gstreamer_detect_uvc_camera_with_caps() for production tests.
gstreamer_detect_uvc_camera() {
  for dev in /dev/video*; do
    [ -c "$dev" ] || continue

    # Check if device uses uvcvideo driver via sysfs
    drv=$(readlink -f "/sys/class/video4linux/${dev##*/}/device/driver" 2>/dev/null)

    if printf '%s\n' "$drv" | grep -q "/uvcvideo$"; then
      printf '%s\n' "$dev"
      return 0
    fi
  done

  return 1
}

# -------------------- Advanced Test Pipeline Builders --------------------

# gstreamer_build_uvc_preview_pipeline
# Build pipeline for UVC camera live preview with waylandsink
# REQUIRES: An existing Wayland session (WAYLAND_DISPLAY must be set)
#           Use gstreamer_adopt_wayland_session_only() before calling this
# Args: device format width height
# Returns: pipeline string or empty on error
#
# Supports both raw and compressed formats:
#   - Raw formats (YUYV, UYVY, NV12): Direct to waylandsink with videoconvert
#   - MJPEG: Adds jpegparse ! jpegdec before videoconvert
#
# Framerate is omitted from caps to let v4l2src auto-negotiate with the device.
# This avoids rounding issues where v4l2-ctl reports approximate FPS (e.g., 29.970
# for 30000/1001) that don't match the device's exact fraction.
#
# Example usage:
#   if gstreamer_adopt_wayland_session_only; then
#     pipeline=$(gstreamer_build_uvc_preview_pipeline "$dev" "YUYV" "640" "480")
#     gstreamer_run_gstlaunch_timeout 30 "$pipeline"
#   fi
gstreamer_build_uvc_preview_pipeline() {
  device="$1"
  format="$2"
  width="$3"
  height="$4"

  [ -n "$device" ] || return 1
  [ -n "$format" ] || return 1
  [ -n "$width" ] || return 1
  [ -n "$height" ] || return 1

  # Map V4L2 fourcc to GStreamer caps format
  case "$format" in
    YUYV)
      gst_format="YUY2"
      caps_type="video/x-raw"
      decode_chain=""
      ;;
    UYVY)
      gst_format="UYVY"
      caps_type="video/x-raw"
      decode_chain=""
      ;;
    NV12)
      gst_format="NV12"
      caps_type="video/x-raw"
      decode_chain=""
      ;;
    MJPG|MJPEG)
      gst_format=""
      caps_type="image/jpeg"
      # Add JPEG decoder chain if elements available
      if has_element jpegparse && has_element jpegdec; then
        decode_chain="jpegparse ! jpegdec ! "
      elif has_element jpegdec; then
        decode_chain="jpegdec ! "
      else
        # Cannot decode MJPEG without jpegdec
        return 1
      fi
      ;;
    *)
      # Unsupported format
      return 1
      ;;
  esac

  # Build caps string WITHOUT framerate (let v4l2src auto-negotiate)
  if [ "$caps_type" = "video/x-raw" ]; then
    caps="${caps_type},format=${gst_format},width=${width},height=${height}"
  else
    # MJPEG: image/jpeg
    caps="${caps_type},width=${width},height=${height}"
  fi

  # Build pipeline with optional qtivtransform
  # For raw formats, add identity after caps to prove capture succeeded
  if has_element qtivtransform; then
    printf 'v4l2src device=%s ! %s ! %sidentity name=uvc_activity silent=false ! qtivtransform rotate=0 ! videoconvert ! waylandsink fullscreen=true' \
      "$device" "$caps" "$decode_chain"
  else
    printf 'v4l2src device=%s ! %s ! %sidentity name=uvc_activity silent=false ! videoconvert ! waylandsink fullscreen=true' \
      "$device" "$caps" "$decode_chain"
  fi
}

# gstreamer_build_drc_decode_pipeline
# Build pipeline for Dynamic Resolution Change H.264 decode test
# Args: clip_path video_stack
# Returns: pipeline string or empty on error
gstreamer_build_drc_decode_pipeline() {
  clip_path="$1"
  video_stack="${2:-upstream}"

  [ -n "$clip_path" ] || return 1
  [ -f "$clip_path" ] || return 1

  # Get stack-dependent decoder arguments
  decoder_args=$(gstreamer_v4l2_decoder_args "$video_stack")

  if [ -n "$decoder_args" ]; then
    printf 'filesrc location=%s ! qtdemux ! queue ! h264parse ! v4l2h264dec %s ! video/x-raw,format=NV12 ! fpsdisplaysink video-sink="waylandsink fullscreen=true" text-overlay=false' \
      "$clip_path" "$decoder_args"
  else
    printf 'filesrc location=%s ! qtdemux ! queue ! h264parse ! v4l2h264dec ! video/x-raw,format=NV12 ! fpsdisplaysink video-sink="waylandsink fullscreen=true" text-overlay=false' \
      "$clip_path"
  fi
}

# gstreamer_build_concurrency_decode_pipeline
# Build pipeline for concurrent decode tests (H.264, H.265, MJPEG)
# Supports configurable session count with dynamic grid layout
# Args: codec clip_path video_stack session_count
# Returns: pipeline string or empty on error
gstreamer_build_concurrency_decode_pipeline() {
  codec="$1"
  clip_path="$2"
  video_stack="${3:-upstream}"
  sessions="${4:-8}"

  [ -n "$codec" ] || return 1
  [ -n "$clip_path" ] || return 1
  [ -f "$clip_path" ] || return 1

  # Validate session count is numeric and supported (only 2 or 8)
  case "$sessions" in
    ''|*[!0-9]*)
      # Invalid: not numeric
      return 1
      ;;
    2|8)
      # Valid session counts - now validate against codec
      ;;
    *)
      # Invalid: unsupported session count (must be 2 or 8)
      return 1
      ;;
  esac

  # Validate session count matches codec requirements
  # H.264/H.265 require 8 sessions, MJPEG requires 2 sessions
  case "$codec" in
    h264|h265)
      if [ "$sessions" -ne 8 ]; then
        # H.264/H.265 must use 8 sessions
        return 1
      fi
      ;;
    mjpeg)
      if [ "$sessions" -ne 2 ]; then
        # MJPEG must use 2 sessions
        return 1
      fi
      ;;
    *)
      # Unknown codec
      return 1
      ;;
  esac

  # Get stack-dependent decoder arguments (only for H.264/H.265, not MJPEG)
  decoder_args=""
  case "$codec" in
    h264|h265)
      decoder_args=$(gstreamer_v4l2_decoder_args "$video_stack")
      ;;
  esac

  # Build qtivcomposer with grid layout based on session count
  # Display: 1920x1080
  pipeline="qtivcomposer name=mix"

  case "$sessions" in
    2)
      # 2x1 grid: 960x1080 each
      pipeline="$pipeline sink_0::position=\"<0,0>\" sink_0::dimensions=\"<960,1080>\""
      pipeline="$pipeline sink_1::position=\"<960,0>\" sink_1::dimensions=\"<960,1080>\""
      ;;
    8)
      # 4x2 grid: 480x540 each
      pipeline="$pipeline sink_0::position=\"<0,0>\" sink_0::dimensions=\"<480,540>\""
      pipeline="$pipeline sink_1::position=\"<480,0>\" sink_1::dimensions=\"<480,540>\""
      pipeline="$pipeline sink_2::position=\"<960,0>\" sink_2::dimensions=\"<480,540>\""
      pipeline="$pipeline sink_3::position=\"<1440,0>\" sink_3::dimensions=\"<480,540>\""
      pipeline="$pipeline sink_4::position=\"<0,540>\" sink_4::dimensions=\"<480,540>\""
      pipeline="$pipeline sink_5::position=\"<480,540>\" sink_5::dimensions=\"<480,540>\""
      pipeline="$pipeline sink_6::position=\"<960,540>\" sink_6::dimensions=\"<480,540>\""
      pipeline="$pipeline sink_7::position=\"<1440,540>\" sink_7::dimensions=\"<480,540>\""
      ;;
  esac

  # Different output for MJPEG (needs mix. before waylandsink)
  case "$codec" in
    mjpeg)
      pipeline="$pipeline mix. ! queue ! waylandsink fullscreen=true"
      ;;
    *)
      pipeline="$pipeline ! queue ! waylandsink fullscreen=true"
      ;;
  esac

  # Add decode chains based on codec and session count
  i=0
  while [ "$i" -lt "$sessions" ]; do
    case "$codec" in
      h264)
        if [ -n "$decoder_args" ]; then
          pipeline="$pipeline filesrc location=${clip_path} ! qtdemux ! queue ! h264parse ! v4l2h264dec ${decoder_args} ! video/x-raw,format=NV12 ! identity name=branch${i} silent=false ! queue ! mix."
        else
          pipeline="$pipeline filesrc location=${clip_path} ! qtdemux ! queue ! h264parse ! v4l2h264dec ! video/x-raw,format=NV12 ! identity name=branch${i} silent=false ! queue ! mix."
        fi
        ;;
      h265)
        if [ -n "$decoder_args" ]; then
          pipeline="$pipeline filesrc location=${clip_path} ! qtdemux ! queue ! h265parse ! v4l2h265dec ${decoder_args} ! video/x-raw,format=NV12 ! identity name=branch${i} silent=false ! queue ! mix."
        else
          pipeline="$pipeline filesrc location=${clip_path} ! qtdemux ! queue ! h265parse ! v4l2h265dec ! video/x-raw,format=NV12 ! identity name=branch${i} silent=false ! queue ! mix."
        fi
        ;;
      mjpeg)
        # MJPEG uses jpegdec (software decoder), no stack-specific args needed
        # Add identity element for per-branch validation (silent=false emits buffer chain events)
        pipeline="$pipeline filesrc location=${clip_path} ! avidemux ! queue ! jpegdec ! videoconvert ! video/x-raw,format=RGB ! identity name=branch${i} silent=false ! queue ! mix."
        ;;
      *)
        return 1
        ;;
    esac
    i=$((i + 1))
  done

  printf '%s' "$pipeline"
}

# gstreamer_build_smart_encode_pipeline
# Build pipeline for HEVC Smart Encode with dual camera streams
# Args: output_file
# Returns: pipeline string or empty on error
gstreamer_build_smart_encode_pipeline() {
  output_file="$1"

  [ -n "$output_file" ] || return 1

  printf 'qtiqmmfsrc camera=0 noise-reduction=2 video_0::extra-buffers=20 video_0::type=preview name=camsrc video_0::type=video ! video/x-raw,format=NV12_Q08C,width=1280,height=720,framerate=30/1 ! queue ! scb.sink qtismartvencbin default-gop=30 max-gop=600 smart-framerate=true smart-gop=true max-bitrate=4200000 name=scb encoder=v4l2h265enc ! queue ! h265parse ! queue ! mp4mux ! queue ! filesink location=%s camsrc. ! video/x-raw,format=NV12,width=640,height=480,framerate=15/1 ! queue ! scb.sink_ctrl' \
    "$output_file"
}

# gstreamer_build_camera_encode_pipeline
# Build pipeline for camera-based encoding with custom controls
# Args: codec width height output_file extra_controls video_stack
# Returns: pipeline string or empty on error
gstreamer_build_camera_encode_pipeline() {
  codec="$1"
  width="$2"
  height="$3"
  output_file="$4"
  extra_controls="$5"
  video_stack="$6"

  [ -n "$codec" ] || return 1
  [ -n "$width" ] || return 1
  [ -n "$height" ] || return 1
  [ -n "$output_file" ] || return 1

  # Determine encoder and parser
  case "$codec" in
    h264)
      encoder="v4l2h264enc"
      parser="h264parse"
      ;;
    h265|hevc)
      encoder="v4l2h265enc"
      parser="h265parse"
      ;;
    *)
      return 1
      ;;
  esac

  # Build pipeline
  if [ -n "$extra_controls" ]; then
    printf 'qtiqmmfsrc name=qmmf ! video/x-raw,format=NV12,width=%s,height=%s,framerate=30/1 ! %s extra-controls="%s" capture-io-mode=4 output-io-mode=4 ! %s ! mp4mux ! filesink location=%s' \
      "$width" "$height" "$encoder" "$extra_controls" "$parser" "$output_file"
  else
    printf 'qtiqmmfsrc name=qmmf ! video/x-raw,format=NV12,width=%s,height=%s,framerate=30/1 ! %s capture-io-mode=4 output-io-mode=4 ! %s ! mp4mux ! filesink location=%s' \
      "$width" "$height" "$encoder" "$parser" "$output_file"
  fi
}

# -------------------- Advanced Encode Output Validation --------------------
# gstreamer_validate_encode_output <testname> <output_file> <gstRc> <expected_codec> <expected_width> <expected_height> <min_duration>
# Comprehensive validation for camera-based encode tests
# Validates: exit code, file creation, file size, container, codec, resolution, duration
# Returns: 0 if all validations pass, 1 otherwise
#
# Parameters:
#   testname: Test name for logging
#   output_file: Path to encoded output file
#   gstRc: GStreamer exit code
#   expected_codec: Expected codec (h264, H.264, h265, H.265, hevc, HEVC)
#   expected_width: Expected video width in pixels
#   expected_height: Expected video height in pixels
#   min_duration: Minimum expected duration in seconds (optional, default: 5)
#
# Example usage:
#   gstreamer_validate_encode_output "HEVC_Encode_720p" "$output_file" "$gstRc" "h265" "1280" "720" "10"
gstreamer_validate_encode_output() {
  testname="$1"
  output_file="$2"
  gstRc="$3"
  expected_codec="$4"
  expected_width="$5"
  expected_height="$6"
  # shellcheck disable=SC2034  # min_duration is used later in duration validation
  min_duration="${7:-5}"

  # 1. Check for SIGKILL escalation (137 normalized to 124)
  # A SIGKILL means the pipeline hung and had to be force-killed - this is a failure
  if [ "${GST_BOUNDED_RAW_RC:-}" = "137" ]; then
    log_fail "$testname: FAIL (pipeline hung and required SIGKILL, raw exit: 137, normalized: $gstRc)"
    return 1
  fi

  # 2. Verify exit code is expected (0 or timeout 124)
  if [ "$gstRc" -ne 0 ] && [ "$gstRc" -ne 124 ]; then
    log_fail "$testname: FAIL (unexpected exit code: $gstRc)"
    return 1
  fi
  log_info "$testname: ✓ Exit code acceptable ($gstRc)"

  # 2. Verify file was created
  if [ ! -f "$output_file" ]; then
    log_fail "$testname: FAIL (output file not created: $output_file)"
    return 1
  fi
  log_info "$testname: ✓ Output file created"

  # 3. Verify file size exceeds minimum (1MB for camera-based encodes)
  # EXCEPTION: Skip file size check for smart GOP tests (adaptive encoding can produce KB-sized files)
  case "$testname" in
    *Smart*|*smart*)
      log_info "$testname: ⚠ Skipping file size validation (smart encoding can produce small files)"
      file_size=$(gstreamer_file_size_bytes "$output_file")
      log_info "$testname: ✓ File size: $file_size bytes (validation skipped for smart encode)"
      ;;
    *)
      file_size=$(gstreamer_file_size_bytes "$output_file")
      min_size=1048576  # 1MB minimum for camera encodes
      if [ "$file_size" -lt "$min_size" ]; then
        log_fail "$testname: FAIL (file too small: $file_size bytes < $min_size bytes)"
        return 1
      fi
      log_info "$testname: ✓ File size acceptable ($file_size bytes)"
      ;;
  esac

  # 4. REQUIRE gst-discoverer-1.0 to verify container, codec, resolution, duration
  if ! command -v gst-discoverer-1.0 >/dev/null 2>&1; then
    log_fail "$testname: FAIL (gst-discoverer-1.0 required for validation but not available)"
    return 1
  fi

  # REQUIRE timeout command for bounded discovery
  if ! command -v timeout >/dev/null 2>&1; then
    log_fail "$testname: FAIL (timeout command required for bounded discovery)"
    return 1
  fi

  discover_log="${output_file}.discover.log"
  # Run gst-discoverer with timeout and SIGKILL escalation (30s timeout, 10s grace)
  gstreamer_run_bounded "$GST_PROBE_TIMEOUT" TERM gst-discoverer-1.0 "$output_file" >"$discover_log" 2>&1
  discover_rc=$?
  if gstreamer_bounded_no_timeout "$discover_rc"; then
    log_fail "$testname: FAIL (timeout command required but not available)"
    return 1
  fi
  if gstreamer_bounded_timed_out "$discover_rc"; then
    log_fail "$testname: FAIL (gst-discoverer-1.0 timed out - malformed artifact)"
    return 1
  fi
  if [ "$discover_rc" -ne 0 ]; then
    log_fail "$testname: FAIL (gst-discoverer-1.0 failed to analyze file, rc=$discover_rc)"
    return 1
  fi

  # Log full gst-discoverer output for debugging
  log_info "$testname: === gst-discoverer output ==="
  while IFS= read -r line; do
    log_info "$testname:   $line"
  done < "$discover_log"
  log_info "$testname: ==================================="

  # Extract and log detected properties
  # Pattern matches both "container: Quicktime" and "container #0: Quicktime"
  detected_container=$(grep -i "container" "$discover_log" | head -n1 | sed -n 's/.*container[^:]*:[[:space:]]*\(.*\)/\1/p' || echo "Unknown")
  detected_codec=$(grep -E "video.*:" "$discover_log" | head -n1 | sed -n 's/.*video[^:]*:[[:space:]]*\([^(]*\).*/\1/p' | sed 's/[[:space:]]*$//' || echo "Unknown")
  detected_width=$(grep -E "^[[:space:]]*Width:" "$discover_log" | head -n1 | sed -n 's/.*Width:[[:space:]]*\([0-9][0-9]*\).*/\1/p' || echo "0")
  detected_height=$(grep -E "^[[:space:]]*Height:" "$discover_log" | head -n1 | sed -n 's/.*Height:[[:space:]]*\([0-9][0-9]*\).*/\1/p' || echo "0")

  log_info "$testname: Detected properties:"
  log_info "$testname:   Container: $detected_container"
  log_info "$testname:   Codec: $detected_codec"
  log_info "$testname:   Resolution: ${detected_width}x${detected_height}"

  # Start validation section
  log_info "$testname: === Validation Results ==="
  validation_failed=0

  # Verify container (MP4) - STRICT: return failure if mismatch
  # Match both "container: Quicktime" and "container #0: Quicktime"
  log_info "$testname: Validating Container..."
  log_info "$testname:   Expected: Quicktime (MP4 container)"
  log_info "$testname:   Detected: $detected_container"
  if ! grep -q -i "quicktime" "$discover_log"; then
    log_fail "$testname:   Result: ✗ FAIL - Container mismatch (expected Quicktime, got $detected_container)"
    validation_failed=1
  else
    log_pass "$testname:   Result: ✓ PASS - Container matches (Quicktime)"
  fi

  # Verify codec - STRICT: return failure if mismatch
  log_info "$testname: Validating Codec..."
  case "$expected_codec" in
    h264|H.264)
      log_info "$testname:   Expected: H.264"
      log_info "$testname:   Detected: $detected_codec"
      if grep -q "H\.264" "$discover_log"; then
        log_pass "$testname:   Result: ✓ PASS - Codec matches"
      else
        log_fail "$testname:   Result: ✗ FAIL - Codec mismatch"
        validation_failed=1
      fi
      ;;
    h265|H.265|hevc|HEVC)
      log_info "$testname:   Expected: H.265/HEVC"
      log_info "$testname:   Detected: $detected_codec"
      if grep -q "H\.265\|HEVC" "$discover_log"; then
        log_pass "$testname:   Result: ✓ PASS - Codec matches"
      else
        log_fail "$testname:   Result: ✗ FAIL - Codec mismatch"
        validation_failed=1
      fi
      ;;
  esac

  # Verify resolution - STRICT: return failure if mismatch
  log_info "$testname: Validating Resolution..."
  log_info "$testname:   Expected: ${expected_width}x${expected_height}"
  log_info "$testname:   Detected: ${detected_width}x${detected_height}"
  if [ "$detected_width" = "$expected_width" ] && [ "$detected_height" = "$expected_height" ]; then
    log_pass "$testname:   Result: ✓ PASS - Resolution matches"
  else
    log_fail "$testname:   Result: ✗ FAIL - Resolution mismatch"
    validation_failed=1
  fi

  # Verify duration - STRICT: parse to seconds and enforce min_duration
  log_info "$testname: Validating Duration..."
  duration_line=$(grep "Duration:" "$discover_log" | head -n 1)
  if [ -z "$duration_line" ]; then
    log_fail "$testname:   Result: ✗ FAIL - No duration information found"
    log_info "$testname: ==================================="
    rm -f "$discover_log" 2>/dev/null || true
    return 1
  fi

  # Extract duration in format like "0:00:30.123456789"
  duration_str=$(printf '%s' "$duration_line" | sed -n 's/.*Duration: \([0-9:\.]*\).*/\1/p')
  if [ -z "$duration_str" ]; then
    log_fail "$testname:   Result: ✗ FAIL - Could not parse duration"
    log_info "$testname: ==================================="
    rm -f "$discover_log" 2>/dev/null || true
    return 1
  fi

  # Parse duration to seconds using awk to avoid octal interpretation issues
  # Format: H:MM:SS.nanoseconds or M:SS.nanoseconds or SS.nanoseconds
  # awk handles leading zeros correctly (e.g., 08, 09) without treating them as octal
  total_seconds=$(printf '%s' "$duration_str" | awk -F: '
    {
      # Remove fractional seconds from last field
      gsub(/\..*/, "", $NF)

      # Calculate based on number of fields
      if (NF == 3) {
        # H:MM:SS format
        print ($1 * 3600) + ($2 * 60) + $3
      } else if (NF == 2) {
        # M:SS or MM:SS format
        print ($1 * 60) + $2
      } else if (NF == 1) {
        # SS format
        print $1
      } else {
        # Invalid format
        print 0
      }
    }
  ')

  # Sanitize result to ensure it's numeric
  case "$total_seconds" in
    ''|*[!0-9]*) total_seconds=0 ;;
  esac

  log_info "$testname:   Expected: >= ${min_duration}s (minimum)"
  log_info "$testname:   Detected: ${total_seconds}s (from $duration_str)"

  # Enforce minimum duration
  if [ "$total_seconds" -lt "$min_duration" ]; then
    log_fail "$testname:   Result: ✗ FAIL - Duration too short (${total_seconds}s < ${min_duration}s)"
    validation_failed=1
  else
    log_pass "$testname:   Result: ✓ PASS - Duration meets minimum requirement"
  fi

  log_info "$testname: ==================================="

  # Final validation result
  if [ "$validation_failed" -eq 1 ]; then
    log_fail "$testname: Overall validation: FAILED"
    rm -f "$discover_log" 2>/dev/null || true
    return 1
  else
    log_pass "$testname: Overall validation: PASSED"
    rm -f "$discover_log" 2>/dev/null || true
    return 0
  fi
}

# gstreamer_verify_rotation <testname> <output_file> <input_width> <input_height> <rotation_degrees>
# Verify that video rotation was applied by checking output dimensions
# For 90° or 270° rotation, dimensions should be swapped
# Returns: 0 if rotation verified, 1 otherwise
# REQUIRES gst-discoverer-1.0 and usable dimension evidence
#
# Parameters:
#   testname: Test name for logging
#   output_file: Path to encoded output file
#   input_width: Original input width before rotation
#   input_height: Original input height before rotation
#   rotation_degrees: Expected rotation (90, 180, 270)
#
# Example usage:
#   gstreamer_verify_rotation "HEVC_Encode_4K_Rotate90" "$output_file" "3840" "2160" "90"
gstreamer_verify_rotation() {
  testname="$1"
  output_file="$2"
  input_width="$3"
  input_height="$4"
  rotation_degrees="$5"

  [ -n "$testname" ] || return 1
  [ -f "$output_file" ] || return 1
  [ -n "$input_width" ] || return 1
  [ -n "$input_height" ] || return 1
  [ -n "$rotation_degrees" ] || return 1

  # REQUIRE gst-discoverer - fail if not available
  if ! command -v gst-discoverer-1.0 >/dev/null 2>&1; then
    log_fail "$testname: FAIL (gst-discoverer-1.0 required for rotation verification)"
    return 1
  fi

  log_info "$testname: Verifying ${rotation_degrees}° rotation..."

  # Get discoverer output and save to log file for debugging
  discover_log="${output_file}.rotation_discover.log"

  # Run gst-discoverer with bounded execution using gstreamer_run_bounded
  gstreamer_run_bounded "$GST_PROBE_TIMEOUT" TERM gst-discoverer-1.0 "$output_file" >"$discover_log" 2>&1
  discover_rc=$?

  if gstreamer_bounded_no_timeout "$discover_rc"; then
    log_fail "$testname: FAIL (timeout command required but not available)"
    rm -f "$discover_log" 2>/dev/null || true
    return 1
  fi

  if gstreamer_bounded_timed_out "$discover_rc"; then
    log_fail "$testname: FAIL (gst-discoverer-1.0 timed out during rotation verification - malformed artifact)"
    rm -f "$discover_log" 2>/dev/null || true
    return 1
  fi

  if [ "$discover_rc" -ne 0 ]; then
    log_fail "$testname: FAIL (gst-discoverer-1.0 failed to analyze file for rotation verification, rc=$discover_rc)"
    rm -f "$discover_log" 2>/dev/null || true
    return 1
  fi

  # Log discoverer output for debugging
  log_info "$testname: === gst-discoverer output (rotation check) ==="
  while IFS= read -r line; do
    log_info "$testname:   $line"
  done < "$discover_log"
  log_info "$testname: ==================================="

  # Extract video dimensions using same robust parsing as validation function
  # Handles indented format: "  Width: 1280"
  actual_width=$(grep -E "^[[:space:]]*Width:" "$discover_log" | head -n1 | sed -n 's/.*Width:[[:space:]]*\([0-9][0-9]*\).*/\1/p' || echo "")
  actual_height=$(grep -E "^[[:space:]]*Height:" "$discover_log" | head -n1 | sed -n 's/.*Height:[[:space:]]*\([0-9][0-9]*\).*/\1/p' || echo "")

  # REQUIRE usable dimension evidence - fail if cannot extract
  if [ -z "$actual_width" ] || [ -z "$actual_height" ]; then
    log_fail "$testname: FAIL (Could not extract dimensions from output file - no usable evidence)"
    rm -f "$discover_log" 2>/dev/null || true
    return 1
  fi

  log_info "$testname: Extracted dimensions: ${actual_width}x${actual_height}"

  # Determine expected dimensions based on rotation
  case "$rotation_degrees" in
    90|270)
      # Dimensions should be swapped
      expected_width="$input_height"
      expected_height="$input_width"
      log_info "$testname: Expected dimensions after ${rotation_degrees}° rotation: ${expected_width}x${expected_height}"
      ;;
    180)
      # Dimensions should remain the same
      expected_width="$input_width"
      expected_height="$input_height"
      log_info "$testname: Expected dimensions after ${rotation_degrees}° rotation: ${expected_width}x${expected_height}"
      ;;
    *)
      log_fail "$testname: FAIL (Unsupported rotation angle: ${rotation_degrees}°)"
      return 1
      ;;
  esac

  # Verify dimensions match expected
  log_info "$testname: === Rotation Validation ==="
  log_info "$testname:   Expected dimensions: ${expected_width}x${expected_height}"
  log_info "$testname:   Actual dimensions:   ${actual_width}x${actual_height}"

  if [ "$actual_width" = "$expected_width" ] && [ "$actual_height" = "$expected_height" ]; then
    log_pass "$testname:   Result: ✓ PASS - Rotation verified (dimensions correctly transformed)"
    log_info "$testname: ==================================="
    rm -f "$discover_log" 2>/dev/null || true
    return 0
  else
    log_fail "$testname:   Result: ✗ FAIL - Rotation not applied correctly"
    log_fail "$testname:   Expected: ${expected_width}x${expected_height}, Got: ${actual_width}x${actual_height}"
    log_info "$testname: ==================================="
    rm -f "$discover_log" 2>/dev/null || true
    return 1
  fi
}

# ==================== IMSDK plugin introspection ====================
# Element sets of the Qualcomm IM SDK GStreamer plugins (qimsdk) as packaged
# for each distro. They follow the packaging, not the upstream CMake defaults.
# Yocto (meta-qcom gst-plugins-imsdk recipes):
#   base     gst-plugins-imsdk-oss on qcom-multimedia-image (videoproc, sw,
#            ml, tflite, messaging, redissink), on base and overlay images
#   optional base elements a build may drop (onnx is removed in CI builds)
#   overlay  gst-plugins-imsdk-prop on qcom-multimedia-proprietary-image
#            (qairt qnn/snpe, smartvencbin, camera qmmfsrc/jpegenc)
# Each qtimlvideo<engine>bin ships in gst-plugins-imsdk-oss but creates its
# qtiml<engine> inference element when constructed, so it belongs to the set
# of that inference element: qnn, snpe and qairt bins to overlay, onnx bin to
# optional.
# Debian/Ubuntu (qualcomm-linux/pkg-qimsdk debian/rules): no tflite, ML bins,
#   beamforming or QAIRT plugins; the full package set adds qmmfsrc and
#   smartvencbin on top of gstreamer1.0-plugins-qimsdk-oss.

# gstreamer_imsdk_elements <base|optional|overlay> [yocto|deb]
# Prints the element factory names of one IMSDK set, one per line. The
# packaging defaults to deb on Debian and Ubuntu and to yocto elsewhere.
gstreamer_imsdk_elements() {
  gie_family="${2:-}"
  if [ -z "$gie_family" ]; then
    case "$(pkg_detect_os_id 2>/dev/null)" in
      debian|ubuntu) gie_family=deb ;;
      *) gie_family=yocto ;;
    esac
  fi
  gie_common="qtivtransform qtivcomposer qtivoverlay qtivsplit \
    qtibatch qtistreamdemux qtirtspbin qtisocketsink qtisocketsrc \
    qtiuridecodebin qtivideotemplate \
    qtimetamux qtimetatransform qtimlaconverter qtimldemux \
    qtimlmetaextractor qtimlmetaparser qtimlpostprocess qtimlvconverter \
    qtiobjtracker qtirestrictedzonedbg qtimsgpub qtimsgsub qtiredissink"
  case "$1:$gie_family" in
    base:yocto)
      # shellcheck disable=SC2086 # word list
      printf '%s\n' $gie_common qtibeamforming qtimltflite \
        qtimlvideotflitebin
      ;;
    base:deb)
      # shellcheck disable=SC2086 # word list
      printf '%s\n' $gie_common
      ;;
    optional:yocto)
      printf '%s\n' qtimlonnx qtimlvideoonnxbin
      ;;
    optional:deb)
      ;;
    overlay:yocto)
      printf '%s\n' qtiqmmfsrc qtijpegenc qtimlqnn qtimlsnpe qtimlqairt \
        qtismartvencbin qtimlvideoqnnbin qtimlvideosnpebin qtimlvideoqairtbin
      ;;
    overlay:deb)
      printf '%s\n' qtiqmmfsrc qtismartvencbin
      ;;
    *)
      return 1
      ;;
  esac
}

# gstreamer_registry_scan <log-file>
# Runs one bounded gst-inspect-1.0 --version, which loads or rebuilds the
# plugin registry, with plugin-loading debug output saved to <log-file>. Call
# it before probing many elements: a plugin that hangs while loading then
# fails once, instead of costing one probe bound per element. Sets
# GSTREAMER_VERSION and, on failure, GSTREAMER_REGISTRY_REASON naming the
# plugin file the scanner child never answered for (see
# gstreamer_registry_pending_summary) and the last plugin loading step logged.
# Returns 0 when the scan completed. The loader logs "Sending file" at LOG
# level, so the scan runs with GST_PLUGIN_LOADING:6.
# shellcheck disable=SC2034 # GSTREAMER_VERSION and _REASON are for the caller
gstreamer_registry_scan() {
  grs_log="$1"
  GSTREAMER_VERSION=""
  GSTREAMER_REGISTRY_REASON=""
  gstreamer_run_bounded "$GST_PROBE_TIMEOUT" TERM \
    env GST_DEBUG=GST_PLUGIN_LOADING:6 GST_DEBUG_NO_COLOR=1 \
    "$GSTINSPECT" --version >"$grs_log" 2>&1
  grs_rc=$?
  GSTREAMER_VERSION=$(grep -E '^(gst-inspect-1.0 version|GStreamer) ' "$grs_log" 2>/dev/null |
    head -n 2 | tr '\n' ' ')
  grs_last=$(grep 'GST_PLUGIN_LOADING' "$grs_log" 2>/dev/null | tail -n 1 |
    sed 's/^.*GST_PLUGIN_LOADING[[:space:]]*//')
  grs_pending=$(gstreamer_registry_pending_summary "$grs_log")
  if gstreamer_bounded_no_timeout "$grs_rc"; then
    GSTREAMER_REGISTRY_REASON="no usable timeout(1), $GSTINSPECT --version was not run"
    return 1
  fi
  if gstreamer_bounded_timed_out "$grs_rc"; then
    GSTREAMER_REGISTRY_REASON="$GSTINSPECT --version did not complete within ${GST_PROBE_TIMEOUT}s, the plugin registry scan hangs (${grs_pending:-no plugin file pending}; last loading step: ${grs_last:-none logged})"
    return 1
  fi
  if [ "$grs_rc" -ne 0 ]; then
    GSTREAMER_REGISTRY_REASON="$GSTINSPECT --version exited with status $grs_rc (${grs_pending:-no plugin file pending}; last loading step: ${grs_last:-none logged})"
    return 1
  fi
  return 0
}

# gstreamer_registry_pending_files <scan-log>
# Prints the plugin files that a registry scan sent to the plugin scanner
# child without receiving their details back, in send order, from a log
# written with GST_DEBUG=GST_PLUGIN_LOADING:6 (gstpluginloader.c "Sending file
# <path> to child. tag <n>" and "Received plugin details from child w/ tag
# <n>"). After a hang these are the plugins whose loading did not complete.
gstreamer_registry_pending_files() {
  awk '
    /Sending file .* to child\. tag [0-9]+/ {
      line = $0
      sub(/.*Sending file /, "", line)
      tag = line
      sub(/ to child\. tag [0-9]+.*$/, "", line)
      sub(/.* to child\. tag /, "", tag)
      sub(/[^0-9].*$/, "", tag)
      file[tag] = line
      order[++n] = tag
      next
    }
    /Received plugin details from child w\/ tag [0-9]+/ {
      tag = $0
      sub(/.*from child w\/ tag /, "", tag)
      sub(/[^0-9].*$/, "", tag)
      delete file[tag]
    }
    END {
      for (i = 1; i <= n; i++) {
        if (order[i] in file) print file[order[i]]
      }
    }
  ' "$1" 2>/dev/null
}

# gstreamer_registry_pending_summary <scan-log>
# Prints one line naming the oldest plugin file the scanner child never
# answered for and how many more were queued behind it. The parent queues
# files without waiting and the child loads them in order, so only the first
# unanswered file was being loaded; the rest had not started. Prints nothing
# when no file was pending.
gstreamer_registry_pending_summary() {
  gstreamer_registry_pending_files "$1" | awk '
    NR == 1 { first = $0 }
    END {
      if (NR == 0) exit
      printf "scanner child never answered for %s", first
      if (NR > 1) printf " (first of %d files sent, the other %d queued behind it)", NR, NR - 1
      printf "\n"
    }'
}

# gstreamer_registry_scan_report <scan-log> [lines]
# Logs the evidence of a failed registry scan to stdout: the plugin file the
# scanner child never answered for, the next queued ones (up to 5) and the
# last [lines] (default 20) plugin loading debug lines.
gstreamer_registry_scan_report() {
  grr_lines="${2:-20}"
  grr_summary=$(gstreamer_registry_pending_summary "$1")
  if [ -n "$grr_summary" ]; then
    log_info "Registry scan: $grr_summary"
    gstreamer_registry_pending_files "$1" | sed -n '2,6p' | while IFS= read -r grr_file; do
      log_info "Registry scan: queued, not started: $grr_file"
    done
  else
    log_info "Registry scan: no plugin file was pending in the scanner child"
  fi
  log_info "Registry scan: last $grr_lines plugin loading lines of $1:"
  grep 'GST_PLUGIN_LOADING' "$1" 2>/dev/null | tail -n "$grr_lines" |
    sed 's/^.*GST_PLUGIN_LOADING[[:space:]]*//' | while IFS= read -r grr_line; do
      log_info "  $grr_line"
    done
}

# gstreamer_registry_blocked_report <evidence-file>
# After a registry scan that did not complete, logs where the kernel holds
# it. A scanner child blocked in a driver call (for example a /dev/video open
# in the v4l2 plugin_init) stays in uninterruptible sleep after timeout(1)
# signalled it, so its kernel stack names the blocking call. Logs, for every
# gst-plugin-scanner or gst-inspect-1.0 process still alive and every task
# whose wait channel is a qcom_scm call (a TrustZone call that never returns
# holds the SCM lock for every other caller): its state, wait channel,
# syscall, /dev file descriptors and kernel stack. Then logs every task in
# uninterruptible sleep (kernel_blocked_tasks). Reads procfs only; the
# evidence is kept in <evidence-file> and <evidence-file>.blocked.
gstreamer_registry_blocked_report() {
  grb_file="$1"
  : >"$grb_file" 2>/dev/null || return 1
  for grb_dir in /proc/[0-9]*; do
    grb_comm=$(cat "$grb_dir/comm" 2>/dev/null) || continue
    grb_wchan=$(cat "$grb_dir/wchan" 2>/dev/null)
    case "$grb_comm" in
      gst-plugin-scan*|gst-inspect-1.0) ;;
      *)
        case "$grb_wchan" in
          *scm*) ;;
          *) continue ;;
        esac
        ;;
    esac
    {
      printf 'pid=%s comm=%s %s wchan=%s\n' "${grb_dir#/proc/}" "$grb_comm" \
        "$(sed -n 's/^State:[[:space:]]*//p' "$grb_dir/status" 2>/dev/null)" "${grb_wchan:-?}"
      printf '    syscall: %s\n' "$(cat "$grb_dir/syscall" 2>/dev/null)"
      for grb_fd in "$grb_dir"/fd/*; do
        grb_target=$(readlink "$grb_fd" 2>/dev/null) || continue
        case "$grb_target" in
          /dev/null) ;;
          /dev/*) printf '    fd %s -> %s\n' "${grb_fd##*/}" "$grb_target" ;;
        esac
      done
      sed 's/^/    /' "$grb_dir/stack" 2>/dev/null
    } >>"$grb_file"
  done
  if [ -s "$grb_file" ]; then
    log_info "Registry scan: GStreamer processes left after the bound and qcom_scm waiters:"
    log_file_with_label_escaped registry-scan "$grb_file" 80
  else
    log_info "Registry scan: no GStreamer process was left after the bound and no task waits in qcom_scm"
  fi
  kernel_blocked_tasks "$grb_file.blocked"
  case $? in
    0)
      log_info "Registry scan: tasks in uninterruptible sleep (D) with their kernel stacks:"
      log_file_with_label_escaped registry-scan "$grb_file.blocked" 120
      ;;
    1) log_info "Registry scan: no task is in uninterruptible sleep (D)" ;;
    *) log_info "Registry scan: cannot write $grb_file.blocked, blocked tasks not listed" ;;
  esac
  return 0
}

# gstreamer_inspect_to_file <element> <outfile>
# Saves bounded gst-inspect-1.0 output of one element: stdout to <outfile> and
# stderr to <outfile>.err, so a plugin or library message printed while the
# element is instantiated cannot split the property or pad template sections
# that the parsers below read. Returns the has_element codes: GST_ELEM_OK,
# GST_ELEM_MISSING, GST_ELEM_TIMEOUT or GST_ELEM_NO_TIMEOUT.
gstreamer_inspect_to_file() {
  gitf_elem="$1"
  gitf_out="$2"
  [ -n "$gitf_elem" ] && [ -n "$gitf_out" ] || return "$GST_ELEM_MISSING"
  command -v "$GSTINSPECT" >/dev/null 2>&1 || return "$GST_ELEM_MISSING"

  gstreamer_run_bounded "$GST_PROBE_TIMEOUT" TERM "$GSTINSPECT" "$gitf_elem" \
    >"$gitf_out" 2>"$gitf_out.err"
  gitf_rc=$?
  if gstreamer_bounded_no_timeout "$gitf_rc"; then
    return "$GST_ELEM_NO_TIMEOUT"
  fi
  if gstreamer_bounded_timed_out "$gitf_rc"; then
    return "$GST_ELEM_TIMEOUT"
  fi
  [ "$gitf_rc" -eq 0 ] || return "$GST_ELEM_MISSING"
  return "$GST_ELEM_OK"
}

# gstreamer_inspect_detail <inspect-file> <field>
# Prints one "Factory Details" or "Plugin Details" value, for example Rank,
# Klass, Filename, Version or "Source module".
gstreamer_inspect_detail() {
  awk -v field="$2" '
    {
      line = $0
      sub(/^[ \t]+/, "", line)
      if (index(line, field) == 1) {
        rest = substr(line, length(field) + 1)
        if (rest ~ /^[ \t]/) {
          sub(/^[ \t]+/, "", rest)
          print rest
          exit
        }
      }
    }' "$1" 2>/dev/null
}

# gstreamer_inspect_pad_templates <inspect-file>
# Prints "<SRC|SINK> <name> <availability> <first-media-type>" for every pad
# template. The media type is "none" when the template lists no capabilities.
gstreamer_inspect_pad_templates() {
  awk '
    function flush() {
      if (dir != "") print dir, name, (avail == "" ? "unknown" : avail), (media == "" ? "none" : media)
      dir = ""; name = ""; avail = ""; media = ""; incaps = 0
    }
    /^Pad Templates:/ { inpads = 1; next }
    inpads && /^[A-Za-z]/ { flush(); inpads = 0 }
    !inpads { next }
    /^[ \t]+(SRC|SINK) template:/ {
      flush()
      dir = $1
      name = $3
      gsub(/\047/, "", name)
      next
    }
    /^[ \t]+Availability:/ { avail = $2; next }
    /^[ \t]+Capabilities:/ { incaps = 1; next }
    incaps && media == "" && /^[ \t]+[a-zA-Z-]+\/[a-zA-Z0-9.+-]+/ {
      media = $1
      next
    }
    incaps && /^[ \t]+(ANY|EMPTY)[ \t]*$/ && media == "" { media = $1; next }
    END { flush() }
  ' "$1" 2>/dev/null
}

# gstreamer_inspect_formats <inspect-file> <SRC|SINK>
# Prints the distinct raw video formats listed in the pad templates of one
# direction, one per line, in template order.
gstreamer_inspect_formats() {
  awk -v want="$2" '
    /^Pad Templates:/ { inpads = 1; next }
    inpads && /^[A-Za-z]/ { inpads = 0 }
    !inpads { next }
    /^[ \t]+(SRC|SINK) template:/ { dir = $1; next }
    dir == want && /format:/ {
      line = $0
      sub(/.*format:[ \t]*/, "", line)
      gsub(/[{}]/, "", line)
      gsub(/\(string\)/, "", line)
      n = split(line, parts, ",")
      for (i = 1; i <= n; i++) {
        f = parts[i]
        gsub(/[ \t]/, "", f)
        if (f != "" && !(f in seen)) { seen[f] = 1; print f }
      }
    }
  ' "$1" 2>/dev/null
}

# gstreamer_inspect_reason <inspect-file>
# Prints the first meaningful gst-inspect-1.0 message of a saved probe: the
# stderr file first ("No such element or plugin", a GLib critical or abort),
# then stdout. GLib aborts print a bare "**" line first, which is skipped.
gstreamer_inspect_reason() {
  for gir_file in "$1.err" "$1"; do
    [ -s "$gir_file" ] || continue
    gir_line=$(grep -v '^[* ]*$' "$gir_file" 2>/dev/null | head -n 1)
    if [ -n "$gir_line" ]; then
      printf '%s\n' "$gir_line"
      return 0
    fi
  done
  return 1
}

# gstreamer_inspect_property_names <inspect-file>
# Prints the names listed under "Element Properties", one per line, so a
# missing-property FAIL can show what the element does offer.
gstreamer_inspect_property_names() {
  awk '
    /^Element Properties:/ { inprops = 1; next }
    inprops && /^[A-Za-z]/ { inprops = 0 }
    # gst-inspect prints "  %-20s: ", so names of 20 or more characters
    # are followed by the colon without a space.
    inprops && /^  [a-zA-Z0-9_-]+[ \t]*:/ {
      name = $0
      sub(/^  /, "", name)
      sub(/[ \t]*:.*/, "", name)
      print name
    }
  ' "$1" 2>/dev/null
}

# gstreamer_inspect_has_property <inspect-file> <property>
# True when the element lists <property> under "Element Properties".
gstreamer_inspect_has_property() {
  gstreamer_inspect_property_names "$1" | grep -qxF -- "$2"
}

# gstreamer_inspect_enum_nicks <inspect-file> <property>
# Prints the nick of every value of an enum property, one per line, so a test
# can iterate over the settings this build actually offers (for example the
# qtivtransform engine or the qtimltflite delegate).
gstreamer_inspect_enum_nicks() {
  awk -v prop="$2" '
    /^Element Properties:/ { inprops = 1; next }
    inprops && /^[A-Za-z]/ { inprops = 0 }
    !inprops { next }
    /^  [a-zA-Z0-9_-]+[ \t]*:/ {
      name = $0
      sub(/^  /, "", name)
      sub(/[ \t]*:.*/, "", name)
      inside = (name == prop)
      next
    }
    inside && /^[ \t]+\([0-9-]+\):/ {
      line = $0
      sub(/^[ \t]+\([0-9-]+\):[ \t]*/, "", line)
      sub(/[ \t].*/, "", line)
      if (line != "") print line
    }
  ' "$1" 2>/dev/null
}

# gstreamer_blacklisted_plugins [name-regex]
# Prints plugin files GStreamer failed to load (gst-inspect-1.0 -b), optionally
# limited to names matching <name-regex>. A blacklisted plugin is one whose
# shared object exists but could not be loaded, usually a missing dependency.
gstreamer_blacklisted_plugins() {
  command -v "$GSTINSPECT" >/dev/null 2>&1 || return 1
  gbp_out=$(gstreamer_run_bounded "$GST_PROBE_TIMEOUT" TERM "$GSTINSPECT" -b 2>/dev/null)
  gbp_rc=$?
  [ "$gbp_rc" -eq 0 ] || return 1
  printf '%s\n' "$gbp_out" |
    awk -v re="${1:-.}" '
      /^Blacklisted files:/ { inlist = 1; next }
      /^Total count:/ { inlist = 0 }
      inlist && NF > 0 && $1 ~ re { print $1 }
    '
}

# gstreamer_plugin_files <name-glob>
# Prints GStreamer plugin shared objects matching <name-glob> found in
# GST_PLUGIN_PATH, GST_PLUGIN_SYSTEM_PATH and the usual system directories.
gstreamer_plugin_files() {
  gpf_glob="$1"
  gpf_dirs="${GST_PLUGIN_PATH:-}:${GST_PLUGIN_SYSTEM_PATH:-}:${GST_PLUGIN_SYSTEM_PATH_1_0:-}"
  gpf_dirs="$gpf_dirs:/usr/lib/gstreamer-1.0:/usr/lib64/gstreamer-1.0"
  gpf_dirs="$gpf_dirs:/usr/lib/aarch64-linux-gnu/gstreamer-1.0:/usr/local/lib/gstreamer-1.0"
  gpf_seen=""
  gpf_rest="$gpf_dirs:"
  while [ -n "$gpf_rest" ]; do
    gpf_dir=${gpf_rest%%:*}
    gpf_rest=${gpf_rest#*:}
    if [ -z "$gpf_dir" ] || [ ! -d "$gpf_dir" ]; then continue; fi
    case " $gpf_seen " in *" $gpf_dir "*) continue ;; esac
    gpf_seen="$gpf_seen $gpf_dir"
    for gpf_file in "$gpf_dir"/$gpf_glob; do
      [ -f "$gpf_file" ] && printf '%s\n' "$gpf_file"
    done
  done
}

# gstreamer_imsdk_ensure_elements <install 0|1> <package-set> <element>...
# Checks that every <element> is registered. When some are missing, <install>
# is 1 and lib_pkg_provider.sh is sourced, installs the IMSDK <package-set>
# (imsdk, imsdk-oss, imsdk-plugins or imsdk-plugins-oss, Debian and Ubuntu
# only) once and checks again. Sets GSTREAMER_ELEMENTS_MISSING to the
# space-separated missing elements and GSTREAMER_ELEMENTS_REASON to a
# message for the result line. Returns 0 when all are present, 1 when some
# are missing, 2 when the package installation failed, 3 when a probe timed
# out (the plugin hangs while loading) or could not be bounded (no
# timeout(1) with -s/-k), and 4 when the installation failed because the
# target has no network uplink (get_network_uplink_ipv4), so the missing
# elements cannot be provisioned on this target.
# shellcheck disable=SC2034 # GSTREAMER_ELEMENTS_REASON is read by the caller.
gstreamer_imsdk_ensure_elements() {
  giee_install="$1"
  giee_set="$2"
  shift 2
  giee_round=0
  while :; do
    GSTREAMER_ELEMENTS_MISSING=""
    GSTREAMER_ELEMENTS_REASON=""
    for giee_elem in "$@"; do
      has_element "$giee_elem"
      giee_probe=$?
      [ "$giee_probe" -eq 0 ] && continue
      if gstreamer_probe_unhealthy "$giee_probe"; then
        # A hanging or refused probe is not an absent element, installing
        # packages cannot fix it and SKIP would hide it.
        GSTREAMER_ELEMENTS_REASON="gst-inspect-1.0 $giee_elem did not complete ($(gstreamer_probe_reason "$giee_probe"))"
        if [ "$giee_probe" -eq "$GST_ELEM_NO_TIMEOUT" ]; then
          GSTREAMER_ELEMENTS_REASON="$GSTREAMER_ELEMENTS_REASON: provide coreutils timeout or a BusyBox timeout with -k"
        else
          GSTREAMER_ELEMENTS_REASON="$GSTREAMER_ELEMENTS_REASON, the plugin hangs or fails while loading"
        fi
        return 3
      fi
      GSTREAMER_ELEMENTS_MISSING="$GSTREAMER_ELEMENTS_MISSING $giee_elem"
    done
    GSTREAMER_ELEMENTS_MISSING=${GSTREAMER_ELEMENTS_MISSING# }
    [ -z "$GSTREAMER_ELEMENTS_MISSING" ] && return 0
    GSTREAMER_ELEMENTS_REASON="GStreamer elements not installed: $GSTREAMER_ELEMENTS_MISSING"
    if [ "$giee_round" -eq 1 ] || [ "$giee_install" != 1 ] ||
       ! command -v pkg_ensure_imsdk_package_set >/dev/null 2>&1; then
      return 1
    fi
    giee_round=1
    log_info "Missing elements: $GSTREAMER_ELEMENTS_MISSING, trying IMSDK package set $giee_set (Debian/Ubuntu only)"
    pkg_ensure_imsdk_package_set "$giee_set"
    giee_rc=$?
    log_info "pkg_ensure_imsdk_package_set $giee_set returned $giee_rc (0 installed, 2 not applicable on this OS)"
    if [ "$giee_rc" -eq 1 ]; then
      # Without an uplink the provider cannot reach any repository, so the
      # image (which does not ship the elements) cannot be completed here.
      # An installation that fails with the network up stays a failure.
      if command -v get_network_uplink_ipv4 >/dev/null 2>&1 && ! get_network_uplink_ipv4 >/dev/null 2>&1; then
        GSTREAMER_ELEMENTS_REASON="GStreamer elements not installed: $GSTREAMER_ELEMENTS_MISSING, this image does not ship them and the IMSDK package set $giee_set cannot be installed because the target has no network uplink with a usable IPv4 address"
        return 4
      fi
      GSTREAMER_ELEMENTS_REASON="Installing the IMSDK package set $giee_set failed with the network up, see the package provider log above"
      return 2
    fi
    gstreamer_reset_element_cache
  done
}

# gstreamer_need_elements <install-hint> <element>...
# Finishes the test unless every <element> is registered: SKIP naming the
# missing elements and <install-hint> when some are not installed, FAIL when
# a probe hangs. Returns 0 when all are present. Nothing is installed, use
# gstreamer_imsdk_ensure_elements for IMSDK elements.
gstreamer_need_elements() {
  gne_hint="$1"
  shift
  gstreamer_imsdk_ensure_elements 0 - "$@"
  case $? in
    0) return 0 ;;
    1) test_result_finish SKIP "Elements missing: $GSTREAMER_ELEMENTS_MISSING, $gne_hint" ;;
    *) test_result_finish FAIL "$GSTREAMER_ELEMENTS_REASON" ;;
  esac
}

# gstreamer_imsdk_element_ready <element> <install 0|1> <inspect-file> <engine> <sink-formats> <src-formats>
# Readiness of one IMSDK element for a functional test: installs it through
# gstreamer_imsdk_ensure_elements (package set imsdk-plugins-oss) when
# missing, writes its gst-inspect-1.0 output to <inspect-file>, then checks
# that a non-empty <engine> is one of the engine values this build offers and
# that every format in the space-separated <sink-formats> and <src-formats>
# is in the element's SINK and SRC pad templates. Sets
# GSTREAMER_ELEMENT_ENGINES to the offered engine values and
# GSTREAMER_READY_REASON to the decisive evidence. Returns 0 when ready,
# 1 when the element is not installed (or cannot be installed because the
# target has no network uplink), 2 when installing it failed, 3 when
# gst-inspect-1.0 failed, 4 when the engine is not built, 5 when a format
# is not in the pad templates and 6 when the element probe hangs. After a
# hang it rescans the registry into <inspect-file>.registry-scan.log and logs
# the plugin file the scanner never answered for (gstreamer_registry_scan_report). A ready
# element logs the GPU and display state (gstreamer_imsdk_gpu_state), with
# the GLES renderer of a one-frame pipeline when it is qtivtransform and
# offers the gles engine, into <inspect-file>.gpu-state.log.
# shellcheck disable=SC2034 # GSTREAMER_* results are read by the caller.
gstreamer_imsdk_element_ready() {
  GSTREAMER_READY_REASON=""
  GSTREAMER_ELEMENT_ENGINES=""
  gstreamer_imsdk_ensure_elements "$2" imsdk-plugins-oss "$1"
  gier_rc=$?
  if [ "$gier_rc" -eq 1 ]; then
    GSTREAMER_READY_REASON="GStreamer element $1 is not installed, use qcom-multimedia-image (gst-plugins-imsdk-oss) or install gstreamer1.0-plugins-qimsdk-oss"
    return 1
  fi
  if [ "$gier_rc" -eq 4 ]; then
    GSTREAMER_READY_REASON="$GSTREAMER_ELEMENTS_REASON"
    return 1
  fi
  if [ "$gier_rc" -eq 2 ]; then
    GSTREAMER_READY_REASON="Installing the IMSDK package set imsdk-plugins-oss for $1 failed with the network up, see the package provider log above"
    return 2
  fi
  if [ "$gier_rc" -eq 3 ]; then
    GSTREAMER_READY_REASON="$GSTREAMER_ELEMENTS_REASON"
    # Rescan the registry with plugin-loading debug to name the plugin file
    # that does not finish loading. A scan that completes puts the hang in
    # the element itself.
    if gstreamer_registry_scan "$3.registry-scan.log"; then
      GSTREAMER_READY_REASON="$GSTREAMER_READY_REASON (the registry scan completes, so $1 itself hangs while it is inspected)"
    else
      gstreamer_registry_scan_report "$3.registry-scan.log" 20
      GSTREAMER_READY_REASON="$GSTREAMER_READY_REASON; $GSTREAMER_REGISTRY_REASON"
    fi
    return 6
  fi
  if ! gstreamer_inspect_to_file "$1" "$3"; then
    GSTREAMER_READY_REASON="gst-inspect-1.0 $1 did not complete, see $3"
    return 3
  fi
  GSTREAMER_ELEMENT_ENGINES=$(gstreamer_inspect_enum_nicks "$3" engine | tr '\n' ' ')
  gier_sink=" $(gstreamer_inspect_formats "$3" SINK | tr '\n' ' ') "
  gier_src=" $(gstreamer_inspect_formats "$3" SRC | tr '\n' ' ') "
  log_info "$1 engines: ${GSTREAMER_ELEMENT_ENGINES:-not listed}"
  log_info "$1 SINK formats:$gier_sink"
  log_info "$1 SRC formats:$gier_src"
  if [ -n "$4" ]; then
    case " $GSTREAMER_ELEMENT_ENGINES " in
      *" $4 "*) ;;
      *)
        GSTREAMER_READY_REASON="$1 on this image is built without engine '$4' (offers: ${GSTREAMER_ELEMENT_ENGINES:-none}), choose one of those"
        return 4
        ;;
    esac
  fi
  for gier_fmt in $5; do
    case "$gier_sink" in
      *" $gier_fmt "*) ;;
      *) GSTREAMER_READY_REASON="$gier_fmt is not in the $1 SINK template"; return 5 ;;
    esac
  done
  for gier_fmt in $6; do
    case "$gier_src" in
      *" $gier_fmt "*) ;;
      *) GSTREAMER_READY_REASON="$gier_fmt is not in the $1 SRC template"; return 5 ;;
    esac
  done
  gier_probe=""
  if [ "$1" = qtivtransform ]; then
    case " $GSTREAMER_ELEMENT_ENGINES " in
      *" gles "*)
        gier_probe="videotestsrc num-buffers=1 ! video/x-raw,format=NV12,width=320,height=240 ! qtivtransform engine=gles ! video/x-raw,format=RGBA ! fakesink"
        ;;
    esac
  fi
  gstreamer_imsdk_gpu_state "$3.gpu-state.log" "$gier_probe"
  return 0
}

# gstreamer_converter_engine_errors <log> [<max>]
# Prints up to <max> (default 5) ERROR and WARN lines of the IMSDK
# video-converter-engine debug category from a pipeline log written with
# GST_DEBUG=video-converter-engine:2 or higher, such as "Failed to open
# FastCV library, error: ...". These name why a requested engine could not
# be created, which the pipeline error alone ("Internal data stream error")
# does not. Prints nothing when there are none. Always returns 0.
gstreamer_converter_engine_errors() {
  grep -E '(ERROR|WARN)[[:space:]]+video-converter-engine[[:space:]]' "$1" 2>/dev/null |
    sed 's/^.*video-converter-engine[[:space:]]*//' | head -n "${2:-5}"
  return 0
}

# gstreamer_imsdk_gpu_state <log> [<probe-pipeline>]
# Logs the GPU and display state that the GLES converter engine of the IMSDK
# elements depends on: the /dev/dri nodes, /dev/kgsl-3d0, whether weston is
# active and the current-boot kernel lines of the DRM core, the msm display
# driver and the lt9611 HDMI bridge. With <probe-pipeline> it runs that
# one-frame pipeline with video-converter-engine debug into <log> and logs
# the vendor and renderer the GLES converter reports, or the first lines of
# its failure. A converter engine that cannot be created, or a GLES that
# renders in software, is then visible on the console. It sets no verdict
# and always returns 0.
gstreamer_imsdk_gpu_state() {
  gigs_nodes=""
  for gigs_node in /dev/dri/*; do
    [ -e "$gigs_node" ] && gigs_nodes="$gigs_nodes ${gigs_node#/dev/dri/}"
  done
  log_info "GPU state: /dev/dri:${gigs_nodes:- none}, /dev/kgsl-3d0: $([ -e /dev/kgsl-3d0 ] && echo present || echo absent)"
  if command -v systemctl >/dev/null 2>&1; then
    log_info "GPU state: weston is $(systemctl is-active weston 2>/dev/null | head -n 1)"
  fi
  get_kernel_log 2>/dev/null | grep -E 'lt9611|msm_dpu|\[drm\]' | head -n 10 | sed 's/^/[gpu-state] /'
  [ -n "$2" ] || return 0
  (
    GST_DEBUG="${GST_DEBUG:+$GST_DEBUG,}video-converter-engine:4"
    GST_DEBUG_NO_COLOR=1
    export GST_DEBUG GST_DEBUG_NO_COLOR
    gstreamer_run_finite_pipeline 20 "$1" "$2"
  ) >/dev/null 2>&1
  gigs_gles=$(grep -m 1 'Created GLES Converter' "$1" 2>/dev/null | sed 's/.*Created GLES Converter [^ ]* - //')
  if [ -z "$gigs_gles" ]; then
    log_warn "GPU state: the GLES converter was not created for one frame, see $1"
    grep -m 4 -i -E 'egl|engine != NULL|Failed to create|ERROR' "$1" 2>/dev/null | sed 's/^/[gpu-state] /'
    return 0
  fi
  log_info "GPU state: GLES converter $gigs_gles"
  case "$gigs_gles" in
    *llvmpipe*|*softpipe*|*swrast*)
      log_warn "GPU state: GLES renders in software ($gigs_gles), not on the GPU"
      ;;
  esac
  return 0
}

# ==================== Pipeline log parsing and raw frame checks ====================

# gstreamer_log_first_error <log>
# Prints the first bus error, negotiation failure or crash that a
# gst-launch-1.0 log reports, empty when there is none. GL and EGL loader
# warnings are not matched because they do not stop a pipeline.
gstreamer_log_first_error() {
  grep -m 1 -E '^ERROR:|^WARNING: erroneous pipeline|ERROR: from element|not-negotiated|Segmentation fault|Caught SIG' "$1" 2>/dev/null
}

# gstreamer_run_finite_pipeline <timeout> <log> <pipeline>
# Runs a pipeline that ends by itself (num-buffers) with gst-launch-1.0
# GSTLAUNCHFLAGS, bounded by <timeout> seconds, and writes its output to
# <log>. Element properties must not contain spaces because the pipeline is
# split into words. Returns 0 when gst-launch-1.0 exited 0, reached EOS and
# logged no bus error, negotiation failure or crash. Otherwise returns 1 and sets GSTREAMER_RUN_REASON to the
# decisive evidence (timeout, exit status, first error line).
# shellcheck disable=SC2034 # GSTREAMER_RUN_REASON is read by the caller.
gstreamer_run_finite_pipeline() {
  GSTREAMER_RUN_REASON=""
  gstreamer_run_gstlaunch_timeout "$1" "$3" >"$2" 2>&1
  grfp_rc=$?
  grfp_err=$(gstreamer_log_first_error "$2")
  if gstreamer_bounded_timed_out "$grfp_rc"; then
    GSTREAMER_RUN_REASON="did not finish within $1s (hung or too slow)${grfp_err:+, $grfp_err}"
    return 1
  fi
  if [ "$grfp_rc" -ne 0 ]; then
    GSTREAMER_RUN_REASON="gst-launch-1.0 exited $grfp_rc${grfp_err:+, $grfp_err}"
    return 1
  fi
  # gst-launch-1.0 exits non-zero on a bus error or crash. Only explicit bus
  # errors are checked here, loader warnings from GL/EGL drivers are not
  # pipeline failures.
  if [ -n "$grfp_err" ]; then
    GSTREAMER_RUN_REASON="exited 0 but logged: $grfp_err"
    return 1
  fi
  if ! grep -q 'Got EOS from element' "$2" 2>/dev/null; then
    GSTREAMER_RUN_REASON="exited 0 without reaching EOS"
    return 1
  fi
  return 0
}

# gstreamer_log_pad_caps <log> <element-name> <pad>
# Prints the caps that gst-launch-1.0 -v last reported for <pad> of the
# element instance named <element-name>, empty when that pad never negotiated.
gstreamer_log_pad_caps() {
  grep -E "[:/][A-Za-z0-9_]+:$2\\.Gst[A-Za-z]*Pad:$3: caps = " "$1" 2>/dev/null |
    tail -n 1 | sed 's/.*: caps = //'
}

# gstreamer_caps_field <caps> <field>
# Prints the value of <field> in a serialized caps string, without the type
# prefix and quotes, empty when the field is absent.
gstreamer_caps_field() {
  printf '%s\n' "$1" | tr ',' '\n' |
    sed -n "s/^ *$2=([a-zA-Z]*)\\(.*\\)\$/\\1/p" | head -n 1 | tr -d '"'
}

# gstreamer_log_buffer_count <log> <element-name>
# Prints how many buffers passed the identity or fakesink instance named
# <element-name> with silent=false, counted from its per-buffer
# "last-message = chain" lines in a gst-launch-1.0 -v log.
gstreamer_log_buffer_count() {
  grep -c -E "[:/][A-Za-z0-9_]+:$2: last-message = chain" "$1" 2>/dev/null || true
}

# gstreamer_log_fps_stat <log> <rendered|dropped|current|average>
# Prints the last value of one fpsdisplaysink statistic from a
# gst-launch-1.0 -v log, empty when the sink published no statistic.
gstreamer_log_fps_stat() {
  grep -E 'last-message = rendered: *[0-9]+' "$1" 2>/dev/null | tail -n 1 |
    sed -n "s/.*[ ,]$2: *\\([0-9][0-9.]*\\).*/\\1/p"
}

# gstreamer_raw_frame_count <file> <frame-bytes>
# Prints the number of complete frames of <frame-bytes> in a raw capture.
# Returns 1 when the file is missing or empty, or its size is not a whole
# number of frames (a short or padded frame was written).
gstreamer_raw_frame_count() {
  grfc_size=$(gstreamer_file_size_bytes "$1") || return 1
  is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
  printf '%s\n' $((grfc_size / $2))
  [ "$grfc_size" -gt 0 ] && [ $((grfc_size % $2)) -eq 0 ]
}

# gstreamer_raw_frame_extract <file> <index|last> <frame-bytes> <out>
# Writes frame <index> (0-based) of a raw capture to <out>. Returns 1 when
# the capture does not hold that complete frame.
gstreamer_raw_frame_extract() {
  grfe_count=$(gstreamer_raw_frame_count "$1" "$3")
  [ "${grfe_count:-0}" -gt 0 ] 2>/dev/null || return 1
  grfe_index="$2"
  [ "$grfe_index" = last ] && grfe_index=$((grfe_count - 1))
  is_unsigned_number "$grfe_index" && [ "$grfe_index" -lt "$grfe_count" ] || return 1
  dd if="$1" of="$4" bs="$3" skip="$grfe_index" count=1 2>/dev/null || return 1
  [ "$(gstreamer_file_size_bytes "$4")" = "$3" ]
}

# gstreamer_raw_frame_mad <file-a> <index-a> <file-b> <index-b> <frame-bytes>
# Prints the mean absolute difference per byte (0 to 255, three decimals)
# between frame <index-a> of <file-a> and frame <index-b> of <file-b>, raw
# captures of the same format and size. Indexes are 0-based or "last".
# Scratch files are written next to <file-a>. Uses cmp -l, or od when cmp is
# not installed. Returns 1 when a frame is missing or no comparison tool runs.
gstreamer_raw_frame_mad() {
  grfm_a="$1.mad-a.$$"
  grfm_b="$1.mad-b.$$"
  grfm_rc=1
  if gstreamer_raw_frame_extract "$1" "$2" "$5" "$grfm_a" &&
     gstreamer_raw_frame_extract "$3" "$4" "$5" "$grfm_b"; then
    if command -v cmp >/dev/null 2>&1; then
      # cmp -l prints the 1-based offset and both differing bytes in octal.
      cmp -l "$grfm_a" "$grfm_b" 2>/dev/null | awk -v n="$5" '
        function oct(s,  i, v) { v = 0; for (i = 1; i <= length(s); i++) v = v * 8 + substr(s, i, 1); return v }
        { d = oct($2) - oct($3); s += (d < 0) ? -d : d }
        END { printf "%.3f\n", s / n }'
      grfm_rc=0
    elif command -v od >/dev/null 2>&1; then
      od -An -v -tu1 "$grfm_a" | tr -s ' \t' '\n' | grep . >"$grfm_a.u8" &&
        od -An -v -tu1 "$grfm_b" | tr -s ' \t' '\n' | grep . >"$grfm_b.u8" &&
        paste -d ' ' "$grfm_a.u8" "$grfm_b.u8" | awk -v n="$5" '
          { d = $1 - $2; s += (d < 0) ? -d : d }
          END { printf "%.3f\n", s / n }' &&
        grfm_rc=0
      rm -f "$grfm_a.u8" "$grfm_b.u8"
    fi
  fi
  rm -f "$grfm_a" "$grfm_b"
  return "$grfm_rc"
}

# gstreamer_raw_capture_matches <capture> <reference> <control> <frame-bytes> <frames> <max-mad>
# Checks a raw capture of <frames> frames against a one-frame <reference>
# of the same format and size: the capture must hold exactly <frames>
# complete frames, and its first and last frames must differ from the
# reference by a mean absolute byte difference of at most <max-mad> and be
# closer to the reference than to the one-frame <control>, a wrong but
# plausible output. Logs the frame count and every difference. Returns 0 on a
# match, 1 for a wrong frame count, 2 for wrong content and 3 when the frames
# cannot be compared, with GSTREAMER_MATCH_REASON set to the evidence. A
# capture of exactly <frames> frames that are each larger than <frame-bytes>
# is reported as padded frames or a wider pixel format.
# shellcheck disable=SC2034 # GSTREAMER_MATCH_REASON is read by the caller.
gstreamer_raw_capture_matches() {
  GSTREAMER_MATCH_REASON=""
  grcm_count=$(gstreamer_raw_frame_count "$1" "$4")
  grcm_whole=$?
  log_info "frames written=${grcm_count:-0} expected=$5 ($(gstreamer_file_size_bytes "$1") bytes, $4 per frame)"
  if [ "$grcm_whole" -ne 0 ] || [ "$grcm_count" != "$5" ]; then
    GSTREAMER_MATCH_REASON="capture holds ${grcm_count:-0} complete frames of $4 bytes, expected $5"
    # A capture of exactly <frames> larger frames means frames were not
    # added: each one kept the row or plane padding of the producer's buffer
    # (a stride the sink, which takes no GstVideoMeta, cannot remove) or has
    # more bytes per pixel than its caps state.
    grcm_size=$(gstreamer_file_size_bytes "$1")
    if is_unsigned_number "$grcm_size" && is_unsigned_number "$5" && [ "$5" -gt 0 ] &&
       [ $((grcm_size % $5)) -eq 0 ] && [ $((grcm_size / $5)) -gt "$4" ]; then
      GSTREAMER_MATCH_REASON="$GSTREAMER_MATCH_REASON: the file is exactly $5 frames of $((grcm_size / $5)) bytes, so every frame carries padded rows or planes that the element wrote although the sink negotiated no GstVideoMeta, or more bytes per pixel than its caps state"
    fi
    return 1
  fi
  for grcm_index in 0 last; do
    grcm_mad=$(gstreamer_raw_frame_mad "$1" "$grcm_index" "$2" 0 "$4")
    grcm_ctl=$(gstreamer_raw_frame_mad "$1" "$grcm_index" "$3" 0 "$4")
    log_info "frame $grcm_index: difference to reference=${grcm_mad:-n/a} to control=${grcm_ctl:-n/a} (limit $6)"
    if [ -z "$grcm_mad" ] || [ -z "$grcm_ctl" ]; then
      GSTREAMER_MATCH_REASON="frame $grcm_index could not be compared, cmp or od is required"
      return 3
    fi
    if ! numeric_compare "$grcm_mad" le "$6" || ! numeric_compare "$grcm_mad" lt "$grcm_ctl"; then
      GSTREAMER_MATCH_REASON="frame $grcm_index differs from the reference (difference $grcm_mad, limit $6, control $grcm_ctl)"
      return 2
    fi
  done
  return 0
}

# gstreamer_raw_reference_pair <timeout> <dir> <id> <source> <ref-chain> <ctl-chain> <frame-bytes> <max-mad>
# Writes one software reference frame <dir>/<id>.ref.bgr and one negative
# control frame <dir>/<id>.control.bgr by running the one-buffer <source>
# through <ref-chain> and <ctl-chain> and converting to packed BGR. The two
# must differ by more than 4 x <max-mad>, otherwise a content check could not
# tell the expected output from the wrong one. Sets GSTREAMER_REFERENCE_REASON.
# Returns 0 when the pair is usable, 1 when a pipeline failed, 2 when the
# reference and control are too similar.
# shellcheck disable=SC2034 # GSTREAMER_REFERENCE_REASON is read by the caller.
gstreamer_raw_reference_pair() {
  GSTREAMER_REFERENCE_REASON=""
  grrp_bgr="videoconvert ! video/x-raw,format=BGR"
  if ! gstreamer_run_finite_pipeline "$1" "$2/$3.ref.log" "$4 ! $5 ! $grrp_bgr ! filesink location=$2/$3.ref.bgr"; then
    GSTREAMER_REFERENCE_REASON="software reference pipeline failed ($GSTREAMER_RUN_REASON), see $2/$3.ref.log"
    return 1
  fi
  if ! gstreamer_run_finite_pipeline "$1" "$2/$3.control.log" "$4 ! $6 ! $grrp_bgr ! filesink location=$2/$3.control.bgr"; then
    GSTREAMER_REFERENCE_REASON="software control pipeline failed ($GSTREAMER_RUN_REASON), see $2/$3.control.log"
    return 1
  fi
  grrp_mad=$(gstreamer_raw_frame_mad "$2/$3.ref.bgr" 0 "$2/$3.control.bgr" 0 "$7")
  grrp_min=$(awk -v t="$8" 'BEGIN { print t * 4 }')
  log_info "$3: reference vs control difference=${grrp_mad:-n/a} (must exceed $grrp_min)"
  if ! numeric_compare "${grrp_mad:-x}" gt "$grrp_min"; then
    GSTREAMER_REFERENCE_REASON="the source cannot tell the reference from the control (difference ${grrp_mad:-n/a}, needs more than $grrp_min), choose an asymmetric static videotestsrc pattern such as smpte-rp-219"
    return 2
  fi
  return 0
}

# gstreamer_log_caps_expect <log> <element-name> <pad> <width> <height> <format>
# Checks the caps that gst-launch-1.0 -v last reported for <pad> of
# <element-name>. Sets GSTREAMER_CAPS to them and GSTREAMER_CAPS_REASON when
# the width, height or format differ. Returns 0 when all three match.
# shellcheck disable=SC2034 # GSTREAMER_CAPS and GSTREAMER_CAPS_REASON are read by the caller.
gstreamer_log_caps_expect() {
  GSTREAMER_CAPS_REASON=""
  GSTREAMER_CAPS=$(gstreamer_log_pad_caps "$1" "$2" "$3")
  glce_w=$(gstreamer_caps_field "$GSTREAMER_CAPS" width)
  glce_h=$(gstreamer_caps_field "$GSTREAMER_CAPS" height)
  glce_f=$(gstreamer_caps_field "$GSTREAMER_CAPS" format)
  if [ "$glce_w" != "$4" ] || [ "$glce_h" != "$5" ] || [ "$glce_f" != "$6" ]; then
    GSTREAMER_CAPS_REASON="negotiated ${glce_w:-?}x${glce_h:-?} ${glce_f:-?}, expected ${4}x${5} $6"
    return 1
  fi
  return 0
}

# gstreamer_vtransform_operation <operation> <width> <height>
# One qtivtransform operation on a <width>x<height> input, shared by the
# concurrency and stability tests: rotate (90CW, RGBA), flip (horizontal,
# NV12), scale-convert (NV12 to RGBA at half size) or crop (centre quarter,
# NV12). Sets VT_OP_FORMAT (input format), VT_OP_PROPS (qtivtransform
# properties), VT_OP_OUT_CAPS, VT_OP_W, VT_OP_H and VT_OP_OUT_FORMAT (the
# expected output), VT_OP_REF and VT_OP_CTL (software reference and negative
# control chains). Returns 1 for an unknown operation.
# shellcheck disable=SC2034 # The VT_OP_* values are read by the caller.
gstreamer_vtransform_operation() {
  gvo_hw=$(($2 / 2))
  gvo_hh=$(($3 / 2))
  gvo_cx=$(($2 / 4))
  gvo_cy=$(($3 / 4))
  case "$1" in
    rotate)
      VT_OP_FORMAT=RGBA; VT_OP_PROPS="rotate=90CW"; VT_OP_OUT_CAPS="video/x-raw,format=RGBA"
      VT_OP_W=$3; VT_OP_H=$2; VT_OP_OUT_FORMAT=RGBA
      VT_OP_REF="videoflip method=clockwise"; VT_OP_CTL="videoflip method=counterclockwise" ;;
    flip)
      VT_OP_FORMAT=NV12; VT_OP_PROPS="flip-horizontal=true"; VT_OP_OUT_CAPS="video/x-raw,format=NV12"
      VT_OP_W=$2; VT_OP_H=$3; VT_OP_OUT_FORMAT=NV12
      VT_OP_REF="videoflip method=horizontal-flip"; VT_OP_CTL="videoflip method=vertical-flip" ;;
    scale-convert)
      VT_OP_FORMAT=NV12; VT_OP_PROPS=""; VT_OP_OUT_CAPS="video/x-raw,format=RGBA,width=$gvo_hw,height=$gvo_hh"
      VT_OP_W=$gvo_hw; VT_OP_H=$gvo_hh; VT_OP_OUT_FORMAT=RGBA
      VT_OP_REF="videoconvert ! videoscale ! video/x-raw,format=RGBA,width=$gvo_hw,height=$gvo_hh"
      VT_OP_CTL="videoflip method=horizontal-flip ! $VT_OP_REF" ;;
    crop)
      VT_OP_FORMAT=NV12; VT_OP_PROPS="crop=<$gvo_cx,$gvo_cy,$gvo_hw,$gvo_hh>"; VT_OP_OUT_CAPS="video/x-raw,format=NV12,width=$gvo_hw,height=$gvo_hh"
      VT_OP_W=$gvo_hw; VT_OP_H=$gvo_hh; VT_OP_OUT_FORMAT=NV12
      VT_OP_REF="videocrop left=$gvo_cx top=$gvo_cy right=$gvo_cx bottom=$gvo_cy"
      VT_OP_CTL="videocrop left=$((gvo_cx + 32)) top=$gvo_cy right=$((gvo_cx - 32)) bottom=$gvo_cy" ;;
    *) return 1 ;;
  esac
  return 0
}

# gstreamer_kernel_window_faults <mark> <out-dir> <what> [module-ere]
# Checks the kernel log written since kernel_log_mark printed <mark> for
# faults of the GPU and dma-buf paths that GStreamer hardware elements use,
# or of the drivers matched by [module-ere] when it is given:
# msm/KGSL GPU fault, page-fault and hang reports (gpu_kernel_log_faults from
# lib_display.sh, when sourced) and oops, BUG and WARNING blocks attributed to
# the GPU, GEM or dma-buf code or [module-ere] (kernel_fault_report, which logs faults of
# other drivers as a warning without counting them). The window is saved as
# <out-dir>/kernel_window.log. Returns 0 when a fault was found, with
# GSTREAMER_FAULT_REASON set to the first fault line, 1 when the window is
# clean and 2 when the kernel log is unavailable.
# shellcheck disable=SC2034 # GSTREAMER_FAULT_REASON is read by the caller.
gstreamer_kernel_window_faults() {
  GSTREAMER_FAULT_REASON=""
  gkwf_window="$2/kernel_window.log"
  if [ -z "$1" ] || ! kernel_log_since "$1" "$gkwf_window"; then
    return 2
  fi
  gkwf_gpu=""
  if command -v gpu_kernel_log_faults >/dev/null 2>&1; then
    gkwf_gpu=$(gpu_kernel_log_faults "$gkwf_window" | head -n 40)
  fi
  if [ -n "$gkwf_gpu" ]; then
    printf '%s\n' "$gkwf_gpu" | sed 's/^/[GPU-FAULT] /'
    GSTREAMER_FAULT_REASON="GPU fault logged during $3: $(printf '%s\n' "$gkwf_gpu" | head -n 1 | cut -c1-200)"
    return 0
  fi
  gkwf_ere=${4:-'msm_gpu|adreno|a[2-8]xx_|msm_gem|kgsl|dma_buf|dma-buf|dma_heap'}
  kernel_fault_report "$gkwf_window" "$gkwf_ere" "$2" "$3"
  gkwf_rc=$?
  if [ "$gkwf_rc" -eq 0 ]; then
    GSTREAMER_FAULT_REASON="kernel fault in the exercised driver path during $3: $(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$2/kernel-faults.log" 2>/dev/null | cut -c1-200)"
    return 0
  fi
  [ "$gkwf_rc" -eq 2 ] && return 2
  return 1
}

# gstreamer_run_live_pipeline <seconds> <log> <pipeline>
# Runs a live pipeline (one that never ends by itself, such as a camera
# source) for <seconds>, then interrupts it so that gst-launch-1.0 -e drains
# it to EOS. Returns 0 when the pipeline ran for the whole time, stopped on
# the interrupt, reached EOS and logged no error. Sets GSTREAMER_RUN_REASON.
# shellcheck disable=SC2034 # GSTREAMER_RUN_REASON is read by the caller.
gstreamer_run_live_pipeline() {
  GSTREAMER_RUN_REASON=""
  gstreamer_run_gstlaunch_timeout "$1" "$3" >"$2" 2>&1
  grlp_rc=$?
  grlp_err=$(gstreamer_log_first_error "$2")
  if ! gstreamer_bounded_timed_out "$grlp_rc"; then
    GSTREAMER_RUN_REASON="gst-launch-1.0 stopped by itself with exit $grlp_rc before the ${1}s run ended${grlp_err:+, $grlp_err}"
    return 1
  fi
  if [ "${GST_BOUNDED_RAW_RC:-}" != "124" ]; then
    GSTREAMER_RUN_REASON="did not stop within ${GST_KILL_GRACE}s of the interrupt and was killed (exit ${GST_BOUNDED_RAW_RC:-unknown})${grlp_err:+, $grlp_err}"
    return 1
  fi
  if [ -n "$grlp_err" ]; then
    GSTREAMER_RUN_REASON="logged: $grlp_err"
    return 1
  fi
  if ! grep -q 'Got EOS from element' "$2" 2>/dev/null; then
    GSTREAMER_RUN_REASON="did not drain to EOS after the interrupt"
    return 1
  fi
  return 0
}

# gstreamer_log_stream_stats <log> <element-name>
# Reads the buffers that "identity name=<element-name> silent=false" reported
# in a gst-launch-1.0 -v log. Sets GSTREAMER_STREAM_FRAMES (buffers seen),
# GSTREAMER_STREAM_FPS (rate from the first and last buffer timestamps),
# GSTREAMER_STREAM_MAX_GAP_MS (largest step between consecutive timestamps)
# and GSTREAMER_STREAM_MIN_BYTES (smallest buffer). Returns 1 when fewer than
# two timestamped buffers were seen, the rate is then 0.
# shellcheck disable=SC2034 # The GSTREAMER_STREAM_* values are read by the caller.
gstreamer_log_stream_stats() {
  glss_out=$(grep -E "[:/][A-Za-z0-9_]+:$2: last-message = chain" "$1" 2>/dev/null | awk '
    {
      n++
      if (match($0, /\([0-9]+ bytes/)) {
        b = substr($0, RSTART + 1, RLENGTH - 7) + 0
        if (minb == "" || b < minb) minb = b
      }
      if (match($0, /pts: [0-9]+:[0-9]+:[0-9.]+/)) {
        split(substr($0, RSTART + 5, RLENGTH - 5), t, ":")
        p = t[1] * 3600 + t[2] * 60 + t[3]
        if (np > 0) { g = p - last; if (g > maxg) maxg = g } else first = p
        last = p
        np++
      }
    }
    END {
      fps = (np > 1 && last > first) ? (np - 1) / (last - first) : 0
      printf "%d %.3f %.1f %d %d\n", n, fps, maxg * 1000, minb, np
    }')
  # shellcheck disable=SC2086 # glss_out is five numbers produced above.
  set -- $glss_out
  GSTREAMER_STREAM_FRAMES=${1:-0}
  GSTREAMER_STREAM_FPS=${2:-0}
  GSTREAMER_STREAM_MAX_GAP_MS=${3:-0}
  GSTREAMER_STREAM_MIN_BYTES=${4:-0}
  [ "${5:-0}" -ge 2 ]
}

# CAMX request manager device that the camera service unit requires.
GSTREAMER_QMMF_DEVICE=/dev/cam_req_mgr

# gstreamer_qmmf_server_identity <scratch-file>
# Sets GSTREAMER_QMMF_IDENTITY to "MainPID=<pid> NRestarts=<n>" of the camera
# service unit GSTREAMER_QMMF_SERVER, read with a bounded systemctl show into
# <scratch-file>, so a crash that systemd restarts can be detected.
# Returns 1 when the main PID could not be read (show failed or timed out,
# or no main process), the value is then not an identity.
# shellcheck disable=SC2034 # GSTREAMER_QMMF_IDENTITY is read by the caller.
gstreamer_qmmf_server_identity() {
  systemd_service_show "$GSTREAMER_QMMF_SERVER" "$1" 10 --property=MainPID --property=NRestarts >/dev/null 2>&1
  gqsi_pid=$(sed -n 's/^MainPID=//p' "$1" 2>/dev/null | head -n 1)
  GSTREAMER_QMMF_IDENTITY="MainPID=$gqsi_pid NRestarts=$(sed -n 's/^NRestarts=//p' "$1" 2>/dev/null | head -n 1)"
  case "$gqsi_pid" in
    ''|0) return 1 ;;
  esac
  return 0
}

# gstreamer_qmmf_server_healthy <server-socket>
# Checks after a test run that the camera service is still the process
# gstreamer_qmmf_camera_ready found (same main PID and restart count, not
# checked with a warning when systemctl show fails) and that
# <server-socket> is still listening. Sets GSTREAMER_SERVER_REASON.
# Returns 0 when healthy, 1 when it restarted or stopped listening.
# shellcheck disable=SC2034 # GSTREAMER_SERVER_REASON is read by the caller.
gstreamer_qmmf_server_healthy() {
  GSTREAMER_SERVER_REASON=""
  gqsh_now=""
  if [ -z "$GSTREAMER_QMMF_SERVER_IDENTITY" ]; then
    log_warn "The main PID of $GSTREAMER_QMMF_SERVER was not readable before the run, a restart during the run is not checked"
  elif gstreamer_qmmf_server_identity "$GSTREAMER_QMMF_IDENTITY_FILE"; then
    gqsh_now=$GSTREAMER_QMMF_IDENTITY
    log_info "Camera service after the run: $gqsh_now (before: $GSTREAMER_QMMF_SERVER_IDENTITY)"
  elif [ "${SYSTEMD_SERVICE_SHOW_STATUS:-1}" -eq 0 ]; then
    GSTREAMER_SERVER_REASON="$GSTREAMER_QMMF_SERVER has no main process after the run ($GSTREAMER_QMMF_SERVER_IDENTITY before, $GSTREAMER_QMMF_IDENTITY after), see 'journalctl -u $GSTREAMER_QMMF_SERVER'"
    return 1
  else
    log_warn "The main PID of $GSTREAMER_QMMF_SERVER is not readable after the run (systemctl show status ${SYSTEMD_SERVICE_SHOW_STATUS:-?}, timed out ${SYSTEMD_SERVICE_SHOW_TIMED_OUT:-?}), checking only its socket"
  fi
  if [ -n "$gqsh_now" ] && [ "$gqsh_now" != "$GSTREAMER_QMMF_SERVER_IDENTITY" ]; then
    GSTREAMER_SERVER_REASON="$GSTREAMER_QMMF_SERVER restarted or stopped during the run ($GSTREAMER_QMMF_SERVER_IDENTITY before, $gqsh_now after), see 'journalctl -u $GSTREAMER_QMMF_SERVER'"
    return 1
  fi
  unix_socket_listening "$1"
  case $? in
    0) log_info "Camera service is still listening on $1" ;;
    2) log_warn "/proc/net/unix is not readable, the listening state of $1 after the run is not checked" ;;
    *) GSTREAMER_SERVER_REASON="$GSTREAMER_QMMF_SERVER stopped listening on $1 during the run, see 'journalctl -u $GSTREAMER_QMMF_SERVER'"
       return 1 ;;
  esac
  return 0
}

# gstreamer_qmmf_camera_declared
# Returns 0 when the device tree declares an enabled CAMX request manager
# (compatible qcom,cam-req-mgr), so this board is meant to have a camera.
# Sets GSTREAMER_QMMF_DT_NODE to the first such node and GSTREAMER_QMMF_MODULES
# to the loaded CAMX kernel modules (names starting with camera, camx or
# cam_, or "none"), the evidence for a FAIL when the camera stack is then
# not usable.
# shellcheck disable=SC2034 # The GSTREAMER_QMMF_* values are read by the caller.
gstreamer_qmmf_camera_declared() {
  GSTREAMER_QMMF_DT_NODE=$(dt_list_compatible_nodes qcom,cam-req-mgr 2>/dev/null | head -n 1)
  # CAMX modules (camera, camx, cam_*), not camera clock controllers (camcc_*).
  GSTREAMER_QMMF_MODULES=$(awk '$1 ~ /^(camera|camx|cam_)/ { printf "%s%s", sep, $1; sep = " " }' /proc/modules 2>/dev/null)
  [ -n "$GSTREAMER_QMMF_MODULES" ] || GSTREAMER_QMMF_MODULES=none
  [ -n "$GSTREAMER_QMMF_DT_NODE" ]
}

# gstreamer_qmmf_need_camera <require 0|1> <install 0|1> <inspect-file> <server-socket> <wait-seconds> <format>...
# Readiness gate of the qtiqmmfsrc suites: runs gstreamer_qmmf_camera_ready
# and finishes the test when the camera is not usable. A missing element,
# service unit or camera (no qcom,cam-req-mgr device tree node) is SKIP (FAIL
# with <require> 1). A declared camera whose kernel stack is not usable, a
# service that cannot be started, a hanging probe or a broken install is FAIL. Every
# <format> must be in the qtiqmmfsrc source pad template, else FAIL.
gstreamer_qmmf_need_camera() {
  gqnc_require=$1
  shift
  gstreamer_qmmf_camera_ready "$1" "$2" "$3" "$4"
  case $? in
    0) ;;
    1|3|7) test_result_finish_unavailable "$gqnc_require" "$GSTREAMER_READY_REASON" ;;
    *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
  esac
  shift 4
  for gqnc_fmt in "$@"; do
    case "$GSTREAMER_QMMF_FORMATS" in
      *" $gqnc_fmt "*) ;;
      *) test_result_finish FAIL "$gqnc_fmt is not in the qtiqmmfsrc source pad template (offers:$GSTREAMER_QMMF_FORMATS)" ;;
    esac
  done
}

# gstreamer_qmmf_camera_ready <install 0|1> <inspect-file> <server-socket> <wait-seconds>
# Checks that qtiqmmfsrc can reach the camera service. The qti-cam-server or
# cam-server unit must exist and be active and <server-socket> must be
# listening within <wait-seconds>. An inactive server is started only when
# the CAMX request manager device (GSTREAMER_QMMF_DEVICE) exists, it must
# then become active, and GSTREAMER_QMMF_SERVER_STARTED is set to its unit
# name so the caller can stop it again. GSTREAMER_QMMF_SERVER_IDENTITY
# records its main PID and restart count for gstreamer_qmmf_server_healthy. Then qtiqmmfsrc must be installed (installed from the full
# IMSDK package set on desktop distributions when <install> is 1) and its
# source pad formats are read with gst-inspect-1.0 into <inspect-file>. Sets GSTREAMER_QMMF_FORMATS (those formats),
# GSTREAMER_QMMF_SERVER and GSTREAMER_READY_REASON.
# Returns 0 ready, 1 qtiqmmfsrc not installed, 2 install failed, 3 camera
# service not installed, 4 the service could not be started or never
# listened, 5 gst-inspect-1.0 qtiqmmfsrc failed, 6 the qtiqmmfsrc probe hangs,
# 7 the camera stack does not apply to this board (no request manager
# device, or systemd skipped the unit by its start condition, and the device
# tree declares no enabled qcom,cam-req-mgr node), 8 the device tree declares
# the CAMX request manager but its device is missing or systemd skipped the
# unit by its start condition (a broken camera kernel stack).
# shellcheck disable=SC2034 # The GSTREAMER_QMMF_* values are read by the caller.
gstreamer_qmmf_camera_ready() {
  GSTREAMER_READY_REASON=""
  GSTREAMER_QMMF_SERVER=""
  GSTREAMER_QMMF_SERVER_STARTED=""
  GSTREAMER_QMMF_FORMATS=""
  GSTREAMER_QMMF_SERVER_IDENTITY=""
  GSTREAMER_QMMF_SERVER=$(systemd_service_first_existing qti-cam-server.service cam-server.service 2>/dev/null)
  if [ -z "$GSTREAMER_QMMF_SERVER" ]; then
    GSTREAMER_READY_REASON="camera service unit (qti-cam-server.service or cam-server.service) is not installed, use the Config 2/overlay image with camera-service"
    return 3
  fi
  if ! systemd_service_is_active "$GSTREAMER_QMMF_SERVER"; then
    # The unit requires the CAMX request manager device and has a start
    # condition that a video node is bound to a camera driver. Without them
    # the camera stack does not apply to this board, and starting the unit
    # would only wait for the device job to time out.
    if [ ! -e "$GSTREAMER_QMMF_DEVICE" ]; then
      if gstreamer_qmmf_camera_declared; then
        GSTREAMER_READY_REASON="$GSTREAMER_QMMF_DEVICE does not exist although the device tree declares the CAMX request manager ($GSTREAMER_QMMF_DT_NODE), the CAMX camera kernel module did not load or bind (camera modules loaded: $GSTREAMER_QMMF_MODULES), check 'dmesg | grep -i cam' and that the camx kernel module matches the running kernel"
        return 8
      fi
      GSTREAMER_READY_REASON="$GSTREAMER_QMMF_SERVER is installed but $GSTREAMER_QMMF_DEVICE does not exist and the device tree declares no enabled qcom,cam-req-mgr node, this board has no CAMX camera"
      return 7
    fi
    log_info "$GSTREAMER_QMMF_SERVER is not active, starting it"
    systemd_service_start_safe "$GSTREAMER_QMMF_SERVER"
    gqcr_start=$?
    if [ "$gqcr_start" -ne 0 ] || ! systemd_service_is_active "$GSTREAMER_QMMF_SERVER"; then
      systemd_service_show "$GSTREAMER_QMMF_SERVER" "$2.server.txt" 10 --property=ActiveState --property=SubState --property=Result --property=ConditionResult >/dev/null 2>&1
      gqcr_result=$(sed -n 's/^Result=//p' "$2.server.txt" 2>/dev/null | head -n 1)
      gqcr_state="ActiveState=${SYSTEMD_SERVICE_ACTIVE_STATE:-?} SubState=${SYSTEMD_SERVICE_SUB_STATE:-?} Result=${gqcr_result:-?} ConditionResult=${SYSTEMD_SERVICE_CONDITION_RESULT:-?}"
      log_info "$GSTREAMER_QMMF_SERVER after start (systemctl start status $gqcr_start): $gqcr_state"
      if [ "$gqcr_result" = exec-condition ] || [ "$SYSTEMD_SERVICE_CONDITION_RESULT" = no ]; then
        if gstreamer_qmmf_camera_declared; then
          GSTREAMER_READY_REASON="$GSTREAMER_QMMF_SERVER was skipped by its start condition ($gqcr_state) although the device tree declares the CAMX request manager ($GSTREAMER_QMMF_DT_NODE) and $GSTREAMER_QMMF_DEVICE exists, no video node is bound to the CAMX driver (camera modules loaded: $GSTREAMER_QMMF_MODULES), check 'dmesg | grep -i cam' and the camera sensor DT nodes"
          return 8
        fi
        GSTREAMER_READY_REASON="$GSTREAMER_QMMF_SERVER was skipped by its start condition ($gqcr_state) and the device tree declares no enabled qcom,cam-req-mgr node, this board has no CAMX camera"
        return 7
      fi
      systemd_service_status_log "$GSTREAMER_QMMF_SERVER status" "$2.server.txt" "$GSTREAMER_QMMF_SERVER" >/dev/null 2>&1
      sed -n '1,25p' "$2.server.txt" 2>/dev/null | sed 's/^/[cam-server] /'
      GSTREAMER_READY_REASON="$GSTREAMER_QMMF_SERVER did not become active after 'systemctl start' (status $gqcr_start, $gqcr_state), see $2.server.txt and 'journalctl -u $GSTREAMER_QMMF_SERVER'"
      return 4
    fi
    GSTREAMER_QMMF_SERVER_STARTED="$GSTREAMER_QMMF_SERVER"
  fi
  gqcr_waited=0
  while :; do
    unix_socket_listening "$3"
    gqcr_listen=$?
    [ "$gqcr_listen" -eq 0 ] && break
    if [ "$gqcr_listen" -eq 2 ]; then
      log_warn "/proc/net/unix is not readable, accepting $GSTREAMER_QMMF_SERVER as active without checking $3"
      break
    fi
    if [ "$gqcr_waited" -ge "$4" ]; then
      GSTREAMER_READY_REASON="$GSTREAMER_QMMF_SERVER is active but $3 was not listening after ${4}s, see 'journalctl -u $GSTREAMER_QMMF_SERVER'"
      return 4
    fi
    sleep 1
    gqcr_waited=$((gqcr_waited + 1))
  done
  GSTREAMER_QMMF_IDENTITY_FILE="$2.identity.txt"
  if gstreamer_qmmf_server_identity "$GSTREAMER_QMMF_IDENTITY_FILE"; then
    GSTREAMER_QMMF_SERVER_IDENTITY=$GSTREAMER_QMMF_IDENTITY
  else
    log_warn "The main PID of $GSTREAMER_QMMF_SERVER is not readable ($GSTREAMER_QMMF_IDENTITY, systemctl show status ${SYSTEMD_SERVICE_SHOW_STATUS:-?}), a restart during the run cannot be detected"
  fi
  log_info "Camera service $GSTREAMER_QMMF_SERVER is active (${GSTREAMER_QMMF_SERVER_IDENTITY:-main PID unknown}), $3 is listening"
  # qtiqmmfsrc builds its plugin and pad templates from the capabilities the camera
  # service reports, so the element is looked up only once the service is up.
  gstreamer_imsdk_ensure_elements "$1" imsdk-plugins qtiqmmfsrc
  case $? in
    0) ;;
    1) GSTREAMER_READY_REASON="GStreamer element qtiqmmfsrc is not installed, it needs the Config 2/overlay image with camera support (gst-plugins-imsdk-prop) or the full IMSDK package set (imsdk-plugins) on Debian or Ubuntu"
       return 1 ;;
    3) GSTREAMER_READY_REASON="$GSTREAMER_ELEMENTS_REASON"
       return 6 ;;
    *) GSTREAMER_READY_REASON="$GSTREAMER_ELEMENTS_REASON"
       return 2 ;;
  esac
  gstreamer_inspect_to_file qtiqmmfsrc "$2"
  gqcr_rc=$?
  if [ "$gqcr_rc" -ne "$GST_ELEM_OK" ]; then
    if [ "$gqcr_rc" -eq "$GST_ELEM_TIMEOUT" ]; then
      GSTREAMER_READY_REASON="gst-inspect-1.0 qtiqmmfsrc did not complete within ${GST_PROBE_TIMEOUT}s"
    else
      GSTREAMER_READY_REASON="gst-inspect-1.0 qtiqmmfsrc failed: $(gstreamer_inspect_reason "$2" || echo "no message, see $2")"
    fi
    return 5
  fi
  GSTREAMER_QMMF_FORMATS=" $(gstreamer_inspect_formats "$2" SRC | tr '\n' ' ') "
  log_info "qtiqmmfsrc SRC formats:$GSTREAMER_QMMF_FORMATS"
  # The camera service reports the sizes and the frame rate of the cameras it
  # enumerated, and qtiqmmfsrc writes them into its video_%u template, the only
  # caps its pads accept. A request outside them cannot link.
  GSTREAMER_QMMF_MIN_W=""; GSTREAMER_QMMF_MAX_W=""
  GSTREAMER_QMMF_MIN_H=""; GSTREAMER_QMMF_MAX_H=""
  GSTREAMER_QMMF_MAX_FPS=""
  gqcr_range=$(gstreamer_inspect_caps_range "$2" 'video_%u' video/x-raw width)
  [ -n "$gqcr_range" ] && GSTREAMER_QMMF_MIN_W=${gqcr_range% *} && GSTREAMER_QMMF_MAX_W=${gqcr_range#* }
  gqcr_range=$(gstreamer_inspect_caps_range "$2" 'video_%u' video/x-raw height)
  [ -n "$gqcr_range" ] && GSTREAMER_QMMF_MIN_H=${gqcr_range% *} && GSTREAMER_QMMF_MAX_H=${gqcr_range#* }
  gqcr_range=$(gstreamer_inspect_caps_range "$2" 'video_%u' video/x-raw framerate)
  [ -n "$gqcr_range" ] && GSTREAMER_QMMF_MAX_FPS=${gqcr_range#* }
  if [ -n "$GSTREAMER_QMMF_MAX_W" ] && [ -n "$GSTREAMER_QMMF_MAX_H" ]; then
    log_info "qtiqmmfsrc video range: ${GSTREAMER_QMMF_MIN_W}x${GSTREAMER_QMMF_MIN_H}..${GSTREAMER_QMMF_MAX_W}x${GSTREAMER_QMMF_MAX_H} @<=${GSTREAMER_QMMF_MAX_FPS:-?} fps"
  else
    log_info "qtiqmmfsrc video range: not found in the video_%u template of $2, stream sizes are not checked against it"
  fi
  if command -v journalctl >/dev/null 2>&1; then
    gstreamer_run_bounded 10 TERM journalctl --no-pager -b -u "$GSTREAMER_QMMF_SERVER" 2>/dev/null |
      grep -E 'RAW range|Max FPS|Bayer range|JPEG range' | tail -n 8 | sed 's/^/[camera-caps] /'
  fi
  return 0
}

# gstreamer_qmmf_stream_in_range <width> <height> <fps>
# True when the stream fits the qtiqmmfsrc video range that
# gstreamer_qmmf_camera_ready read (GSTREAMER_QMMF_MIN_W .. MAX_FPS). A bound
# the template did not report is not checked.
gstreamer_qmmf_stream_in_range() {
  [ -z "${GSTREAMER_QMMF_MIN_W:-}" ] || [ "$1" -ge "$GSTREAMER_QMMF_MIN_W" ] || return 1
  [ -z "${GSTREAMER_QMMF_MAX_W:-}" ] || [ "$1" -le "$GSTREAMER_QMMF_MAX_W" ] || return 1
  [ -z "${GSTREAMER_QMMF_MIN_H:-}" ] || [ "$2" -ge "$GSTREAMER_QMMF_MIN_H" ] || return 1
  [ -z "${GSTREAMER_QMMF_MAX_H:-}" ] || [ "$2" -le "$GSTREAMER_QMMF_MAX_H" ] || return 1
  [ -z "${GSTREAMER_QMMF_MAX_FPS:-}" ] || [ "$GSTREAMER_QMMF_MAX_FPS" -le 0 ] || [ "$3" -le "$GSTREAMER_QMMF_MAX_FPS" ] || return 1
  return 0
}

# gstreamer_qmmf_fit_streams <auto|explicit> <distinct 0|1> <list>
# Checks or fits a list of [PREFIX:]WIDTHxHEIGHT@FPS streams (PREFIX is kept,
# for example a camera id or a format) against the qtiqmmfsrc video range.
# explicit: every stream must fit, otherwise returns 1 with
# GSTREAMER_QMMF_FIT_REASON naming the stream and the range.
# auto: a stream that fits is kept. Otherwise it takes the largest standard
# size (3840x2160, 1920x1080, 1280x720, 640x480, 320x240) no larger than
# requested that fits, then any standard size that fits, at the requested
# rate capped to the maximum rate. With <distinct> 1 no size is used twice,
# so several streams of one camera keep different sizes. Returns 1 when no
# size fits. Sets GSTREAMER_QMMF_STREAMS to the resulting list.
# shellcheck disable=SC2034 # GSTREAMER_QMMF_STREAMS and _FIT_REASON are read by the caller.
gstreamer_qmmf_fit_streams() {
  GSTREAMER_QMMF_STREAMS=""
  GSTREAMER_QMMF_FIT_REASON=""
  gqfs_range="${GSTREAMER_QMMF_MIN_W:-?}x${GSTREAMER_QMMF_MIN_H:-?}..${GSTREAMER_QMMF_MAX_W:-?}x${GSTREAMER_QMMF_MAX_H:-?} @<=${GSTREAMER_QMMF_MAX_FPS:-?} fps"
  gqfs_used=" "
  for gqfs_item in $3; do
    gqfs_prefix=""
    case "$gqfs_item" in
      *:*) gqfs_prefix="${gqfs_item%%:*}:" ;;
    esac
    gqfs_spec=${gqfs_item#*:}
    if ! gstreamer_parse_stream_spec "$gqfs_spec"; then
      GSTREAMER_QMMF_FIT_REASON="'$gqfs_item' is not [PREFIX:]WIDTHxHEIGHT@FPS"
      return 1
    fi
    gqfs_w=$GSTREAMER_SPEC_W
    gqfs_h=$GSTREAMER_SPEC_H
    gqfs_fps=$GSTREAMER_SPEC_FPS
    gqfs_size="${gqfs_w}x${gqfs_h}"
    gqfs_free=1
    if [ "$2" = 1 ]; then
      case "$gqfs_used" in
        *" $gqfs_size "*) gqfs_free=0 ;;
      esac
    fi
    if [ "$1" = explicit ]; then
      if ! gstreamer_qmmf_stream_in_range "$gqfs_w" "$gqfs_h" "$gqfs_fps"; then
        GSTREAMER_QMMF_FIT_REASON="the camera service offers no $gqfs_spec stream: qtiqmmfsrc video range is $gqfs_range"
        return 1
      fi
    else
      if [ -n "${GSTREAMER_QMMF_MAX_FPS:-}" ] && [ "$GSTREAMER_QMMF_MAX_FPS" -gt 0 ] && [ "$gqfs_fps" -gt "$GSTREAMER_QMMF_MAX_FPS" ]; then
        gqfs_fps=$GSTREAMER_QMMF_MAX_FPS
      fi
      if [ "$gqfs_free" -eq 0 ] || ! gstreamer_qmmf_stream_in_range "$gqfs_w" "$gqfs_h" "$gqfs_fps"; then
        gqfs_pick=""
        for gqfs_pass in smaller any; do
          for gqfs_std in 3840x2160 1920x1080 1280x720 640x480 320x240; do
            gqfs_sw=${gqfs_std%x*}
            gqfs_sh=${gqfs_std#*x}
            if [ "$gqfs_pass" = smaller ] && { [ "$gqfs_sw" -gt "$gqfs_w" ] || [ "$gqfs_sh" -gt "$gqfs_h" ]; }; then
              continue
            fi
            if [ "$2" = 1 ]; then
              case "$gqfs_used" in
                *" $gqfs_std "*) continue ;;
              esac
            fi
            if gstreamer_qmmf_stream_in_range "$gqfs_sw" "$gqfs_sh" "$gqfs_fps"; then
              gqfs_pick=$gqfs_std
              break
            fi
          done
          [ -n "$gqfs_pick" ] && break
        done
        if [ -z "$gqfs_pick" ]; then
          GSTREAMER_QMMF_FIT_REASON="no standard stream size fits the qtiqmmfsrc video range $gqfs_range for '$gqfs_item'"
          return 1
        fi
        gqfs_size=$gqfs_pick
      fi
    fi
    gqfs_used="$gqfs_used$gqfs_size "
    GSTREAMER_QMMF_STREAMS="${GSTREAMER_QMMF_STREAMS:+$GSTREAMER_QMMF_STREAMS }$gqfs_prefix$gqfs_size@$gqfs_fps"
  done
  return 0
}

# gstreamer_qmmf_open_evidence <file>
# Logs the evidence for a qtiqmmfsrc pipeline that failed, once per suite.
# Writes the camera driver errors, warnings, sensor and CCI lines of the
# current boot to <file>, prints every sensor probe result (cam_sensor
# "Probe failed for" / "Probe success for", logged at INFO level) and the
# last 20 lines, then prints and appends the last 30 journal lines of the
# camera service GSTREAMER_QMMF_SERVER from this boot, read with a bounded
# journalctl. Sets GSTREAMER_QMMF_OPEN_EVIDENCE to a summary for the FAIL
# reason: the sensors that did not answer when no sensor probe of the boot
# succeeded (the service then has no camera to open), otherwise the last
# camera driver error of the boot, or that the kernel log has none.
# Always returns 0.
# shellcheck disable=SC2034 # GSTREAMER_QMMF_OPEN_EVIDENCE is read by the caller.
gstreamer_qmmf_open_evidence() {
  if [ -n "${GSTREAMER_QMMF_OPEN_EVIDENCE:-}" ]; then
    return 0
  fi
  get_kernel_log 2>/dev/null | grep -E 'CAM_(ERR|WARN)|CAM-SENSOR|CAM-CCI' >"$1"
  gqoe_err=$(grep 'CAM_ERR' "$1" 2>/dev/null | tail -n 1 | sed 's/^.*CAM_ERR: *//')
  gqoe_ok=$(grep -c 'Probe success for' "$1" 2>/dev/null)
  gqoe_bad=$(grep -c 'Probe failed for' "$1" 2>/dev/null)
  log_info "Camera sensor probes of the current boot: ${gqoe_ok:-0} succeeded, ${gqoe_bad:-0} failed"
  grep -E 'Probe (failed|success) for|NACK ERROR|ERROR with Slave' "$1" 2>/dev/null | head -n 24 |
    sed 's/^/[camera-probe] /'
  log_info "Camera driver lines of the current boot (last 20 of $(wc -l <"$1" | tr -d ' ')):"
  tail -n 20 "$1" | sed 's/^/[camera-open] /'
  if [ -n "${GSTREAMER_QMMF_SERVER:-}" ] && command -v journalctl >/dev/null 2>&1; then
    log_info "journalctl -b -u $GSTREAMER_QMMF_SERVER (last 30):"
    gstreamer_run_bounded 10 TERM journalctl --no-pager -b -u "$GSTREAMER_QMMF_SERVER" -n 30 2>&1 |
      tee -a "$1" | sed 's/^/[camera-open] /'
  fi
  if [ "${gqoe_ok:-0}" -eq 0 ] && [ "${gqoe_bad:-0}" -gt 0 ]; then
    # "Probe failed for cmk_imx577 slot:0, slave_addr:0x34, sensor_id:0x577"
    gqoe_list=$(grep 'Probe failed for' "$1" | sed -n 's/^.*Probe failed for \([^,]*, slave_addr:[^, ]*\).*$/\1/p' |
      sort -u | head -n 8 | tr '\n' ';' | sed 's/;$//; s/;/; /g')
    [ -n "$gqoe_list" ] || gqoe_list="$gqoe_bad failed probes"
    GSTREAMER_QMMF_OPEN_EVIDENCE="no camera sensor answered at probe ($gqoe_list), the camera service has no camera to open: check that a camera module is fitted and powered (see $1)"
  elif [ -n "$gqoe_err" ]; then
    GSTREAMER_QMMF_OPEN_EVIDENCE="last camera driver error: $gqoe_err (see $1)"
  else
    GSTREAMER_QMMF_OPEN_EVIDENCE="the kernel log has no camera driver error (see $1)"
  fi
  return 0
}

# gstreamer_qmmf_camera_restore
# Stops the camera service again when gstreamer_qmmf_camera_ready started it
# (GSTREAMER_QMMF_SERVER_STARTED), so the test leaves the unit as it found
# it. Returns 1 when the stop fails. Usable as a TEST_RESULT_CLEANUP callback.
gstreamer_qmmf_camera_restore() {
  [ -n "${GSTREAMER_QMMF_SERVER_STARTED:-}" ] || return 0
  log_info "Stopping $GSTREAMER_QMMF_SERVER_STARTED, it was inactive before the test"
  if ! systemd_service_stop_safe "$GSTREAMER_QMMF_SERVER_STARTED"; then
    log_fail "Could not stop $GSTREAMER_QMMF_SERVER_STARTED again"
    return 1
  fi
  GSTREAMER_QMMF_SERVER_STARTED=""
  return 0
}

# gstreamer_inspect_caps_range <inspect-file> <pad-template> <media-type> <field>
# Prints "MIN MAX" of an integer or fraction field (width, height, framerate)
# of the first <media-type> structure (with or without caps features) of a pad
# template in saved gst-inspect-1.0 output. A range "[ 64, 4096 ]", a list
# "{ 640, 1280 }" and a single value are read; a fraction is rounded down.
# Prints nothing when the template or the field is absent.
gstreamer_inspect_caps_range() {
  awk -v tmpl="$2" -v media="$3" -v field="$4" -v q="'" '
    function num(x, p) {
      if (index(x, "/") > 0) {
        split(x, p, "/")
        return (p[2] + 0 > 0) ? int(p[1] / p[2]) : 0
      }
      return int(x)
    }
    /^Pad Templates:/ { inpads = 1; next }
    inpads && /^[A-Za-z]/ { inpads = 0 }
    !inpads { next }
    /^[ \t]+(SRC|SINK) template:/ { intmpl = (index($0, q tmpl q) > 0); instruct = 0; next }
    !intmpl { next }
    /^[ \t]+[a-z]+\/[a-zA-Z0-9.+-]+/ {
      if (seen) exit
      s = $1
      sub(/\(.*$/, "", s)
      instruct = (s == media)
      if (instruct) seen = 1
      next
    }
    instruct && $1 == field ":" {
      v = $0
      sub(/^[^:]*:[ \t]*/, "", v)
      gsub(/\([a-z]+\)/, "", v)
      gsub(/[][{} \t]/, "", v)
      n = split(v, b, ",")
      lo = ""; hi = ""
      for (i = 1; i <= n; i++) {
        if (b[i] == "") continue
        x = num(b[i])
        if (lo == "" || x < lo) lo = x
        if (hi == "" || x > hi) hi = x
      }
      if (lo != "") print lo, hi
      exit
    }
  ' "$1" 2>/dev/null
}

# gstreamer_qmmf_stream_caps <format> <width> <height> <fps>
# Prints the caps for one qtiqmmfsrc video stream. For the UBWC format
# NV12_Q08C it adds progressive interlace mode and BT.601 colorimetry, the
# values the existing camera pipeline builders above use and the values the
# camera source defaults to when the caps leave them out.
gstreamer_qmmf_stream_caps() {
  case "$1" in
    NV12_Q08C) printf 'video/x-raw,format=%s,width=%s,height=%s,framerate=%s/1,interlace-mode=progressive,colorimetry=bt601\n' "$1" "$2" "$3" "$4" ;;
    *) printf 'video/x-raw,format=%s,width=%s,height=%s,framerate=%s/1\n' "$1" "$2" "$3" "$4" ;;
  esac
}

# gstreamer_parse_stream_spec <WIDTHxHEIGHT@FPS>
# Splits a stream specification such as 1920x1080@30 into GSTREAMER_SPEC_W,
# GSTREAMER_SPEC_H and GSTREAMER_SPEC_FPS. Returns 1 when it is malformed or
# outside 16..16384 pixels and 1..480 fps.
# shellcheck disable=SC2034 # The GSTREAMER_SPEC_* values are read by the caller.
gstreamer_parse_stream_spec() {
  GSTREAMER_SPEC_W=""
  GSTREAMER_SPEC_H=""
  GSTREAMER_SPEC_FPS=""
  case "$1" in
    *x*@*) ;;
    *) return 1 ;;
  esac
  gpss_rest=${1#*x}
  is_decimal_in_range "${1%%x*}" 16 16384 || return 1
  is_decimal_in_range "${gpss_rest%%@*}" 16 16384 || return 1
  is_decimal_in_range "${gpss_rest#*@}" 1 480 || return 1
  GSTREAMER_SPEC_W=${1%%x*}
  GSTREAMER_SPEC_H=${gpss_rest%%@*}
  GSTREAMER_SPEC_FPS=${gpss_rest#*@}
  return 0
}

# gstreamer_check_stream <log> <identity-name> <format> <width> <height> <fps> <seconds> <fps-tolerance-pct> <max-gap-ms>
# Checks one live stream that "identity name=<identity-name> silent=false"
# recorded in a gst-launch-1.0 -v log, <seconds> being how long it should
# have streamed. Its caps must be <format> <width>x<height> at <fps>/1, the
# rate measured from the buffer timestamps must be within
# <fps-tolerance-pct> percent of <fps>, at least half of the frames expected
# in <seconds> must have arrived, no gap between
# buffers may exceed <max-gap-ms> and NV12 buffers must hold a whole frame
# (width*height*3/2 bytes). Sets GSTREAMER_STREAM_SUMMARY with the evidence
# and GSTREAMER_STREAM_REASON with the first failed check, plus the
# GSTREAMER_STREAM_* values of gstreamer_log_stream_stats.
# Returns 0 when every check holds, 1 otherwise.
# shellcheck disable=SC2034 # GSTREAMER_STREAM_SUMMARY and _REASON are read by the caller.
gstreamer_check_stream() {
  GSTREAMER_STREAM_REASON=""
  gcs_caps=$(gstreamer_log_pad_caps "$1" "$2" sink)
  gcs_f=$(gstreamer_caps_field "$gcs_caps" format)
  gcs_w=$(gstreamer_caps_field "$gcs_caps" width)
  gcs_h=$(gstreamer_caps_field "$gcs_caps" height)
  gcs_r=$(gstreamer_caps_field "$gcs_caps" framerate)
  gstreamer_log_stream_stats "$1" "$2"
  GSTREAMER_STREAM_SUMMARY="caps ${gcs_w:-?}x${gcs_h:-?} ${gcs_f:-?} ${gcs_r:-?}, $GSTREAMER_STREAM_FRAMES frames, $GSTREAMER_STREAM_FPS fps from timestamps, largest gap $GSTREAMER_STREAM_MAX_GAP_MS ms, smallest buffer $GSTREAMER_STREAM_MIN_BYTES bytes"
  if [ -z "$gcs_caps" ]; then
    GSTREAMER_STREAM_REASON="the stream never negotiated caps"
    return 1
  fi
  if [ "$gcs_f" != "$3" ] || [ "$gcs_w" != "$4" ] || [ "$gcs_h" != "$5" ] || [ "$gcs_r" != "$6/1" ]; then
    GSTREAMER_STREAM_REASON="negotiated ${gcs_w:-?}x${gcs_h:-?} ${gcs_f:-?} at ${gcs_r:-?}, requested ${4}x${5} $3 at $6/1"
    return 1
  fi
  gcs_min_frames=$(( $6 * $7 / 2 ))
  [ "$gcs_min_frames" -ge 2 ] || gcs_min_frames=2
  if [ "$GSTREAMER_STREAM_FRAMES" -lt "$gcs_min_frames" ]; then
    GSTREAMER_STREAM_REASON="only $GSTREAMER_STREAM_FRAMES frames in ${7}s, at least $gcs_min_frames expected at $6 fps"
    return 1
  fi
  if ! awk -v m="$GSTREAMER_STREAM_FPS" -v r="$6" -v t="$8" 'BEGIN { d = m - r; if (d < 0) d = -d; exit !(d <= r * t / 100) }'; then
    GSTREAMER_STREAM_REASON="measured $GSTREAMER_STREAM_FPS fps, requested $6 fps (tolerance ${8}%)"
    return 1
  fi
  if numeric_compare "$GSTREAMER_STREAM_MAX_GAP_MS" gt "$9"; then
    GSTREAMER_STREAM_REASON="the stream stalled for $GSTREAMER_STREAM_MAX_GAP_MS ms between two frames (limit $9 ms)"
    return 1
  fi
  if [ "$3" = NV12 ] && [ "$GSTREAMER_STREAM_MIN_BYTES" -lt $(( $4 * $5 * 3 / 2 )) ]; then
    GSTREAMER_STREAM_REASON="a buffer held $GSTREAMER_STREAM_MIN_BYTES bytes, an NV12 ${4}x${5} frame needs $(( $4 * $5 * 3 / 2 ))"
    return 1
  fi
  return 0
}

# gstreamer_python_gi_ready <scratch-file>
# True when python3 can load the GStreamer introspection bindings that the
# run-time pad client (gst_dynamic_pads.py) needs. Sets GSTREAMER_READY_REASON
# with the missing piece and the package that provides it otherwise.
gstreamer_python_gi_ready() {
  GSTREAMER_READY_REASON=""
  if ! command -v python3 >/dev/null 2>&1; then
    GSTREAMER_READY_REASON="python3 is not installed, the run-time pad client needs python3 with the GStreamer bindings (Yocto gstreamer1.0-python, Debian/Ubuntu python3-gst-1.0)"
    return 1
  fi
  if ! gstreamer_run_bounded "$GST_PROBE_TIMEOUT" TERM python3 -c 'import gi; gi.require_version("Gst", "1.0"); from gi.repository import Gst; Gst.init(None)' >"$1" 2>&1; then
    GSTREAMER_READY_REASON="python3 cannot load the GStreamer introspection bindings ($(tail -n 1 "$1")), install gstreamer1.0-python (Yocto) or python3-gst-1.0 (Debian/Ubuntu)"
    return 1
  fi
  return 0
}

# gstreamer_run_dynamic_pads <seconds> <log> <gst_dynamic_pads.py arguments>...
# Runs the run-time pad client bounded by <seconds> (SIGTERM, SIGKILL after
# GST_KILL_GRACE) with its output in <log>, and sets GSTREAMER_DYNPAD_REQUESTED,
# _RELEASED, _FAILED and _ERRORS from its summary line. Returns 0 when every
# pad request, link and release succeeded, the bus carried no error and the
# pipeline drained to EOS, 1 otherwise with GSTREAMER_RUN_REASON set.
gstreamer_run_dynamic_pads() {
  GSTREAMER_RUN_REASON=""
  grdp_secs=$1
  grdp_log=$2
  shift 2
  gstreamer_run_bounded "$grdp_secs" TERM python3 "$TOOLS/gst_dynamic_pads.py" "$@" >"$grdp_log" 2>&1
  grdp_rc=$?
  grdp_sum=$(grep '^DYNPAD-SUMMARY ' "$grdp_log" 2>/dev/null | tail -n 1)
  GSTREAMER_DYNPAD_REQUESTED=$(printf '%s\n' "$grdp_sum" | sed -n 's/.* requested=\([0-9]*\).*/\1/p')
  GSTREAMER_DYNPAD_RELEASED=$(printf '%s\n' "$grdp_sum" | sed -n 's/.* released=\([0-9]*\).*/\1/p')
  GSTREAMER_DYNPAD_FAILED=$(printf '%s\n' "$grdp_sum" | sed -n 's/.* failed=\([0-9]*\).*/\1/p')
  GSTREAMER_DYNPAD_ERRORS=$(printf '%s\n' "$grdp_sum" | sed -n 's/.* errors=\([0-9]*\).*/\1/p')
  grdp_err=$(gstreamer_log_first_error "$grdp_log")
  grdp_op=$(grep -m 1 '^DYNPAD .* ok=0' "$grdp_log" 2>/dev/null | sed 's/^DYNPAD //')
  grdp_last=$(grep '^DYNPAD ' "$grdp_log" 2>/dev/null | tail -n 1 | sed 's/^DYNPAD //')
  if gstreamer_bounded_no_timeout "$grdp_rc"; then
    GSTREAMER_RUN_REASON="no timeout(1) supporting -s and -k, the client was not run unbounded: provide coreutils timeout or a BusyBox timeout with -k"
    return 1
  fi
  if gstreamer_bounded_timed_out "$grdp_rc"; then
    GSTREAMER_RUN_REASON="the client did not finish within ${grdp_secs}s, last pad operation: ${grdp_last:-none}${grdp_err:+, $grdp_err}"
    return 1
  fi
  if [ -z "$grdp_sum" ]; then
    GSTREAMER_RUN_REASON="the client stopped with exit $grdp_rc without a summary${grdp_err:+, $grdp_err}"
    return 1
  fi
  if [ "$grdp_rc" -ne 0 ]; then
    GSTREAMER_RUN_REASON="client exit $grdp_rc (requested=${GSTREAMER_DYNPAD_REQUESTED:-0} released=${GSTREAMER_DYNPAD_RELEASED:-0} failed=${GSTREAMER_DYNPAD_FAILED:-0} errors=${GSTREAMER_DYNPAD_ERRORS:-0})${grdp_op:+, first failed operation: $grdp_op}${grdp_err:+, $grdp_err}"
    return 1
  fi
  return 0
}
