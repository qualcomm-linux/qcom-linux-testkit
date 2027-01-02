# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Resolve immutable inputs and reuse meta-qcom's templates without executing PR code."""

from collections import defaultdict
from copy import deepcopy
from functools import partial
from fnmatch import fnmatchcase
import base64
import gzip
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import shlex
import subprocess
import sys
import tarfile
import tempfile
import time
from urllib.parse import quote, urljoin, urlsplit
import zlib
from xml.etree import ElementTree

import requests
import yaml

ROOT = Path(__file__).resolve().parents[2]
# Image publication profiles do not each have their own pre-merge test job.
# Reuse its target list and plan pin, never its image directory or filenames.
PREMERGE_PROFILES = {
    "qcom-distro": "qcom-distro",
    "qcom-distro_linux-qcom-6.18": "qcom-distro_linux-qcom-6.18",
    "performance": "qcom-distro",
    "performance_linux-qcom-rt-6.18": "qcom-distro_linux-qcom-6.18",
    "performance_linux-qcom-7.3-es": "qcom-distro_linux-qcom-7.3-es",
    "debug": "qcom-distro",
    "debug_linux-qcom-6.18": "qcom-distro_linux-qcom-6.18",
    "debug_linux-qcom-7.3-es": "qcom-distro_linux-qcom-7.3-es",
    # meta-qcom renamed the debug profile to kernel-debug when it stopped
    # setting DEBUG_BUILD (only the kernel debug fragments remain). The debug
    # names stay selectable while their earlier builds are still published.
    "kernel-debug": "qcom-distro",
    "kernel-debug_linux-qcom-6.18": "qcom-distro_linux-qcom-6.18",
    "kernel-debug_linux-qcom-7.3-es": "qcom-distro_linux-qcom-7.3-es",
    "qcom-distro-catchall": "qcom-distro",
    "qcom-distro-catchall_linux-qcom-rt-6.18": "qcom-distro_linux-qcom-6.18",
    "qcom-distro-catchall_linux-qcom-6.18_u-boot-qcom": "qcom-distro_linux-qcom-6.18",
    "qcom-distro-catchall_linux-qcom-7.3-es": "qcom-distro_linux-qcom-7.3-es",
    "qcom-distro_linux-qcom-6.18_u-boot-qcom-fit": "qcom-distro_linux-qcom-6.18",
    "qcom-distro_linux-qcom-7.3-es": "qcom-distro_linux-qcom-7.3-es",
    "qcom-distro_linux-qcom-next-rt": "qcom-distro",
    "qcom-distro_linux-qcom-next": "qcom-distro",
    "qcom-distro_linux-qcom-rt-6.18": "qcom-distro_linux-qcom-6.18",
    "qcom-distro_u-boot-qcom": "qcom-distro",
}
# meta-qcom builds these profiles (profile: extended) only in its Extended
# Build, never in the nightly, so automatic selection must not pin a nightly.
EXTENDED_ONLY_PROFILES = ("debug", "kernel-debug")
# Writable test workspace on OSTree and other QDL-flashed root filesystems.
OSTREE_WORKSPACE = "/var/lib/lava-testkit"
# Suite YAMLs whose test resets, reboots or crashes the board declare
#   testkit: {reboot: {mode: warm|power-cycle|crashdump, minutes: <verify timeout>}}
# and the PHASE and STATE_DIR params. The controller then always builds an
# isolated job: the arm phase (PHASE=arm) in a test action whose timeout may be
# skipped, then for warm a login boot without reset (the board reboots itself),
# for power-cycle a login boot after a power reset, and a verify phase
# (PHASE=verify) of the same YAML. A crashdump arm phase is the last action; the
# board is left in crash-dump mode for the QDL ramdump capture at teardown and
# the result is derived from the arm phase and LAVA's ramdump test case.
# STATE_DIR is a persistent directory both phases can reach. A warm or
# power-cycle suite that resets the board several times names the param that
# holds the count in testkit.reboot.cycles; the login boot and verify phase are
# then repeated that many times, and every verify phase but the last arms the
# next reset, so its timeout may be skipped like the arm phase's.
REBOOT_CYCLES_MAX = 20
REBOOT_MODES = ("warm", "power-cycle", "crashdump")
# A fresh_boot selection may add "dtb_overlays": "<token>" for a target and
# token pair listed in the config's dtb_overlay_targets ({target: {token:
# compatible}}), whose UEFI picks the FIT DTB configuration from the
# VendorDtbOverlays variable (the last configuration whose overlay tokens all
# appear in the value wins). A pair is listed only after a supervised run showed
# that configuration booting there, because a selected DTB that never reaches
# the login leaves the shared unit on it. The compatible names nodes that the
# configuration adds, which active requires on the selected boot. The controller then
# generates inline definitions around the selected one (dtb_overlay_layout):
# select records the value and writes <token>,<value>, a warm reboot and login
# boot the selected DTB, active checks the boot, the selected definition runs
# under its own name, a power-cycle login gives a fresh shell even after a hung
# test, restore confirms or writes the recorded value back, and after a warm
# reboot check confirms the restored value and the original device tree.
# UEFI reads the variable only at boot, so active writes the recorded value
# back as soon as it has confirmed the selected boot: the test still runs on
# the selected DTB, and every later boot, including one after a job that ended
# early, boots the original configuration. Every test action before the check
# may skip its timeout, so a failing, hung or timed-out test still reaches the
# restore. A job that ends between select and active (the selected DTB not
# reaching the login, a boot timeout, a lab error or a cancellation) leaves
# the value changed; the result step then names the unit.
DTB_OVERLAY_TOKEN = re.compile(r"[a-z0-9_-]{1,32}")
DTB_OVERLAY_COMPATIBLE = re.compile(r"[A-Za-z0-9][A-Za-z0-9,._+-]{0,63}")
DTB_OVERLAY_MINUTES = 5
DTB_OVERLAY_REBOOT_SECONDS = 20
DTB_OVERLAY_SETUP_MINUTES = 10
# Phase: (result name, whether the phase reboots the board after its result).
DTB_OVERLAY_PHASES = {"select": ("DTB_Overlays_Select", True), "active": ("DTB_Overlays_Active", False),
                      "restore": ("DTB_Overlays_Restore", True), "check": ("DTB_Overlays_Check", False)}
DTB_OVERLAY_NAME = re.compile(r"dtb-overlays-[0-9a-f]{8}-(%s)" % "|".join(DTB_OVERLAY_PHASES))
# POSIX sh run on the target: <phase> <token> <state dir> <result name> <reboot delay> <compatible>.
# efivarfs has no llseek, so values are read with od (no dd skip, no tail -c).
# A write goes through efivar, which keeps the variable's NV|BS|RT attributes,
# else straight to efivarfs with the recorded attribute bytes. The payload is
# recorded, written and read back as bytes, so trailing NULs survive the restore.
# The model and root compatible are the same in the default and overlay FIT
# configurations, so the booted device tree is identified by its node set
# (every node directory but /chosen, whose content changes per boot).
DTB_OVERLAY_SCRIPT = r"""
phase=$1 token=$2 state=$3 result=$4 delay=$5 expect=$6
var=VendorDtbOverlays
root=${DTB_OVERLAYS_EFIVARFS:-/sys/firmware/efi/efivars}
dt=${DTB_OVERLAYS_DEVICETREE:-/sys/firmware/devicetree/base}
boot_id_file=${DTB_OVERLAYS_BOOT_ID:-/proc/sys/kernel/random/boot_id}
console=${DTB_OVERLAYS_CONSOLE:-/dev/console}
sysrq=${DTB_OVERLAYS_SYSRQ:-/proc/sysrq-trigger}
force=${DTB_OVERLAYS_FORCE_SECONDS:-120}
say() { printf '[dtb_overlays] %s: %s\n' "$result" "$*"; }
finish() {
    say "$1: $2"
    lava-test-case "$result" --result "$1" || true
}
# The reboot runs after this shell has ended, so it reports on the console. A
# refused reboot is forced at once. After an accepted one, init normally ends
# this subshell while it shuts down; it forces the reboot only when no
# shutdown has started $force seconds later.
later_reboot() {
    out=/dev/null
    [ -w "$console" ] && out=$console
    say "rebooting in ${delay}s: systemctl reboot, else reboot, else echo b >$sysrq, also if no shutdown started ${force}s later (output to $out)"
    (
        trap '' HUP
        sleep "$delay"
        sync
        say "run: systemctl reboot"
        systemctl reboot
        rc=$?
        say "systemctl reboot exited $rc"
        if [ "$rc" != 0 ]; then
            say "run: reboot"
            reboot
            rc=$?
            say "reboot exited $rc"
        fi
        [ "$rc" = 0 ] && sleep "$force"
        say "run: echo b >$sysrq"
        sync
        echo b >"$sysrq" || say "sysrq reboot failed"
    ) </dev/null >"$out" 2>&1 &
}
get() { [ -r "$state/state.env" ] && sed -n "s/^$1=//p" "$state/state.env" | tail -n 1; }
put() { printf '%s=%s\n' "$1" "$2" >>"$state/state.env"; sync; }
boot_id() { cat "$boot_id_file" 2>/dev/null || echo unknown; }
model() { [ -r "$dt/model" ] && tr -d '\000' <"$dt/model"; }
# Write the booted device tree's node directories, /chosen excluded, to $1.
dt_nodes() {
    [ -d "$dt" ] || return 1
    find "$dt" -path "$dt/chosen" -prune -o -type d -print | LC_ALL=C sort >"$1"
}
# Print the size of node list $1; dt_same compares two lists (no cksum, BusyBox may lack it).
dt_print() { printf '%s nodes\n' "$(wc -l <"$1" | tr -d ' ')"; }
dt_same() { [ -s "$1" ] && [ -s "$2" ] && [ "$(cat "$1")" = "$(cat "$2")" ]; }
# Print the number of device tree nodes (/chosen excluded) whose compatible lists $1, naming up to 5.
dt_compatible() {
    if [ -z "$1" ] || [ ! -d "$dt" ]; then
        echo 0
        return
    fi
    find "$dt" -path "$dt/chosen" -prune -o -type f -name compatible -print | LC_ALL=C sort |
        while IFS= read -r file; do
            tr '\000' '\n' <"$file" | grep -Fxq -- "$1" && printf '%s\n' "${file%/compatible}"
        done >"$state/compatible.list"
    count=$(wc -l <"$state/compatible.list" | tr -d ' ')
    head -n 5 "$state/compatible.list" | sed "s/^/    node with $1: /" >&2
    echo "$count"
}
# Print up to 20 lines of node list $2 that node list $1 lacks, labelled $3.
dt_only() {
    awk -v label="$3" 'NR == FNR { seen[$0] = 1; next }
        !($0 in seen) && n++ < 20 { print "    only in " label ": " $0 }' "$1" "$2"
}
var_file() {
    count=0 file=
    for candidate in "$root/$var"-*; do
        [ -f "$candidate" ] || continue
        file=$candidate count=$((count + 1))
    done
    [ "$count" -eq 1 ] && printf '%s\n' "$file"
}
# Print the text payload; 1: no single variable file, 2: empty, oversized or not text.
# Trailing NUL bytes end the text; read_bytes keeps them for an exact restore.
read_value() {
    file=$(var_file) || return 1
    size=$(wc -c <"$file") || return 2
    [ "$size" -gt 4 ] && [ "$size" -le 4096 ] || return 2
    od -An -tu1 -v "$file" | awk '
        { for (i = 1; i <= NF; i++) {
            if (++n <= 4) continue
            if ($i == 0) { ended = 1; continue }
            if (ended || $i < 32 || $i > 126) exit 2
            printf "%c", $i
        } }'
}
# Print the payload bytes after the 4 attribute bytes, as space-separated decimals.
read_bytes() {
    file=$(var_file) || return 1
    od -An -tu1 -v "$file" | awk '{ for (i = 1; i <= NF; i++) if (++n > 4) printf "%s%s", (m++ ? " " : ""), $i }
        END { print "" }'
}
# Print the bytes of text $1 the same way.
text_bytes() {
    printf '%s' "$1" | od -An -tu1 -v | awk '{ for (i = 1; i <= NF; i++) printf "%s%s", (m++ ? " " : ""), $i }
        END { print "" }'
}
# Print byte list $1 as printf octal escapes.
octal() {
    out=
    for byte in $1; do out="$out$(printf '\\%03o' "$byte")"; done
    printf '%s' "$out"
}
# Write payload byte list $1 (text $2) and compare the read-back payload byte for byte.
write_value() {
    file=$(var_file) || { say "no single $var-* file under $root"; return 1; }
    guid=${file##*/}
    guid=${guid#"$var"-}
    attributes=$(od -An -tu1 -N4 "$file" | tr -s ' ' | sed 's/^ //;s/ $//')
    say "writing '$2' (payload bytes '$1') to $file (attribute bytes '$attributes')"
    options=$(awk -v root="$root" '$2 == root && $3 == "efivarfs" { print $4 }' /proc/mounts)
    remounted=0
    case ",$options," in
        *,rw,*) ;;
        *)
            say "run: mount -o remount,rw $root"
            if mount -o remount,rw "$root"; then
                remounted=1
            else
                say "efivarfs remount rw failed (options '$options')"
            fi
            ;;
    esac
    command -v lsattr >/dev/null 2>&1 && say "lsattr: $(lsattr "$file" 2>&1)"
    say "run: chattr -i $file"
    chattr -i "$file" 2>/dev/null || say "chattr -i unavailable or failed"
    payload=$(octal "$1")
    # shellcheck disable=SC2059
    printf "$payload" >"$state/payload"
    written=0
    if command -v efivar >/dev/null 2>&1; then
        say "run: efivar -n $guid-$var -w -f $state/payload"
        if efivar -n "$guid-$var" -w -f "$state/payload"; then
            written=1
        else
            say "efivar exited $?"
        fi
    else
        say "efivar not found"
    fi
    if [ "$written" = 0 ]; then
        prefix=$(octal "$attributes")
        say "run: printf '${prefix:-\\007\\000\\000\\000}$payload' >$file"
        # shellcheck disable=SC2059
        printf "${prefix:-\\007\\000\\000\\000}$payload" >"$file" || say "direct efivarfs write failed"
    fi
    sync
    if [ "$remounted" = 1 ]; then
        say "run: mount -o remount,ro $root"
        mount -o remount,ro "$root" || say "efivarfs remount ro failed"
    fi
    back=$(read_bytes) || back="<unreadable>"
    say "read back payload bytes '$back', text '$(read_value)'"
    [ "$back" = "$1" ]
}
evidence() {
    say "boot_id=$(boot_id) kernel=$(uname -r) model='$(model)'"
    say "compatible='$([ -r "$dt/compatible" ] && tr '\000' ' ' <"$dt/compatible")'"
    value=$(read_value)
    say "$var='$value' (read status $?, file $(var_file || echo none), payload bytes '$(read_bytes)')"
}
# The layout waits for a reboot after select and restore, so they reboot in every case.
end() {
    case "$phase" in
    select | restore) later_reboot ;;
    esac
    exit 0
}
mkdir -p "$state" || { finish fail "cannot create $state"; end; }
say "phase=$phase token=$token state=$state"
evidence
case "$phase" in
select)
    rm -f "$state/state.env"
    put boot_id "$(boot_id)"
    put model "$(model)"
    if dt_nodes "$state/nodes.select"; then
        put dt "$(dt_print "$state/nodes.select")"
    else
        put dt none
    fi
    say "device tree before select: $(get dt) under $dt (/chosen excluded)"
    put expect_before "$(dt_compatible "$expect")"
    say "nodes with compatible '$expect' before select: $(get expect_before)"
    original=$(read_value)
    status=$?
    if [ "$status" = 1 ]; then
        put present 0
        finish fail "$var is absent on this unit: the token cannot be added (a new variable needs its GUID)"
    elif [ "$status" != 0 ]; then
        put present unreadable
        finish fail "$var is empty or not readable text: not changing it"
    else
        # The requested payload keeps the original bytes, trailing NULs included.
        original_bytes=$(read_bytes)
        case ",$original," in
            *",$token,"*) requested=$original requested_bytes=$original_bytes ;;
            *) requested="$token,$original" requested_bytes="$(text_bytes "$token,") $original_bytes" ;;
        esac
        put present 1
        put original "$original"
        put original_bytes "$original_bytes"
        put requested "$requested"
        put requested_bytes "$requested_bytes"
        say "payload bytes: original '$original_bytes', requested '$requested_bytes'"
        if [ "$requested_bytes" = "$original_bytes" ]; then
            finish pass "$var '$original' already carries '$token', left unchanged"
        elif write_value "$requested_bytes" "$requested"; then
            finish pass "$var '$original' -> '$requested'"
        else
            finish fail "could not set $var to '$requested' (see the write lines above)"
        fi
    fi
    ;;
active)
    original=$(get original) requested=$(get requested)
    original_bytes=$(get original_bytes) requested_bytes=$(get requested_bytes)
    value=$(read_value) || value="<unreadable>"
    bytes=$(read_bytes) || bytes="<unreadable>"
    selected=none
    dt_nodes "$state/nodes.active" && selected=$(dt_print "$state/nodes.active")
    say "device tree: $(get dt) before select, $selected now"
    if [ -s "$state/nodes.select" ] && [ -s "$state/nodes.active" ]; then
        dt_only "$state/nodes.select" "$state/nodes.active" "this boot"
        dt_only "$state/nodes.active" "$state/nodes.select" "the boot before select"
    fi
    expected=$(dt_compatible "$expect") expected_before=$(get expect_before)
    say "nodes with compatible '$expect': ${expected_before:-none recorded} before select, $expected now"
    if [ "$(get present)" != 1 ]; then
        verdict=fail reason="the select phase changed nothing, so this is the default boot"
    elif [ "$(get boot_id)" = "$(boot_id)" ]; then
        verdict=fail reason="the board did not reboot after the select phase (same boot_id)"
    elif [ "$bytes" != "$requested_bytes" ]; then
        verdict=fail reason="$var is '$value' (payload bytes '$bytes') at this boot, not '$requested' ('$requested_bytes')"
    elif [ "$selected" = none ] || [ "$(get dt)" = none ]; then
        verdict=fail reason="no device tree under $dt to compare with the boot before select"
    elif [ "$requested_bytes" != "$original_bytes" ] && dt_same "$state/nodes.select" "$state/nodes.active"; then
        verdict=fail reason="$var is '$value' but the device tree is the one booted before select ($selected): UEFI selected no other FIT configuration for '$token' on this unit"
    elif [ -n "$expect" ] && [ "$expected" = 0 ]; then
        verdict=fail reason="$var is '$value' but no node of this boot has compatible '$expect', which the '$token' configuration adds: UEFI did not boot it"
    elif [ "$requested_bytes" = "$original_bytes" ]; then
        verdict=pass reason="$var '$value' already carried '$token' before select, device tree $selected, $expected nodes with '$expect'"
    elif [ -n "$expect" ] && [ "$expected_before" != 0 ]; then
        verdict=fail reason="the boot before select already had ${expected_before:-an unknown number of} nodes with compatible '$expect', so they do not show the '$token' configuration"
    else
        verdict=pass reason="booted with $var='$value', device tree of $selected differs from the $(get dt) before select, $expected nodes with '$expect' (0 before), model '$(model)'"
    fi
    # UEFI reads the variable only at boot. Write the original back now: this
    # boot keeps the selected device tree for the test, and every later boot,
    # even after a job that ends early, is the original configuration.
    if [ "$(get present)" = 1 ] && [ "$bytes" != "$original_bytes" ]; then
        if write_value "$original_bytes" "$original"; then
            say "$var written back to '$original': the next boot uses the original configuration"
        else
            say "could not write $var back to '$original' now, the restore phase retries"
        fi
    fi
    finish "$verdict" "$reason"
    ;;
restore)
    original=$(get original) original_bytes=$(get original_bytes)
    value=$(read_value) || value="<unreadable>"
    bytes=$(read_bytes) || bytes="<unreadable>"
    # check proves the restored configuration only on the boot after this one.
    [ -r "$state/state.env" ] && put restore_boot_id "$(boot_id)"
    if [ ! -r "$state/state.env" ]; then
        finish fail "no recorded original value in $state: $var stays '$value', set it back by hand"
    elif [ "$(get present)" != 1 ]; then
        finish pass "the select phase changed nothing, $var is '$value'"
    elif [ "$bytes" = "$original_bytes" ]; then
        finish pass "$var is already the original '$original' (payload bytes '$bytes', the active phase writes it back)"
    elif write_value "$original_bytes" "$original"; then
        finish pass "$var '$value' -> '$original'"
    else
        finish fail "could not restore $var to '$original' ('$original_bytes'): the unit keeps '$value' ('$bytes')"
    fi
    ;;
check)
    original=$(get original) original_bytes=$(get original_bytes)
    value=$(read_value) || value="<unreadable>"
    bytes=$(read_bytes) || bytes="<unreadable>"
    now=none
    dt_nodes "$state/nodes.check" && now=$(dt_print "$state/nodes.check")
    say "device tree: $(get dt) before select, $now now"
    if [ ! -r "$state/state.env" ]; then
        finish fail "no recorded state in $state: $var is '$value', compare it with the unit's usual value"
    elif [ "$(get present)" != 1 ]; then
        finish pass "the select phase changed nothing, $var is '$value'"
    elif [ "$bytes" != "$original_bytes" ]; then
        # Last chance to leave the unit as it was found.
        write_value "$original_bytes" "$original" || true
        finish fail "$var was '$value' (payload bytes '$bytes') at this boot, not the original '$original' ('$original_bytes')"
    elif [ "$(get restore_boot_id)" = "$(boot_id)" ]; then
        finish fail "the board did not reboot after the restore phase (same boot_id $(boot_id)): this boot does not show the restored configuration"
    else
        # The compatible the token's configuration adds decides which configuration
        # booted; a node set that differs for another reason is printed as evidence.
        same=1
        if [ "$(get dt)" != none ] && ! dt_same "$state/nodes.select" "$state/nodes.check"; then
            same=0
            if [ -s "$state/nodes.select" ] && [ -s "$state/nodes.check" ]; then
                dt_only "$state/nodes.select" "$state/nodes.check" "this boot"
                dt_only "$state/nodes.check" "$state/nodes.select" "the boot before select"
            fi
        fi
        expected=$(dt_compatible "$expect") expected_before=$(get expect_before)
        say "nodes with compatible '$expect': ${expected_before:-none recorded} before select, $expected now"
        if [ -n "$expect" ] && [ "$expected" != "${expected_before:-0}" ]; then
            finish fail "$var is '$original' again but this boot has $expected nodes with compatible '$expect', not the ${expected_before:-0} booted before select: the selected configuration is still booted"
        elif [ -z "$expect" ] && [ "$same" = 0 ]; then
            finish fail "$var is '$original' again but the device tree ($now) is not the one booted before select ($(get dt))"
        elif [ "$same" = 0 ]; then
            say "warning: the node set ($now) differs from the $(get dt) before select in nodes other than '$expect' (listed above)"
            finish pass "$var restored to '$original' (payload bytes '$bytes'), $expected nodes with '$expect' as before the select phase, model '$(model)'"
        else
            finish pass "$var restored to '$original' (payload bytes '$bytes'), device tree $now and model '$(model)' as before the select phase"
        fi
    fi
    ;;
*)
    finish fail "unknown phase '$phase'"
    ;;
esac
end
"""
# Debian and CentOS native images ship an expired password. The template's
# first login answers the forced change (lava-test-plans
# include/boot_target/auto_login_commands.jinja2) with the current password and
# then the new one twice, ahead of the root command, so every login after a
# reset uses the new password (see reset_login).
NATIVE_NEW_PASSWORD = "Testkit-validation-42"
NATIVE_PASSWORD_CHANGE_PROMPTS = ("[Cc]urrent.*password", "[Nn]ew password", "Retype new password")
# For a suite that declares testkit.ostree_commit (see ostree_commit_variants),
# the controller pins the <image>-<machine>.rootfs.ostreecommit.tar.zst bundle
# that the flashed image's producer run published for the same distro and
# machine, stages it unchanged as a file below OSTREE_COMMIT_DIR (the OSTree
# hand-off binds /home/testkit-media) and sets the param to that path.
OSTREE_COMMIT_IMAGES = {"base": "qcom-multimedia-image", "proprietary": "qcom-multimedia-proprietary-image"}
OSTREE_COMMIT_DIR = "/home/testkit-media/ostree"
# Upgrade suites (see upgrade_declaration) receive the TO build's commit bundle
# and UEFI capsule as files below UPGRADE_DIR, apart from the flashed build's
# bundle. UPGRADE_CAPSULE_ARTIFACT, relative to the producer run prefix, is
# overridden by the capsule_artifact config key. An unpublished capsule leaves
# UPGRADE_CAPSULE at its default, the capsule the flashed image ships.
UPGRADE_DIR = "/home/testkit-media/upgrade"
UPGRADE_CAPSULE_ARTIFACT = "{distro}/{target}/firmware-qcom-capsule.cap"
UPGRADE_NO_TO = ("no producer run newer than the flashed run {from_ref}. Flash an older run with "
                 "nightly_run FROM, or pin both with FROM..TO")
# EFI_FIRMWARE_MANAGEMENT_CAPSULE_ID_GUID 6dcbd5ed-e82d-4c44-bda1-7194199ad92a, as stored.
EFI_FMP_CAPSULE_GUID = bytes.fromhex("edd5cb6d2de8444cbda17194199ad92a")
# Only this image profile boots OSTree (qcom-base + selinux + sota).
OSTREE_DISTRO = "qcom-distro-catchall"
OSTREE_IMAGE_REQUIRED = "OSTree suites need an OSTree (qcom-distro-catchall) image"
# A suite below VIDEO_SUITES_DIR that is not in STAGED_TOOL_SUITES opts in to
# staging through the YAML defaults of its parameters, see video_opt_ins. Its
# iris tool follows VIDEO_TOOL_USE, the runner prefers an installed
# iris_v4l2_test over the staged copy. The video media entry is staged as the
# file VIDEO_CLIPS_PATH.
VIDEO_SUITES_DIR = "Runner/suites/Multimedia/Video/"
VIDEO_TOOL_USE = dict(tool="iris_v4l2_test", override="APP", unset={""},
                      fallback_unset={"", "/home/testkit-media/tools/Lava_binaries"}, optional=False)
VIDEO_CLIPS_PATH = "/home/testkit-media/video_clips_iris.tar.gz"
# Suites that fall back to a staged tool when the image lacks it, from the
# test_binaries bundle or from the tool's own standalone file (see
# STANDALONE_TOOLS_DIR). Both are staged below /home/testkit-media/tools and each
# consumer receives the directory of its own tool as APP_FALLBACK_DIR, unless
# its override parameter or APP_FALLBACK_DIR already names a path. The listed
# unset values are YAML defaults that name the image or the staged path. An
# optional consumer is staged only when its YAML declares or consumes
# APP_FALLBACK_DIR, so older definitions keep their image-only behavior.
# Look a suite up with staged_tool_use.
STAGED_TOOL_SUITES = {
    "Runner/suites/Multimedia/Video/Video_V4L2_Runner": dict(
        tool="iris_v4l2_test", override="APP_PATH", unset={"", "/usr/bin/iris_v4l2_test"},
        fallback_unset={""}, optional=False),
    **{suite: VIDEO_TOOL_USE
       for suite in ("Runner/suites/Multimedia/Video/Video_Runtime_PM_Validation",
                     "Runner/suites/Multimedia/Video/Video_Driver_Rebind_Validation")},
    # Yocto images do not ship stressapptest. The runner prefers an installed
    # copy and an explicit BINARY over the staged one.
    **{suite: dict(tool="stressapptest", override="BINARY", unset={""}, fallback_unset={""}, optional=True)
       for suite in ("Runner/suites/Kernel/Stress/Stressapptest",
                     "Runner/suites/Kernel/Stress/Cache_Coherency_Stress")},
    # No image ships idregs-arm64 or tee-shm-reclaim, the operator builds them.
    # The runners prefer an explicit BINARY, then an installed copy, then the
    # staged one, and SKIP naming all three when none is found.
    **{suite: dict(tool="idregs-arm64", override="BINARY", unset={""}, fallback_unset={""}, optional=True)
       for suite in ("Runner/suites/Kernel/Baseport/CPU_ID_Register_Views_Validation",
                     "Runner/suites/Kernel/Baseport/CPU_Feature_Expectations_Validation",
                     "Runner/suites/Kernel/Baseport/CPU_Pointer_Auth_Keys_Validation",
                     "Runner/suites/Kernel/Baseport/CPU_SVE_SME_Consistency_Validation",
                     "Runner/suites/Virtualization/KVM/KVM_Guest_Pointer_Auth_Validation")},
    "Runner/suites/Kernel/Baseport/TEE_Memory_Reclaim_Validation": dict(
        tool="tee-shm-reclaim", override="BINARY", unset={""}, fallback_unset={""}, optional=True),
    # The operator hosts vkcube and sysMonApp as standalone ARM64 tools. The
    # runners prefer the path the job names, then the staged copy, then the
    # image. override may name several parameters, any of them set keeps the
    # job's own path.
    **{suite: dict(tool="vkcube", override="BINARY", unset={""}, fallback_unset={""}, optional=True)
       for suite in ("Runner/suites/Multimedia/Graphics/Vulkan_Vkcube_Validation",
                     "Runner/suites/Multimedia/Graphics/Vulkan_Vkcube_Stability",
                     "Runner/suites/Multimedia/Graphics/Vulkan_Vkcube_KPI")},
    **{suite: dict(tool="sysMonApp", override=("SYSMON_BIN", "SYSMON_DIR"), unset={""}, fallback_unset={""},
                   optional=True)
       for suite in ("Runner/suites/Multimedia/SysMonApp_Stress_Smoke",
                     "Runner/suites/Multimedia/SysMonApp_Stress_Validation",
                     "Runner/suites/Multimedia/SysMonApp_Stress_HVX_Validation",
                     "Runner/suites/Multimedia/SysMonApp_Stress_HMX_Validation",
                     "Runner/suites/Multimedia/SysMonApp_Stress_VTCM_Validation",
                     "Runner/suites/Multimedia/SysMonApp_Stress_Negative_Validation",
                     "Runner/suites/Multimedia/SysMonApp_Stress_Concurrency",
                     "Runner/suites/Multimedia/SysMonApp_Stress_Stability",
                     "Runner/suites/Multimedia/SysMonApp_Stress_KPI")},
}
STAGED_TOOLS = tuple(sorted({use["tool"] for use in (*STAGED_TOOL_SUITES.values(), VIDEO_TOOL_USE)}))
# A media_urls entry named after a staged tool is one standalone ARM64 ELF.
# It replaces the test_binaries lookup for that tool and is staged as a single
# file in this directory. Requests saved without such an entry keep using the
# bundle, so their reruns stage the same binary.
STANDALONE_TOOLS_DIR = "/home/testkit-media/tools/Kernel"
# Operator-built payload trees that no image ships, each hosted as one
# <name>.tar.gz media_urls entry whose members all sit below the top directory
# <name>/. LAVA extracts the archive once to PAYLOAD_ARCHIVES_DIR/<name>, and
# each consumer that leaves its own path parameters unset receives the
# extracted top directory as APP_FALLBACK_DIR. Like the optional staged tools,
# a consumer is staged only when its YAML declares or consumes APP_FALLBACK_DIR.
PAYLOAD_ARCHIVES_DIR = "/home/testkit-media"
PAYLOAD_ARCHIVE_SUITES = {
    **{suite: dict(archive="vk-gl-cts", override=("CTS_BINARY", "CTS_DIR"))
       for suite in ("Runner/suites/Multimedia/Graphics/Khronos_CTS_Mustpass",
                     "Runner/suites/Multimedia/Graphics/Khronos_CTS_Mustpass_Stability",
                     "Runner/suites/Multimedia/Graphics/Khronos_CTS_Mustpass_KPI")},
    **{suite: dict(archive="vulkan-examples", override=("EXAMPLES_DIR",))
       for suite in ("Runner/suites/Multimedia/Graphics/Vulkan_Sample_Benchmark_Functional_Validation",
                     "Runner/suites/Multimedia/Graphics/Vulkan_Sample_Benchmark_Stability",
                     "Runner/suites/Multimedia/Graphics/Vulkan_Sample_Benchmark_KPI")},
    **{suite: dict(archive="hexagon-sdk-examples", override=("SDK_EXAMPLES_DIR",))
       for suite in ("Runner/suites/Multimedia/Hexagon_SDK_Example_Validation",
                     "Runner/suites/Multimedia/Hexagon_SDK_Example_Concurrency",
                     "Runner/suites/Multimedia/Hexagon_SDK_Example_Stability",
                     "Runner/suites/Multimedia/Hexagon_SDK_Example_KPI",
                     "Runner/suites/Multimedia/Hexagon_SDK_QPrintf_Validation",
                     "Runner/suites/Multimedia/Hexagon_SDK_QPrintf_Concurrency",
                     "Runner/suites/Multimedia/Hexagon_SDK_QPrintf_Stability",
                     "Runner/suites/Multimedia/Hexagon_SDK_Profiling_Validation",
                     "Runner/suites/Multimedia/Hexagon_SDK_Profiling_Stability",
                     "Runner/suites/Multimedia/Hexagon_SDK_Profiling_KPI")},
    **{suite: dict(archive="fastrpc-cpz", override=("FASTRPC_TEST_BIN", "FASTRPC_TEST_SKEL_DIR"))
       for suite in ("Runner/suites/Multimedia/FastRPC_CPZ_Validation",
                     "Runner/suites/Multimedia/FastRPC_CPZ_Stability",
                     "Runner/suites/Multimedia/FastRPC_CPZ_KPI")},
}
PAYLOAD_ARCHIVES = tuple(sorted({use["archive"] for use in PAYLOAD_ARCHIVE_SUITES.values()}))
IMAGE_DISTROS = {profile: profile for profile in PREMERGE_PROFILES} | {
    "meta-qcom-main": "qcom-distro",
    "meta-qcom-lts-6.18": "qcom-distro_linux-qcom-6.18",
}
ROOTFS_BUILD_VALIDATION_PATH = "Runner/suites/System/Rootfs_Build_Validation/Rootfs_Build_Validation.yaml"
KERNEL_BUILD_VALIDATION_PATH = "Runner/suites/System/Kernel_Build_Validation/Kernel_Build_Validation.yaml"
FIRMWARE_BUILD_VALIDATION_PATH = "Runner/suites/System/Firmware_Build_Validation/Firmware_Build_Validation.yaml"
BUILD_IDENTITY_PARAMETERS = {
    ROOTFS_BUILD_VALIDATION_PATH: "EXPECTED_BUILD_ID",
    KERNEL_BUILD_VALIDATION_PATH: "EXPECTED_RELEASE",
    FIRMWARE_BUILD_VALIDATION_PATH: "EXPECTED_VERSION",
}
MAX_KERNEL_IMAGE_BYTES = 256 * 1024 * 1024
MAX_BUILD_METADATA_BYTES = 8 * 1024 * 1024
KERNEL_RELEASE_PATTERN = re.compile(rb"Linux version ([0-9][A-Za-z0-9.+_-]{0,254})[\s(]")
BUILD_ID_PATTERN = re.compile(r"\bBUILD_ID\s*=\s*[\"']?([1-9][0-9]*-[1-9][0-9]*)[\"']?")
# Reuse the trusted repository's inventory parser, independent of the launch directory.
sys.path.insert(1, str(ROOT / "scripts"))

import generate_test_inventory_html as inventory
from lava_pr_validation import API, APIError, GITHUB, LAVA, REPOSITORY, artifact_token_name, digest, github, lava, previous_request, save_json


def git(directory, *arguments):
    return subprocess.check_output(
        ["git", "-C", str(directory), *arguments], timeout=180,
        env=dict(os.environ, GIT_TERMINAL_PROMPT="0", GIT_CONFIG_NOSYSTEM="1"))


def snapshot(folder, pr, requested, validation=None):
    """Use git objects as data, never checkout hooks, submodules or PR executables."""
    repository = pr["head"]["repo"]["full_name"]
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
        raise ValueError("Invalid PR repository")
    sha = requested or pr["head"]["sha"]
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise ValueError("revision must be a full lowercase commit SHA")
    validation = validation or {}
    if validation.get("source_mode") not in {None, "base-plus-pr", "historical-head"}:
        raise ValueError("Unknown test source mode")
    merged = validation.get("source_mode") == "base-plus-pr"
    base_tip = validation["base_sha"] if merged else pr["base"]["sha"]
    tested_sha = validation["tested_sha"] if merged else sha
    if not all(re.fullmatch(r"[0-9a-f]{40}", value) for value in (base_tip, tested_sha)):
        raise ValueError("Base and tested revisions must be full commit SHAs")
    if merged and validation.get("tested_repository") != REPOSITORY:
        raise ValueError("Merge candidate must belong to the base repository")
    if not merged and (validation.get("tested_sha", sha) != sha or
                       validation.get("tested_repository", repository) != repository):
        raise ValueError("Historical or legacy source must match the requested PR revision")
    bare = folder / "source.git"
    bare.mkdir()
    git(bare, "init", "--bare")
    git(bare, "fetch", "--no-tags", f"https://github.com/{REPOSITORY}.git", base_tip)
    git(bare, "fetch", "--no-tags", f"https://github.com/{repository}.git", pr["head"]["sha"])
    git(bare, "merge-base", "--is-ancestor", sha, pr["head"]["sha"])
    if merged:
        git(bare, "fetch", "--no-tags", f"https://github.com/{REPOSITORY}.git", tested_sha)
        parents = git(bare, "show", "-s", "--format=%P", tested_sha).decode().split()
        if parents != [base_tip, sha]:
            raise ValueError("Saved merge candidate does not contain the exact base and PR head")
    base = git(bare, "merge-base", base_tip, sha).decode().strip()
    fields = git(bare, "diff", "--name-status", "-z", "--find-renames", base, sha).decode().split("\0")
    changed = []
    while fields and fields[0]:
        status = fields.pop(0)
        path = fields.pop(0)
        changed.append({"status": status, "path": path})
        if status.startswith(("R", "C")):
            changed.append({"status": status, "path": fields.pop(0)})
    destination = folder / "source"
    destination.mkdir()
    with tarfile.open(fileobj=io.BytesIO(git(bare, "archive", tested_sha))) as archive:
        for member in archive:
            path = PurePosixPath(member.name)
            if path.is_absolute() or ".." in path.parts:
                raise ValueError("Unsafe path in PR archive")
            # No symlink traversal, executable installation or git filters.
            if not member.isfile():
                continue
            if member.size > 16 * 1024 * 1024:
                raise ValueError(f"Oversized PR file: {path}")
            target = destination.joinpath(*path.parts)
            if not target.resolve().is_relative_to(destination.resolve()):
                raise ValueError("PR archive path escaped the snapshot directory")
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(archive.extractfile(member).read())
    return destination, sha, base, changed, repository


class ArtifactUnavailable(ValueError):
    """A published object is missing, not an authentication or service failure."""


class TargetUnavailable(ValueError):
    """The pinned plans cannot render this board. Skip it and keep the other boards."""


def check_download(url, access=None, download_path=None, max_bytes=4 * 1024 ** 3):
    """Probe access, or download a bounded artifact for hashing without retaining secrets."""
    parsed = urlsplit(url)
    public = (parsed.hostname == "github.com" and
              parsed.path.startswith(f"/{REPOSITORY}/releases/download/"))
    if (parsed.scheme != "https" or parsed.username or parsed.password or
            parsed.port not in {None, 443} or parsed.fragment or
            (parsed.hostname != "qli-prod-artifacts.qualcomm.com" and not public)):
        raise ValueError("Artifact URL is outside the configured HTTPS artifact service")
    if parsed.query:
        # Configured and pinned URLs are token-authenticated object URLs. A
        # query string would carry a pre-signed S3/CDN credential, refuse it.
        raise ValueError(f"Artifact URL must be a token-authenticated object URL, not a pre-signed URL: {parsed.path}")
    access = {} if access is None else access
    headers = {}
    if not public:
        if "qli_token" not in access:
            token = os.environ.get("QLI_S3_TOKEN") or os.environ.get("QLI_ARTIFACT_TOKEN", "")
            if not token:
                # This endpoint returns only the authenticated user's token.
                # Use it in memory for preflight, never in a manifest or job YAML.
                record = lava().get(f"/api/v0.2/remote-artifact-tokens/{artifact_token_name()}/")
                token = record.get("token")
            access["qli_token"] = token
        if not isinstance(access["qli_token"], str) or not access["qli_token"] or any(
                char in access["qli_token"] for char in "\r\n"):
            raise ValueError("QLI artifact authentication is unavailable")
        headers["QLIAuthorization"] = access["qli_token"]
    if download_path is not None:
        headers["Accept-Encoding"] = "identity"
    origin = parsed.hostname
    # The QLI gateway exposes both the object URL and its /download/ route.
    object_path = parsed.path[9:] if parsed.path.startswith("/download/") else parsed.path
    bucket, separator, object_key = object_path.lstrip("/").partition("/")
    cdn_host = None
    visited = set()
    deadline = time.monotonic() + (600 if download_path is not None else 120)
    for redirect in range(5):
        if url in visited:
            raise ValueError(f"Artifact redirect loop: {parsed.path}")
        visited.add(url)
        try:
            for attempt in range(3):
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise RuntimeError(f"Artifact access deadline expired: {parsed.path}")
                try:
                    response = requests.get(url, headers=headers, stream=True, allow_redirects=False,
                                            timeout=(min(15, remaining), min(45, remaining)))
                except requests.RequestException:
                    if attempt == 2:
                        raise
                else:
                    if response.status_code not in {429, 500, 502, 503, 504} or attempt == 2:
                        break
                    response.close()
                time.sleep(min(2 ** attempt, max(0, deadline - time.monotonic())))
            with response:
                if response.status_code in {301, 302, 303, 307, 308}:
                    location = response.headers.get("Location", "")
                    if not location or any(ord(char) < 33 for char in location):
                        raise ValueError(f"Artifact redirect has no valid Location: {parsed.path}")
                    destination_url = urljoin(url, location)
                    destination = urlsplit(destination_url)
                    if (destination.scheme != "https" or destination.username or destination.password or
                            destination.port not in {None, 443} or destination.fragment):
                        raise ValueError(f"Artifact redirect requires a plain HTTPS destination: {parsed.path}")
                    if public:
                        if destination.hostname not in {
                                "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"}:
                            raise ValueError("Audio release redirect left the public GitHub artifact hosts")
                    else:
                        # QLI can serve an object through S3 or CloudFront. Trust
                        # the gateway's CDN choice, never a host chosen by a CDN.
                        endpoint = r"s3(?:[.-](?:dualstack\.)?[a-z0-9-]+)?\.amazonaws\.com"
                        virtual = re.fullmatch(re.escape(bucket) + r"\." + endpoint, destination.hostname or "")
                        path_style = re.fullmatch(endpoint, destination.hostname or "")
                        cloudfront = re.fullmatch(r"[a-z0-9-]+\.cloudfront\.net", destination.hostname or "")
                        same_origin = (destination.hostname == origin and
                                       destination.path in {object_path, "/download" + object_path})
                        same_s3 = ((virtual and destination.path == "/" + object_key) or
                                   (path_style and destination.path == object_path))
                        same_cdn = (cloudfront and destination.path in {object_path, "/" + object_key} and
                                    (urlsplit(url).hostname == origin or destination.hostname == cdn_host))
                        if not separator or not (same_origin or same_s3 or same_cdn):
                            raise ValueError(f"Artifact redirect left the configured object: {parsed.path}, "
                                             f"destination host {destination.hostname or 'missing'}")
                        if same_cdn:
                            cdn_host = destination.hostname
                        if destination.hostname != origin:
                            # The redirected URL carries any required signature.
                            # Never forward QLI credentials outside its gateway.
                            headers = {"Accept-Encoding": "identity"} if download_path is not None else {}
                    # Once credentials are removed, a later redirect cannot add them back.
                    print(f"Artifact redirect HTTP {response.status_code}: {urlsplit(url).hostname} -> {destination.hostname}")
                    url = destination_url
                    continue
                if response.status_code not in (200, 206):
                    if response.status_code in (401, 403):
                        raise RuntimeError(f"Artifact access denied: {parsed.path}, HTTP {response.status_code}")
                    if response.status_code in (404, 410):
                        raise ArtifactUnavailable(f"Required artifact unavailable: {parsed.path}, HTTP {response.status_code}")
                    raise ValueError(f"Required artifact unavailable: {parsed.path}, HTTP {response.status_code}")
                if "text/html" in response.headers.get("Content-Type", "").lower():
                    raise ValueError(f"Artifact service returned an HTML page: {parsed.path}")
                if download_path is not None:
                    if response.status_code != 200 or response.headers.get("Content-Encoding", "identity") != "identity":
                        raise ValueError(f"Media download requires a complete, unencoded response: {parsed.path}")
                    checksum = hashlib.sha256()
                    size = 0
                    with open(download_path, "wb") as output:
                        for chunk in response.iter_content(chunk_size=1024 * 1024):
                            size += len(chunk)
                            if size > max_bytes or time.monotonic() > deadline:
                                raise ValueError(f"Artifact download exceeds the configured size or 10 minute limit: "
                                                 f"{parsed.path}")
                            output.write(chunk)
                            checksum.update(chunk)
                    length = response.headers.get("Content-Length")
                    if not size or (length is not None and size != int(length)):
                        raise ValueError(f"Empty or incomplete media download: {parsed.path}")
                    return dict(sha256sum=checksum.hexdigest(), bytes=size)
                if not next(response.iter_content(chunk_size=1), b""):
                    raise ValueError(f"Artifact service returned an empty file: {parsed.path}")
                print(f"Artifact access verified: {parsed.path}")
                return
        except requests.RequestException:
            raise RuntimeError(f"Artifact access check failed for {parsed.path}, connection or TLS error") from None
    raise ValueError(f"Too many redirects checking artifact: {parsed.path}")


def arm64_elf_executable(header):
    """Inspect ELF metadata, never execute a downloaded tool on the controller."""
    # ELF64 little-endian, ET_EXEC or ET_DYN, EM_AARCH64. All selected boards are ARM64.
    return (len(header) == 64 and header[:7] == b"\x7fELF\x02\x01\x01" and
            header[16:18] in {b"\x02\x00", b"\x03\x00"} and header[18:20] == b"\xb7\x00")


def standalone_tool_names(media_urls):
    """Return the staged tools a request fetches as standalone files."""
    # Requests saved before a tool had its own URL keep the bundle on reruns.
    return tuple(tool for tool in STAGED_TOOLS if media_urls.get(tool))


def standalone_tool(name, url, pinned, access, dispatcher_access):
    """Pin one standalone tool binary, staged as a file in STANDALONE_TOOLS_DIR."""
    try:
        if dispatcher_access is not access and dispatcher_access.get("qli_token") != access.get("qli_token"):
            check_download(url, dispatcher_access)
        with tempfile.TemporaryDirectory(prefix="testkit-tool-") as temporary:
            path = Path(temporary) / name
            metadata = check_download(url, access, download_path=path)
            with open(path, "rb") as binary:
                header = binary.read(64)
    except (ValueError, RuntimeError, OSError) as error:
        print(f"Staged tool unavailable: {name}, download failed from {url}")
        raise ValueError(f"Cannot download standalone {name} from {url}: {error}") from None
    if not arm64_elf_executable(header):
        if header[:4] != b"\x7fELF":
            found = "not an ELF file"
        elif len(header) < 64:
            found = f"a truncated ELF of {len(header)} bytes"
        else:
            found = (f"ELF class {header[4]}, data {header[5]}, type 0x{header[16:18][::-1].hex()}, "
                     f"machine 0x{header[18:20][::-1].hex()}")
        print(f"Staged tool unavailable: {name}, {url} is {found}")
        raise ValueError(f"Standalone {name} at {url} is not an ARM64 ELF executable ({found})")
    metadata.update(url=url, tools={name: STANDALONE_TOOLS_DIR})
    # The URL, size and SHA256 pin the binary for reruns.
    if pinned and any(metadata.get(key) != value for key, value in pinned.items()):
        raise ValueError(f"Standalone {name} at {url} changed since the original attempt, start a new workflow run")
    print(f"Staged tool: {name} at {url}")
    print(f"Media verified: {name}, {metadata['bytes']} bytes, SHA256 {metadata['sha256sum']}")
    return metadata


def kernel_release_from_image(image_path):
    """Read UTS_RELEASE from the selected build's published arm64 Image."""
    opener = gzip.open if str(image_path).endswith(".gz") else open
    matches = set()
    tail = b""
    total = 0
    deadline = time.monotonic() + 90
    with opener(image_path, "rb") as image:
        while True:
            chunk = image.read(1024 * 1024)
            if not chunk:
                break
            total += len(chunk)
            if total > MAX_KERNEL_IMAGE_BYTES:
                raise ValueError("Expanded kernel Image exceeds the 256 MiB scan limit")
            if time.monotonic() > deadline:
                raise ValueError("Kernel Image scan exceeds the 90 second limit")
            data = tail + chunk
            matches.update(match.group(1).decode("ascii")
                           for match in KERNEL_RELEASE_PATTERN.finditer(data))
            if len(matches) > 1:
                raise ValueError("Published kernel image contains conflicting release banners")
            tail = data[-512:]
    if not matches:
        raise ValueError("Published kernel image does not contain a Linux version banner")
    return matches.pop()


def published_build_id(kas_build_path, expected_build_id):
    """Read and verify the build ID in the selected build's published KAS config."""
    with open(kas_build_path, encoding="utf-8") as build_file:
        document = yaml.safe_load(build_file)
    if not isinstance(document, dict):
        raise ValueError("Published kas-build.yml is not a YAML mapping")

    headers = []
    pending = [document]
    visited = set()
    while pending:
        value = pending.pop()
        if isinstance(value, dict):
            identity = id(value)
            if identity in visited:
                continue
            visited.add(identity)
            local_headers = value.get("local_conf_header")
            if isinstance(local_headers, dict) and isinstance(local_headers.get("build-id"), str):
                headers.append(local_headers["build-id"])
            pending.extend(value.values())
        elif isinstance(value, list):
            identity = id(value)
            if identity in visited:
                continue
            visited.add(identity)
            pending.extend(value)

    matches = {match for header in headers for match in BUILD_ID_PATTERN.findall(header)}
    if matches != {expected_build_id}:
        raise ValueError("Published kas-build.yml does not confirm the selected run and attempt build ID")
    return expected_build_id


def build_identity_metadata(build, config, distro, target, required_paths, access, native=False):
    """Derive only independent expectations exported by the selected image build."""
    record = {"parameters": {}, "provenance": {}, "unavailable": {}}
    rootfs_path = ROOTFS_BUILD_VALIDATION_PATH
    kernel_path = KERNEL_BUILD_VALIDATION_PATH
    firmware_path = FIRMWARE_BUILD_VALIDATION_PATH
    required_paths = set(required_paths)
    # A board missing from the newest run is deployed from an older run's
    # images. Its expectations must come from that run, not the newest one.
    origin = build.get("fallbacks", {}).get(target) or build
    prefix = build.get("prefixes", {}).get(target, build.get("prefix", ""))
    repository = build.get("repository", config["artifact_repository"])
    revision = origin.get("sha") or origin.get("revision", "")
    build_reference = f"{origin.get('id', '')}-{origin.get('attempt', '')}"
    source = f"{repository}@{revision}" if revision else repository

    if rootfs_path in required_paths:
        if native:
            record["unavailable"][rootfs_path] = (
                "The selected native distro build does not publish the Yocto kas-build.yml identity metadata"
            )
        elif not re.fullmatch(r"[1-9][0-9]*-[1-9][0-9]*", build_reference):
            record["unavailable"][rootfs_path] = "The selected build has no valid run and attempt identity"
        else:
            kas_build_url = f"{prefix}{distro}/{target}/kas-build.yml"
            try:
                with tempfile.TemporaryDirectory(prefix="testkit-build-identity-") as temporary:
                    metadata_path = Path(temporary) / "kas-build.yml"
                    artifact = check_download(kas_build_url, access, download_path=metadata_path,
                                              max_bytes=MAX_BUILD_METADATA_BYTES)
                    try:
                        build_id = published_build_id(metadata_path, build_reference)
                    except (OSError, ValueError, yaml.YAMLError) as error:
                        record["unavailable"][rootfs_path] = f"Published build identity is not verifiable: {error}"
                    else:
                        record["parameters"][rootfs_path] = {"EXPECTED_BUILD_ID": build_id}
                        record["provenance"][rootfs_path] = {
                            "EXPECTED_BUILD_ID": f"{source}, {distro}/{target}/kas-build.yml, "
                                                 f"SHA-256 {artifact['sha256sum']}"
                        }
            except ArtifactUnavailable as error:
                record["unavailable"][rootfs_path] = f"Cannot verify published build identity: {error}"

    if kernel_path in required_paths:
        if native:
            record["unavailable"][kernel_path] = (
                "The selected native distro build does not publish a kernel Image through the Yocto artifact path"
            )
        else:
            image_urls = [prefix + f"{distro}/{target}/Image",
                          prefix + f"{distro}/{target}/Image.gz"]
            release = None
            provenance = None
            failures = []
            for image_url in image_urls:
                image_name = PurePosixPath(urlsplit(image_url).path).name
                try:
                    with tempfile.TemporaryDirectory(prefix="testkit-kernel-identity-") as temporary:
                        image_path = Path(temporary) / image_name
                        artifact = check_download(image_url, access, download_path=image_path,
                                                  max_bytes=MAX_KERNEL_IMAGE_BYTES)
                        try:
                            release = kernel_release_from_image(image_path)
                        except (EOFError, OSError, ValueError) as error:
                            failures.append(f"{image_name}: {error}")
                            continue
                        provenance = (f"{source}, {distro}/{target}/{image_name}, "
                                      f"SHA-256 {artifact['sha256sum']}")
                        break
                except ArtifactUnavailable as error:
                    failures.append(f"{image_name}: {error}")
            if release:
                record["parameters"][kernel_path] = {"EXPECTED_RELEASE": release}
                record["provenance"][kernel_path] = {"EXPECTED_RELEASE": provenance}
            else:
                detail = ", ".join(failures)
                record["unavailable"][kernel_path] = (
                    "The selected build did not provide a verifiable kernel Image banner" +
                    (f" ({detail})" if detail else "")
                )

    if firmware_path in required_paths:
        record["unavailable"][firmware_path] = (
            "The selected build artifacts do not publish an independent SMBIOS BIOS version. "
            "Do not infer the expected value from the running device."
        )
    return record


def apply_build_identity_parameters(jobs, identity):
    """Use selected-build identity unless the job explicitly overrides it."""
    outcomes = []
    for job in jobs.values():
        for definition in entries(job):
            path = definition.get("path")
            generated = identity.get("parameters", {}).get(path, {})
            if not generated:
                continue
            field = "params" if "params" in definition or "parameters" not in definition else "parameters"
            parameters = definition.get(field)
            if parameters is None:
                parameters = {}
            if not isinstance(parameters, dict):
                raise ValueError(f"Invalid identity parameters for {path}")
            # An explicit selection's params mapping is reused for every target
            # and variant. Populate a copy so one target's derived value is not
            # carried into the next target as an explicit expectation.
            parameters = dict(parameters)
            definition[field] = parameters
            for name, value in generated.items():
                current = parameters.get(name)
                if current not in (None, ""):
                    outcomes.append({"definition": definition.get("name", path), "path": path,
                                     "parameter": name, "value": current,
                                     "source": "explicit selection", "status": "preserved"})
                else:
                    parameters[name] = value
                    outcomes.append({"definition": definition.get("name", path), "path": path,
                                     "parameter": name, "value": value,
                                     "source": identity.get("provenance", {}).get(path, {}).get(name,
                                                                                              "selected image build"),
                                     "status": "populated"})
    return outcomes


def build_identity_paths_needed(jobs):
    """Find selected identity tests without an explicit job-level expectation."""
    needed = set()
    for job in jobs.values():
        for definition in entries(job):
            path = definition.get("path")
            parameter = BUILD_IDENTITY_PARAMETERS.get(path)
            if not parameter:
                continue
            field = "params" if "params" in definition or "parameters" not in definition else "parameters"
            values = definition.get(field) or {}
            if not isinstance(values, dict):
                raise ValueError(f"Invalid identity parameters for {path}")
            if values.get(parameter) not in (None, ""):
                continue
            needed.add(path)
    return sorted(needed)


def media_asset(name, urls, saved, cache, access, dispatcher_access):
    """Inspect each required bundle once, pin its content and retain only metadata."""
    if name not in cache:
        url = None
        try:
            pinned = (saved or {}).get(name)
            url = pinned["url"] if pinned else urls.get(name)
            if not url:
                raise ValueError(f"No {name} media bundle is pinned for this request, start a new workflow run")
            if name in STAGED_TOOLS:
                cache[name] = standalone_tool(name, url, pinned, access, dispatcher_access)
                return cache[name]
            if name.startswith("ostree_commit:"):
                cache[name] = ostree_commit_asset(name, url, pinned, access, dispatcher_access)
                return cache[name]
            if name.startswith("upgrade_capsule:"):
                cache[name] = capsule_asset(name, url, pinned, access, dispatcher_access)
                return cache[name]
            if dispatcher_access is not access and dispatcher_access.get("qli_token") != access.get("qli_token"):
                check_download(url, dispatcher_access)
            with tempfile.TemporaryDirectory(prefix="testkit-media-") as temporary:
                archive_path = Path(temporary) / "media.tar.gz"
                metadata = check_download(url, access, download_path=archive_path)
                expanded = 0
                files = 0
                wav_parents = set()
                entries_seen = {}
                tools = defaultdict(list)
                models = {}
                tops = set()
                elves = []
                # Payload trees such as the CTS data are larger than the media packs.
                inspect_minutes = 5 if name in PAYLOAD_ARCHIVES else 2
                deadline = time.monotonic() + 60 * inspect_minutes
                with gzip.open(archive_path, "rb") as payload:
                    with tarfile.open(fileobj=payload, mode="r|") as archive:
                        for count, member in enumerate(archive, start=1):
                            path = PurePosixPath(member.name)
                            if (path.is_absolute() or ".." in path.parts or "\\" in member.name or
                                    not (member.isfile() or member.isdir()) or member.mode & 0o7000 or member.issparse()):
                                raise ValueError(f"Unsafe entry in {name} media archive")
                            # A later entry with the same path replaces the earlier
                            # file on extraction, e.g. an inspected ARM64 tool.
                            entry = path.as_posix()
                            if entry in entries_seen and (member.isfile() or entries_seen[entry]):
                                raise ValueError(f"{name} media archive entry {entry} occurs more than once")
                            entries_seen[entry] = entries_seen.get(entry, False) or member.isfile()
                            expanded += member.size
                            if count > 100000 or expanded > 16 * 1024 ** 3 or time.monotonic() > deadline:
                                raise ValueError(f"{name} archive exceeds inspection limits "
                                                 f"(100000 entries, 16 GiB, {inspect_minutes} minutes)")
                            if name in PAYLOAD_ARCHIVES:
                                # Every member sits below the one top directory
                                # the consumers receive as APP_FALLBACK_DIR.
                                # A leading "./" directory entry names the root itself.
                                if len(path.parts) > 1 or (path.parts and member.isdir()):
                                    tops.add(path.parts[0])
                                elif path.parts:
                                    tops.add(f"{entry} (a file at the archive root)")
                                if (member.isfile() and member.size >= 64 and
                                        arm64_elf_executable(archive.extractfile(member).read(64))):
                                    elves.append(entry)
                            if member.isfile() and member.size:
                                files += 1
                                if path.suffix.lower() == ".wav":
                                    wav_parents.add(path.parent.as_posix())
                                if name == "aiml" and path.suffix == ".tflite":
                                    models.setdefault(path.name, []).append(path.as_posix())
                                if name == "test_binaries" and path.name in STAGED_TOOLS:
                                    arm64 = arm64_elf_executable(archive.extractfile(member).read(64))
                                    tools[path.name].append((path.as_posix(), arm64))
                    # Read the gzip trailer too, otherwise a damaged CRC can go
                    # unnoticed when tar stops at its earlier end-of-archive marker.
                    while payload.read(1024 * 1024):
                        if payload.tell() > 16 * 1024 ** 3 or time.monotonic() > deadline:
                            raise ValueError(f"{name} archive exceeds inspection size or time limits")
                if not files:
                    raise ValueError(f"{name} media archive contains no nonempty files")
                metadata.update(url=url, expanded_bytes=expanded)
                if name == "audio":
                    # AudioPlayback discovers WAVs only in the selected directory.
                    if len(wav_parents) != 1:
                        raise ValueError("Audio archive must contain one directory of WAV clips")
                    directory = wav_parents.pop()
                    if not re.fullmatch(r"[A-Za-z0-9_./-]+", directory):
                        raise ValueError("Audio archive directory is not a portable shell path")
                    metadata["directory"] = str(PurePosixPath("/home/testkit-media/audio") / directory)
                elif name == "test_binaries":
                    # Record each tool present as exactly one ARM64 ELF at a portable
                    # path. stage_media rejects the bundle for a consumer whose tool
                    # is missing, so one consumer does not require every tool.
                    metadata["tools"] = {}
                    for tool in STAGED_TOOLS:
                        found = [entry for entry, arm64 in tools[tool] if arm64]
                        if len(found) == 1 and re.fullmatch(r"[A-Za-z0-9_./-]+", found[0]):
                            metadata["tools"][tool] = str(PurePosixPath("/home/testkit-media/tools") /
                                                          PurePosixPath(found[0]).parent)
                            print(f"Staged tool: {tool} at {found[0]}")
                        else:
                            print(f"Staged tool unavailable: {tool}, {len(found)} ARM64 ELF of "
                                  f"{len(tools[tool])} entries: {', '.join(entry for entry, _ in tools[tool]) or 'none'}")
                    if "iris_v4l2_test" in metadata["tools"]:
                        # Earlier requests pinned the video tool directory under this key.
                        metadata["directory"] = metadata["tools"]["iris_v4l2_test"]
                elif name in PAYLOAD_ARCHIVES:
                    if tops != {name}:
                        found = ", ".join(sorted(tops)) or "no entries"
                        raise ValueError(f"{name} payload archive at {url} must hold every entry below one top "
                                         f"directory {name}/, found {found}")
                    if not elves:
                        raise ValueError(f"{name} payload archive at {url} contains no ARM64 ELF executable")
                    metadata["directory"] = str(PurePosixPath(PAYLOAD_ARCHIVES_DIR) / name / name)
                    shown = ", ".join(sorted(elves)[:20]) + (f" and {len(elves) - 20} more" if len(elves) > 20 else "")
                    print(f"Staged payload: {name} at {metadata['directory']}, ARM64 ELF: {shown}")
                elif name == "aiml":
                    # Definitions name their graph by file name, so each name
                    # must resolve to exactly one staged path.
                    if not models:
                        raise ValueError("AI/ML archive contains no .tflite graphs")
                    for model, paths in models.items():
                        if len(paths) != 1 or not re.fullmatch(r"[A-Za-z0-9_./-]+", paths[0]):
                            raise ValueError(f"AI/ML archive graph {model} is ambiguous or not a portable shell path")
                    metadata["models"] = {model: str(PurePosixPath("/home/testkit-media/aiml") / paths[0])
                                          for model, paths in sorted(models.items())}
                # The URL, size and SHA256 pin the content. Derived fields added by a
                # later controller, such as staged tools, must not invalidate a pin.
                if pinned and any(metadata.get(key) != value for key, value in pinned.items()):
                    raise ValueError(f"{name} media changed since the original attempt, start a new workflow run")
                print(f"Media verified: {name}, {metadata['bytes']} bytes, SHA256 {metadata['sha256sum']}")
                if name == "aiml":
                    print(f"AI/ML graphs: {', '.join(metadata['models'])}")
                cache[name] = metadata
        except (ValueError, RuntimeError, OSError, tarfile.TarError, EOFError, zlib.error) as error:
            # Avoid retrying a bad bundle for every board or image variant.
            # Keep ArtifactUnavailable, a missing object excludes only its board.
            if name in PAYLOAD_ARCHIVES and url and url not in str(error):
                # stage_media fails preparation for the consumers, name the object.
                wrapped = ArtifactUnavailable if isinstance(error, ArtifactUnavailable) else ValueError
                error = wrapped(f"Cannot stage the {name} payload from {url}: {error}")
            cache[name] = error if isinstance(error, ArtifactUnavailable) else str(error)
    if isinstance(cache[name], ArtifactUnavailable):
        raise ArtifactUnavailable(str(cache[name]))
    if isinstance(cache[name], str):
        raise ValueError(cache[name])
    return cache[name]


def ostree_commit_url(build, distro, target, variant):
    """The commit bundle the flashed image's producer published for this distro and machine."""
    prefix = build.get("prefixes", {}).get(target, build.get("prefix", ""))
    return prefix + f"{distro}/{target}/{OSTREE_COMMIT_IMAGES[variant]}-{target}.rootfs.ostreecommit.tar.zst"


def producer_job_reference(build, target):
    """Name the producer run and board job whose published files a target uses."""
    run = build.get("fallbacks", {}).get(target) or build
    job = build.get("image_jobs", {}).get(target)
    reference = f"producer run {run.get('id')}-{run.get('attempt')}"
    if job and run.get("url"):
        return f"{reference}, job {run['url']}/job/{job}"
    return reference + (f", {run['url']}" if run.get("url") else "")


def ostree_commit_asset(name, url, pinned, access, dispatcher_access):
    """Pin one OSTree commit bundle: download it once, inspect the repository, retain only metadata."""
    target = name.split(":")[1]
    if dispatcher_access is not access and dispatcher_access.get("qli_token") != access.get("qli_token"):
        check_download(url, dispatcher_access)
    with tempfile.TemporaryDirectory(prefix="testkit-ostree-") as temporary:
        archive_path = Path(temporary) / "commit.tar.zst"
        metadata = check_download(url, access, download_path=archive_path)
        metadata.update(url=url, **inspect_ostree_commit(archive_path, name, target))
    if pinned and any(metadata.get(key) != value for key, value in pinned.items()):
        raise ValueError(f"{name} bundle changed since the original attempt, start a new workflow run")
    print(f"Media verified: {name}, {metadata['bytes']} bytes, SHA256 {metadata['sha256sum']}, "
          f"ref {metadata['ref']} -> {metadata['checksum']}")
    return metadata


def capsule_asset(name, url, pinned, access, dispatcher_access):
    """Pin one UEFI capsule: download it once, check its FMP capsule header, retain only metadata."""
    if dispatcher_access is not access and dispatcher_access.get("qli_token") != access.get("qli_token"):
        check_download(url, dispatcher_access)
    with tempfile.TemporaryDirectory(prefix="testkit-capsule-") as temporary:
        path = Path(temporary) / "capsule.cap"
        metadata = check_download(url, access, download_path=path)
        with path.open("rb") as capsule:
            header = capsule.read(28)
        size = path.stat().st_size
    # EFI_CAPSULE_HEADER: CapsuleGuid, HeaderSize, Flags, CapsuleImageSize.
    if len(header) < 28 or header[:16] != EFI_FMP_CAPSULE_GUID:
        raise ValueError(f"{name} is not a UEFI firmware management capsule")
    header_size, _, image_size = (int.from_bytes(header[offset:offset + 4], "little") for offset in (16, 20, 24))
    if image_size != size or not 28 <= header_size < size:
        raise ValueError(f"{name} capsule header gives {image_size} bytes, header {header_size}, file has {size}")
    metadata.update(url=url)
    if pinned and any(metadata.get(key) != value for key, value in pinned.items()):
        raise ValueError(f"{name} capsule changed since the original attempt, start a new workflow run")
    print(f"Media verified: {name}, {metadata['bytes']} bytes, SHA256 {metadata['sha256sum']}")
    return metadata


def inspect_ostree_commit(path, name, target):
    """Read the refs and commit objects of a tarred OSTree repository without extracting it."""
    try:
        process = subprocess.Popen(["zstd", "-dcq", "--", str(path)], stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE)
    except OSError:
        raise ValueError(f"{name}: zstd is required on the controller to inspect OSTree commit bundles") from None
    refs, commits, config = {}, set(), b""
    expanded = 0
    deadline = time.monotonic() + 300
    try:
        with tarfile.open(fileobj=process.stdout, mode="r|") as archive:
            for count, member in enumerate(archive, start=1):
                entry = PurePosixPath(member.name)
                if (entry.is_absolute() or ".." in entry.parts or "\\" in member.name or
                        not (member.isfile() or member.isdir()) or member.mode & 0o7000 or member.issparse()):
                    raise ValueError(f"Unsafe entry in {name} bundle: {member.name}")
                expanded += member.size
                if count > 1000000 or expanded > 16 * 1024 ** 3 or time.monotonic() > deadline:
                    raise ValueError(f"{name} bundle exceeds inspection limits (1000000 entries, 16 GiB, 5 minutes)")
                parts = entry.parts
                if not member.isfile():
                    continue
                if parts == ("config",):
                    config = archive.extractfile(member).read(65536)
                elif parts[:2] == ("refs", "heads") and len(parts) > 2:
                    value = archive.extractfile(member).read(129).decode("ascii", "replace").strip()
                    refs["/".join(parts[2:])] = value
                elif (len(parts) == 3 and parts[0] == "objects" and re.fullmatch(r"[0-9a-f]{2}", parts[1]) and
                      re.fullmatch(r"[0-9a-f]{62}\.commit", parts[2])):
                    commits.add(parts[1] + parts[2][:62])
        # Read to the end so zstd verifies the whole frame and its checksum.
        while process.stdout.read(1024 * 1024):
            if time.monotonic() > deadline:
                raise ValueError(f"{name} bundle exceeds the 5 minute inspection limit")
    finally:
        process.stdout.close()
        try:
            process.wait(timeout=60)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
    if process.returncode != 0:
        detail = process.stderr.read(500).decode("utf-8", "replace").strip()
        raise ValueError(f"{name} bundle is not a valid zstd stream: {detail or f'exit {process.returncode}'}")
    process.stderr.close()
    mode = re.search(rb"^mode\s*=\s*(\S+)", config, re.MULTILINE)
    if not mode or mode.group(1) not in {b"archive-z2", b"archive"}:
        raise ValueError(f"{name} bundle is not an archive-mode OSTree repository (config mode "
                         f"{mode.group(1).decode('ascii', 'replace') if mode else 'missing'})")
    for ref, checksum in sorted(refs.items()):
        if not re.fullmatch(r"[0-9a-f]{64}", checksum):
            raise ValueError(f"{name} bundle ref {ref} holds {checksum!r}, not a commit checksum")
        if checksum not in commits:
            raise ValueError(f"{name} bundle ref {ref} names commit {checksum}, which the bundle lacks")
    # The build commits one branch, OSTREE_BRANCHNAME, the machine name by
    # default (meta-updater sota.bbclass). The suites get only the bundle path
    # and use its only ref, so a bundle with several refs is refused here.
    if len(refs) != 1:
        raise ValueError(f"{name} bundle has refs {', '.join(sorted(refs)) or 'none'}, "
                         f"expected the one OSTREE_BRANCHNAME ref (by default {target})")
    (ref,) = refs
    return dict(ref=ref, checksum=refs[ref], refs=dict(sorted(refs.items())),
                commits=len(commits), expanded_bytes=expanded)


def yaml_parameter_use(document, parameter):
    """Return whether a definition declares a parameter and whether its steps expand it."""
    return (parameter in (document.get("params") or {}),
            any(re.search(r"\$\{?" + parameter + r"\b", step) for step in document["run"]["steps"]))


def video_opt_ins(suite, document):
    """Map each staging parameter an unlisted video suite opts in to onto whether run.steps passes it."""
    # Only video suites opt in by declaration, APP_FALLBACK_DIR elsewhere does
    # not say which tool the suite needs. A declared but empty clip parameter
    # does not say the suite wants the iris clips either, it may take its own.
    if suite in STAGED_TOOL_SUITES or not suite.startswith(VIDEO_SUITES_DIR):
        return {}
    declared = document.get("params") or {}
    defaults = {key: "" if value is None else str(value).rstrip("/") for key, value in declared.items()}
    opted = [key for key in ("STREAMS", "CLIPS_TAR") if defaults.get(key) == VIDEO_CLIPS_PATH]
    if "APP" in declared and defaults.get("APP_FALLBACK_DIR", "").endswith("/Lava_binaries"):
        opted.append("APP_FALLBACK_DIR")
    return {key: yaml_parameter_use(document, key)[1] for key in opted}


def staged_tool_use(suite, document):
    """Return the staged tool rules of a suite directory, None when it takes no staged tool."""
    use = STAGED_TOOL_SUITES.get(suite)
    if use is None and video_opt_ins(suite, document).get("APP_FALLBACK_DIR"):
        use = VIDEO_TOOL_USE
    return use


def override_parameters(use):
    """Return the parameters through which a job names its own copy of a staged tool or payload."""
    return (use["override"],) if isinstance(use["override"], str) else tuple(use["override"])


def staged_clip_parameter(suite, document, params):
    """Return the parameter of an unlisted video suite that receives the staged clips, or ""."""
    opted = [key for key, consumed in video_opt_ins(suite, document).items()
             if consumed and key != "APP_FALLBACK_DIR"]
    # An explicit path in any of them is the clip source the job asks for.
    if any(params.get(key, "") not in {"", VIDEO_CLIPS_PATH} for key in opted):
        return ""
    return opted[0] if opted else ""


def stage_media(job, documents, resolve, token_name, standalone_tools=()):
    """Attach media to the flashed filesystem and wire selected YAML consumers.

    A tool in standalone_tools is resolved as its own media entry instead of
    from the test_binaries bundle.
    """
    def staged_tool(definition):
        suite = PurePosixPath(definition["path"]).parent.as_posix()
        return staged_tool_use(suite, documents[definition["path"]])["tool"]

    required = []
    for definition in entries(job):
        suite = PurePosixPath(definition["path"]).parent.as_posix()
        params = effective_params(definition, documents)
        name, parameter = "", ""
        if suite == "Runner/suites/Multimedia/Audio/AudioPlayback":
            if params.get("AUDIO_CLIPS_BASE_DIR", "").rstrip("/") in {"", "/home/AudioClips"}:
                name, parameter = "audio", "AUDIO_CLIPS_BASE_DIR"
        elif suite == "Runner/suites/Multimedia/GSTreamer/Audio/Audio_Playback":
            if not any(params.get(key) for key in ("AUDIO_CLIP", "AUDIO_ASSETS", "AUDIO_ASSETS_URL", "AUDIO_CLIPS_DIR")):
                name, parameter = "audio", "AUDIO_CLIPS_DIR"
        elif suite == "Runner/suites/Multimedia/GSTreamer/Video/Video_Encode_Decode":
            # Basic H.264/H.265 decode consumes the preceding encode output.
            # Only VP9 and the dedicated input-clip tests use this bundle.
            test_type = params.get("VIDEO_TEST_TYPE", "basic")
            needs_clips = test_type in {"all", "drc", "concurrency"} or (
                test_type == "basic" and params.get("VIDEO_TEST_MODE") != "encode" and
                "vp9" in re.split(r"[,\s]+", params.get("VIDEO_CODECS", "h264,h265,vp9")))
            if not params.get("VIDEO_CLIP_PATH") and not params.get("VIDEO_CLIP_URL") and needs_clips:
                name, parameter = "video", "VIDEO_CLIP_PATH"
        elif suite == "Runner/suites/Multimedia/Video/Video_V4L2_Runner":
            if not params.get("CLIPS_TAR"):
                name, parameter = "video", "CLIPS_TAR"
        elif suite in {"Runner/suites/Multimedia/Video/Video_Runtime_PM_Validation",
                       "Runner/suites/Multimedia/Video/Video_Driver_Rebind_Validation"}:
            # Their defaults name the staged paths, replace them like unset values.
            if params.get("STREAMS", "") in {"", VIDEO_CLIPS_PATH}:
                name, parameter = "video", "STREAMS"
        elif suite.startswith("Runner/suites/AI_ML/") and params.get("TFLITE_MODEL_ASSET"):
            # TFLITE_MODEL_ASSET names a graph in the AI/ML bundle. An explicit
            # TFLITE_MODEL is a path the job provisions itself and is kept.
            if not params.get("TFLITE_MODEL"):
                name, parameter = "aiml", "TFLITE_MODEL"
        else:
            parameter = staged_clip_parameter(suite, documents[definition["path"]], params)
            name = "video" if parameter else ""
        for key, consumed in video_opt_ins(suite, documents[definition["path"]]).items():
            if not consumed:
                print(f"Media not staged: {definition['name']} declares {key} with the staged default "
                      f"but run.steps never passes it, pass ${{{key}}} or drop the declaration")
        archive = PAYLOAD_ARCHIVE_SUITES.get(suite)
        if archive:
            declared, consumed = yaml_parameter_use(documents[definition["path"]], "APP_FALLBACK_DIR")
            explicit = [key for key in (*override_parameters(archive), "APP_FALLBACK_DIR") if params.get(key)]
            if explicit:
                print(f"Media not staged: {definition['name']} names its own {archive['archive']} payload "
                      f"through {', '.join(explicit)}")
            elif not (declared or consumed):
                print(f"Media not staged: {definition['name']} does not take APP_FALLBACK_DIR, "
                      f"it needs the {archive['archive']} payload from the image or a pushed path")
            else:
                required.append((definition, archive["archive"], "APP_FALLBACK_DIR"))
        use = staged_tool_use(suite, documents[definition["path"]])
        if (use and all(params.get(key, "") in use["unset"] for key in override_parameters(use)) and
                params.get("APP_FALLBACK_DIR", "").rstrip("/") in use["fallback_unset"]):
            declared, consumed = yaml_parameter_use(documents[definition["path"]], "APP_FALLBACK_DIR")
            if use["optional"] and not (declared or consumed):
                print(f"Media not staged: {definition['name']} does not take APP_FALLBACK_DIR, "
                      f"it needs {use['tool']} from the image")
            else:
                source = use["tool"] if use["tool"] in standalone_tools else "test_binaries"
                required.append((definition, source, "APP_FALLBACK_DIR"))
        if not name:
            continue
        required.append((definition, name, parameter))
    for definition, name, parameter in required:
        if not all(yaml_parameter_use(documents[definition["path"]], parameter)):
            raise ValueError(f"{definition['path']} does not consume {parameter}. Rebase the PR onto the media YAML update.")
    if not required:
        return
    # QDL edits rootfs_image within qcomflash. Legacy fastboot edits the rootfs
    # before flashing. Do not attach media to boot/ramdisk or a download tarball.
    images = []
    for action in job["actions"]:
        deploy = action.get("deploy", {})
        if deploy.get("to") == "qdl" and deploy.get("rootfs_image") and "qcomflash" in deploy:
            images.append(deploy["qcomflash"])
        elif deploy.get("to") == "fastboot" and "rootfs" in deploy.get("images", {}):
            if "format" not in deploy["images"]["rootfs"] or "sparse" not in deploy["images"]["rootfs"]:
                raise ValueError("Fastboot media staging requires explicit rootfs format and sparse settings in the template")
            images.append(deploy["images"]["rootfs"])
    if len(images) != 1:
        raise ValueError("Media staging requires one QDL or fastboot rootfs deployment")
    bundles = {}
    for name in sorted({name for definition, name, parameter in required}):
        try:
            bundles[name] = resolve(name)
        except ValueError as error:
            # An unhosted or unusable tool or payload fails preparation for
            # its consumers, it is not a board-specific artifact gap.
            if name not in STAGED_TOOLS and name not in PAYLOAD_ARCHIVES:
                raise
            consumers = sorted({definition["path"] for definition, source, parameter in required if source == name})
            raise ValueError(f"{error}, required by {', '.join(consumers)}") from None
    for definition, name, parameter in required:
        if name == "test_binaries":
            tool = staged_tool(definition)
            if tool not in bundles[name].get("tools", {}):
                raise ValueError(f"Test_binaries archive must contain one ARM64 {tool} at an unambiguous path, "
                                 f"required by {definition['path']}")
    # Commit only a complete overlay configuration, failed preparation must leave
    # the original deployment valid and retain its existing overlays and params.
    image = deepcopy(images[0])
    image.setdefault("format", "ext4")
    overlays = image.setdefault("overlays", {})
    if image.pop("apply-overlay", False):
        overlays["lava"] = True
    # LAVA applies overlays in order. Standalone tools come after the archives,
    # so a verified tool file is never replaced by an extracted archive member.
    for name, bundle in sorted(bundles.items(), key=lambda item: item[0] in STAGED_TOOLS):
        key = f"testkit-{name}"
        if key in overlays:
            raise ValueError(f"Template already declares the {key} overlay")
        overlay = dict(url=bundle["url"], sha256sum=bundle["sha256sum"])
        if urlsplit(bundle["url"]).hostname == "qli-prod-artifacts.qualcomm.com":
            overlay["headers"] = {"QLIAuthorization": token_name}
        if name == "audio":
            overlay.update(format="tar", compression="gz", path="/home/testkit-media/audio")
        elif name == "test_binaries":
            overlay.update(format="tar", compression="gz", path="/home/testkit-media/tools")
        elif name in STAGED_TOOLS:
            # A file overlay lands without the execute bit. The runner adds
            # it with chmod u+x when it resolves the binary as root.
            overlay.update(format="file", path=f"{STANDALONE_TOOLS_DIR}/{name}")
        elif name == "aiml":
            overlay.update(format="tar", compression="gz", path="/home/testkit-media/aiml")
        elif name in PAYLOAD_ARCHIVES:
            # Extracted once, every consumer of the payload shares this tree.
            overlay.update(format="tar", compression="gz", path=f"{PAYLOAD_ARCHIVES_DIR}/{name}")
        else:
            overlay.update(format="file", path=VIDEO_CLIPS_PATH)
        overlays[key] = overlay
    images[0].clear()
    images[0].update(image)
    for definition, name, parameter in required:
        if name == "aiml":
            asset = effective_params(definition, documents)["TFLITE_MODEL_ASSET"]
            destination = bundles[name]["models"].get(asset)
            if not destination:
                # Leave the model unset, the runner reports an actionable SKIP.
                print(f"Media not staged: {definition['name']} names {asset}, "
                      f"the AI/ML bundle has {', '.join(bundles[name]['models'])}")
                continue
        elif name == "test_binaries" or name in STAGED_TOOLS:
            destination = bundles[name]["tools"][staged_tool(definition)]
        elif name in PAYLOAD_ARCHIVES:
            destination = bundles[name]["directory"]
        else:
            destination = bundles[name].get("directory", VIDEO_CLIPS_PATH)
        definition.setdefault("params", {})[parameter] = destination
        print(f"Media staged: {definition['name']} uses {parameter}={destination}")


def stage_ostree_commits(job, documents, resolve, token_name):
    """Stage the OSTree commit bundles that the job's definitions declare, as rootfs file overlays.

    resolve(variant) returns the pinned bundle metadata of this job's board.
    """
    required = []
    for definition in entries(job):
        params = effective_params(definition, documents)
        for variant in ostree_commit_variants(documents[definition["path"]], definition["path"]):
            parameter = ostree_commit_parameter(variant)
            if params.get(parameter):
                print(f"Media not staged: {definition['name']} sets {parameter}={params[parameter]}")
                continue
            required.append((definition, variant, parameter))
    if not required:
        return
    # Commit bundles only exist for QDL-flashed OSTree images.
    qdl_rootfs_image(job, "OSTree commit staging")
    bundles = {variant: resolve(variant) for variant in sorted({variant for _, variant, _ in required})}
    # A file overlay keeps the compressed bundle, the suite extracts it on
    # the grown sysroot. Its name keeps the published file name.
    paths = add_file_overlays(job, {f"testkit-ostree-commit-{variant}": (bundle, OSTREE_COMMIT_DIR)
                                    for variant, bundle in bundles.items()}, token_name)
    paths = {variant: paths[f"testkit-ostree-commit-{variant}"] for variant in bundles}
    for definition, variant, parameter in required:
        definition.setdefault("params", {})[parameter] = paths[variant]
        print(f"OSTree commit staged: {definition['name']} uses {parameter}={paths[variant]} "
              f"(ref {bundles[variant]['ref']}, commit {bundles[variant]['checksum']})")


def qdl_rootfs_image(job, purpose):
    """Return the qcomflash image of the job's one QDL rootfs deployment."""
    images = [action["deploy"]["qcomflash"] for action in job["actions"]
              if action.get("deploy", {}).get("to") == "qdl" and action["deploy"].get("rootfs_image") and
              "qcomflash" in action["deploy"]]
    if len(images) != 1:
        raise ValueError(f"{purpose} requires one QDL rootfs deployment")
    return images[0]


def add_file_overlays(job, files, token_name):
    """Add pinned files to the flashed rootfs as LAVA file overlays.

    files maps an overlay key to (metadata with url and sha256sum, directory).
    Each file keeps its published name below its directory. Returns the paths."""
    target = qdl_rootfs_image(job, "File staging")
    image = deepcopy(target)
    image.setdefault("format", "ext4")
    overlays = image.setdefault("overlays", {})
    if image.pop("apply-overlay", False):
        overlays["lava"] = True
    paths = {}
    for key, (asset, directory) in files.items():
        if key in overlays:
            raise ValueError(f"Template already declares the {key} overlay")
        paths[key] = f"{directory}/{PurePosixPath(urlsplit(asset['url']).path).name}"
        overlay = dict(url=asset["url"], sha256sum=asset["sha256sum"], format="file", path=paths[key])
        if urlsplit(asset["url"]).hostname == "qli-prod-artifacts.qualcomm.com":
            overlay["headers"] = {"QLIAuthorization": token_name}
        overlays[key] = overlay
    target.clear()
    target.update(image)
    return paths


def stage_upgrade(job, documents, pair, resolve, token_name, flashed_image):
    """Stage the TO build's files that the job's upgrade suites declare, as rootfs file overlays.

    pair() returns this board's (FROM run, TO run, reason there is no TO run),
    resolve(kind, variant) the pinned metadata of a TO ostree bundle or capsule.
    The OSTree bundle is the TO build of flashed_image. Every phase of a suite
    receives the same paths and run references."""
    files, updates, reported = {}, [], set()

    def report(message):
        if message not in reported:
            reported.add(message)
            print(message)

    for definition in entries(job):
        declaration = upgrade_declaration(documents[definition["path"]], definition["path"])
        if not declaration:
            continue
        params = effective_params(definition, documents)
        from_ref, to_ref, reason = pair()
        values, staged = {}, False
        variant = upgrade_variant(declaration, flashed_image)
        if declaration["ostree"] and not variant:
            # append_tests excludes these, never a different image's bundle.
            raise ValueError(f"{definition['path']}: {upgrade_image_reason(declaration, flashed_image)}")
        for variant in [variant] if variant else []:
            parameter = upgrade_parameter(variant)
            if params.get(parameter):
                report(f"Media not staged: {definition['name']} sets {parameter}={params[parameter]}")
                continue
            if reason:
                # append_tests excludes these, a TO bundle is never guessed.
                raise ValueError(f"{definition['path']}: {reason}")
            key = f"testkit-upgrade-ostree-{variant}"
            files[key] = (resolve("ostree", variant), UPGRADE_DIR)
            values[parameter], staged = (key,), True
        if declaration["capsule"]:
            if params.get("UPGRADE_CAPSULE", "image") != "image":
                report(f"Media not staged: {definition['name']} sets UPGRADE_CAPSULE={params['UPGRADE_CAPSULE']}")
            elif reason:
                report(f"Capsule not staged: {definition['name']} uses the flashed image's capsule, {reason}")
            else:
                try:
                    files["testkit-upgrade-capsule"] = (resolve("capsule", ""), UPGRADE_DIR)
                    values["UPGRADE_CAPSULE"], staged = ("testkit-upgrade-capsule",), True
                except ArtifactUnavailable as error:
                    report(f"Capsule not staged: {definition['name']} uses the flashed image's capsule, {error}")
        if not params.get("UPGRADE_FROM"):
            values["UPGRADE_FROM"] = from_ref
        if staged and not params.get("UPGRADE_TO"):
            values["UPGRADE_TO"] = to_ref
        updates.append((definition, values))
    paths = add_file_overlays(job, files, token_name) if files else {}
    for definition, values in updates:
        values = {key: paths[value[0]] if isinstance(value, tuple) else value for key, value in values.items()}
        definition.setdefault("params", {}).update(values)
        print(f"Upgrade staged: {definition['name']} " +
              ", ".join(f"{key}={value}" for key, value in sorted(values.items())))


def upgrade_image_reason(declaration, flashed_image):
    images = ", ".join(OSTREE_COMMIT_IMAGES[variant] for variant in declaration["ostree"])
    return (f"OSTree upgrade suites update the flashed image to its TO build, they cover {images}, "
            f"not {flashed_image}. Select the matching image_type")


def prepare_ostree_handoff(job):
    """Expose QDL-injected files from the physical sysroot on OSTree boots."""
    deployments = [action["deploy"] for action in job["actions"]
                   if action.get("deploy", {}).get("to") == "qdl"]
    boots = [action["boot"] for action in job["actions"]
             if action.get("boot", {}).get("method") == "minimal" and
             action["boot"].get("auto_login")]
    if not deployments or not boots:
        return
    # OSTree mounts the deployment as / and the flashed filesystem as /sysroot.
    # Keep the test workspace beneath writable /var, even on immutable roots.
    workspace = OSTREE_WORKSPACE
    job.setdefault("context", {})["lava_test_results_dir"] = workspace + "/lava-%s"
    paths = [workspace]
    if any(isinstance(overlay, dict) and
           overlay.get("path", "").startswith("/home/testkit-media/")
           for deploy in deployments
           for overlay in deploy.get("qcomflash", {}).get("overlays", {}).values()):
        paths.append("/home/testkit-media")
    for destination in paths:
        # These are controller-owned paths, never PR-provided shell fragments.
        # Bind only the dedicated payload directories, not /var or /home.
        script = "\n".join([
            "if [ -e /run/ostree-booted ]; then",
            f"    source=/sysroot{destination}",
            f"    destination={destination}",
            '    if [ ! -d "$source" ]; then',
            '        printf "[testkit] ERROR: missing injected directory %s\\n" "$source" >&2',
            "        exit 1",
            "    fi",
            '    mkdir -p "$destination"',
            '    if [ ! "$source" -ef "$destination" ]; then',
            '        mount --bind "$source" "$destination"',
            "    fi",
            '    printf "[testkit] OSTree payload available at %s\\n" "$destination"',
            "fi",
        ])
        # LoginAction does not check command exit status. End the login session
        # on setup failure so a missing media bind cannot become a testcase SKIP.
        command = f"sh -ec {shlex.quote(script)} || exit 1"
        for boot in boots:
            boot["auto_login"].setdefault("login_commands", []).append(command)


def select_targets(gh, config, distro, requested):
    """Resolve machines or configured device types against the pre-merge list, or nightly-tested boards by name."""
    premerge_profile = PREMERGE_PROFILES[distro]
    repository = config["artifact_repository"]
    revision = gh.get(f"/repos/{repository}/commits/{config['target_ref']}")["sha"]
    response = gh.get(f"/repos/{repository}/contents/{config['target_workflow']}", ref=revision)
    document = yaml.safe_load(base64.b64decode(response["content"]).decode("utf-8"))
    matches = []
    for name, job in document["jobs"].items():
        settings = job.get("with", {})
        profile = settings.get("distro_name", "") + settings.get("distro_suffix", "")
        if profile == premerge_profile and ("devices_premerge" in settings or "devices" in settings):
            matches.append((name, settings))
    if len(matches) != 1:
        raise ValueError(f"Expected one enabled meta-qcom pre-merge profile for {premerge_profile} "
                         f"(image profile {distro})")
    name, settings = matches[0]
    # Some kernel profiles declare only devices. Never widen an explicitly
    # supplied pre-merge list for the default selection, including an empty
    # or malformed one.
    target_field = "devices_premerge" if "devices_premerge" in settings else "devices"
    if not isinstance(settings[target_field], str):
        raise ValueError(f"meta-qcom {target_field} must contain unique literal machine names")
    targets = [target.strip() for target in settings[target_field].split(",")]
    if (len(targets) != len(set(targets)) or
            any(not re.fullmatch(r"[a-z0-9][a-z0-9-]*", target) for target in targets)):
        raise ValueError(f"meta-qcom {target_field} must contain unique literal machine names")
    # The default selection is the pre-merge list. A profile that also lists
    # nightly-tested devices makes those boards available by explicit name, so
    # newly enabled machines can validate a PR before meta-qcom adds them to
    # its pre-merge list.
    nightly = []
    if target_field == "devices_premerge" and "devices" in settings:
        if not isinstance(settings["devices"], str):
            raise ValueError("meta-qcom devices must contain unique literal machine names")
        nightly = [target.strip() for target in settings["devices"].split(",")]
        if (len(nightly) != len(set(nightly)) or
                any(not re.fullmatch(r"[a-z0-9][a-z0-9-]*", target) for target in nightly)):
            raise ValueError("meta-qcom devices must contain unique literal machine names")
        nightly = [target for target in nightly if target not in targets]
    known = targets + nightly
    excluded = [target for target in known if target in config.get("excluded_targets", [])]
    eligible = [target for target in targets if target not in excluded]
    explicit = [target for target in nightly if target not in excluded]
    selected = []
    invalid = []
    if requested.strip() == "meta-qcom":
        selected = eligible
    else:
        supplied = [target.strip() for target in requested.split(",") if target.strip()]
        for target in dict.fromkeys(supplied):
            if target not in known:
                machines = [machine for machine in known if config["targets"].get(machine) == target]
                if len(machines) > 1:
                    raise ValueError(f"Foundries device type {target} maps to multiple machines: "
                                     f"{', '.join(machines)}. Select an explicit machine name.")
                if not machines:
                    invalid.append(target)
                    continue
                print(f"Resolved Foundries device type {target} to meta-qcom machine {machines[0]}")
                target = machines[0]
            if target not in selected:
                selected.append(target)
                if target in nightly:
                    print(f"{target} is tested by meta-qcom {name} nightly, not pre-merge. Selected by explicit name")
    if set(selected) & set(excluded):
        raise ValueError("Targets excluded from Testkit PR validation: " +
                         ", ".join(target for target in selected if target in excluded))
    if invalid or not selected:
        reason = f"Targets not enabled for {name}: {', '.join(invalid)}." if invalid else "No targets selected."
        nightly_names = f" Nightly-tested, by explicit name only: {', '.join(explicit)}." if explicit else ""
        raise ValueError(f"{reason} Use meta-qcom or choose machine names from: {', '.join(eligible)}.{nightly_names} "
                         "Configured Foundries device types are also accepted.")
    plans_ref = settings.get("lava_test_plans_ref")
    # Follow the selected profile's declared pin, including the prepare-env
    # output used by meta-qcom. Never evaluate arbitrary workflow expressions.
    for lookup in range(4):
        if not isinstance(plans_ref, str):
            break
        env_ref = re.fullmatch(r"\$\{\{\s*env\.([A-Za-z0-9_-]+)\s*\}\}", plans_ref)
        output_ref = re.fullmatch(r"\$\{\{\s*needs\.([A-Za-z0-9_-]+)\.outputs\.([A-Za-z0-9_-]+)\s*\}\}", plans_ref)
        if env_ref:
            plans_ref = document.get("env", {}).get(env_ref[1])
        elif output_ref:
            plans_ref = document["jobs"].get(output_ref[1], {}).get("outputs", {}).get(output_ref[2])
        else:
            break
    if not isinstance(plans_ref, str) or not re.fullmatch(r"[A-Za-z0-9_./-]+", plans_ref):
        raise ValueError(f"meta-qcom {name} must resolve lava_test_plans_ref to a literal commit, tag or branch")
    plans_revision = gh.get("/repos/qualcomm-linux/lava-test-plans/commits/" + quote(plans_ref, safe=""))["sha"]
    if not re.fullmatch(r"[0-9a-f]{40}", plans_revision):
        raise ValueError("meta-qcom lava-test-plans reference did not resolve to a commit")
    print(f"Image profile {distro} uses {premerge_profile} pre-merge targets and plans")
    return dict(repository=repository, revision=revision, workflow=config["target_workflow"],
                image_profile=distro, premerge_profile=premerge_profile,
                plans_ref=plans_ref, plans_revision=plans_revision,
                job=name, kernel=settings.get("kernel"), target_field=target_field, targets=targets, selected=selected,
                excluded=excluded, nightly_targets=nightly)


def producer_file(gh, repository, revision, path):
    """Read configuration from the image-producing commit, never execute it."""
    response = gh.get(f"/repos/{repository}/contents/{path}", ref=revision)
    return base64.b64decode(response["content"]).decode("utf-8")


def resolve_flash_variants(gh, config, build, target):
    """Map groups to the qcomflash board variants the target's image commit builds."""
    wanted = {group: boards[target] for group, boards in config.get("flash_variants", {}).items()
              if target in boards}
    for group, name in wanted.items():
        if group not in config["groups"] or not re.fullmatch(r"[A-Za-z0-9._-]+", name) or name in {".", ".."}:
            raise ValueError(f"Invalid flash variant {group}/{target}: {name}")
    if not wanted:
        return {}
    # meta-qcom publishes no member listing of the qcomflash tarball. Its image
    # class writes variants/<name> with the root's rawprogram and patch names
    # for each QCOM_FLASH_VARIANTS board and fails the build if it cannot, so
    # a published image from that commit contains the directory.
    revision = build.get("fallbacks", {}).get(target, {}).get("sha") or build.get("sha")
    machine = image_class = ""
    if revision:
        try:
            machine = producer_file(gh, config["artifact_repository"], revision, f"conf/machine/{target}.conf")
            image_class = producer_file(gh, config["artifact_repository"], revision,
                                        "classes-recipe/image_types_qcom.bbclass")
        except APIError as error:
            if error.status != 404:
                raise
    assignments = re.findall(r'^QCOM_FLASH_VARIANTS[ \t]*(?:\?\?=|\?=|:=|=)[ \t]*"([^"]*)"[ \t]*$', machine, re.M)
    # Appends, removals and overrides are not resolved here, keep the root.
    declared = assignments[-1].split() if assignments and not re.search(
        r"^QCOM_FLASH_VARIANTS[:_]", machine, re.M) else []
    writes = "create_qcomflash_variants" in image_class and 'vdir="variants/$name"' in image_class
    resolved = {}
    for group, name in sorted(wanted.items()):
        if not writes or name not in declared:
            print(f"Flash variant: {target} {group} keeps the bundle root, image commit "
                  f"{revision or 'unknown'} does not build variants/{name}", flush=True)
            continue
        programmer = re.findall(r'^QCOM_FLASH_VARIANT_PROGRAMMER\[' + re.escape(name) +
                                r'\][ \t]*(?:\?\?=|\?=|=)[ \t]*"([^"]*)"', machine, re.M)
        resolved[group] = dict(name=name, programmer=programmer[-1] if programmer else "")
    return resolved


def apply_flash_variant(job, target, group, variant):
    """Flash a meta-qcom bundle's variants/<name>, which shares the root rootfs and XML names."""
    name = variant["name"]
    qcomflash = any(action.get("deploy", {}).get("to") == "qdl" and "qcomflash" in action["deploy"]
                    for action in job["actions"])
    # Variants copy only the bundle root's XMLs, never a subdirectory stage such as spinor.
    boots = [action["boot"] for action in job["actions"]
             if action.get("boot", {}).get("method") == "qdl" and
             re.fullmatch(r"[A-Za-z0-9._-]+", str(action["boot"].get("path", "")))]
    reason = ""
    if not qcomflash or len(boots) != 1:
        reason = "the job has no single QDL flash of a qcomflash bundle root"
    elif variant.get("programmer") and variant["programmer"] != boots[0].get("firehose_program"):
        reason = f"variants/{name} uses programmer {variant['programmer']}"
    if reason:
        print(f"Flash variant: {target} {group} keeps the bundle root, {reason}", flush=True)
        return False
    boots[0]["path"] = f"{boots[0]['path']}/variants/{name}"
    print(f"Flash variant: {target} {group} uses variants/{name}", flush=True)
    return True


def producer_run(gh, endpoint, reference):
    """Resolve a run or an exact run-attempt without substituting newer images."""
    match = re.fullmatch(r"([1-9][0-9]*)(?:-([1-9][0-9]*))?", reference.strip())
    if not match:
        raise ValueError("Image build must be RUN_ID or RUN_ID-ATTEMPT, for example 45989101207-1")
    path = f"{endpoint}/runs/{match[1]}"
    if match[2]:
        path += f"/attempts/{match[2]}"
    try:
        run = gh.get(path)
    except APIError as error:
        if error.status == 404:
            raise ValueError(f"Image run/attempt {reference.strip()} was not found or is not readable. "
                             "Check its repository, attempt number and producer read-token access.") from None
        raise
    if run.get("id") != int(match[1]) or (match[2] and run.get("run_attempt") != int(match[2])):
        raise ValueError("The image producer returned a different run or attempt")
    return run


def producer_job_log(gh, endpoint, job_id, label):
    """Read one producer job log, bounded in size and time, without executing producer code."""
    payload = bytearray()
    deadline = time.monotonic() + 120
    try:
        response = gh.request("GET", f"{endpoint}/jobs/{job_id}/logs", stream=True)
    except APIError as error:
        if error.status in {401, 403, 404, 410}:
            raise ValueError(f"Cannot read {label} packaging evidence for job {job_id} (HTTP {error.status}). "
                             "Check META_QCOM_READ_TOKEN/PAT Actions read access and producer log retention.") from None
        raise
    with response:
        for chunk in response.iter_content(chunk_size=65536):
            payload.extend(chunk)
            if len(payload) > 64 * 1024 * 1024 or time.monotonic() > deadline:
                raise ValueError(f"{label} packaging inventory exceeds its log size/time limit")
    return payload.decode("utf-8", errors="replace")


def debian_build_inventory(gh, build):
    """Read actual packaged boards from the successful image job in this attempt."""
    endpoint = f"/repos/{build['repository']}/actions"
    jobs = gh.pages(f"{endpoint}/runs/{build['id']}/attempts/{build['attempt']}/jobs", "jobs", per_page=100)
    name = rf"build \({re.escape(build['release'])}(?:, console, default)?\) / Build and upload images"
    matches = [job for job in jobs if re.fullmatch(name, job["name"]) and
               job.get("run_attempt") == build["attempt"] and job.get("conclusion") == "success"]
    if len(matches) != 1:
        raise ValueError(f"No unique successful {build['release']} console image build in "
                         f"{build['id']}-{build['attempt']}. Select an attempt that built and uploaded images.")
    job = matches[0]
    steps = {step["name"]: step for step in job["steps"]}
    required = ["Build flashable files with debos", "Stage debos artifacts for publishing", "Upload private artifacts (S3)"]
    if any(steps.get(name, {}).get("conclusion") != "success" for name in required):
        raise ValueError("Debian flash packaging/upload steps did not complete successfully")
    stage = steps["Stage debos artifacts for publishing"]
    # Read one bounded log, without executing producer code or downloading GBs of images.
    log = producer_job_log(gh, endpoint, job["id"], "Debian")
    bundles, files, roots, uploaded = {}, defaultdict(set), set(), set()
    destinations = {storage: " to s3://" + urlsplit(build["prefix"]).path.lstrip("/") +
                    f"{build['release']}-flash-{storage}.tar.gz" for storage in ("emmc", "ufs")}
    for line in log.splitlines():
        timestamp, separator, message = line.partition(" ")
        if not separator:
            continue
        if message.startswith("upload: "):
            uploaded.update(storage for storage, destination in destinations.items() if message.endswith(destination))
        if not stage["started_at"][:19] <= timestamp[:19] <= stage["completed_at"][:19]:
            continue
        # These are bundle-flash-dirs.sh output and tar's member listing, not recipe declarations.
        chosen = re.fullmatch(r"choosen target (emmc|ufs) for (flash_[a-z0-9-]+_(?:emmc|ufs|nvme))", message)
        if chosen:
            bundles[chosen[2]] = chosen[1]
        member = re.fullmatch(r"(flash_[a-z0-9-]+_(?:emmc|ufs|nvme))/(.+)", message)
        if member and ".." not in PurePosixPath(member[2]).parts:
            files[member[1]].add(member[2])
        if message in {"disk-ufs.img2", "disk-sdcard.img2"}:
            roots.add(message)
    deployments = defaultdict(list)
    for directory, storage in bundles.items():
        rootfs = "disk-ufs.img2" if storage == "ufs" else "disk-sdcard.img2"
        if storage not in uploaded or rootfs not in roots or "rawprogram0.xml" not in files[directory]:
            continue
        board, board_storage = directory.removeprefix("flash_").rsplit("_", 1)
        deployments[board].append(dict(directory=directory, storage=board_storage, rootfs=rootfs,
                                       tarball=f"flash-{storage}.tar.gz", files=sorted(files[directory])))
    if not deployments:
        raise ValueError("No verified Debian flash inventory. Check the selected attempt's packaging/upload log.")
    build.update(deployments=dict(deployments), inventory_job=job["id"])
    print(f"Debian image inventory {build['id']}-{build['attempt']}: {', '.join(sorted(deployments))}")
    return list(deployments)


def ubuntu_flash_storages(log, kernel):
    """{board: [storage, ...]} that qcom-build-utils flash/gen-flash-dirs.sh built for one kernel flavour.

    The script creates <board>/<storage>/ only for storages whose qcom-ptool platform has a
    partitions.conf, and prints "[INFO] Building <board>/<storage>/" as it does. Only the
    "Flash deploy - kernel: <kernel>" group counts: other kernel flavours build their own package.
    """
    storages, inside = defaultdict(list), False
    for line in log.splitlines():
        message = line.partition(" ")[2] if re.match(r"\d{4}-\d\d-\d\dT", line) else line
        group = re.fullmatch(r"##\[group\]Flash deploy \S+ kernel: ([a-z0-9-]+)", message.strip())
        if group:
            inside = group[1] == kernel
            continue
        if message.startswith(("##[group]", "##[endgroup]")):
            inside = False
            continue
        built = re.fullmatch(r"\[INFO\] Building ([a-z0-9][a-z0-9-]*)/([a-z0-9]+)/", message.strip())
        if inside and built and built[2] not in storages[built[1]]:
            storages[built[1]].append(built[2])
    return dict(storages)


def ubuntu_qdl_stages(board, stages, storages):
    """Keep the QDL stages whose storage directory the Ubuntu package ships, in order.

    The meta-qcom device template can flash firmware storages (for example a SAIL NOR spinor
    stage) that qcom-build-utils does not package for Ubuntu; qdl would fail on the missing
    directory before boot. The last stage flashes the OS storage and must be present.
    """
    if storages is None:
        # Saved requests from before the Ubuntu inventory keep every template stage.
        return [dict(stage, path=stage["storage"]) for stage in stages]
    kept = [dict(stage, path=stage["storage"]) for stage in stages if stage["storage"] in storages]
    if not stages or not kept or kept[-1]["storage"] != stages[-1]["storage"]:
        raise ValueError(f"{board}: the Ubuntu image has no {stages[-1]['storage'] if stages else 'QDL'} "
                         f"directory for the OS flash stage (packaged: {', '.join(storages) or 'none'})")
    for stage in stages:
        if stage["storage"] not in storages:
            print(f"{board}: skipping the {stage['storage']} QDL stage, the Ubuntu image packages "
                  f"only {', '.join(storages)}")
    return kept


def native_image_source(gh, config, distro, override):
    """Pin a successful nightly or an explicitly selected published build attempt."""
    provider = config["native_images"][distro]
    repository = provider["repository"]
    endpoint = f"/repos/{repository}/actions"
    workflow = gh.get(f"{endpoint}/workflows/{provider['workflow']}")
    runs = ([producer_run(gh, endpoint, override)] if override else
            gh.get(f"{endpoint}/workflows/{provider['workflow']}/runs",
                   branch="main", event="schedule", status="success", per_page=30)["workflow_runs"])
    allowed = {f".github/workflows/{provider['workflow']}"}
    if override:
        allowed.update(f".github/workflows/{name}" for name in provider.get("manual_workflows", []))
    eligible = [run for run in runs if run.get("status") == "completed" and
                (run.get("conclusion") == "success" or (override and distro == "debian")) and
                run.get("event") in ({"schedule", "workflow_dispatch", "push"} if override else {"schedule"}) and
                run.get("head_branch") == "main" and run.get("path") in allowed and
                (override or run.get("workflow_id") == workflow["id"]) and
                run.get("repository", {}).get("full_name") == repository]
    if not eligible:
        raise ValueError(f"No eligible completed main image build in {repository}. "
                         "Automatic selection requires a successful scheduled build. "
                         "Explicit runs must use a configured image workflow and successful image build/upload.")
    run = max(eligible, key=lambda item: (item["created_at"], item["id"]))
    revision = run["head_sha"]
    if not re.fullmatch(r"[0-9a-f]{40}", revision):
        raise ValueError("The nightly producer did not return a full source SHA")
    build = dict(id=run["id"], attempt=run["run_attempt"], revision=revision,
                 repository=repository, workflow=Path(run["path"]).name, url=run["html_url"],
                 prefix=f"https://qli-prod-artifacts.qualcomm.com/{provider['bucket']}/"
                        f"{repository}/{run['id']}-{run['run_attempt']}/")
    source = partial(producer_file, gh, repository, revision)
    if distro == "debian":
        workflow_config = yaml.safe_load(source(".github/workflows/build.yml"))
        images = workflow_config["jobs"]["build"]["strategy"]["matrix"]["include"]
        suites = [row["suite"] for row in images if row.get("variant") == "console" and
                  row.get("profile") == "default" and
                  "linux-image-qcom-next" in row.get("kernelpackages", "").split(",")]
        if not suites:
            raise ValueError("Debian nightly no longer declares a default qcom-next console image")
        build.update(release=suites[0], variant="console", kernel="qcom-next")
        coverage = yaml.safe_load(source(".github/lava-boards.yml"))["qcom-next"]
        build["default_boards"] = coverage.get("premerge") or coverage["boot"]
        boards = debian_build_inventory(gh, build)
        pin = yaml.safe_load(source(".github/workflows/test-distro.yml"))["env"]["LAVA_TEST_PLANS_REF"]
        if not isinstance(pin, str) or not re.fullmatch(r"[A-Za-z0-9_./-]+", pin):
            raise ValueError("Debian producer must declare a literal lava-test-plans reference")
        build["plans_revision"] = gh.get(f"/repos/qualcomm-linux/lava-test-plans/commits/{quote(pin, safe='')}")["sha"]
    elif distro == "ubuntu":
        # Manual producer runs construct their own matrix, which can differ
        # from the scheduled build-matrix.json. Resolve the image actually built.
        jobs = gh.pages(f"{endpoint}/runs/{build['id']}/attempts/{build['attempt']}/jobs", "jobs", per_page=100)
        choices = [(job, re.fullmatch(r"build \(([a-z0-9-]+), iot, server\)", job["name"])) for job in jobs]
        choices = [(job, match[1]) for job, match in choices if match and
                   job.get("run_attempt") == build["attempt"] and job.get("conclusion") == "success"]
        if len(choices) != 1:
            raise ValueError(f"Ubuntu {build['id']}-{build['attempt']} must contain one successful IoT server build. "
                             "Desktop-only runs and attempts that did not rebuild the server image are not supported.")
        job, release = choices[0]
        steps = {step["name"]: step.get("conclusion") for step in job["steps"]}
        required = ["Build Rootfs", "Deploy image and manifest products (flat-meta path)",
                    "Generate Final Image Tarballs", "Upload Image Tarballs to S3"]
        if any(steps.get(name) != "success" for name in required):
            raise ValueError(f"Ubuntu {build['id']}-{build['attempt']} did not publish a QDL IoT server image to its run prefix. "
                             "Select a server build with targets.json and successful flat-meta deployment/upload steps.")
        build["inventory_job"] = job["id"]
        storages = ubuntu_flash_storages(producer_job_log(gh, endpoint, job["id"], "Ubuntu"), "qcom-next")
        if not storages:
            raise ValueError(f"No qcom-next flash directories in the Ubuntu packaging log of job {job['id']}. "
                             "Check the producer's flash deploy step output.")
        build["storages"] = storages
        product = yaml.safe_load(source(f"config/{release}/iot/qcom-product.conf"))
        if product.get("Distro") != "ubuntu" or "qcom-next" not in product.get("kernel_variants", "qcom-next").split():
            raise ValueError("Ubuntu server nightly no longer provides the qcom-next image")
        build.update(release=release, variant="server", kernel="qcom-next")
        boards = [row["name"] for row in json.loads(source(f"config/{release}/iot/targets.json"))]
        build["image_name"] = f"qcom-ubuntu-iot-{release}-server-qcom-next.images"
    else:
        workflow_text = source(".github/workflows/build-rpm.yml")
        declared = set(re.findall(r"\bTARGET_BOARDS=([a-z0-9,-]+)(?=\s)", workflow_text))
        if len(declared) != 1:
            raise ValueError("CentOS nightly must declare one literal TARGET_BOARDS list")
        boards = next(iter(declared)).split(",")
        workflow_config = yaml.safe_load(workflow_text)
        kernel_refs = [step["with"]["kernel-ref"] for job in workflow_config["jobs"].values()
                       for step in job.get("steps", []) if step.get("uses") == "./.github/actions/build-kernel-rpm"]
        kiwi = ElementTree.fromstring(source("kiwi/config.xml"))
        release = re.fullmatch(r"centos-(stream[0-9]+)-aarch64", kiwi.get("name", ""))
        profiles = {profile.get("name") for profile in kiwi.findall("./profiles/profile")}
        if not release or "console" not in profiles or len(kernel_refs) != 1:
            raise ValueError("CentOS nightly no longer declares a Stream console image and one kernel reference")
        build.update(release=release[1], variant="console", kernel=kernel_refs[0])
    if (not boards or len(boards) != len(set(boards)) or
            any(not isinstance(board, str) or not re.fullmatch(r"[a-z0-9][a-z0-9-]*", board) for board in boards) or
            not re.fullmatch(r"[a-z0-9-]+", build["release"])):
        raise ValueError(f"Invalid {distro} nightly board or release configuration")
    build["boards"] = boards
    return build


def native_target_matrix(gh, config, distro, requested, override):
    """Intersect native image coverage with the maintained pre-merge device mappings."""
    if os.environ.get("IMAGE_TYPE", "base") not in {"base", "multimedia"}:
        raise ValueError(f"{distro} publishes native console/server images, no base/overlay pair. Select image_type=base.")
    matrix = select_targets(gh, config, "qcom-distro", "meta-qcom")
    build = native_image_source(gh, config, distro, override)
    aliases = config["native_images"][distro].get("board_aliases", {})
    board_map = {}
    for board in build["boards"]:
        machine = aliases.get(board, board)
        if machine not in config["targets"]:
            matches = [name for name, device in config["targets"].items() if device == board]
            machine = matches[0] if len(matches) == 1 else None
        if machine in config["targets"] and machine not in config.get("excluded_targets", []):
            if machine in board_map:
                raise ValueError(f"Several native image boards map to {machine}, configure an explicit mapping")
            board_map[machine] = board
    if requested.strip() == "meta-qcom":
        supplied = build.get("default_boards", build["boards"])
    else:
        supplied = list(dict.fromkeys(value.strip() for value in requested.split(",") if value.strip()))
    selected, unavailable = [], []
    for value in supplied:
        matches = [name for name in board_map if value in {name, board_map[name], config['targets'][name]} or
                   aliases.get(value) == name]
        if len(matches) != 1:
            unavailable.append(f"{value}: no published and mapped {distro} image in "
                               f"{build['id']}-{build['attempt']}. Available: {', '.join(board_map)}")
        elif matches[0] not in selected:
            selected.append(matches[0])
            if value != matches[0]:
                print(f"Resolved {distro} board {value} to {matches[0]} ({board_map[matches[0]]})")
    if not selected:
        raise ValueError("No runnable distro targets. " + ". ".join(unavailable))
    matrix.update(targets=list(board_map), selected=selected, native_build=build, native_boards=board_map,
                  image_distro=distro, unavailable=unavailable)
    return matrix


def resolve_plans(folder):
    """Freeze meta-qcom's target list and template pin before installing its renderer."""
    config = json.loads((ROOT / ".github/ci/lava-pr-validation.json").read_text(encoding="utf-8"))
    previous = previous_request(github(), os.environ["VALIDATION_RUN_ID"], os.environ.get("GITHUB_RUN_ATTEMPT", "1"))
    if previous:
        target_matrix = dict(previous["target_matrix"], plans_revision=previous["plans_revision"])
    else:
        distro_choice = os.environ.get("IMAGE_DISTRO", "meta-qcom-main")
        producer = API(GITHUB, os.environ.get("META_QCOM_READ_TOKEN") or os.environ.get("GH_TOKEN", ""))
        if distro_choice in config.get("native_images", {}):
            target_matrix = native_target_matrix(producer, config, distro_choice, os.environ.get("TARGETS", "meta-qcom"),
                                                 image_runs(os.environ.get("NIGHTLY_RUN_ID", ""))[0])
        elif distro_choice in IMAGE_DISTROS:
            target_matrix = select_targets(producer, config, IMAGE_DISTROS[distro_choice], os.environ.get("TARGETS", "meta-qcom"))
        else:
            raise ValueError("Choose an image distro/profile from: " +
                             ", ".join(list(IMAGE_DISTROS) + list(config.get("native_images", {}))))
    revision = target_matrix["plans_revision"]
    if not re.fullmatch(r"[0-9a-f]{40}", revision):
        raise ValueError("Invalid saved lava-test-plans commit")
    distro_revision = target_matrix.get("native_build", {}).get("plans_revision", "")
    if distro_revision and not re.fullmatch(r"[0-9a-f]{40}", distro_revision):
        raise ValueError("Invalid Debian producer lava-test-plans commit")
    save_json(folder / "target-matrix.json", target_matrix)
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
            output.write(f"plans_revision={revision}\n")
            output.write(f"distro_plans_revision={distro_revision}\n")
    print(f"meta-qcom {target_matrix['revision']} selects lava-test-plans {revision}")


def validate_target_templates(plans, targets):
    """Require trusted device templates, lab availability is checked before submission.

    A missing template raises TargetUnavailable naming every affected board.
    Callers skip those boards with the reason in the published summary, never
    silently.
    """
    gaps = []
    for target in targets:
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", target):
            raise ValueError("Device templates require literal machine names")
        relative = Path("projects/meta-qcom/devices") / target
        if not (plans / "lava_test_plans" / relative).is_file():
            gaps.append(f"{target}: device template is absent from the pinned lava-test-plans")
    if gaps:
        raise TargetUnavailable(", ".join(gaps))


YOCTO_IMAGES = {"base": "qcom-multimedia-image", "overlay": "qcom-multimedia-proprietary-image",
                "container-orchestration": "qcom-container-orchestration-image"}


def image_variants_for(image_type, native=False):
    """Map a resolved image type to the {variant: image name} pairs it deploys."""
    if native:
        return {"native": "native"}
    if image_type == "both":
        return {variant: YOCTO_IMAGES[variant] for variant in ("base", "overlay")}
    variant = {"multimedia": "base", "proprietary": "overlay"}.get(image_type, image_type)
    return {variant: YOCTO_IMAGES[variant]}


def board_images(gh, endpoint, config, run, targets, distro, image_name):
    """Verify each board's build, staging and S3 upload in one producer attempt."""
    attempt = run["run_attempt"]
    reference = f"{run['id']}-{attempt}"
    jobs = defaultdict(list)
    for job in gh.pages(f"{endpoint}/runs/{run['id']}/attempts/{attempt}/jobs", "jobs", per_page=100):
        if job.get("run_attempt") == attempt:
            jobs[job["name"].rsplit(" / ", 1)[-1]].append(job)
    required = ("Kas build images", "Stage build artifacts for publishing", "Upload artifacts to S3 bucket")
    # compile.yml publishes to run_id-run_attempt. Run-level build-url artifacts
    # can outlive or be overwritten by another attempt, so do not follow them.
    prefix = f"{config['artifact_prefix']}{reference}/"
    urls, unavailable, image_jobs = {}, {}, {}
    for target in targets:
        matches = jobs.get(f"{target}/{distro}", [])
        if len(matches) != 1:
            unavailable[target] = (f"Producer {reference} has {len(matches)} image jobs for {target}/{distro}, "
                                   "expected one. Check the producer matrix or a cache-skipped build.")
            continue
        job = matches[0]
        steps = {step["name"]: step.get("conclusion") for step in job.get("steps", [])}
        missing = [f"{name} ({steps.get(name, 'absent')})" for name in required if steps.get(name) != "success"]
        if job.get("status") != "completed" or job.get("conclusion") != "success" or missing:
            detail = ", ".join(missing) or f"job {job.get('status')}/{job.get('conclusion')}"
            unavailable[target] = (f"Producer {reference}, {target}/{distro} did not successfully build and "
                                   f"publish images: {detail}. See {job['html_url']}.")
            continue
        image_jobs[target] = job["id"]
        urls[target] = prefix + f"{distro}/{target}/{image_name}-{target}.rootfs.qcomflash.tar.gz"
    return prefix, urls, unavailable, image_jobs


def select_build(gh, config, targets, distro, override, image_name, before=None, label="images"):
    """Pin the newest completed producer, falling back per board to the last good images.

    An explicit run may come from any branch of the producer repository, for
    example a release build. before=(created_at, id) keeps only older runs."""
    repository = config["artifact_repository"]
    endpoint = f"/repos/{repository}/actions"
    branch = config["target_ref"]
    workflows = {f".github/workflows/{name}" for name in config["artifact_workflows"]}
    if override:
        runs = [producer_run(gh, endpoint, override)]
    else:
        runs = []
        producers = config["artifact_workflows"]
        if distro.split("_", 1)[0] in EXTENDED_ONLY_PROFILES:
            producers = [name for name in producers if name == "extended-build.yml"]
            workflows = {f".github/workflows/{name}" for name in producers}
        for workflow in producers:
            runs.extend(gh.get(f"{endpoint}/workflows/{workflow}/runs",
                               branch=branch, status="completed", per_page=30)["workflow_runs"])
    eligible = [run for run in runs if run.get("status") == "completed" and
                (override or run.get("head_branch") == branch) and run.get("path") in workflows and
                run.get("event") in {"schedule", "workflow_dispatch"} and
                (run.get("head_repository") or {}).get("full_name") == repository and
                (before is None or (run["created_at"], run["id"]) < before)]
    if not eligible:
        if override:
            raise ValueError(f"Selected image run {override.strip()} is not a completed nightly/extended build of "
                             f"{repository}. Select a completed image-producing run, "
                             "or leave nightly_run empty to use the newest published board images.")
        if before is not None:
            raise ValueError(f"No recent completed nightly/extended build on {repository}:{branch} "
                             f"created before {before[0]}.")
        raise ValueError(f"No recent completed nightly/extended build on {repository}:{branch}.")
    eligible.sort(key=lambda item: (item["created_at"], item["id"]), reverse=True)
    run = eligible[0]
    attempt = run["run_attempt"]
    reference = f"{run['id']}-{attempt}"
    branch = run.get("head_branch") or branch
    print(f"Selected {label}: {repository}:{branch}, {Path(run['path']).name}, "
          f"run {reference}, created {run['created_at']}, workflow {run['conclusion']}", flush=True)
    prefix, urls, unavailable, image_jobs = board_images(gh, endpoint, config, run, targets, distro, image_name)
    prefixes = {target: prefix for target in urls}
    fallbacks = {}
    # A producer that failed before building a board, or a board that failed in
    # the newest run, must not block validation. Use the newest earlier run that
    # built and published that board, never an explicitly pinned attempt's
    # substitute and never images older than the configured window.
    days = int(config.get("artifact_fallback_days", 14))
    oldest = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - days * 86400))
    for older in ([] if override else eligible[1:]):
        missing = [target for target in targets if target in unavailable]
        if not missing:
            break
        if older["created_at"] < oldest:
            break
        older_prefix, older_urls, _, older_jobs = board_images(gh, endpoint, config, older, missing,
                                                               distro, image_name)
        older_reference = f"{older['id']}-{older['run_attempt']}"
        for target, url in older_urls.items():
            reason = unavailable.pop(target)
            urls[target], image_jobs[target], prefixes[target] = url, older_jobs[target], older_prefix
            fallbacks[target] = dict(id=older["id"], attempt=older["run_attempt"], url=older["html_url"],
                                     sha=older["head_sha"], workflow=older["path"],
                                     created_at=older["created_at"], reason=reason)
            print(f"Fallback images: {target} from {Path(older['path']).name} run {older_reference}, "
                  f"created {older['created_at']}, the newest run with published {target} images. "
                  f"Reason: {reason}", flush=True)
    for target in unavailable:
        unavailable[target] += (" No older images were substituted." if override else
                                f" No completed run in the last {days} days published {target} images.")
    # Actual file access is still checked per target/variant before submission.
    return dict(id=run["id"], attempt=attempt, url=run["html_url"], sha=run["head_sha"],
                branch=branch, workflow=run["path"], created_at=run["created_at"],
                prefix=prefix, prefixes=prefixes, fallbacks=fallbacks,
                images=urls, image_jobs=image_jobs, unavailable_images=unavailable)


def catalogue(source):
    """Reuse the inventory's suite ownership and index actual YAML invocations."""
    inventory.REPO_ROOT = source
    inventory.BASE = source / "Runner/suites"
    owners = sorted([row["Suite Path"] for row in inventory.discover_tests()], key=len, reverse=True)
    definitions, by_suite = {}, defaultdict(list)
    for path in sorted(path for path in (source / "Runner/suites").rglob("*")
                       if path.suffix in {".yaml", ".yml"}):
        document = yaml.safe_load(path.read_text(encoding="utf-8"))
        if not isinstance(document, dict) or not document.get("metadata"):
            continue
        steps = document.get("run", {}).get("steps")
        if not isinstance(steps, list) or not steps or not all(isinstance(step, str) for step in steps):
            continue
        relative = path.relative_to(source).as_posix()
        # Suite-local definitions belong to their runner directory. Do not
        # infer ownership from shell spelling, parameters or result publishers.
        local = owning_suite(relative, owners)
        definitions[relative] = document
        if local:
            by_suite[local].append(relative)
    return owners, definitions, by_suite


def owning_suite(path, owners):
    return next((owner for owner in owners if path.startswith(owner + "/")), None)


def named_suites(test_names, by_suite):
    """Resolve literal suite/YAML names in the PR snapshot without executing it."""
    if not isinstance(test_names, str):
        raise ValueError("test_names must be a comma-separated string")
    selected = defaultdict(set)
    if not test_names.strip():
        return selected
    names = [name.strip() for name in re.split(r"[,\n]", test_names) if name.strip()]
    if not names:
        raise ValueError("test_names must contain at least one suite or YAML name")
    aliases = defaultdict(set)
    for suite, paths in by_suite.items():
        suite_name = PurePosixPath(suite).name
        defaults = [path for path in paths if PurePosixPath(path).stem == suite_name]
        # Without a default, accept a sole YAML or report all choices as ambiguous.
        for path in defaults or paths:
            for alias in (suite, suite_name):
                aliases[alias.casefold()].add((suite, path))
        for path in paths:
            for alias in (path, PurePosixPath(path).name, PurePosixPath(path).stem):
                aliases[alias.casefold()].add((suite, path))
    for name in dict.fromkeys(names):
        matches = aliases.get(name.casefold(), set())
        if not matches:
            raise ValueError(f"Unknown test name: {name}. Use a suite name or YAML filename from the PR revision.")
        if len(matches) != 1:
            candidates = ", ".join(sorted(path for suite, path in matches))
            raise ValueError(f"Ambiguous test name: {name}. Select a YAML path: {candidates}")
        suite, path = next(iter(matches))
        selected[suite].add(path)
    return selected


def affected_suites(changes, owners, config):
    """Select direct suite changes and explicitly configured file associations."""
    reasons = defaultdict(set)
    for change in changes:
        changed = change["path"]
        if changed.lower().endswith((".md", ".rst")):
            continue
        owner = owning_suite(changed, owners)
        if owner:
            reasons[owner].add(changed)
            continue
        # Sourcing a shared library does not establish which of its functions
        # a suite exercises. Regression coverage is opted into through the
        # meta-qcom checkbox, explicit selections or trusted associations.
        pending, visited = [changed], set()
        while pending:
            dependency = pending.pop()
            if dependency in visited:
                continue
            visited.add(dependency)
            for consumer in config["associations"].get(dependency, []):
                owner = consumer if consumer in owners else owning_suite(consumer, owners)
                if owner:
                    reasons[owner].add(changed)
                elif consumer in config["associations"]:
                    pending.append(consumer)
                else:
                    raise ValueError(f"Configured association for {changed} has no suite: {consumer}")
        if changed in config["associations"] and not any(changed in paths for paths in reasons.values()):
            raise ValueError(f"Configured associations for {changed} select no suite")
    return reasons


def plan_environment(plans):
    # Resolution runs before the selected plan's Python dependencies are installed.
    from jinja2 import Environment, FileSystemLoader, StrictUndefined
    from lava_test_plans.utils import compression

    templates = plans / "lava_test_plans"
    # Pinned LAVA templates produce YAML and shell, HTML escaping corrupts their values.
    environment = Environment(  # nosemgrep: python.flask.security.xss.audit.direct-use-of-jinja2.direct-use-of-jinja2
        loader=FileSystemLoader([
            str(templates), str(templates / "testplans"),
            str(templates / "testcases"), str(templates / "devices"), str(ROOT / ".github/ci")]),
        undefined=StrictUndefined,
        autoescape=False,
        extensions=["jinja2.ext.loopcontrols"])
    environment.globals["compression"] = compression
    return environment


def native_context(environment, target, context, matrix, distro_plans):
    """Use native flash layouts, retaining board-specific QDL programmers and stages."""
    build = matrix["native_build"]
    distro = matrix["image_distro"]
    board = matrix["native_boards"][target]
    device = environment.get_template(f"projects/meta-qcom/devices/{target}").make_module(context)
    stages = deepcopy(device.qdl_stages)
    if distro == "debian":
        if git(distro_plans, "rev-parse", "HEAD").decode().strip() != build["plans_revision"]:
            raise ValueError("Debian deployment checkout does not match the image producer's template pin")
        template = f"projects/qcom-deb-images/devices/{board}"
        device_root = distro_plans / "lava_test_plans"
        if not (device_root / template).is_file() and "deployments" in build:
            # Producer board names and LAVA project names can differ, e.g.
            # RB3Gen2's vision-kit package. Match the declared flash directory.
            directories = {item["directory"] for item in build["deployments"].get(board, [])}
            matches = [path for path in (device_root / "projects/qcom-deb-images/devices").glob("*")
                       if path.is_file() and any(directory in directories for directory in
                           re.findall(r'''{%\s*set\s+qdl_image_dir\s*=\s*["']([a-z0-9_-]+)["']\s*-?%}''',
                                      path.read_text(encoding="utf-8")))]
            if len(matches) == 1:
                template = matches[0].relative_to(device_root).as_posix()
            elif len(matches) > 1:
                raise ValueError(f"{board}: several pinned Debian devices declare the packaged flash directory")
        recovery = not (distro_plans / "lava_test_plans" / template).is_file()
        if recovery:
            template = f"devices/{board}"
        native_environment = plan_environment(distro_plans)
        native_values = dict(context, PROJECT="projects/qcom-deb-images/", BUILD_DOWNLOAD_URL=build["prefix"])
        native = native_environment.get_template(template).make_module(native_values)
        policy = native_environment.get_template("projects/qcom-deb-images/include/excluded-tests.jinja2").make_module(native_values)
        context["EXCLUDED_TESTS"] = getattr(native, "EXCLUDED_TESTS", policy.EXCLUDED_TESTS)
        context["native_excluded_groups"] = getattr(native, "EXCLUDED_TESTPLANS", policy.EXCLUDED_TESTPLANS)
        stages = deepcopy(native.qdl_stages)
        if not stages:
            raise ValueError(f"{board}: pinned device has no QDL stages")
        if "deployments" in build:
            layouts = [item for item in build["deployments"].get(board, []) if item["storage"] == stages[-1]["storage"]]
            if len(layouts) != 1:
                raise ValueError(f"{board}: no unique packaged layout for pinned QDL storage {stages[-1]['storage']}")
            layout = layouts[0]
            directory, rootfs, tarball = layout["directory"], layout["rootfs"], layout["tarball"]
            if not recovery and (directory, rootfs, tarball) != (native.qdl_image_dir, native.qdl_rootfs_image, native.qdl_tarball):
                raise ValueError(f"{board}: packaged layout differs from the pinned Debian device template")
            # A discovered directory alone is insufficient. Require each flash
            # stage's programmer, rawprogram and patch files before submitting.
            for stage in stages:
                required = [stage.get("firehose_program", native.firehose_program),
                            *stage.get("rawprogram", native.rawprogram).split(),
                            *stage.get("patch", native.patch).split()]
                for name in required:
                    pattern = str(PurePosixPath(stage.get("path", "")) / name)
                    if not any(fnmatchcase(path, pattern) for path in layout["files"]):
                        raise ValueError(f"{board}: packaged image lacks {pattern} required by the pinned QDL stage")
            if recovery:
                print(f"Recovered Debian {board} deployment from {template} at {build['plans_revision']} "
                      f"and verified {directory} in image build {build['id']}-{build['attempt']}")
            context.update(firehose_program=native.firehose_program, rawprogram=native.rawprogram, patch=native.patch)
        elif recovery:
            raise ValueError(f"{board}: no Debian device template or verified packaging inventory")
        else:
            # Previously saved requests retain their already-resolved layout.
            directory, rootfs, tarball = native.qdl_image_dir, native.qdl_rootfs_image, native.qdl_tarball
        filename = f"{build['release']}-{tarball}"
        username, hostname = "debian", "debian"
    elif distro == "ubuntu":
        filename = build["image_name"] + ".tar.gz"
        directory = f"{build['image_name']}/{board}"
        rootfs = f"{build['image_name']}/rootfs.img"
        # qcom-build-utils places each packaged storage in a sibling directory.
        # The rootfs is shared at the archive root.
        storages = build["storages"].get(board, []) if "storages" in build else None
        stages = ubuntu_qdl_stages(board, stages, storages)
        username, hostname = "qcom", "qcom"
    else:
        if len(stages) != 1 or stages[0]["storage"] != "ufs":
            raise ValueError(f"{target}: the CentOS publisher currently provides UFS packages only")
        filename = f"console-flash_{board}_ufs.tar.gz"
        directory, rootfs = ".", "rootfs.img"
        username, hostname = "qcom", "centos"
    context.update(PROJECT="lava-distros/", OS_INFO=distro,
                   ROOTFS_URL=build["prefix"] + filename, IMAGE_FILE_NAME=filename,
                   qdl_image_dir=directory, qdl_rootfs_image=rootfs, qdl_stages=stages,
                   AUTO_LOGIN_USERNAME=username, AUTO_LOGIN_PASSWORD=username,
                   AUTO_LOGIN_SU_COMMAND="sudo -i", AUTO_LOGIN_PASSWORD_PROMPT="Password",
                   BOOT_OS_PROMPT=[f"{username}@{hostname}", f"root@{hostname}"],
                   user_pre_boot_commands=["network_turn_on"])
    if distro in {"debian", "centos"}:
        context["AUTO_LOGIN_NEW_PASSWORD"] = NATIVE_NEW_PASSWORD
        context["AUTO_LOGIN_PASSWORD_CHANGE_PROMPTS"] = list(NATIVE_PASSWORD_CHANGE_PROMPTS)
    else:
        context["BOOT_OS_PROMPT"].append(r"password for qcom:")


def render_baseline(plans, target, context, config, native=None, distro_plans=None, image_profile=""):
    templates = plans / "lava_test_plans"
    plan_groups = {path.stem for path in (templates / "testplans/meta-qcom/qcom-distro/pre-merge").glob("*.yaml")}
    if plan_groups != set(config["groups"]):
        raise ValueError("meta-qcom pre-merge groups changed, review the controller's supported groups. "
                         f"Plan: {', '.join(sorted(plan_groups)) or 'none'}. "
                         f"Controller: {', '.join(config['groups'])}")
    environment = plan_environment(plans)
    if native:
        native_context(environment, target, context, native, distro_plans)
    context["device_type"] = f"projects/meta-qcom/devices/{target}"
    from jinja2 import TemplateNotFound
    try:
        device = environment.get_template(context["device_type"]).make_module(context)
    except TemplateNotFound as missing:
        # The machine template exists but extends a board template that the
        # pinned plans do not provide yet.
        raise TargetUnavailable(f"{target}: device template needs {missing.name}, "
                                "absent from the pinned lava-test-plans") from missing
    # Reuse the already rendered trusted device template, including inherited
    # device types. New meta-qcom machines do not need a duplicate local map.
    device_job = yaml.safe_load(str(device))
    device_type = device_job.get("device_type") if isinstance(device_job, dict) else None
    if not isinstance(device_type, str) or not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*", device_type):
        raise TargetUnavailable(f"{target}: pinned template must declare a literal Foundries device type")
    if target in config["targets"] and config["targets"][target] != device_type:
        raise TargetUnavailable(f"{target}: configured Foundries device type {config['targets'][target]} "
                                f"differs from the pinned template's {device_type}")
    context["expected_device_type"] = device_type
    excluded_groups = context.get("native_excluded_groups", getattr(device, "EXCLUDED_TESTPLANS", []))
    if not native or native["image_distro"] != "debian":
        context["EXCLUDED_TESTS"] = getattr(device, "EXCLUDED_TESTS", [])
    # The device template declares the suspend cycles the board completes as
    # TESTCASE_VARIABLES SUSPEND_MODES, a mapping of wake source (rtc, or
    # button for the lab's wake_up and wait_resume commands) to modes. That
    # contract is proposed in lava-test-plans PR #123; None means the template
    # declares nothing.
    variables = getattr(device, "TESTCASE_VARIABLES", None)
    modes = variables.get("SUSPEND_MODES") if isinstance(variables, dict) else None
    context["suspend_modes"] = modes if isinstance(modes, dict) else None
    jobs, excluded = {}, []
    context["excluded_definitions"] = []
    for group in config["groups"]:
        template = environment.get_template(f"testcases/{group}.yaml")
        namespace = template.make_module(context)
        if not isinstance(getattr(namespace, "all_tests", None), list):
            raise ValueError(f"meta-qcom {group} must declare its test definitions in all_tests")
        context["excluded_definitions"].extend((group, test) for test in namespace.all_tests
            if group + ".yaml" in excluded_groups or test["name"] in context["EXCLUDED_TESTS"] or not test.get("include", True))
        if group + ".yaml" in excluded_groups:
            excluded.append(f"{target}/{group}")
            continue
        excluded.extend(f"{target}/{group}/{test['name']}" for test in namespace.all_tests
                        if test["name"] in context["EXCLUDED_TESTS"] or not test.get("include", True))
        if not any(test["name"] not in context["EXCLUDED_TESTS"] and test.get("include", True)
                   for test in namespace.all_tests):
            excluded.append(f"{target}/{group} (no eligible definitions)")
            continue
        # This output is parsed as a LAVA job, never served as HTML.
        # nosemgrep: python.flask.security.xss.audit.direct-use-of-jinja2.direct-use-of-jinja2
        job = yaml.safe_load(template.render(context))
        if not native and image_profile.split("_", 1)[0] == "performance":
            # meta-qcom's performance images boot with quiet, so the kernel
            # banner is not a valid readiness signal. Keep the real login,
            # password, shell-prompt and kernel-error checks in LoginAction.
            for action in job["actions"]:
                boot = action.get("boot", {})
                if boot.get("method") == "minimal":
                    boot.setdefault("parameters", {})["kernel-start-message"] = ""
        if native:
            # Ubuntu's default qcom user requires its password for sudo.
            if native["image_distro"] == "ubuntu":
                for action in job["actions"]:
                    if action.get("boot", {}).get("method") == "minimal":
                        action["boot"]["auto_login"]["login_commands"].append("qcom")
            # Retain the producer's RB3Gen2 alias. LAVA owns its canonical
            # device-type mapping, aliases do not replace fixture tags.
            board = native["native_boards"][target]
            if board == "qcs6490-rb3gen2-vision-kit" or (native["image_distro"] == "debian" and board == "qcs6490-rb3gen2"):
                job["device_type"] = "qcs6490-rb3gen2-vision-kit"
                context["expected_device_type"] = job["device_type"]
        if not any(action.get("test", {}).get("definitions") for action in job["actions"]):
            raise ValueError(f"Mandatory group {group} rendered no tests")
        jobs[group] = job
    return jobs, excluded


def entries(job, inline=False):
    """Return the job's test definitions in action order; those the controller generates
    inline (dtb_overlays phases) only with inline=True, they name no suite YAML."""
    return [definition for action in job["actions"]
            for definition in action.get("test", {}).get("definitions", [])
            if inline or definition.get("from") != "inline"]


def effective_params(definition, documents):
    defaults = documents[definition["path"]].get("params") or {}
    return {key: "" if value is None else str(value)
            for key, value in (defaults | definition.get("params", {})).items()}


def invokes_helper(document, helper):
    """Recognize direct run.steps calls, excluding comments and printed filenames."""
    for step in document["run"]["steps"]:
        tokens = shlex.shlex(step, posix=True, punctuation_chars=";&|")
        tokens.whitespace_split = True
        command = True
        for token in tokens:
            if token and all(character in ";&|" for character in token):
                command = True
            elif command:
                if token in {"if", "then", "else", "do", "!", "command", "exec", "sh", "bash"}:
                    continue
                if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", token):
                    continue
                if PurePosixPath(token).name == PurePosixPath(helper).name:
                    return True
                command = False
    return False


# Declarations a suite YAML may carry under its top-level testkit mapping. A
# feature adds its key next to its own validator, for example
# TESTKIT_KEYS.add("name"), so features do not edit a shared list.
TESTKIT_KEYS = {"reboot"}


def testkit_declaration(document, path):
    """Return the testkit mapping of a suite YAML, empty when it declares none.

    Every key must be a registered declaration whose value is a mapping. Each
    feature validates the contents of its own key."""
    declaration = document.get("testkit")
    if declaration is None:
        return {}
    if (not isinstance(declaration, dict) or not declaration or set(declaration) - TESTKIT_KEYS or
            not all(isinstance(value, dict) for value in declaration.values())):
        raise ValueError(f"{path}: testkit may contain only {', '.join(sorted(TESTKIT_KEYS))} mappings")
    return declaration


def reboot_declaration(document, path):
    """Return the validated reboot declaration of a suite YAML, or None."""
    reboot = testkit_declaration(document, path).get("reboot")
    if reboot is None:
        return None
    if set(reboot) - {"mode", "minutes", "cycles"} or reboot.get("mode") not in REBOOT_MODES:
        raise ValueError(f"{path}: testkit.reboot.mode must be one of {', '.join(REBOOT_MODES)}")
    minutes = reboot.get("minutes")
    if minutes is not None and (isinstance(minutes, bool) or not isinstance(minutes, int) or not 1 <= minutes <= 120):
        raise ValueError(f"{path}: testkit.reboot.minutes must be 1..120")
    if not {"PHASE", "STATE_DIR"} <= set(document.get("params") or {}):
        raise ValueError(f"{path}: a reboot suite must declare the PHASE and STATE_DIR params")
    cycles = reboot.get("cycles")
    if cycles is not None and (reboot["mode"] == "crashdump" or not isinstance(cycles, str) or
                               cycles in {"PHASE", "STATE_DIR"} or cycles not in (document.get("params") or {})):
        raise ValueError(f"{path}: testkit.reboot.cycles must name a declared param of a warm or power-cycle suite")
    return reboot


# Suite YAMLs that install a published OSTree commit declare
#   testkit: {ostree_commit: {variants: [base, proprietary]}}
# and one OSTREE_COMMIT_<VARIANT> param per variant that run.steps passes on.
TESTKIT_KEYS.add("ostree_commit")


def ostree_commit_parameter(variant):
    return "OSTREE_COMMIT_" + variant.upper()


def ostree_commit_variants(document, path):
    """Return the validated OSTree commit variants a suite YAML installs, empty when none."""
    commit = testkit_declaration(document, path).get("ostree_commit")
    if commit is None:
        return ()
    variants = commit.get("variants")
    if (set(commit) != {"variants"} or not isinstance(variants, list) or not variants or
            not all(isinstance(variant, str) and variant in OSTREE_COMMIT_IMAGES for variant in variants) or
            len(set(variants)) != len(variants)):
        raise ValueError(f"{path}: testkit.ostree_commit.variants must be a nonempty list of distinct "
                         f"{', '.join(OSTREE_COMMIT_IMAGES)}")
    for variant in variants:
        parameter = ostree_commit_parameter(variant)
        if not all(yaml_parameter_use(document, parameter)):
            raise ValueError(f"{path}: an ostree_commit suite must declare the {parameter} param "
                             "and pass it in run.steps")
    return tuple(variants)


# Suite YAMLs that upgrade the flashed (FROM) build to a later (TO) build declare
#   testkit: {upgrade: {ostree: [base, proprietary], capsule: true}}
# with either key or both. ostree lists the images the suite can upgrade: the
# controller stages the TO bundle of the image the job flashed, as an update
# of the same image, and excludes the suite on other images. Each listed
# variant needs an UPGRADE_OSTREE_<VARIANT> param, capsule needs
# UPGRADE_CAPSULE, and every upgrade suite UPGRADE_FROM and UPGRADE_TO, all
# passed on by run.steps. See stage_upgrade for what is staged.
TESTKIT_KEYS.add("upgrade")


def upgrade_parameter(variant):
    return "UPGRADE_OSTREE_" + variant.upper()


def upgrade_variant(declaration, flashed_image):
    """The declared OSTree variant of the flashed image, empty when the suite cannot upgrade that image."""
    return next((variant for variant in declaration.get("ostree", ())
                 if OSTREE_COMMIT_IMAGES[variant] == flashed_image), "")


def upgrade_declaration(document, path):
    """Return the validated upgrade declaration, {} when none, else {ostree: (...), capsule: bool}."""
    upgrade = testkit_declaration(document, path).get("upgrade")
    if upgrade is None:
        return {}
    variants = upgrade.get("ostree", [])
    capsule = upgrade.get("capsule", False)
    if (not upgrade or set(upgrade) - {"ostree", "capsule"} or not isinstance(variants, list) or
            not all(isinstance(variant, str) and variant in OSTREE_COMMIT_IMAGES for variant in variants) or
            len(set(variants)) != len(variants) or ("ostree" in upgrade and not variants) or
            ("capsule" in upgrade and capsule is not True)):
        raise ValueError(f"{path}: testkit.upgrade takes ostree, a nonempty list of distinct "
                         f"{', '.join(OSTREE_COMMIT_IMAGES)}, and/or capsule: true")
    parameters = [upgrade_parameter(variant) for variant in variants] + ["UPGRADE_FROM", "UPGRADE_TO"]
    if capsule:
        parameters.append("UPGRADE_CAPSULE")
    for parameter in parameters:
        if not all(yaml_parameter_use(document, parameter)):
            raise ValueError(f"{path}: an upgrade suite must declare the {parameter} param and pass it in run.steps")
    return dict(ostree=tuple(variants), capsule=capsule)


def image_runs(value):
    """Split nightly_run into the flashed (FROM) and the upgrade (TO) producer run.

    RUN flashes RUN and upgrade suites take the newest later run, FROM..TO pins
    both, ..TO flashes the newest eligible run created before TO."""
    flashed, separator, upgrade = (value or "").partition("..")
    flashed, upgrade = flashed.strip(), upgrade.strip()
    if separator and not upgrade:
        raise ValueError("nightly_run FROM..TO needs the TO run. Give FROM alone to upgrade to the newest later run.")
    if separator and flashed == upgrade:
        raise ValueError("nightly_run FROM..TO names the same run twice")
    return flashed, upgrade


def reboot_cycles(params, reboot, path):
    """Return the number of resets of a reboot suite from its effective params."""
    if not reboot.get("cycles"):
        return 1
    value = str(params.get(reboot["cycles"], ""))
    if not value.isdigit() or not 1 <= int(value) <= REBOOT_CYCLES_MAX:
        raise ValueError(f"{path}: {reboot['cycles']} must be 1..{REBOOT_CYCLES_MAX}, got {value!r}")
    return int(value)


def timeout_minutes(timeout, default):
    """Convert a LAVA timeout mapping to whole minutes, rounding up."""
    if not isinstance(timeout, dict):
        return default
    seconds = (timeout.get("seconds", 0) + 60 * timeout.get("minutes", 0) +
               3600 * timeout.get("hours", 0) + 86400 * timeout.get("days", 0))
    return -(-seconds // 60) if seconds else default


def reboot_state_dir(job, name):
    """Persistent directory shared by the phases, beside the LAVA test workspace."""
    results = job.get("context", {}).get("lava_test_results_dir")
    if not results:
        # prepare_ostree_handoff() moves QDL login jobs to the OSTree workspace.
        qdl = any(action.get("deploy", {}).get("to") == "qdl" for action in job["actions"])
        login = any(action.get("boot", {}).get("method") == "minimal" and action["boot"].get("auto_login")
                    for action in job["actions"])
        results = OSTREE_WORKSPACE + "/lava-%s" if qdl and login else "/lava-%s"
    return str(PurePosixPath(results).parent / "testkit-state" / name)


def reset_login(boot):
    """Return the login boot after a reset: the first login's, without its forced password change.

    The change is done once, so a later login sends the new password and only
    the commands that follow the change exchange, and no longer waits for its
    prompts. A boot without the change exchange is returned unchanged.
    """
    boot = deepcopy(boot)
    prompts = boot.get("prompts") or []
    prompts = [prompts] if isinstance(prompts, str) else list(prompts)
    login = boot["auto_login"]
    commands = list(login.get("login_commands") or [])
    if not any(prompt in NATIVE_PASSWORD_CHANGE_PROMPTS for prompt in prompts):
        return boot
    password = login.get("password")
    if (len(commands) < 3 or commands[0] != password or commands[1] != commands[2] or
            not commands[1] or commands[1] == password):
        raise ValueError("the template login answers a password change, but its login commands do not start "
                         "with the current password and the new password twice")
    login["password"] = commands[1]
    if commands[3:]:
        login["login_commands"] = commands[3:]
    else:
        login.pop("login_commands", None)
    boot["prompts"] = [prompt for prompt in prompts if prompt not in NATIVE_PASSWORD_CHANGE_PROMPTS]
    return boot


def dtb_overlay_choice(choice, path, reboot, target, config):
    """Return the validated dtb_overlays token of a selection and the compatible it must add, ("", "") for none."""
    if "dtb_overlays" not in choice:
        return "", ""
    token = choice["dtb_overlays"]
    if not isinstance(token, str) or not DTB_OVERLAY_TOKEN.fullmatch(token):
        raise ValueError(f"dtb_overlays for {path} must be one VendorDtbOverlays token of 1..32 characters "
                         f"a-z, 0-9, _ or -, got {token!r}")
    if choice.get("fresh_boot") is not True:
        raise ValueError(f"{path}: dtb_overlays needs fresh_boot: true, the selected DTB boots in the "
                         "suite's own job and is restored at its end")
    if reboot:
        raise ValueError(f"{path} resets the board itself (testkit.reboot): dtb_overlays is offered only "
                         "for suites without a reboot declaration")
    targets = config.get("dtb_overlay_targets", {})
    if not isinstance(targets, dict) or not all(
            isinstance(tokens, dict) and all(isinstance(name, str) and DTB_OVERLAY_TOKEN.fullmatch(name) and
                                             isinstance(value, str) and DTB_OVERLAY_COMPATIBLE.fullmatch(value)
                                             for name, value in tokens.items())
            for tokens in targets.values()):
        raise ValueError("dtb_overlay_targets must map each target to {token: compatible the token's "
                         "configuration adds}")
    if target not in targets:
        raise ValueError(f"{path}: dtb_overlays needs a target whose UEFI selects the FIT DTB configuration "
                         f"from VendorDtbOverlays ({', '.join(sorted(targets)) or 'none configured'}), not {target}. "
                         "Select only those targets for this run.")
    if token not in targets[target]:
        raise ValueError(f"{path}: dtb_overlays '{token}' is not verified on {target} (verified: "
                         f"{', '.join(sorted(targets[target])) or 'none'}). A target/token pair is added to "
                         "dtb_overlay_targets only after a supervised run shows its configuration booting there.")
    return token, targets[target][token]


def reboot_layout(destination, definition, reboot, arm_minutes, verify_minutes, cycles=1):
    """Append the arm action, then cycles reboot and verify actions; return the definitions and added minutes."""
    mode = reboot["mode"]
    name = definition["name"]
    state = reboot_state_dir(destination, name)
    arm = deepcopy(definition) | {"name": name + "-arm"}
    arm["params"] = dict(definition.get("params", {}), PHASE="arm", STATE_DIR=state)
    if mode != "crashdump":
        # Expected names describe the verdict, which the verify phase publishes.
        arm.pop("expected", None)
    # The board resets during or after the arm phase. A skipped timeout lets the
    # job continue to the reboot and verify actions instead of ending Incomplete.
    destination["actions"].append({"test": {"timeout": {"minutes": arm_minutes, "skip": True},
                                            "definitions": [arm]}})
    added = arm_minutes
    if mode == "crashdump":
        boots = [action["boot"] for action in destination["actions"]
                 if action.get("boot", {}).get("method") == "qdl"]
        if not boots or not all(boot.get("ramdump") for boot in boots):
            raise ValueError(f"{definition['path']}: crashdump suites need the target's QDL boot with ramdump enabled")
        # The dump is taken during teardown, under its own ramdump_timeout window.
        added += max(timeout_minutes({"seconds": boot.get("ramdump_timeout", 900)}, 15) for boot in boots)
        return [arm], added
    logins = [action["boot"] for action in destination["actions"]
              if action.get("boot", {}).get("method") == "minimal" and action["boot"].get("auto_login")]
    if not logins:
        raise ValueError(f"{definition['path']}: {mode} reboot suites need a template login boot")
    # The first login already changed an expired password.
    try:
        boot = reset_login(logins[-1])
    except ValueError as error:
        raise ValueError(f"{definition['path']}: {error}") from None
    # warm: the arm phase reboots the board, LAVA waits for it to log in again.
    # power-cycle: LAVA resets the board power before waiting for the login.
    boot["reset"] = mode == "power-cycle"
    phases = [arm]
    for cycle in range(1, cycles + 1):
        destination["actions"].append({"boot": deepcopy(boot)})
        # Every verify phase but the last arms the next reset.
        last = cycle == cycles
        verify = deepcopy(definition) | {"name": name + ("-verify" if last else f"-verify-{cycle}")}
        verify["params"] = dict(definition.get("params", {}), PHASE="verify", STATE_DIR=state)
        if not last:
            verify.pop("expected", None)
        timeout = {"minutes": verify_minutes} if last else {"minutes": verify_minutes, "skip": True}
        destination["actions"].append({"test": {"timeout": timeout, "definitions": [verify]}})
        added += timeout_minutes(boot.get("timeout"), 15) + verify_minutes
        phases.append(verify)
    return phases, added


def dtb_overlay_definition(destination, key, phase, token, expect):
    """Return the inline definition of one dtb_overlays phase; key names the selection's definitions."""
    result, _ = DTB_OVERLAY_PHASES[phase]
    name = f"dtb-overlays-{key}-{phase}"
    state = reboot_state_dir(destination, f"dtb-overlays-{key}")
    arguments = " ".join(shlex.quote(str(value))
                         for value in (phase, token, state, result, DTB_OVERLAY_REBOOT_SECONDS, expect))
    steps = ["cat > dtb-overlays.sh <<'TESTKIT_DTB_OVERLAYS'" + DTB_OVERLAY_SCRIPT + "TESTKIT_DTB_OVERLAYS",
             f"sh ./dtb-overlays.sh {arguments} || true"]
    return {"from": "inline", "name": name, "path": f"inline/{name}.yaml", "expected": [result],
            "repository": {"metadata": {"format": "Lava-Test Test Definition 1.0", "name": name,
                                        "description": f"dtb_overlays {phase} phase for VendorDtbOverlays "
                                                       f"token {token}"},
                           "run": {"steps": steps}}}


def dtb_overlay_result_definition(item):
    """Return the manifest entry of a dtb_overlays phase, the only inline definitions a job may hold."""
    phase = DTB_OVERLAY_NAME.fullmatch(item.get("name", ""))
    if not phase:
        raise ValueError("All test definitions must use the exact PR archive")
    entry = dict(name=item["name"], path=item["path"], params={}, expected=item["expected"],
                 coverage="Setup", inline=True)
    if DTB_OVERLAY_PHASES[phase.group(1)][1]:
        # Its shell may end in the reboot it schedules, like a re-arming verify phase.
        entry["reboot"] = dict(mode="warm", phase=phase.group(1), rearm=True)
    return entry


def dtb_overlay_layout(destination, definition, token, minutes, setup=(), expect=""):
    """Run definition on a boot whose VendorDtbOverlays carries token, then restore the variable.

    expect is the compatible the token's configuration adds, required by active.

    Append select, a warm reboot login, active, the setup definitions, the
    definition, a power-cycle login, restore, a warm reboot login and check.
    Every test action before check may skip its timeout: a reset ends the
    select and restore shells, and a hung or failing test still reaches the
    power-cycle login and the restore. Return the inline definitions and the
    added minutes."""
    logins = [action["boot"] for action in destination["actions"]
              if action.get("boot", {}).get("method") == "minimal" and action["boot"].get("auto_login")]
    if not logins:
        raise ValueError(f"{definition['path']}: dtb_overlays needs a template login boot")
    try:
        boot = reset_login(logins[-1])
    except ValueError as error:
        raise ValueError(f"{definition['path']}: {error}") from None
    key = digest(dict(name=definition["name"], dtb_overlays=token))[:8]
    phases = {phase: dtb_overlay_definition(destination, key, phase, token, expect) for phase in DTB_OVERLAY_PHASES}
    boot_minutes = timeout_minutes(boot.get("timeout"), 15)

    def login(reset):
        destination["actions"].append({"boot": deepcopy(boot) | {"reset": reset}})
        return boot_minutes

    def test(items, duration, skip=True):
        timeout = {"minutes": duration, "skip": True} if skip else {"minutes": duration}
        destination["actions"].append({"test": {"timeout": timeout, "definitions": list(items)}})
        return duration

    added = test([phases["select"]], DTB_OVERLAY_MINUTES) + login(False)
    added += test([phases["active"]], DTB_OVERLAY_MINUTES)
    if setup:
        added += test(setup, DTB_OVERLAY_SETUP_MINUTES)
    added += test([definition], minutes)
    # A power reset gives the restore a fresh shell, whatever the test left behind.
    added += login(True) + test([phases["restore"]], DTB_OVERLAY_MINUTES) + login(False)
    added += test([phases["check"]], DTB_OVERLAY_MINUTES, skip=False)
    return list(phases.values()), added


# Paths a suite's files name outside its own directory: a relative ../ chain
# from the naming file's directory, or a literal suites/... path below Runner,
# each up to the first part that is expanded at run time.
SUITE_RELATIVE_REFERENCE = re.compile(r"(?<![\w.])((?:\.\./)+)([\w.+-]+(?:/[\w.+-]+)*)")
SUITE_LITERAL_REFERENCE = re.compile(r"(?<![\w.-])suites/([\w.+-]+(?:/[\w.+-]+)*)")
SUITE_REFERENCE_BYTES = 1 << 20
SUITE_REFERENCE_FILES = 1000


def suite_references(source, path):
    """Return the paths outside a definition's suite directory that the suite's files name.

    The validation summary counts them with the suite directory as files the
    tests use. Shared Runner code outside Runner/suites is counted there anyway.
    Every file below the suite directory is read (symlinks and files over
    SUITE_REFERENCE_BYTES skipped). A named file in another suite stands for its
    directory; a named file in an area directory above the suite (a shared
    helper) stands for itself, since that directory holds other suites. What
    such a helper names in turn is not followed. A suite directory with more
    than SUITE_REFERENCE_FILES entries is not read at all: the area directory
    above it is returned instead, which only ever keeps the review notice.
    """
    suite = PurePosixPath(path).parent
    directory = source / suite
    found = set()
    items = sorted(directory.rglob("*")) if directory.is_dir() else []
    if len(items) > SUITE_REFERENCE_FILES:
        return [str(suite.parent)]
    for item in items:
        if not item.is_file() or item.is_symlink() or item.stat().st_size > SUITE_REFERENCE_BYTES:
            continue
        base = PurePosixPath(item.relative_to(source).as_posix()).parent
        text = item.read_text(encoding="utf-8", errors="replace")
        candidates = [("Runner", "suites", *rest.rstrip(".").split("/"))
                      for rest in SUITE_LITERAL_REFERENCE.findall(text)]
        for ups, rest in SUITE_RELATIVE_REFERENCE.findall(text):
            ups, first = ups.count("../"), rest.rstrip(".").split("/")[0]
            # A relative path stands for the directory or file it enters;
            # ../suites/... is a literal path from a directory below Runner.
            if ups <= len(base.parts) and first != "suites":
                candidates.append(base.parts[:len(base.parts) - ups] + (first,))
        for parts in candidates:
            if any(part in {"", ".", ".."} for part in parts):
                continue
            target = PurePosixPath(*parts)
            if target.suffix.lower() in {".md", ".rst"}:
                # Documentation a README links to runs nothing.
                continue
            if (source / target).is_file() and target.parent not in suite.parents:
                target = target.parent
            # Not this suite, not an area directory above it.
            if (len(target.parts) < 3 or target.parts[:2] != ("Runner", "suites") or
                    target == suite or suite in target.parents or target in suite.parents):
                continue
            found.add(target)
    # A directory already listed covers the paths below it.
    return sorted(str(target) for target in found if not any(other in target.parents for other in found))


def group_for(suite):
    groups = {"Connectivity/BT/": "pre-merge-bt", "Connectivity/Bluetooth/": "pre-merge-bt",
              "Multimedia/Audio/": "pre-merge-audio", "Multimedia/Graphics/": "pre-merge-display-gfx",
              "Multimedia/Display/": "pre-merge-display-gfx",
              "Multimedia/Video/": "pre-merge-gstr-video", "Multimedia/Camera/": "pre-merge-camera"}
    return next((group for prefix, group in groups.items() if prefix in suite), "pre-merge-basic")


# A suspend/resume pair (config suspend_pairs) records the state before the
# suspend in one suite and checks the cycle in another. Both halves validate
# one cycle only when they and the suspend run in one job, on one boot, in the
# order pre, suspend and wake, resume, with the same state file, mode and
# result suffix. Run alone, the resume half can only fail on a missing state
# file. The suspend steps follow lava-test-plans testcases/suspend-resume.yaml,
# with the RTC wake as proposed in lava-test-plans PR #123.
SUSPEND_MODES = ("default", "s2idle", "shallow", "deep")
SUSPEND_WAKES = ("rtc", "button")
SUSPEND_CYCLES_MAX = 8
SUSPEND_FIXED_PARAMS = ("STATE_FILE", "SUSPEND_MODE")
SUSPEND_SUFFIX_PARAM = "SUSPEND_RES_SUFFIX"
SUSPEND_SELECTION_KEYS = {"path", "group", "params", "cycles", "tags", "minutes", "fresh_boot"}
SUSPEND_ENTRY_MINUTES = 1
SUSPEND_BUTTON_COMMAND_MINUTES = 2
SUSPEND_BUTTON_INHIBIT_SECONDS = "300"
# The prompt the meta-qcom boot also accepts (include/boot_target/boot_os_prompt.jinja2).
SHELL_PROMPT_FALLBACK = "root@(.*):[/~]#"


def suspend_pairs(config):
    """Return the validated suspend_pairs declarations of the controller config."""
    pairs = config.get("suspend_pairs", [])
    if not isinstance(pairs, list):
        raise ValueError("suspend_pairs must be a list")
    for pair in pairs:
        if (not isinstance(pair, dict) or set(pair) - {"pre", "resume", "group", "cycles", "rtc_wake_seconds", "minutes"} or
                not all(isinstance(pair.get(key), str) and pair[key] for key in ("pre", "resume", "group")) or
                pair["pre"] == pair["resume"]):
            raise ValueError("suspend_pairs entries need distinct pre and resume suites and a group")
        if pair["group"] not in config["groups"]:
            raise ValueError(f"suspend_pairs group {pair['group']} is not a configured execution group")
        seconds = pair.get("rtc_wake_seconds", 30)
        minutes = pair.get("minutes", 5)
        if any(isinstance(value, bool) or not isinstance(value, int) for value in (seconds, minutes)) or \
                not 5 <= seconds <= 600 or not 1 <= minutes <= 120:
            raise ValueError("suspend_pairs rtc_wake_seconds must be 5..600 and minutes 1..120")
    return pairs


def suspend_cycles(value, suffixed):
    """Validate a list of suspend cycles, {mode, wake} each; return (mode, wake) tuples."""
    if not isinstance(value, list) or not 1 <= len(value) <= SUSPEND_CYCLES_MAX:
        raise ValueError(f"Suspend cycles must be a list of 1..{SUSPEND_CYCLES_MAX} objects")
    cycles = []
    for item in value:
        if not isinstance(item, dict) or set(item) - {"mode", "wake"}:
            raise ValueError("A suspend cycle is an object with mode and wake only")
        mode, wake = item.get("mode", "default"), item.get("wake", "rtc")
        if mode not in SUSPEND_MODES:
            raise ValueError(f"Suspend cycle mode must be one of {', '.join(SUSPEND_MODES)}, got {mode!r}")
        if wake not in SUSPEND_WAKES:
            raise ValueError(f"Suspend cycle wake must be one of {', '.join(SUSPEND_WAKES)}, got {wake!r}")
        cycles.append((mode, wake))
    keys = cycles if suffixed else [mode for mode, wake in cycles]
    if len(set(keys)) != len(keys):
        raise ValueError("Suspend cycles repeat a " + ("mode and wake source" if suffixed else "mode") +
                         ": each cycle must publish its own result names" +
                         ("" if suffixed else f" (the suite YAMLs declare no {SUSPEND_SUFFIX_PARAM})"))
    return cycles


def expand_result_id(word, params):
    """Expand ${NAME} and ${NAME:+WORD} like the shell does for a result name."""
    previous = None
    while previous != word:
        previous = word
        word = re.sub(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}", lambda match: params.get(match.group(1), ""), word)
        word = re.sub(r"\$\{([A-Za-z_][A-Za-z0-9_]*):\+([^${}]*)\}",
                      lambda match: match.group(2) if params.get(match.group(1), "") else "", word)
    if "$" in word or not re.fullmatch(r"[A-Za-z0-9_.-]+", word):
        raise ValueError(f"Cannot derive a result name from {previous!r}")
    return word


def strict_result_id(document, params, path):
    """The result name a definition publishes through send-to-lava.sh --expected-testcase-id."""
    for step in document["run"]["steps"]:
        try:
            tokens = shlex.split(step)
        except ValueError:
            continue
        if "--expected-testcase-id" in tokens[:-1]:
            return expand_result_id(tokens[tokens.index("--expected-testcase-id") + 1], params)
    raise ValueError(f"{path}: a suspend pair definition must publish its result with "
                     "send-to-lava.sh --expected-testcase-id")


def suspend_state_file(value, mode, wake):
    """A state file per cycle, beside the YAML's own default path."""
    state = PurePosixPath(value or "/tmp/pre-suspend-state.txt")
    return str(state.with_name(f"{state.stem}-{wake}-{mode}{state.suffix}"))


def suspend_command(mode, wake, rtc_seconds):
    """The background suspend of one cycle and its markers.

    The suspend starts five seconds later so that the console stays usable.
    The RTC wake uses the first RTC with a writable wake alarm and prints it.
    The console loglevel is raised for the cycle so that "PM: suspend entry"
    reaches it. An explicit mode puts the selected mem_sleep entry back after
    the cycle, so that a later default cycle runs in the kernel default. The
    markers are printed once the write to /sys/power/state returns: a failed
    write prints its status and error, then a second marker, so that the job
    reaches the shell whether or not the suspend entry was printed and
    Resume_Check reports the failed cycle. The arithmetic keeps the echoed
    command from matching the markers."""
    parts = ["sleep 5"]
    if mode != "default":
        parts.append(f'grep -qw {mode} /sys/power/mem_sleep || '
                     '{ echo "lava-suspend-unsupported-$((2 + 1)): $(cat /sys/power/mem_sleep)"; exit; }')
        parts.append(r"old=$(sed -n 's/.*\[\([a-z0-9]*\)\].*/\1/p' /sys/power/mem_sleep)")
    # A long flush must not eat into the RTC alarm.
    parts.append("sync")
    if wake == "rtc":
        parts.append('W=; for A in /sys/class/rtc/rtc*/wakealarm; do [ -w "$A" ] && { W=$A; break; }; done')
        parts.append(f'[ -n "$W" ] && echo 0 > $W && echo +{rtc_seconds} > $W || '
                     '{ echo "lava-rtc-unavailable-$((2 + 1)): $(ls /sys/class/rtc)"; exit; }')
        parts.append('echo "suspend wake alarm: $W ($(cat ${W%/wakealarm}/name)) +' + str(rtc_seconds) + ' s"')
    parts.append("read level rest < /proc/sys/kernel/printk; echo 7 > /proc/sys/kernel/printk")
    parts.append((f"echo {mode} > /sys/power/mem_sleep && " if mode != "default" else "") +
                 "err=$(echo mem 2>&1 > /sys/power/state); ret=$?")
    parts.append("echo $level > /proc/sys/kernel/printk")
    if mode != "default":
        parts.append('[ -n "$old" ] && echo $old > /sys/power/mem_sleep')
    parts.append('[ $ret = 0 ] && echo "lava-resumed-$((2 + 1))" || '
                 '{ echo "lava-suspend-failed-$((2 + 1)): status $ret $err"; echo "lava-suspend-ended-$((2 + 1))"; }')
    return "(" + "; ".join(parts) + ") &"


def suspend_cycle_actions(cycle, mode, wake, rtc_seconds, prompts):
    """Return the suspend, optional button wake and resume actions of one cycle, and their minutes.

    Only a controller precondition (a mode the board does not offer, no
    settable RTC wake alarm) ends the job. A failed suspend is a result:
    the steps record it and go on to the shell, so that Resume_Check
    publishes the FAIL with its suspend_stats evidence and the later cycles
    still run. The failed write prints two markers. The entry step takes the
    first when the write fails before the suspend entry, the resume step
    takes whichever comes next."""
    failed = {"message": "lava-suspend-failed-3"}
    ended = {"message": "lava-suspend-ended-3"}
    failures = []
    if mode != "default":
        failures.append({"message": "lava-suspend-unsupported-3", "exception": "TestError",
                         "error": f"{mode} not in /sys/power/mem_sleep"})
    if wake == "rtc":
        failures.append({"message": "lava-rtc-unavailable-3", "exception": "TestError",
                         "error": "no settable RTC wake alarm in /sys/class/rtc"})
    failures.append(dict(failed))
    actions = [{"test": {"timeout": {"minutes": SUSPEND_ENTRY_MINUTES}, "interactive": [
        {"name": f"suspend-{cycle}", "prompts": ["PM: suspend entry"],
         "script": [{"name": f"suspend-{cycle}-entry", "command": suspend_command(mode, wake, rtc_seconds),
                     "failures": failures, "wait_for_prompt": False}]}]}}]
    minutes = SUSPEND_ENTRY_MINUTES
    if wake == "button":
        # wait_resume before wake_up lets the board finish suspending, the one
        # after it lets the board resume before the next step.
        for command in ("wait_resume", "wake_up", "wait_resume"):
            actions.append({"command": {"name": command, "timeout": {"minutes": SUSPEND_BUTTON_COMMAND_MINUTES}}})
            minutes += SUSPEND_BUTTON_COMMAND_MINUTES
    resume_minutes = (rtc_seconds + 59) // 60 + 2 if wake == "rtc" else 2
    # The test shell waits for the last prompts an interactive step set, so
    # hand it the shell prompt again.
    actions.append({"test": {"timeout": {"minutes": resume_minutes}, "interactive": [
        {"name": f"resume-{cycle}", "prompts": ["lava-resumed-3"],
         "script": [{"name": f"resume-{cycle}-returned", "command": None,
                     "failures": [dict(failed), dict(ended)], "wait_for_prompt": False}]},
        {"name": f"shell-{cycle}", "prompts": prompts,
         "script": [{"name": f"shell-{cycle}-prompt", "command": ""}]}]}})
    return actions, minutes + resume_minutes


def suspend_pair_choice(pair, paths, documents, selections):
    """Merge the selections of both halves into one pair choice, refusing any that splits them."""
    merged, params = {}, {"pre": {}, "resume": {}}
    for role in ("pre", "resume"):
        suite, path = pair[role], paths[role]
        if suite not in selections:
            continue
        choice = selections[suite]
        if not isinstance(choice, dict):
            raise ValueError(f"Selection for {suite} must be one object: the suspend pair runs both halves "
                             "in one job, list more modes under cycles")
        unknown = set(choice) - SUSPEND_SELECTION_KEYS
        if "dtb_overlays" in unknown:
            raise ValueError(f"Selection for {suite} cannot set dtb_overlays: the suspend pair runs on the "
                             "board's default DTB")
        if unknown:
            raise ValueError(f"Selection for {suite} cannot set {', '.join(sorted(unknown))}: "
                             "the controller names the results of both halves of the suspend pair")
        if choice.get("path", path) != path:
            raise ValueError(f"Selection for {suite} must run {path}: {choice['path']} would run one half "
                             "of the suspend pair without the other")
        if choice.get("fresh_boot", True) is not True:
            raise ValueError(f"{suite} is half of a suspend pair and always runs in its own fresh_boot job")
        values = choice.get("params", {})
        if not isinstance(values, dict) or set(values) - set(documents[path].get("params") or {}):
            raise ValueError(f"Unknown YAML parameters for {path}")
        if any(isinstance(value, (dict, list)) for value in values.values()):
            raise ValueError(f"YAML parameters must be scalar values for {path}")
        fixed = sorted(set(values) & {*SUSPEND_FIXED_PARAMS, SUSPEND_SUFFIX_PARAM})
        if fixed:
            raise ValueError(f"Selection for {suite} cannot set {', '.join(fixed)}: the controller sets them "
                             "alike on both halves of each cycle, choose modes with cycles")
        params[role] = values
        for key in ("group", "cycles", "tags", "minutes"):
            if key in choice:
                if key in merged and merged[key] != choice[key]:
                    raise ValueError(f"Selections for {pair['pre']} and {pair['resume']} disagree on {key}: "
                                     "both halves run in one job")
                merged[key] = choice[key]
    if merged.get("group", pair["group"]) != pair["group"]:
        raise ValueError(f"The suspend pair runs in {pair['group']}, not {merged['group']}")
    tags = merged.get("tags", [])
    if not isinstance(tags, list) or not all(isinstance(tag, str) and tag.strip() == tag and tag for tag in tags):
        raise ValueError("tags must be a list of nonempty LAVA tag names")
    minutes = merged.get("minutes", pair.get("minutes", 5))
    if isinstance(minutes, bool) or not isinstance(minutes, int) or not 1 <= minutes <= 120:
        raise ValueError("Addition timeout must be 1..120 minutes")
    configured = "cycles" not in merged
    cycles = merged["cycles"] if not configured else pair.get("cycles", [{"mode": "default", "wake": "rtc"}])
    return cycles, configured, params, tags, minutes


def suspend_offered_cycles(cycles, suspend_modes, configured, suffixed):
    """Keep the cycles the device template offers; return (kept, [((mode, wake), reason)]).

    suspend_modes is the template's SUSPEND_MODES mapping of wake source to
    the modes a cycle completes in, or None when it declares none. A
    configured default-mode cycle takes the first mode the template lists for
    its wake source, then for the other one. A selected cycle runs only where
    the template lists its wake source and mode. Without SUSPEND_MODES, which
    no template at the pinned lava-test-plans revision declares yet, the RTC
    cycles run unchecked and button cycles are not offered."""
    if suspend_modes is None:
        return ([(mode, wake) for mode, wake in cycles if wake != "button"],
                [((mode, wake), f"button-{mode} cycle not offered: the device template declares no button wake "
                  "(SUSPEND_MODES button entry for the lab wake_up and wait_resume commands)")
                 for mode, wake in cycles if wake == "button"])
    listed = {wake: [mode for mode in modes if mode in SUSPEND_MODES]
              for wake, modes in suspend_modes.items()
              if wake in SUSPEND_WAKES and isinstance(modes, (list, tuple))}
    kept, dropped, keys = [], [], set()
    for mode, wake in cycles:
        if configured and mode == "default" and "default" not in listed.get(wake, []):
            for candidate in (wake, *(other for other in SUSPEND_WAKES if other != wake)):
                if listed.get(candidate):
                    mode, wake = listed[candidate][0], candidate
                    break
        if not listed.get(wake):
            dropped.append(((mode, wake), f"{wake}-{mode} cycle not offered: the device template declares no "
                            f"{wake} wake (SUSPEND_MODES)"))
        elif mode not in listed[wake]:
            dropped.append(((mode, wake), f"{wake}-{mode} cycle not offered: the device template SUSPEND_MODES "
                            f"lists {', '.join(listed[wake])} for {wake} wake"))
        elif ((mode, wake) if suffixed else mode) not in keys:
            # A configured cycle resolved to one already kept publishes the same results.
            keys.add((mode, wake) if suffixed else mode)
            kept.append((mode, wake))
    return kept, dropped


def suspend_pair_tests(jobs, pair, affected, documents, by_suite, selections, source_url,
                       excluded_definitions, suspend_modes=None):
    """Render the pair in one fresh-boot job: per cycle pre, suspend and wake, resume.

    Return the manifest rows and the definitions added."""
    paths = {}
    for role in ("pre", "resume"):
        suite = pair[role]
        path = f"{suite}/{PurePosixPath(suite).name}.yaml"
        if path not in by_suite.get(suite, []) or path not in documents:
            raise ValueError(f"Suspend pair definition {path} is missing from the PR revision")
        # A second YAML of either suite has no partner: it would run one half alone.
        others = sorted((set(affected.get(suite, ())) & set(by_suite.get(suite, []))) - {path})
        if others:
            raise ValueError(f"{', '.join(others)} would run one half of the suspend pair without the other; "
                             f"only {path} runs, paired with its partner in one job")
        for parameter in SUSPEND_FIXED_PARAMS:
            if parameter not in (documents[path].get("params") or {}):
                raise ValueError(f"{path}: a suspend pair definition must declare the {parameter} param")
        paths[role] = path
    declared = [SUSPEND_SUFFIX_PARAM in (documents[paths[role]].get("params") or {}) for role in ("pre", "resume")]
    if any(declared) and not all(declared):
        raise ValueError(f"Both halves of the suspend pair must declare {SUSPEND_SUFFIX_PARAM}, or neither: "
                         "their result names would differ")
    suffixed = all(declared)
    for role, partner in (("pre", "resume"), ("resume", "pre")):
        if pair[role] in affected and pair[partner] not in affected:
            print(f"{pair[role]} runs with {pair[partner]}: a suspend/resume pair runs in one job", flush=True)
    reasons = sorted(set(affected.get(pair["pre"], ())) | set(affected.get(pair["resume"], ())))
    requested, configured, params, tags, minutes = suspend_pair_choice(pair, paths, documents, selections)
    cycles = suspend_cycles(requested, suffixed)
    group = pair["group"]
    rows = []

    def excluded_row(reason):
        rows.extend(dict(suite=pair[role], path=paths[role], group=group, reasons=reasons,
                         disposition=f"excluded: {reason}") for role in ("pre", "resume"))

    template_excluded = any(old_group == group and old["path"] in paths.values()
                            for old_group, old in excluded_definitions)
    if group not in jobs or template_excluded:
        rows.extend(dict(suite=pair[role], path=paths[role], group=group, reasons=reasons,
                         disposition="excluded by target template") for role in ("pre", "resume"))
        return rows, []
    cycles, dropped = suspend_offered_cycles(cycles, suspend_modes, configured, suffixed)
    for _, reason in dropped:
        print(f"Excluded {paths['pre']} with {paths['resume']}: {reason}", flush=True)
        excluded_row(reason)
    if not cycles:
        return rows, []
    choice = dict(pre=paths["pre"], resume=paths["resume"], cycles=cycles, params=params)
    name = "pr-suspend-pair-" + digest(choice)[:8]
    unique = group + "-" + name
    if unique in jobs:
        raise ValueError(f"Duplicate suspend pair selection: {paths['pre']}")
    destination = deepcopy(jobs[group])
    destination["actions"] = [action for action in destination["actions"] if "test" not in action]
    logins = [action["boot"] for action in destination["actions"]
              if action.get("boot", {}).get("method") == "minimal" and action["boot"].get("auto_login")]
    if not logins:
        raise ValueError(f"{paths['pre']}: the suspend pair needs a template login boot")
    prompts = logins[-1].get("prompts") or []
    prompts = [prompts] if isinstance(prompts, str) else list(prompts)
    prompts += [SHELL_PROMPT_FALLBACK] if SHELL_PROMPT_FALLBACK not in prompts else []
    rtc_seconds = pair.get("rtc_wake_seconds", 30)
    added_minutes, phases = 0, {"pre": [], "resume": []}
    state_default = effective_params({"path": paths["pre"]}, documents)["STATE_FILE"]
    for mode, wake in cycles:
        cycle = f"{wake}-{mode}"
        common = dict(STATE_FILE=suspend_state_file(state_default, mode, wake), SUSPEND_MODE=mode)
        if suffixed:
            common[SUSPEND_SUFFIX_PARAM] = wake
        definitions = {}
        for role in ("pre", "resume"):
            path = paths[role]
            values = dict(params[role], **common)
            if (role == "pre" and wake == "button" and "INHIBIT_POWER_KEY" in (documents[path].get("params") or {})
                    and "INHIBIT_POWER_KEY" not in params[role]):
                # logind powers the board off on the power key press that wakes it.
                values["INHIBIT_POWER_KEY"] = SUSPEND_BUTTON_INHIBIT_SECONDS
            stem = re.sub(r"[^A-Za-z0-9_-]", "-", Path(path).stem)
            # Kernel messages after a resume must not split a result line.
            definition = dict(path=path, params=values, name=f"{name}-{stem}-{cycle}", repository=source_url,
                              **{"from": "url", "strip-components": 1, "lava-signal": "kmsg"})
            definition["expected"] = [strict_result_id(documents[path], effective_params(definition, documents), path)]
            definitions[role] = definition
            phases[role].append(definition)
        destination["actions"].append({"test": {"timeout": {"minutes": minutes}, "definitions": [definitions["pre"]]}})
        actions, cycle_minutes = suspend_cycle_actions(cycle, mode, wake, rtc_seconds, prompts)
        destination["actions"].extend(actions)
        destination["actions"].append({"test": {"timeout": {"minutes": minutes},
                                                "definitions": [definitions["resume"]]}})
        added_minutes += 2 * minutes + cycle_minutes
    destination["timeouts"]["job"]["minutes"] += added_minutes
    if tags:
        destination["tags"] = sorted(set(destination.get("tags", [])) | set(tags))
    jobs[unique] = destination
    print(f"Suspend pair {paths['pre']} + {paths['resume']}: " +
          ", ".join(f"{wake}-{mode}" for mode, wake in cycles) + f" in {unique}", flush=True)
    for role in ("pre", "resume"):
        rows.append(dict(suite=pair[role], path=paths[role], group=group, params=params[role],
                         execution_group=unique, definitions=[item["name"] for item in phases[role]],
                         reasons=reasons, disposition="added with suspend cycle"))
    return rows, phases["pre"] + phases["resume"]


def append_tests(jobs, affected, documents, by_suite, selections, config, source_url, source=None,
                 include_meta_qcom=True, excluded_definitions=(), ostree_image=False, upgrade_unavailable=None,
                 suspend_modes=None, target=None):
    """Append the affected suites to the board's jobs.

    upgrade_unavailable(path, params) names why an upgrade suite has no TO
    build on this board, empty when it has one. suspend_modes is the board
    template's SUSPEND_MODES mapping of wake source to suspend modes, None
    when it declares none. target is the board, which must be one of the
    config's dtb_overlay_targets for a dtb_overlays selection."""
    manifest = []
    selected = set()
    baseline = [(group, definition) for group, job in jobs.items() for definition in entries(job)]
    owners = sorted(set(by_suite) | set(affected), key=len, reverse=True)
    paired = set()
    for pair in suspend_pairs(config):
        if pair["pre"] not in affected and pair["resume"] not in affected:
            continue
        rows, definitions = suspend_pair_tests(jobs, pair, affected, documents, by_suite, selections, source_url,
                                               excluded_definitions, suspend_modes)
        manifest.extend(rows)
        selected.update(id(item) for item in definitions)
        paired.update((pair["pre"], pair["resume"]))
    for suite, reasons in sorted(affected.items()):
        if suite in paired:
            continue
        candidates = by_suite.get(suite, [])
        explicit = selections.get(suite)
        if suite in selections and (not isinstance(explicit, (dict, list)) or not explicit):
            raise ValueError(f"Selection for {suite} must be an object or a nonempty list of objects")
        runtime_changed = any(reason not in candidates for reason in reasons)
        changed_yamls = [path for path in candidates if path in reasons]
        covered = [(group, old) for group, old in baseline if owning_suite(old["path"], owners) == suite]
        for group, old in covered:
            if old["path"] not in documents:
                raise ValueError(f"Missing selected baseline YAML in PR: {old['path']}")
            if reboot_declaration(documents[old["path"]], old["path"]):
                raise ValueError(f"{old['path']} resets the board and cannot run in a shared meta-qcom job")
        # A runner or associated asset change keeps every eligible configuration
        # of the selected suite, including existing parameter variants.
        if not explicit and covered and runtime_changed:
            for group, old in covered:
                selected.add(id(old))
                manifest.append(dict(suite=suite, path=old["path"], group=group,
                                     params=old.get("params", {}), execution_group=group,
                                     definitions=[old["name"]], reasons=sorted(reasons),
                                     disposition="covered by baseline" if include_meta_qcom else "selected from baseline"))
            changed_yamls = [path for path in changed_yamls if not any(old["path"] == path for group, old in covered)]
            if not changed_yamls:
                continue
        if not explicit and "/Camera_NHX" in suite:
            raise ValueError("Camera_NHX needs an explicit compatible selection and image")
        if explicit:
            choices = explicit if isinstance(explicit, list) else [explicit]
        else:
            default = f"{suite}/{Path(suite).name}.yaml"
            paths = changed_yamls or ([default] if default in candidates else candidates)
            if not paths or (not changed_yamls and len(paths) != 1):
                raise ValueError(f"Select YAML and group for {suite}, candidates: {', '.join(candidates) or 'none'}")
            choices = []
            for path in paths:
                instances = [(group, old) for group, old in covered if old["path"] == path]
                if not instances:
                    instances = [(group, old) for group, old in excluded_definitions if old["path"] == path]
                if instances:
                    choices.extend(dict(path=path, group=group, params=old.get("params", {}))
                                   for group, old in instances)
                else:
                    choices.append({"path": path, "group": group_for(suite)})
        for choice in choices:
            if not isinstance(choice, dict) or not all(isinstance(choice.get(key), str) for key in ("path", "group")):
                raise ValueError(f"Selection for {suite} must specify path and group")
            path = choice["path"]
            if path not in candidates:
                raise ValueError(f"{path} does not invoke {suite}")
            group = choice["group"]
            if group not in config["groups"]:
                raise ValueError(f"Unknown execution group: {group}")
            params = choice.get("params", {})
            if not isinstance(params, dict) or set(params) - set(documents[path].get("params") or {}):
                raise ValueError(f"Unknown YAML parameters for {path}")
            if any(isinstance(value, (dict, list)) for value in params.values()):
                raise ValueError(f"YAML parameters must be scalar values for {path}")
            if "fresh_boot" in choice and not isinstance(choice["fresh_boot"], bool):
                raise ValueError("fresh_boot must be a JSON boolean")
            reboot = reboot_declaration(documents[path], path)
            if reboot and ({"PHASE", "STATE_DIR"} & set(params) or choice.get("fresh_boot") is False):
                raise ValueError(f"{path} resets the board: the controller sets PHASE and STATE_DIR "
                                 "and always runs it in an isolated job")
            token, expect = dtb_overlay_choice(choice, path, reboot, target, config)
            if "expected" in choice and (not isinstance(choice["expected"], list) or
                                         not all(isinstance(name, str) and name for name in choice["expected"])):
                raise ValueError("expected must be a list of result names")
            tags = choice.get("tags", [])
            if (not isinstance(tags, list) or
                    not all(isinstance(tag, str) and tag.strip() == tag and tag for tag in tags)):
                raise ValueError("tags must be a list of nonempty LAVA tag names")
            definition = dict(path=path, params=params)
            # The same YAML may be eligible in one group/configuration and
            # excluded in another. Do not turn an exclusion into a new addition.
            excluded = any(old_group == group and old["path"] == path and
                           effective_params(old, documents) == effective_params(definition, documents)
                           for old_group, old in excluded_definitions)
            if group not in jobs or excluded:
                manifest.append(dict(suite=suite, path=path, group=group, reasons=sorted(reasons),
                                     disposition="excluded by target template"))
                continue
            upgrade = upgrade_declaration(documents[path], path)
            exclusion = ""
            if (ostree_commit_variants(documents[path], path) or upgrade.get("ostree")) and not ostree_image:
                exclusion = OSTREE_IMAGE_REQUIRED
            elif upgrade and upgrade_unavailable:
                exclusion = upgrade_unavailable(path, effective_params(dict(path=path, params=params), documents))
            if exclusion:
                # Never a silent skip: the manifest and the log name the reason.
                print(f"Excluded {path}: {exclusion}", flush=True)
                manifest.append(dict(suite=suite, path=path, group=group, params=params, reasons=sorted(reasons),
                                     disposition=f"excluded: {exclusion}"))
                continue
            required_group = group_for(suite)
            required_tags = set(jobs.get(required_group, {}).get("tags", []))
            if required_tags - (set(jobs[group].get("tags", [])) | set(tags)):
                raise ValueError(f"{path} requires the device tags from {required_group}: "
                                 f"{', '.join(sorted(required_tags))}. Select that group or retain its tags.")
            execution_group = group
            # Do not collapse baseline instances, only avoid equivalent additions.
            equivalent = [old for old_group, old in baseline if old["path"] == path and old_group == group and
                          effective_params(old, documents) == effective_params(definition, documents)]
            if equivalent and not choice.get("fresh_boot", False) and not reboot:
                selected.update(id(old) for old in equivalent)
                selected_names = [old["name"] for old in equivalent]
                disposition = "covered by baseline" if include_meta_qcom else "selected from baseline"
            else:
                # Dispatcher names exclude dots and other punctuation, even
                # when the source YAML filename contains a model extension.
                # Hash the original choice so normalized stems stay distinct.
                stem = re.sub(r"[^A-Za-z0-9_-]", "-", Path(path).stem)
                name = "pr-" + stem + "-" + digest(choice)[:8]
                definition.update(name=name, repository=source_url,
                                  **{"from": "url", "strip-components": 1})
                selected_names = [name]
                if choice.get("expected"):
                    definition["expected"] = choice["expected"]
                minutes = int(choice.get("minutes", config["addition_minutes"]))
                if not 1 <= minutes <= 120:
                    raise ValueError("Addition timeout must be 1..120 minutes")
                # The reboot declaration is the explicit isolation request.
                fresh = choice.get("fresh_boot", False) or bool(reboot)
                steps = " ".join(documents[path]["run"]["steps"]).lower()
                risky = any(word in (path + " " + steps + json.dumps(effective_params(definition, documents))).lower()
                            for word in ("crash", "inject", "unbind", "reboot"))
                if risky and source is not None and path in config.get("passive_definitions", []):
                    # Only the reviewed definition and runner from the trusted
                    # controller may bypass a name-based false alarm. A PR edit
                    # or parameter override still needs explicit isolation.
                    trusted_path = ROOT / path
                    runner = Path(suite) / "run.sh"
                    if trusted_path.is_file() and (ROOT / runner).is_file() and (source / runner).is_file():
                        trusted = yaml.safe_load(trusted_path.read_text(encoding="utf-8"))
                        if (documents[path] == trusted and
                                (source / runner).read_bytes() == (ROOT / runner).read_bytes() and
                                effective_params(definition, documents) ==
                                effective_params({"path": path}, {path: trusted})):
                            risky = False
                if risky and not reboot and (not explicit or not fresh):
                    raise ValueError(f"{path} needs an explicit fresh_boot selection")
                destination = jobs[group]
                setup = []
                if fresh:
                    unique = group + "-" + name
                    execution_group = unique
                    if unique in jobs:
                        raise ValueError(f"Duplicate fresh-boot selection: {path}")
                    destination = deepcopy(jobs[group])
                    destination["actions"] = [action for action in destination["actions"] if "test" not in action]
                    # Preserve required Weston setup on a fresh graphics boot.
                    setup = [deepcopy(item) for old_group, item in baseline if old_group == group
                             and "Weston_Runtime_Preflight" in item["path"]]
                    if setup and not token:
                        # With dtb_overlays it runs on the selected DTB's boot instead.
                        destination["actions"].append({"test": {"timeout": {"minutes": 10}, "definitions": setup}})
                    jobs[unique] = destination
                if reboot:
                    phases, added = reboot_layout(destination, definition, reboot, minutes,
                                                  reboot.get("minutes") or config["addition_minutes"],
                                                  reboot_cycles(effective_params(definition, documents), reboot, path))
                    selected.update(id(item) for item in phases)
                    selected_names = [item["name"] for item in phases]
                    destination["timeouts"]["job"]["minutes"] += added
                    disposition = f"added with {reboot['mode']} reboot"
                elif token:
                    inline, added = dtb_overlay_layout(destination, definition, token, minutes, setup, expect)
                    selected.add(id(definition))
                    selected.update(id(item) for item in inline + setup)
                    destination["timeouts"]["job"]["minutes"] += added
                    disposition = f"added with fresh boot and dtb_overlays {token}"
                else:
                    destination["actions"].append({"test": {"timeout": {"minutes": minutes},
                                                             "definitions": [definition]}})
                    selected.add(id(definition))
                    destination["timeouts"]["job"]["minutes"] += minutes
                    disposition = "added with fresh boot" if fresh else "appended"
            if tags:
                destination = jobs[execution_group]
                # Selection tags add requirements, never replace template tags.
                destination["tags"] = sorted(set(destination.get("tags", [])) | set(tags))
            manifest.append(dict(suite=suite, path=path, group=group, params=params,
                                 execution_group=execution_group, definitions=selected_names,
                                 reasons=sorted(reasons), disposition=disposition))
    if not include_meta_qcom:
        for group in list(jobs):
            job = jobs[group]
            if not any(id(item) in selected for item in entries(job)):
                del jobs[group]
                continue
            actions = []
            for action in job["actions"]:
                test = action.get("test", {})
                if "definitions" in test:
                    # Keep only selected tests and the existing graphics setup.
                    test["definitions"] = [item for item in test["definitions"] if id(item) in selected or
                                           "Weston_Runtime_Preflight" in item["path"]]
                    if not test["definitions"]:
                        continue
                actions.append(action)
            job["actions"] = actions
    return manifest


def prepare(folder):
    from jinja2 import TemplateError

    token_name = artifact_token_name()
    run_id = os.environ["VALIDATION_RUN_ID"]
    attempt = os.environ.get("GITHUB_RUN_ATTEMPT", "1")
    if not re.fullmatch(r"[1-9][0-9]*", run_id) or not re.fullmatch(r"[1-9][0-9]*", attempt):
        raise ValueError("Invalid workflow run or attempt ID")
    folder = folder.resolve()
    folder.mkdir(parents=True, exist_ok=True)
    config = json.loads((ROOT / ".github/ci/lava-pr-validation.json").read_text(encoding="utf-8"))
    gh = github()
    previous = previous_request(gh, run_id, attempt)
    if previous and previous.get("lava_url") != LAVA:
        raise ValueError("The previous attempt used another LAVA instance, start a new workflow run")
    if previous and previous.get("selection_policy") != "direct-suites":
        raise ValueError("The saved request uses an older test-selection policy, start a new manual validation run")
    baseline_input = os.environ.get("INCLUDE_META_QCOM", "true").lower()
    if baseline_input not in {"true", "false"}:
        raise ValueError("include_meta_qcom must be true or false")
    include_meta_qcom = previous.get("include_meta_qcom", True) if previous else baseline_input == "true"
    if not isinstance(include_meta_qcom, bool):
        raise ValueError("Invalid saved meta-qcom test selection")
    number = int(os.environ["PR_NUMBER"])
    pr = gh.get(f"/repos/{REPOSITORY}/pulls/{number}")
    if pr["state"] != "open" or pr["base"]["ref"] != "main":
        raise ValueError("Select an open PR targeting main")
    distro_choice = os.environ.get("IMAGE_DISTRO", "meta-qcom-main")
    native = distro_choice in config.get("native_images", {})
    if distro_choice not in IMAGE_DISTROS and not native:
        raise ValueError("Choose an image distro/profile from: " +
                         ", ".join(list(IMAGE_DISTROS) + list(config.get("native_images", {}))))
    distro = distro_choice if native else IMAGE_DISTROS[distro_choice]
    producer = API(GITHUB, os.environ.get("META_QCOM_READ_TOKEN") or os.environ.get("GH_TOKEN", ""))
    target_matrix = json.loads((folder / "target-matrix.json").read_text(encoding="utf-8"))
    if native and target_matrix.get("image_distro") != distro:
        raise ValueError("The resolved nightly does not match the selected distro")
    targets = target_matrix["selected"]
    plans_revision = target_matrix["plans_revision"]
    plans = Path(os.environ["LAVA_PLANS_PATH"]).resolve()
    if git(plans, "rev-parse", "HEAD").decode().strip() != plans_revision:
        raise ValueError("lava-test-plans checkout does not match the resolved meta-qcom pin")
    # Boards are checked one by one in the render loop below. A board whose
    # template is missing is skipped with its reason, the others still run.
    # Keep historical names in saved requests so older reruns select the same artifact.
    image_variants = {"base": "multimedia", "overlay": "proprietary",
                      "multimedia": "multimedia", "proprietary": "proprietary", "both": "both",
                      "container-orchestration": "container-orchestration"}
    image_choice = os.environ.get("IMAGE_TYPE", "base")
    if image_choice not in image_variants:
        raise ValueError("Choose the base or overlay multimedia image, both, or the container-orchestration image")
    image_type = image_variants[image_choice]
    if native:
        if image_type != "multimedia":
            raise ValueError(f"{distro} has no published base/overlay pair. Select image_type=base for its native image.")
        image_type = "native"
    if previous and (previous["pr"] != number or previous["distro"] != distro or
                     previous["image_type"] != image_type or
                     previous["plans_revision"] != plans_revision):
        raise ValueError("Rerun inputs differ from the saved request, use a new manual validation run")
    variants = image_variants_for(image_type, native)
    image_name = next(iter(variants.values()))
    validation = json.loads((folder / "context.json").read_text(encoding="utf-8"))
    requested = previous["sha"] if previous else os.environ.get("PR_REVISION", "") or pr["head"]["sha"]
    if (validation["pr"] != number or validation["sha"] != requested or
            validation["run_id"] != run_id or not 1 <= int(validation["run_attempt"]) <= int(attempt) or
            validation["lava_url"] != LAVA):
        raise ValueError("Request context does not match this preparation, run begin again")
    provenance_keys = ("tested_sha", "tested_repository", "base_sha", "source_mode", "controller_sha")
    if previous and any(validation.get(key) != previous.get(key) for key in provenance_keys):
        raise ValueError("Rerun source revisions differ from the saved request")
    source, sha, base, changes, repository = snapshot(folder, pr, requested, validation)
    if previous:
        if repository != previous["repository"]:
            raise ValueError("The PR source repository changed, use a new manual validation run")
        base, changes = previous["merge_base"], previous["changes"]
    owners, documents, by_suite = catalogue(source)
    test_names = previous.get("test_names", "") if previous else os.environ.get("TEST_NAMES", "")
    named = named_suites(test_names, by_suite)
    affected = named if named else affected_suites(changes, owners, config)
    requested_selections = json.loads(os.environ.get("TEST_SELECTIONS", "{}"))
    if not isinstance(requested_selections, dict):
        raise ValueError("TEST_SELECTIONS must map suite directories to selections")
    selections = config["selections"] | requested_selections
    overlap = set(named) & set(selections)
    if overlap:
        raise ValueError("Suites appear in both test_names and selections: " + ", ".join(sorted(overlap)) +
                         ". Use selections alone for those suites to specify parameters, tags or fresh_boot.")
    for suite in selections:
        if suite not in owners:
            raise ValueError(f"Unknown suite in selections: {suite}")
        affected[suite].add("explicit maintainer selection")
    if not include_meta_qcom and not affected:
        raise ValueError("No PR suites selected. PR-only runs use direct suite changes or explicit selections, "
                         "not automatic shared-library consumers. Provide test_names or selections, "
                         "or enable include_meta_qcom.")
    access = {}
    legacy_media = bool(previous) and "media_assets" not in previous
    if legacy_media and not all(previous.get(key) for key in ("audio_url", "audio_sha256")):
        raise ValueError("The earlier request did not pin its audio asset, use a new manual validation run")
    audio_url = previous["audio_url"] if previous else config["media_urls"]["audio"]
    audio_sha256 = previous.get("audio_sha256", "") if previous else ""
    if legacy_media:
        if not re.fullmatch(r"[0-9a-f]{64}", audio_sha256):
            raise ValueError("Configure the published AudioClips SHA256")
        check_download(audio_url, access)
    if previous:
        build = previous["build"]
    elif native:
        build = dict(target_matrix["native_build"], images={})
    else:
        flashed_run, upgrade_run = image_runs(os.environ.get("NIGHTLY_RUN_ID", ""))
        before = None
        if upgrade_run and not flashed_run:
            # ..TO: flash the newest eligible run created before TO.
            upgrade = producer_run(producer, f"/repos/{config['artifact_repository']}/actions", upgrade_run)
            before = (upgrade["created_at"], upgrade["id"])
        build = select_build(producer, config, targets, distro, flashed_run, image_name, before=before)
        if image_type == "both":
            # Both images must come from the same verified board-build attempt.
            build["overlay_images"] = {target: build.get("prefixes", {}).get(target, build["prefix"]) +
                                       f"{distro}/{target}/{variants['overlay']}-{target}.rootfs.qcomflash.tar.gz"
                                       for target in targets}
    overlay_images = build.get("overlay_images", {}) if image_type == "both" else {}
    if image_type == "both" and set(overlay_images) != set(targets):
        raise ValueError("Saved request does not contain both images for every selected target")
    dispatcher_access = access
    if os.environ.get("QLI_S3_TOKEN") or os.environ.get("QLI_ARTIFACT_TOKEN"):
        # GitHub and the dispatcher can use different registered credentials.
        # A successful controller probe alone cannot prove LAVA can fetch images.
        record = lava().get(f"/api/v0.2/remote-artifact-tokens/{token_name}/")
        dispatcher_access = {"qli_token": record.get("token")}
        if (legacy_media and dispatcher_access["qli_token"] != access.get("qli_token") and
                urlsplit(audio_url).hostname == "qli-prod-artifacts.qualcomm.com"):
            check_download(audio_url, dispatcher_access)
    tested_repository = validation.get("tested_repository", repository)
    tested_sha = validation.get("tested_sha", sha)
    source_url = f"https://github.com/{tested_repository}/archive/{tested_sha}.tar.gz"
    manifest = dict(pr=number, sha=sha, merge_base=base, repository=repository,
                    distro=distro, image_type=image_type, build=build, run_id=run_id,
                    run_attempt=attempt, changes=changes, lava_url=LAVA,
                    include_meta_qcom=include_meta_qcom,
                    selection_policy="direct-suites",
                    test_names=test_names,
                    target_matrix=target_matrix,
                    plans_revision=plans_revision, jobs=[], selections=[], exclusions=[],
                    baseline_helpers=[], build_identity=[],
                    audio_url=audio_url, audio_sha256=audio_sha256,
                    artifact_token_name=token_name,
                    artifact_verification="controller",
                    unavailable_targets=list(target_matrix.get("unavailable", [])),
                    submit_requested=os.environ.get("SUBMIT_REQUEST", "false").lower() == "true",
                    request_minutes=config["request_minutes"])
    manifest.update({key: validation[key] for key in provenance_keys if key in validation})
    media_cache, references = {}, {}
    build_identity_cache = {}
    if not legacy_media:
        manifest["media_assets"] = deepcopy(previous["media_assets"]) if previous else {}
        manifest["media_urls"] = deepcopy(previous["media_urls"]) if previous else config["media_urls"]
    media_urls = manifest.get("media_urls", config["media_urls"])
    resolve_media = partial(media_asset, urls=media_urls,
                            saved=previous.get("media_assets") if previous else None,
                            cache=media_cache, access=access, dispatcher_access=dispatcher_access)
    standalone_tools = standalone_tool_names(media_urls)
    ostree_image = not native and distro.split("_", 1)[0] == OSTREE_DISTRO

    def resolve_commit(target, variant):
        name = f"ostree_commit:{target}:{variant}"
        return media_asset(name, {name: ostree_commit_url(build, distro, target, variant)},
                           saved=previous.get("media_assets") if previous else None,
                           cache=media_cache, access=access, dispatcher_access=dispatcher_access)

    upgrade_cache = {}
    upgrade_image = image_name

    def upgrade_build():
        """The TO producer run of upgrade suites, resolved once and only when one is selected."""
        if "build" not in upgrade_cache:
            if previous or native:
                # Reruns keep their pair, native images have no producer runs.
                upgrade_cache["build"] = (previous or {}).get("upgrade_build")
            else:
                _, upgrade_run = image_runs(os.environ.get("NIGHTLY_RUN_ID", ""))
                upgrade_cache["build"] = select_build(producer, config, targets, distro, upgrade_run, upgrade_image,
                                                      label="upgrade images")
                upgrade_cache["build"]["explicit"] = bool(upgrade_run)
            manifest["upgrade_build"] = upgrade_cache["build"]
        return upgrade_cache["build"]

    def upgrade_pair(target):
        """This board's FROM and TO producer runs, and why no TO run applies."""
        flashed = build.get("fallbacks", {}).get(target) or build
        from_ref = f"{flashed['id']}-{flashed['attempt']}"
        upgrade = upgrade_build()
        if not upgrade:
            return from_ref, "", "the earlier request pinned no upgrade build, start a new workflow run"
        if upgrade.get("unavailable_images", {}).get(target):
            return from_ref, "", f"upgrade build: {upgrade['unavailable_images'][target]}"
        to = upgrade.get("fallbacks", {}).get(target) or upgrade
        to_ref = f"{to['id']}-{to['attempt']}"
        # An explicit pair may also downgrade, the suite refuses that unless allowed.
        if to_ref == from_ref or (not upgrade.get("explicit") and to["created_at"] <= flashed["created_at"]):
            return from_ref, "", UPGRADE_NO_TO.format(from_ref=from_ref)
        return from_ref, to_ref, ""

    def upgrade_unavailable(target, flashed_image, path, params):
        declaration = upgrade_declaration(documents[path], path)
        if not declaration["ostree"]:
            # A capsule-only suite falls back to the flashed image's capsule.
            return ""
        variant = upgrade_variant(declaration, flashed_image)
        if not variant:
            return upgrade_image_reason(declaration, flashed_image)
        if params.get(upgrade_parameter(variant)):
            return ""
        return upgrade_pair(target)[2]

    def upgrade_asset(target, kind, variant):
        upgrade = upgrade_build()
        prefix = upgrade.get("prefixes", {}).get(target, upgrade["prefix"])
        if kind == "ostree":
            name, url = f"ostree_commit:{target}:{variant}:upgrade", ostree_commit_url(upgrade, distro, target, variant)
        else:
            name = f"upgrade_capsule:{target}"
            url = prefix + config.get("capsule_artifact", UPGRADE_CAPSULE_ARTIFACT).format(distro=distro, target=target)
        try:
            return media_asset(name, {name: url}, saved=previous.get("media_assets") if previous else None,
                               cache=media_cache, access=access, dispatcher_access=dispatcher_access)
        except ArtifactUnavailable as error:
            raise ArtifactUnavailable(f"{error}, not published by upgrade {producer_job_reference(upgrade, target)}")

    (folder / "jobs").mkdir()
    baseline_job_count = 0
    verified_image_urls = set()
    for target, variant in ((target, variant) for target in targets for variant in variants):
        if build.get("unavailable_images", {}).get(target):
            reason = f"{target} ({variant}): {build['unavailable_images'][target]}"
            print(f"SKIP {reason}", flush=True)
            manifest["unavailable_targets"].append(reason)
            continue
        image_name = variants[variant]
        rootfs_url = "" if native else (overlay_images if image_type == "both" and variant == "overlay" else build["images"])[target]
        variant_fields = {"image_variant": variant} if image_type == "both" else {}
        context = dict(PROJECT="projects/meta-qcom/", PROJECT_NAME="meta-qcom", OS_INFO="qcom-distro",
                       LAVA_JOB_PRIORITY=50,  # Match meta-qcom's CI queue priority.
                       BUILD_NUMBER=f"testkit-pr-{number}",
                       BUILD_URL=build.get("prefixes", {}).get(target, build["prefix"]),
                       ROOTFS_URL=rootfs_url, DEVICE_TYPE=target, overlays=[],
                       IMAGE_FILE_NAME=f"{image_name}-{target}.rootfs.qcomflash.tar.gz",
                       AUTO_LOGIN_PASSWORD_PROMPT="Password", AUTO_LOGIN_PASSWORD="oelinux123",
                       AUDIO_CLIPS_BASE_DIR="/home/AudioClips/", AUDIO_CLIPS_URL=audio_url,
                       AUTH_HEADER_NAME="QLIAuthorization", AUTH_HEADER_TOKEN=token_name,
                       DOCKER_IMAGE_POSTPROCESS=config["postprocess_image"],
                       target_downloads_timeout=40, target_deploy_timeout=20, TARGET_BOOT_TIMEOUT=10,
                       TEST_DEFINITIONS_REPOSITORY=f"https://github.com/{tested_repository}",
                       TEST_DEFINITIONS_REVISION=tested_sha, TEST_DEFINITIONS_REVISION_SHA=tested_sha,
                       PR_NUMBER=str(number), PR_URL=pr["html_url"])
        if native:
            try:
                validate_target_templates(plans, [target])
                jobs, excluded = render_baseline(plans, target, context, config, native=target_matrix,
                                                 distro_plans=Path(os.environ.get("LAVA_DISTRO_PLANS_PATH", "distro-lava-test-plans")))
                url = context["ROOTFS_URL"]
                if previous and build["images"].get(target, url) != url:
                    raise ValueError("Native deployment no longer matches the immutable image request")
            except (ValueError, TemplateError) as failure:
                reason = f"{target}: {failure}"
                print(reason)
                manifest["unavailable_targets"].append(reason)
                continue
        else:
            try:
                validate_target_templates(plans, [target])
                jobs, excluded = render_baseline(plans, target, context, config, image_profile=distro)
            except TargetUnavailable as failure:
                reason = f"{target} ({variant}): {failure}"
                print(f"SKIP {reason}", flush=True)
                manifest["unavailable_targets"].append(reason)
                continue
        url = context["ROOTFS_URL"]
        try:
            if url not in verified_image_urls:
                check_download(url, access)
                if dispatcher_access is not access and dispatcher_access.get("qli_token") != access.get("qli_token"):
                    check_download(url, dispatcher_access)
                verified_image_urls.add(url)
        except ValueError as failure:
            if not native and not isinstance(failure, ArtifactUnavailable):
                raise
            reason = f"{target} ({variant}): {failure}"
            print(f"SKIP {reason}", flush=True)
            manifest["unavailable_targets"].append(reason)
            continue
        if native:
            build["images"][target] = url
        else:
            # Saved requests keep their resolution. Earlier ones flash the root.
            if not previous and target not in build.setdefault("flash_variants", {}):
                build["flash_variants"][target] = resolve_flash_variants(producer, config, build, target)
            for group, flash_variant in build.get("flash_variants", {}).get(target, {}).items():
                if group in jobs:
                    apply_flash_variant(jobs[group], target, group, flash_variant)
        if include_meta_qcom:
            baseline_job_count += len(jobs)
        manifest["exclusions"].extend(f"{variant}: {item}" if image_type == "both" else item for item in excluded)
        baseline_ids = {id(definition) for job in jobs.values() for definition in entries(job)}
        if include_meta_qcom:
            for job in jobs.values():
                for definition in entries(job):
                    if definition["path"] not in documents:
                        raise ValueError(f"Missing baseline YAML in PR: {definition['path']}")
        selection = append_tests(jobs, affected, documents, by_suite, selections, config, source_url, source,
                                 include_meta_qcom=include_meta_qcom,
                                 excluded_definitions=context["excluded_definitions"],
                                 ostree_image=ostree_image,
                                 upgrade_unavailable=partial(upgrade_unavailable, target, image_name),
                                 suspend_modes=context.get("suspend_modes"), target=target)
        # One line per board, image variant and suite, prefixed like the template exclusions.
        for row in selection:
            if not row["disposition"].startswith("excluded: "):
                continue
            line = f"{target}: {row['path']}: {row['disposition'][len('excluded: '):]}"
            line = f"{variant}: {line}" if image_type == "both" else line
            if line not in manifest["exclusions"]:
                manifest["exclusions"].append(line)
        required_identity_paths = build_identity_paths_needed(jobs)
        if required_identity_paths:
            origin = build.get("fallbacks", {}).get(target) or build
            identity_key = (distro, target, tuple(required_identity_paths), native,
                            build.get("prefixes", {}).get(target, build.get("prefix", "")),
                            origin.get("id", ""), origin.get("attempt", ""))
            identity = build_identity_cache.get(identity_key)
            if identity is None:
                identity = build_identity_metadata(build, config, distro, target,
                                                  required_identity_paths, access, native=native)
                build_identity_cache[identity_key] = identity
            resolutions = apply_build_identity_parameters(jobs, identity)
            identity_record = dict(target=target, **variant_fields,
                                   parameters=identity["parameters"],
                                   provenance=identity["provenance"],
                                   unavailable=identity["unavailable"],
                                   resolutions=resolutions)
            manifest["build_identity"].append(identity_record)
            for resolution in resolutions:
                print(f"BUILD IDENTITY {target}/{variant}: {resolution['parameter']}="
                      f"{resolution['value']} ({resolution['status']}, {resolution['source']})", flush=True)
            for path, reason in identity["unavailable"].items():
                print(f"BUILD IDENTITY UNAVAILABLE {target}/{variant}: {path}, {reason}", flush=True)
        pr_definitions = {(row["execution_group"], name) for row in selection
                          for name in row.get("definitions", [])}
        if not include_meta_qcom:
            baseline_job_count += sum(group in config["groups"] for group in jobs)
            for job in jobs.values():
                for definition in entries(job):
                    if definition["path"] not in documents:
                        raise ValueError(f"Missing selected YAML in PR: {definition['path']}")
        for changed in sorted({change["path"] for change in changes} & set(config.get("baseline_helpers", []))):
            if not jobs:
                continue
            coverage = sorted({definition["path"] for job in jobs.values() for definition in entries(job)
                               if (not include_meta_qcom or id(definition) in baseline_ids) and
                               invokes_helper(documents[definition["path"]], changed)})
            if not (source / changed).is_file() or not coverage:
                raise ValueError(f"{changed} has no selected test coverage on {target}. "
                                 "Enable include_meta_qcom or select suites that invoke it.")
            manifest["baseline_helpers"].append(dict(target=target, path=changed, definitions=coverage, **variant_fields))
        manifest["selections"].extend(dict(target=target, **variant_fields, **row) for row in selection)
        for group, job in jobs.items():
            if job["device_type"] != context["expected_device_type"]:
                raise ValueError(f"{target}: Foundries device type differs from the pinned template")
            job["timeouts"]["queue"] = {"minutes": config["queue_minutes"]}
            preparation_error = ""
            if not legacy_media:
                try:
                    stage_media(job, documents, resolve_media, token_name, standalone_tools)
                except ValueError as error:
                    preparation_error = f"Media setup for {target}/{variant}/{group}: {error}"
                    print(preparation_error)
            if not native and not preparation_error:
                try:
                    stage_ostree_commits(job, documents, partial(resolve_commit, target), token_name)
                except ArtifactUnavailable as error:
                    # The producer job of this board published no commit bundle.
                    reason = (f"{target} ({variant}/{group}): {error}, not published by "
                              f"{producer_job_reference(build, target)}")
                    print(f"SKIP {reason}", flush=True)
                    manifest["unavailable_targets"].append(reason)
                    continue
                except ValueError as error:
                    preparation_error = f"OSTree commit setup for {target}/{variant}/{group}: {error}"
                    print(preparation_error)
            if not native and not preparation_error:
                try:
                    stage_upgrade(job, documents, partial(upgrade_pair, target), partial(upgrade_asset, target),
                                  token_name, image_name)
                except ArtifactUnavailable as error:
                    # The TO producer job of this board published no commit bundle.
                    reason = f"{target} ({variant}/{group}): {error}"
                    print(f"SKIP {reason}", flush=True)
                    manifest["unavailable_targets"].append(reason)
                    continue
                except ValueError as error:
                    preparation_error = f"Upgrade setup for {target}/{variant}/{group}: {error}"
                    print(preparation_error)
            if not native:
                prepare_ostree_handoff(job)
            # Retain native meta-qcom deployment, flashing stages and device setup.
            for action in job["actions"]:
                deploy = action.get("deploy", {})
                if legacy_media and "audio" in deploy.get("images", {}):
                    audio = deploy["images"]["audio"]
                    audio["sha256sum"] = audio_sha256
                    if urlsplit(audio_url).hostname == "qli-prod-artifacts.qualcomm.com":
                        audio["headers"] = {"QLIAuthorization": token_name}
                    else:
                        audio.pop("headers", None)
            definitions = entries(job)
            if any(item.get("repository") != source_url for item in definitions):
                raise ValueError("All test definitions must use the exact PR archive")
            # GitHub merge commits live outside normal clone refs. Keep the
            # immutable archive for them, LAVA's git checkout cannot fetch it.
            # Retain git for historical heads and pre-migration reruns.
            for definition in definitions:
                if validation.get("source_mode") == "base-plus-pr":
                    definition.update({"from": "url", "strip-components": 1})
                    definition.pop("revision", None)
                else:
                    definition.update({"from": "git", "repository": f"https://github.com/{repository}.git",
                                       "revision": sha})
                    definition.pop("strip-components", None)
            key = "testkit-" + digest(dict(lava_url=LAVA, run_id=run_id, sha=sha, repository=repository, build=build["prefix"],
                                          distro=distro, target=target, group=group, job=job))[:32]
            job["job_name"] = key
            job.setdefault("metadata", {}).update({"testkit-request-key": key,
                                                     "testkit-workflow-run": run_id,
                                                     "testkit-workflow-attempt": attempt,
                                                     "testkit-sha": sha})
            job["metadata"].update({f"testkit-{key.replace('_', '-')}": validation[key]
                                    for key in provenance_keys if key in validation})
            if native:
                job["metadata"].update({"distro": distro, "suite": build["release"], "variant": build["variant"],
                                        "build-url": build["prefix"], "build-run-id": str(build["id"]),
                                        "source-repo": build["repository"], "source-sha": build["revision"]})
            filename = f"jobs/{target}-{group}.yaml"
            if image_type == "both":
                filename = f"jobs/{target}-{variant}-{group}.yaml"
            (folder / filename).write_text(yaml.safe_dump(job, sort_keys=False), encoding="utf-8")
            result_definitions = []
            for item in entries(job, inline=True):
                if item.get("from") == "inline":
                    result_definitions.append(dtb_overlay_result_definition(item))
                    continue
                coverage = "Baseline" if include_meta_qcom and id(item) in baseline_ids else "Setup"
                if (group, item["name"]) in pr_definitions:
                    coverage = "PR change" if id(item) in baseline_ids else "PR addition"
                result_definitions.append(dict(name=item["name"], path=item["path"],
                                               params=item.get("params", {}), expected=item.get("expected", []),
                                               coverage=coverage))
                if item["path"] not in references:
                    references[item["path"]] = suite_references(source, item["path"])
                if references[item["path"]]:
                    result_definitions[-1]["uses"] = references[item["path"]]
                reboot = reboot_declaration(documents[item["path"]], item["path"])
                if reboot and item.get("params", {}).get("PHASE") in {"arm", "verify"}:
                    result_definitions[-1]["reboot"] = dict(mode=reboot["mode"], phase=item["params"]["PHASE"])
                    if re.search(r"-verify-\d+$", item["name"]):
                        # This verify phase arms the next reset, like an arm phase.
                        result_definitions[-1]["reboot"]["rearm"] = True
            manifest["jobs"].append(dict(file=filename, key=key, target=target, group=group,
                                         **variant_fields,
                                         run_id=run_id, run_attempt=attempt,
                                         device_type=job["device_type"], definition_hash=digest(job),
                                          definitions=result_definitions))
            if preparation_error:
                manifest["jobs"][-1]["preparation_error"] = preparation_error
    if not legacy_media:
        manifest["media_assets"].update({name: data for name, data in media_cache.items() if isinstance(data, dict)})
    job_limit = baseline_job_count + config["max_additional_jobs"]
    manifest["job_limit"] = job_limit
    save_json(folder / "manifest.json", manifest)
    if not manifest["jobs"]:
        if manifest["unavailable_targets"]:
            raise ValueError("No LAVA jobs prepared, selected targets have unavailable images or prerequisites: " +
                             " | ".join(manifest["unavailable_targets"]))
        ostree_excluded = [item for item in manifest["exclusions"] if item.endswith(OSTREE_IMAGE_REQUIRED)]
        if ostree_excluded:
            raise ValueError(f"No runnable PR tests: {OSTREE_IMAGE_REQUIRED}. Excluded: " + " | ".join(ostree_excluded))
        raise ValueError("No runnable PR tests for the selected targets. Check exclusions or provide suite selections.")
    if len(manifest["jobs"]) > job_limit:
        raise ValueError(f"Prepared {len(manifest['jobs'])} jobs exceeds the {job_limit} job budget")
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
            output.write(f"request_attempt={attempt}\n")
    print(f"Prepared {len(manifest['jobs'])} jobs for PR #{number} at {sha}. No jobs submitted.")
