#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_Plugin_Inventory: checks that every Qualcomm IM SDK GStreamer element
# the image is built to ship is registered, loads without being blacklisted,
# exposes pad templates with capabilities and offers the properties the
# feature tests rely on. Config 1/base expects the gst-plugins-imsdk-oss set,
# Config 2/overlay additionally expects the gst-plugins-imsdk-prop set.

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
. "$TOOLS/lib_gstreamer.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_tflite_benchmark.sh"

TESTNAME="IMSDK_Plugin_Inventory"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CONFIG="auto"
ELEMENTS=""
PACKAGING="auto"
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --config auto|config1|config2  Image configuration. auto detects Config 2 from
                                 the QNN TFLite delegate and HTP runtime (default auto)
  --elements "e1 e2 ..."         Check this element list instead of the built-in sets
  --packaging auto|yocto|deb     Element sets of the meta-qcom recipes (yocto) or of
                                 pkg-qimsdk (deb). auto = deb on Debian/Ubuntu (default auto)
  --require 0|1                  1 = FAIL instead of SKIP when no IMSDK plugin is installed
  --install 0|1                  0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR                  Evidence directory (default ./logs_$TESTNAME)
  --probe-timeout SEC            Bound for each gst-inspect-1.0 call (default $GST_PROBE_TIMEOUT)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --config|--elements|--packaging|--require|--install|--out-dir|--probe-timeout)
      if [ $# -lt 2 ]; then
        usage
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --config) CONFIG="$2" ;;
        --elements) ELEMENTS="$2" ;;
        --packaging) PACKAGING="$2" ;;
        --require) REQUIRE="$2" ;;
        --install) INSTALL="$2" ;;
        --out-dir) OUT_DIR="$2" ;;
        --probe-timeout) GST_PROBE_TIMEOUT="$2" ;;
      esac
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage
      test_result_finish FAIL "Unknown argument: $1"
      ;;
  esac
done

case "$REQUIRE:$INSTALL" in
  [01]:[01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
case "$PACKAGING" in
  auto)
    case "$(pkg_detect_os_id 2>/dev/null)" in
      debian|ubuntu) PACKAGING=deb ;;
      *) PACKAGING=yocto ;;
    esac
    ;;
  yocto|deb) ;;
  *) test_result_finish FAIL "--packaging must be auto, yocto or deb (got $PACKAGING)" ;;
esac
case "$GST_PROBE_TIMEOUT" in
  ''|*[!0-9]*|0) test_result_finish FAIL "--probe-timeout must be a positive number of seconds (got $GST_PROBE_TIMEOUT)" ;;
esac
TFLITE_BENCH_CONFIGURATION_REQUEST="$CONFIG"
# shellcheck disable=SC2034 # read by tflite_benchmark_detect_configuration
TFLITE_BENCH_CONFIGURATION_SOURCE="option"
if ! tflite_benchmark_normalize_configuration; then
  test_result_finish FAIL "--config must be auto, config1/base or config2/overlay (got $CONFIG)"
fi

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
if ! mkdir -p "$OUT_DIR/inspect" || [ ! -w "$OUT_DIR" ]; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi

log_info "========== $TESTNAME =========="
log_info "Kernel: $(uname -r 2>/dev/null)  Machine: $(uname -m 2>/dev/null)  OS: $(pkg_detect_os_id 2>/dev/null || echo unknown)"
log_info "Evidence directory: $OUT_DIR"

tflite_benchmark_detect_configuration
log_info "Packaging: $PACKAGING"
log_info "Configuration: requested=$CONFIG active=$TFLITE_BENCH_ACTIVE_CONFIGURATION (source=$TFLITE_BENCH_ACTIVE_CONFIGURATION_SOURCE)"
log_info "Config 2 evidence: libQnnTFLiteDelegate.so=$TFLITE_BENCH_CONFIG_QNN_DELEGATE libQnnHtp.so=$TFLITE_BENCH_CONFIG_QNN_BACKEND"
# APT checks repository signatures and TLS certificates against the system
# clock, and a native image can boot months behind until NTP syncs ("Not live
# until", "not valid yet"). Seed the clock and wait for the sync once, longer
# where packages may be installed.
ensure_reasonable_clock || log_warn "System clock is still implausible: $(date 2>/dev/null)"
time_sync_wait=20
[ "$PACKAGING" = deb ] && [ "$INSTALL" = 1 ] && time_sync_wait=90
wait_for_time_sync "$time_sync_wait" || log_warn "Continuing with an unsynchronized clock: $(date -u 2>/dev/null)"
# --------------------------------------------- is any IMSDK plugin installed?
# Debian/Ubuntu images may lack both the plugins and gst-inspect-1.0; the
# pkg-qimsdk package sets carry gstreamer1.0-tools, so provision them before
# deciding that the tools are unavailable. Yocto stays image-managed: the
# provider returns 2 there.
qti_plugin_files=$(gstreamer_plugin_files 'libgstqti*.so')
qti_plugin_count=$(printf '%s\n' "$qti_plugin_files" | grep -c .)
gst_tools=present
command -v "$GSTINSPECT" >/dev/null 2>&1 || gst_tools=missing
log_info "IMSDK plugin files found: $qti_plugin_count, $GSTINSPECT: $gst_tools"
if { [ "$qti_plugin_count" -eq 0 ] || [ "$gst_tools" = missing ]; } && [ "$INSTALL" = 1 ] &&
   command -v pkg_ensure_imsdk_package_set >/dev/null 2>&1; then
  imsdk_set=imsdk-plugins-oss
  [ "$TFLITE_BENCH_ACTIVE_CONFIGURATION" = config2 ] && imsdk_set=imsdk-plugins
  log_info "IMSDK plugins or GStreamer tools missing, trying package set $imsdk_set (Debian/Ubuntu only)"
  pkg_ensure_imsdk_package_set "$imsdk_set"
  imsdk_rc=$?
  log_info "pkg_ensure_imsdk_package_set $imsdk_set returned $imsdk_rc (0 installed, 2 not applicable on this OS)"
  if [ "$imsdk_rc" -eq 1 ]; then
    # The image does not ship IMSDK, and with no uplink the provider cannot
    # fetch it: the suite has nothing to inspect, which is not a product FAIL.
    if ! pkg_network_status >/dev/null 2>&1; then
      test_result_finish_unavailable "$REQUIRE" \
        "This image does not ship IMSDK ($qti_plugin_count libgstqti*.so, $GSTINSPECT $gst_tools) and the package set $imsdk_set cannot be installed: no network uplink with IPv4 after the provider's recovery attempts"
    fi
    test_result_finish FAIL "Installing the IMSDK package set $imsdk_set failed (clock $(date -u 2>/dev/null)), see the package provider log above"
  fi
  gstreamer_reset_element_cache
  qti_plugin_files=$(gstreamer_plugin_files 'libgstqti*.so')
  qti_plugin_count=$(printf '%s\n' "$qti_plugin_files" | grep -c .)
  log_info "After provisioning: IMSDK plugin files found: $qti_plugin_count"
fi

if ! command -v "$GSTINSPECT" >/dev/null 2>&1; then
  test_result_finish_unavailable "$REQUIRE" \
    "$GSTINSPECT not found, install the GStreamer tools (gstreamer1.0-tools) to inspect IMSDK plugins"
fi
# Every probe below runs under timeout(1). Without -s/-k support the library
# refuses to run them, so report that once instead of one FAIL per element.
if ! gstreamer_timeout_supported; then
  test_result_finish FAIL "No timeout(1) supporting -s and -k, refusing to run $GSTINSPECT unbounded: provide coreutils timeout or a BusyBox timeout with -k"
fi
# A registry scan that hangs would cost one probe bound per element.
scan_mark=$(kernel_log_mark 2>/dev/null) || scan_mark=""
if ! gstreamer_registry_scan "$OUT_DIR/registry-scan.log"; then
  gstreamer_registry_scan_report "$OUT_DIR/registry-scan.log" 20
  gstreamer_registry_blocked_report "$OUT_DIR/registry-scan-tasks.txt"
  # A plugin init that blocks in a driver leaves its trace in the kernel log.
  if [ -n "$scan_mark" ] &&
     kernel_log_since "$scan_mark" "$OUT_DIR/registry-scan-dmesg.log"; then
    log_info "Kernel log during the registry scan ($KERNEL_LOG_SINCE_STATUS window, last 30 lines):"
    tail -n 30 "$OUT_DIR/registry-scan-dmesg.log" | while IFS= read -r kline; do
      log_info "  $kline"
    done
  fi
  log_info "Kernel timeout, failure and crash lines since boot (last 20):"
  get_kernel_log 2>/dev/null | grep -iE 'timeout|timed out|fail|crash|hung|blocked for' |
    tail -n 20 | while IFS= read -r kline; do
      log_info "  $kline"
    done
  test_result_finish FAIL "$GSTREAMER_REGISTRY_REASON, see $OUT_DIR/registry-scan.log"
fi
log_info "GStreamer: $GSTREAMER_VERSION"

# Debian/Ubuntu have no overlay image, an explicit config2 there selects the
# full pkg-qimsdk set. Yocto Config 2 must show the overlay runtime.
if [ "$PACKAGING" = yocto ] &&
   [ "$TFLITE_BENCH_CONFIGURATION_REQUEST" = config2 ] &&
   [ "$TFLITE_BENCH_DETECTED_CONFIGURATION" != config2 ]; then
  test_result_finish SKIP "Config 2/overlay was requested but this image has no QNN delegate/HTP runtime, run on an image_type=overlay image"
fi

# ---------------------------------------------------------------- expectation
if [ -n "$ELEMENTS" ]; then
  EXPECTED=$(printf '%s\n' "$ELEMENTS" | tr -s ' ,' '\n' | grep .)
  EXPECTED_SOURCE="--elements"
else
  EXPECTED=$(gstreamer_imsdk_elements base "$PACKAGING")
  EXPECTED_SOURCE="$PACKAGING base set"
  if [ "$TFLITE_BENCH_ACTIVE_CONFIGURATION" = config2 ]; then
    EXPECTED=$(printf '%s\n%s\n' "$EXPECTED" "$(gstreamer_imsdk_elements overlay "$PACKAGING")")
    EXPECTED_SOURCE="$PACKAGING base + overlay sets"
    # Ubuntu's full pkg-qimsdk set also depends on the ML inference plugin
    # packages (Debian's does not), so expect what the installed one lists.
    if [ "$PACKAGING" = deb ]; then
      ml_elements=$(gstreamer_imsdk_deb_ml_elements | tr '\n' ' ')
      ml_elements=${ml_elements% }
      log_info "ML inference elements from the gstreamer1.0-plugins-qimsdk-ml* dependencies of the installed gstreamer1.0-plugins-qimsdk: ${ml_elements:-none}"
      if [ -n "$ml_elements" ]; then
        # shellcheck disable=SC2086 # word list
        EXPECTED=$(printf '%s\n' "$EXPECTED" $ml_elements | awk 'NF && !seen[$0]++')
        EXPECTED_SOURCE="$EXPECTED_SOURCE + installed full set ML dependencies"
      fi
    fi
  fi
fi
EXPECTED_COUNT=$(printf '%s\n' "$EXPECTED" | grep -c .)
log_info "Expected elements ($EXPECTED_SOURCE): $EXPECTED_COUNT"
# On Debian/Ubuntu the pkg-qimsdk release installed decides which elements
# ship: qtistreamdemux, for one, arrived in 2.0.3. Only an element newer than
# the installed release is absent by design.
imsdk_versions=""
imsdk_release=""
if [ "$PACKAGING" = deb ]; then
  for imsdk_pkg in gstreamer1.0-plugins-qimsdk-oss gstreamer1.0-plugins-qimsdk; do
    pkg_have_package "$imsdk_pkg" || continue
    imsdk_ver=$(pkg_installed_package_version "$imsdk_pkg" 2>/dev/null)
    [ -n "$imsdk_ver" ] && imsdk_versions="$imsdk_versions $imsdk_pkg=$imsdk_ver"
  done
  imsdk_versions=${imsdk_versions# }
  imsdk_release=$(gstreamer_imsdk_deb_release) || imsdk_release=""
  log_info "Installed IMSDK packages: ${imsdk_versions:-none installed from pkg-qimsdk}, upstream release: ${imsdk_release:-unknown}"
fi

if [ "$qti_plugin_count" -eq 0 ]; then
  first_elem=$(printf '%s\n' "$EXPECTED" | head -n 1)
  has_element "$first_elem"
  first_rc=$?
  if gstreamer_probe_unhealthy "$first_rc"; then
    test_result_finish FAIL "$first_elem: $GSTINSPECT did not complete ($(gstreamer_probe_reason "$first_rc")) although no libgstqti*.so file was found, another GStreamer plugin hangs or fails while loading"
  fi
  if [ "$first_rc" -ne 0 ]; then
    test_result_finish_unavailable "$REQUIRE" \
      "No IMSDK GStreamer plugin is installed (no libgstqti*.so, $first_elem not registered), use qcom-multimedia-image or install gst-plugins-imsdk-oss"
  fi
fi
printf '%s\n' "$qti_plugin_files" >"$OUT_DIR/plugin_files.txt"

# ------------------------------------------------------------- blacklisted
blacklisted=$(gstreamer_blacklisted_plugins 'qti')
if [ -n "$blacklisted" ]; then
  printf '%s\n' "$blacklisted" >"$OUT_DIR/blacklisted.txt"
  for bl_file in $blacklisted; do
    test_result_record FAIL "GStreamer blacklisted $bl_file: the plugin exists but failed to load (missing library or symbol), check 'GST_DEBUG=GST_PLUGIN_LOADING:4 $GSTINSPECT $bl_file'"
  done
else
  log_info "No IMSDK plugin file is blacklisted"
fi

# Properties the IMSDK feature tests set on each element (from the qimsdk
# sources). A missing one means the shipped plugin is older or built
# differently than the tests expect.
expected_properties() {
  case "$1" in
    qtivtransform) echo "engine rotate flip-horizontal flip-vertical crop destination" ;;
    qtivcomposer) echo "engine background" ;;
    qtivoverlay) echo "bboxes strings masks" ;;
    qtivsplit) echo "engine" ;;
    qtimetamux) echo "mode queue-size" ;;
    qtibatch) echo "moving-window-size" ;;
    qtimlvconverter) echo "mode engine" ;;
    qtimlpostprocess) echo "module labels results settings" ;;
    qtimltflite) echo "model delegate threads external-delegate-path external-delegate-options" ;;
    qtimlqnn) echo "model backend" ;;
    qtiqmmfsrc) echo "camera white-balance-mode exposure-compensation" ;;
    *) echo "" ;;
  esac
}

# Enum settings printed for the console log, they drive the feature tests.
enum_properties() {
  case "$1" in
    qtivtransform|qtivcomposer|qtivsplit) echo "engine" ;;
    qtimltflite) echo "delegate" ;;
    qtimlpostprocess) echo "module" ;;
    qtimlvconverter) echo "mode engine" ;;
    *) echo "" ;;
  esac
}

# Optional elements are checked like expected ones when the build has them.
if [ -z "$ELEMENTS" ]; then
  for elem in $(gstreamer_imsdk_elements optional "$PACKAGING"); do
    if has_element "$elem"; then
      log_info "Optional element $elem: present, checking it"
      EXPECTED=$(printf '%s\n%s\n' "$EXPECTED" "$elem")
    else
      log_info "Optional element $elem: not usable on this image (expected when onnx is disabled)"
    fi
  done
  EXPECTED_COUNT=$(printf '%s\n' "$EXPECTED" | grep -c .)
fi

# ---------------------------------------------------------------- per element
present=0
missing_list=""
not_shipped_list=""
for elem in $EXPECTED; do
  inspect_file="$OUT_DIR/inspect/$elem.txt"
  gstreamer_inspect_to_file "$elem" "$inspect_file"
  inspect_rc=$?
  if [ "$inspect_rc" -ne "$GST_ELEM_OK" ]; then
    if gstreamer_probe_unhealthy "$inspect_rc"; then
      test_result_record FAIL "$elem: $GSTINSPECT did not complete ($(gstreamer_probe_reason "$inspect_rc")), the plugin hangs or fails while loading"
    else
      # Debian/Ubuntu: an element that first ships in a later pkg-qimsdk
      # release than the installed one is a warning. Every other missing
      # element stays a FAIL, whatever installed it.
      if [ "$PACKAGING" = deb ] && [ -z "$ELEMENTS" ] && [ -n "$imsdk_release" ]; then
        elem_since=$(gstreamer_imsdk_element_in_release "$elem" "$imsdk_release")
        release_rc=$?
        if [ "$release_rc" -eq 1 ]; then
          not_shipped_list="$not_shipped_list $elem"
          log_warn "$elem: first ships in pkg-qimsdk $elem_since, the installed release is $imsdk_release ($imsdk_versions), so it is not expected on this image"
          continue
        fi
      fi
      missing_list="$missing_list $elem"
      test_result_record FAIL "$elem: not registered or does not load, '$GSTINSPECT $elem' reports: $(gstreamer_inspect_reason "$inspect_file")"
    fi
    continue
  fi
  present=$((present + 1))

  rank=$(gstreamer_inspect_detail "$inspect_file" Rank)
  klass=$(gstreamer_inspect_detail "$inspect_file" Klass)
  plugin_file=$(gstreamer_inspect_detail "$inspect_file" Filename)
  version=$(gstreamer_inspect_detail "$inspect_file" Version)
  source_module=$(gstreamer_inspect_detail "$inspect_file" "Source module")
  log_info "$elem: rank=${rank:-?} klass=${klass:-?} version=${version:-?} source=${source_module:-?} file=${plugin_file:-?}"

  elem_ok=1
  if [ -n "$plugin_file" ] && [ "$plugin_file" != "(null)" ] && [ ! -f "$plugin_file" ]; then
    test_result_record FAIL "$elem: registered from $plugin_file but that file does not exist (stale registry cache, remove ~/.cache/gstreamer-1.0)"
    elem_ok=0
  fi

  templates=$(gstreamer_inspect_pad_templates "$inspect_file")
  if [ -z "$templates" ]; then
    test_result_record FAIL "$elem: no pad templates listed, the element cannot be linked"
    elem_ok=0
  else
    printf '%s\n' "$templates" | while read -r dir name avail media; do
      log_info "$elem: pad $dir '$name' availability=$avail caps=$media"
    done
    empty_caps=$(printf '%s\n' "$templates" | awk '$4 == "none" || $4 == "EMPTY" { print $2 }' | tr '\n' ' ')
    if [ -n "$empty_caps" ]; then
      test_result_record FAIL "$elem: pad template(s) without capabilities: $empty_caps"
      elem_ok=0
    fi
  fi
  for dir in SINK SRC; do
    formats=$(gstreamer_inspect_formats "$inspect_file" "$dir" | tr '\n' ' ')
    [ -n "$formats" ] && log_info "$elem: $dir raw formats: $formats"
  done

  prop_missing=0
  for prop in $(expected_properties "$elem"); do
    if ! gstreamer_inspect_has_property "$inspect_file" "$prop"; then
      test_result_record FAIL "$elem: property '$prop' is missing, the shipped plugin does not match the IM SDK interface the feature tests use"
      elem_ok=0
      prop_missing=1
    fi
  done
  if [ "$prop_missing" -eq 1 ]; then
    log_info "$elem: properties listed by $GSTINSPECT: $(gstreamer_inspect_property_names "$inspect_file" | tr '\n' ' ')"
    log_info "$elem: $GSTINSPECT output lines $(wc -l <"$inspect_file" 2>/dev/null | tr -d ' '), last 5:"
    tail -n 5 "$inspect_file" 2>/dev/null | while IFS= read -r iline; do
      log_info "  $iline"
    done
    if [ -s "$inspect_file.err" ]; then
      log_info "$elem: $GSTINSPECT stderr (first 10 lines):"
      head -n 10 "$inspect_file.err" | while IFS= read -r iline; do
        log_info "  $iline"
      done
    fi
  fi
  for prop in $(enum_properties "$elem"); do
    nicks=$(gstreamer_inspect_enum_nicks "$inspect_file" "$prop" | tr '\n' ' ')
    if [ -z "$nicks" ]; then
      test_result_record FAIL "$elem: enum property '$prop' lists no values"
      elem_ok=0
    else
      log_info "$elem: $prop values: $nicks"
    fi
  done
  [ "$elem_ok" -eq 1 ] && test_result_record PASS "$elem: registered, loads, pad templates and properties present"
done

# Informational: Config 2 elements on a Config 1 image. An installed plugin
# file whose element does not load is logged with the gst-inspect message.
if [ -z "$ELEMENTS" ] && [ "$TFLITE_BENCH_ACTIVE_CONFIGURATION" = config1 ]; then
  for elem in $(gstreamer_imsdk_elements overlay "$PACKAGING"); do
    if has_element "$elem"; then
      log_info "Config 2 element $elem is present on this Config 1 image"
    elif [ -n "$(gstreamer_plugin_files "libgst$elem.so")" ]; then
      inspect_file="$OUT_DIR/inspect/$elem.txt"
      gstreamer_inspect_to_file "$elem" "$inspect_file"
      log_warn "Config 2 element $elem: libgst$elem.so is installed but the element does not load on this Config 1 image: $(gstreamer_inspect_reason "$inspect_file")"
    fi
  done
fi

log_info "Summary: expected=$EXPECTED_COUNT present=$present missing=[${missing_list# }] not_shipped=[${not_shipped_list# }] plugin_files=$qti_plugin_count"
# IMSDK is installed at this point (plugin files exist or an expected element
# registered), so no usable element at all is a broken install, not an
# absent one.
if [ "$present" -eq 0 ]; then
  evidence="$OUT_DIR/inspect"
  [ -s "$OUT_DIR/blacklisted.txt" ] && evidence="$OUT_DIR/blacklisted.txt and $OUT_DIR/inspect"
  test_result_finish FAIL \
    "None of the $EXPECTED_COUNT expected IMSDK elements is usable although $qti_plugin_count libgstqti*.so file(s) exist, see $evidence"
fi
test_result_finish
