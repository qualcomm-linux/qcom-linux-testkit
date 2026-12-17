#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate USB Audio Class (UAC) device detection.
# Requires at least one USB Audio peripheral (e.g., USB headset, microphone, sound card) connected to a USB Host port.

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

# The second init_env source is intentional.
# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"

# ---------- Test identity ----------
TESTNAME="usb_uac"
RES_FILE="./$TESTNAME.res"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

log_info "-----------------------------------------------------------------------------------------"
log_info "-------------------Starting $TESTNAME Testcase----------------------------"
log_info "=== Test Initialization ==="

# ---------- Dependency checks ----------
# Include all external utilities used by this script
deps_list="grep sed sort wc tr readlink awk dirname"
if ! check_dependencies "$deps_list"; then
    test_result_record SKIP "Required userland tools missing: $deps_list"
    test_result_finish
fi

# ---------- Detect unique USB Audio (UAC) interfaces ----------
log_info "=== USB Audio device Detection ==="

audio_device_list="$(
  for f in /sys/bus/usb/devices/*/bInterfaceClass; do
    if [ ! -r "$f" ]; then
      continue
    fi
    # PCM-capable USB audio is advertised by AudioStreaming interfaces
    # (class 01, subclass 02). MIDIStreaming (subclass 03) is not PCM audio.
    intf_dir=${f%/bInterfaceClass}
    if grep -qx '01' "$f" &&
       [ -r "$intf_dir/bInterfaceSubClass" ] &&
       grep -qx '02' "$intf_dir/bInterfaceSubClass"; then
      d=${intf_dir%:*}
      printf '%s\n' "${d##*/}"
    fi
  done 2>/dev/null | sort -u
)"
audio_device_count="$(printf '%s\n' "$audio_device_list" | sed '/^$/d' | wc -l | tr -d '[:space:]')"
log_info "Number of USB audio devices found: ${audio_device_count:-0}"

# No devices connected is an optional fixture absence -> SKIP
if [ "${audio_device_count:-0}" -le 0 ] 2>/dev/null; then
    test_result_record SKIP "No USB Audio device detected"
    test_result_finish
fi

log_info "=== Enumerated USB Audio Devices ==="
printf '\n%-9s %-9s %-18s %-s\n' "DEVICE" "VID:PID" "DRIVER" "PRODUCT"
printf '%s\n' "--------------------------------------------------------"

dev_info_db=""
for dev in $(printf '%s\n' "$audio_device_list" | sed '/^$/d'); do
    sys="/sys/bus/usb/devices/$dev"

    vid="-"
    if [ -r "$sys/idVendor" ]; then
        vid="$(tr -d '[:space:]' < "$sys/idVendor")"
    fi

    pid="-"
    if [ -r "$sys/idProduct" ]; then
        pid="$(tr -d '[:space:]' < "$sys/idProduct")"
    fi

    product="-"
    if [ -r "$sys/product" ]; then
        # product may contain NULs on some platforms; strip them
        product="$(tr -d '\000' < "$sys/product")"
    fi

    # Determine driver from the UAC interface driver symlink
    driver="-"
    for intf in "$sys":*; do
        # Only consider AudioStreaming interfaces, not MIDIStreaming.
        if [ -r "$intf/bInterfaceClass" ] &&
           grep -qx '01' "$intf/bInterfaceClass" &&
           [ -r "$intf/bInterfaceSubClass" ] &&
           grep -qx '02' "$intf/bInterfaceSubClass"; then
            # Resolve driver symlink and extract driver name
            if [ -L "$intf/driver" ]; then
                link="$(readlink "$intf/driver" 2>/dev/null)"
                driver="$(printf '%s\n' "$link" | grep -o 'snd-usb-audio' || echo -)"
            fi
            break
        fi
    done

    dev_info_db="${dev_info_db}\n${dev}|${vid}:${pid}|${driver}|${product}"
    printf '%-9s %-9s %-18s %-s\n' "$dev" "$vid:$pid" "$driver" "$product"
done
printf '\n'

# ---------- Verify ALSA presence ----------
if [ ! -r /proc/asound/cards ]; then
    # Missing required runtime setup to validate device nodes -> FAIL
    test_result_record FAIL "ALSA not available (/proc/asound/cards missing)"
    test_result_finish
fi

log_info "ALSA cards (/proc/asound/cards):"
while IFS= read -r line; do
    log_info "  $line"
done < /proc/asound/cards

# ---------- Build ALSA card -> USB device map via sysfs ----------
card_map=""
for card_dir in /sys/class/sound/card*; do
    if [ ! -d "$card_dir" ]; then
        continue
    fi
    c="${card_dir##*/}"
    c="${c#card}"
    target="$(readlink -f "$card_dir/device" 2>/dev/null || true)"
    if [ -z "$target" ]; then
        continue
    fi

    cur="$target"
    usb_parent=""
    # Walk up until a USB device (with idVendor/idProduct) or an interface dir (X-Y:Z.W) is found
    while [ "$cur" != "/" ] && [ -z "$usb_parent" ]; do
        if [ -r "$cur/idVendor" ] && [ -r "$cur/idProduct" ]; then
            usb_parent="${cur##*/}"
            break
        fi
        base="${cur##*/}"
        case "$base" in
            *:*)
                usb_parent="${base%%:*}"
                break
                ;;
        esac
        cur="$(dirname "$cur")"
    done

    if [ -z "$usb_parent" ]; then
        continue
    fi

    # Only map cards whose parent USB device is in detected UAC device list
    if printf '%s\n' "$audio_device_list" | sed '/^$/d' | grep -qx "$usb_parent"; then
        card_map="${card_map}${usb_parent}|${c}\n"
        log_info "Mapped ALSA card$c -> USB device $usb_parent"
    fi
done

# ---------- Validate device nodes per device ----------
has_devnodes_count=0

for dev in $(printf '%s\n' "$audio_device_list" | sed '/^$/d'); do
    # Look up device details for debug messages (literal field matching)
    vidpid="$(printf '%b' "$dev_info_db" | awk -F'|' -v dev="$dev" '$1==dev{print $2; exit}')"
    driver_info="$(printf '%b' "$dev_info_db" | awk -F'|' -v dev="$dev" '$1==dev{print $3; exit}')"
    product_info="$(printf '%b' "$dev_info_db" | awk -F'|' -v dev="$dev" '$1==dev{print $4; exit}')"

    missing_nodes=0

    # Cards mapped to this USB device (literal field matching)
    cards_for_dev="$(printf '%b' "$card_map" | awk -F'|' -v dev="$dev" '$1==dev{print $2}' | tr '\n' ' ' | sed 's/[[:space:]]*$//')"

    if [ -z "$cards_for_dev" ]; then
        log_info "UAC device $dev ($vidpid '$product_info', driver: $driver_info): No ALSA card mapped"
        continue
    fi

    for c in $cards_for_dev; do
        ctrl_dev="/dev/snd/controlC$c"

        # Check if control device exists
        if [ ! -e "$ctrl_dev" ]; then
            log_info "UAC device $dev (card$c): Missing control device $ctrl_dev"
            missing_nodes=1
        else
            log_info "UAC device $dev ($vidpid '$product_info') -> card$c: $ctrl_dev exists"
        fi

        # Validate every advertised (card, PCM device, direction) independently.
        # /proc/asound/pcm uses entries such as "00-01: ... : playback 1".
        pcm_streams="$(awk -v c="$c" '
            /^[0-9]+-[0-9]+:/ {
                split($1, a, "-")
                sub(/:$/, "", a[2])
                if ((a[1] + 0) == c) {
                    if ($0 ~ /playback[[:space:]]+[1-9]/)
                        printf "%d playback\n", a[2]
                    if ($0 ~ /capture[[:space:]]+[1-9]/)
                        printf "%d capture\n", a[2]
                }
            }
        ' /proc/asound/pcm 2>/dev/null)"
        if [ -z "$pcm_streams" ]; then
            log_info "  No PCM playback/capture streams found for card$c"
            missing_nodes=1
        else
            while IFS=' ' read -r pcm direction; do
                [ -n "$pcm" ] || continue
                case "$direction" in
                    playback) suffix=p ;;
                    capture) suffix=c ;;
                    *)
                        log_info "  Unexpected PCM direction $direction for card$c device$pcm"
                        missing_nodes=1
                        continue
                        ;;
                esac
                pcm_node="/dev/snd/pcmC${c}D${pcm}${suffix}"
                if [ -e "$pcm_node" ]; then
                    log_info "  PCM device ($direction): $pcm_node exists"
                else
                    log_info "  PCM device ($direction): missing $pcm_node"
                    missing_nodes=1
                fi
            done <<EOF_PCM_STREAMS
$pcm_streams
EOF_PCM_STREAMS
        fi
    done

    if [ "$missing_nodes" -eq 0 ]; then
        has_devnodes_count=$((has_devnodes_count + 1))
    fi
done

if [ "${has_devnodes_count:-0}" -eq "$audio_device_count" ]; then
    test_result_record PASS "All ($audio_device_count/$audio_device_count) USB Audio device(s) detected have associated ALSA device nodes present"
else
    test_result_record FAIL "$((audio_device_count - has_devnodes_count))/$audio_device_count USB Audio device(s) missing associated ALSA device nodes"
fi

test_result_finish
