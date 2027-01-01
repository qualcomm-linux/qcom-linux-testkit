#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause# Common, POSIX-compliant helpers for Qualcomm video stack selection and V4L2 testing.
# Requires functestlib.sh: log_info/log_warn/log_pass/log_fail/log_skip,
# check_dependencies, extract_tar_from_url, (optional) run_with_timeout, ensure_network_online.

# -----------------------------------------------------------------------------
# Public env knobs (may be exported by caller or set via CLI in run.sh)
# -----------------------------------------------------------------------------
# VIDEO_STACK auto|upstream|downstream|base|overlay|up|down (default: auto)
# VIDEO_PLATFORM lemans|monaco|kodiak|"" (auto-detect)
# TAR_URL bundle for input clips (used by video_ensure_clips_present_or_fetch)
# VIDEO_APP path to iris_v4l2_test (default /usr/bin/iris_v4l2_test)

# -----------------------------------------------------------------------------
# Constants / tool paths
# -----------------------------------------------------------------------------
IRIS_UP_MOD="qcom_iris"
IRIS_VPU_MOD="iris_vpu"
VENUS_CORE_MOD="venus_core"
VENUS_DEC_MOD="venus_dec"
VENUS_ENC_MOD="venus_enc"

# We purposely avoid persistent blacklist here (no /etc changes).
# Session-only blocks live under /run/modprobe.d
RUNTIME_BLOCK_DIR="/run/modprobe.d"

# Optional custom module sources (set by run.sh only when user opts in)
# NOTE: Leaving these unset keeps the exact existing behavior.
KO_DIRS="${KO_DIRS:-}" # colon-separated dirs containing .ko files
KO_TREE="${KO_TREE:-}" # alt root containing lib/modules/$(uname -r)
KO_PREFER_CUSTOM="${KO_PREFER_CUSTOM:-0}" # 1 = prefer KO_DIRS before system tree

# Firmware path for Kodiak downstream blob
FW_PATH_KODIAK="/lib/firmware/qcom/vpu/vpu20_p1_gen2.mbn"
: "${FW_BACKUP_DIR:=/opt}"

MODPROBE="$(command -v modprobe 2>/dev/null || printf '%s' /sbin/modprobe)"
LSMOD="$(command -v lsmod 2>/dev/null || printf '%s' /sbin/lsmod)"

# Default app path (caller may override via env)
VIDEO_APP="${VIDEO_APP:-/usr/bin/iris_v4l2_test}"

# -----------------------------------------------------------------------------
# NEW: settle / retry tunables (env-only; no CLI)
# -----------------------------------------------------------------------------
: "${MOD_RETRY_COUNT:=3}"
: "${MOD_RETRY_SLEEP:=0.4}"
: "${MOD_SETTLE_SLEEP:=0.5}"

# -----------------------------------------------------------------------------
# Tiny utils
# -----------------------------------------------------------------------------
video_exist_cmd() {
    command -v "$1" >/dev/null 2>&1
}

video_usleep() {
    # Safe sleep wrapper (accepts integers or decimals)
    dur="$1"
    if [ -z "$dur" ]; then
        dur=0
    fi
    sleep "$dur" 2>/dev/null || true
}

video_warn_if_not_root() {
    uid="$(id -u 2>/dev/null || printf '%s' 1)"
    if [ "$uid" -ne 0 ] 2>/dev/null; then
        log_warn "Not running as root; module/blacklist operations may fail."
    fi
}

video_has_module_loaded() {
    "$LSMOD" 2>/dev/null | awk '{print $1}' | grep -q "^$1$"
}

# -----------------------------------------------------------------------------
# video_qcom_iris_active
#
# Returns 0 when the qcom_iris upstream driver is active, whether loaded as a
# kernel module (CONFIG_VIDEO_QCOM_IRIS=m, appears in lsmod) or compiled in as
# a built-in driver (CONFIG_VIDEO_QCOM_IRIS=y, absent from lsmod but bound to
# platform devices).
#
# Built-in detection: the platform driver directory exists under
# /sys/bus/platform/drivers/ and contains at least one device symlink,
# indicating the driver is registered and bound to hardware.
# Both qcom_iris (underscore) and qcom-iris (hyphen) names are checked since
# the sysfs name uses the hyphenated form on some kernel versions.
# -----------------------------------------------------------------------------
video_qcom_iris_active() {
    # Require a bound platform device in the qcom_iris driver directory.
    # This covers both modular (CONFIG_VIDEO_QCOM_IRIS=m) and built-in
    # (CONFIG_VIDEO_QCOM_IRIS=y) drivers. A loaded module without a bound
    # device (e.g. after a failed probe) is not accepted — only an actual
    # device symlink resolving to /sys/devices/* counts as ready.
    for vqia_drv in \
        /sys/bus/platform/drivers/qcom_iris \
        /sys/bus/platform/drivers/qcom-iris
    do
        if [ -d "$vqia_drv" ]; then
            # Require at least one bound platform device: a symlink whose
            # resolved target is under /sys/devices/, excluding driver
            # metadata links (module, uevent, bind, unbind, etc.).
            for vqia_lnk in "$vqia_drv"/*; do
                [ -L "$vqia_lnk" ] || continue
                case "$(basename "$vqia_lnk")" in
                    module|uevent|bind|unbind|new_id|remove_id|driver_override)
                        continue ;;
                esac
                vqia_tgt="$(readlink -f "$vqia_lnk" 2>/dev/null || true)"
                case "$vqia_tgt" in
                    /sys/devices/*)
                        return 0 ;;
                esac
            done
        fi
    done
    return 1
}

video_devices_present() {
    set -- /dev/video* 2>/dev/null
    [ -e "$1" ]
}

# video_platform_has_stack_policy <platform>
# Identifies platforms with an explicit module-switch policy. Other boards use
# runtime codec discovery without borrowing a different board's switch sequence.
video_platform_has_stack_policy() {
    case "$1" in
        lemans|monaco|kodiak|shikra)
            return 0
            ;;
    esac
    return 1
}

# video_runtime_stack_status
# Prints upstream, downstream, mixed or unknown from registered codec nodes.
# Walks each V4L2 device's parents to its bound driver, covering built-in drivers
# and modules. A camera node, loaded module alone or unbound DT node is not proof
# of codec readiness. Diagnostics go to stderr, stdout contains only the status.
video_runtime_stack_status() {
    vrs_up=0
    vrs_down=0
    for vrs_node in /sys/class/video4linux/video*; do
        [ -e "$vrs_node" ] || continue
        vrs_name=${vrs_node##*/}
        if [ ! -c "/dev/$vrs_name" ]; then
            log_warn "[VIDEO-RUNTIME] Registered node has no character device: /dev/$vrs_name" >&2
            continue
        fi
        vrs_parent=$(readlink -f "$vrs_node/device" 2>/dev/null || true)
        while :; do
            case "$vrs_parent" in
                /sys/devices/*)
                    ;;
                *)
                    break
                    ;;
            esac
            vrs_driver=$(readlink -f "$vrs_parent/driver" 2>/dev/null || true)
            if [ -d "$vrs_driver" ]; then
                vrs_module=""
                if [ -L "$vrs_driver/module" ]; then
                    vrs_module=$(readlink -f "$vrs_driver/module" 2>/dev/null || true)
                fi
                vrs_owner=${vrs_module##*/}
                if [ -z "$vrs_module" ]; then
                    vrs_owner=${vrs_driver##*/}
                fi
                vrs_kind=""
                case "$vrs_owner" in
                    qcom_iris|qcom-iris|venus_core|venus_dec|venus_enc|qcom-venus|venus-dec|venus-enc)
                        vrs_kind=upstream
                        vrs_up=1
                        ;;
                    iris_vpu|iris-vpu|msm_vidc)
                        vrs_kind=downstream
                        vrs_down=1
                        ;;
                esac
                if [ -n "$vrs_kind" ]; then
                    vrs_compat=""
                    if [ -r "$vrs_parent/of_node/compatible" ]; then
                        vrs_compat=$(tr '\000\n' '  ' <"$vrs_parent/of_node/compatible")
                    fi
                    log_info "[VIDEO-RUNTIME] node=/dev/$vrs_name driver=${vrs_driver##*/} owner=$vrs_owner stack=$vrs_kind compatible=${vrs_compat:-unavailable}" >&2
                    break
                fi
                log_info "[VIDEO-RUNTIME] node=/dev/$vrs_name driver=${vrs_driver##*/} owner=$vrs_owner is not a recognized codec driver" >&2
            fi
            vrs_parent=${vrs_parent%/*}
        done
    done
    case "$vrs_up:$vrs_down" in
        1:0)
            printf '%s\n' upstream
            return 0
            ;;
        0:1)
            printf '%s\n' downstream
            return 0
            ;;
        1:1)
            log_warn "[VIDEO-RUNTIME] Both codec stacks expose devices, cannot select one safely" >&2
            printf '%s\n' mixed
            ;;
        *)
            log_warn "[VIDEO-RUNTIME] No registered codec node with a recognized bound driver was found" >&2
            printf '%s\n' unknown
            ;;
    esac
    return 1
}

video_step() {
    id="$1"
    msg="$2"
    if [ -n "$id" ]; then
        log_info "[$id] STEP: $msg"
    else
        log_info "STEP: $msg"
    fi
}

# -----------------------------------------------------------------------------
# Optional: log firmware hint after reload
# -----------------------------------------------------------------------------
video_log_fw_hint() {
    if video_exist_cmd dmesg; then
        out="$(dmesg 2>/dev/null | tail -n 200 | grep -Ei 'firmware|iris_vpu|venus' | tail -n 10)"
        if [ -n "$out" ]; then
            printf '%s\n' "$out" | while IFS= read -r ln; do
                log_info "dmesg: $ln"
            done
        fi
    fi
}

# Install a module file into /lib/modules/$(uname -r)/updates and run depmod.
# Usage: video_ensure_moddir_install <module_path> <logical_name>
video_ensure_moddir_install() {
    mp="$1"     # source path to .ko
    mname="$2"  # logical module name for logging
    kr="$(uname -r 2>/dev/null)"
    [ -z "$kr" ] && kr="$(find /lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | head -n 1)"

    if [ -z "$mp" ] || [ ! -f "$mp" ]; then
        log_warn "install-ko: invalid module path: $mp"
        return 1
    fi

    updates="/lib/modules/$kr/updates"
    if [ ! -d "$updates" ]; then
        if ! mkdir -p "$updates" 2>/dev/null; then
            log_warn "install-ko: cannot create $updates (read-only FS?)"
            return 1
        fi
    fi

    base="$(basename "$mp")"
    dst="$updates/$base"

    do_copy=1
    if [ -f "$dst" ]; then
        if command -v md5sum >/dev/null 2>&1; then
            src_md5="$(md5sum "$mp" 2>/dev/null | awk '{print $1}')"
            dst_md5="$(md5sum "$dst" 2>/dev/null | awk '{print $1}')"
            [ -n "$src_md5" ] && [ "$src_md5" = "$dst_md5" ] && do_copy=0
        else
            if cmp -s "$mp" "$dst" 2>/dev/null; then
                do_copy=0
            fi
        fi
    fi

    if [ "$do_copy" -eq 1 ]; then
        if ! cp -f "$mp" "$dst" 2>/dev/null; then
            log_warn "install-ko: failed to copy $mp -> $dst"
            return 1
        fi
        chmod 0644 "$dst" 2>/dev/null || true
        sync 2>/dev/null || true
        log_info "install-ko: copied $(basename "$mp") to $dst"
    else
        log_info "install-ko: up-to-date at $dst"
    fi

    if command -v depmod >/dev/null 2>&1; then
        if depmod -a "$kr" >/dev/null 2>&1; then
            log_info "install-ko: depmod -a $kr done"
        else
            log_warn "install-ko: depmod -a $kr failed (continuing)"
        fi
    else
        log_warn "install-ko: depmod not found; modprobe may fail to resolve deps"
    fi

    [ -n "$mname" ] && video_log_resolve "$mname" updates-tree "$dst"
    printf '%s\n' "$dst"
    return 0
}

# Takes a logical module name (e.g. iris_vpu), resolves/copies into updates/, depmods, then loads deps+module.
video_insmod_with_deps() {
    m="$1"
    [ -z "$m" ] && { log_warn "insmod-with-deps: empty module name"; return 1; }

    [ -z "$MODPROBE" ] && MODPROBE="modprobe"

    if video_has_module_loaded "$m"; then
        log_info "module already loaded (skip): $m"
        return 0
    fi

    mp="$(video_find_module_file "$m")" || mp=""
    if [ -z "$mp" ] || [ ! -f "$mp" ]; then
        log_warn "insmod fallback: could not locate module file for $m"
        return 1
    fi
    log_info "resolve: $m -> $mp"

    case "$mp" in
        /lib/modules/*) staged="$mp" ;;
        *)
            staged="$(video_ensure_moddir_install "$mp" "$m")" || staged=""
            if [ -z "$staged" ]; then
                log_warn "insmod-with-deps: staging into updates/ failed for $m"
                return 1
            fi
            ;;
    esac

    if "$MODPROBE" -q "$m" 2>/dev/null; then
        video_log_load_success "$m" modprobe "$staged"
        return 0
    fi
    log_warn "modprobe failed: $m (attempting direct insmod)"

    deps=""
    if video_exist_cmd modinfo; then
        deps="$(modinfo -F depends "$staged" 2>/dev/null | tr ',' ' ' | tr -s ' ')"
    fi

    for d in $deps; do
        [ -z "$d" ] && continue
        if video_has_module_loaded "$d"; then
            continue
        fi
        if ! "$MODPROBE" -q "$d" 2>/dev/null; then
            dpath="$(video_find_module_file "$d")" || dpath=""
            if [ -z "$dpath" ] || [ ! -f "$dpath" ]; then
                kr="$(uname -r 2>/dev/null)"
                [ -z "$kr" ] && kr="$(find /lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | head -n 1)"
                cand="/lib/modules/$kr/updates/${d}.ko"
                [ -f "$cand" ] && dpath="$cand"
            fi
            if [ -n "$dpath" ] && [ -f "$dpath" ]; then
                if insmod "$dpath" 2>/dev/null; then
                    video_log_load_success "$d" dep-insmod "$dpath"
                else
                    log_warn "dep insmod failed: $d ($dpath)"
                fi
            else
                log_warn "dep resolve failed: $d"
            fi
        else
            video_log_load_success "$d" dep-modprobe
        fi
    done

    if insmod "$staged" 2>/dev/null; then
        video_log_load_success "$m" insmod "$staged"
        return 0
    fi

    log_warn "insmod failed for $staged"
    return 1
}

video_modprobe_dryrun() {
    m="$1"
    out=$("$MODPROBE" -n "$m" 2>/dev/null)
    if [ -n "$out" ]; then
        printf '%s\n' "$out" | while IFS= read -r ln; do
            log_info "modprobe -n $m: $ln"
        done
    else
        log_info "modprobe -n $m:"
    fi
}

video_list_runtime_blocks() {
    found=0
    for f in "$RUNTIME_BLOCK_DIR"/*.conf; do
        [ -e "$f" ] || continue
        if grep -Eiq '(^|[[:space:]])(blacklist|install)[[:space:]]+(qcom[-_]iris|iris[-_]vpu|venus[-_](core|dec|enc))' "$f" 2>/dev/null; then
            log_info "$f"
            found=1
        fi
    done
    if [ "$found" -eq 0 ]; then
        log_info "(none)"
    fi
}

# -------------------------------------------------------------------------
# Path resolution & load logging helpers
# -------------------------------------------------------------------------
video_dump_stack_state() {
    when="$1" # pre|post
    probe_mode="${2:-full}"

    log_info "Modules ($when):"
    log_info "lsmod (iris/venus):"
    "$LSMOD" 2>/dev/null | awk 'NR==1 || $1 ~ /^(iris_vpu|qcom_iris|venus_core|venus_dec|venus_enc)$/ {print}'

    if [ "$probe_mode" = "full" ]; then
        video_modprobe_dryrun qcom_iris
        video_modprobe_dryrun iris_vpu
        video_modprobe_dryrun venus_core
        video_modprobe_dryrun venus_dec
        video_modprobe_dryrun venus_enc
    fi

    log_info "runtime blocks:"
    video_list_runtime_blocks
}

video_log_resolve() {
    # usage: video_log_resolve <module> <how> <path>
    # how: modinfo | system-tree | updates-tree | altroot-tree | ko-dir
    m="$1"; how="$2"; p="$3"
    case "$how" in
        modinfo)
            log_info "resolve-path: $m via modinfo -n => $p"
            ;;
        system-tree)
            log_info "resolve-path: $m via /lib/modules => $p"
            ;;
        updates-tree)
            log_info "resolve-path: $m via /lib/modules/*/updates => $p"
            ;;
        altroot-tree)
            log_info "resolve-path: $m via KO_TREE => $p"
            ;;
        ko-dir)
            log_info "resolve-path: $m via KO_DIRS => $p"
            ;;
    esac
}

video_log_load_success() {
    # usage: video_log_load_success <module> <how> [extra]
    # how: modprobe-system | modprobe-altroot | insmod | dep-modprobe | dep-insmod
    m="$1"; how="$2"; extra="$3"
    case "$how" in
        modprobe-system)
            log_info "load-path: modprobe(system): $m"
            ;;
        modprobe-altroot)
            log_info "load-path: modprobe(altroot=$KO_TREE): $m"
            ;;
        insmod)
            # extra = path
            log_info "load-path: insmod: $extra"
            ;;
        dep-modprobe)
            log_info "load-path(dep): modprobe(system): $m"
            ;;
        dep-insmod)
            # extra = path
            log_info "load-path(dep): insmod: $extra"
            ;;
    esac
}

video_find_module_file() {
    # Resolve a module file path for a logical mod name (handles _ vs -).
    # Prefers: modinfo -n, then .../updates/, then general search (and KO_DIRS/KO_TREE if provided).
    m="$1"
    kr="$(uname -r 2>/dev/null)"
 
    if [ -z "$kr" ]; then
        kr="$(find /lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | head -n 1)"
    fi
 
    if video_exist_cmd modinfo; then
        p="$(modinfo -n "$m" 2>/dev/null)"
        if [ -n "$p" ] && [ -f "$p" ]; then
            video_log_resolve "$m" modinfo "$p"
            printf '%s\n' "$p"
            return 0
        fi
    fi
 
    m_us="$m"
    m_hy="$(printf '%s' "$m" | tr '_' '-')"
    m_alt="$(printf '%s' "$m" | tr '-' '_')"
 
    # Helper to scan KO_DIRS (bounded search)
    scan_ko_dirs() {
        modbase="$1" # without .ko*
        if [ -z "$KO_DIRS" ]; then
            return 1
        fi
        OLD_IFS="$IFS"
        IFS=':'
        for d in $KO_DIRS; do
            IFS="$OLD_IFS"
            # SC2015 fix: avoid `[ -n "$d" ] && [ -d "$d" ] || continue`
            if [ -z "$d" ] || [ ! -d "$d" ]; then
                continue
            fi
            p="$(find "$d" -maxdepth 3 -type f -name "${modbase}.ko*" -print -quit 2>/dev/null)"
            if [ -n "$p" ]; then
                video_log_resolve "$m" ko-dir "$p"
                printf '%s\n' "$p"
                return 0
            fi
        done
        IFS="$OLD_IFS"
        return 1
    }
 
    # Optional order: prefer KO_DIRS first if requested
    if [ "$KO_PREFER_CUSTOM" -eq 1 ] 2>/dev/null; then
        for pat in "$m_us" "$m_hy" "$m_alt"; do
            if scan_ko_dirs "$pat"; then
                return 0
            fi
        done
    fi
 
    # Optional altroot tree (KO_TREE) first, if provided
    if [ -n "$KO_TREE" ] && [ -d "$KO_TREE" ]; then
        for pat in "$m_us" "$m_hy" "$m_alt"; do
            p="$(find "$KO_TREE/lib/modules/$kr" -type f -name "${pat}.ko*" -print -quit 2>/dev/null)"
            if [ -n "$p" ]; then
                video_log_resolve "$m" altroot-tree "$p"
                printf '%s\n' "$p"
                return 0
            fi
        done
    fi
 
    for pat in "$m_us" "$m_hy" "$m_alt"; do
        p="$(find "/lib/modules/$kr/updates" -type f -name "${pat}.ko*" 2>/dev/null | head -n 1)"
        if [ -n "$p" ]; then
            video_log_resolve "$m" updates-tree "$p"
            printf '%s\n' "$p"
            return 0
        fi
    done
 
    for pat in "$m_us" "$m_hy" "$m_alt"; do
        p="$(find "/lib/modules/$kr" -type f -name "${pat}.ko*" 2>/dev/null | head -n 1)"
        if [ -n "$p" ]; then
            video_log_resolve "$m" system-tree "$p"
            printf '%s\n' "$p"
            return 0
        fi
    done
 
    # If not preferred-first, still try KO_DIRS at the end
    if [ "$KO_PREFER_CUSTOM" -ne 1 ] 2>/dev/null; then
        for pat in "$m_us" "$m_hy" "$m_alt"; do
            if scan_ko_dirs "$pat"; then
                return 0
            fi
        done
    fi
 
    return 1
}

modprobe_dryrun() {
    video_modprobe_dryrun "$@"
}

list_runtime_blocks() {
    video_list_runtime_blocks "$@"
}

dump_stack_state() {
    video_dump_stack_state "$@"
}

# -----------------------------------------------------------------------------
# Runtime-only (session) block/unblock: lives under /run/modprobe.d
# -----------------------------------------------------------------------------
video_block_mod_now() {
    # usage: video_block_mod_now qcom_iris [iris_vpu ...]
    mkdir -p "$RUNTIME_BLOCK_DIR" 2>/dev/null || true

    for m in "$@"; do
        printf 'install %s /bin/false\n' "$m" > "$RUNTIME_BLOCK_DIR/${m}-block.conf"
    done

    depmod -a 2>/dev/null || true

    if command -v udevadm >/dev/null 2>&1; then
        udevadm control --reload-rules 2>/dev/null || true
        udevadm settle 2>/dev/null || true
    fi

    video_usleep "${MOD_SETTLE_SLEEP}"
}

video_unblock_mod_now() {
    # usage: video_unblock_mod_now qcom_iris [iris_vpu ...]
    for m in "$@"; do
        rm -f "$RUNTIME_BLOCK_DIR/${m}-block.conf"
    done

    depmod -a 2>/dev/null || true

    if command -v udevadm >/dev/null 2>&1; then
        udevadm control --reload-rules 2>/dev/null || true
        udevadm settle 2>/dev/null || true
    fi

    video_usleep "${MOD_SETTLE_SLEEP}"
}

# -----------------------------------------------------------------------------
# Persistent de-blacklist for a module (handles qcom_iris ↔ qcom-iris)
# -----------------------------------------------------------------------------
video_persistent_unblock_module() {
    m="$1"
    if [ -z "$m" ]; then
        return 0
    fi

    m_us="$(printf '%s' "$m" | tr '-' '_')"
    m_hy="$(printf '%s' "$m" | tr '_' '-')"

    if command -v video_unblock_mod_now >/dev/null 2>&1; then
        video_unblock_mod_now "$m_us" "$m_hy"
    else
        rm -f "/run/modprobe.d/${m_us}-block.conf" "/run/modprobe.d/${m_hy}-block.conf" 2>/dev/null || true
        depmod -a 2>/dev/null || true
        if command -v udevadm >/dev/null 2>&1; then
            udevadm control --reload-rules 2>/dev/null || true
            udevadm settle 2>/dev/null || true
        fi
    fi

    for d in /etc/modprobe.d /lib/modprobe.d; do
        [ -d "$d" ] || continue
        for f in "$d"/*.conf; do
            [ -e "$f" ] || continue
            tmp="$f.tmp.$$"
            awk -v a="$m_us" -v b="$m_hy" '
                BEGIN { IGNORECASE=1 }
                {
                    line = $0
                    bl1 = "^[[:space:]]*blacklist[[:space:]]*" a "([[:space:]]|$)"
                    bl2 = "^[[:space:]]*blacklist[[:space:]]*" b "([[:space:]]|$)"
                    in1 = "^[[:space:]]*install[[:space:]]*" a "([[:space:]]|$).*[/]bin[/]false"
                    in2 = "^[[:space:]]*install[[:space:]]*" b "([[:space:]]|$).*[/]bin[/]false"
                    if (line ~ bl1 || line ~ bl2 || line ~ in1 || line ~ in2) next
                    print line
                }
            ' "$f" >"$tmp" 2>/dev/null || {
                rm -f "$tmp" >/dev/null 2>&1
                continue
            }
            mv "$tmp" "$f"
        done
    done

    for f in "/etc/modprobe.d/blacklist-${m_us}.conf" "/etc/modprobe.d/blacklist-${m_hy}.conf"; do
        [ -e "$f" ] || continue
        if ! grep -Eq '^[[:space:]]*[^#[:space:]]' "$f" 2>/dev/null; then
            rm -f "$f" 2>/dev/null || true
        fi
    done

    depmod -a 2>/dev/null || true
    if command -v udevadm >/dev/null 2>&1; then
        udevadm control --reload-rules 2>/dev/null || true
        udevadm settle 2>/dev/null || true
    fi

    video_usleep "${MOD_SETTLE_SLEEP}"

    log_info "persistent unblock done for $m (and aliases: $m_us, $m_hy)"
    return 0
}

# -----------------------------------------------------------------------------
# Retry wrapper for modprobe
# -----------------------------------------------------------------------------
video_retry_modprobe() {
    m="$1"
    n="${MOD_RETRY_COUNT}"
    i=0

    if video_has_module_loaded "$m"; then
        log_info "module already loaded (retry path skipped): $m"
        return 0
    fi

    while [ "$i" -lt "$n" ]; do
        i=$((i+1))

        if video_has_module_loaded "$m"; then
            log_info "module became present before attempt $i: $m"
            return 0
        fi

        if [ -n "$KO_TREE" ] && [ -d "$KO_TREE" ]; then
            log_info "modprobe attempt $i/$n (altroot=$KO_TREE): $m"
            if "$MODPROBE" -d "$KO_TREE" "$m" 2>/dev/null; then
                video_log_load_success "$m" modprobe-altroot
                return 0
            fi
        else
            log_info "modprobe attempt $i/$n (system): $m"
            if "$MODPROBE" "$m" 2>/dev/null; then
                video_log_load_success "$m" modprobe-system
                return 0
            fi
        fi

        video_usleep "${MOD_RETRY_SLEEP}"
    done

    if video_has_module_loaded "$m"; then
        log_info "module present after retries: $m"
        return 0
    fi

    log_warn "modprobe failed after $n attempts: $m"
    return 1
}

# -----------------------------------------------------------------------------
# modprobe with insmod fallback (standalone-like resilience)
# -----------------------------------------------------------------------------
video_modprobe_or_insmod() {
    m="$1"

    if video_has_module_loaded "$m"; then
        log_info "module already loaded (modprobe/insmod path skipped): $m"
        return 0
    fi

    if video_retry_modprobe "$m"; then
        return 0
    fi

    log_warn "modprobe $m failed, attempting de-blacklist + retry"
    video_persistent_unblock_module "$m"
    video_usleep "${MOD_SETTLE_SLEEP}"

    if video_retry_modprobe "$m"; then
        return 0
    fi

    if video_insmod_with_deps "$m"; then
        return 0
    fi

    malt="$(printf '%s' "$m" | tr '_-' '-_')"
    if [ "$malt" != "$m" ]; then
        if video_retry_modprobe "$malt"; then
            return 0
        fi
        if video_insmod_with_deps "$malt"; then
            return 0
        fi
    fi

    log_warn "modprobe $m failed, and insmod fallback did not succeed"
    return 1
}

# -----------------------------------------------------------------------------
# Stack normalization & auto preference
# -----------------------------------------------------------------------------
video_normalize_stack() {
    s="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    case "$s" in
        upstream|base|up)
            printf '%s\n' "upstream"
            ;;
        downstream|overlay|down)
            printf '%s\n' "downstream"
            ;;
        auto|"")
            printf '%s\n' "auto"
            ;;
        *)
            printf '%s\n' "$s"
            ;;
    esac
}

# -----------------------------------------------------------------------------
# video_get_dt_identity
#
# Delegates to platform_runtime_identity() from functestlib.sh when available
# (the shared single source of truth for board identity across audio and video).
# Falls back to an inline implementation with identical logic for environments
# where functestlib.sh is not sourced before lib_video.sh.
#
# Output: lowercased, space-joined identity string on stdout. May be empty
# if no device-tree/platform data is available (callers should treat that
# as "no match" rather than falling back to a caller-name heuristic).
# -----------------------------------------------------------------------------
video_get_dt_identity() {
    if command -v platform_runtime_identity >/dev/null 2>&1; then
        platform_runtime_identity
        return
    fi

    # Inline fallback — identical logic to platform_runtime_identity().
    identity="${PLATFORM_MACHINE:-} ${PLATFORM_TARGET:-}"
    identity="$identity ${PLATFORM_SOC_MACHINE:-}"
    identity="$identity ${PLATFORM_DT_MODEL:-}"
    identity="$identity ${PLATFORM_DT_COMPAT:-}"

    for dtf in \
        /proc/device-tree/model \
        /proc/device-tree/compatible \
        /sys/firmware/devicetree/base/model \
        /sys/firmware/devicetree/base/compatible
    do
        if [ -r "$dtf" ]; then
            dtv="$(tr '\000' ' ' <"$dtf" 2>/dev/null || true)"
            identity="$identity $dtv"
        fi
    done

    printf '%s\n' "$identity" | tr '[:upper:]' '[:lower:]'
}

# -----------------------------------------------------------------------------
# Platform detect → lemans|monaco|kodiak|shikra|unknown
# -----------------------------------------------------------------------------
video_detect_platform() {
    s="$(video_get_dt_identity)"

    # Monaco: qcs8300-ride, iq-8275-evk, qcs8275, generic qcs8300, or ride-sx+8300
    monaco_pat='qcs8300-ride|iq-8275-evk|qcs8275|qcs8300|ride-sx.*8300|8300.*ride-sx'
 
    # LeMans: qcs9100-ride, qcs9075, generic qcs9100, or ride-sx+9100
    lemans_pat='qcs9100-ride|qcs9075|qcs9100|ride-sx.*9100|9100.*ride-sx'
 
    # Kodiak: qcs6490, qcm6490, or rb3+6490
    kodiak_pat='qcs6490|qcm6490|rb3.*6490|6490.*rb3'

    # Shikra: matched by substring, same identity string as the other boards.
    shikra_pat='shikra'

    if printf '%s' "$s" | grep -Eq "$lemans_pat"; then
        printf '%s\n' "lemans"
        return 0
    fi

    if printf '%s' "$s" | grep -Eq "$monaco_pat"; then
        printf '%s\n' "monaco"
        return 0
    fi

    if printf '%s' "$s" | grep -Eq "$kodiak_pat"; then
        printf '%s\n' "kodiak"
        return 0
    fi

    if printf '%s' "$s" | grep -Eq "$shikra_pat"; then
        printf '%s\n' "shikra"
        return 0
    fi

    printf '%s\n' "unknown"
}

# -----------------------------------------------------------------------------
# Validation helpers
# -----------------------------------------------------------------------------
video_validate_upstream_loaded() {
    plat="$1"
 
    if [ -z "$plat" ]; then
        plat="$(video_detect_platform)"
    fi
 
    case "$plat" in
        lemans|monaco)
            # Any upstream build has qcom_iris present
            if video_has_module_loaded qcom_iris; then
                return 0
            fi
            return 1
            ;;
 
        kodiak)
            # Upstream valid if Venus trio present OR pure qcom_iris-only present
            if video_has_module_loaded venus_core && video_has_module_loaded venus_dec && video_has_module_loaded venus_enc; then
                return 0
            fi
 
            if video_has_module_loaded qcom_iris && ! video_has_module_loaded iris_vpu; then
                return 0
            fi
 
            return 1
            ;;

        shikra)
            # Shikra is upstream-only; qcom_iris is the sole driver (modular or
            # built-in). Use video_qcom_iris_active to cover both cases.
            if video_qcom_iris_active; then
                return 0
            fi
            return 1
            ;;
        *)
            [ "$(video_runtime_stack_status)" = "upstream" ]
            return $?
            ;;
    esac
}

video_validate_downstream_loaded() {
    plat="$1"
    case "$plat" in
        lemans|monaco)
            if video_has_module_loaded "$IRIS_VPU_MOD" && ! video_has_module_loaded "$IRIS_UP_MOD"; then
                return 0
            fi
            return 1
            ;;
        kodiak)
            if video_has_module_loaded "$IRIS_VPU_MOD" && ! video_has_module_loaded "$VENUS_CORE_MOD"; then
                return 0
            fi
            return 1
            ;;
        shikra)
            # Shikra is upstream-only; downstream is not supported.
            return 1
            ;;
        *)
            [ "$(video_runtime_stack_status)" = "downstream" ]
            return $?
            ;;
    esac
}

video_assert_stack() {
    plat="$1"
    want="$(video_normalize_stack "$2")"

    case "$want" in
        upstream|up|base)
            if video_validate_upstream_loaded "$plat"; then
                return 0
            fi
            case "$plat" in
                lemans|monaco)
                    log_fail "[STACK] Upstream requested but qcom_iris + iris_vpu are not both present."
                    ;;
                kodiak)
                    log_fail "[STACK] Upstream requested but venus_core/dec/enc are not all present."
                    ;;
                shikra)
                    log_fail "[STACK] Upstream requested but qcom_iris is not present (Shikra)."
                    ;;
                *)
                    log_fail "[STACK] Upstream requested but platform '$plat' is unknown."
                    ;;
            esac
            return 1
            ;;
        downstream|overlay|down)
            if [ "$plat" = "shikra" ]; then
                log_fail "[STACK] Downstream is not supported on Shikra (upstream-only platform)."
                return 1
            fi
            if video_validate_downstream_loaded "$plat"; then
                return 0
            fi
            case "$plat" in
                lemans|monaco)
                    log_fail "[STACK] Downstream requested but iris_vpu not present or qcom_iris still loaded."
                    ;;
                kodiak)
                    log_fail "[STACK] Downstream requested but iris_vpu not present or venus_core still loaded."
                    ;;
                *)
                    log_fail "[STACK] Downstream requested but platform '$plat' is unknown."
                    ;;
            esac
            return 1
            ;;
        *)
            log_fail "[STACK] Unknown target stack '$want'."
            return 1
            ;;
    esac
}

video_stack_status() {
    plat="$1"
 
    if [ -z "$plat" ]; then
        plat="$(video_detect_platform)"
    fi
 
    case "$plat" in
        lemans|monaco)
            # Upstream accepted if:
            # - pure upstream build: qcom_iris present and iris_vpu absent
            # - base+overlay build: qcom_iris and iris_vpu both present
            if video_has_module_loaded qcom_iris && ! video_has_module_loaded iris_vpu; then
                printf '%s\n' "upstream"
                return 0
            fi
 
            if video_has_module_loaded qcom_iris && video_has_module_loaded iris_vpu; then
                printf '%s\n' "upstream"
                return 0
            fi
 
            # Downstream if only iris_vpu is present (no qcom_iris)
            if video_has_module_loaded iris_vpu && ! video_has_module_loaded qcom_iris; then
                printf '%s\n' "downstream"
                return 0
            fi
            ;;
 
        kodiak)
            # Upstream accepted if:
            # - Venus trio present (canonical upstream on Kodiak), OR
            # - pure upstream build: qcom_iris present and iris_vpu absent
            if video_has_module_loaded venus_core && video_has_module_loaded venus_dec && video_has_module_loaded venus_enc; then
                printf '%s\n' "upstream"
                return 0
            fi
 
            if video_has_module_loaded qcom_iris && ! video_has_module_loaded iris_vpu; then
                printf '%s\n' "upstream"
                return 0
            fi
 
            # Downstream if iris_vpu present and Venus core not loaded
            if video_has_module_loaded iris_vpu && ! video_has_module_loaded venus_core; then
                printf '%s\n' "downstream"
                return 0
            fi
            ;;

        shikra)
            # Shikra is upstream-only; qcom_iris is the sole driver (modular or
            # built-in). Use video_qcom_iris_active to cover both cases.
            if video_qcom_iris_active; then
                printf '%s\n' "upstream"
                return 0
            fi
            ;;
        *)
            video_runtime_stack_status
            return $?
            ;;
    esac
 
    printf '%s\n' "unknown"
    return 1
}

# -----------------------------------------------------------------------------
# Unload all video modules relevant to platform (standalone-like)
# -----------------------------------------------------------------------------
video_unload_all_video_modules() {
    plat="$1"

    tryrmmod() {
        mod="$1"
        if video_has_module_loaded "$mod"; then
            if "$MODPROBE" -r "$mod" 2>/dev/null; then
                log_info "Removed module: $mod"
            else
                log_warn "Could not remove $mod via modprobe -r; retrying after short delay"
                video_usleep 0.2
                if "$MODPROBE" -r "$mod" 2>/dev/null; then
                    log_info "Removed module after retry: $mod"
                else
                    log_warn "Still could not remove: $mod"
                fi
            fi
        fi
    }

    case "$plat" in
        lemans|monaco)
            tryrmmod "$IRIS_UP_MOD"
            tryrmmod "$IRIS_VPU_MOD"
            tryrmmod "$IRIS_UP_MOD"
            ;;
        kodiak)
            tryrmmod "$VENUS_ENC_MOD"
            tryrmmod "$VENUS_DEC_MOD"
            tryrmmod "$VENUS_CORE_MOD"
            tryrmmod "$IRIS_VPU_MOD"
            tryrmmod "$IRIS_UP_MOD"
            ;;
        shikra)
            # Shikra is upstream-only; only qcom_iris needs to be unloaded.
            tryrmmod "$IRIS_UP_MOD"
            ;;
        *)
            :
            ;;
    esac

    depmod -a 2>/dev/null || true
    if command -v udevadm >/dev/null 2>&1; then
        udevadm settle 2>/dev/null || true
    fi
    video_usleep "${MOD_SETTLE_SLEEP}"
}

# -----------------------------------------------------------------------------
# Hot switch (best-effort, no reboot) — mirrors standalone flow
# -----------------------------------------------------------------------------
video_hot_switch_modules() {
    plat="$1"
    stack="$2"
    rc=0

    case "$plat" in
        lemans|monaco)
            if [ "$stack" = "downstream" ]; then
                video_block_upstream_strict
                video_unblock_mod_now "$IRIS_VPU_MOD"
                video_usleep "${MOD_SETTLE_SLEEP}"

                video_unload_all_video_modules "$plat"

                if ! video_modprobe_or_insmod "$IRIS_VPU_MOD"; then
                    rc=1
                fi
                video_usleep "${MOD_SETTLE_SLEEP}"

                if video_has_module_loaded "$IRIS_UP_MOD"; then
                    log_warn "$IRIS_UP_MOD reloaded unexpectedly; unloading and keeping block in place"
                    "$MODPROBE" -r "$IRIS_UP_MOD" 2>/dev/null || rc=1
                    video_usleep 0.2
                fi
            else
                video_unblock_mod_now "$IRIS_UP_MOD" "$IRIS_VPU_MOD"
                video_usleep "${MOD_SETTLE_SLEEP}"

                video_unload_all_video_modules "$plat"

                if ! video_modprobe_or_insmod "$IRIS_UP_MOD"; then
                    log_warn "modprobe $IRIS_UP_MOD failed; printing current runtime blocks & retrying"
                    video_list_runtime_blocks
                    video_unblock_mod_now "$IRIS_UP_MOD"
                    video_usleep "${MOD_SETTLE_SLEEP}"
                    video_modprobe_or_insmod "$IRIS_UP_MOD" || rc=1
                fi
                video_modprobe_or_insmod "$IRIS_VPU_MOD" || true
                video_usleep "${MOD_SETTLE_SLEEP}"
            fi
            ;;
        kodiak)
            if [ "$stack" = "downstream" ]; then
                video_block_mod_now "$VENUS_CORE_MOD" "$VENUS_DEC_MOD" "$VENUS_ENC_MOD" "$IRIS_UP_MOD"
                video_unblock_mod_now "$IRIS_VPU_MOD"
                video_usleep "${MOD_SETTLE_SLEEP}"

                "$MODPROBE" -r "$IRIS_VPU_MOD" 2>/dev/null || true
                "$MODPROBE" -r "$VENUS_ENC_MOD" 2>/dev/null || true
                "$MODPROBE" -r "$VENUS_DEC_MOD" 2>/dev/null || true
                "$MODPROBE" -r "$VENUS_CORE_MOD" 2>/dev/null || true
                "$MODPROBE" -r "$IRIS_UP_MOD" 2>/dev/null || true
                video_usleep "${MOD_SETTLE_SLEEP}"

                if ! video_modprobe_or_insmod "$IRIS_VPU_MOD"; then
                    log_warn "Kodiak: failed to load $IRIS_VPU_MOD"
                    rc=1
                fi

                if [ -n "${VIDEO_FW_DS:-}" ] && [ -f "$VIDEO_FW_DS" ]; then
                    log_info "Kodiak: applying the explicit downstream firmware override"
                    if ! video_kodiak_swap_and_reload "$VIDEO_FW_DS"; then
                        log_warn "Kodiak: firmware override swap/reload reported failure"
                    fi
                else
                    log_info "Kodiak: using upstream image-provided firmware for the downstream stack"
                fi
                video_usleep "${MOD_SETTLE_SLEEP}"

                video_log_fw_hint
            else
                video_unblock_mod_now "$VENUS_CORE_MOD" "$VENUS_DEC_MOD" "$VENUS_ENC_MOD" "$IRIS_VPU_MOD"
                "$MODPROBE" -r "$IRIS_VPU_MOD" 2>/dev/null || true
                video_usleep "${MOD_SETTLE_SLEEP}"
                video_modprobe_or_insmod "$VENUS_CORE_MOD" || rc=1
                video_modprobe_or_insmod "$VENUS_DEC_MOD" || true
                video_modprobe_or_insmod "$VENUS_ENC_MOD" || true
                video_usleep "${MOD_SETTLE_SLEEP}"
                video_log_fw_hint
            fi
            ;;
        shikra)
            # Shikra is upstream-only; downstream is not supported.
            if [ "$stack" = "downstream" ]; then
                log_warn "Shikra is upstream-only; downstream stack is not supported."
                rc=1
            else
                video_unblock_mod_now "$IRIS_UP_MOD"
                video_usleep "${MOD_SETTLE_SLEEP}"
                video_unload_all_video_modules "$plat"
                if ! video_modprobe_or_insmod "$IRIS_UP_MOD"; then
                    log_warn "modprobe $IRIS_UP_MOD failed on Shikra"
                    rc=1
                fi
                video_usleep "${MOD_SETTLE_SLEEP}"
            fi
            ;;
        *)
            rc=1
            ;;
    esac

    return $rc
}

# -----------------------------------------------------------------------------
# Resolve the same desired stack for preparation and final validation.
# -----------------------------------------------------------------------------
video_resolve_stack() {
    vrs_want=$(video_normalize_stack "$1")
    vrs_plat="$2"
    if [ "$vrs_want" != "auto" ]; then
        printf '%s\n' "$vrs_want"
        return 0
    fi
    vrs_pref=$(video_auto_preference_from_blacklist "$vrs_plat")
    if [ "$vrs_pref" != "unknown" ]; then
        printf '%s\n' "$vrs_pref"
        return 0
    fi
    vrs_current=$(video_stack_status "$vrs_plat")
    case "$vrs_current" in
        upstream|downstream)
            printf '%s\n' "$vrs_current"
            ;;
        *)
            if video_platform_has_stack_policy "$vrs_plat"; then
                printf '%s\n' upstream
            else
                printf '%s\n' "$vrs_current"
            fi
            ;;
    esac
}

# video_ensure_stack <stack> <platform>
# Reuse active runtime codecs on boards without a module-switch policy.
video_ensure_stack() {
    want_raw="$1" # upstream|downstream|auto|base|overlay|up|down
    plat="$2"
 
    if [ -z "$plat" ]; then
        plat="$(video_detect_platform)"
    fi
 
    want="$(video_resolve_stack "$want_raw" "$plat")"
 
    if [ "$(video_normalize_stack "$want_raw")" = "auto" ]; then
        log_info "AUTO stack selection => $want"
    fi

    if ! video_platform_has_stack_policy "$plat"; then
        runtime_state=$(video_stack_status "$plat")
        case "$runtime_state" in
            upstream|downstream)
                if [ "$runtime_state" = "$want" ]; then
                    printf '%s\n' "$runtime_state"
                    return 0
                fi
                ;;
        esac
        log_warn "[STACK] requested=$want observed=$runtime_state platform=$plat, no module-switch policy is available" >&2
        printf '%s\n' "$runtime_state"
        return 1
    fi
 
    # ----------------------------------------------------------------------
    # Early no-op: if current state already equals desired, do NOT hot switch.
    # This covers:
    # - Build #1 (pure upstream: qcom_iris only) on lemans/monaco/kodiak
    # - Build #2 (base+overlay: qcom_iris + iris_vpu) when upstream is requested
    # - Downstream already active (e.g., iris_vpu only on lemans/monaco, or kodiak downstream)
    # Still allow Kodiak downstream FW swap without touching modules.
    # ----------------------------------------------------------------------
    cur_state="$(video_stack_status "$plat")"
 
    if [ "$cur_state" = "$want" ]; then
        if [ "$plat" = "kodiak" ] && [ "$want" = "downstream" ] && [ -n "$VIDEO_FW_DS" ] && [ -f "$VIDEO_FW_DS" ]; then
            log_info "Kodiak: downstream already active; applying FW swap + live reload without hot switch."
            video_kodiak_swap_and_reload "$VIDEO_FW_DS" || log_warn "Kodiak: FW swap/reload failed (continuing)"
        fi
        printf '%s\n' "$cur_state"
        return 0
    fi
 
    # Fast paths (retain existing logic; these also help when cur_state was unknown)
    case "$want" in
        upstream|up|base)
            case "$plat" in
                lemans|monaco)
                    if video_has_module_loaded qcom_iris && ! video_has_module_loaded iris_vpu; then
                        printf '%s\n' "upstream"
                        return 0
                    fi
                    ;;
                kodiak)
                    if video_has_module_loaded venus_core && video_has_module_loaded venus_dec && video_has_module_loaded venus_enc; then
                        printf '%s\n' "upstream"
                        return 0
                    fi
                    if video_has_module_loaded qcom_iris && ! video_has_module_loaded iris_vpu; then
                        printf '%s\n' "upstream"
                        return 0
                    fi
                    ;;
            esac
            if video_validate_upstream_loaded "$plat"; then
                printf '%s\n' "upstream"
                return 0
            fi
            ;;
        downstream|overlay|down)
            if video_validate_downstream_loaded "$plat"; then
                if [ "$plat" = "kodiak" ] && [ -n "$VIDEO_FW_DS" ]; then
                    log_info "Kodiak: downstream already loaded, FW override provided — performing FW swap + live reload."
                    video_kodiak_swap_and_reload "$VIDEO_FW_DS" || log_warn "Kodiak: post-switch FW swap/reload failed (continuing)"
                fi
                printf '%s\n' "downstream"
                return 0
            fi
            ;;
    esac
 
    # Only reach here if a switch is actually required.
    video_apply_blacklist_for_stack "$plat" "$want" || return 1
    video_usleep "${MOD_SETTLE_SLEEP}"
 
    video_hot_switch_modules "$plat" "$want" || true
 
    if [ "$plat" = "kodiak" ] && [ "$want" = "downstream" ] && [ -n "$VIDEO_FW_DS" ] && [ -f "$VIDEO_FW_DS" ]; then
        if video_validate_downstream_loaded "$plat"; then
            log_info "Kodiak: downstream active and FW override detected — ensuring FW swap + live reload."
            video_kodiak_swap_and_reload "$VIDEO_FW_DS" || log_warn "Kodiak: post-switch FW swap/reload failed (continuing)"
        fi
    fi
 
    if [ "$want" = "upstream" ]; then
        if video_validate_upstream_loaded "$plat"; then
            printf '%s\n' "upstream"
            return 0
        fi
    else
        if video_validate_downstream_loaded "$plat"; then
            printf '%s\n' "downstream"
            return 0
        fi
    fi
 
    printf '%s\n' "unknown"
    return 1
}

video_block_upstream_strict() {
    video_block_mod_now "$IRIS_UP_MOD"

    if [ -w /etc/modprobe.d ]; then
        if ! grep -q "install[[:space:]]\+${IRIS_UP_MOD}[[:space:]]\+/bin/false" /etc/modprobe.d/qcom_iris-block.conf 2>/dev/null; then
            printf 'install %s /bin/false\n' "$IRIS_UP_MOD" >> /etc/modprobe.d/qcom_iris-block.conf 2>/dev/null || true
        fi

        depmod -a 2>/dev/null || true

        if command -v udevadm >/dev/null 2>&1; then
            udevadm control --reload-rules 2>/dev/null || true
            udevadm settle 2>/dev/null || true
        fi

        video_usleep "${MOD_SETTLE_SLEEP}"
    fi
}

# -----------------------------------------------------------------------------
# udev refresh + prune stale /dev/video* and /dev/media* nodes
# -----------------------------------------------------------------------------
video_clean_and_refresh_v4l() {
    # Refresh udev-managed nodes (best-effort). Do NOT prune/delete anything.
    if video_exist_cmd udevadm; then
        log_info "udev trigger: video4linux/media"
        udevadm trigger --subsystem-match=video4linux --action=change 2>/dev/null || true
        udevadm trigger --subsystem-match=media --action=change 2>/dev/null || true
        udevadm settle 2>/dev/null || true
    fi
 
    # Recreate missing /dev nodes using /sys/dev/char mapping.
    # Additive-only: never modify existing nodes (no chmod/chgrp on existing).
    for sysdev in /sys/dev/char/*; do
        [ -e "$sysdev" ] || continue
 
        majmin=$(basename "$sysdev")
        case "$majmin" in
            *:*)
                major=${majmin%:*}
                minor=${majmin#*:}
                ;;
            *)
                continue
                ;;
        esac
 
        case "$major" in ''|*[!0-9]*) continue ;; esac
        case "$minor" in ''|*[!0-9]*) continue ;; esac
 
        tgt=$(readlink -f "$sysdev" 2>/dev/null || true)
        [ -n "$tgt" ] || continue
 
        # Media controller nodes
        case "$tgt" in
            */media[0-9]*)
                bn=$(basename "$tgt")   # e.g. media0
                devnode="/dev/$bn"
 
                # Never touch if it already exists
                if [ -e "$devnode" ]; then
                    continue
                fi
 
                log_info "Recreating missing node: $devnode (c $major $minor)"
                mknod "$devnode" c "$major" "$minor" 2>/dev/null || true
                chgrp video "$devnode" 2>/dev/null || true
                chmod 660 "$devnode" 2>/dev/null || true
                ;;
        esac
 
        # V4L2 video nodes
        case "$tgt" in
            */video4linux/video[0-9]*)
                bn=$(basename "$tgt")   # e.g. video0
                devnode="/dev/$bn"
 
                # Never touch if it already exists
                if [ -e "$devnode" ]; then
                    continue
                fi
 
                log_info "Recreating missing node: $devnode (c $major $minor)"
                mknod "$devnode" c "$major" "$minor" 2>/dev/null || true
                chgrp video "$devnode" 2>/dev/null || true
                chmod 660 "$devnode" 2>/dev/null || true
                ;;
        esac
    done
}
# -----------------------------------------------------------------------------
# DMESG triage
# -----------------------------------------------------------------------------
video_scan_dmesg_if_enabled() {
    dm="$1"
    logdir="$2"
    if [ "$dm" -ne 1 ] 2>/dev/null; then
        return 2
    fi
    MODS='oom|memory|BUG|hung task|soft lockup|hard lockup|rcu|page allocation failure|I/O error'
    EXCL='using dummy regulator|not found|EEXIST|probe deferred'
    if scan_dmesg_errors "$logdir" "$MODS" "$EXCL"; then
        return 0
    fi
    return 1
}

# -----------------------------------------------------------------------------
# JSON helpers (jq-free) — robust multi-key scan
# -----------------------------------------------------------------------------
video_is_decode_cfg() {
    cfg="$1"
    b=$(basename "$cfg" | tr '[:upper:]' '[:lower:]')

    case "$b" in
        *dec*.json)
            return 0
            ;;
        *enc*.json)
            return 1
            ;;
    esac

    dom=$(sed -n 's/.*"Domain"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$cfg" 2>/dev/null | head -n 1)
    dom_l=$(printf '%s' "$dom" | tr '[:upper:]' '[:lower:]')

    case "$dom_l" in
        decoder|decode)
            return 0
            ;;
        encoder|encode)
            return 1
            ;;
    esac

    return 0
}

video_extract_scalar() {
    k="$1"
    cfg="$2"
    sed -n "s/.*\"$k\"[[:space:]]*:[[:space:]]*\"\\([^\"\r\n]*\\)\".*/\\1/p" "$cfg"
}

video_extract_array() {
    k="$1"
    cfg="$2"
    sed -n "s/.*\"$k\"[[:space:]]*:\\s*\\[\\(.*\\)\\].*/\\1/p" "$cfg" \
        | tr ',' '\n' \
        | sed -n 's/.*"\([^"]*\)".*/\1/p'
}

video_extract_array_ml() {
    k="$1"
    cfg="$2"
    awk -v k="$k" '
        $0 ~ "\""k"\"[[:space:]]*:" {in=1}
        in {print; if ($0 ~ /\]/) exit}
    ' "$cfg" \
        | sed -n 's/.*"\([^"]*\)".*/\1/p' \
        | grep -vx "$k"
}

video_strings_from_array_key() {
    k="$1"
    cfg="$2"
    {
        video_extract_array_ml "$k" "$cfg"
        video_extract_array "$k" "$cfg"
    } 2>/dev/null \
        | sed '/^$/d' \
        | awk '!seen[$0]++'
}

video_extract_base_dirs() {
    cfg="$1"
    for k in InputDir InputDirectory InputFolder BasePath BaseDir; do
        video_extract_scalar "$k" "$cfg"
    done \
        | sed '/^$/d' \
        | head -n 1
}

video_guess_codec_from_cfg() {
    cfg="$1"

    for k in Codec codec CodecName codecName VideoCodec videoCodec DecoderName EncoderName Name name; do
        v=$(video_extract_scalar "$k" "$cfg" | head -n 1)
        if [ -n "$v" ]; then
            printf '%s\n' "$v"
            return 0
        fi
    done

    for tok in hevc h265 h264 av1 vp9 vp8 mpeg4 mpeg2 h263 avc; do
        if grep -qiE "(^|[^A-Za-z0-9])${tok}([^A-Za-z0-9]|$)" "$cfg" 2>/dev/null; then
            printf '%s\n' "$tok"
            return 0
        fi
    done

    b=$(basename "$cfg" | tr '[:upper:]' '[:lower:]')
    for tok in hevc h265 h264 av1 vp9 vp8 mpeg4 mpeg2 h263 avc; do
        case "$b" in
            *"$tok"*)
                printf '%s\n' "$tok"
                return 0
                ;;
        esac
    done

    printf '%s\n' "unknown"
    return 0
}

video_canon_codec() {
    c=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    case "$c" in
        h265|hevc)
            printf '%s\n' "hevc"
            ;;
        h264|avc)
            printf '%s\n' "h264"
            ;;
        vp9)
            printf '%s\n' "vp9"
            ;;
        vp8)
            printf '%s\n' "vp8"
            ;;
        av1)
            printf '%s\n' "av1"
            ;;
        mpeg4)
            printf '%s\n' "mpeg4"
            ;;
        mpeg2)
            printf '%s\n' "mpeg2"
            ;;
        h263)
            printf '%s\n' "h263"
            ;;
        *)
            printf '%s\n' "$c"
            ;;
    esac
}

video_pretty_name_from_cfg() {
    cfg="$1"
    base=$(basename "$cfg" .json)
    nm=$(video_extract_scalar "name" "$cfg")
    if [ -z "$nm" ]; then
        nm=$(video_extract_scalar "Name" "$cfg")
    fi
    if video_is_decode_cfg "$cfg"; then
        cd_op="Decode"
    else
        cd_op="Encode"
    fi
    codec=$(video_extract_scalar "codec" "$cfg")
    if [ -z "$codec" ]; then
        codec=$(video_extract_scalar "Codec" "$cfg")
    fi
    nice="$cd_op:$base"
    if [ -n "$nm" ]; then
        nice="$nm"
    elif [ -n "$codec" ]; then
        nice="$cd_op:$codec ($base)"
    fi
    safe=$(printf '%s' "$nice" | tr ' ' '_' | tr -cd 'A-Za-z0-9._-')
    printf '%s|%s\n' "$nice" "$safe"
}

# Collect input clip paths from varied schemas (expanded keys)
video_extract_input_clips() {
    cfg="$1"

    {
        for k in \
            InputPath inputPath Inputpath input InputFile input_file infile InFile InFileName \
            FilePath Source Clip File Bitstream BitstreamFile YUV YUVFile YuvFileName Path RawFile RawInput RawYUV \
            Sequence
        do
            video_extract_scalar "$k" "$cfg"
        done
    } 2>/dev/null | sed '/^$/d'

    {
        for k in Inputs InputFiles input_files Clips Files FileList Streams Bitstreams FileNames InputStreams; do
            video_strings_from_array_key "$k" "$cfg"
        done
    } 2>/dev/null | sed '/^$/d'

    basedir=$(video_extract_base_dirs "$cfg")
    if [ -n "$basedir" ]; then
        for arr in Files Inputs Clips InputFiles FileNames; do
            video_strings_from_array_key "$arr" "$cfg" | sed '/^\//! s_^_'"$basedir"'/_'
        done
    fi
}

# -----------------------------------------------------------------------------
# Network-aware clip ensure/fetch
# -----------------------------------------------------------------------------
# video_ensure_archive_extractor <url-or-path>
# Check tar and, for gzip bundles, gzip support before local or remote extraction.
# Keep diagnostics in LOG_DIR or CWD. Return 0 ready, 1 preparation failed.
video_ensure_archive_extractor() (
    veae_dir="${LOG_DIR:-$PWD}"
    if ! mkdir -p "$veae_dir"; then
        log_error "Cannot create video asset artifact directory: $veae_dir"
        return 1
    fi
    veae_path="${1%%\?*}"
    case "$veae_path" in
        *.gz|*.tgz)
            veae_mode=gzip
            ;;
        *)
            veae_mode=tar
            ;;
    esac
    ensure_tar_extractor "$veae_dir" video-extract "$veae_mode"
)

# video_fetch_clip_bundle <url>
# Ensure tools before the shared early or per-test fetch, preserving status 0/1/2.
# No driver, firmware or stack changes. Preparation failure returns 1.
video_fetch_clip_bundle() (
    video_ensure_archive_extractor "$1" || return 1
    extract_tar_from_url "$1"
)

video_ensure_clips_present_or_fetch() {
    cfg="$1"
    tu="$2"

    clips=$(video_extract_input_clips "$cfg")
    if [ -z "$clips" ]; then
        return 0
    fi

    tmp_list="${LOG_DIR:-.}/.video_missing.$$"
    : > "$tmp_list"

    printf '%s\n' "$clips" | while IFS= read -r p; do
        [ -z "$p" ] && continue
        case "$p" in
            /*)
                abs="$p"
                ;;
            *)
                abs=$(cd "$(dirname "$cfg")" 2>/dev/null && pwd)/$p
                ;;
        esac
        [ -f "$abs" ] || printf '%s\n' "$abs" >> "$tmp_list"
    done

    if [ ! -s "$tmp_list" ]; then
        rm -f "$tmp_list" 2>/dev/null || true
        return 0
    fi

    log_warn "Some input clips are missing (list: $tmp_list)"

    if [ -z "$tu" ]; then
        tu="$TAR_URL"
    fi

    if command -v ensure_network_online >/dev/null 2>&1; then
        ensure_network_online
        video_network_rc=$?

        case "$video_network_rc" in
            0)
                ;;
            1)
                log_warn "No configured IP route is available, cannot fetch media bundle"
                rm -f "$tmp_list" 2>/dev/null || true
                return 2
                ;;
            2)
                log_info "Generic reachability is inconclusive, trying the configured media endpoint"
                ;;
        esac
    fi

    if [ -n "$tu" ]; then
        log_info "Attempting fetch via TAR_URL=$tu"
        video_fetch_clip_bundle "$tu"
        video_fetch_rc=$?
        rm -f "$tmp_list" 2>/dev/null || true

        case "$video_fetch_rc" in
            0)
                return 0
                ;;
            2)
                log_warn "Media endpoint is unavailable for this environment"
                return 2
                ;;
            *)
                log_warn "Fetch/extract failed for TAR_URL"
                return 1
                ;;
        esac
    fi

    log_warn "No TAR_URL provided; cannot fetch media bundle."
    rm -f "$tmp_list" 2>/dev/null || true
    return 1
}

# -----------------------------------------------------------------------------
# JUnit helper
# -----------------------------------------------------------------------------
video_junit_append_case() {
    of="$1"
    class="$2"
    name="$3"
    t="$4"
    st="$5"
    logf="$6"

    if [ -z "$of" ]; then
        return 0
    fi

    tailtxt=""
    if [ -f "$logf" ]; then
        tailtxt=$(tail -n 50 "$logf" 2>/dev/null | sed 's/&/\&amp;/g;s/</\&lt;/g;s/>/\&gt;/g')
    fi

    {
        printf ' <testcase classname="%s" name="%s" time="%s">\n' "$class" "$name" "$t"
        case "$st" in
            PASS)
                :
                ;;
            SKIP)
                printf ' <skipped/>\n'
                ;;
            FAIL)
                printf ' <failure message="%s">\n' "failed"
                printf '%s\n' "$tailtxt"
                printf ' </failure>\n'
                ;;
        esac
        printf ' </testcase>\n'
    } >> "$of"
}

# -----------------------------------------------------------------------------
# Timeout wrapper availability + single run
# -----------------------------------------------------------------------------
video_have_run_with_timeout() {
    video_exist_cmd run_with_timeout
}

video_prepare_app() {
    app="${VIDEO_APP:-/usr/bin/iris_v4l2_test}"

    if [ -z "$app" ] || [ ! -e "$app" ]; then
        log_fail "App not found: $app"
        return 1
    fi

    if [ -x "$app" ]; then
        return 0
    fi

    if chmod +x "$app" 2>/dev/null; then
        log_info "Set executable bit on $app"
        return 0
    fi

    tmp="/tmp/$(basename "$app").$$"
    if cp -f "$app" "$tmp" 2>/dev/null && chmod +x "$tmp" 2>/dev/null; then
        VIDEO_APP="$tmp"
        log_info "Using temp executable copy: $VIDEO_APP"
        return 0
    fi

    log_warn "Could not make app executable (chmod/copy failed). Execution may fail."
    return 1
}

video_iris_output_has_failure() {
    # Return success when iris_v4l2_test emitted a conclusive failure marker.
    output_file="$1"

    [ -r "$output_file" ] || return 1

    grep -Eiq \
        '^[[:space:]]*(ERROR|FAIL)([[:space:]:!]|$)|^[[:space:]]*\[(ERROR|FAIL)\]|^[[:space:]]*FAILED!([[:space:]]|$)|Testcase(\[[^]]*\])?[[:space:]]*:[[:space:]]*Failed([[:space:]]|$)' \
        "$output_file"
}

# -----------------------------------------------------------------------------
# Output verification against a software decode (FFmpeg)
# -----------------------------------------------------------------------------
# VIDEO_VERIFY    off (default): judge on the app's exit status and log, as
#                 before; on: a case passes only when its output matches an
#                 FFmpeg software decode, and the suites SKIP without ffmpeg.
# VIDEO_FFMPEG    reference decoder (default: ffmpeg in PATH)
# VIDEO_MIN_PSNR  minimum average luma PSNR of an encode, in dB (default 25)
# VIDEO_VERIFY_TIMEOUT  bound of each FFmpeg run, in seconds (default 600)
VIDEO_VERIFY="${VIDEO_VERIFY:-off}"
VIDEO_FFMPEG="${VIDEO_FFMPEG:-ffmpeg}"
VIDEO_MIN_PSNR="${VIDEO_MIN_PSNR:-25}"
VIDEO_VERIFY_TIMEOUT="${VIDEO_VERIFY_TIMEOUT:-600}"

# video_verify_settings_valid: 0 when VIDEO_VERIFY is on or off,
# VIDEO_MIN_PSNR is a number and VIDEO_VERIFY_TIMEOUT a positive integer.
video_verify_settings_valid() {
    case "$VIDEO_VERIFY" in
        on|off) ;;
        *) return 1 ;;
    esac
    printf '%s\n' "$VIDEO_MIN_PSNR" | grep -Eq '^[0-9]+([.][0-9]+)?$' &&
        printf '%s\n' "$VIDEO_VERIFY_TIMEOUT" | grep -Eq '^[1-9][0-9]*$'
}

# video_verify_active: 0 when outputs are verified in this run.
video_verify_active() {
    if [ "$VIDEO_VERIFY" != "on" ]; then
        return 1
    fi
    video_exist_cmd "$VIDEO_FFMPEG"
}

# video_ffmpeg <args...>: FFmpeg bounded by VIDEO_VERIFY_TIMEOUT where
# run_with_timeout is available.
video_ffmpeg() {
    if video_exist_cmd run_with_timeout; then
        run_with_timeout "$VIDEO_VERIFY_TIMEOUT" "$VIDEO_FFMPEG" "$@"
    else
        "$VIDEO_FFMPEG" "$@"
    fi
}

# video_ffmpeg_has_decoder <h264|hevc|vp9>: 0 when VIDEO_FFMPEG can decode it.
video_ffmpeg_has_decoder() {
    if [ -z "${VIDEO_FFMPEG_DECODERS:-}" ]; then
        VIDEO_FFMPEG_DECODERS=$(video_ffmpeg -hide_banner -decoders 2>/dev/null | awk '$1 ~ /^V/ { print $2 }')
    fi
    printf '%s\n' "$VIDEO_FFMPEG_DECODERS" | grep -qx "$1"
}

# video_cfg_ffmpeg_codec <cfg>: the FFmpeg decoder a config's stream needs.
video_cfg_ffmpeg_codec() {
    case "$(video_canon_codec "$(video_guess_codec_from_cfg "$1")")" in
        *265*|*[Hh][Ee][Vv][Cc]*) echo hevc ;;
        *[Vv][Pp]9*) echo vp9 ;;
        *) echo h264 ;;
    esac
}

# video_verify_cfg_supported <cfg>: 0 when the output of <cfg> can be
# checked; otherwise prints why not.
video_verify_cfg_supported() {
    if [ "$(grep -o '"Outputpath"' "$1" | wc -l)" -ne 1 ]; then
        echo "needs exactly one Outputpath (one test case per config)"
        return 1
    fi
    case "$(video_extract_scalar PixelFormat "$1" | head -n 1)" in
        NV12|nv12|"") ;;
        *) echo "only NV12 output is compared"; return 1 ;;
    esac
    vcs_dec=$(video_cfg_ffmpeg_codec "$1")
    if ! video_ffmpeg_has_decoder "$vcs_dec"; then
        echo "$VIDEO_FFMPEG has no $vcs_dec decoder"
        return 1
    fi
    return 0
}

# video_framemd5 <out> <pix_fmt> <frames> <ffmpeg input args...>
# Decode the first video stream in software and write one md5 per frame in
# <pix_fmt> to <out> (FFmpeg framemd5). <frames> <= 0 means all frames.
video_framemd5() {
    vfm_out="$1"
    vfm_fmt="$2"
    vfm_frames="$3"
    shift 3
    vfm_lim=""
    if [ "$vfm_frames" -gt 0 ] 2>/dev/null; then
        vfm_lim="-frames:v $vfm_frames"
    fi
    # shellcheck disable=SC2086
    video_ffmpeg -nostdin -hide_banner -v error -y "$@" -map 0:v:0 $vfm_lim \
        -pix_fmt "$vfm_fmt" -f framemd5 "$vfm_out"
}

# video_framemd5_hashes <framemd5 file>: the md5 column, one line per frame.
# Returns 1 when the file holds no frame, or a frame line without exactly six
# fields or a 32-digit hexadecimal md5, so truncated output is not compared.
# The printed column is the same either way.
video_framemd5_hashes() {
    awk -F',' '
        /^#/ || /^[[:space:]]*$/ { next }
        NF < 6 { bad = 1; next }
        {
            hash = $6
            gsub(/[[:space:]]/, "", hash)
            if (NF != 6 || length(hash) != 32 || hash ~ /[^0-9a-fA-F]/) bad = 1
            print hash
            frames++
        }
        END { exit bad || !frames }
    ' "$1"
}

# video_md5_compare <reference list> <output list> <tag>
# Lists hold one md5 per frame. 0 when both have the same frames.
video_md5_compare() {
    vmc_ref="$1"
    vmc_out="$2"
    vmc_tag="$3"
    vmc_nref=$(wc -l <"$vmc_ref" | tr -d ' ')
    vmc_nout=$(wc -l <"$vmc_out" | tr -d ' ')
    if [ "$vmc_nref" -eq 0 ]; then
        log_fail "[$vmc_tag] verify: reference decode produced no frames"
        return 1
    fi
    if [ "$vmc_nref" -ne "$vmc_nout" ]; then
        log_fail "[$vmc_tag] verify: $vmc_nout frames, reference decode has $vmc_nref"
        return 1
    fi
    vmc_bad=$(awk 'NR == FNR { r[FNR] = $0; next }
        $0 != r[FNR] { n++; if (!f) f = FNR } END { printf "%d %d", n, f }' "$vmc_ref" "$vmc_out")
    if [ "${vmc_bad% *}" -ne 0 ]; then
        log_fail "[$vmc_tag] verify: ${vmc_bad% *} of $vmc_nref frames differ from the reference decode (first: frame ${vmc_bad#* })"
        return 1
    fi
    log_info "[$vmc_tag] verify: $vmc_nref frames match the reference decode"
    return 0
}

# video_psnr_y <log> <test input args> -- <reference input args>
# Average luma PSNR of the test stream against the reference, frames paired
# by index. Prints the value ("inf" when identical); FFmpeg's report goes
# to <log>.
video_psnr_y() {
    vpy_log="$1"
    shift
    vpy_n=0
    for vpy_arg in "$@"; do
        [ "$vpy_arg" = "--" ] && break
        vpy_n=$((vpy_n + 1))
    done
    if [ "$vpy_n" -eq $# ]; then
        log_fail "video_psnr_y: no -- between the test and reference inputs"
        return 1
    fi
    # Rotate the test arguments behind the reference ones, keeping each
    # argument intact: FFmpeg input 0 is then the reference, 1 the test.
    while [ "$vpy_n" -gt 0 ]; do
        set -- "$@" "$1"
        shift
        vpy_n=$((vpy_n - 1))
    done
    shift
    # psnr pairs frames by timestamp and raw YUV has no rate of its own:
    # give both inputs the same timebase and index-based timestamps, and
    # stop at the shorter one (an encode of the first NumFrames frames).
    video_ffmpeg -nostdin -hide_banner -v info -y "$@" -lavfi \
        "[1:v]settb=1/30,setpts=N[a];[0:v]settb=1/30,setpts=N[b];[a][b]psnr=shortest=1" \
        -f null - >"$vpy_log" 2>&1 || return 1
    sed -n 's/.*PSNR y:\([0-9.inf]*\) .*/\1/p' "$vpy_log" | tail -n 1
}

# video_psnr_frames <log>: the number of frames video_psnr_y compared.
video_psnr_frames() {
    tr '\r' '\n' <"$1" | sed -n 's/^frame= *\([0-9][0-9]*\) .*/\1/p' | tail -n 1
}

# video_psnr_ok <value> <minimum>: 0 when value >= minimum ("inf" passes).
video_psnr_ok() {
    if [ "$1" = "inf" ]; then
        return 0
    fi
    awk -v v="$1" -v m="$2" 'BEGIN { exit !(v != "" && v + 0 >= m + 0) }'
}

# video_frame_count <framemd5 file>
video_frame_count() {
    video_framemd5_hashes "$1" | wc -l | tr -d ' '
}

# video_cfg_number <key> <cfg>: an unquoted numeric value of a JSON config.
video_cfg_number() {
    sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\(-\{0,1\}[0-9][0-9]*\).*/\1/p" "$2" | head -n 1
}

# video_verify_stage_cfg <cfg> <outfile> <staged cfg>
# Copy <cfg> with its Outputpath pointed at <outfile>, which is escaped as
# a JSON string and then as sed replacement text. A newline is refused.
video_verify_stage_cfg() {
    case "$2" in
        *"
"*)
            log_fail "video_verify_stage_cfg: newline in output path: $2"
            return 1
            ;;
    esac
    vvsc_path=$(printf '%s\n' "$2" | sed -e 's/[\\"]/\\&/g' -e 's/[\\&|]/\\&/g')
    sed "s|\"Outputpath\"[[:space:]]*:[[:space:]]*\"[^\"]*\"|\"Outputpath\": \"$vvsc_path\"|" "$1" >"$3"
}

# video_verify_iris_output <cfg> <outfile> <tag>
# Check what iris_v4l2_test wrote for <cfg>: a decode must match a software
# decode of InputPath frame for frame (NV12 md5); an encode must hold one
# frame per input frame and reach VIDEO_MIN_PSNR against the NV12 input.
video_verify_iris_output() {
    vio_cfg="$1"
    vio_outf="$2"
    vio_tag="$3"
    vio_in=$(video_extract_scalar InputPath "$vio_cfg" | head -n 1)
    vio_fmt=$(video_extract_scalar PixelFormat "$vio_cfg" | head -n 1)
    vio_w=$(video_cfg_number Width "$vio_cfg")
    vio_h=$(video_cfg_number Height "$vio_cfg")
    vio_n=$(video_cfg_number NumFrames "$vio_cfg")
    vio_dir=$(dirname "$vio_outf")

    if [ ! -s "$vio_outf" ]; then
        log_fail "[$vio_tag] verify: no output written to $vio_outf"
        return 1
    fi
    case "$vio_fmt" in
        NV12|nv12|"") ;;
        *)
            log_fail "[$vio_tag] verify: $vio_fmt output cannot be compared (NV12 only)"
            return 1
            ;;
    esac
    if [ -z "$vio_w" ] || [ -z "$vio_h" ] || [ ! -f "$vio_in" ]; then
        log_fail "[$vio_tag] verify: need Width, Height and a readable InputPath ($vio_in)"
        return 1
    fi

    if video_is_decode_cfg "$vio_cfg"; then
        video_framemd5 "$vio_dir/$vio_tag.ref.framemd5" nv12 "${vio_n:--1}" -i "$vio_in" || {
            log_fail "[$vio_tag] verify: reference decode of $vio_in failed"
            return 1
        }
        video_framemd5 "$vio_dir/$vio_tag.out.framemd5" nv12 -1 -f rawvideo -pix_fmt nv12 \
            -s "${vio_w}x${vio_h}" -i "$vio_outf" || {
            log_fail "[$vio_tag] verify: cannot read $vio_outf as ${vio_w}x${vio_h} NV12"
            return 1
        }
        video_framemd5_hashes "$vio_dir/$vio_tag.ref.framemd5" >"$vio_dir/$vio_tag.ref.md5"
        video_framemd5_hashes "$vio_dir/$vio_tag.out.framemd5" >"$vio_dir/$vio_tag.out.md5"
        video_md5_compare "$vio_dir/$vio_tag.ref.md5" "$vio_dir/$vio_tag.out.md5" "$vio_tag"
        return $?
    fi

    vio_es=$(video_cfg_ffmpeg_codec "$vio_cfg")
    vio_fsz=$((vio_w * vio_h * 3 / 2))
    vio_want=$(( $(wc -c <"$vio_in") / vio_fsz ))
    if [ "${vio_n:--1}" -gt 0 ] 2>/dev/null && [ "$vio_n" -lt "$vio_want" ]; then
        vio_want="$vio_n"
    fi
    video_framemd5 "$vio_dir/$vio_tag.out.framemd5" nv12 -1 -f "$vio_es" -i "$vio_outf" || {
        log_fail "[$vio_tag] verify: software decode of $vio_outf failed"
        return 1
    }
    vio_got=$(video_frame_count "$vio_dir/$vio_tag.out.framemd5")
    if [ "$vio_got" -ne "$vio_want" ]; then
        log_fail "[$vio_tag] verify: encoded $vio_got frames, input has $vio_want"
        return 1
    fi
    vio_psnr=$(video_psnr_y "$vio_dir/$vio_tag.psnr.log" -f "$vio_es" -i "$vio_outf" -- \
        -f rawvideo -pix_fmt nv12 -s "${vio_w}x${vio_h}" -i "$vio_in")
    vio_cmp=$(video_psnr_frames "$vio_dir/$vio_tag.psnr.log")
    if [ "${vio_cmp:-0}" -ne "$vio_got" ]; then
        log_fail "[$vio_tag] verify: PSNR compared ${vio_cmp:-0} of $vio_got frames"
        return 1
    fi
    if ! video_psnr_ok "$vio_psnr" "$VIDEO_MIN_PSNR"; then
        log_fail "[$vio_tag] verify: luma PSNR ${vio_psnr:-unknown} dB below $VIDEO_MIN_PSNR dB"
        return 1
    fi
    log_info "[$vio_tag] verify: $vio_got frames, luma PSNR $vio_psnr dB (min $VIDEO_MIN_PSNR)"
    return 0
}

video_run_once() {
    cfg="$1"
    logf="$2"
    tmo="$3"
    suc="$4"
    lvl="$5"
    rc=0

    video_prepare_app || true

    : > "$logf"

    # Point the app's Outputpath at a file in the log dir so what it wrote can
    # be checked; the bundled configs leave it empty. The caller has checked
    # video_verify_cfg_supported.
    vro_outf=""
    if video_verify_active; then
        vro_base="${logf%.log}"
        if video_is_decode_cfg "$cfg"; then
            vro_outf="$vro_base.out.yuv"
        else
            vro_outf="$vro_base.out.bit"
        fi
        rm -f "$vro_outf"
        video_verify_stage_cfg "$cfg" "$vro_outf" "$vro_base.verify.json"
        cfg="$vro_base.verify.json"
    fi

    {
        iso_now="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo now)"
        printf 'BEGIN-RUN %s\n' "$iso_now"
        printf 'APP=%s\n' "$VIDEO_APP"
        printf 'CFG=%s\n' "$cfg"
        printf 'LOGLEVEL=%s TIMEOUT=%s\n' "$lvl" "${tmo:-none}"
        printf 'CMD=%s %s %s %s\n' "$VIDEO_APP" "--config" "$cfg" "--loglevel $lvl"
    } >>"$logf" 2>&1

    if video_have_run_with_timeout; then
        if run_with_timeout "$tmo" "$VIDEO_APP" --config "$cfg" --loglevel "$lvl" >>"$logf" 2>&1; then
            :
        else
            rc=$?
        fi
    else
        if "$VIDEO_APP" --config "$cfg" --loglevel "$lvl" >>"$logf" 2>&1; then
            :
        else
            rc=$?
        fi
    fi

    printf 'END-RUN rc=%s\n' "$rc" >>"$logf"

    if [ "$rc" -ne 0 ]; then
        if [ "$rc" -eq 124 ] 2>/dev/null; then
            log_fail "[run] timeout after ${tmo}s"
        elif video_have_run_with_timeout; then
            log_fail "[run] $VIDEO_APP exited rc=$rc"
        else
            log_fail "[run] $VIDEO_APP exited rc=$rc (no timeout enforced)"
        fi
        printf 'VALIDATION=FAIL reason=nonzero-exit\n' >>"$logf"
        return "$rc"
    fi

    if video_iris_output_has_failure "$logf"; then
        log_fail "[run] $VIDEO_APP reported an explicit ERROR or FAIL marker"
        printf 'VALIDATION=FAIL reason=explicit-failure-marker\n' >>"$logf"
        return 1
    fi

    if ! grep -Eq "$suc" "$logf"; then
        log_fail "[run] $VIDEO_APP did not report the required success marker"
        printf 'VALIDATION=FAIL reason=success-marker-missing\n' >>"$logf"
        return 1
    fi

    if [ -n "$vro_outf" ]; then
        if ! video_verify_iris_output "$cfg" "$vro_outf" "$(basename "${logf%.log}")"; then
            printf 'VALIDATION=FAIL reason=output-mismatch\n' >>"$logf"
            # shellcheck disable=SC2034  # read by the runner's retry guard
            VIDEO_OUTPUT_MISMATCH=1
            return 1
        fi
        # Decoded YUV is large; a mismatch keeps it as evidence.
        rm -f "$vro_outf"
    fi

    printf 'VALIDATION=PASS\n' >>"$logf"
    return 0
}

# -----------------------------------------------------------------------------
# Kodiak firmware swap + live reload (no reboot)
# -----------------------------------------------------------------------------
video_kodiak_install_fw() {
    # usage: video_kodiak_install_fw /path/to/vpuw20_1v.mbn
    src="$1"

    if [ -z "$src" ] || [ ! -f "$src" ]; then
        log_warn "Kodiak FW src missing: $src"
        return 1
    fi

    dst="$FW_PATH_KODIAK"
    tmp="${dst}.new.$$"

    mkdir -p "$(dirname "$dst")" 2>/dev/null || true

    if [ -f "$dst" ]; then
        mkdir -p "$FW_BACKUP_DIR" 2>/dev/null || true
        ts=$(date +%Y%m%d%H%M%S 2>/dev/null || printf '%s' "now")
        cp -f "$dst" "$FW_BACKUP_DIR/vpu20_p1_gen2.mbn.$ts.bak" 2>/dev/null || true
    fi

    if ! cp -f "$src" "$tmp" 2>/dev/null; then
        log_warn "FW copy to temp failed: $tmp"
        return 1
    fi

    chmod 0644 "$tmp" 2>/dev/null || true
    chown root:root "$tmp" 2>/dev/null || true

    if ! mv -f "$tmp" "$dst" 2>/dev/null; then
        log_warn "FW mv into place failed: $dst"
        rm -f "$tmp" 2>/dev/null || true
        return 1
    fi

    sync || true

    if command -v restorecon >/dev/null 2>&1; then
        restorecon "$dst" 2>/dev/null || true
    fi

    log_info "Kodiak FW installed at: $dst (from: $(basename "$src"))"
    return 0
}

video_kodiak_install_firmware() {
    src_dir="${VIDEO_FW_BACKUP_DIR:-/opt}"
    dest="/lib/firmware/qcom/vpu/vpu20_p1_gen2.mbn"

    if [ ! -d "$src_dir" ]; then
        log_warn "Backup dir not found: $src_dir"
        return 0
    fi

    mkdir -p "$(dirname "$dest")" 2>/dev/null || true

    candidates=""
    for g in \
        "$src_dir"/vpu20_p1_gen2_*.mbn \
        "$src_dir"/vpu20_p1_gen2.mbn.* \
        "$src_dir"/vpu20_p1_gen2*.mbn.bak \
        "$src_dir"/vpu20_p1_gen2*.bak \
        "$src_dir"/vpu20_p1_gen2*.mbn.* \
    ; do
        for f in $g; do
            if [ -f "$f" ]; then
                candidates="$candidates
$f"
            fi
        done
    done

    if [ -z "$candidates" ]; then
        log_warn "No backup firmware found under $src_dir (tried patterns: vpu20_p1_gen2_*.mbn, vpu20_p1_gen2.mbn.*, *.mbn.bak, *.bak)"
        return 0
    fi

    newest=""
    for f in $candidates; do
        [ -f "$f" ] || continue
        if [ -z "$newest" ] || [ -n "$(find "$f" -prune -newer "$newest" -print -quit 2>/dev/null)" ]; then
            newest="$f"
        fi
    done

    if [ -z "$newest" ]; then
        newest="$(printf '%s\n' "$candidates" | head -n1)"
    fi

    log_info "Using backup firmware: $newest → $dest"

    if cp -f "$newest" "$dest" 2>/dev/null; then
        chmod 0644 "$dest" 2>/dev/null || true
        log_pass "Installed Kodiak upstream firmware to $dest"
        return 0
    fi

    log_warn "cp failed; trying install -D"

    if install -m 0644 -D "$newest" "$dest" 2>/dev/null; then
        log_pass "Installed Kodiak upstream firmware to $dest"
        return 0
    fi

    log_error "Failed to install firmware from $newest to $dest"
    return 1
}

# remoteproc reload must reference the *destination* basename
video_kodiak_fw_basename() {
    printf '%s\n' "vpu20_p1_gen2.mbn"
}

video_kodiak_try_remoteproc_reload() {
    bn="$(video_kodiak_fw_basename)"
    did=0

    for rp in /sys/class/remoteproc/remoteproc*; do
        [ -d "$rp" ] || continue
        name="$(tr '[:upper:]' '[:lower:]' < "$rp/name" 2>/dev/null)"
        case "$name" in
            *vpu*|*video*|*iris*)
                log_info "remoteproc: $rp (name=$name)"
                if [ -r "$rp/state" ]; then
                    log_info "remoteproc state (pre): $(cat "$rp/state" 2>/dev/null)"
                fi
                if [ -w "$rp/state" ]; then
                    echo stop > "$rp/state" 2>/dev/null || true
                fi
                if [ -w "$rp/firmware" ]; then
                    printf '%s' "$bn" > "$rp/firmware" 2>/dev/null || true
                fi
                if [ -w "$rp/state" ]; then
                    echo start > "$rp/state" 2>/dev/null || true
                fi
                video_usleep 1
                if [ -r "$rp/state" ]; then
                    log_info "remoteproc state (post): $(cat "$rp/state" 2>/dev/null)"
                fi
                did=1
                ;;
        esac
    done

    if [ $did -eq 1 ]; then
        log_info "remoteproc reload attempted with $bn"
        return 0
    fi

    return 1
}

video_kodiak_try_module_reload() {
    rc=1

    if video_has_module_loaded "$IRIS_VPU_MOD"; then
        log_info "module reload: rmmod $IRIS_VPU_MOD"
        "$MODPROBE" -r "$IRIS_VPU_MOD" 2>/dev/null || true
        video_usleep 1
    fi

    log_info "module reload: modprobe $IRIS_VPU_MOD"

    if "$MODPROBE" "$IRIS_VPU_MOD" 2>/dev/null; then
        rc=0
    else
        ko=$("$MODPROBE" -n -v "$IRIS_VPU_MOD" 2>/dev/null | awk '/(^| )insmod( |$)/ {print $2; exit}')
        if [ -n "$ko" ] && [ -f "$ko" ]; then
            log_info "module reload: insmod $ko"
            if insmod "$ko" 2>/dev/null; then
                rc=0
            else
                rc=1
            fi
        fi
    fi

    if [ $rc -eq 0 ]; then
        log_info "iris_vpu module reloaded"
    fi

    return $rc
}

video_kodiak_try_unbind_bind() {
    did=0

    for drv in /sys/bus/platform/drivers/*; do
        [ -d "$drv" ] || continue
        case "$(basename "$drv")" in
            *iris*|*vpu*|*video*)
                for dev in "$drv"/*; do
                    [ -L "$dev" ] || continue
                    dn="$(basename "$dev")"
                    log_info "platform: unbind $dn from $(basename "$drv")"
                    if [ -w "$drv/unbind" ]; then
                        echo "$dn" > "$drv/unbind" 2>/dev/null || true
                    fi
                    video_usleep 1
                    log_info "platform: bind $dn to $(basename "$drv")"
                    if [ -w "$drv/bind" ]; then
                        echo "$dn" > "$drv/bind" 2>/dev/null || true
                    fi
                    did=1
                done
                ;;
        esac
    done

    if [ $did -eq 1 ]; then
        log_info "platform unbind/bind attempted"
        return 0
    fi

    return 1
}

video_kodiak_swap_and_reload() {
    # usage: video_kodiak_swap_and_reload /path/to/newfw.mbn
    newsrc="$1"

    if [ -z "$newsrc" ] || [ ! -f "$newsrc" ]; then
        log_warn "No FW source to install (VIDEO_FW_DS unset or missing)"
        return 1
    fi

    video_kodiak_install_fw "$newsrc" || return 1

    if video_kodiak_try_remoteproc_reload; then
        video_clean_and_refresh_v4l
        return 0
    fi

    if video_kodiak_try_module_reload; then
        video_clean_and_refresh_v4l
        return 0
    fi

    if video_kodiak_try_unbind_bind; then
        video_clean_and_refresh_v4l
        return 0
    fi

    log_warn "FW reload attempts did not confirm success (remoteproc/module/unbind)."
    return 1
}

if ! command -v video_try_modprobe_then_insmod >/dev/null 2>&1; then
video_try_modprobe_then_insmod() {
    m="$1"

    if "$MODPROBE" "$m" 2>/dev/null; then
        return 0
    fi

    p="$("$MODPROBE" -n -v "$m" 2>/dev/null | awk '/(^| )insmod( |$)/ {print $2; exit}')"
    if [ -n "$p" ] && [ -f "$p" ]; then
        if insmod "$p" 2>/dev/null; then
            return 0
        fi
    fi

    return 1
}
fi

# --- Persistent blacklist storage (if not already defined) ---
: "${BLACKLIST_DIR:=/etc/modprobe.d}"
: "${BLACKLIST_FILE:=$BLACKLIST_DIR/blacklist.conf}"

video_is_blacklisted() {
    tok="$1"
    if [ ! -f "$BLACKLIST_FILE" ]; then
        return 1
    fi
    grep -q "^blacklist[[:space:]]\+$tok$" "$BLACKLIST_FILE" 2>/dev/null
}

video_ensure_blacklist() {
    tok="$1"
    mkdir -p "$BLACKLIST_DIR" 2>/dev/null || true
    if ! video_is_blacklisted "$tok"; then
        printf 'blacklist %s\n' "$tok" >>"$BLACKLIST_FILE"
        log_info "Added persistent blacklist for: $tok"
    fi
}

video_remove_blacklist() {
    tok="$1"
    if [ ! -f "$BLACKLIST_FILE" ]; then
        return 0
    fi
    tmp="$BLACKLIST_FILE.tmp.$$"
    sed "/^[[:space:]]*blacklist[[:space:]]\+${tok}[[:space:]]*$/d" \
        "$BLACKLIST_FILE" >"$tmp" 2>/dev/null && mv "$tmp" "$BLACKLIST_FILE"
    log_info "Removed persistent blacklist for: $tok"
}

# -----------------------------------------------------------------------------
# Blacklist desired stack (persistent, cross-boot)
# -----------------------------------------------------------------------------
video_apply_blacklist_for_stack() {
    plat="$1"
    stack="$2"

    case "$plat" in
        lemans|monaco)
            if [ "$stack" = "downstream" ]; then
                video_ensure_blacklist "qcom-iris"
                video_ensure_blacklist "qcom_iris"
                video_remove_blacklist "iris-vpu"
                video_remove_blacklist "iris_vpu"
            else
                video_remove_blacklist "qcom-iris"
                video_remove_blacklist "qcom_iris"
                video_remove_blacklist "iris-vpu"
                video_remove_blacklist "iris_vpu"
            fi
            ;;
        kodiak)
            if [ "$stack" = "downstream" ]; then
                video_ensure_blacklist "venus-core"
                video_ensure_blacklist "venus_core"
                video_ensure_blacklist "venus-dec"
                video_ensure_blacklist "venus_dec"
                video_ensure_blacklist "venus-enc"
                video_ensure_blacklist "venus_enc"
                video_remove_blacklist "iris-vpu"
                video_remove_blacklist "iris_vpu"
            else
                video_remove_blacklist "venus-core"
                video_remove_blacklist "venus_core"
                video_remove_blacklist "venus-dec"
                video_remove_blacklist "venus_dec"
                video_remove_blacklist "venus-enc"
                video_remove_blacklist "venus_enc"
                video_remove_blacklist "iris-vpu"
                video_remove_blacklist "iris_vpu"
            fi
            ;;
        shikra)
            # Shikra is upstream-only; no blacklisting is needed for any stack request.
            ;;
        *)
            return 1
            ;;
    esac

    depmod -a 2>/dev/null || true
    if command -v udevadm >/dev/null 2>&1; then
        udevadm control --reload-rules 2>/dev/null || true
        udevadm settle 2>/dev/null || true
    fi
    video_usleep "${MOD_SETTLE_SLEEP}"

    return 0
}

# -----------------------------------------------------------------------------
# AUTO preference helper using persistent blacklists
# -----------------------------------------------------------------------------
video_auto_preference_from_blacklist() {
    plat="$1"

    case "$plat" in
        lemans|monaco)
            if video_is_blacklisted "qcom-iris" || video_is_blacklisted "qcom_iris"; then
                printf '%s\n' "downstream"
                return 0
            fi
            ;;
        kodiak)
            if video_is_blacklisted "venus-core" || video_is_blacklisted "venus_core" \
               || video_is_blacklisted "venus-dec" || video_is_blacklisted "venus_dec" \
               || video_is_blacklisted "venus-enc" || video_is_blacklisted "venus_enc"; then
                printf '%s\n' "downstream"
                return 0
            fi
            ;;
        shikra)
            # Shikra is upstream-only; always prefer upstream regardless of blacklist state.
            printf '%s\n' "upstream"
            return 0
            ;;
    esac

    printf '%s\n' "unknown"
    return 0
}

# -----------------------------------------------------------------------------
# Per-target policy overrides
# -----------------------------------------------------------------------------
# Policy table: platform|mode|codec|control|value
#
# Adding a new SoC requires one new row in video_policy_lookup(); no run.sh
# changes are needed. The generic staging helper (video_stage_control_override)
# applies each row's control/value rewrite to a staged copy of the config,
# structurally validating that exactly one control object was changed.
#
# Public functions:
#   video_target_matches <substr>                              -> 0/1
#   video_policy_lookup <platform> <mode> <codec>             -> control|value lines
#   video_stage_control_override <cfg> <ctrl> <val> <outdir>  -> staged path or empty
# -----------------------------------------------------------------------------

# -----------------------------------------------------------------------------
# video_target_matches <substr>
#
# Case-insensitive substring match against the runtime board identity.
# Delegates to platform_identity_matches() from functestlib.sh when available
# (the shared contract consumed by both audio and video). Falls back to an
# inline implementation using video_get_dt_identity() for environments where
# functestlib.sh is not sourced before lib_video.sh.
# -----------------------------------------------------------------------------
video_target_matches() {
    tok="$1"
    [ -z "$tok" ] && return 1

    if command -v platform_identity_matches >/dev/null 2>&1; then
        platform_identity_matches "$tok"
        return
    fi

    identity_l="$(video_get_dt_identity)"
    tok_l="$(printf '%s' "$tok" | tr '[:upper:]' '[:lower:]')"

    case "$identity_l" in
        *"$tok_l"*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# -----------------------------------------------------------------------------
# video_policy_lookup <platform> <mode> <codec>
#
# Prints zero or more "control|value" lines for the given platform/mode/codec
# combination. Adding a new SoC requires only a new row in the built-in table;
# no changes to run.sh are needed.
#
# Built-in policy table (platform|mode|codec|control|value):
#   shikra|encode|h264|Level|4.0
#   shikra|encode|hevc|Level|4.0
#
# Extend at runtime via VIDEO_POLICY_EXTRA (same pipe-separated format,
# one row per line).
# -----------------------------------------------------------------------------
video_policy_lookup() {
    vpl_plat="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    vpl_mode="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
    vpl_codec="$(printf '%s' "$3" | tr '[:upper:]' '[:lower:]')"

    {
        printf '%s\n' \
            "shikra|encode|h264|Level|4.0" \
            "shikra|encode|hevc|Level|4.0"
        if [ -n "${VIDEO_POLICY_EXTRA:-}" ]; then
            printf '%s\n' "$VIDEO_POLICY_EXTRA"
        fi
    } | while IFS='|' read -r p_plat p_mode p_codec p_ctrl p_val; do
        [ -z "$p_plat" ] && continue
        if [ "$p_plat" = "$vpl_plat" ] && \
           [ "$p_mode" = "$vpl_mode" ] && \
           [ "$p_codec" = "$vpl_codec" ]; then
            printf '%s|%s\n' "$p_ctrl" "$p_val"
        fi
    done
}

# -----------------------------------------------------------------------------
# video_bound_device <video-node>
# Print the nearest driver-bound ancestor of a runtime video node.
video_bound_device() (
    node=${1##*/}
    device=$(readlink -f "/sys/class/video4linux/$node/device") || exit 1
    while [ "$device" != /sys/devices ] && [ "$device" != / ]; do
        [ -d "$device" ] || exit 1
        if [ -L "$device/driver" ]; then
            printf '%s\n' "$device"
            exit 0
        fi
        device=${device%/*}
    done
    exit 1
)

# video_device_nodes <resolved-device>
# Print registered video nodes belonging to this device or its descendants.
video_device_nodes() (
    for node in /sys/class/video4linux/video*; do
        [ -e "$node" ] || continue
        device=$(readlink -f "$node/device") || continue
        case "$device" in
            "$1"|"$1"/*)
                printf '/dev/%s\n' "${node##*/}"
                ;;
        esac
    done
)

# video_codec_device
# Print the one driver-bound device that owns the registered codec V4L2
# nodes, recognized by its bound driver or module from the driver set that
# video_runtime_stack_status classifies. Camera and other V4L2 nodes are
# ignored. Return 1 when no codec node, or more than one codec device, exists.
video_codec_device() (
    found=""
    for node in /sys/class/video4linux/video*; do
        [ -e "$node" ] || continue
        device=$(video_bound_device "$node") || continue
        driver=$(readlink -f "$device/driver") || continue
        owner=${driver##*/}
        if [ -L "$driver/module" ]; then
            module=$(readlink -f "$driver/module") && owner=${module##*/}
        fi
        case "$owner" in
            qcom_iris|qcom-iris|venus_core|venus_dec|venus_enc|qcom-venus|venus-dec|venus-enc|iris_vpu|iris-vpu|msm_vidc)
                ;;
            *)
                continue
                ;;
        esac
        printf '%s\n' "[VIDEO-CODEC] node=/dev/${node##*/} device=$device driver=${driver##*/} owner=$owner" >&2
        if [ -n "$found" ] && [ "$found" != "$device" ]; then
            printf '%s\n' "[VIDEO-CODEC] Codec nodes belong to $found and $device, cannot select one" >&2
            exit 1
        fi
        found=$device
    done
    [ -n "$found" ] || exit 1
    printf '%s\n' "$found"
)

# video_prepare_stream_dir <directory-or-archive> <extract-directory>
# Resolve reference clips for a decode verifier. A directory is used in place.
# A tar archive, such as the video_clips_iris.tar.gz that LAVA jobs inject
# under /home/testkit-media, is extracted into <extract-directory>.
# Output: the absolute clip directory on stdout, diagnostics on stderr.
# Returns 0 when ready, 1 when the source is unusable or extraction failed.
video_prepare_stream_dir() (
    vpsd_source=$1
    vpsd_dest=$2
    if [ -d "$vpsd_source" ]; then
        cd "$vpsd_source" && pwd -P
        exit $?
    fi
    if [ ! -f "$vpsd_source" ] || [ ! -r "$vpsd_source" ]; then
        log_error "Reference clips $vpsd_source are not a readable directory or archive" >&2
        exit 1
    fi
    case "$vpsd_source" in
        *.tar|*.tar.gz|*.tgz|*.tar.xz|*.txz|*.tar.bz2|*.tbz2)
            ;;
        *)
            log_error "Reference clips $vpsd_source are not a supported tar archive" >&2
            exit 1
            ;;
    esac
    video_ensure_archive_extractor "$vpsd_source" >&2 || exit 1
    mkdir -p "$vpsd_dest" || exit 1
    if ! tar -xf "$vpsd_source" -C "$vpsd_dest" >&2; then
        log_error "Cannot extract reference clips $vpsd_source into $vpsd_dest" >&2
        exit 1
    fi
    cd "$vpsd_dest" && pwd -P
)

# video_iris_decode_output <config> <clips-directory> <output-file> <log-file> <timeout-seconds>
# Run one iris_v4l2_test decode case through video_run_once, with VIDEO_APP
# already resolved, the relative InputPath of <config> resolved in
# <clips-directory> and its Outputpath pointed at <output-file>, so that the
# decoded frames can be compared across a lifecycle operation. A staged copy
# of the config is kept next to <output-file>. Returns 0 when the app passed
# and wrote a nonempty output, 1 otherwise, with the app output in <log-file>.
video_iris_decode_output() (
    vido_staged="${3%.*}.json"
    video_verify_stage_cfg "$1" "$3" "$vido_staged" || exit 1
    rm -f "$3"
    cd "$2" || exit 1
    # The FFmpeg reference check is not used, the caller compares outputs.
    VIDEO_VERIFY=off
    video_run_once "$vido_staged" "$4" "$5" "${SUCCESS_RE:-SUCCESS}" "${LOGLEVEL:-15}" || exit 1
    [ -s "$3" ]
)

# video_rebind_driver <device> <driver-directory> <timeout-seconds> <log-file>
# Bind <device> to its original <driver-directory> unless it is already bound
# there, never switching drivers. The sysfs write is bounded by
# run_with_bounded_timeout, call it directly. Returns 0 when bound to that
# driver, 1 otherwise.
video_rebind_driver() {
    [ -d "$1" ] || return 1
    if [ ! -L "$1/driver" ]; then
        # shellcheck disable=SC2016 # Positional arguments belong to the bounded child.
        run_with_bounded_timeout "$3" sh -c 'printf "%s\n" "$1" >"$2/bind"' \
            sh "${1##*/}" "$2" >"$4" 2>&1 </dev/null || return 1
    fi
    [ "$(readlink -f "$1/driver" 2>/dev/null)" = "$2" ]
}

# -----------------------------------------------------------------------------
# video_stage_control_override <cfg_json_path> <control> <value> <output_dir>
#
# Rewrites the StaticControls entry with "Id": "<control>" to
# "Value": "<value>" in a staged copy of the config. The awk rewrite:
#   - Tracks the enclosing control object so only the Value belonging to the
#     matched Id is changed (not Value fields in Profile/BitRate/etc. objects).
#   - Handles both compact single-line and pretty-printed multi-line layouts.
#   - Verifies that exactly one control was changed; exits non-zero if the
#     config is malformed (ambiguous Id/Value pairing) or if more than one
#     match is found.
#
# Prints the staged file path on stdout when a change was made.
# Prints nothing and returns 0 when the file has no matching control (no-op).
# Returns 1 on structural error (malformed/ambiguous config).
# -----------------------------------------------------------------------------
video_stage_control_override() {
    vsc_cfg="$1"
    vsc_ctrl="$2"
    vsc_val="$3"
    vsc_out_dir="$4"

    [ -z "$vsc_cfg" ] && return 0
    [ -f "$vsc_cfg" ] || return 0
    [ -z "$vsc_ctrl" ] && return 1
    [ -z "$vsc_val" ] && return 1

    # Quick check: does this file have the target control at all?
    # When a policy row was matched, the control is required — return a distinct
    # code (2) so the caller can fail preparation rather than silently running
    # the original config with the platform-default (potentially unsupported) value.
    if ! grep -q "\"Id\"[[:space:]]*:[[:space:]]*\"${vsc_ctrl}\"" "$vsc_cfg" 2>/dev/null; then
        return 2
    fi

    mkdir -p "$vsc_out_dir" 2>/dev/null || true
    vsc_base="$(basename "$vsc_cfg" .json)"
    vsc_tmp="${vsc_out_dir}/${vsc_base}.staged-${vsc_ctrl}.$$.json"

    # The awk program:
    #   - Buffers each complete control object within the StaticControls array
    #     (from { to the matching }) before processing, so that both
    #     Id-before-Value and Value-before-Id key orderings are handled
    #     correctly in both compact single-line and pretty-printed multi-line
    #     layouts.
    #   - Uses object-boundary scanning to replace the Value only within the
    #     specific object that contains the matched Id, preventing adjacent
    #     objects from being modified.
    #   - Counts Id occurrences via gsub to detect and reject duplicate matches,
    #     including multiple matching objects on one line.
    #   - Explicitly rejects non-string Value fields (e.g. "Value": 1) with
    #     exit code 3 — a string override cannot be applied to a non-string.
    #
    # Exit codes:
    #   0 = exactly one string Value rewritten
    #   1 = Id found, string Value found, already at desired setting (no-op)
    #   2 = structural error (duplicate Id, missing Value, duplicate Value)
    #   3 = non-string Value field — string override not applicable
    awk -v ctrl="$vsc_ctrl" -v newval="$vsc_val" '
    BEGIN {
        in_static = 0
        static_depth = 0
        obj_buf = ""; obj_depth = 0
        changes = 0; found_id = 0; found_val = 0; non_string = 0
    }

    # Process a complete object buffer: count Id occurrences, apply the
    # object-boundary scanner, and return the (possibly modified) buffer.
    # Sets the global found_id, found_val, changes, non_string as side effects.
    function process_obj_buf(    id_count_buf, id_count, placeholder, id_pat, \
                                  temp, ph_pos, before_ph, after_ph, \
                                  obj_open_pos, obj_close_pos, depth, i, c, \
                                  obj_before, obj_content, obj_after, orig_obj) {
        id_count_buf = obj_buf
        id_count = gsub("\"Id\"[[:space:]]*:[[:space:]]*\"" ctrl "\"", \
                        "___ID___", id_count_buf)
        found_id += id_count
        if (id_count != 1) return
        placeholder = "___IDMATCH___"
        id_pat = "\"Id\"[[:space:]]*:[[:space:]]*\"" ctrl "\""
        temp = obj_buf
        sub(id_pat, placeholder, temp)
        ph_pos = index(temp, placeholder)
        if (ph_pos == 0) return
        before_ph = substr(temp, 1, ph_pos - 1)
        after_ph  = substr(temp, ph_pos + length(placeholder))
        obj_open_pos = 0; depth = 0
        for (i = length(before_ph); i >= 1; i--) {
            c = substr(before_ph, i, 1)
            if (c == "}") depth++
            else if (c == "{") {
                if (depth == 0) { obj_open_pos = i; break }
                depth--
            }
        }
        obj_close_pos = 0; depth = 0
        for (i = 1; i <= length(after_ph); i++) {
            c = substr(after_ph, i, 1)
            if (c == "{") depth++
            else if (c == "}") {
                if (depth == 0) { obj_close_pos = i; break }
                depth--
            }
        }
        if (obj_open_pos == 0 || obj_close_pos == 0) { non_string = 1; return }
        obj_before  = substr(before_ph, 1, obj_open_pos - 1)
        obj_content = substr(before_ph, obj_open_pos) placeholder \
                      substr(after_ph, 1, obj_close_pos)
        obj_after   = substr(after_ph, obj_close_pos + 1)
        # Reject objects with duplicate Value fields — the application
        # could read the unchanged second value after staging.
        val_count_buf = obj_content
        val_count = gsub(/"Value"[[:space:]]*:/, "___VAL___", val_count_buf)
        if (val_count > 1) { non_string = 1; return }
        if (obj_content ~ /"Value"[[:space:]]*:[[:space:]]*"[^"]*"/) {
            orig_obj = obj_content
            sub(/"Value"[[:space:]]*:[[:space:]]*"[^"]*"/, \
                "\"Value\": \"" newval "\"", obj_content)
            if (obj_content != orig_obj) changes++
            found_val++
            sub(placeholder, "\"Id\": \"" ctrl "\"", obj_content)
            obj_buf = obj_before obj_content obj_after
        } else if (obj_content ~ /"Value"[[:space:]]*:/) {
            found_val++; non_string = 1
        } else {
            sub(placeholder, "\"Id\": \"" ctrl "\"", temp)
            obj_buf = temp
        }
    }

    {
        line = $0

        # Find StaticControls array start.
        if (!in_static && line ~ /"StaticControls"[[:space:]]*:/) {
            in_static = 1
            static_depth = 0
        }

        if (!in_static) {
            print line
            next
        }

        # We are inside the StaticControls section.
        # Scan the line character by character to track the StaticControls
        # array depth and find where it closes.  This correctly handles both
        # compact (single-line) and pretty-printed (multi-line) JSON, and
        # prevents content in sibling arrays (e.g. DynamicControls) from
        # being treated as StaticControls objects.
        #
        # Start the scan from the position of the "StaticControls" key on
        # this line so that arrays appearing before it (e.g. DynamicControls
        # when it precedes StaticControls in compact JSON) are not mistaken
        # for the StaticControls array.
        sc_in_str = 0; sc_esc = 0; sc_close_pos = 0; sc_open_pos = 0
        sc_n = split(line, sc_ch, "")
        sc_key_pos = index(line, "\"StaticControls\"")
        sc_scan_start = (sc_key_pos > 0) ? sc_key_pos : 1
        for (sc_i = sc_scan_start; sc_i <= sc_n; sc_i++) {
            sc_c = sc_ch[sc_i]
            if (sc_esc)  { sc_esc = 0; continue }
            if (sc_c == "\\") { sc_esc = 1; continue }
            if (sc_c == "\"") { sc_in_str = !sc_in_str; continue }
            if (!sc_in_str) {
                if (sc_c == "[") {
                    static_depth++
                    if (static_depth == 1 && sc_open_pos == 0) sc_open_pos = sc_i
                } else if (sc_c == "]") {
                    static_depth--
                    if (static_depth == 0) { sc_close_pos = sc_i; break }
                }
            }
        }

        if (sc_close_pos > 0) {
            # The StaticControls array closes on this line.
            if (sc_open_pos > 0) {
                # Compact JSON: the array opens and closes on the same line.
                # Extract only the StaticControls array content for processing
                # so that sibling arrays (e.g. DynamicControls) are ignored.
                static_arr  = substr(line, sc_open_pos, sc_close_pos - sc_open_pos + 1)
                line_prefix = substr(line, 1, sc_open_pos - 1)
                line_suffix = substr(line, sc_close_pos + 1)
                tmp_open  = static_arr; gsub(/[^{]/, "", tmp_open)
                tmp_close = static_arr; gsub(/[^}]/, "", tmp_close)
                if (length(tmp_open) > 0) {
                    obj_buf   = static_arr
                    obj_depth = length(tmp_open) - length(tmp_close)
                    if (obj_depth == 0) {
                        process_obj_buf()
                        print line_prefix obj_buf line_suffix
                        obj_buf = ""
                    } else {
                        # Malformed: braces unbalanced within StaticControls
                        non_string = 1
                        print line
                    }
                } else {
                    # Empty StaticControls array
                    print line
                }
            } else {
                # Pretty-printed JSON: the ] closes the array on this line.
                # The current line may contain the tail of a buffered object
                # (e.g. "Value":"MAIN"}]) -- append everything before the ]
                # to obj_buf before processing, then preserve the ] and any
                # trailing content so the output remains valid JSON.
                line_before_close = substr(line, 1, sc_close_pos - 1)
                line_after_close  = substr(line, sc_close_pos)
                if (obj_buf != "" || line_before_close ~ /[^[:space:]]/) {
                    if (obj_buf == "") {
                        obj_buf = line_before_close
                    } else if (line_before_close ~ /[^[:space:]]/) {
                        obj_buf = obj_buf "\n" line_before_close
                    }
                    tmp_open  = line_before_close; gsub(/[^{]/, "", tmp_open)
                    tmp_close = line_before_close; gsub(/[^}]/, "", tmp_close)
                    obj_depth += length(tmp_open) - length(tmp_close)
                    if (obj_depth == 0) {
                        process_obj_buf()
                        print obj_buf line_after_close
                        obj_buf = ""
                    } else {
                        # Object not complete at array boundary -- malformed
                        non_string = 1
                        print obj_buf line_after_close
                        obj_buf = ""
                    }
                } else {
                    # ] is on its own line with no preceding object content
                    print line
                }
            }
            in_static = 0; static_depth = 0; obj_buf = ""; obj_depth = 0
            next
        }

        # StaticControls array does not close on this line.
        # Buffer objects within the array using brace-depth tracking.
        # When the array opening [ is on this line (sc_open_pos > 0),
        # count only braces that appear after it so the root { before
        # "StaticControls" is not mistaken for the start of a control
        # object (e.g. {"StaticControls": [\n  {"Id":"Level",...}\n]}).
        if (sc_open_pos > 0) {
            brace_src = substr(line, sc_open_pos + 1)
        } else {
            brace_src = line
        }
        tmp_open  = brace_src; gsub(/[^{]/, "", tmp_open)
        tmp_close = brace_src; gsub(/[^}]/, "", tmp_close)
        line_opens  = length(tmp_open)
        line_closes = length(tmp_close)

        if (obj_depth == 0 && line_opens == 0) {
            # Line outside any object (array brackets, commas, etc.)
            print line
            next
        }

        if (sc_open_pos > 0) {
            # The array opens on this line. Print the prefix (everything
            # up to and including the [) as-is, then buffer only the
            # content after the [ so that preceding arrays (e.g.
            # DynamicControls) are not included in the object buffer.
            print substr(line, 1, sc_open_pos)
            line_tail = substr(line, sc_open_pos + 1)
            if (obj_buf == "") { obj_buf = line_tail } else { obj_buf = obj_buf "\n" line_tail }
        } else {
            if (obj_buf == "") { obj_buf = line } else { obj_buf = obj_buf "\n" line }
        }
        obj_depth += line_opens - line_closes

        if (obj_depth > 0) { next }   # Object not yet complete

        process_obj_buf()
        print obj_buf
        obj_buf = ""
        next
    }
    END {
        if (non_string) exit 3
        if (found_id > 1) exit 2
        if (found_id > 0 && found_val == 0) exit 2
        if (found_val > 1) exit 2
        # Control not found in StaticControls (may exist in another array).
        if (found_id == 0) exit 2
        if (changes == 0) exit 1
        if (changes > 1) exit 2
        exit 0
    }
    ' "$vsc_cfg" > "$vsc_tmp"
    vsc_awk_rc=$?

    if [ "$vsc_awk_rc" -eq 1 ]; then
        # Value found but already at the desired setting — valid no-op.
        rm -f "$vsc_tmp" 2>/dev/null || true
        return 0
    fi

    if [ "$vsc_awk_rc" -eq 3 ]; then
        # Non-string Value field — string override cannot be applied.
        log_warn "video_stage_control_override: control '${vsc_ctrl}' has a non-string Value in ${vsc_cfg}; string override not applicable" >&2
        rm -f "$vsc_tmp" 2>/dev/null || true
        return 1
    fi

    if [ "$vsc_awk_rc" -ne 0 ]; then
        log_warn "video_stage_control_override: malformed or ambiguous config for control '${vsc_ctrl}' in ${vsc_cfg} (awk rc=${vsc_awk_rc})" >&2
        rm -f "$vsc_tmp" 2>/dev/null || true
        return 1
    fi

    if [ ! -s "$vsc_tmp" ]; then
        rm -f "$vsc_tmp" 2>/dev/null || true
        return 0
    fi

    if cmp -s "$vsc_cfg" "$vsc_tmp" 2>/dev/null; then
        # Value was already at the desired setting; no change needed.
        rm -f "$vsc_tmp" 2>/dev/null || true
        return 0
    fi

    # Verify the staged file contains exactly the requested value for the
    # control. This catches any edge case where the substitution succeeded
    # structurally but did not produce the expected output.
    if ! grep -q "\"Value\"[[:space:]]*:[[:space:]]*\"${vsc_val}\"" "$vsc_tmp" 2>/dev/null; then
        log_warn "video_stage_control_override: staged file does not contain expected value '${vsc_val}' for control '${vsc_ctrl}'" >&2
        rm -f "$vsc_tmp" 2>/dev/null || true
        return 1
    fi

    log_info "video_stage_control_override: ${vsc_ctrl}=${vsc_val} staged -> ${vsc_tmp} (source unchanged: ${vsc_cfg})" >&2
    printf '%s\n' "$vsc_tmp"
    return 0
}

# ---------- Video codec correctness helpers ----------
# video_quality_hardware_evidence <log-file> <codec-node-file>
# Require the actual FFmpeg-selected V4L2 node to match runtime codec inventory.
video_quality_hardware_evidence() {
    local node nodes found=0
    nodes=$(sed -n 's/.*Using device \(\/dev\/video[0-9][0-9]*\).*/\1/p' "$1" | sort -u)
    while IFS= read -r node; do
        [ -n "$node" ] || continue
        if grep -qxF "$node" "$2"; then
            found=1
        else
            return 1
        fi
    done <<EOF
$nodes
EOF
    [ "$found" = 1 ]
}

# video_yuv_summary_value <yuv_frame_compare log> <key>
# Prints the value of <key> (frames_ref, frames_test, compared, y_psnr_avg,
# y_psnr_min, worst_frame, identical, first_difference) from the summary line
# that yuv_frame_compare.py prints last. Returns 1 when the log has no
# summary line or the key is absent, so a truncated comparison is not judged.
video_yuv_summary_value() {
    awk -v key="$2" '
        $1 == "summary" { line = $0 }
        END {
            n = split(line, words, " ")
            for (i = 2; i <= n; i++) {
                if (index(words[i], key "=") == 1) {
                    print substr(words[i], length(key) + 2)
                    found = 1
                }
            }
            exit !found
        }
    ' "$1"
}

# video_codec_fourcc <h264|hevc|vp9>
# Prints the V4L2 compressed pixel format of the codec (H264, HEVC, VP90).
# Returns 1 for another codec.
video_codec_fourcc() {
    case "$1" in
        h264) printf 'H264\n' ;;
        hevc) printf 'HEVC\n' ;;
        vp9) printf 'VP90\n' ;;
        *) return 1 ;;
    esac
}

# video_quality_find_clip <clip-directory> <h264|hevc|vp9>
# Prints the first elementary-stream or container clip of the codec in the
# directory, by name: <codec>-* or an h264 (.h264, .264), hevc (.h265, .hevc,
# .265) or vp9 (.ivf, .webm) file, as in the video_clips_iris bundle.
# Hash, md5 and raw YUV files are ignored. Returns 1 when none exists.
video_quality_find_clip() {
    local candidate
    case "$2" in
        h264) set -- "$1" "$1/h264-"* "$1/"*.h264 "$1/"*.264 ;;
        hevc) set -- "$1" "$1/hevc-"* "$1/"*.h265 "$1/"*.hevc "$1/"*.265 ;;
        vp9) set -- "$1" "$1/vp9-"* "$1/"*.ivf "$1/"*.webm ;;
        *) return 1 ;;
    esac
    shift
    for candidate in "$@"; do
        case "$candidate" in
            *.md5|*.hashes|*.yuv|*.framemd5) continue ;;
        esac
        if [ -f "$candidate" ] && [ -s "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

# video_quality_codec_nodes <output-directory>
# Write the runtime V4L2 memory-to-memory nodes to codec-nodes.txt, their
# compressed input formats to decode-formats.log and their capture formats to
# encode-formats.log in <output-directory>, through bounded v4l2-ctl
# commands. VIDEO_SYSFS_CLASS and VIDEO_DEV_ROOT override /sys/class/video4linux
# and /dev. Returns 1 when no codec node is accessible.
video_quality_codec_nodes() {
    local node dev caps
    : >"$1/codec-nodes.txt" || return 1
    : >"$1/decode-formats.log"
    : >"$1/encode-formats.log"
    for node in "${VIDEO_SYSFS_CLASS:-/sys/class/video4linux}"/video*; do
        dev="${VIDEO_DEV_ROOT:-/dev}/${node##*/}"
        [ -c "$dev" ] || continue
        test_run_command "capabilities-${node##*/}" v4l2-ctl -d "$dev" --all || continue
        caps="$1/capabilities-${node##*/}.log"
        grep -Eq 'Video Memory-to-Memory' "$caps" || continue
        printf '%s\n' "$dev" >>"$1/codec-nodes.txt"
        if test_run_command "output-formats-${node##*/}" v4l2-ctl -d "$dev" --list-formats-out; then
            cat "$1/output-formats-${node##*/}.log" >>"$1/decode-formats.log"
        fi
        if test_run_command "capture-formats-${node##*/}" v4l2-ctl -d "$dev" --list-formats; then
            cat "$1/capture-formats-${node##*/}.log" >>"$1/encode-formats.log"
        fi
    done
    [ -s "$1/codec-nodes.txt" ]
}

# video_quality_codec_nodes_ready <output-directory> [wait-seconds]
# Run video_quality_codec_nodes, waiting up to [wait-seconds] (default 30, on
# the monotonic clock) for a codec node while the runtime device tree enables
# a Qualcomm iris or venus video codec, since its module and firmware load
# after boot. Writes the enabled nodes, their devices and drivers to
# video-dt.txt. Returns 0 with codec nodes, 2 when the device tree enables no
# iris or venus codec (the hardware is absent) and 1 when it enables one but
# no codec node appeared; then the reason is printed.
video_quality_codec_nodes_ready() {
    local root wait_s end node node_status dev drv nodes=""
    wait_s=${2:-30}
    : >"$1/video-dt.txt" || return 1
    if root=$(dt_runtime_root 2>/dev/null) &&
        dt_compatible_node_status "$root" '^qcom,[a-z0-9-]+-(iris|venus)$' >"$1/video-dt-all.txt"; then
        while IFS='|' read -r node node_status; do
            [ "$node_status" = okay ] || continue
            nodes="$nodes ${node##*/}"
            dev=$(find_device_for_dt_node "$node" 2>/dev/null | head -n 1)
            drv=none
            [ -z "$dev" ] || drv=$(platform_device_driver_name "$dev" 2>/dev/null) || drv=unbound
            printf '%s device=%s driver=%s\n' "${node##*/}" "${dev:-none}" "$drv" >>"$1/video-dt.txt"
        done <"$1/video-dt-all.txt"
    fi
    if [ -z "$nodes" ]; then
        video_quality_codec_nodes "$1" && return 0
        return 2
    fi
    end=$(( $(get_monotonic_seconds) + wait_s ))
    while :; do
        video_quality_codec_nodes "$1" && return 0
        [ "$(get_monotonic_seconds)" -lt "$end" ] || break
        sleep 2
    done
    printf 'the device tree enables the video codec%s, but no V4L2 memory-to-memory node appeared within %ss (%s; modules: %s)\n' \
        "$nodes" "$wait_s" "$(tr '\n' ';' <"$1/video-dt.txt" | sed 's/;$//')" \
        "$(awk '$1 ~ /(iris|venus|vidc)/ { printf "%s ", $1 }' /proc/modules 2>/dev/null | sed 's/ $//')"
    return 1
}

# video_quality_ffmpeg_usable <ffmpeg> <decode|encode> <codec-list>
# Probe an installed FFmpeg for the V4L2 memory-to-memory path of at least
# one codec of the comma-separated list, saving decoders.log, encoders.log,
# filters.log and ffmpeg-help.log under TEST_RUN_DIR. Encode also needs the
# psnr and testsrc2 filters. Prints the reason and returns 1 when FFmpeg
# cannot validate the operation, so the caller can use another backend.
video_quality_ffmpeg_usable() {
    local codec kind=decoders found=""
    if ! command -v "$1" >/dev/null 2>&1; then
        printf '%s is not installed\n' "$1"
        return 1
    fi
    [ "$2" = encode ] && kind=encoders
    # Probe logs go to stderr, stdout carries only the reason.
    if ! test_run_command "$kind" "$1" -hide_banner "-$kind" >&2 ||
        ! test_run_command filters "$1" -hide_banner -filters >&2 ||
        ! test_run_command ffmpeg-help "$1" -hide_banner -h full >&2; then
        printf '%s could not list its %s and filters\n' "$1" "$kind"
        return 1
    fi
    for codec in $(printf '%s\n' "$3" | tr ',' ' '); do
        if grep -Eq "[[:space:]]${codec}_v4l2m2m[[:space:]]" "$TEST_RUN_DIR/$kind.log"; then
            found="${found:+$found,}$codec"
        fi
    done
    if [ -z "$found" ]; then
        printf '%s has no *_v4l2m2m %s for %s\n' "$1" "${kind%s}" "$3"
        return 1
    fi
    if [ "$2" = encode ] && { ! grep -Eq '[[:space:]]psnr[[:space:]]' "$TEST_RUN_DIR/filters.log" ||
        ! grep -Eq '[[:space:]]testsrc2[[:space:]]' "$TEST_RUN_DIR/filters.log"; }; then
        printf '%s lacks the psnr or testsrc2 filter\n' "$1"
        return 1
    fi
    printf '%s has v4l2m2m %s for %s\n' "$1" "${kind%s}" "$found"
}

# video_ffmpeg_fps_args <ffmpeg-help-log>
# Prints the FFmpeg option and value that keep every decoded frame, "-fps_mode
# passthrough" on current FFmpeg and "-vsync 0" on older releases.
video_ffmpeg_fps_args() {
    if grep -q -- '-fps_mode' "$1" 2>/dev/null; then
        printf '%s\n' '-fps_mode passthrough'
    else
        printf '%s\n' '-vsync 0'
    fi
}

# video_quality_backend <auto|ffmpeg|gstreamer> <ffmpeg> <decode|encode> <codec-list>
# Prints "<backend> <reason>". In auto mode FFmpeg is chosen only when
# video_quality_ffmpeg_usable accepts it, otherwise GStreamer, so an FFmpeg
# without the v4l2m2m codecs or the quality filters does not skip every case.
video_quality_backend() {
    local reason
    case "$1" in
        ffmpeg) printf 'ffmpeg requested\n' ;;
        gstreamer) printf 'gstreamer requested\n' ;;
        *)
            if reason=$(video_quality_ffmpeg_usable "$2" "$3" "$4"); then
                printf 'ffmpeg %s\n' "$reason"
            else
                printf 'gstreamer %s\n' "$reason"
            fi
            ;;
    esac
}

# ---------- Video codec quality round helpers ----------
# video_kernel_error_regex
# Prints the extended regex of the video firmware error lines:
# - qcom-iris and qcom-venus (dev_err "<driver> <device>: ..."): sys error,
#   watchdog interrupt, cpu watchdog error, SFR message, session error;
# - downstream msm_vidc ("msm_vidc: err : <id>: <tag>: <function>: ..."):
#   received watchdog interrupt, CPU WD error received, system error
#   received, force deinit core. Its "SFR Message from FW" line is left out,
#   because msm_vidc prints it for "Init SFR msg, NOT an error" too.
# They are plain error lines, not fault blocks, so pass the regex as the
# error expression of test_kernel_window_check: a firmware failure the driver
# recovers from is still judged.
video_kernel_error_regex() {
    printf '%s\n' 'qcom-(iris|venus)[^ ]* [^ ]+: (sys error|received watchdog interrupt|cpu watchdog error received|SFR message from FW|session error received)|msm_vidc: err : [0-9a-f]+: [^:]+: [A-Za-z0-9_]+(\(\))?: (received watchdog interrupt|CPU WD error received|system error received|force deinit core)'
}

# video_kernel_smmu_note <kernel-log>
# Log every "Unhandled context fault" of <kernel-log> as a warning. An SMMU
# context fault is printed against the SMMU device, so it cannot be
# attributed to the video SID here, but it stays visible. Always returns 0.
video_kernel_smmu_note() {
    grep -F 'Unhandled context fault' "$1" >"$1.smmu" 2>/dev/null || return 0
    log_warn "SMMU context faults in the window are not attributed to a master, artifact=$1.smmu"
    log_file_with_label_escaped SMMU-FAULT "$1.smmu" 10
    return 0
}

# video_ffmpeg_psnr_luma <log>
# Prints the luma (y:) PSNR of the last FFmpeg psnr filter summary in <log>,
# not the weighted Y/U/V average. Returns 1 when the log has no summary.
video_ffmpeg_psnr_luma() {
    vfpl_y=$(sed -n 's/.*PSNR y:\([^ ]*\) .*/\1/p' "$1" 2>/dev/null | tail -n 1)
    [ -n "$vfpl_y" ] || return 1
    printf '%s\n' "$vfpl_y"
}

# video_yuv_md5_compare <label> <width> <height> <reference> <test> [expected-frames] [ref-format] [test-format]
# Compare two decodes frame by frame with the bundled yuv_frame_compare.py
# md5 mode as the bounded command <label>. Each side is tightly packed I420
# (the default), NV12 (repacked losslessly to I420 before hashing) or "list",
# a file of one md5 per line such as a pinned manifest reference or an FFmpeg
# yuv420p framemd5 column. <width> and <height> may be "-" when both sides
# are lists. Read the result with video_yuv_summary_value, or the failure
# evidence with video_yuv_md5_mismatch, from TEST_RUN_DIR/<label>.log.
# Returns 0 when both have the same nonzero frame count, equal to
# <expected-frames> when given, and every frame is identical, 1 otherwise.
video_yuv_md5_compare() {
    if [ "$2" = - ]; then
        test_run_command "$1" python3 "$TOOLS/yuv_frame_compare.py" md5 \
            --ref-format "${7:-i420}" --test-format "${8:-i420}" "$4" "$5" || true
    else
        test_run_command "$1" python3 "$TOOLS/yuv_frame_compare.py" md5 --width "$2" --height "$3" \
            --ref-format "${7:-i420}" --test-format "${8:-i420}" "$4" "$5" || true
    fi
    vymc_ref=$(video_yuv_summary_value "$TEST_RUN_DIR/$1.log" frames_ref) || return 1
    vymc_test=$(video_yuv_summary_value "$TEST_RUN_DIR/$1.log" frames_test) || return 1
    vymc_same=$(video_yuv_summary_value "$TEST_RUN_DIR/$1.log" identical) || return 1
    is_decimal_in_range "$vymc_ref" 1 100000000 || return 1
    [ "$vymc_ref" = "$vymc_test" ] && [ "$vymc_same" = "$vymc_ref" ] || return 1
    [ -z "${6:-}" ] || [ "$vymc_ref" = "$6" ]
}

# video_yuv_md5_mismatch <label>
# One line of evidence for a failed video_yuv_md5_compare <label>: the frame
# counts, the first differing frame (or the first frame only one side has)
# and both md5s, or the comparator's own error when it could not compare.
video_yuv_md5_mismatch() {
    vymm_log="$TEST_RUN_DIR/$1.log"
    vymm_err=$(grep -m 1 '^yuv_frame_compare' "$vymm_log" 2>/dev/null || true)
    if [ -n "$vymm_err" ]; then
        printf '%s\n' "$vymm_err"
        return 0
    fi
    printf 'decoded_frames=%s reference_frames=%s identical=%s first_difference=frame %s reference_md5=%s decoded_md5=%s\n' \
        "$(video_yuv_summary_value "$vymm_log" frames_test || echo unknown)" \
        "$(video_yuv_summary_value "$vymm_log" frames_ref || echo unknown)" \
        "$(video_yuv_summary_value "$vymm_log" identical || echo unknown)" \
        "$(video_yuv_summary_value "$vymm_log" first_difference || echo unknown)" \
        "$(video_yuv_summary_value "$vymm_log" first_ref || echo unknown)" \
        "$(video_yuv_summary_value "$vymm_log" first_test || echo unknown)"
}

# video_reference_manifest_pack <manifest> <streams>
# Check the clip pack against the "pack <name> <sha256>" line of a decode
# reference manifest. Prints "<name> <pinned sha256> <actual sha256>".
# Returns 0 when <streams> is a file with the pinned sha256, 1 when its
# sha256 differs or cannot be read, 2 when the manifest pins no pack or
# <streams> is a directory, so there is no archive to check.
video_reference_manifest_pack() {
    vrmp_pin=$(awk '$1 == "pack" && NF == 3 { print $2, $3; exit }' "$1" 2>/dev/null || true)
    if [ -z "$vrmp_pin" ] || [ ! -f "$2" ]; then
        return 2
    fi
    vrmp_sum=$(sha256sum "$2" 2>/dev/null | awk '{ print $1 }')
    printf '%s %s\n' "$vrmp_pin" "${vrmp_sum:-unreadable}"
    [ "${vrmp_pin#* }" = "$vrmp_sum" ]
}

# video_reference_manifest_clip <manifest> <clip> <codec> <hash-list>
# Look up the pinned reference of <clip> by its file name in a decode
# reference manifest: one "clip <name> <sha256> <codec> <width> <height>
# <frames>" line, then "<name> <frame> <md5>" lines for frames 0 to
# <frames> - 1 in order, each md5 that of one tightly packed I420 frame.
# Returns 0 when the entry is well formed, names <codec> and the clip has the
# pinned sha256: the md5s are written in frame order to <hash-list> and
# "<width> <height> <frames>" is printed. Returns 1 when the clip's sha256
# differs, printing "<pinned sha256> <actual sha256>"; 2 when the manifest
# has no entry for the clip; 3 when the entry is malformed, printing why.
video_reference_manifest_clip() {
    vrmc_name=${2##*/}
    [ -r "$1" ] || return 2
    if ! vrmc_entry=$(awk -v n="$vrmc_name" '$1 == "clip" && $2 == n { print $3, $4, $5, $6, $7, NF; c++ }
        END { exit c > 1 }' "$1"); then
        echo "more than one clip line for $vrmc_name"
        return 3
    fi
    [ -n "$vrmc_entry" ] || return 2
    read -r vrmc_sha vrmc_codec vrmc_w vrmc_h vrmc_n vrmc_nf <<VRMC_ENTRY
$vrmc_entry
VRMC_ENTRY
    if [ "$vrmc_nf" != 7 ] || [ "${#vrmc_sha}" != 64 ] || [ "$vrmc_codec" != "$3" ] ||
       ! is_decimal_in_range "$vrmc_w" 2 16384 || ! is_decimal_in_range "$vrmc_h" 2 16384 ||
       ! is_decimal_in_range "$vrmc_n" 1 1000000; then
        echo "clip line for $vrmc_name is not '<sha256> $3 <width> <height> <frames>': $vrmc_entry"
        return 3
    fi
    vrmc_sum=$(sha256sum "$2" 2>/dev/null | awk '{ print $1 }')
    if [ "$vrmc_sum" != "$vrmc_sha" ]; then
        printf '%s %s\n' "$vrmc_sha" "${vrmc_sum:-unreadable}"
        return 1
    fi
    if ! awk -v n="$vrmc_name" -v want="$vrmc_n" '
        $1 == n {
            if (NF != 3 || $2 != i + 0 || length($3) != 32 || $3 ~ /[^0-9a-f]/) { bad = 1; exit }
            print $3
            i++
        }
        END { if (bad || i != want) exit 1 }' "$1" >"$4"; then
        echo "frame lines of $vrmc_name are not frames 0 to $((vrmc_n - 1)) in order with one lowercase md5 each"
        return 3
    fi
    printf '%s %s %s\n' "$vrmc_w" "$vrmc_h" "$vrmc_n"
}

# video_iris_app_resolve <explicit-app> <staged-directory>
# Select the iris_v4l2_test that drives the decoder's V4L2 interface
# directly: <explicit-app> when given, else an installed one, else the copy
# in <staged-directory> (a job-staged tools directory), as the iris lifecycle
# suites do. No meta-qcom image recipe ships the tool, so a missing one is
# not an image defect. Prints the selected path. Returns 0 when usable; 1
# when none is installed or staged; 2 when <explicit-app> or the staged copy
# is unusable (the reason on stderr).
video_iris_app_resolve() {
    if [ -n "$1" ]; then
        test_resolve_executable iris_v4l2_test "$1"
        return
    fi
    test_resolve_executable iris_v4l2_test && return 0
    if [ -z "$2" ] || [ ! -f "$2/iris_v4l2_test" ]; then
        return 1
    fi
    test_resolve_executable iris_v4l2_test "$2/iris_v4l2_test" || return 2
}

# video_encode_ffmpeg_round <ffmpeg> <codec> <round> <WxH> <frames> <min-psnr>
# One FFmpeg encode quality round: testsrc2 through <codec>_v4l2m2m, FFmpeg
# evidence of a runtime codec node from TEST_RUN_DIR/codec-nodes.txt, a
# complete software decode of <frames> frames and the luma PSNR against the
# same testsrc2 source of at least <min-psnr>. The frame-keeping option comes
# from TEST_RUN_DIR/ffmpeg-help.log. Records PASS or FAIL and sets
# TEST_RUN_VALIDATED on PASS.
# shellcheck disable=SC2034 # TEST_RUN_VALIDATED is read by test_run_finish.
video_encode_ffmpeg_round() {
    vefr_label="encode-$2-$3"
    vefr_out="$TEST_RUN_DIR/$vefr_label.$2"
    vefr_src="testsrc2=size=$4:rate=30"
    vefr_fps=$(video_ffmpeg_fps_args "$TEST_RUN_DIR/ffmpeg-help.log")
    if ! test_run_command "$vefr_label" "$1" -nostdin -y -hide_banner -loglevel verbose \
        -f lavfi -i "$vefr_src" -frames:v "$5" -pix_fmt nv12 -c:v "${2}_v4l2m2m" \
        -b:v 4M -f "$2" "$vefr_out"; then
        test_result_record FAIL "Hardware encode failed: codec=$2 round=$3"
        return 0
    fi
    if ! video_quality_hardware_evidence "$TEST_RUN_DIR/$vefr_label.log" "$TEST_RUN_DIR/codec-nodes.txt" ||
       [ ! -s "$vefr_out" ]; then
        test_result_record FAIL "Encode lacks a runtime V4L2 codec device or nonempty output: codec=$2 round=$3"
        return 0
    fi
    # shellcheck disable=SC2086 # vefr_fps is an option and its value.
    if ! test_run_command "$vefr_label-decode" "$1" -nostdin -y -hide_banner -loglevel verbose \
        -c:v "$2" -i "$vefr_out" $vefr_fps -f framemd5 "$TEST_RUN_DIR/$vefr_label.md5" ||
       ! video_framemd5_hashes "$TEST_RUN_DIR/$vefr_label.md5" >"$TEST_RUN_DIR/$vefr_label.hashes"; then
        test_result_record FAIL "Encoded output could not be fully decoded in software: codec=$2 round=$3"
        return 0
    fi
    vefr_count=$(wc -l <"$TEST_RUN_DIR/$vefr_label.hashes" | tr -d ' ')
    if ! test_run_command "$vefr_label-psnr" "$1" -nostdin -hide_banner -loglevel info -r 30 \
        -c:v "$2" -i "$vefr_out" -f lavfi -i "$vefr_src" -frames:v "$5" \
        -lavfi '[0:v]format=yuv420p,setpts=PTS-STARTPTS[a];[1:v]format=yuv420p,setpts=PTS-STARTPTS[b];[a][b]psnr' \
        -f null -; then
        test_result_record FAIL "PSNR comparison failed: codec=$2 round=$3"
        return 0
    fi
    vefr_psnr=$(video_ffmpeg_psnr_luma "$TEST_RUN_DIR/$vefr_label-psnr.log") || vefr_psnr=""
    if [ "$vefr_count" = "$5" ] && video_psnr_ok "$vefr_psnr" "$6"; then
        TEST_RUN_VALIDATED=1
        test_result_record PASS "codec=$2 round=$3 ${2}_v4l2m2m encoded_frames=$vefr_count luma PSNR=$vefr_psnr dB (minimum $6)"
    else
        test_result_record FAIL "codec=$2 round=$3 encoded_frames=$vefr_count expected=$5 luma PSNR=${vefr_psnr:-missing} minimum=$6 dB"
    fi
}

# video_decoder_src_caps <gst-launch -v log>
# Print the raw caps a V4L2 decoder's src pad negotiated, from the first
# "v4l2...dec<N>.GstPad:src: caps = video/x-raw..." line of a gst-launch -v
# log, or "none negotiated" when the log has none. The downstream msm_vidc
# driver lists NV21 first: a pipeline that lets videoconvert pick the
# format negotiates it and the decoder emits no frame, so decode pipelines
# pin video/x-raw,format=NV12 after the decoder and print these caps on
# FAIL.
video_decoder_src_caps() {
    vdsc_caps=$(sed -n 's/.*v4l2[a-z0-9]*dec[0-9]*\.GstPad:src: caps = \(video\/x-raw[^;]*\).*/\1/p' "$1" 2>/dev/null | head -n 1)
    printf '%s\n' "${vdsc_caps:-none negotiated}"
}

# video_encode_gstreamer_round <codec> <round> <width> <height> <frames> <min-psnr> <bitrate> <encoder> <parser> <hw-decoder> <sw-decoder> [io-args]
# One GStreamer encode quality round. One moving videotestsrc pattern feeds
# <encoder> and, through a tee, a raw I420 reference, so the comparison is
# frame exact. The stream is decoded by <sw-decoder> and <hw-decoder> (either
# may be empty, <io-args> apply to the encoder and the hardware decoder). The
# first decode must have <frames> frames at a luma PSNR average of at least
# <min-psnr>, and the hardware decode must equal the software decode frame
# for frame. Records PASS, FAIL or SKIP and sets TEST_RUN_VALIDATED on the
# quality PASS.
# shellcheck disable=SC2034 # TEST_RUN_VALIDATED is read by test_run_finish.
video_encode_gstreamer_round() {
    vegr_codec=$1 vegr_round=$2 vegr_w=$3 vegr_h=$4 vegr_frames=$5 vegr_min=$6
    vegr_rate=$7 vegr_enc=$8 vegr_parser=$9
    shift 9
    vegr_hw=$1 vegr_sw=$2 vegr_io=${3:-}
    vegr_label="encode-$vegr_codec-$vegr_round"
    vegr_ref="$TEST_RUN_DIR/$vegr_label.source.yuv"
    vegr_out="$TEST_RUN_DIR/$vegr_label.$vegr_codec"
    # shellcheck disable=SC2086 # The pipeline is gst-launch argument words.
    if ! test_run_command "$vegr_label" gst-launch-1.0 -e -v videotestsrc num-buffers="$vegr_frames" \
        pattern=smpte horizontal-speed=4 ! \
        video/x-raw,format=NV12,width="$vegr_w",height="$vegr_h",framerate=30/1 ! tee name=source \
        source. ! queue ! videoconvert ! video/x-raw,format=I420 ! filesink location="$vegr_ref" \
        source. ! queue ! $vegr_enc extra-controls="controls,video_bitrate=$vegr_rate" $vegr_io ! \
        $vegr_parser ! filesink location="$vegr_out" ||
       ! gstreamer_validate_log "$TEST_RUN_DIR/$vegr_label.log" "$vegr_label"; then
        test_result_record FAIL "Hardware encode failed: codec=$vegr_codec round=$vegr_round element=$vegr_enc"
        return 0
    fi
    if [ ! -s "$vegr_out" ]; then
        test_result_record FAIL "Hardware encode produced no $vegr_codec stream: codec=$vegr_codec round=$vegr_round element=$vegr_enc"
        return 0
    fi
    log_info "[VIDEO-ENCODE] $vegr_label stream_bytes=$(wc -c <"$vegr_out") source_bytes=$(wc -c <"$vegr_ref")"
    vegr_decoders="$vegr_sw"
    if [ -n "$vegr_hw" ]; then
        vegr_decoders="${vegr_decoders:+$vegr_decoders }$vegr_hw"
    fi
    if [ -z "$vegr_decoders" ]; then
        test_result_record SKIP "codec=$vegr_codec encoded stream has no software or hardware GStreamer decoder to check it"
        return 0
    fi
    vegr_ok=1
    for vegr_dec in $vegr_decoders; do
        vegr_extra=""
        if [ "$vegr_dec" = "$vegr_hw" ]; then
            # Linear NV12 output: see video_decoder_src_caps.
            vegr_extra="$vegr_io ! video/x-raw,format=NV12"
        fi
        # shellcheck disable=SC2086 # The pipeline is gst-launch argument words.
        if ! test_run_command "$vegr_label-$vegr_dec" gst-launch-1.0 -e -v filesrc location="$vegr_out" ! \
            $vegr_parser ! $vegr_dec $vegr_extra ! videoconvert ! video/x-raw,format=I420 ! \
            filesink location="$TEST_RUN_DIR/$vegr_label.$vegr_dec.yuv" ||
           ! gstreamer_validate_log "$TEST_RUN_DIR/$vegr_label-$vegr_dec.log" "$vegr_label-$vegr_dec"; then
            test_result_record FAIL "Encoded $vegr_codec stream could not be decoded by $vegr_dec: round=$vegr_round decoder src caps: $(video_decoder_src_caps "$TEST_RUN_DIR/$vegr_label-$vegr_dec.log")"
            vegr_ok=0
        fi
    done
    [ "$vegr_ok" = 1 ] || return 0
    # Quality comes from the software decode when available, the hardware
    # decode then has to match it bit for bit.
    vegr_dec=${vegr_decoders%% *}
    test_run_command "$vegr_label-psnr" python3 "$TOOLS/yuv_frame_compare.py" psnr --width "$vegr_w" \
        --height "$vegr_h" "$vegr_ref" "$TEST_RUN_DIR/$vegr_label.$vegr_dec.yuv" || true
    vegr_log="$TEST_RUN_DIR/$vegr_label-psnr.log"
    vegr_fref=$(video_yuv_summary_value "$vegr_log" frames_ref)
    vegr_ftest=$(video_yuv_summary_value "$vegr_log" frames_test)
    vegr_psnr=$(video_yuv_summary_value "$vegr_log" y_psnr_avg)
    vegr_worst=$(video_yuv_summary_value "$vegr_log" y_psnr_min)
    if [ "$vegr_fref" = "$vegr_frames" ] && [ "$vegr_ftest" = "$vegr_frames" ] && video_psnr_ok "$vegr_psnr" "$vegr_min"; then
        TEST_RUN_VALIDATED=1
        test_result_record PASS "codec=$vegr_codec round=$vegr_round $vegr_enc frames=$vegr_ftest decoded by $vegr_dec, luma PSNR average=$vegr_psnr dB worst=$vegr_worst dB (minimum $vegr_min)"
    else
        test_result_record FAIL "codec=$vegr_codec round=$vegr_round $vegr_enc source_frames=${vegr_fref:-unknown} decoded_frames=${vegr_ftest:-unknown} expected=$vegr_frames by $vegr_dec, luma PSNR average=${vegr_psnr:-missing} worst=${vegr_worst:-missing} minimum=$vegr_min dB $(grep -m 1 '^yuv_frame_compare:' "$vegr_log")"
    fi
    if [ -n "$vegr_sw" ] && [ -n "$vegr_hw" ]; then
        if video_yuv_md5_compare "$vegr_label-md5" "$vegr_w" "$vegr_h" "$TEST_RUN_DIR/$vegr_label.$vegr_sw.yuv" \
            "$TEST_RUN_DIR/$vegr_label.$vegr_hw.yuv" "$vegr_frames"; then
            test_result_record PASS "codec=$vegr_codec round=$vegr_round $vegr_hw decode of the encoded stream equals $vegr_sw on all $vegr_frames frames"
        else
            test_result_record FAIL "codec=$vegr_codec round=$vegr_round $vegr_hw decode differs from $vegr_sw: identical=$(video_yuv_summary_value "$TEST_RUN_DIR/$vegr_label-md5.log" identical || printf unknown) of $(video_yuv_summary_value "$TEST_RUN_DIR/$vegr_label-md5.log" frames_ref || printf unknown), first_difference=$(video_yuv_summary_value "$TEST_RUN_DIR/$vegr_label-md5.log" first_difference)"
        fi
    elif [ -n "$vegr_hw" ]; then
        log_info "[VIDEO-ENCODE] $vegr_label: no software $vegr_codec decoder, the PSNR above covers the hardware encode and decode round trip"
    fi
}
