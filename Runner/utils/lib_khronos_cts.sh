#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# shellcheck disable=SC2034
# Shared helpers for the Khronos VK-GL-CTS (deqp-vk / glcts) suites. The CTS
# binaries and their data are an external fixture: this library never builds or
# fetches them. A run is judged from the .qpa log the CTS itself writes.

KHR_SOFTWARE_REGEX='llvmpipe|lavapipe|swrast|softpipe|swiftshader|software'
KHR_GPU_FAULT_REGEX='kgsl|adreno|a[67][0-9]xx|msm_gpu|gmu|drm/msm|gpu hang|gpu fault'

# khr_init_defaults
# Set every common option to its default. Output: none. Returns: 0.
khr_init_defaults() {
    KHR_API="${KHR_API:-}"
    KHR_BIN="${KHR_BIN:-}"
    KHR_CASELIST="${KHR_CASELIST:-}"
    KHR_CASES="${KHR_CASES:-}"
    KHR_SURFACE="${KHR_SURFACE:-auto}"
    KHR_WSI="${KHR_WSI:-}"
    KHR_TIMEOUT="${KHR_TIMEOUT:-1800}"
    KHR_ITERATIONS="${KHR_ITERATIONS:-1}"
    KHR_REQUIRED="${KHR_REQUIRED:-0}"
}

# khr_common_opt OPTION [VALUE]
# Consume one common option. Returns the number of arguments consumed (1 or 2),
# or 0 when OPTION is not a common option or its value is missing.
# Empty values (unset LAVA params) keep the default.
khr_common_opt() {
    kco_opt="$1"
    case "$kco_opt" in
        --deqp-bin|--glcts|--deqp-vk|--caselist|--cases|--surface-type|--wsi|--timeout|--iterations|--required)
            [ $# -ge 2 ] || return 0
            kco_val="$2"
            ;;
        *)
            return 0
            ;;
    esac
    if [ -n "$kco_val" ]; then
        case "$kco_opt" in
            --deqp-bin|--glcts|--deqp-vk) KHR_BIN="$kco_val" ;;
            --caselist) KHR_CASELIST="$kco_val" ;;
            --cases) KHR_CASES="$kco_val" ;;
            --surface-type) KHR_SURFACE="$kco_val" ;;
            --wsi) KHR_WSI="$kco_val" ;;
            --timeout) KHR_TIMEOUT="$kco_val" ;;
            --iterations) KHR_ITERATIONS="$kco_val" ;;
            --required) KHR_REQUIRED="$kco_val" ;;
        esac
    fi
    return 2
}

# khr_is_uint VALUE
# Returns 0 for a positive decimal integer of at most 9 digits.
khr_is_uint() {
    case "$1" in
        ''|*[!0-9]*|0*) return 1 ;;
    esac
    [ "${#1}" -le 9 ]
}

# khr_qpa_to_tsv QPA TSV
# Write one "case<TAB>status" line per #beginTestCaseResult block. A block
# closed by #terminateTestCaseResult takes its reason (Crash, Timeout, ...),
# and a block that never closes is Incomplete. Returns 1 when QPA is unreadable.
khr_qpa_to_tsv() {
    [ -r "$1" ] || return 1
    awk '
        /^#beginTestCaseResult / { name = $2; status = ""; open = 1; next }
        open && /StatusCode="/ {
            s = $0
            sub(/.*StatusCode="/, "", s)
            sub(/".*/, "", s)
            status = s
            next
        }
        /^#endTestCaseResult/ {
            if (open) { print name "\t" (status == "" ? "Incomplete" : status) }
            open = 0
            next
        }
        /^#terminateTestCaseResult/ {
            if (open) { print name "\t" ($2 == "" ? "Crash" : $2) }
            open = 0
            next
        }
        END { if (open) { print name "\tIncomplete" } }
    ' "$1" >"$2"
}

# khr_tsv_counts TSV FAILED_LIST
# Count the statuses of a result table. Sets KHR_TOTAL, KHR_PASS, KHR_NOTSUP,
# KHR_WARN (QualityWarning, CompatibilityWarning, Waiver) and KHR_FAIL (every
# other status, including unknown ones) and writes the failing lines to
# FAILED_LIST. Returns 1 when the table is unreadable.
khr_tsv_counts() {
    [ -r "$1" ] || return 1
    ktc_line=$(awk -F'\t' -v failed="$2" '
        BEGIN { printf "" > failed }
        {
            n++
            if ($2 == "Pass") p++
            else if ($2 == "NotSupported") ns++
            else if ($2 ~ /^(QualityWarning|CompatibilityWarning|Waiver)$/) w++
            else { f++; print $0 >> failed }
        }
        END { print n + 0, p + 0, ns + 0, w + 0, f + 0 }
    ' "$1") || return 1
    # shellcheck disable=SC2034
    read -r KHR_TOTAL KHR_PASS KHR_NOTSUP KHR_WARN KHR_FAIL <<EOF2
$ktc_line
EOF2
    return 0
}

# khr_session_complete QPA
# Returns 0 when the log has both #beginSession and #endSession, which the CTS
# writes only when it ran to the end.
khr_session_complete() {
    grep -q '^#beginSession' "$1" 2>/dev/null &&
        grep -q '^#endSession' "$1" 2>/dev/null
}

# khr_caselist_names CASELIST OUT
# Write the plain case names of a caselist file (blank and # lines dropped).
# Returns 0 when every line is a plain full name, 1 when the file uses trie or
# wildcard syntax so a name-by-name comparison is not possible, 2 when unreadable.
khr_caselist_names() {
    [ -r "$1" ] || return 2
    grep -v '^[[:space:]]*\(#.*\)\{0,1\}$' "$1" | tr -d '\r' >"$2" || true
    if grep -q '[{}*]' "$2"; then
        return 1
    fi
    return 0
}

# khr_missing_cases NAMES TSV OUT
# Write the names in NAMES with no result in TSV to OUT and return 0 when none
# are missing, 1 otherwise.
khr_missing_cases() {
    cut -f1 "$2" | sort -u >"$3.have" 2>/dev/null
    sort -u "$1" | grep -vxFf "$3.have" >"$3" 2>/dev/null || true
    [ ! -s "$3" ]
}

# khr_vulkan_device_check OUT
# Inspect `vulkaninfo --summary`. Sets KHR_DEVICE_DESC and KHR_DEVICE_INDEX
# (empty unless several devices exist and the first hardware one is not the
# first). Returns 0 hardware device found, 1 only software devices, 2 vulkaninfo
# missing, 3 no device reported.
khr_vulkan_device_check() {
    KHR_DEVICE_DESC=""
    KHR_DEVICE_INDEX=""
    command -v vulkaninfo >/dev/null 2>&1 || return 2
    vulkaninfo --summary >"$1" 2>&1 || true
    awk '
        /^GPU[0-9]+:/ { if (have) print idx "|" type "|" name; idx = $1; sub(/GPU/, "", idx); sub(/:/, "", idx); have = 1; type = ""; name = "" }
        /deviceType[[:space:]]*=/ { type = $0; sub(/.*=[[:space:]]*/, "", type) }
        /deviceName[[:space:]]*=/ { name = $0; sub(/.*=[[:space:]]*/, "", name) }
        END { if (have) print idx "|" type "|" name }
    ' "$1" >"$1.devices"
    [ -s "$1.devices" ] || return 3
    KHR_DEVICE_COUNT=$(wc -l <"$1.devices" | tr -d '[:space:]')
    while IFS='|' read -r kvd_idx kvd_type kvd_name; do
        case "$kvd_type" in
            *_CPU|*_OTHER|*VIRTUAL*) continue ;;
        esac
        if printf '%s\n' "$kvd_name" | grep -qiE "$KHR_SOFTWARE_REGEX"; then
            continue
        fi
        KHR_DEVICE_DESC="GPU$kvd_idx $kvd_name ($kvd_type)"
        if [ "$KHR_DEVICE_COUNT" -gt 1 ]; then
            KHR_DEVICE_INDEX="$kvd_idx"
        fi
        return 0
    done <"$1.devices"
    return 1
}

# khr_gles_device_check OUT
# Inspect `eglinfo` renderer strings. Sets KHR_DEVICE_DESC. Returns 0 when a
# hardware renderer is reported, 1 when only software renderers are, 2 when
# eglinfo is missing, 3 when no renderer string is reported.
khr_gles_device_check() {
    KHR_DEVICE_DESC=""
    command -v eglinfo >/dev/null 2>&1 || return 2
    eglinfo >"$1" 2>&1 || true
    grep -i 'OpenGL ES profile renderer string' "$1" |
        sed 's/.*renderer string:[[:space:]]*//' | sort -u >"$1.renderers"
    [ -s "$1.renderers" ] || return 3
    KHR_DEVICE_DESC=$(grep -viE "$KHR_SOFTWARE_REGEX" "$1.renderers" | head -n 1)
    [ -n "$KHR_DEVICE_DESC" ]
}

# khr_display_connected
# Returns 0 when a DRM connector reports "connected".
khr_display_connected() {
    for kdc_s in /sys/class/drm/card*-*/status; do
        [ -r "$kdc_s" ] || continue
        if [ "$(cat "$kdc_s" 2>/dev/null)" = "connected" ]; then
            return 0
        fi
    done
    return 1
}

# khr_resolve_surface
# Turn KHR_SURFACE auto into window (connector connected and a Wayland or X
# session present) or pbuffer. Returns 1 for an unsupported value.
khr_resolve_surface() {
    case "$KHR_SURFACE" in
        pbuffer|window|fbo|screen) return 0 ;;
        auto)
            if khr_display_connected && { [ -n "${WAYLAND_DISPLAY:-}" ] || [ -n "${DISPLAY:-}" ]; }; then
                KHR_SURFACE=window
            else
                KHR_SURFACE=pbuffer
            fi
            return 0
            ;;
    esac
    return 1
}

# khr_setup OUTDIR
# Validate the fixture and the GPU stack for KHR_API (vulkan|gles). Sets
# KHR_REASON. Returns 0 ready, 1 SKIP (fixture or hardware stack absent),
# 2 FAIL (invalid option or fixture).
khr_setup() {
    KHR_REASON=""
    case "$KHR_API" in
        vulkan) ks_default=deqp-vk ;;
        gles) ks_default=glcts ;;
        *) KHR_REASON="unsupported API '$KHR_API'"; return 2 ;;
    esac
    if ! khr_is_uint "$KHR_TIMEOUT"; then
        KHR_REASON="invalid --timeout '$KHR_TIMEOUT' (positive integer seconds)"
        return 2
    fi
    if ! khr_is_uint "$KHR_ITERATIONS"; then
        KHR_REASON="invalid --iterations '$KHR_ITERATIONS' (positive integer)"
        return 2
    fi
    if ! khr_resolve_surface; then
        KHR_REASON="invalid --surface-type '$KHR_SURFACE' (auto|pbuffer|window|fbo|screen)"
        return 2
    fi
    if [ -z "$KHR_BIN" ]; then
        KHR_BIN=$(command -v "$ks_default" 2>/dev/null || true)
    fi
    if [ -z "$KHR_BIN" ]; then
        KHR_REASON="$ks_default is not provided: pass --deqp-bin or install it in PATH (external fixture)"
        return 1
    fi
    if [ ! -f "$KHR_BIN" ] || [ ! -x "$KHR_BIN" ]; then
        KHR_REASON="CTS binary '$KHR_BIN' is not an executable regular file"
        return 2
    fi
    KHR_BIN=$(khr_abs_path "$KHR_BIN")
    if [ -z "$KHR_CASELIST" ] && [ -z "$KHR_CASES" ]; then
        KHR_REASON="no caselist provided: pass --caselist FILE or --cases PATTERN[,PATTERN...] (external fixture)"
        return 1
    fi
    if [ -n "$KHR_CASELIST" ]; then
        KHR_CASELIST=$(khr_abs_path "$KHR_CASELIST")
        khr_caselist_names "$KHR_CASELIST" "$1/caselist.names"
        ks_rc=$?
        if [ "$ks_rc" -eq 2 ]; then
            KHR_REASON="caselist '$KHR_CASELIST' is not readable"
            return 2
        fi
        if [ ! -s "$1/caselist.names" ]; then
            KHR_REASON="caselist '$KHR_CASELIST' has no case entries"
            return 2
        fi
        KHR_NAMES="$1/caselist.names"
        if [ "$ks_rc" -eq 0 ]; then
            KHR_CASELIST_PLAIN=1
        else
            KHR_CASELIST_PLAIN=0
        fi
    fi
    if [ "$KHR_API" = vulkan ]; then
        khr_vulkan_device_check "$1/vulkaninfo.log"
        ks_rc=$?
    else
        khr_gles_device_check "$1/eglinfo.log"
        ks_rc=$?
    fi
    case "$ks_rc" in
        0) log_info "[KHR-DEVICE] api=$KHR_API hardware=\"$KHR_DEVICE_DESC\" artifact=$1" ;;
        1) KHR_REASON="only a software $KHR_API device is present, conformance on it would not test the GPU stack"; return 1 ;;
        2) KHR_REASON="cannot prove a hardware device: vulkaninfo/eglinfo for $KHR_API is not installed"; return 1 ;;
        *) KHR_REASON="no $KHR_API device reported by vulkaninfo/eglinfo"; return 1 ;;
    esac
    return 0
}

# khr_abs_path PATH
# Print PATH as an absolute path (the CTS runs from the binary directory, so a
# relative binary or caselist would no longer resolve there). A path whose
# directory does not exist is printed unchanged.
khr_abs_path() {
    case "$1" in
        /*) printf '%s\n' "$1"; return 0 ;;
    esac
    kap_dir=$(dirname "$1")
    if kap_abs=$(cd "$kap_dir" 2>/dev/null && pwd); then
        printf '%s/%s\n' "$kap_abs" "$(basename "$1")"
    else
        printf '%s\n' "$1"
    fi
}

# khr_run_once ITER_DIR
# Run the CTS once with the selected options inside ITER_DIR. Sets KHR_RC,
# KHR_WALL_S, KHR_QPA, KHR_TSV, KHR_FAILED_LIST and the status counters.
# Returns 0 when the run completed with only non-fail statuses and at least one
# Pass, otherwise 1 with KHR_REASON naming the cause.
khr_run_once() {
    kro_dir="$1"
    mkdir -p "$kro_dir" || { KHR_REASON="cannot create $kro_dir"; return 1; }
    KHR_QPA="$kro_dir/cts.qpa"
    KHR_TSV="$kro_dir/results.tsv"
    KHR_FAILED_LIST="$kro_dir/failed.tsv"
    kro_log="$kro_dir/cts.log"
    rm -f "$KHR_QPA"
    set -- "--deqp-log-filename=$KHR_QPA" "--deqp-surface-type=$KHR_SURFACE" \
        "--deqp-log-images=disable" "--deqp-log-shader-sources=disable"
    if [ -n "$KHR_CASELIST" ]; then
        set -- "$@" "--deqp-caselist-file=$KHR_CASELIST"
    else
        set -- "$@" "--deqp-case=$KHR_CASES"
    fi
    if [ -n "$KHR_WSI" ]; then
        set -- "$@" "--deqp-wsi=$KHR_WSI"
    fi
    if [ "$KHR_API" = vulkan ] && [ -n "${KHR_DEVICE_INDEX:-}" ]; then
        set -- "$@" "--deqp-vk-device-id=$((KHR_DEVICE_INDEX + 1))"
    fi
    kro_bin_dir=$(dirname "$KHR_BIN")
    log_info "[KHR-RUN] cmd=$KHR_BIN $* timeout=${KHR_TIMEOUT}s cwd=$kro_bin_dir"
    kro_start=$(date +%s)
    (
        cd "$kro_bin_dir" || exit 127
        run_with_timeout "$KHR_TIMEOUT" "$KHR_BIN" "$@"
    ) >"$kro_log" 2>&1
    KHR_RC=$?
    kro_end=$(date +%s)
    KHR_WALL_S=$((kro_end - kro_start))
    log_info "[KHR-RUN] rc=$KHR_RC wall=${KHR_WALL_S}s log=$kro_log"
    if [ "$KHR_RC" -eq 124 ]; then
        tail -n 20 "$kro_log" | sed 's/^/[KHR-TAIL] /'
        KHR_REASON="CTS run exceeded the ${KHR_TIMEOUT}s timeout"
        return 1
    fi
    if [ ! -s "$KHR_QPA" ]; then
        tail -n 20 "$kro_log" | sed 's/^/[KHR-TAIL] /'
        KHR_REASON="CTS wrote no .qpa log (rc=$KHR_RC)"
        return 1
    fi
    khr_qpa_to_tsv "$KHR_QPA" "$KHR_TSV" || { KHR_REASON="cannot parse $KHR_QPA"; return 1; }
    khr_tsv_counts "$KHR_TSV" "$KHR_FAILED_LIST" || { KHR_REASON="cannot count $KHR_TSV"; return 1; }
    log_info "[KHR-RESULT] total=$KHR_TOTAL pass=$KHR_PASS notsupported=$KHR_NOTSUP warn=$KHR_WARN fail=$KHR_FAIL wall=${KHR_WALL_S}s qpa=$KHR_QPA"
    if [ "$KHR_FAIL" -gt 0 ]; then
        head -n 40 "$KHR_FAILED_LIST" | sed 's/^/[KHR-FAILED] /'
        KHR_REASON="$KHR_FAIL case(s) with a failing status, first: $(head -n 1 "$KHR_FAILED_LIST" | tr '\t' ' ')"
        return 1
    fi
    if ! khr_session_complete "$KHR_QPA"; then
        KHR_REASON="incomplete .qpa: no #endSession (CTS exited rc=$KHR_RC before finishing)"
        return 1
    fi
    if [ -n "$KHR_CASELIST" ] && [ "${KHR_CASELIST_PLAIN:-0}" -ne 1 ]; then
        log_warn "[KHR-COMPLETE] caselist is not a plain list: per-case completeness not checked, results=$KHR_TOTAL (session ended cleanly)"
    fi
    if [ -n "$KHR_CASELIST" ] && [ "${KHR_CASELIST_PLAIN:-0}" -eq 1 ]; then
        if ! khr_missing_cases "$KHR_NAMES" "$KHR_TSV" "$kro_dir/missing.txt"; then
            head -n 20 "$kro_dir/missing.txt" | sed 's/^/[KHR-MISSING] /'
            KHR_REASON="$(wc -l <"$kro_dir/missing.txt" | tr -d '[:space:]') listed case(s) have no result, first: $(head -n 1 "$kro_dir/missing.txt")"
            return 1
        fi
    fi
    if [ "$KHR_PASS" -lt 1 ]; then
        KHR_REASON="no case reported Pass (total=$KHR_TOTAL notsupported=$KHR_NOTSUP), nothing was verified on the GPU"
        return 1
    fi
    return 0
}

# khr_gpu_fault_check MARK OUTDIR
# Report GPU driver fault blocks logged after MARK. Returns 0 clean, 1 faults
# (printed), 2 kernel log unavailable (warned, never reported clean).
khr_gpu_fault_check() {
    kgf_log="$2/kernel-window.log"
    if [ -z "$1" ] || ! kernel_log_since "$1" "$kgf_log" 2>/dev/null; then
        log_warn "[KHR-KERNEL] kernel log window unavailable, GPU fault check not performed"
        return 2
    fi
    kernel_log_filter_faults "$kgf_log" "$KHR_GPU_FAULT_REGEX" >"$2/kernel-faults.log" 2>/dev/null || true
    if [ -s "$2/kernel-faults.log" ]; then
        head -n 60 "$2/kernel-faults.log" | sed 's/^/[KHR-GPU-FAULT] /'
        return 1
    fi
    log_info "[KHR-KERNEL] no GPU driver fault block in the test window ($(wc -l <"$kgf_log" | tr -d '[:space:]') lines scanned)"
    return 0
}

# khr_median FILE
# Print the median of the numbers in FILE (one per line).
khr_median() {
    sort -n "$1" | awk '{ v[NR] = $1 } END { if (NR) print (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2 }'
}
