#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# shellcheck disable=SC2034 # Variables are consumed by the sourcing suites.
# Docker container lifecycle helpers shared by the System/Docker_Container_*
# suites. Source functestlib.sh first. Every docker call is bounded, logged
# with its command, return code and output, and every container the suites
# create carries the label testkit-docker=<run id> so cleanup removes exactly
# what this run created.

DK_RUNID=$$
# Poll bounded docker calls every 50 ms so short calls are not rounded up to
# a second (BusyBox sleep without fractions falls back to one second).
BOUNDED_TIMEOUT_POLL_INTERVAL="${BOUNDED_TIMEOUT_POLL_INTERVAL:-0.05}"
DK_LABEL="testkit-docker=$DK_RUNID"
DK_SEQ=0
DK_TAG=""
DK_QUIET=0
DK_IMG=""
DK_IMG_BUILT=0
DK_OUT=""
DK_RC=0
DK_BUILD_REASON=""
DK_INSTALL_NOTE=""
DK_INSTALLED=0
DK_TO=0
DK_KFAULT_FIRST=""
DK_VAL=""
DK_NAME=""
DK_WHY=""
DK_CMDLINE=""
# Bound of every docker run, exec and start call (seconds).
DK_CMD_TIMEOUT=60
DK_FAULT_MODULES='overlayfs|overlay|veth|br_netfilter|nf_tables|nf_conntrack|cgroup|memcg'
DK_FAULT_TASKS='dockerd|containerd|containerd-shim|runc|docker-init'

# dk_say <message>: console line carrying the worker tag when one is set.
dk_say() {
    if [ -n "$DK_TAG" ]; then
        log_info "[$DK_TAG] $*"
    else
        log_info "$*"
    fi
}

# dk_setup_out <dir>: create the evidence directory and the output scratch file.
dk_setup_out() {
    DK_EVID="$1"
    mkdir -p "$DK_EVID" || return 1
    DK_OUT="$DK_EVID/docker.out"
    : >"$DK_OUT"
}

# dk_call <timeout-s> <docker args...>
# Run docker bounded, capture stdout and stderr in $DK_OUT, set DK_RC and
# DK_TO (1 when our deadline expired). Unless DK_QUIET the command is printed,
# shell-quoted so it can be pasted back, before it runs; its status and the
# first lines of the output follow (always on a non-zero status, otherwise
# unless DK_QUIET). Quiet callers print the command sequence they repeat once,
# before their loop (dk_lifecycle_describe), and then only failing calls.
dk_call() {
    dkc_t="$1"
    shift
    DK_RC=0
    DK_CMDLINE=""
    if [ "$DK_QUIET" -eq 0 ]; then
        DK_CMDLINE="docker $(shell_quote_args "$@")"
        dk_say "run: $DK_CMDLINE (limit ${dkc_t}s)"
    fi
    run_with_bounded_timeout "$dkc_t" docker "$@" >"$DK_OUT" 2>&1
    DK_RC=$?
    DK_TO=${BOUNDED_TIMEOUT_EXPIRED:-0}
    if [ "$DK_QUIET" -eq 0 ] || [ "$DK_RC" -ne 0 ]; then
        [ -n "$DK_CMDLINE" ] || DK_CMDLINE="docker $(shell_quote_args "$@")"
        dk_say "$DK_CMDLINE -> rc=$DK_RC timed_out=$DK_TO (limit ${dkc_t}s)"
        if [ -s "$DK_OUT" ]; then
            sed -n '1,6p' "$DK_OUT" | tr -d '\r' | while IFS= read -r dkc_line; do
                dk_say "  | $dkc_line"
            done
        fi
    fi
    return "$DK_RC"
}

# dk_refused <ERE>: after a docker call that must be refused, return 0 when
# it failed within its limit with output matching <ERE> (case-insensitive),
# the documented refusal. Else return 1 with the reason in DK_WHY: it
# succeeded, it timed out (nothing was decided) or it failed differently.
dk_refused() {
    DK_WHY=""
    if [ "$DK_RC" -eq 0 ]; then
        DK_WHY="it succeeded (rc=0)"
        return 1
    fi
    if [ "$DK_TO" -ne 0 ]; then
        DK_WHY="it hit its deadline (rc=$DK_RC timed_out=1), the daemon did not answer"
        return 1
    fi
    if ! tr -d '\r' <"$DK_OUT" | grep -qiE "$1"; then
        DK_WHY="it failed rc=$DK_RC without /$1/: $(tr -d '\r' <"$DK_OUT" | sed -n '1p' | cut -c1-160)"
        return 1
    fi
    return 0
}

# dk_val: first line of the last output, CR stripped, into DK_VAL.
dk_val() {
    DK_VAL=$(tr -d '\r' <"$DK_OUT" | sed -n '1p')
}

# dk_newname <suffix>: unique container name into DK_NAME.
dk_newname() {
    DK_SEQ=$((DK_SEQ + 1))
    DK_NAME="tk-dk-${DK_RUNID}-${1}-${DK_SEQ}"
}

# dk_inspect <name> <go-template>: value into DK_VAL; returns docker's status.
# On a failure DK_VAL is emptied and DK_WHY names the failure, so a caller
# can never compare a value left over from an earlier call.
dk_inspect() {
    if ! dk_call 30 inspect -f "$2" "$1"; then
        DK_VAL=""
        DK_WHY="docker inspect $1 failed rc=$DK_RC timed_out=$DK_TO: $(tr -d '\r' <"$DK_OUT" | sed -n '1p' | cut -c1-160)"
        return 1
    fi
    dk_val
    return 0
}

# dk_log_count <name> <token>: number of docker logs lines holding <token>
# into DK_VAL. Returns 1 (DK_VAL empty, DK_WHY set) when docker logs failed,
# so a failed read is never counted as "no output".
dk_log_count() {
    if ! dk_call 30 logs "$1"; then
        DK_VAL=""
        DK_WHY="docker logs $1 failed rc=$DK_RC timed_out=$DK_TO: $(tr -d '\r' <"$DK_OUT" | sed -n '1p' | cut -c1-160)"
        return 1
    fi
    DK_VAL=$(grep -c -F "$2" "$DK_OUT")
    return 0
}

# dk_wait_status <name> <status> <seconds>: poll State.Status until it is
# <status>. DK_VAL keeps the last status seen so the caller can print it.
dk_wait_status() {
    if [ "$DK_QUIET" -eq 0 ]; then
        dk_say "poll: docker inspect --format {{.State.Status}} $1 every 1s until '$2', up to ${3}s"
    fi
    dkw_end=$(($(get_monotonic_seconds) + $3))
    while :; do
        DKQ=$DK_QUIET
        DK_QUIET=1
        dk_inspect "$1" '{{.State.Status}}'
        dkw_rc=$?
        DK_QUIET=$DKQ
        if [ "$dkw_rc" -eq 0 ] && [ "$DK_VAL" = "$2" ]; then
            return 0
        fi
        [ "$(get_monotonic_seconds)" -lt "$dkw_end" ] || break
        sleep 1
    done
    dk_say "container $1 did not reach status '$2' within ${3}s, last status '${DK_VAL}' (rc=$dkw_rc)"
    return 1
}

# dk_ps_status [-a] <name>: Status column of the container in docker ps
# (restricted to this run's label) into DK_VAL, empty when it is not listed.
# Returns 1 (DK_WHY set) when docker ps itself failed: an empty DK_VAL then
# proves nothing and callers must not read it as "not listed".
dk_ps_status() {
    dkp_all=""
    if [ "$1" = "-a" ]; then
        dkp_all="-a"
        shift
    fi
    if [ "$DK_QUIET" -eq 0 ]; then
        dk_say "run: docker $(shell_quote_args ps ${dkp_all:+"$dkp_all"} --no-trunc --filter "label=$DK_LABEL" --format '{{.Names}}|{{.Status}}') (limit 30s), row of $1"
    fi
    DKQ=$DK_QUIET
    DK_QUIET=1
    # shellcheck disable=SC2086 # dkp_all is empty or the single word -a.
    dk_call 30 ps $dkp_all --no-trunc --filter "label=$DK_LABEL" --format '{{.Names}}|{{.Status}}'
    dkp_rc=$?
    DK_QUIET=$DKQ
    if [ "$dkp_rc" -ne 0 ]; then
        DK_VAL=""
        DK_WHY="docker ps failed rc=$DK_RC timed_out=$DK_TO: $(tr -d '\r' <"$DK_OUT" | sed -n '1p' | cut -c1-160)"
        return 1
    fi
    DK_VAL=$(tr -d '\r' <"$DK_OUT" | awk -F'|' -v n="$1" '$1 == n { print $2; exit }')
    return 0
}

# dk_loop_cmd <token>: shell text for a container that prints <token> every
# second and exits 0 on SIGTERM.
dk_loop_cmd() {
    printf "trap 'exit 0' TERM; while :; do echo %s; sleep 1; done" "$1"
}

# dk_run_loop <name> <token>: start the detached token printer.
dk_run_loop() {
    dkr_cmd=$(dk_loop_cmd "$2")
    dk_call "$DK_CMD_TIMEOUT" run -d --name "$1" --label "$DK_LABEL" "$DK_IMG" sh -c "$dkr_cmd"
}

# dk_logs_have <name> <token> <seconds>: poll docker logs for <token>.
dk_logs_have() {
    if [ "$DK_QUIET" -eq 0 ]; then
        dk_say "poll: docker logs $1 every 1s until it contains '$2', up to ${3}s"
    fi
    dkl_end=$(($(get_monotonic_seconds) + $3))
    while :; do
        DKQ=$DK_QUIET
        DK_QUIET=1
        dk_call 30 logs "$1"
        DK_QUIET=$DKQ
        if grep -qF "$2" "$DK_OUT"; then
            return 0
        fi
        [ "$(get_monotonic_seconds)" -lt "$dkl_end" ] || break
        sleep 1
    done
    dk_say "docker logs $1 lacks '$2' after ${3}s; last output:"
    sed -n '1,5p' "$DK_OUT" | while IFS= read -r dkl_line; do
        dk_say "  | $dkl_line"
    done
    return 1
}

# dk_rm_run_containers: force-remove every container carrying this run's label.
dk_rm_run_containers() {
    # Nothing was created before dk_setup_out set the evidence directory.
    [ -n "${DK_EVID:-}" ] || return 0
    dkx_list="$DK_EVID/cleanup.list"
    DKQ=$DK_QUIET
    DK_QUIET=1
    if dk_call 30 ps -aq --filter "label=$DK_LABEL"; then
        tr -d '\r' <"$DK_OUT" >"$dkx_list"
        while IFS= read -r dkx_id || [ -n "$dkx_id" ]; do
            [ -n "$dkx_id" ] || continue
            dk_call 60 rm -f "$dkx_id" || dk_say "cleanup: rm -f $dkx_id rc=$DK_RC"
        done <"$dkx_list"
    fi
    DK_QUIET=$DKQ
}

# dk_cleanup: remove the test containers and the image this run built. A
# container or image that is already gone counts as clean.
dk_cleanup() {
    [ -n "$DK_OUT" ] || return 0
    command -v docker >/dev/null 2>&1 || return 0
    # A signal may have interrupted a bounded docker call: stop its child, or
    # every cleanup dk_call below would return 125 and leak the containers.
    bounded_timeout_cancel || dk_say "cleanup: the interrupted docker call survived TERM/KILL"
    dk_rm_run_containers
    if [ "$DK_IMG_BUILT" -eq 1 ] && [ -n "$DK_IMG" ]; then
        DKQ=$DK_QUIET
        DK_QUIET=1
        dk_call 60 rmi -f "$DK_IMG" || dk_say "cleanup: rmi $DK_IMG rc=$DK_RC"
        DK_QUIET=$DKQ
        DK_IMG_BUILT=0
    fi
    return 0
}

# DK_HOSTTEST_ROOT: host-fixture prefix for the packaging lookups (loaders,
# dockerd, docker.service), so a fixture can stage a DUT layout on a build
# host that has its own docker. Never set it on a DUT; dk_prepare prints it
# when it is set.
DK_HOSTTEST_ROOT=${DK_HOSTTEST_ROOT:-}

# dk_loader_list: dynamic loaders present on the DUT (DK_HOSTTEST_ROOT is a host-fixture prefix).
dk_loader_list() {
    for dkl_f in "$DK_HOSTTEST_ROOT"/lib/ld-linux*.so* "$DK_HOSTTEST_ROOT"/lib64/ld-linux*.so* \
        "$DK_HOSTTEST_ROOT"/lib/ld-musl-*.so* "$DK_HOSTTEST_ROOT"/usr/lib/ld-linux*.so* \
        "$DK_HOSTTEST_ROOT"/usr/lib64/ld-linux*.so* "$DK_HOSTTEST_ROOT"/lib/*-linux-gnu/ld-linux*.so*; do
        if [ -e "$dkl_f" ]; then
            printf '%s\n' "$dkl_f"
        fi
    done
}

# dk_binary_interp <binary>: PT_INTERP path via readelf, empty when unknown or static.
dk_binary_interp() {
    command -v readelf >/dev/null 2>&1 || return 0
    readelf -l "$1" 2>/dev/null | sed -n 's/.*Requesting program interpreter: \(.*\)\]$/\1/p' | sed -n '1p'
}

# dk_binary_libs <binary>: absolute paths of the shared objects it needs plus
# the dynamic loaders. ldd is missing on minimal images, so the loader is also
# asked (--list) and every loader present is copied: without the loader the
# image fails with "exec /bin/sh: no such file or directory".
dk_binary_libs() {
    dkx_bin="$1"
    {
        if command -v ldd >/dev/null 2>&1; then
            ldd "$dkx_bin" 2>&1 | awk '{ for (i = 1; i <= NF; i++) if (substr($i, 1, 1) == "/") print $i }'
        fi
        dk_binary_interp "$dkx_bin"
        dk_loader_list | while IFS= read -r dkx_ld; do
            printf '%s\n' "$dkx_ld"
            "$dkx_ld" --list "$dkx_bin" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if (substr($i, 1, 1) == "/") print $i }'
        done
    } | sort -u
}

# dk_stage_binary <binary> <stage> <name>: copy one DUT binary to
# <stage>/bin/<name> with its shared objects and loaders. Returns 1 on a copy
# error, 2 (DK_BUILD_REASON set) when its program interpreter is not staged.
dk_stage_binary() {
    dks_bin="$1"
    dks_stage="$2"
    dks_name="$3"
    cp -L "$dks_bin" "$dks_stage/bin/$dks_name" || return 1
    chmod 755 "$dks_stage/bin/$dks_name"
    dk_binary_libs "$dks_bin" >"$DK_EVID/$dks_name.libs"
    dk_say "$dks_name: $dks_bin, shared libraries copied into the image:"
    while IFS= read -r dks_lib || [ -n "$dks_lib" ]; do
        [ -f "$dks_lib" ] || continue
        dks_dir=$(dirname "$dks_lib")
        mkdir -p "$dks_stage$dks_dir" || return 1
        cp -L "$dks_lib" "$dks_stage$dks_dir/" || return 1
        dk_say "  $dks_lib"
    done <"$DK_EVID/$dks_name.libs"
    if [ ! -s "$DK_EVID/$dks_name.libs" ]; then
        dk_say "no shared library found for $dks_bin (ldd and the dynamic loader gave none), assuming a static binary"
    fi
    dks_interp=$(dk_binary_interp "$dks_bin")
    if [ -n "$dks_interp" ]; then
        dk_say "$dks_name program interpreter: $dks_interp"
        if [ ! -e "$dks_stage$dks_interp" ]; then
            dk_say "interpreter $dks_interp is not in the staged rootfs"
            DK_BUILD_REASON="$dks_name program interpreter $dks_interp is not in the staged rootfs (no docker import was run)"
            return 2
        fi
    fi
    return 0
}

# Commands the suites run inside the test image.
DK_IMAGE_APPS="sh sleep true false cat touch ls pwd"

# dk_build_image: import a rootfs as a local image, no registry needed. It
# holds the DUT busybox with its applet links when busybox is installed, else
# the DUT's own DK_IMAGE_APPS binaries (Debian, Ubuntu and CentOS images ship
# coreutils, not busybox), each with its shared libraries. Returns 1 when
# neither source nor tar is available, 2 when the build or import failed.
dk_build_image() {
    DK_BUILD_REASON=""
    command -v tar >/dev/null 2>&1 || return 1
    dkb_stage="$DK_EVID/rootfs"
    rm -rf "$dkb_stage"
    mkdir -p "$dkb_stage/bin" "$dkb_stage/tmp" "$dkb_stage/etc" || return 1
    chmod 1777 "$dkb_stage/tmp"
    # A busybox ash that prefers its applets answers "command -v busybox"
    # with the bare name, which cannot be copied: use the file on disk then.
    dkb_bb=$(command -v busybox 2>/dev/null)
    case "$dkb_bb" in
        /*) ;;
        *) dkb_bb=$(path_executable_file busybox) || dkb_bb="" ;;
    esac
    if [ -n "$dkb_bb" ]; then
        dk_say "image source: DUT busybox $dkb_bb with applet links for $DK_IMAGE_APPS"
        dk_stage_binary "$dkb_bb" "$dkb_stage" busybox || return $?
        for dkb_app in $DK_IMAGE_APPS; do
            ln -sf busybox "$dkb_stage/bin/$dkb_app"
        done
        DK_IMG="tk-dk-busybox:$DK_RUNID"
    else
        dk_say "image source: no busybox on the DUT, staging its own $DK_IMAGE_APPS"
        for dkb_app in $DK_IMAGE_APPS; do
            # "command -v" names shell builtins such as true and pwd, not files.
            if ! dkb_bin=$(path_executable_file "$dkb_app"); then
                dk_say "no executable file $dkb_app in PATH ($PATH)"
                return 1
            fi
            dk_stage_binary "$dkb_bin" "$dkb_stage" "$dkb_app" || return $?
        done
        DK_IMG="tk-dk-minimal:$DK_RUNID"
    fi
    tar -C "$dkb_stage" -cf "$DK_EVID/rootfs.tar" . || return 1
    dk_call 120 import "$DK_EVID/rootfs.tar" "$DK_IMG" || return 2
    DK_IMG_BUILT=1
    return 0
}

# dk_install_docker: on Debian and Ubuntu images that leave docker out (the
# Ubuntu server images carry docker.io in universe, not in the rootfs), install
# it through the package provider (docker maps to docker.io in
# pkg_command_map.conf) and start its units. Yocto and other embedded images
# stay image-only. Returns 0 when the docker CLI is present afterwards, else 1
# with the reason in DK_INSTALL_NOTE.
dk_install_docker() {
    DK_INSTALL_NOTE=""
    if ! command -v pkg_ensure_command >/dev/null 2>&1 &&
       [ -n "${TOOLS:-}" ] && [ -f "$TOOLS/lib_pkg_provider.sh" ]; then
        # shellcheck disable=SC1091
        . "$TOOLS/lib_pkg_provider.sh"
    fi
    for dki_fn in pkg_detect_os_id pkg_package_recovery_supported_os pkg_check_dependencies_recover_enabled \
        pkg_lookup_packages_for_command pkg_ensure_command; do
        if ! command -v "$dki_fn" >/dev/null 2>&1; then
            DK_INSTALL_NOTE="no package provider to install it"
            return 1
        fi
    done
    dki_os=$(pkg_detect_os_id 2>/dev/null)
    if ! pkg_package_recovery_supported_os "$dki_os"; then
        DK_INSTALL_NOTE="the ${dki_os:-unknown} image provides docker only through its image recipe"
        return 1
    fi
    if ! pkg_check_dependencies_recover_enabled; then
        DK_INSTALL_NOTE="package recovery is disabled"
        return 1
    fi
    if ! pkg_lookup_packages_for_command docker >/dev/null 2>&1; then
        DK_INSTALL_NOTE="no docker package is mapped for $dki_os"
        return 1
    fi
    dk_say "docker CLI missing on $dki_os, installing it through the package provider"
    if command -v ensure_reasonable_clock >/dev/null 2>&1; then
        ensure_reasonable_clock || true
    fi
    if command -v wait_for_time_sync >/dev/null 2>&1; then
        wait_for_time_sync || dk_say "clock not synchronized yet, package signatures may be rejected"
    fi
    if ! pkg_ensure_command docker; then
        dki_uplink=""
        if command -v get_network_uplink_ipv4 >/dev/null 2>&1; then
            dki_uplink=$(get_network_uplink_ipv4 2>/dev/null) || dki_uplink=""
        fi
        if [ -z "$dki_uplink" ]; then
            DK_INSTALL_NOTE="the $dki_os image does not ship docker and it cannot be installed: the target has no network uplink"
        else
            DK_INSTALL_NOTE="the $dki_os image does not ship docker and installing it failed (uplink $dki_uplink, see the package provider log)"
        fi
        return 1
    fi
    command -v docker >/dev/null 2>&1 || return 1
    if command -v systemctl >/dev/null 2>&1; then
        for dki_unit in docker.socket docker.service; do
            dk_say "run: systemctl start $dki_unit (limit 60s)"
            if ! run_with_bounded_timeout 60 systemctl start "$dki_unit" >/dev/null 2>&1; then
                dk_say "systemctl start $dki_unit did not succeed within 60s, docker info decides"
            fi
        done
    fi
    dk_say "docker installed at runtime on $dki_os"
    return 0
}

# dk_daemon_shipped: 0 when the image ships a docker daemon, a dockerd
# executable or a docker.service unit in the standard packaging locations
# (DK_HOSTTEST_ROOT is a host-fixture prefix), with the evidence in DK_DAEMON_EVID.
dk_daemon_shipped() {
    DK_DAEMON_EVID=""
    for dkd_f in "$DK_HOSTTEST_ROOT"/usr/bin/dockerd "$DK_HOSTTEST_ROOT"/usr/sbin/dockerd "$DK_HOSTTEST_ROOT"/bin/dockerd \
        "$DK_HOSTTEST_ROOT"/sbin/dockerd "$DK_HOSTTEST_ROOT"/usr/local/bin/dockerd; do
        if [ -f "$dkd_f" ] && [ -x "$dkd_f" ]; then
            DK_DAEMON_EVID="$dkd_f"
            break
        fi
    done
    for dkd_f in "$DK_HOSTTEST_ROOT"/lib/systemd/system/docker.service "$DK_HOSTTEST_ROOT"/usr/lib/systemd/system/docker.service \
        "$DK_HOSTTEST_ROOT"/etc/systemd/system/docker.service; do
        if [ -f "$dkd_f" ]; then
            DK_DAEMON_EVID="${DK_DAEMON_EVID:+$DK_DAEMON_EVID, }$dkd_f"
            break
        fi
    done
    [ -n "$DK_DAEMON_EVID" ]
}

# dk_unit_state: print the docker units' state and the last daemon log lines.
dk_unit_state() {
    command -v systemctl >/dev/null 2>&1 || { dk_say "docker unit state: no systemctl on the DUT"; return 0; }
    dk_say "docker unit state (systemctl is-active docker.service docker.socket):"
    run_with_bounded_timeout 15 systemctl is-active docker.service docker.socket 2>&1 | while IFS= read -r dku_l; do
        dk_say "  $dku_l"
    done
    if command -v journalctl >/dev/null 2>&1; then
        dk_say "last docker.service journal lines (journalctl -u docker.service -n 10 --no-pager):"
        run_with_bounded_timeout 15 journalctl -u docker.service -n 10 --no-pager 2>&1 | while IFS= read -r dku_l; do
            dk_say "  | $dku_l"
        done
    fi
    return 0
}

# dk_prepare <required true|false> <image> <pull-timeout>
# Check the CLI, the daemon and an image source. A missing CLI is installed
# first where dk_install_docker applies. Returns 0 when ready, 10 for a SKIP
# (reason in DK_REASON: no CLI, a CLI without a shipped daemon, a socket this
# user may not open, or no image source), 11 for a FAIL (REQUIRE_DOCKER=true,
# a shipped or runtime-installed daemon that does not answer, or a broken
# image).
dk_prepare() {
    dkq_req="$1"
    DK_REASON=""
    DK_INSTALLED=0
    if [ -n "$DK_HOSTTEST_ROOT" ]; then
        log_warn "DK_HOSTTEST_ROOT=$DK_HOSTTEST_ROOT is set: packaging lookups use that host-fixture prefix, not the DUT rootfs"
    fi
    if ! command -v docker >/dev/null 2>&1; then
        if ! dk_install_docker; then
            DK_REASON="docker CLI not found on the DUT${DK_INSTALL_NOTE:+ ($DK_INSTALL_NOTE)}"
            [ "$dkq_req" = "true" ] && return 11
            return 10
        fi
        DK_INSTALLED=1
    fi
    dk_say "docker CLI: $(command -v docker)"
    dkq_try=1
    while ! dk_call 60 info --format '{{.ServerVersion}} {{.Driver}}'; do
        if [ "$DK_TO" -eq 1 ] && [ "$dkq_try" -lt 3 ]; then
            dk_say "docker info timed out (attempt $dkq_try of 3), the daemon may still be starting; retrying"
            dkq_try=$((dkq_try + 1))
            continue
        fi
        if [ "$DK_TO" -eq 1 ]; then
            dk_unit_state
            DK_REASON="docker CLI present but the daemon did not answer docker info in 3 attempts of 60s (rc=$DK_RC timed_out=$DK_TO)"
            return 11
        fi
        dkq_err=$(tr -d '\r' <"$DK_OUT" | sed -n '1p' | cut -c1-200)
        if [ "$DK_INSTALLED" -eq 1 ]; then
            dk_unit_state
            DK_REASON="docker installed at runtime but its daemon is not reachable (docker info rc=$DK_RC): $dkq_err"
            return 11
        fi
        if tr -d '\r' <"$DK_OUT" | grep -qi 'permission denied'; then
            DK_REASON="user $(id -un 2>/dev/null) may not open the docker daemon socket (policy: run as root or in the docker group; docker info rc=$DK_RC): $dkq_err"
            [ "$dkq_req" = "true" ] && return 11
            return 10
        fi
        if dk_daemon_shipped; then
            dk_unit_state
            DK_REASON="the image ships the docker daemon ($DK_DAEMON_EVID) but docker info fails rc=$DK_RC: $dkq_err"
            return 11
        fi
        DK_REASON="docker CLI present but no docker daemon is shipped (no dockerd in /usr/bin, /usr/sbin, /bin, /sbin or /usr/local/bin, no docker.service unit) and none answers (docker info rc=$DK_RC): $dkq_err"
        [ "$dkq_req" = "true" ] && return 11
        return 10
    done
    dk_say "docker daemon: $(tr -d '\r' <"$DK_OUT" | sed -n '1p')"
    if [ -n "$2" ]; then
        if dk_call 30 image inspect "$2"; then
            DK_IMG="$2"
            dk_say "image $2 present locally"
        elif dk_call "$3" pull "$2"; then
            DK_IMG="$2"
        else
            dk_say "image $2 neither local nor pullable (registry unreachable), building a local image"
        fi
    fi
    if [ -z "$DK_IMG" ]; then
        dk_build_image
        dkq_rc=$?
        if [ "$dkq_rc" -eq 1 ]; then
            DK_REASON="no image source: IMAGE not available, and the DUT has no tar or neither busybox nor all of $DK_IMAGE_APPS to build one"
            [ "$dkq_req" = "true" ] && return 11
            return 10
        elif [ "$dkq_rc" -ne 0 ]; then
            if [ -n "$DK_BUILD_REASON" ]; then
                DK_REASON="$DK_BUILD_REASON"
            else
                DK_REASON="docker import of the staged rootfs failed (rc=$DK_RC): $(sed -n '1p' "$DK_OUT")"
            fi
            return 11
        fi
        dk_say "built local test image $DK_IMG"
    fi
    dk_newname smoke
    if ! dk_call "$DK_CMD_TIMEOUT" run --rm --name "$DK_NAME" --label "$DK_LABEL" "$DK_IMG" sh -c 'touch /tmp/x; ls /tmp/x; sleep 0'; then
        DK_REASON="image $DK_IMG cannot run 'sh -c' (docker run rc=$DK_RC): $(sed -n '1p' "$DK_OUT")"
        return 11
    fi
    return 0
}

# dk_kernel_begin / dk_kernel_end <evidence-dir>: kernel log window with
# attributed fault blocks. dk_kernel_end returns 0 when no container-related
# fault block was found, 1 when one was and 2 when the log is unreadable.
dk_kernel_begin() {
    DK_KMARK=$(kernel_log_mark 2>/dev/null || printf '0\n')
}

# dk_kernel_end prints the scan parameters and the collected, treated and
# counted fault blocks, and sets DK_KFAULT_FIRST to the first counted header.
dk_kernel_end() {
    dkk_log="$1/kernel-window.log"
    DK_KFAULT_FIRST=""
    log_info "kernel fault scan: source dmesg after mark '$DK_KMARK' (kernel_log_mark), fault headers /$KERNEL_FAULT_HEADER_ERE/, counted when attributed to modules /$DK_FAULT_MODULES/ or tasks /$DK_FAULT_TASKS/"
    if ! kernel_log_since "$DK_KMARK" "$dkk_log" 2>/dev/null; then
        log_warn "kernel log unreadable (window ${KERNEL_LOG_SINCE_STATUS:-unavailable}), container faults cannot be ruled out"
        return 2
    fi
    dkk_win="${KERNEL_LOG_SINCE_STATUS:-unknown}"
    if [ "$dkk_win" != "exact" ]; then
        log_warn "kernel log window is '$dkk_win', not exact: the mark left the ring buffer or was approximated, so a fault from before the run can be in the window"
    fi
    kernel_fault_report "$dkk_log" "$DK_FAULT_MODULES" "$1" "the docker container lifecycle" "" "$DK_FAULT_TASKS"
    dkk_rc=$?
    dkk_read=$(awk 'END { print NR }' "$dkk_log" 2>/dev/null)
    dkk_counted=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$1/kernel-faults.log" 2>/dev/null) || dkk_counted=0
    dkk_other=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$1/kernel-other-faults.log" 2>/dev/null) || dkk_other=0
    log_info "kernel fault scan summary: window $dkk_win, ${dkk_read:-0} window line(s) read, $((dkk_counted + dkk_other)) fault header(s) collected, $dkk_other treated as outside the container path (rule: no attributed module or task, printed as KERNEL-OTHER-FAULT, not counted), $dkk_counted counted (rule: attributed module or task, printed as KERNEL-FAULT)"
    if [ "$dkk_counted" -gt 0 ]; then
        DK_KFAULT_FIRST=$(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$1/kernel-faults.log" 2>/dev/null | cut -c1-200)
    fi
    if [ "$dkk_rc" -eq 0 ]; then
        return 1
    fi
    if [ "$dkk_rc" -eq 2 ]; then
        return 2
    fi
    return 0
}

# dk_lifecycle_describe <stop-timeout>: print the docker commands dk_lifecycle
# runs, for callers that repeat it with DK_QUIET set.
dk_lifecycle_describe() {
    dk_say "lifecycle sequence per container <name>: docker run -d --name <name> --label $DK_LABEL $DK_IMG sh -c \"$(dk_loop_cmd '<token>')\";" \
        "poll docker inspect --format {{.State.Status}} <name> until running (20s); docker ps --filter label=$DK_LABEL;" \
        "poll docker logs <name> for <token> (15s); docker exec <name> sh -c 'touch /tmp/m-<token>'; docker diff <name>;" \
        "docker stop -t $1 <name>; poll until exited (10s); docker start <name>; poll until running (20s);" \
        "docker kill <name>; poll until exited (20s); docker inspect --format {{.State.ExitCode}} <name> (expect 137);" \
        "docker rm <name>; docker ps -a --filter label=$DK_LABEL (expect absent)"
}

# dk_lifecycle <name> <token> <stop-timeout> <label-for-messages>
# Full lifecycle of one container, shared by the concurrency and stability
# suites: run -d, running, ps Up, logs token, exec marker, diff, stop, start,
# kill (137), rm. Prints the failing step into DK_STEP_FAIL, returns 1 on it.
dk_lifecycle() {
    dkf_n="$1"
    dkf_tok="$2"
    dkf_stop="$3"
    DK_STEP_FAIL=""
    dk_run_loop "$dkf_n" "$dkf_tok" || { DK_STEP_FAIL="run -d rc=$DK_RC"; return 1; }
    dk_wait_status "$dkf_n" running 20 || { DK_STEP_FAIL="not running, status '$DK_VAL'"; return 1; }
    dk_ps_status "$dkf_n" || { DK_STEP_FAIL="$DK_WHY"; return 1; }
    case "$DK_VAL" in
        Up*) : ;;
        *) DK_STEP_FAIL="docker ps shows '$DK_VAL', expected Up"; return 1 ;;
    esac
    dk_logs_have "$dkf_n" "$dkf_tok" 15 || { DK_STEP_FAIL="logs lack $dkf_tok"; return 1; }
    if [ -n "${DK_HOOK:-}" ]; then
        "$DK_HOOK" "$dkf_n" "$dkf_tok" || { DK_STEP_FAIL="hook $DK_HOOK failed: ${DK_HOOK_MSG:-}"; return 1; }
    fi
    dk_call "$DK_CMD_TIMEOUT" exec "$dkf_n" sh -c "touch /tmp/m-$dkf_tok" || { DK_STEP_FAIL="exec rc=$DK_RC"; return 1; }
    dk_call 30 diff "$dkf_n" || { DK_STEP_FAIL="diff rc=$DK_RC"; return 1; }
    if ! grep -qx "A /tmp/m-$dkf_tok" "$DK_OUT"; then
        DK_STEP_FAIL="diff lacks 'A /tmp/m-$dkf_tok': $(tr '\n' ' ' <"$DK_OUT" | cut -c1-160)"
        return 1
    fi
    dkf_marks=$(grep -c '^A /tmp/m-' "$DK_OUT")
    if [ "$dkf_marks" -ne 1 ]; then
        DK_STEP_FAIL="diff shows $dkf_marks marker files, expected exactly 1 (state of another container leaked in?)"
        return 1
    fi
    dk_call $((dkf_stop + 30)) stop -t "$dkf_stop" "$dkf_n" || { DK_STEP_FAIL="stop rc=$DK_RC timed_out=$DK_TO"; return 1; }
    dk_wait_status "$dkf_n" exited 10 || { DK_STEP_FAIL="not exited after stop, status '$DK_VAL'"; return 1; }
    dk_call "$DK_CMD_TIMEOUT" start "$dkf_n" || { DK_STEP_FAIL="start rc=$DK_RC"; return 1; }
    dk_wait_status "$dkf_n" running 20 || { DK_STEP_FAIL="not running after start, status '$DK_VAL'"; return 1; }
    dk_call 30 kill "$dkf_n" || { DK_STEP_FAIL="kill rc=$DK_RC"; return 1; }
    dk_wait_status "$dkf_n" exited 20 || { DK_STEP_FAIL="not exited after kill, status '$DK_VAL'"; return 1; }
    dk_inspect "$dkf_n" '{{.State.ExitCode}}' || { DK_STEP_FAIL="inspect rc=$DK_RC"; return 1; }
    if [ "$DK_VAL" != "137" ]; then
        DK_STEP_FAIL="ExitCode after kill is '$DK_VAL', expected 137"
        return 1
    fi
    dk_call 60 rm "$dkf_n" || { DK_STEP_FAIL="rm rc=$DK_RC"; return 1; }
    dk_ps_status -a "$dkf_n" || { DK_STEP_FAIL="after rm: $DK_WHY"; return 1; }
    if [ -n "$DK_VAL" ]; then
        DK_STEP_FAIL="container still listed by ps -a after rm: '$DK_VAL'"
        return 1
    fi
    return 0
}
