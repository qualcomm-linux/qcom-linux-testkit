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

# gstreamer_imsdk_element_since <element>
# Prints the first pkg-qimsdk upstream release whose Debian/Ubuntu packages
# ship <element>, for elements added after the first packaged release, and
# nothing for an element every release ships. qtistreamdemux first ships in
# 2.0.3 (gstreamer1.0-plugins-qimsdk-streamdemux, tag clo/debian/2.0.3-0clo1;
# the clo/debian/2.0.2-0clo1 debian directory has no streamdemux package).
gstreamer_imsdk_element_since() {
  case "$1" in
    qtistreamdemux) echo 2.0.3 ;;
    *) ;;
  esac
}

# gstreamer_imsdk_deb_release
# Prints the upstream release of the installed gstreamer1.0-plugins-qimsdk-oss
# with the epoch and the Debian revision removed (2.0.2-0clo1~bpo13+1 gives
# 2.0.2). Returns 1 when dpkg does not report the package installed (a
# removed package left in rc state still has a version) or when the version
# is not a dotted number.
gstreamer_imsdk_deb_release() {
  command -v pkg_have_package >/dev/null 2>&1 || return 1
  pkg_have_package gstreamer1.0-plugins-qimsdk-oss || return 1
  gidr_ver=$(pkg_installed_package_version gstreamer1.0-plugins-qimsdk-oss 2>/dev/null)
  gidr_ver=${gidr_ver#*:}
  gidr_ver=${gidr_ver%%-*}
  gidr_ver=${gidr_ver%%[!0-9.]*}
  case "$gidr_ver" in
    ''|.*|*.|*..*) return 1 ;;
  esac
  printf '%s\n' "$gidr_ver"
}

# gstreamer_imsdk_element_in_release <element> <release>
# Decides whether pkg-qimsdk <release> (see gstreamer_imsdk_deb_release)
# ships <element>. Returns 0 when it does, 1 when the element first ships in
# a later release, which is printed, and 2 when <release> is not a dotted
# number. Only an element newer than the installed release is absent by
# design; every other missing element is a packaging or install defect.
gstreamer_imsdk_element_in_release() {
  giir_since=$(gstreamer_imsdk_element_since "$1")
  case "$2" in
    ''|*[!0-9.]*) return 2 ;;
  esac
  [ -n "$giir_since" ] || return 0
  version_at_least "$2" "$giir_since"
  case $? in
    0) return 0 ;;
    1)
      printf '%s\n' "$giir_since"
      return 1
      ;;
  esac
  return 2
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
  log_info "Running: env GST_DEBUG=GST_PLUGIN_LOADING:6 GST_DEBUG_NO_COLOR=1 $GSTINSPECT --version (bound ${GST_PROBE_TIMEOUT}s, log $grs_log)"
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
# Like the loader, a reply for tag <n> also settles every lower tag, and a
# file the loader blacklisted after a scanner crash ("Plugin file <path>
# failed to load. Blacklisting") is no longer pending.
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
      tag += 0
      for (t in file) {
        if (t + 0 <= tag) delete file[t]
      }
      next
    }
    /Plugin file .* failed to load\. Blacklisting/ {
      line = $0
      sub(/.*Plugin file /, "", line)
      sub(/ failed to load\. Blacklisting.*$/, "", line)
      for (t in file) {
        if (file[t] == line) delete file[t]
      }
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

  log_info "Running: $GSTINSPECT $gitf_elem (bound ${GST_PROBE_TIMEOUT}s, output $gitf_out, stderr $gitf_out.err)"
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
  grfp_err=$(grep -m 1 -E '^ERROR:|^WARNING: erroneous pipeline|ERROR: from element|not-negotiated|Segmentation fault|Caught SIG' "$2" 2>/dev/null)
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

# gstreamer_raw_pixel_bgr <file> <index|last> <frame-bytes> <width> <x> <y>
# Prints "B G R", the bytes of pixel <x>,<y> in frame <index> (0-based or
# last) of a packed BGR capture <width> pixels wide. Returns 1 when the
# frame or the pixel is not in the capture or od is not installed.
gstreamer_raw_pixel_bgr() {
  grpb_count=$(gstreamer_raw_frame_count "$1" "$3")
  [ "${grpb_count:-0}" -gt 0 ] 2>/dev/null || return 1
  grpb_index="$2"
  [ "$grpb_index" = last ] && grpb_index=$((grpb_count - 1))
  is_unsigned_number "$grpb_index" && [ "$grpb_index" -lt "$grpb_count" ] || return 1
  is_unsigned_number "$5" && is_unsigned_number "$6" && [ "$5" -lt "$4" ] || return 1
  grpb_pos=$(( ($6 * $4 + $5) * 3 ))
  [ $((grpb_pos + 3)) -le "$3" ] || return 1
  command -v od >/dev/null 2>&1 || return 1
  grpb_out=$(od -An -v -tu1 -j $((grpb_index * $3 + grpb_pos)) -N 3 "$1" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) { sep = (v == "") ? "" : " "; v = v sep $i } } END { print v }')
  [ "$(printf '%s\n' "$grpb_out" | awk '{ print NF }')" = 3 ] || return 1
  printf '%s\n' "$grpb_out"
}

# gstreamer_raw_log_pixel_row <label> <capture> <reference> <frame-bytes> <width> <x> <y> <count>
# Logs <count> pixels of row <y>, from column <x>, of the first frame of the
# packed BGR <capture> and of the one-frame <reference>, as B,G,R per pixel.
# After a whole-frame content FAIL the two rows show whether the output is
# shifted, blurred or colour-shifted across an edge. Diagnostic only, it
# never decides a verdict. The row is cut at the frame width. Returns 1 when
# a row cannot be read (no complete frame, a pixel outside the frame or od
# not installed).
gstreamer_raw_log_pixel_row() {
  is_unsigned_number "$4" && is_unsigned_number "$5" && is_unsigned_number "$6" &&
    is_unsigned_number "$7" && is_unsigned_number "$8" || return 1
  [ "$5" -gt 0 ] && [ "$6" -lt "$5" ] || return 1
  grlpr_n=$8
  [ $(($6 + grlpr_n)) -le "$5" ] || grlpr_n=$(($5 - $6))
  [ "$grlpr_n" -gt 0 ] || return 1
  grlpr_pos=$((($7 * $5 + $6) * 3))
  [ $((grlpr_pos + grlpr_n * 3)) -le "$4" ] || return 1
  command -v od >/dev/null 2>&1 || return 1
  grlpr_rows=""
  for grlpr_file in "$2" "$3"; do
    grlpr_size=$(gstreamer_file_size_bytes "$grlpr_file") || return 1
    [ "$grlpr_size" -ge "$4" ] || return 1
    grlpr_row=$(od -An -v -tu1 -j "$grlpr_pos" -N $((grlpr_n * 3)) "$grlpr_file" 2>/dev/null | awk '
      { for (i = 1; i <= NF; i++) { v = v sep $i; c++; sep = (c % 3 == 0) ? " " : "," } }
      END { print v }')
    [ "$(printf '%s\n' "$grlpr_row" | awk '{ print NF }')" = "$grlpr_n" ] || return 1
    grlpr_rows="$grlpr_rows|$grlpr_row"
  done
  grlpr_rows=${grlpr_rows#|}
  log_info "$1: row $7 from x=$6, $grlpr_n pixels B,G,R, output:    ${grlpr_rows%%|*}"
  log_info "$1: row $7 from x=$6, $grlpr_n pixels B,G,R, reference: ${grlpr_rows#*|}"
}

# gstreamer_raw_pixels_match <capture> <reference> <frame-bytes> <width> <limit> <x,y>...
# Compares pixels of the first and last frames of a packed BGR capture with
# the same pixels of the one-frame <reference>. Every channel may differ by
# at most <limit>. Logs each measured and expected value. Returns 0 when all
# match, 2 when one differs and 3 when a pixel cannot be read (a capture
# without a complete frame, or od missing), with GSTREAMER_PIXEL_REASON set
# to the evidence.
# shellcheck disable=SC2034 # GSTREAMER_PIXEL_REASON is read by the caller.
gstreamer_raw_pixels_match() {
  GSTREAMER_PIXEL_REASON=""
  grpm_cap=$1
  grpm_ref=$2
  grpm_bytes=$3
  grpm_w=$4
  grpm_limit=$5
  shift 5
  for grpm_file in "$grpm_cap" "$grpm_ref"; do
    grpm_count=$(gstreamer_raw_frame_count "$grpm_file" "$grpm_bytes")
    case "$grpm_count" in
      ''|0)
        GSTREAMER_PIXEL_REASON="$grpm_file holds 0 complete frames of $grpm_bytes bytes, no pixel can be read"
        return 3
        ;;
    esac
  done
  for grpm_xy in "$@"; do
    grpm_x=${grpm_xy%%,*}
    grpm_y=${grpm_xy#*,}
    if ! grpm_exp=$(gstreamer_raw_pixel_bgr "$grpm_ref" 0 "$grpm_bytes" "$grpm_w" "$grpm_x" "$grpm_y"); then
      GSTREAMER_PIXEL_REASON="pixel $grpm_xy of the reference could not be read (od is required)"
      return 3
    fi
    for grpm_index in 0 last; do
      if ! grpm_got=$(gstreamer_raw_pixel_bgr "$grpm_cap" "$grpm_index" "$grpm_bytes" "$grpm_w" "$grpm_x" "$grpm_y"); then
        GSTREAMER_PIXEL_REASON="pixel $grpm_xy of frame $grpm_index could not be read (od is required)"
        return 3
      fi
      grpm_diff=$(printf '%s %s\n' "$grpm_got" "$grpm_exp" | awk '{ m = 0; for (i = 1; i <= 3; i++) { d = $i - $(i + 3); if (d < 0) d = -d; if (d > m) m = d } print m }')
      log_info "pixel $grpm_xy frame $grpm_index: B G R = $grpm_got, reference $grpm_exp, largest channel difference $grpm_diff (limit $grpm_limit)"
      if ! numeric_compare "$grpm_diff" le "$grpm_limit"; then
        GSTREAMER_PIXEL_REASON="pixel $grpm_xy of frame $grpm_index is B G R $grpm_got, the reference has $grpm_exp (channel difference $grpm_diff, limit $grpm_limit)"
        return 2
      fi
    done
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
gstreamer_raw_reference_pair() {
  gstreamer_raw_reference_pipelines "$1" "$2" "$3" "$4 ! $5" "$4 ! $6" "$7" "$8"
  grrpa_rc=$?
  [ "$grrpa_rc" -eq 2 ] &&
    GSTREAMER_REFERENCE_REASON="the source cannot tell the reference from the control (difference $GSTREAMER_REFERENCE_MAD, needs more than $GSTREAMER_REFERENCE_MIN), choose an asymmetric static videotestsrc pattern such as smpte-rp-219"
  return "$grrpa_rc"
}

# gstreamer_raw_reference_pipelines <timeout> <dir> <id> <ref-pipeline> <ctl-pipeline> <frame-bytes> <max-mad>
# Same as gstreamer_raw_reference_pair for references that need several
# sources, such as a software compositor: each pipeline is complete except
# for its output, which is the last element named in it. Its one frame is
# converted to packed BGR and written to <dir>/<id>.ref.bgr and
# <dir>/<id>.control.bgr. Other branches of the pipeline may link to the
# last element by name (videotestsrc ! mix.sink_0 ... compositor name=mix).
# GSTREAMER_REFERENCE_MAD and GSTREAMER_REFERENCE_MIN hold the measured
# reference to control difference and the separation it must exceed.
# shellcheck disable=SC2034 # The GSTREAMER_REFERENCE_* values are read by the caller.
gstreamer_raw_reference_pipelines() {
  GSTREAMER_REFERENCE_REASON=""
  grrp_bgr="videoconvert ! video/x-raw,format=BGR"
  if ! gstreamer_run_finite_pipeline "$1" "$2/$3.ref.log" "$4 ! $grrp_bgr ! filesink location=$2/$3.ref.bgr"; then
    GSTREAMER_REFERENCE_REASON="software reference pipeline failed ($GSTREAMER_RUN_REASON), see $2/$3.ref.log"
    return 1
  fi
  if ! gstreamer_run_finite_pipeline "$1" "$2/$3.control.log" "$5 ! $grrp_bgr ! filesink location=$2/$3.control.bgr"; then
    GSTREAMER_REFERENCE_REASON="software control pipeline failed ($GSTREAMER_RUN_REASON), see $2/$3.control.log"
    return 1
  fi
  grrp_mad=$(gstreamer_raw_frame_mad "$2/$3.ref.bgr" 0 "$2/$3.control.bgr" 0 "$6")
  grrp_min=$(awk -v t="$7" 'BEGIN { print t * 4 }')
  GSTREAMER_REFERENCE_MAD=${grrp_mad:-n/a}
  GSTREAMER_REFERENCE_MIN=$grrp_min
  log_info "$3: reference vs control difference=${grrp_mad:-n/a} (must exceed $grrp_min)"
  if ! numeric_compare "${grrp_mad:-x}" gt "$grrp_min"; then
    GSTREAMER_REFERENCE_REASON="the software reference and control are too similar to tell the expected output from a wrong one (difference ${grrp_mad:-n/a}, needs more than $grrp_min), the frame size or the layout leaves too little visible difference"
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

# gstreamer_tensor_buffer_bytes <file> <type> <width> <height> <channels> <batch> [<buffers>]
# Bytes per buffer in a capture of qtimlvconverter output tensors written
# back to back by filesink (<type> u8, i8 or f32). The element writes each
# tensor without row padding at the start of its buffer, but sizes the
# buffers of its output pool with the row (<width> x <channels> elements)
# rounded up to the GPU alignment and the height rounded up to 4
# (gst_ml_video_converter_create_pool), and filesink writes the whole
# buffer. The candidates are the tensor size and that pool size for each
# power-of-two alignment up to 4096. With <buffers>, the number of buffers
# the pipeline pushed, the candidate that times <buffers> is the file size
# is printed. Otherwise, or when none is, the first candidate the file is a
# whole number of: a file can be both, for example 30 buffers padded from
# 384 to 512 bytes per row are 40 tensors. The padding after each tensor is
# the printed size minus the tensor size. Returns 1 when the file is empty
# or no candidate fits.
gstreamer_tensor_buffer_bytes() {
  case "$2" in
    u8|i8) gtbb_esize=1 ;;
    f32) gtbb_esize=4 ;;
    *) return 1 ;;
  esac
  for gtbb_value in "$3" "$4" "$5" "$6"; do
    is_decimal_in_range "$gtbb_value" 1 100000 || return 1
  done
  gtbb_size=$(gstreamer_file_size_bytes "$1") || return 1
  [ "$gtbb_size" -gt 0 ] || return 1
  gtbb_dense=$(($3 * $4 * $5 * $6 * gtbb_esize))
  gtbb_row=$(($3 * $5))
  gtbb_rows=$((($4 + 3) / 4 * 4))
  gtbb_list=$gtbb_dense
  gtbb_align=2
  while [ "$gtbb_align" -le 4096 ]; do
    gtbb_pool=$(($6 * ((gtbb_row + gtbb_align - 1) / gtbb_align * gtbb_align) * gtbb_rows * gtbb_esize))
    case " $gtbb_list " in
      *" $gtbb_pool "*) ;;
      *) [ "$gtbb_pool" -gt "$gtbb_dense" ] && gtbb_list="$gtbb_list $gtbb_pool" ;;
    esac
    gtbb_align=$((gtbb_align * 2))
  done
  gtbb_pick=""
  if is_decimal_in_range "${7:-}" 1 100000000; then
    for gtbb_value in $gtbb_list; do
      if [ $((gtbb_value * $7)) -eq "$gtbb_size" ]; then
        gtbb_pick=$gtbb_value
        break
      fi
    done
  fi
  if [ -z "$gtbb_pick" ]; then
    for gtbb_value in $gtbb_list; do
      if [ $((gtbb_size % gtbb_value)) -eq 0 ]; then
        gtbb_pick=$gtbb_value
        break
      fi
    done
  fi
  [ -n "$gtbb_pick" ] || return 1
  printf '%s\n' "$gtbb_pick"
  return 0
}

# gstreamer_tensor_regions_check <file> <type> <layout> <width> <height> <channels> <batch> <tensor|all> <tolerance> <border> <default> [<x,y,w,h=v0/v1/...>]...
# Checks the element values of a capture of qtimlvconverter output tensors
# written back to back by filesink. <type> is u8, i8 or f32 and <layout>
# nhwc (interleaved channels) or nchw (one plane per channel). One tensor
# holds <batch> images of <width> x <height> pixels and <channels> values,
# addressed as one image <batch> x <height> rows high: rows k x <height> to
# (k + 1) x <height> - 1 are batch slot k. Each element must be within
# <tolerance> of the value list of the last region that holds its pixel, or
# of <default> ("v0/v1/..." in tensor channel order, "-" leaves pixels
# outside every region unchecked). Pixels closer than <border> to a region
# edge inside the image are skipped, because scaling blends colours there.
# <tensor> selects one tensor by 0-based index, or all of them. Logs the
# observed minimum and maximum per region and channel and the first
# mismatching elements. Each tensor is read at the start of its buffer,
# whose size comes from gstreamer_tensor_buffer_bytes with
# GSTREAMER_TENSOR_BUFFERS, the number of buffers the caller's pipeline
# pushed (empty when unknown), and the padding after it is logged once per
# buffer size. Sets GSTREAMER_TENSOR_FRAMES to the number of complete
# tensors and GSTREAMER_TENSOR_REASON to the evidence. Returns 0 when every
# checked element matches, 2 when one does not, 3 when the capture holds no
# complete tensor or a partial one or od is missing, and 1 on a usage error.
# shellcheck disable=SC2034 # GSTREAMER_TENSOR_* results are read by the caller.
gstreamer_tensor_regions_check() {
  GSTREAMER_TENSOR_REASON=""
  GSTREAMER_TENSOR_FRAMES=0
  gtrc_file=$1
  gtrc_type=$2
  gtrc_layout=$3
  gtrc_w=$4
  gtrc_h=$5
  gtrc_c=$6
  gtrc_n=$7
  gtrc_sel=$8
  gtrc_tol=$9
  shift 9
  gtrc_border=$1
  gtrc_default=$2
  shift 2
  case "$gtrc_type" in
    u8) gtrc_size=1; gtrc_od=u1 ;;
    i8) gtrc_size=1; gtrc_od=d1 ;;
    f32) gtrc_size=4; gtrc_od=f4 ;;
    *) GSTREAMER_TENSOR_REASON="tensor type '$gtrc_type' is not u8, i8 or f32"; return 1 ;;
  esac
  case "$gtrc_layout" in
    nhwc|nchw) ;;
    *) GSTREAMER_TENSOR_REASON="tensor layout '$gtrc_layout' is not nhwc or nchw"; return 1 ;;
  esac
  for gtrc_value in "$gtrc_w" "$gtrc_h" "$gtrc_c" "$gtrc_n"; do
    is_decimal_in_range "$gtrc_value" 1 100000 || {
      GSTREAMER_TENSOR_REASON="tensor width, height, channels and batch must be positive integers (got $gtrc_w $gtrc_h $gtrc_c $gtrc_n)"
      return 1
    }
  done
  if ! is_unsigned_number "$gtrc_border" || ! numeric_compare "$gtrc_tol" ge 0 >/dev/null 2>&1; then
    GSTREAMER_TENSOR_REASON="tensor tolerance and border must be non-negative numbers (got '$gtrc_tol', '$gtrc_border')"
    return 1
  fi
  gtrc_regions=""
  for gtrc_region in "$@"; do
    printf '%s\n' "$gtrc_region" | grep -Eq '^[0-9]+,[0-9]+,[0-9]+,[0-9]+=-?[0-9.]+(/-?[0-9.]+)*$' || {
      GSTREAMER_TENSOR_REASON="tensor region '$gtrc_region' is not x,y,w,h=v0/v1/..."
      return 1
    }
    gtrc_regions="$gtrc_regions${gtrc_regions:+;}$gtrc_region"
  done
  gtrc_bytes=$((gtrc_w * gtrc_h * gtrc_c * gtrc_n * gtrc_size))
  if ! gtrc_buf=$(gstreamer_tensor_buffer_bytes "$gtrc_file" "$gtrc_type" "$gtrc_w" "$gtrc_h" "$gtrc_c" "$gtrc_n" "${GSTREAMER_TENSOR_BUFFERS:-}"); then
    gtrc_count=$(gstreamer_raw_frame_count "$gtrc_file" "$gtrc_bytes")
    GSTREAMER_TENSOR_FRAMES=${gtrc_count:-0}
    GSTREAMER_TENSOR_REASON="$gtrc_file ($(gstreamer_file_size_bytes "$gtrc_file" 2>/dev/null || echo 0) bytes) is not a whole number of ${gtrc_bytes}-byte tensors ($gtrc_type $gtrc_layout ${gtrc_n}x${gtrc_h}x${gtrc_w}x${gtrc_c}), with or without output pool padding"
    return 3
  fi
  if [ "$gtrc_buf" -gt "$gtrc_bytes" ] && [ "${GSTREAMER_TENSOR_PADDING_LOGGED:-}" != "$gtrc_buf" ]; then
    log_info "[tensor] each buffer is $gtrc_buf bytes: the $gtrc_bytes-byte tensor, then $((gtrc_buf - gtrc_bytes)) bytes of output pool padding (row of $gtrc_w x $gtrc_c elements rounded up to the GPU alignment), only the tensor is checked"
    GSTREAMER_TENSOR_PADDING_LOGGED=$gtrc_buf
  fi
  gtrc_count=$(gstreamer_raw_frame_count "$gtrc_file" "$gtrc_buf")
  GSTREAMER_TENSOR_FRAMES=$gtrc_count
  command -v od >/dev/null 2>&1 || {
    GSTREAMER_TENSOR_REASON="reading tensor values needs od (coreutils or BusyBox), it is not installed"
    return 3
  }
  gtrc_first=0
  gtrc_skip=0
  gtrc_len=$((gtrc_count * gtrc_buf))
  gtrc_stride=$gtrc_buf
  if [ "$gtrc_sel" != all ]; then
    if ! is_unsigned_number "$gtrc_sel" || [ "$gtrc_sel" -ge "$gtrc_count" ]; then
      GSTREAMER_TENSOR_REASON="tensor $gtrc_sel is not in $gtrc_file, it holds $gtrc_count"
      return 3
    fi
    gtrc_first=$gtrc_sel
    gtrc_skip=$((gtrc_sel * gtrc_buf))
    gtrc_len=$gtrc_bytes
    gtrc_stride=$gtrc_bytes
  fi
  gtrc_out=$(od -An -v -t"$gtrc_od" -j "$gtrc_skip" -N "$gtrc_len" "$gtrc_file" 2>/dev/null | awk \
    -v W="$gtrc_w" -v H="$gtrc_h" -v C="$gtrc_c" -v N="$gtrc_n" -v layout="$gtrc_layout" \
    -v tol="$gtrc_tol" -v border="$gtrc_border" -v def="$gtrc_default" -v regions="$gtrc_regions" \
    -v first="$gtrc_first" -v stride="$((gtrc_stride / gtrc_size))" '
    BEGIN {
      per = W * H * C * N; rows = H * N
      nr = (regions == "") ? 0 : split(regions, list, ";")
      for (r = 1; r <= nr; r++) {
        split(list[r], part, "="); split(part[1], g, ",")
        rx[r] = g[1] + 0; ry[r] = g[2] + 0; rw[r] = g[3] + 0; rh[r] = g[4] + 0
        nv = split(part[2], vals, "/")
        for (c = 0; c < C; c++) rv[r, c] = (c < nv) ? vals[c + 1] + 0 : vals[nv] + 0
        name[r] = part[1]
      }
      hasdef = (def != "-")
      if (hasdef) {
        nv = split(def, vals, "/")
        for (c = 0; c < C; c++) rv[0, c] = (c < nv) ? vals[c + 1] + 0 : vals[nv] + 0
        name[0] = (nr > 0) ? "outside the regions" : "whole tensor"
      }
      i = 0; checked = 0; bad = 0
    }
    {
      for (f = 1; f <= NF; f++) {
        # Elements past the tensor in its buffer are pool padding.
        v = $f + 0; t = int(i / stride); e = i % stride; i++
        if (e >= per) continue
        if (layout == "nhwc") {
          c = e % C; p = int(e / C); x = p % W; y = int(p / W)
        } else {
          x = e % W; q = int(e / W); yy = q % H; q = int(q / H); c = q % C
          y = int(q / C) * H + yy
        }
        hit = hasdef ? 0 : -1; near = 0
        for (r = 1; r <= nr; r++) {
          if (x >= rx[r] && x < rx[r] + rw[r] && y >= ry[r] && y < ry[r] + rh[r]) hit = r
          if (border > 0) {
            if (y >= ry[r] - border && y < ry[r] + rh[r] + border) {
              if (rx[r] > 0 && x >= rx[r] - border && x < rx[r] + border) near = 1
              ex = rx[r] + rw[r]
              if (ex < W && x >= ex - border && x < ex + border) near = 1
            }
            if (x >= rx[r] - border && x < rx[r] + rw[r] + border) {
              if (ry[r] > 0 && y >= ry[r] - border && y < ry[r] + border) near = 1
              ey = ry[r] + rh[r]
              if (ey < rows && y >= ey - border && y < ey + border) near = 1
            }
          }
        }
        if (hit < 0 || near) continue
        checked++
        k = hit SUBSEP c
        if (!(k in mn) || v < mn[k]) mn[k] = v
        if (!(k in mx) || v > mx[k]) mx[k] = v
        seen[hit] = 1
        d = v - rv[hit, c]; if (d < 0) d = -d
        if (d > tol) {
          bad++
          if (bad <= 5) printf "BAD tensor %d slot %d pixel %d,%d channel %d (%s) = %s, expected %s\n", t + first, int(y / H), x, y % H, c, name[hit], $f, rv[hit, c]
        }
      }
    }
    END {
      for (r = (hasdef ? 0 : 1); r <= nr; r++) {
        if (!(r in seen)) { printf "STAT %s: no pixel checked\n", name[r]; continue }
        s = ""; x = ""
        # A name followed by "(" is a function call to BusyBox awk, so the
        # separators are concatenated through variables.
        for (c = 0; c < C; c++) {
          sp = c ? " " : ""; sl = c ? "/" : ""
          s = s sp mn[r, c] "-" mx[r, c]; x = x sl rv[r, c]
        }
        printf "STAT %s: expected %s, observed min-max per channel %s\n", name[r], x, s
      }
      printf "SUMMARY %d %d %d\n", i, checked, bad
    }')
  printf '%s\n' "$gtrc_out" | grep -E '^(STAT|BAD) ' | sed 's/^/[tensor] /' | while IFS= read -r gtrc_line; do
    log_info "$gtrc_line"
  done
  gtrc_sum=$(printf '%s\n' "$gtrc_out" | sed -n 's/^SUMMARY //p')
  gtrc_read=${gtrc_sum%% *}
  gtrc_bad=${gtrc_sum##* }
  gtrc_checked=$(printf '%s\n' "$gtrc_sum" | awk '{ print $2 }')
  if [ -z "$gtrc_sum" ] || [ "$gtrc_read" -ne $((gtrc_len / gtrc_size)) ]; then
    GSTREAMER_TENSOR_REASON="od read ${gtrc_read:-no} of $((gtrc_len / gtrc_size)) $gtrc_type values from $gtrc_file"
    return 3
  fi
  if [ "$gtrc_checked" -eq 0 ]; then
    GSTREAMER_TENSOR_REASON="no tensor element was checked, the regions and border leave nothing to compare"
    return 1
  fi
  if [ "$gtrc_bad" -gt 0 ]; then
    GSTREAMER_TENSOR_REASON="$gtrc_bad of $gtrc_checked checked $gtrc_type values differ by more than $gtrc_tol, first: $(printf '%s\n' "$gtrc_out" | sed -n 's/^BAD //p' | head -n 1)"
    return 2
  fi
  GSTREAMER_TENSOR_REASON="$gtrc_checked $gtrc_type values within $gtrc_tol"
  return 0
}

# gstreamer_mlvconverter_operation <operation> <tolerance> <source-options>
# One qtimlvconverter conversion with exactly known tensor values, shared by
# the concurrency, stability and KPI tests. The input is a videotestsrc
# solid colour 0x2080C0 (R G B 32 128 192) in RGBA, so no software reference
# is needed:
#   layout:      320x240 to UINT8 NCHW <<1,3,192,256>> with subpixel-layout
#                reverse, every value B G R 192 128 32.
#   disposition: a 160x160 square with white bars to 320x160, to UINT8
#                <<1,224,224,3>> with image-disposition centre, the image in
#                rows 56 to 167 and zero elsewhere.
#   normalize:   320x240 to FLOAT32 <<1,192,256,3>> with mean 0.5 and sigma
#                2, values (x / 255 - 0.5) * 2.
#   batch:       320x240 to UINT8 <<2,96,128,3>> in image-batch-non-cumulative
#                mode, slot 0 the colour and slot 1 zero.
# <tolerance> is the largest value difference on the 0-255 input scale and
# <source-options> are videotestsrc options such as "num-buffers=30".
# Sets ML_OP_SRC (the input branch), ML_OP_PROPS (qtimlvconverter
# properties), ML_OP_CAPS (the tensor caps), ML_OP_TYPE, ML_OP_LAYOUT,
# ML_OP_W, ML_OP_H, ML_OP_C, ML_OP_N, ML_OP_TOL, ML_OP_BORDER, ML_OP_DEFAULT
# and ML_OP_REGIONS (space-separated, the arguments of
# gstreamer_tensor_regions_check), ML_OP_BYTES (bytes per tensor) and
# ML_OP_WHAT (the expected content). Returns 1 for an unknown operation.
# shellcheck disable=SC2034 # The ML_OP_* values are read by the caller.
gstreamer_mlvconverter_operation() {
  gmo_src="videotestsrc $3 pattern=solid-color foreground-color=0xFF2080C0"
  gmo_caps="video/x-raw,format=RGBA,width=320,height=240,framerate=30/1"
  ML_OP_TOL=$2
  ML_OP_BORDER=0
  ML_OP_REGIONS=""
  ML_OP_N=1
  ML_OP_C=3
  case "$1" in
    layout)
      ML_OP_SRC="$gmo_src ! $gmo_caps"
      ML_OP_PROPS="subpixel-layout=reverse"
      ML_OP_TYPE=u8; ML_OP_LAYOUT=nchw; ML_OP_W=256; ML_OP_H=192
      ML_OP_CAPS="neural-network/tensors,type=UINT8,dimensions=<<1,3,192,256>>"
      ML_OP_DEFAULT=192/128/32
      ML_OP_WHAT="NCHW planes B G R 192 128 32" ;;
    disposition)
      ML_OP_SRC="$gmo_src ! video/x-raw,format=RGBA,width=160,height=160,framerate=30/1 ! videobox left=-80 right=-80 fill=white ! video/x-raw,width=320,height=160"
      ML_OP_PROPS="image-disposition=centre"
      ML_OP_TYPE=u8; ML_OP_LAYOUT=nhwc; ML_OP_W=224; ML_OP_H=224
      ML_OP_CAPS="neural-network/tensors,type=UINT8,dimensions=<<1,224,224,3>>"
      ML_OP_BORDER=2
      ML_OP_DEFAULT=0/0/0
      ML_OP_REGIONS="0,56,224,112=255/255/255 56,56,112,112=32/128/192"
      ML_OP_WHAT="the centred image in rows 56 to 167, zero elsewhere" ;;
    normalize)
      ML_OP_SRC="$gmo_src ! $gmo_caps"
      ML_OP_PROPS="mean=\"<(double)0.5,(double)0.5,(double)0.5>\" sigma=\"<(double)2.0,(double)2.0,(double)2.0>\""
      ML_OP_TYPE=f32; ML_OP_LAYOUT=nhwc; ML_OP_W=256; ML_OP_H=192
      ML_OP_CAPS="neural-network/tensors,type=FLOAT32,dimensions=<<1,192,256,3>>"
      ML_OP_DEFAULT=$(awk 'BEGIN { printf "%.6f/%.6f/%.6f", (32 / 255 - 0.5) * 2, (128 / 255 - 0.5) * 2, (192 / 255 - 0.5) * 2 }')
      ML_OP_TOL=$(awk -v t="$2" 'BEGIN { printf "%.6f", t / 255 * 2 + 0.000001 }')
      ML_OP_WHAT="FLOAT32 (x / 255 - 0.5) * 2 = $ML_OP_DEFAULT" ;;
    batch)
      ML_OP_SRC="$gmo_src ! $gmo_caps"
      ML_OP_PROPS="mode=image-batch-non-cumulative"
      ML_OP_TYPE=u8; ML_OP_LAYOUT=nhwc; ML_OP_W=128; ML_OP_H=96; ML_OP_N=2
      ML_OP_CAPS="neural-network/tensors,type=UINT8,dimensions=<<2,96,128,3>>"
      ML_OP_DEFAULT=0/0/0
      ML_OP_REGIONS="0,0,128,96=32/128/192"
      ML_OP_WHAT="batch slot 0 the colour, slot 1 zero" ;;
    *) return 1 ;;
  esac
  gmo_size=1
  [ "$ML_OP_TYPE" = f32 ] && gmo_size=4
  ML_OP_BYTES=$((ML_OP_W * ML_OP_H * ML_OP_C * ML_OP_N * gmo_size))
  return 0
}

# gstreamer_mlvconverter_operations_supported <inspect-file>
# True when the qtimlvconverter build described by <inspect-file> offers
# every setting gstreamer_mlvconverter_operation uses: subpixel-layout
# reverse, image-disposition centre, mode image-batch-non-cumulative and the
# mean and sigma properties. Otherwise sets GSTREAMER_MLOP_REASON to the
# missing settings and returns 1.
gstreamer_mlvconverter_operations_supported() {
  GSTREAMER_MLOP_REASON=""
  for gmos_pair in subpixel-layout=reverse image-disposition=centre mode=image-batch-non-cumulative; do
    gmos_prop=${gmos_pair%%=*}
    gmos_nick=${gmos_pair#*=}
    if ! gstreamer_inspect_enum_nicks "$1" "$gmos_prop" | grep -qx -- "$gmos_nick"; then
      GSTREAMER_MLOP_REASON="$GSTREAMER_MLOP_REASON, $gmos_prop '$gmos_nick'"
    fi
  done
  for gmos_prop in mean sigma; do
    gstreamer_inspect_has_property "$1" "$gmos_prop" ||
      GSTREAMER_MLOP_REASON="$GSTREAMER_MLOP_REASON, property $gmos_prop"
  done
  GSTREAMER_MLOP_REASON=${GSTREAMER_MLOP_REASON#, }
  [ -z "$GSTREAMER_MLOP_REASON" ]
}

# gstreamer_ml_labels_write <file> <0xRRGGBBAA>...
# Writes a qtimlpostprocess labels file in the JSON form of
# qti-labels-parser.h, one entry per colour with ids 0, 1, ... and labels
# "class0", "class1", ... The JSON form names every colour explicitly, the
# plain text form takes them from a built-in palette. Returns 1 when a
# colour is not 0xRRGGBBAA or the file cannot be written.
gstreamer_ml_labels_write() {
  gmlw_file=$1
  shift
  gmlw_id=0
  gmlw_json=""
  for gmlw_color in "$@"; do
    case "$gmlw_color" in
      0x[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) ;;
      *) return 1 ;;
    esac
    gmlw_json="$gmlw_json${gmlw_json:+, }{ \"id\": $gmlw_id, \"label\": \"class$gmlw_id\", \"color\": \"$gmlw_color\" }"
    gmlw_id=$((gmlw_id + 1))
  done
  printf '[ %s ]\n' "$gmlw_json" >"$gmlw_file" 2>/dev/null
}

# gstreamer_ml_argmax <v0/v1/...>
# Prints the 0-based index of the largest value, the first one on a tie,
# as an argmax segmentation module picks the class of a tensor element.
gstreamer_ml_argmax() {
  printf '%s\n' "$1" | awk -F/ '{ best = 1; for (i = 2; i <= NF; i++) if ($i + 0 > $best + 0) best = i; print best - 1 }'
}

# gstreamer_imsdk_module_files <plugin>
# Prints the runtime module files (*.so) an IMSDK plugin loads from
# <libdir>/imsdk/<plugin>/modules, one path per line, looking under
# /usr/lib, /usr/lib64 and the multiarch /usr/lib/<triplet>. Prints nothing
# when no module file is installed. Always returns 0.
gstreamer_imsdk_module_files() {
  for gimf_dir in /usr/lib/imsdk/"$1"/modules /usr/lib64/imsdk/"$1"/modules /usr/lib/*/imsdk/"$1"/modules; do
    [ -d "$gimf_dir" ] || continue
    for gimf_file in "$gimf_dir"/*.so; do
      [ -f "$gimf_file" ] && printf '%s\n' "$gimf_file"
    done
  done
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

# gstreamer_vcomposer_operation <operation> <width> <height> <source-options>
# One qtivcomposer composition of <width>x<height> inputs, shared by the
# concurrency and stability tests:
#   grid:       two inputs scaled to half size side by side, RGBA, output
#               <width>x<height>/2. The control swaps the two cells.
#   overlay:    a three-quarter size input on the first pad raised above a
#               full-size input on the second pad by zorder, against pad
#               order, NV12. The small input is the black and white spokes
#               pattern, its edges are in luma only, so the check does not
#               depend on how the element resamples NV12 chroma. The control
#               uses the opposite zorder, which is also what a composer that
#               ignores zorder draws.
#   blend:      a full-size input blended over another with alpha 0.25,
#               RGBA. The control is opaque.
#   background: a half-size input in the centre of a 0x2080C0FF background,
#               NV12. The control has the default black background. Both
#               go through NV12 like the output, the solid colour layer is
#               BGRA.
# Every placed input gets explicit position and dimensions. Sets
# VC_OP_INPUTS (the input branches linked to dut.sink_N, each videotestsrc
# with <source-options> such as "num-buffers=30", non-live sources only, a
# live aggregator may repeat frames),
# VC_OP_PROPS (qtivcomposer properties), VC_OP_OUT_CAPS, VC_OP_W, VC_OP_H
# and VC_OP_OUT_FORMAT (the expected output), and VC_OP_REF and VC_OP_CTL
# (one-frame software compositor reference and negative control pipelines
# for gstreamer_raw_reference_pipelines). Returns 1 for an unknown operation.
# shellcheck disable=SC2034 # The VC_OP_* values are read by the caller.
gstreamer_vcomposer_operation() {
  gvco_w=$2
  gvco_h=$3
  gvco_hw=$((gvco_w / 2))
  gvco_hh=$((gvco_h / 2))
  case "$1" in
    grid)
      gvco_fmt=RGBA
      VC_OP_W=$gvco_w; VC_OP_H=$gvco_hh
      gvco_full="video/x-raw,format=$gvco_fmt,width=$gvco_w,height=$gvco_h,framerate=30/1"
      VC_OP_INPUTS="videotestsrc $4 pattern=smpte-rp-219 ! $gvco_full ! dut.sink_0 videotestsrc $4 pattern=gradient ! $gvco_full ! dut.sink_1"
      VC_OP_PROPS="sink_0::position=<0,0> sink_0::dimensions=<$gvco_hw,$gvco_hh> sink_1::position=<$gvco_hw,0> sink_1::dimensions=<$gvco_hw,$gvco_hh>"
      # The reference scales with a bilinear filter, as the GPU samples.
      gvco_scale="videoscale method=bilinear ! video/x-raw,width=$gvco_hw,height=$gvco_hh"
      gvco_in="videotestsrc num-buffers=1 pattern=smpte-rp-219 ! $gvco_full ! $gvco_scale ! ref.sink_0 videotestsrc num-buffers=1 pattern=gradient ! $gvco_full ! $gvco_scale ! ref.sink_1"
      gvco_out="video/x-raw,width=$VC_OP_W,height=$VC_OP_H"
      VC_OP_REF="$gvco_in compositor name=ref background=black sink_1::xpos=$gvco_hw ! $gvco_out"
      VC_OP_CTL="$gvco_in compositor name=ref background=black sink_0::xpos=$gvco_hw ! $gvco_out" ;;
    overlay)
      gvco_fmt=NV12
      VC_OP_W=$gvco_w; VC_OP_H=$gvco_h
      gvco_sw=$((gvco_w * 3 / 4)); gvco_sh=$((gvco_h * 3 / 4))
      gvco_sx=$((gvco_w / 8)); gvco_sy=$((gvco_h / 8))
      gvco_full="video/x-raw,format=$gvco_fmt,width=$gvco_w,height=$gvco_h,framerate=30/1"
      gvco_small="video/x-raw,format=$gvco_fmt,width=$gvco_sw,height=$gvco_sh,framerate=30/1"
      # The small input is on the first pad, so pad order alone puts it
      # below the full-size one and only a working zorder raises it.
      VC_OP_INPUTS="videotestsrc $4 pattern=spokes ! $gvco_small ! dut.sink_0 videotestsrc $4 pattern=smpte-rp-219 ! $gvco_full ! dut.sink_1"
      VC_OP_PROPS="sink_0::zorder=1 sink_1::zorder=0 sink_0::position=<$gvco_sx,$gvco_sy> sink_0::dimensions=<$gvco_sw,$gvco_sh>"
      gvco_in="videotestsrc num-buffers=1 pattern=spokes ! $gvco_small ! ref.sink_0 videotestsrc num-buffers=1 pattern=smpte-rp-219 ! $gvco_full ! ref.sink_1"
      VC_OP_REF="$gvco_in compositor name=ref background=black sink_0::zorder=1 sink_1::zorder=0 sink_0::xpos=$gvco_sx sink_0::ypos=$gvco_sy"
      VC_OP_CTL="$gvco_in compositor name=ref background=black sink_0::zorder=0 sink_1::zorder=1 sink_0::xpos=$gvco_sx sink_0::ypos=$gvco_sy" ;;
    blend)
      gvco_fmt=RGBA
      VC_OP_W=$gvco_w; VC_OP_H=$gvco_h
      gvco_full="video/x-raw,format=$gvco_fmt,width=$gvco_w,height=$gvco_h,framerate=30/1"
      VC_OP_INPUTS="videotestsrc $4 pattern=smpte-rp-219 ! $gvco_full ! dut.sink_0 videotestsrc $4 pattern=checkers-8 ! $gvco_full ! dut.sink_1"
      VC_OP_PROPS="sink_1::alpha=0.25"
      gvco_in="videotestsrc num-buffers=1 pattern=smpte-rp-219 ! $gvco_full ! ref.sink_0 videotestsrc num-buffers=1 pattern=checkers-8 ! $gvco_full ! ref.sink_1"
      VC_OP_REF="$gvco_in compositor name=ref background=black sink_1::alpha=0.25"
      VC_OP_CTL="$gvco_in compositor name=ref background=black sink_1::alpha=1.0" ;;
    background)
      gvco_fmt=NV12
      VC_OP_W=$gvco_w; VC_OP_H=$gvco_h
      gvco_qx=$((gvco_w / 4)); gvco_qy=$((gvco_h / 4))
      gvco_small="video/x-raw,format=$gvco_fmt,width=$gvco_hw,height=$gvco_hh,framerate=30/1"
      VC_OP_INPUTS="videotestsrc $4 pattern=smpte-rp-219 ! $gvco_small ! dut.sink_0"
      VC_OP_PROPS="background=0x2080C0FF sink_0::position=<$gvco_qx,$gvco_qy> sink_0::dimensions=<$gvco_hw,$gvco_hh>"
      VC_OP_REF="videotestsrc num-buffers=1 pattern=solid-color foreground-color=0xFF2080C0 ! video/x-raw,format=BGRA,width=$gvco_w,height=$gvco_h,framerate=30/1 ! ref.sink_0 videotestsrc num-buffers=1 pattern=smpte-rp-219 ! $gvco_small ! ref.sink_1 compositor name=ref background=black sink_0::zorder=0 sink_1::zorder=1 sink_1::xpos=$gvco_qx sink_1::ypos=$gvco_qy ! videoconvert ! video/x-raw,format=$gvco_fmt"
      VC_OP_CTL="videotestsrc num-buffers=1 pattern=smpte-rp-219 ! $gvco_small ! ref.sink_0 compositor name=ref background=black sink_0::xpos=$gvco_qx sink_0::ypos=$gvco_qy ! video/x-raw,width=$gvco_w,height=$gvco_h ! videoconvert ! video/x-raw,format=$gvco_fmt" ;;
    *) return 1 ;;
  esac
  VC_OP_OUT_FORMAT=$gvco_fmt
  VC_OP_OUT_CAPS="video/x-raw,format=$gvco_fmt,width=$VC_OP_W,height=$VC_OP_H"
  return 0
}

# gstreamer_kernel_window_faults <mark> <out-dir> <what>
# Checks the kernel log written since kernel_log_mark printed <mark> for
# faults of the GPU and dma-buf paths that GStreamer hardware elements use:
# msm/KGSL GPU fault, page-fault and hang reports (gpu_kernel_log_faults from
# lib_display.sh, when sourced) and oops, BUG and WARNING blocks attributed to
# the GPU, GEM or dma-buf code (kernel_fault_report, which logs faults of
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
  kernel_fault_report "$gkwf_window" 'msm_gpu|adreno|a[2-8]xx_|msm_gem|kgsl|dma_buf|dma-buf|dma_heap' "$2" "$3"
  gkwf_rc=$?
  if [ "$gkwf_rc" -eq 0 ]; then
    GSTREAMER_FAULT_REASON="kernel fault in the GPU or dma-buf path during $3: $(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$2/kernel-faults.log" 2>/dev/null | cut -c1-200)"
    return 0
  fi
  [ "$gkwf_rc" -eq 2 ] && return 2
  return 1
}

# ==================== RGBA shape checks and qtivoverlay drawings ====================
# qtivoverlay draws in place through the IMSDK video converter engine, whose
# GLES and C2D backends take only FD (dma-buf) backed frames
# (gles-video-converter.cc and c2d-video-converter.c: "buffer memory is not FD
# backed"). qtivoverlay offers no buffer pool upstream, so a frame from
# videotestsrc or pngdec reaches it in system memory and every draw fails with
# "Failed to apply overlays!". qtivtransform between equal input and output
# caps passes the frames through unchanged, but it offers its dma-buf image
# pool upstream (videotransform.c propose_allocation), so the source writes
# its frames into dma-buf memory. Put GSTREAMER_VOVERLAY_FEED right before
# qtivoverlay, after a caps filter that fixes the format and size.
# shellcheck disable=SC2034 # Used by the IMSDK_VOverlay runners.
GSTREAMER_VOVERLAY_FEED="qtivtransform"
# The dma-buf frames keep the GPU stride and height alignment
# (gst_video_retrieve_gpu_alignment), so written as they are a raw file would
# not hold packed WIDTHxHEIGHT RGBA frames. Two lossless channel swaps by
# videoconvert copy each frame into packed system-memory RGBA (one
# videoconvert between equal caps is a passthrough and would copy nothing).
# Put GSTREAMER_VOVERLAY_PACK between qtivoverlay and a raw filesink.
# shellcheck disable=SC2034 # Used by the IMSDK_VOverlay runners.
GSTREAMER_VOVERLAY_PACK="videoconvert ! video/x-raw,format=BGRA ! videoconvert ! video/x-raw,format=RGBA"

# gstreamer_voverlay_error <log>
# Prints the first ERROR line of qtivoverlay or of the IMSDK
# video-converter-engine in a pipeline log written with GST_DEBUG at level 1
# or higher for those categories and GST_DEBUG_NO_COLOR=1, from the category
# name on, such as "video-converter-engine gles-video-converter.cc:324:...
# Output buffer memory is not FD backed!". The pipeline error ("Internal data
# stream error") does not name the failed call, this line does. Prints
# nothing when there is none. Always returns 0.
gstreamer_voverlay_error() {
  grep -m 1 -E 'ERROR[[:space:]]+(qtivoverlay|video-converter-engine)[[:space:]]' "$1" 2>/dev/null |
    sed 's/^.*ERROR[[:space:]]*//' | cut -c1-220
  return 0
}

# gstreamer_hex_rgb <0xRRGGBB|0xRRGGBBAA>
# Prints the colour as decimal R/G/B, the form the RGBA pixel checks take.
# Returns 1 when the value is not 0xRRGGBB or 0xRRGGBBAA.
gstreamer_hex_rgb() {
  printf '%s\n' "$1" | grep -Eq '^0x[0-9A-Fa-f]{6}([0-9A-Fa-f]{2})?$' || return 1
  printf '%d/%d/%d\n' "0x$(printf '%s' "$1" | cut -c3-4)" "0x$(printf '%s' "$1" | cut -c5-6)" "0x$(printf '%s' "$1" | cut -c7-8)"
}

# gstreamer_rgb_midpoint_tolerance <R/G/B> <R/G/B>
# Prints half the largest channel difference of two colours: a pixel within
# that tolerance of one colour is closer to it than to the other, so a line
# blended with the background by scaling still counts as drawn.
gstreamer_rgb_midpoint_tolerance() {
  printf '%s %s\n' "$1" "$2" | tr '/' ' ' |
    awk 'NF == 6 { m = 0; for (c = 1; c <= 3; c++) { d = $c - $(c + 3); if (d < 0) d = -d; if (d > m) m = d } print int(m / 2); ok = 1 } END { exit !ok }'
}

# gstreamer_rgba_shape_check <file> <index|last> <width> <height> <tolerance> <border> <outside> <shape=colour>...
# Checks one frame of a packed RGBA capture against filled shapes drawn on
# a solid background. <shape> is rect:X,Y,W,H, circle:CX,CY,R or
# poly:X0,Y0,X1,Y1,... (3 to 20 points, even-odd fill), <colour> and
# <outside> are R/G/B or "-" (not checked). A pixel centre inside a shape
# must hold the colour of the last shape that contains it, a pixel outside
# every shape must hold <outside>. Pixels closer than <border> to any shape
# outline are not checked, because drawing at a lower resolution and
# scaling blend the colours there. Alpha is not checked. Every channel may
# differ by <tolerance>. Logs the checked count and observed minimum and
# maximum per class and the first mismatching pixels, and counts the
# mismatches that hold the expected colour with red and blue swapped.
# Sets GSTREAMER_SHAPE_REASON to the evidence and GSTREAMER_SHAPE_FRAMES to
# the number of complete frames. Returns 0 when every checked pixel
# matches, 2 when one does not, 3 when the frame is not in the capture or
# od is missing, and 1 on a usage error.
# shellcheck disable=SC2034 # GSTREAMER_SHAPE_* results are read by the caller.
gstreamer_rgba_shape_check() {
  GSTREAMER_SHAPE_REASON=""
  GSTREAMER_SHAPE_FRAMES=0
  grsc_file=$1
  grsc_index=$2
  grsc_w=$3
  grsc_h=$4
  grsc_tol=$5
  grsc_border=$6
  grsc_outside=$7
  shift 7
  if ! is_decimal_in_range "$grsc_w" 1 16384 || ! is_decimal_in_range "$grsc_h" 1 16384 ||
    ! is_unsigned_number "$grsc_tol" || ! is_unsigned_number "$grsc_border"; then
    GSTREAMER_SHAPE_REASON="width, height, tolerance and border must be non-negative integers (got '$grsc_w' '$grsc_h' '$grsc_tol' '$grsc_border')"
    return 1
  fi
  grsc_rgb='[0-9]+/[0-9]+/[0-9]+'
  printf '%s\n' "$grsc_outside" | grep -Eq "^(-|$grsc_rgb)\$" || {
    GSTREAMER_SHAPE_REASON="outside colour '$grsc_outside' is not R/G/B or -"
    return 1
  }
  grsc_shapes=""
  for grsc_shape in "$@"; do
    printf '%s\n' "$grsc_shape" | grep -Eq "^(rect:[0-9]+(,[0-9]+){3}|circle:[0-9]+(,[0-9]+){2}|poly:[0-9]+(,[0-9]+){5,39})=(-|$grsc_rgb)\$" || {
      GSTREAMER_SHAPE_REASON="shape '$grsc_shape' is not rect:X,Y,W,H, circle:CX,CY,R or poly:X0,Y0,... (3 to 20 points) followed by =R/G/B or =-"
      return 1
    }
    case "$grsc_shape" in
      poly:*)
        grsc_n=$(printf '%s\n' "${grsc_shape%%=*}" | tr -cd , | wc -c)
        if [ $((grsc_n % 2)) -ne 1 ]; then
          GSTREAMER_SHAPE_REASON="polygon '$grsc_shape' has an odd number of coordinates"
          return 1
        fi
        ;;
    esac
    grsc_shapes="$grsc_shapes${grsc_shapes:+;}$grsc_shape"
  done
  grsc_bytes=$((grsc_w * grsc_h * 4))
  grsc_count=$(gstreamer_raw_frame_count "$grsc_file" "$grsc_bytes")
  GSTREAMER_SHAPE_FRAMES=${grsc_count:-0}
  if [ "${grsc_count:-0}" -eq 0 ] 2>/dev/null || ! gstreamer_raw_frame_count "$grsc_file" "$grsc_bytes" >/dev/null; then
    GSTREAMER_SHAPE_REASON="$grsc_file ($(gstreamer_file_size_bytes "$grsc_file" 2>/dev/null || echo 0) bytes) is not a whole number of ${grsc_w}x$grsc_h RGBA frames ($grsc_bytes bytes each)"
    return 3
  fi
  [ "$grsc_index" = last ] && grsc_index=$((grsc_count - 1))
  if ! is_unsigned_number "$grsc_index" || [ "$grsc_index" -ge "$grsc_count" ]; then
    GSTREAMER_SHAPE_REASON="frame $grsc_index is not in $grsc_file, it holds $grsc_count"
    return 3
  fi
  command -v od >/dev/null 2>&1 || {
    GSTREAMER_SHAPE_REASON="reading pixels needs od (coreutils or BusyBox), it is not installed"
    return 3
  }
  grsc_out=$(od -An -v -tu1 -j $((grsc_index * grsc_bytes)) -N "$grsc_bytes" "$grsc_file" 2>/dev/null | awk \
    -v W="$grsc_w" -v tol="$grsc_tol" -v border="$grsc_border" -v outside="$grsc_outside" -v shapes="$grsc_shapes" '
    function absv(v) { return (v < 0) ? -v : v }
    # Squared distance from the point to the segment, no math library
    # needed (BusyBox awk may be built without one).
    function segdist2(qx, qy, ax, ay, bx, by,    dx, dy, t, l) {
      dx = bx - ax; dy = by - ay; l = dx * dx + dy * dy
      t = (l > 0) ? ((qx - ax) * dx + (qy - ay) * dy) / l : 0
      if (t < 0) t = 0
      if (t > 1) t = 1
      dx = ax + t * dx - qx; dy = ay + t * dy - qy
      return dx * dx + dy * dy
    }
    # Sets IN (1 inside) and NEAR (1 closer than border to the outline) of
    # shape k, comparing squared distances.
    function measure(k, qx, qy,    j, n, ax, ay, bx, by, d, dx, dy, x1, y1, r) {
      IN = 0; NEAR = 0
      if (typ[k] == "rect") {
        x1 = sx[k, 0] + sx[k, 1]; y1 = sy[k, 0] + sy[k, 1]
        if (qx > sx[k, 0] && qx < x1 && qy > sy[k, 0] && qy < y1) {
          IN = 1
          if (qx - sx[k, 0] < border || x1 - qx < border || qy - sy[k, 0] < border || y1 - qy < border) NEAR = 1
        } else {
          dx = (qx < sx[k, 0]) ? sx[k, 0] - qx : ((qx > x1) ? qx - x1 : 0)
          dy = (qy < sy[k, 0]) ? sy[k, 0] - qy : ((qy > y1) ? qy - y1 : 0)
          if (dx * dx + dy * dy < border * border) NEAR = 1
        }
      } else if (typ[k] == "circle") {
        dx = qx - sx[k, 0]; dy = qy - sy[k, 0]; d = dx * dx + dy * dy; r = sx[k, 1]
        IN = (d < r * r) ? 1 : 0
        if (d < (r + border) * (r + border) && (r <= border || d > (r - border) * (r - border))) NEAR = 1
      } else {
        n = np[k]
        for (j = 0; j < n; j++) {
          ax = sx[k, j]; ay = sy[k, j]; bx = sx[k, (j + 1) % n]; by = sy[k, (j + 1) % n]
          if (((ay > qy) != (by > qy)) && (qx < (bx - ax) * (qy - ay) / (by - ay) + ax)) IN = 1 - IN
          if (!NEAR && segdist2(qx, qy, ax, ay, bx, by) < border * border) NEAR = 1
        }
      }
    }
    function setcolor(k, spec,    v) {
      if (spec == "-") { has[k] = 0; return }
      split(spec, v, "/"); has[k] = 1; er[k] = v[1] + 0; eg[k] = v[2] + 0; eb[k] = v[3] + 0
    }
    BEGIN {
      ns = split(shapes, list, ";")
      for (k = 1; k <= ns; k++) {
        split(list[k], part, "="); setcolor(k, part[2])
        c = index(part[1], ":"); typ[k] = substr(part[1], 1, c - 1)
        nv = split(substr(part[1], c + 1), v, ",")
        if (typ[k] == "rect") {
          sx[k, 0] = v[1]; sy[k, 0] = v[2]; sx[k, 1] = v[3]; sy[k, 1] = v[4]
          lx[k] = v[1]; ly[k] = v[2]; hx[k] = v[1] + v[3]; hy[k] = v[2] + v[4]
        } else if (typ[k] == "circle") {
          sx[k, 0] = v[1]; sy[k, 0] = v[2]; sx[k, 1] = v[3]
          lx[k] = v[1] - v[3]; ly[k] = v[2] - v[3]; hx[k] = v[1] + v[3]; hy[k] = v[2] + v[3]
        } else {
          np[k] = int(nv / 2); lx[k] = 1e9; ly[k] = 1e9; hx[k] = -1e9; hy[k] = -1e9
          for (j = 0; j < np[k]; j++) {
            sx[k, j] = v[2 * j + 1]; sy[k, j] = v[2 * j + 2]
            if (sx[k, j] < lx[k]) lx[k] = sx[k, j]
            if (sx[k, j] > hx[k]) hx[k] = sx[k, j]
            if (sy[k, j] < ly[k]) ly[k] = sy[k, j]
            if (sy[k, j] > hy[k]) hy[k] = sy[k, j]
          }
        }
        cname[k] = "shape " k " (" list[k] ")"
      }
      setcolor(0, outside); cname[0] = "outside the shapes"
      i = 0; checked = 0; bad = 0; swapped = 0
    }
    {
      for (f = 1; f <= NF; f++) {
        ch = i % 4
        if (ch == 0) R = $f + 0
        else if (ch == 1) G = $f + 0
        else if (ch == 2) B = $f + 0
        else {
          p = int(i / 4); x = p % W; y = int(p / W); qx = x + 0.5; qy = y + 0.5
          hit = 0; near = 0
          for (k = 1; k <= ns; k++) {
            if (qx < lx[k] - border || qx > hx[k] + border || qy < ly[k] - border || qy > hy[k] + border) continue
            measure(k, qx, qy)
            if (NEAR) near = 1
            if (IN) hit = k
          }
          if (!near && has[hit]) {
            checked++; n[hit]++
            if (!(hit in mnr) || R < mnr[hit]) mnr[hit] = R
            if (!(hit in mxr) || R > mxr[hit]) mxr[hit] = R
            if (!(hit in mng) || G < mng[hit]) mng[hit] = G
            if (!(hit in mxg) || G > mxg[hit]) mxg[hit] = G
            if (!(hit in mnb) || B < mnb[hit]) mnb[hit] = B
            if (!(hit in mxb) || B > mxb[hit]) mxb[hit] = B
            if (absv(R - er[hit]) > tol || absv(G - eg[hit]) > tol || absv(B - eb[hit]) > tol) {
              bad++; nb[hit]++
              if (absv(R - eb[hit]) <= tol && absv(G - eg[hit]) <= tol && absv(B - er[hit]) <= tol) swapped++
              if (bad <= 5) printf "BAD pixel %d,%d (%s) R G B %d %d %d, expected %d %d %d\n", x, y, cname[hit], R, G, B, er[hit], eg[hit], eb[hit]
            }
          }
        }
        i++
      }
    }
    END {
      for (k = 0; k <= ns; k++) {
        if (!has[k]) continue
        if (!(k in n)) { printf "STAT %s: no pixel checked\n", cname[k]; continue }
        printf "STAT %s: %d pixels, %d mismatching, expected R G B %d %d %d, observed R %d-%d G %d-%d B %d-%d\n", cname[k], n[k], nb[k] + 0, er[k], eg[k], eb[k], mnr[k], mxr[k], mng[k], mxg[k], mnb[k], mxb[k]
      }
      printf "SUMMARY %d %d %d %d\n", i, checked, bad, swapped
    }')
  printf '%s\n' "$grsc_out" | grep -E '^(STAT|BAD) ' | sed 's/^/[shape] /' | while IFS= read -r grsc_line; do
    log_info "$grsc_line"
  done
  grsc_sum=$(printf '%s\n' "$grsc_out" | sed -n 's/^SUMMARY //p')
  # shellcheck disable=SC2086 # the summary is four numbers.
  set -- $grsc_sum
  if [ $# -ne 4 ] || [ "$1" -ne "$grsc_bytes" ]; then
    GSTREAMER_SHAPE_REASON="od read ${1:-no} of $grsc_bytes bytes of frame $grsc_index from $grsc_file"
    return 3
  fi
  if [ "$2" -eq 0 ]; then
    GSTREAMER_SHAPE_REASON="no pixel was checked, the shapes and border $grsc_border leave nothing to compare"
    return 1
  fi
  if [ "$3" -gt 0 ]; then
    GSTREAMER_SHAPE_REASON="frame $grsc_index: $3 of $2 checked pixels differ by more than $grsc_tol, first: $(printf '%s\n' "$grsc_out" | sed -n 's/^BAD //p' | head -n 1)"
    [ "$4" -gt 0 ] && GSTREAMER_SHAPE_REASON="$GSTREAMER_SHAPE_REASON; $4 of them hold the expected colour with red and blue swapped"
    return 2
  fi
  GSTREAMER_SHAPE_REASON="frame $grsc_index: $2 checked pixels within $grsc_tol"
  return 0
}

# gstreamer_rgba_color_coverage <file> <index|last> <width> <height> <tolerance> <R/G/B> <x,y,w,h>
# Counts the pixels of rectangle <x,y,w,h> in one frame of a packed RGBA
# capture whose channels are all within <tolerance> of <R/G/B>, reading
# only the rows of the rectangle. Prints "matched total min-x min-y max-x
# max-y", the extent of the matching pixels in frame coordinates (-1 when
# none matched). Returns 1 when the frame or the rectangle is not in the
# capture or od is not installed.
gstreamer_rgba_color_coverage() {
  grcc_bytes=$(($3 * $4 * 4))
  grcc_count=$(gstreamer_raw_frame_count "$1" "$grcc_bytes") || return 1
  grcc_index=$2
  [ "$grcc_index" = last ] && grcc_index=$((grcc_count - 1))
  is_unsigned_number "$grcc_index" && [ "$grcc_index" -lt "$grcc_count" ] || return 1
  printf '%s\n' "$7" | grep -Eq '^[0-9]+,[0-9]+,[0-9]+,[0-9]+$' || return 1
  grcc_x=$(field_get , "$7" 1); grcc_y=$(field_get , "$7" 2)
  grcc_rw=$(field_get , "$7" 3); grcc_rh=$(field_get , "$7" 4)
  [ $((grcc_x + grcc_rw)) -le "$3" ] && [ $((grcc_y + grcc_rh)) -le "$4" ] && [ "$grcc_rw" -gt 0 ] && [ "$grcc_rh" -gt 0 ] || return 1
  command -v od >/dev/null 2>&1 || return 1
  od -An -v -tu1 -j $((grcc_index * grcc_bytes + grcc_y * $3 * 4)) -N $((grcc_rh * $3 * 4)) "$1" 2>/dev/null | awk \
    -v W="$3" -v x0="$grcc_x" -v y0="$grcc_y" -v rw="$grcc_rw" -v rh="$grcc_rh" -v tol="$5" -v want="$6" '
    function absv(v) { return (v < 0) ? -v : v }
    BEGIN { split(want, e, "/"); i = 0; m = 0; t = 0; ax = -1; ay = -1; bx = -1; by = -1 }
    {
      for (f = 1; f <= NF; f++) {
        ch = i % 4
        if (ch == 0) R = $f + 0
        else if (ch == 1) G = $f + 0
        else if (ch == 2) B = $f + 0
        else {
          p = int(i / 4); x = p % W; y = y0 + int(p / W)
          if (x >= x0 && x < x0 + rw) {
            t++
            if (absv(R - e[1]) <= tol && absv(G - e[2]) <= tol && absv(B - e[3]) <= tol) {
              m++
              if (ax < 0 || x < ax) ax = x
              if (x > bx) bx = x
              if (ay < 0) ay = y
              by = y
            }
          }
        }
        i++
      }
    }
    END { if (t != rw * rh) exit 1; printf "%d %d %d %d %d %d\n", m, t, ax, ay, bx, by }'
}

# gstreamer_voverlay_mask_border <width> <height> <inverse 0|1> <region-w> <region-h>
# Prints the band in frame pixels around a qtivoverlay privacy mask outline
# where the colours may blend. The element draws a mask in a square blit
# of max(max(width, height) / 8, 256) pixels rounded up to 128, a region
# larger than the blit at reduced size and an inverse mask over the whole
# frame, with a 4-pixel line, and scales the blit to the frame (overlay.c).
# The band is 3 pixels plus two scaled blit pixels.
gstreamer_voverlay_mask_border() {
  gvmb_side=$1
  [ "$2" -gt "$gvmb_side" ] && gvmb_side=$2
  gvmb_blit=$((gvmb_side / 8))
  [ "$gvmb_blit" -lt 256 ] && gvmb_blit=256
  gvmb_blit=$(( (gvmb_blit + 127) / 128 * 128 ))
  if [ "$3" = 1 ]; then
    gvmb_reg=$gvmb_side
  else
    gvmb_reg=$4
    [ "$5" -gt "$gvmb_reg" ] && gvmb_reg=$5
  fi
  gvmb_scale=$(( (gvmb_reg + gvmb_blit - 1) / gvmb_blit ))
  printf '%s\n' $((3 + 2 * gvmb_scale))
}

# gstreamer_voverlay_mask_entry <name> <0xRRGGBBAA> <shape> <inverse 0|1>
# Builds one qtivoverlay masks entry from a shape in the form
# gstreamer_rgba_shape_check takes (rect:X,Y,W,H, circle:CX,CY,R or
# poly:X0,Y0,X1,Y1,...). Sets VO_MASK_ENTRY to the (structure)"..."
# element of the masks list, without spaces so gst-launch-1.0 keeps it in
# one word, and VO_MASK_W and VO_MASK_H to the size of the region the
# element draws (the polygon region has a 2-pixel margin, overlay.c).
# Returns 1 for a malformed shape.
# shellcheck disable=SC2034 # The VO_MASK_* values are read by the caller.
gstreamer_voverlay_mask_entry() {
  gvme_inv=""
  [ "$4" = 1 ] && gvme_inv=",inverse=true"
  gvme_coords=${3#*:}
  case "$3" in
    rect:*)
      printf '%s\n' "$gvme_coords" | grep -Eq '^[0-9]+,[0-9]+,[0-9]+,[0-9]+$' || return 1
      VO_MASK_W=$(field_get , "$gvme_coords" 3); VO_MASK_H=$(field_get , "$gvme_coords" 4)
      VO_MASK_ENTRY="(structure)\"$1,color=$2,rectangle=<$gvme_coords>$gvme_inv;\"" ;;
    circle:*)
      printf '%s\n' "$gvme_coords" | grep -Eq '^[0-9]+,[0-9]+,[0-9]+$' || return 1
      VO_MASK_W=$(( $(field_get , "$gvme_coords" 3) * 2 )); VO_MASK_H=$VO_MASK_W
      VO_MASK_ENTRY="(structure)\"$1,color=$2,circle=<$gvme_coords>$gvme_inv;\"" ;;
    poly:*)
      printf '%s\n' "$gvme_coords" | grep -Eq '^[0-9]+,[0-9]+(,[0-9]+,[0-9]+)+$' || return 1
      gvme_pts=$(printf '%s\n' "$gvme_coords" | awk -F, '{ s = ""; sep = ""; for (i = 1; i < NF; i += 2) { s = s sep "<" $i "," $(i + 1) ">"; sep = "," } print s }')
      gvme_box=$(printf '%s\n' "$gvme_coords" | awk -F, '{ lx = $1; hx = $1; ly = $2; hy = $2; for (i = 1; i < NF; i += 2) { if ($i < lx) lx = $i; if ($i > hx) hx = $i; if ($(i + 1) < ly) ly = $(i + 1); if ($(i + 1) > hy) hy = $(i + 1) } print hx - lx + 4, hy - ly + 4 }')
      VO_MASK_W=${gvme_box% *}; VO_MASK_H=${gvme_box#* }
      VO_MASK_ENTRY="(structure)\"$1,color=$2,polygon=<$gvme_pts>$gvme_inv;\"" ;;
    *) return 1 ;;
  esac
  return 0
}

# gstreamer_voverlay_operation <operation> <width> <height>
# One qtivoverlay privacy mask drawing on a solid 0x307050 (R G B 48 112
# 80) RGBA background, shared by the concurrency, stability and KPI tests:
#   rectangle: a filled 0xE03040FF rectangle over the centre quarter.
#   circle:    a filled 0x30D0C0FF circle of radius height/4 in the centre.
#   polygon:   a filled 0xF0C020FF five-point polygon around the centre.
#   inverse:   the same polygon with inverse=true in 0x4030E0FF: the
#              frame is masked and the polygon shows the background.
# <width> and <height> are multiples of 8. Sets VO_OP_SRC (the
# videotestsrc options of the background, without num-buffers), VO_OP_CAPS,
# VO_OP_PROPS (the qtivoverlay masks property), VO_OP_OUTSIDE,
# VO_OP_SHAPES (the gstreamer_rgba_shape_check arguments),
# VO_OP_BORDER (unchecked pixels at the outline, the mask is drawn in a
# blit of at least 256 pixels and scaled to the frame) and VO_OP_WHAT.
# Returns 1 for an unknown operation or size.
# shellcheck disable=SC2034 # The VO_OP_* values are read by the caller.
gstreamer_voverlay_operation() {
  gvoo_w=$2
  gvoo_h=$3
  is_decimal_in_range "$gvoo_w" 64 7680 && is_decimal_in_range "$gvoo_h" 64 4320 || return 1
  [ $((gvoo_w % 8)) -eq 0 ] && [ $((gvoo_h % 8)) -eq 0 ] || return 1
  VO_OP_SRC="pattern=solid-color foreground-color=0xFF307050"
  VO_OP_CAPS="video/x-raw,format=RGBA,width=$gvoo_w,height=$gvoo_h,framerate=30/1"
  VO_OP_OUTSIDE="48/112/80"
  gvoo_cx=$((gvoo_w / 2)); gvoo_cy=$((gvoo_h / 2)); gvoo_q=$((gvoo_h / 4))
  gvoo_poly="$((gvoo_cx - gvoo_q)),$((gvoo_cy - gvoo_q)),$((gvoo_cx + gvoo_q)),$((gvoo_cy - gvoo_q / 2)),$((gvoo_cx + gvoo_q / 2)),$((gvoo_cy + gvoo_q)),$((gvoo_cx - gvoo_q / 2)),$((gvoo_cy + gvoo_q)),$((gvoo_cx - gvoo_q - gvoo_q / 2)),$gvoo_cy"
  gvoo_points="<<$((gvoo_cx - gvoo_q)),$((gvoo_cy - gvoo_q))>,<$((gvoo_cx + gvoo_q)),$((gvoo_cy - gvoo_q / 2))>,<$((gvoo_cx + gvoo_q / 2)),$((gvoo_cy + gvoo_q))>,<$((gvoo_cx - gvoo_q / 2)),$((gvoo_cy + gvoo_q))>,<$((gvoo_cx - gvoo_q - gvoo_q / 2)),$gvoo_cy>>"
  # The inverse mask is scaled from the blit to the whole frame, the widest
  # band of the four drawings.
  VO_OP_BORDER=$(gstreamer_voverlay_mask_border "$gvoo_w" "$gvoo_h" 1 0 0)
  case "$1" in
    rectangle)
      VO_OP_PROPS="masks={(structure)\"Mask1,color=0xE03040FF,rectangle=<$((gvoo_w / 4)),$((gvoo_h / 4)),$gvoo_cx,$gvoo_cy>;\"}"
      VO_OP_SHAPES="rect:$((gvoo_w / 4)),$((gvoo_h / 4)),$gvoo_cx,$gvoo_cy=224/48/64"
      VO_OP_WHAT="filled 0xE03040FF rectangle over the centre quarter" ;;
    circle)
      VO_OP_PROPS="masks={(structure)\"Mask1,color=0x30D0C0FF,circle=<$gvoo_cx,$gvoo_cy,$gvoo_q>;\"}"
      VO_OP_SHAPES="circle:$gvoo_cx,$gvoo_cy,$gvoo_q=48/208/192"
      VO_OP_WHAT="filled 0x30D0C0FF circle of radius $gvoo_q in the centre" ;;
    polygon)
      VO_OP_PROPS="masks={(structure)\"Mask1,color=0xF0C020FF,polygon=$gvoo_points;\"}"
      VO_OP_SHAPES="poly:$gvoo_poly=240/192/32"
      VO_OP_WHAT="filled 0xF0C020FF five-point polygon around the centre" ;;
    inverse)
      VO_OP_PROPS="masks={(structure)\"Mask1,color=0x4030E0FF,polygon=$gvoo_points,inverse=true;\"}"
      VO_OP_OUTSIDE="64/48/224"
      VO_OP_SHAPES="poly:$gvoo_poly=48/112/80"
      VO_OP_WHAT="0x4030E0FF inverse mask: the frame is masked and the five-point polygon shows the background" ;;
    *) return 1 ;;
  esac
  return 0
}

# ==================== ML detection metadata as text ====================
# A detection box is given as LABEL:ID:CONFIDENCE:0xRRGGBBAA:X,Y,W,H with the
# rectangle relative to the frame (0 to 1). LABEL starts with a letter, as
# a GStreamer structure name must, and then takes letters, digits, '_', '-'
# and '.'; qtimetamux turns '.' into a space in the ROI label and
# qtimlmetaextractor turns it back.

# gstreamer_mlmeta_box_valid <box>
# Returns 0 when <box> is LABEL:ID:CONFIDENCE:0xRRGGBBAA:X,Y,W,H.
gstreamer_mlmeta_box_valid() {
  printf '%s\n' "$1" |
    grep -Eq '^[A-Za-z][A-Za-z0-9_.-]*:[0-9]+:[0-9]+(\.[0-9]+)?:0x[0-9A-Fa-f]{8}:[0-9]+(\.[0-9]+)?(,[0-9]+(\.[0-9]+)?){3}$'
}

# gstreamer_mlmeta_detection_line <timestamp-ns> <box>...
# Prints one qtimetamux text input line: a list holding one ObjectDetection
# structure with the boxes, the timestamp and a sequence of one entry. The
# rectangle is typed float, the type qtimetamux reads. Returns 1 on a
# malformed box.
# The qtimetamux text input format, shared by gstreamer_mlmeta_detection_line
# and gstreamer_mlmeta_sequence_write: one box entry (label, id, confidence,
# colour, the four rectangle values, all as strings) and the line holding the
# box list and the timestamp.
GSTREAMER_MLMETA_BOX_FMT='[%s, id=(uint)%s, confidence=(double)%s, color=(uint)%s, rectangle=(float)< %s, %s, %s, %s >]'
GSTREAMER_MLMETA_LINE_FMT='{ (structure)[ObjectDetection, bounding-boxes=(structure)< %s >, timestamp=(guint64)%s, sequence-index=(uint)1, sequence-num-entries=(uint)1] }'

gstreamer_mlmeta_detection_line() {
  gmdl_ts=$1
  shift
  is_unsigned_number "$gmdl_ts" || return 1
  gmdl_boxes=""
  for gmdl_box in "$@"; do
    gstreamer_mlmeta_box_valid "$gmdl_box" || return 1
    gmdl_entry=$(printf '%s\n' "$gmdl_box" | awk -F: -v bfmt="$GSTREAMER_MLMETA_BOX_FMT" '{
      split($5, r, ",")
      printf bfmt, $1, $2, $3, $4, r[1], r[2], r[3], r[4] }')
    gmdl_boxes="$gmdl_boxes${gmdl_boxes:+, }$gmdl_entry"
  done
  # shellcheck disable=SC2059 # the shared input line format
  printf "$GSTREAMER_MLMETA_LINE_FMT\n" "$gmdl_boxes" "$gmdl_ts"
}

# gstreamer_mlmeta_expected_box <width> <height> <box>
# Prints "LABEL ID CONFIDENCE COLOR X Y W H" as qtimlmetaextractor reports
# the box after qtimetamux attached it to a WIDTHxHEIGHT frame: the
# rectangle is scaled to pixels, both corners are clamped to the frame and
# rounded, and the result is divided by the frame size again. COLOR is
# decimal. Keep X*WIDTH and the other products away from .5 so the float
# the element reads rounds the same way.
gstreamer_mlmeta_expected_box() {
  gstreamer_mlmeta_box_valid "$3" || return 1
  gmeb_color=$(printf '%s' "$3" | cut -d: -f4)
  printf '%s\n' "$3" | awk -F: -v W="$1" -v H="$2" -v C="$((gmeb_color))" '
    function clamp(v, hi) { return (v < 0) ? 0 : ((v > hi) ? hi : v) }
    function rnd(v) { return int(v + 0.5) }
    {
      split($5, r, ",")
      x = r[1] * W; y = r[2] * H; w = r[3] * W; h = r[4] * H
      x1 = rnd(clamp(x + w, W)); y1 = rnd(clamp(y + h, H))
      x = rnd(clamp(x, W)); y = rnd(clamp(y, H))
      printf "%s %s %s %s %.6f %.6f %.6f %.6f\n", $1, $2, $3, C, x / W, y / H, (x1 - x) / W, (y1 - y) / H
    }'
}

# gstreamer_mlmeta_detection_parse <file>
# Reads qtimlmetaextractor output, one serialized list per frame, and
# prints per line N (from 0):
#   F N TIMESTAMP BOXES
#   B N LABEL ID CONFIDENCE COLOR X Y W H      (one per box)
#   X N <first 160 characters>                  (a line that is not a detection list)
# Nested structures may be quoted and escaped or in brackets, depending on
# the GStreamer version, both are read. Returns 1 when the file is
# missing.
gstreamer_mlmeta_detection_parse() {
  [ -f "$1" ] || return 1
  awk '
    {
      n = NR - 1
      s = $0
      gsub(/[]["\\]/, "", s)
      if (s !~ /ObjectDetection/ || !match(s, /timestamp=\(guint64\)[0-9]+/)) {
        print "X " n " " substr($0, 1, 160)
        next
      }
      ts = substr(s, RSTART, RLENGTH); sub(/.*\)/, "", ts)
      k = 0; rest = s; out = ""
      while (match(rest, /[A-Za-z0-9_.-]+, id=\(uint\)[0-9]+, confidence=\(double\)[-+0-9.eE]+, color=\(uint\)[0-9]+, rectangle=\(float\)< [^>]*>/)) {
        b = substr(rest, RSTART, RLENGTH)
        rest = substr(rest, RSTART + RLENGTH)
        label = b; sub(/,.*/, "", label)
        id = b; sub(/.*id=\(uint\)/, "", id); sub(/,.*/, "", id)
        conf = b; sub(/.*confidence=\(double\)/, "", conf); sub(/,.*/, "", conf)
        col = b; sub(/.*color=\(uint\)/, "", col); sub(/,.*/, "", col)
        rect = b; sub(/.*rectangle=\(float\)< */, "", rect); sub(/ *>.*/, "", rect)
        gsub(/[ ]/, "", rect); gsub(/,/, " ", rect)
        k++
        out = out "B " n " " label " " id " " conf " " col " " rect "\n"
      }
      printf "F %d %s %d\n%s", n, ts, k, out
    }' "$1"
}

# gstreamer_mlmeta_boxes_match <parsed-file> <frame> <width> <height> <box>...
# Compares the boxes of one frame of gstreamer_mlmeta_detection_parse
# output with the expected boxes (gstreamer_mlmeta_expected_box of each
# <box>), matched by id: the number of boxes, and per box the label,
# confidence, colour and rectangle (within 0.0005, the float precision of
# the serialized values). No <box> expects a frame without boxes. Sets
# GSTREAMER_MLMETA_REASON. Returns 0 on a match, 2 on a mismatch, 3 when
# the frame is missing or not a detection list, 1 on a malformed box.
gstreamer_mlmeta_boxes_match() {
  GSTREAMER_MLMETA_REASON=""
  gmbm_file=$1
  gmbm_frame=$2
  gmbm_w=$3
  gmbm_h=$4
  shift 4
  gmbm_expect=""
  for gmbm_box in "$@"; do
    if ! gmbm_line=$(gstreamer_mlmeta_expected_box "$gmbm_w" "$gmbm_h" "$gmbm_box"); then
      GSTREAMER_MLMETA_REASON="box '$gmbm_box' is not LABEL:ID:CONFIDENCE:0xRRGGBBAA:X,Y,W,H"
      return 1
    fi
    gmbm_expect="$gmbm_expect$gmbm_line;"
  done
  if grep -q "^X $gmbm_frame " "$gmbm_file"; then
    GSTREAMER_MLMETA_REASON="frame $gmbm_frame output is not a detection list: $(grep "^X $gmbm_frame " "$gmbm_file" | cut -d' ' -f3-)"
    return 3
  fi
  if ! grep -q "^F $gmbm_frame " "$gmbm_file"; then
    GSTREAMER_MLMETA_REASON="frame $gmbm_frame has no output line"
    return 3
  fi
  GSTREAMER_MLMETA_REASON=$(awk -v f="$gmbm_frame" -v expect="$gmbm_expect" '
    function absv(v) { return (v < 0) ? -v : v }
    BEGIN {
      ne = (expect == "") ? 0 : split(expect, e, ";") - 1
      for (i = 1; i <= ne; i++) { split(e[i], p, " "); want[p[2]] = e[i] }
    }
    $1 == "B" && $2 == f { got[$4] = $3 " " $4 " " $5 " " $6 " " $7 " " $8 " " $9 " " $10; ng++ }
    END {
      if (ng != ne) { printf "frame %d has %d boxes, expected %d", f, ng, ne; exit }
      for (id in want) {
        split(want[id], w, " ")
        if (!(id in got)) { printf "frame %d has no box with id %s (expected %s)", f, id, want[id]; exit }
        split(got[id], g, " ")
        if (g[1] != w[1]) { printf "frame %d box %s: label %s, expected %s", f, id, g[1], w[1]; exit }
        if (absv(g[3] - w[3]) > 0.0005) { printf "frame %d box %s: confidence %s, expected %s", f, id, g[3], w[3]; exit }
        if (g[4] != w[4]) { printf "frame %d box %s: colour %s, expected %s", f, id, g[4], w[4]; exit }
        for (c = 5; c <= 8; c++)
          if (g[c] == "" || absv(g[c] - w[c]) > 0.0005) { printf "frame %d box %s: rectangle %s %s %s %s, expected %s %s %s %s", f, id, g[5], g[6], g[7], g[8], w[5], w[6], w[7], w[8]; exit }
      }
    }' "$gmbm_file")
  [ -z "$GSTREAMER_MLMETA_REASON" ] && return 0
  return 2
}

# gstreamer_frame_pts_ns <index> <fps-num> <fps-den>
# Prints the timestamp videotestsrc gives frame <index> at the frame rate,
# index * den * 1e9 / num rounded down.
gstreamer_frame_pts_ns() {
  awk -v i="$1" -v n="$2" -v d="$3" 'BEGIN { v = i * d * 1000000000 / n; printf "%.0f\n", int(v + 1e-6) }'
}

# GSTREAMER_MLMETA_SEQ_AWK: awk functions that define metadata stream
# <s> (1 to 9) of the qtimetamux concurrency and stability tests, the one
# definition gstreamer_mlmeta_sequence_box, _write and _check share.
# mlseq_box(k, s) sets for frame k: mlseq_label (streamS), mlseq_id
# (S*100000+k), mlseq_conf (50+S), mlseq_hex (RRGGBBAA of the stream) and
# the rectangle mlseq_x/y/w/h, a 100x60 box on a 640x480 frame in the row of
# the stream that moves one pixel right per frame (wrapping after 400
# frames), so two streams never share a box. mlseq_pts(k) is the 30 fps
# videotestsrc timestamp of frame k in ns, mlseq_hex2dec() converts the
# colour to the decimal the extractor prints.
GSTREAMER_MLMETA_SEQ_AWK='
function mlseq_box(k, s,    c) {
  split("E03040FF 30D0C0FF F0C020FF 4030E0FF 20E020FF E020E0FF 808080FF 2060A0FF A06020FF", c, " ")
  mlseq_label = "stream" s; mlseq_id = s * 100000 + k; mlseq_conf = 50 + s; mlseq_hex = c[s]
  mlseq_x = (16 + (k % 400)) / 640; mlseq_y = 40 * s / 480; mlseq_w = 100 / 640; mlseq_h = 60 / 480
}
function mlseq_hex2dec(h,    i, v) {
  v = 0; h = toupper(h)
  for (i = 1; i <= length(h); i++) v = v * 16 + index("0123456789ABCDEF", substr(h, i, 1)) - 1
  return v
}
function mlseq_pts(k) { return sprintf("%.0f", int(k * 1000000000 / 30 + 1e-6)) }
'

# gstreamer_mlmeta_sequence_box <frame> <stream>
# Prints the detection box of frame <frame> of metadata stream <stream>
# (1 to 9, GSTREAMER_MLMETA_SEQ_AWK) as LABEL:ID:CONFIDENCE:0xRRGGBBAA:X,Y,W,H.
gstreamer_mlmeta_sequence_box() {
  awk -v k="$1" -v s="$2" "$GSTREAMER_MLMETA_SEQ_AWK"'BEGIN {
    mlseq_box(k, s)
    printf "%s:%d:%d:0x%s:%.6f,%.6f,%.6f,%.6f\n", mlseq_label, mlseq_id, mlseq_conf, mlseq_hex, mlseq_x, mlseq_y, mlseq_w, mlseq_h }'
}

# gstreamer_mlmeta_sequence_write <file> <frames> <stream>
# Writes the qtimetamux input of <frames> frames of stream <stream> at 30
# fps in one awk run: per frame the line gstreamer_mlmeta_detection_line
# builds (the same GSTREAMER_MLMETA_BOX_FMT and _LINE_FMT) for the frame
# timestamp and gstreamer_mlmeta_sequence_box.
gstreamer_mlmeta_sequence_write() {
  awk -v n="$2" -v s="$3" -v bfmt="$GSTREAMER_MLMETA_BOX_FMT" -v lfmt="$GSTREAMER_MLMETA_LINE_FMT" "$GSTREAMER_MLMETA_SEQ_AWK"'BEGIN {
    for (k = 0; k < n; k++) {
      mlseq_box(k, s)
      box = sprintf(bfmt, mlseq_label, sprintf("%d", mlseq_id), sprintf("%d", mlseq_conf), "0x" mlseq_hex, sprintf("%.6f", mlseq_x), sprintf("%.6f", mlseq_y), sprintf("%.6f", mlseq_w), sprintf("%.6f", mlseq_h))
      printf "%s\n", sprintf(lfmt, box, mlseq_pts(k))
    } }' >"$1"
}

# gstreamer_mlmeta_sequence_check <parsed-file> <frames> <stream>
# Checks gstreamer_mlmeta_detection_parse output of a 640x480 stream that
# carried gstreamer_mlmeta_sequence_write metadata: exactly <frames> lines,
# each frame with the frame timestamp and only its own box (label, id,
# confidence, colour and rectangle). Sets GSTREAMER_MLMETA_REASON to the
# first mismatch. Returns 0 on a match and 2 otherwise.
gstreamer_mlmeta_sequence_check() {
  GSTREAMER_MLMETA_REASON=$(awk -v n="$2" -v s="$3" "$GSTREAMER_MLMETA_SEQ_AWK"'
    function absv(v) { return (v < 0) ? -v : v }
    $1 == "X" { if (!bad) bad = sprintf("frame %d is not a detection list: %s", $2, $3); next }
    $1 == "F" {
      lines++
      if (!bad && $3 != mlseq_pts($2)) bad = sprintf("frame %d carries timestamp %s, expected %s", $2, $3, mlseq_pts($2))
      if (!bad && $4 != 1) bad = sprintf("frame %d carries %d boxes, expected its own one", $2, $4)
      next
    }
    $1 == "B" && !bad {
      mlseq_box($2, s); wcol = mlseq_hex2dec(mlseq_hex)
      if ($3 != mlseq_label || $4 != mlseq_id || absv($5 - mlseq_conf) > 0.0005 || $6 + 0 != wcol || absv($7 - mlseq_x) > 0.0005 || absv($8 - mlseq_y) > 0.0005 || absv($9 - mlseq_w) > 0.0005 || absv($10 - mlseq_h) > 0.0005)
        bad = sprintf("frame %d carries box %s id %s confidence %s colour %s at %s %s %s %s, expected %s id %d confidence %d colour %.0f at %.6f %.6f %.6f %.6f", $2, $3, $4, $5, $6, $7, $8, $9, $10, mlseq_label, mlseq_id, mlseq_conf, wcol, mlseq_x, mlseq_y, mlseq_w, mlseq_h)
    }
    END {
      if (!bad && lines != n) bad = sprintf("%d output lines for %d frames", lines, n)
      print bad
    }' "$1")
  [ -z "$GSTREAMER_MLMETA_REASON" ] && return 0
  return 2
}

# gstreamer_rgba_edge_band_check <file> <frame> <width> <height> <bg-R/G/B> <name:id:R/G/B:x,y,w,h> <log-prefix>
# Checks one edge band of a drawn box outline in a packed RGBA capture:
# at least a quarter of the band pixels must be closer to R/G/B than to the
# background (gstreamer_rgb_midpoint_tolerance), and those pixels must span
# at least 90% of the band length (the width of a top or bottom band, the
# height of a left or right band). <name> is top, bottom, left or right,
# <id> names the box in the messages. Logs the measured counts with
# <log-prefix>. Sets GSTREAMER_EDGE_REASON. Returns 0 when the outline is
# there, 2 when it is missing, 1 when the band cannot be read.
# shellcheck disable=SC2034 # GSTREAMER_EDGE_REASON is read by the caller.
gstreamer_rgba_edge_band_check() {
  GSTREAMER_EDGE_REASON=""
  gebc_name=$(field_get : "$6" 1); gebc_id=$(field_get : "$6" 2)
  gebc_rgb=$(field_get : "$6" 3); gebc_rect=$(field_get : "$6" 4)
  gebc_prefix=$7
  gebc_tol=$(gstreamer_rgb_midpoint_tolerance "$gebc_rgb" "$5")
  if ! gebc_cov=$(gstreamer_rgba_color_coverage "$1" "$2" "$3" "$4" "$gebc_tol" "$gebc_rgb" "$gebc_rect"); then
    GSTREAMER_EDGE_REASON="cannot read the $gebc_name edge band $gebc_rect of box $gebc_id"
    return 1
  fi
  gebc_ew=$(field_get , "$gebc_rect" 3); gebc_eh=$(field_get , "$gebc_rect" 4)
  # shellcheck disable=SC2086 # cov is six numbers.
  set -- $gebc_cov
  case "$gebc_name" in
    top|bottom) gebc_span=$(($5 - $3 + 1)); gebc_want=$gebc_ew ;;
    *) gebc_span=$(($6 - $4 + 1)); gebc_want=$gebc_eh ;;
  esac
  [ "$3" -lt 0 ] && gebc_span=0
  log_info "$gebc_prefix: box $gebc_id $gebc_name edge band $gebc_rect: $1 of $2 pixels within $gebc_tol of R/G/B $gebc_rgb, spanning $gebc_span of $gebc_want pixels"
  if [ $(($1 * 4)) -lt "$2" ] || [ $((gebc_span * 10)) -lt $((gebc_want * 9)) ]; then
    GSTREAMER_EDGE_REASON="box $gebc_id has no outline along its $gebc_name edge ($gebc_rect): $1 of $2 band pixels hold R/G/B $gebc_rgb, spanning $gebc_span of $gebc_want pixels"
    return 2
  fi
  return 0
}
