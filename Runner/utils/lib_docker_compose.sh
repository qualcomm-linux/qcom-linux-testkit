#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# shellcheck disable=SC2034 # Variables are consumed by the sourcing suites.
# Docker Compose helpers shared by the System/Docker_Compose_* suites. Source
# functestlib.sh first. Every docker and compose call is bounded, logged with
# its arguments, return code and output, and every project this run creates is
# recorded in a list so cleanup removes exactly what it created. The helpers
# need nothing from other docker libraries; all names start with dcp_ / DCP_.

DCP_RUNID="${DCP_RUNID:-$$}"
# Poll bounded calls every 50 ms so short calls are not rounded up to a second.
BOUNDED_TIMEOUT_POLL_INTERVAL="${BOUNDED_TIMEOUT_POLL_INTERVAL:-0.05}"
DCP_SEQ=0
DCP_TAG=""
DCP_QUIET=0
DCP_EVID=""
DCP_OUT=""
DCP_RC=0
DCP_TO=0
DCP_MODE=""
DCP_VERSION=""
DCP_IMG=""
DCP_IMG_BUILT=0
DCP_PY=""
DCP_PY_WHY=""
DCP_WEB=""
DCP_REASON=""
DCP_PORT="${DCP_PORT:-8080}"
DCP_PROJ=""
DCP_DIR=""
DCP_CID=""
DCP_VAL=""
DCP_NC=0
DCP_NN=0
DCP_NV=0
DCP_CMD_TIMEOUT="${DCP_CMD_TIMEOUT:-120}"
# Total readiness wait for the docker daemon, one docker info try is bounded
# by DCP_DAEMON_TRY seconds.
DCP_DAEMON_WAIT="${DCP_DAEMON_WAIT:-120}"
DCP_DAEMON_TRY="${DCP_DAEMON_TRY:-20}"
DCP_FAULT_MODULES='\[(overlay|veth|bridge|br_netfilter|nf_tables|nf_conntrack|nf_nat|xt_[a-z_]+)\]|(^|[^[:alnum:]_])(ovl_|veth_|br_|br_nf_|nft_|nf_conntrack_|nf_ct_|nf_nat_|cgroup_|mem_cgroup_|memcg_)'
DCP_FAULT_TASKS='dockerd|containerd|containerd-shim|runc|docker-init|docker-compose'
COMPOSE_ANSI=never
COMPOSE_PROGRESS=plain
export COMPOSE_ANSI COMPOSE_PROGRESS

# dcp_say <message>: console line carrying the worker tag when one is set.
dcp_say() {
    if [ -n "$DCP_TAG" ]; then
        log_info "[$DCP_TAG] $*"
    else
        log_info "$*"
    fi
}

# dcp_setup_out <dir>: create the evidence directory and the scratch output.
dcp_setup_out() {
    DCP_EVID="$1"
    mkdir -p "$DCP_EVID" || return 1
    DCP_OUT="$DCP_EVID/compose.out"
    : >"$DCP_OUT" || return 1
    : >"$DCP_EVID/projects.list"
}

# dcp_exec <output-file> <executable> [arg...]: replace the backgrounded
# subshell with the command, output captured, so the TERM/KILL of the bounded
# timeout (and of bounded_timeout_cancel) reaches the docker client itself.
# The command must be an executable, not a shell function.
dcp_exec() {
    dce_o="$1"
    shift
    exec "$@" >"$dce_o" 2>&1 </dev/null
}

# dcp_quote_argv <arg...>
# Print the arguments as one command line a POSIX shell reads back unchanged:
# an argument holding characters outside [A-Za-z0-9_./:=@%+,-] (or empty) is
# single-quoted, with embedded single quotes written as '\''.
dcp_quote_argv() {
    dcqa_out=""
    for dcqa_a in "$@"; do
        case "$dcqa_a" in
            "" | *[!A-Za-z0-9_./:=@%+,-]*)
                dcqa_a="'$(printf '%s' "$dcqa_a" | sed "s/'/'\\\\''/g")'"
                ;;
        esac
        dcqa_out="$dcqa_out${dcqa_out:+ }$dcqa_a"
    done
    printf '%s\n' "$dcqa_out"
}

# dcp_run <timeout-s> <command...>
# Run a command bounded, capture stdout and stderr in $DCP_OUT, set DCP_RC and
# DCP_TO (1 when our deadline expired), print the command, status and the first
# lines of the output (always on a non-zero status, otherwise unless DCP_QUIET).
dcp_run() {
    dcr_t="$1"
    shift
    DCP_RC=0
    # dcp_cx is a shell function, which exec cannot run: expand it to the
    # compose command line, then print exactly the argv the bounded child
    # runs, quoted so it can be pasted into a shell; a poll repeating the
    # same command prints it once.
    if [ "$1" = dcp_cx ]; then
        dcr_p=$2
        dcr_d=$3
        shift 3
        if [ "$DCP_MODE" = plugin ]; then
            set -- docker compose -p "$dcr_p" -f "$dcr_d/docker-compose.yml" "$@"
        else
            set -- docker-compose -p "$dcr_p" -f "$dcr_d/docker-compose.yml" "$@"
        fi
    fi
    dcr_cmd=$(dcp_quote_argv "$@")
    if [ "$dcr_cmd" != "${DCP_LAST_CMD:-}" ]; then
        dcp_say "[cmd] $dcr_cmd (limit ${dcr_t}s)"
        DCP_LAST_CMD=$dcr_cmd
    fi
    # The redirection lives in the child (dcp_exec), not on this call: a signal
    # trap running inside the call would otherwise log into $DCP_OUT.
    run_with_bounded_timeout "$dcr_t" dcp_exec "$DCP_OUT" "$@"
    DCP_RC=$?
    DCP_TO=${BOUNDED_TIMEOUT_EXPIRED:-0}
    if [ "$DCP_QUIET" -eq 0 ] || [ "$DCP_RC" -ne 0 ]; then
        dcp_say "$dcr_cmd -> rc=$DCP_RC timed_out=$DCP_TO (limit ${dcr_t}s)"
        if [ -s "$DCP_OUT" ]; then
            tr -d '\r' <"$DCP_OUT" | sed -n '1,8p' | while IFS= read -r dcr_line; do
                dcp_say "  | $dcr_line"
            done
        fi
    fi
    return "$DCP_RC"
}

# dcp_expect_reject <timeout-s> <cause-ere> <command...>
# Run a command that must be refused for the stated cause. Returns 0 when it
# exits non-zero within its bound and its output matches <cause-ere>
# (case-insensitive; DCP_MATCH holds the first matching line), 1 when it
# succeeded, 2 when it failed for another reason (deadline, daemon or CLI
# error); DCP_WHY then names the deciding value (the bound it hit, or rc and
# the cause it did not find) and the first output line.
dcp_expect_reject() {
    dcer_t="$1"
    dcer_re="$2"
    shift 2
    DCP_MATCH=""
    DCP_WHY=""
    if dcp_run "$dcer_t" "$@"; then
        return 1
    fi
    DCP_MATCH=$(tr -d '\r' <"$DCP_OUT" | grep -i -E -m 1 -- "$dcer_re")
    if [ "$DCP_TO" -eq 0 ] && [ -n "$DCP_MATCH" ]; then
        dcp_say "refused as expected (cause /$dcer_re/): $DCP_MATCH"
        return 0
    fi
    if [ "$DCP_TO" -eq 1 ]; then
        DCP_WHY="the call hit its ${dcer_t}s bound (rc=$DCP_RC), first line: $(tr -d '\r' <"$DCP_OUT" | sed -n '1p')"
    else
        DCP_WHY="rc=$DCP_RC, output does not name the expected cause /$dcer_re/, first line: $(tr -d '\r' <"$DCP_OUT" | sed -n '1p')"
    fi
    return 2
}

# dcp_quiet <timeout-s> <command...>: dcp_run without the success echo.
dcp_quiet() {
    dcq_save=$DCP_QUIET
    DCP_QUIET=1
    dcp_run "$@"
    dcq_rc=$?
    DCP_QUIET=$dcq_save
    return "$dcq_rc"
}

# dcp_cx <project> <dir> <compose args...>: the compose CLI found by
# dcp_detect, pinned to one project and its compose file.
dcp_cx() {
    dcx_p="$1"
    dcx_f="$2/docker-compose.yml"
    shift 2
    if [ "$DCP_MODE" = plugin ]; then
        docker compose -p "$dcx_p" -f "$dcx_f" "$@"
    else
        docker-compose -p "$dcx_p" -f "$dcx_f" "$@"
    fi
}

# dcp_detect: set DCP_MODE (plugin|standalone) and DCP_VERSION. Returns 1
# when neither "docker compose" nor docker-compose answers.
dcp_detect() {
    DCP_MODE=""
    if dcp_quiet 30 docker compose version; then
        DCP_MODE=plugin
    elif command -v docker-compose >/dev/null 2>&1 && dcp_quiet 30 docker-compose version; then
        DCP_MODE=standalone
    else
        return 1
    fi
    DCP_VERSION=$(tr -d '\r' <"$DCP_OUT" | sed -n '1p')
    return 0
}

# dcp_copy_into <stage> <file>: stage one DUT file at the same path under the
# staging rootfs. A symlink (or a path through a symlinked directory) is
# staged as a symlink to its real file, which is copied once. Returns 1 when
# the copy fails.
dcp_copy_into() {
    dci_real=$(readlink -f "$2" 2>/dev/null) || dci_real=$2
    if [ ! -e "$1$dci_real" ]; then
        mkdir -p "$1$(dirname "$dci_real")" && cp -L "$dci_real" "$1$dci_real" || return 1
    fi
    if [ "$dci_real" != "$2" ] && [ ! -e "$1$2" ]; then
        mkdir -p "$1$(dirname "$2")" && ln -s "$dci_real" "$1$2" || return 1
    fi
    return 0
}

# dcp_busybox_serves <busybox>: 0 when the busybox can run the web service
# itself, with the same applet rules dcp_prepare applies: httpd, or nc with
# listen mode plus mkfifo, cat and wc for the srv.sh responder.
dcp_busybox_serves() {
    "$1" --list 2>/dev/null </dev/null >"$DCP_EVID/host-busybox.applets" || return 1
    grep -qx httpd "$DCP_EVID/host-busybox.applets" && return 0
    for dbs_app in nc mkfifo cat wc; do
        grep -qx "$dbs_app" "$DCP_EVID/host-busybox.applets" || return 1
    done
    run_with_timeout 10 "$1" nc --help 2>&1 </dev/null | grep -q -e '-l'
}

# dcp_stage_python <stage>: copy the DUT python3 into the staging rootfs with
# exactly the files the web responder (srv.py: os, socket, sys) loads: the
# interpreter and its ELF program interpreter (PT_INTERP, the path the kernel
# opens, which can differ from the mapped path on merged-/usr layouts), every
# file it maps (libpython, libc, extension modules) with the SONAME links
# naming them, and every imported module source, found by running that
# import set with the service flags (-I -S -B) in an empty environment like
# the container's. Sets DCP_PY to the interpreter path inside the image
# (the real path of sys.executable). Returns 1 when the DUT has no python3,
# 2 when the shipped python3 cannot run the responder imports or staging a
# file fails (DCP_BUILD_WHY says why).
dcp_stage_python() {
    DCP_PY=""
    DCP_BUILD_WHY=""
    if ! dsp_py=$(command -v python3 2>/dev/null); then
        DCP_BUILD_WHY="no python3 in PATH"
        dcp_say "image build: $DCP_BUILD_WHY"
        return 1
    fi
    dsp_real=$(readlink -f "$dsp_py" 2>/dev/null) || dsp_real=$dsp_py
    run_with_timeout 60 env -i "$dsp_real" -I -S -B -c 'import os, select, socket, sys
print(sys.executable)
print(os.path.realpath(sys.executable))
lib = os.path.dirname(os.path.realpath(socket.__file__))
print("@" + lib)
# The prefix landmark (os may be frozen without a file of its own) and the
# codecs a locale coerced to UTF-8 in the container may need.
for n in ("os.py", "os.pyc", "encodings/utf_8.py", "encodings/ascii.py", "encodings/latin_1.py"):
    print(os.path.join(lib, n))
for m in list(sys.modules.values()):
    f = getattr(m, "__file__", None)
    if f:
        print(f)
        print(os.path.realpath(f))
maps = set()
with open("/proc/self/maps") as fh:
    for line in fh:
        p = line.split()
        if len(p) >= 6 and p[5].startswith("/"):
            maps.add(p[5])
for f in sorted(maps):
    print(f)
# The loader looks libraries up by SONAME: keep the symlinks naming a mapped file.
for d in sorted(set(os.path.dirname(f) for f in maps)):
    try:
        names = os.listdir(d)
    except OSError:
        continue
    for n in names:
        f = os.path.join(d, n)
        if os.path.islink(f) and os.path.realpath(f) in maps:
            print(f)
import struct
with open(sys.executable, "rb") as fh:
    h = fh.read(1 << 16)
if h[:4] == b"\x7fELF" and h[4] in (1, 2) and h[5] in (1, 2):
    e = "<" if h[5] == 1 else ">"
    if h[4] == 2:
        phoff, = struct.unpack_from(e + "Q", h, 32)
        phsz, phnum = struct.unpack_from(e + "HH", h, 54)
        fmt, at = e + "QQQQ", 8
    else:
        phoff, = struct.unpack_from(e + "I", h, 28)
        phsz, phnum = struct.unpack_from(e + "HH", h, 42)
        fmt, at = e + "IIII", 4
    for i in range(phnum):
        off = phoff + i * phsz
        if off + phsz > len(h):
            break
        ptype, = struct.unpack_from(e + "I", h, off)
        if ptype == 3:
            ioff, _, _, isz = struct.unpack_from(fmt, h, off + at)
            print(h[ioff:ioff + isz].rstrip(b"\0").decode())' >"$DCP_EVID/python.files" 2>"$DCP_EVID/python.err" </dev/null
    dsp_rc=$?
    if [ "$dsp_rc" -ne 0 ]; then
        DCP_BUILD_WHY="$dsp_real cannot import os, select, socket and sys (rc=$dsp_rc): $(sed -n '1p' "$DCP_EVID/python.err")"
        dcp_say "image build: $DCP_BUILD_WHY"
        return 2
    fi
    # The interpreter the probe really ran (a PATH entry can be a launcher).
    dsp_exe=$(sed -n '2p' "$DCP_EVID/python.files")
    if [ -n "$dsp_exe" ] && [ -f "$dsp_exe" ]; then
        dsp_real=$dsp_exe
    fi
    dsp_lib=$(sed -n 's/^@//p' "$DCP_EVID/python.files" | sed -n '1p')
    if [ -z "$dsp_lib" ] || { [ ! -f "$dsp_lib/os.py" ] && [ ! -f "$dsp_lib/os.pyc" ]; }; then
        DCP_BUILD_WHY="python3 stdlib directory '$dsp_lib' has no os.py or os.pyc landmark"
        dcp_say "image build: $DCP_BUILD_WHY"
        return 2
    fi
    mkdir -p "$1$dsp_lib/lib-dynload"
    sort -u -o "$DCP_EVID/python.files" "$DCP_EVID/python.files"
    dsp_n=0
    while IFS= read -r dsp_f || [ -n "$dsp_f" ]; do
        [ -f "$dsp_f" ] || continue
        # The locale archive is mapped by the C library only for the host
        # locale; the container runs in the C locale and does not need it.
        case "$dsp_f" in
            */locale/locale-archive) continue ;;
        esac
        if ! dcp_copy_into "$1" "$dsp_f"; then
            DCP_BUILD_WHY="cannot copy $dsp_f (python3 responder) into the image rootfs"
            dcp_say "image build: $DCP_BUILD_WHY"
            return 2
        fi
        dsp_n=$((dsp_n + 1))
    done <"$DCP_EVID/python.files"
    if [ ! -f "$1$dsp_real" ]; then
        DCP_BUILD_WHY="python3 interpreter $dsp_real was not staged (sys.executable did not resolve to it)"
        dcp_say "image build: $DCP_BUILD_WHY"
        return 2
    fi
    DCP_PY=$dsp_real
    dcp_say "python3 responder: $dsp_real ($("$dsp_real" -V 2>&1 </dev/null)), $dsp_n paths staged (interpreter, ELF interpreter, mapped libraries, imported modules)"
    return 0
}

# dcp_find_busybox: print the DUT busybox binary (PATH first, then /bin and
# /usr/bin, including busybox.nosuid and .suid). Returns 1 when there is none.
dcp_find_busybox() {
    for dfb_c in busybox busybox.nosuid busybox.suid; do
        dfb_bb=$(command -v "$dfb_c" 2>/dev/null) && { printf '%s\n' "$dfb_bb"; return 0; }
    done
    for dfb_c in /bin/busybox* /usr/bin/busybox*; do
        if [ -f "$dfb_c" ]; then
            printf '%s\n' "$dfb_c"
            return 0
        fi
    done
    return 1
}

# dcp_build_image: import a rootfs holding the DUT busybox, its shared
# libraries and the glibc name-service modules as a local image, no registry
# needed. When the busybox has no httpd and no nc -l (the OE default busybox
# config), the DUT python3 is staged as well for the srv.py responder.
# Returns 1 without busybox or tar (a missing prerequisite), 2 for a copy,
# tar, library-list or import failure. DCP_BUILD_WHY always holds the reason
# of a non-zero return.
dcp_build_image() {
    DCP_BUILD_WHY=""
    dcb_bb=$(dcp_find_busybox) || dcb_bb=""
    if [ -z "$dcb_bb" ]; then
        DCP_BUILD_WHY="no busybox binary in PATH, /bin or /usr/bin"
        dcp_say "image build: $DCP_BUILD_WHY"
        return 1
    fi
    if command -v tar >/dev/null 2>&1; then
        dcb_tar="tar"
    elif "$dcb_bb" --list 2>/dev/null | grep -qx tar; then
        dcb_tar="$dcb_bb tar"
    else
        DCP_BUILD_WHY="neither tar nor a busybox tar applet on the DUT"
        dcp_say "image build: $DCP_BUILD_WHY"
        return 1
    fi
    dcp_say "image build: busybox=$dcb_bb tar='$dcb_tar'"
    dcb_stage="$DCP_EVID/rootfs"
    rm -rf "$dcb_stage"
    if ! mkdir -p "$dcb_stage/bin" "$dcb_stage/tmp" "$dcb_stage/etc"; then
        DCP_BUILD_WHY="cannot create the staging directory $dcb_stage"
        dcp_say "image build: $DCP_BUILD_WHY"
        return 2
    fi
    chmod 1777 "$dcb_stage/tmp"
    if ! cp -L "$dcb_bb" "$dcb_stage/bin/busybox"; then
        DCP_BUILD_WHY="cannot copy $dcb_bb into $dcb_stage/bin"
        dcp_say "image build: $DCP_BUILD_WHY"
        return 2
    fi
    chmod 755 "$dcb_stage/bin/busybox"
    if command -v ldd >/dev/null 2>&1; then
        ldd "$dcb_bb" >"$DCP_EVID/busybox.ldd" 2>&1
        awk '{ for (i = 1; i <= NF; i++) if (substr($i, 1, 1) == "/") print $i }' "$DCP_EVID/busybox.ldd" | sort -u >"$DCP_EVID/busybox.libs"
        if [ ! -s "$DCP_EVID/busybox.libs" ] && ! grep -qiE 'not a dynamic|statically linked' "$DCP_EVID/busybox.ldd"; then
            DCP_BUILD_WHY="ldd listed no shared library for $dcb_bb: $(sed -n '1p' "$DCP_EVID/busybox.ldd")"
            dcp_say "image build: $DCP_BUILD_WHY"
            return 2
        fi
    else
        # No ldd on the DUT: a running busybox lists its mapped libraries.
        "$dcb_bb" sleep 3 &
        dcb_pid=$!
        sleep 1
        awk 'substr($6, 1, 1) == "/" { print $6 }' "/proc/$dcb_pid/maps" 2>/dev/null | sort -u >"$DCP_EVID/busybox.libs"
        kill "$dcb_pid" 2>/dev/null
        wait "$dcb_pid" 2>/dev/null
        dcp_say "ldd missing, libraries taken from /proc/$dcb_pid/maps"
        if [ ! -s "$DCP_EVID/busybox.libs" ]; then
            DCP_BUILD_WHY="ldd missing and /proc/$dcb_pid/maps of $dcb_bb listed no mapped file"
            dcp_say "image build: $DCP_BUILD_WHY"
            return 2
        fi
    fi
    dcp_say "busybox $dcb_bb, shared libraries copied into the image:"
    while IFS= read -r dcb_lib || [ -n "$dcb_lib" ]; do
        [ -f "$dcb_lib" ] || continue
        dcb_dir=$(dirname "$dcb_lib")
        if ! mkdir -p "$dcb_stage$dcb_dir" || ! cp -L "$dcb_lib" "$dcb_stage$dcb_dir/"; then
            DCP_BUILD_WHY="cannot copy library $dcb_lib into the image rootfs"
            dcp_say "image build: $DCP_BUILD_WHY"
            return 2
        fi
        dcp_say "  $dcb_lib"
        # getaddrinfo() dlopens the NSS modules, ldd does not list them; the
        # service-name lookup of wget needs them next to libc.
        for dcb_nss in "$dcb_dir"/libnss_files.so* "$dcb_dir"/libnss_dns.so* "$dcb_dir"/libresolv.so*; do
            [ -f "$dcb_nss" ] || continue
            if ! cp -L "$dcb_nss" "$dcb_stage$dcb_dir/"; then
                DCP_BUILD_WHY="cannot copy $dcb_nss into the image rootfs"
                dcp_say "image build: $DCP_BUILD_WHY"
                return 2
            fi
            dcp_say "  $dcb_nss (name service module)"
        done
    done <"$DCP_EVID/busybox.libs"
    ln -sf busybox "$dcb_stage/bin/sh"
    DCP_PY=""
    DCP_PY_WHY=""
    if dcp_busybox_serves "$dcb_bb"; then
        dcp_say "image build: $dcb_bb has httpd or nc -l, no python3 staged"
    else
        dcp_say "image build: $dcb_bb has neither httpd nor nc -l (busybox config without HTTPD and NC_SERVER), staging the DUT python3 for the web responder"
        dcp_stage_python "$dcb_stage"
        dcb_prc=$?
        if [ "$dcb_prc" -eq 2 ]; then
            return 2
        fi
        if [ "$dcb_prc" -eq 1 ]; then
            DCP_PY_WHY=$DCP_BUILD_WHY
            DCP_BUILD_WHY=""
            dcp_say "image build: no python3 responder either ($DCP_PY_WHY)"
        fi
    fi
    if ! $dcb_tar -C "$dcb_stage" -cf "$DCP_EVID/rootfs.tar" .; then
        DCP_BUILD_WHY="$dcb_tar failed to create $DCP_EVID/rootfs.tar"
        dcp_say "image build: $DCP_BUILD_WHY"
        return 2
    fi
    DCP_IMG="tk-dcp-busybox:$DCP_RUNID"
    if ! dcp_run 120 docker import "$DCP_EVID/rootfs.tar" "$DCP_IMG"; then
        DCP_BUILD_WHY="docker import failed (rc=$DCP_RC): $(sed -n '1p' "$DCP_OUT")"
        DCP_IMG=""
        return 2
    fi
    DCP_IMG_BUILT=1
    return 0
}

# dcp_daemon_state: print the docker service and socket state when systemd
# manages them (systemctl is-active docker docker.socket).
dcp_daemon_state() {
    if command -v systemctl >/dev/null 2>&1; then
        dcp_say "docker service state: $(run_with_timeout 10 systemctl is-active docker docker.socket 2>&1 | tr '\n' ' ')"
    fi
}

# dcp_daemon_evidence: print the docker unit status and the tail of its
# journal for this boot, when systemd and journalctl are present.
dcp_daemon_evidence() {
    if command -v systemctl >/dev/null 2>&1; then
        run_with_timeout 10 systemctl --no-pager status docker docker.socket 2>&1 | sed -n '1,30p' | while IFS= read -r dde_line; do
            dcp_say "  status | $dde_line"
        done
    fi
    if command -v journalctl >/dev/null 2>&1; then
        run_with_timeout 15 journalctl --no-pager -b -u docker -u docker.socket -n 40 2>&1 | while IFS= read -r dde_line; do
            dcp_say "  journal | $dde_line"
        done
    fi
}

# dcp_daemon_ready: poll 'docker info' until it answers or DCP_DAEMON_WAIT
# seconds (monotonic) are spent, each try bounded by DCP_DAEMON_TRY. Leaves
# the answer in $DCP_OUT and the try count in dcd_n. On expiry prints the
# service state, status and journal tail and returns 1.
dcp_daemon_ready() {
    dcd_n=0
    case "$DCP_DAEMON_WAIT" in ''|*[!0-9]*) DCP_DAEMON_WAIT=120 ;; esac
    case "$DCP_DAEMON_TRY" in ''|*[!0-9]*|0) DCP_DAEMON_TRY=20 ;; esac
    dcd_start=$(get_monotonic_seconds)
    while :; do
        dcd_n=$((dcd_n + 1))
        if dcp_run "$DCP_DAEMON_TRY" docker info --format '{{.ServerVersion}} {{.Driver}}'; then
            [ "$dcd_n" -gt 1 ] && dcp_say "docker daemon answered after $(( $(get_monotonic_seconds) - dcd_start ))s ($dcd_n tries)"
            return 0
        fi
        dcd_el=$(( $(get_monotonic_seconds) - dcd_start ))
        dcp_daemon_state
        if [ "$dcd_el" -ge "$DCP_DAEMON_WAIT" ]; then
            break
        fi
        dcp_say "docker daemon not answering yet (${dcd_el}s of ${DCP_DAEMON_WAIT}s), retrying"
        sleep 2
    done
    dcd_rc=$DCP_RC
    dcd_to=$DCP_TO
    dcp_daemon_evidence
    DCP_RC=$dcd_rc
    DCP_TO=$dcd_to
    return 1
}

# dcp_recover_set <package-set> [image packaging]: install a package set mapped in
# pkg_command_map.conf through the shared provider (lib_pkg_provider.sh) on
# Debian, Ubuntu and CentOS. Yocto and unknown images are image-managed.
# Returns 0 when the set is installed, 2 when recovery does not apply
# (image-managed OS, TESTKIT_IMAGE_ONLY=1, auto_install off, not root, or no
# mapping for this OS), 3 when the install failed and the DUT has no network
# uplink, 1 when the install failed with an uplink. DCP_RECOVER_WHY holds the
# reason for 1, 2 and 3; on an image-managed OS it names the image packaging
# given as the second argument.
dcp_recover_set() {
    DCP_RECOVER_WHY=""
    if [ -z "${TOOLS:-}" ] || [ ! -f "$TOOLS/lib_pkg_provider.sh" ]; then
        DCP_RECOVER_WHY="lib_pkg_provider.sh is not available"
        return 2
    fi
    if ! command -v pkg_ensure_host_distro_package_set_present >/dev/null 2>&1; then
        # shellcheck disable=SC1091
        . "$TOOLS/lib_pkg_provider.sh"
    fi
    drs_os=$(pkg_detect_os_id 2>/dev/null) || drs_os=unknown
    if ! pkg_package_recovery_supported_os "$drs_os"; then
        DCP_RECOVER_WHY="os=$drs_os is image-managed, no package recovery${2:+ ($2)}"
        return 2
    fi
    if ! pkg_can_install; then
        DCP_RECOVER_WHY="package installation is disabled on os=$drs_os (TESTKIT_IMAGE_ONLY=1, auto_install=0 or not root)"
        return 2
    fi
    dcp_say "recovering package-set:$1 on os=$drs_os through the shared package provider"
    pkg_ensure_host_distro_package_set_present "$1"
    drs_rc=$?
    case "$drs_rc" in
        0)
            dcp_say "package-set:$1 installed: $(pkg_lookup_package_set "$1" 2>/dev/null)"
            return 0
            ;;
        2)
            DCP_RECOVER_WHY="no os=$drs_os package-set:$1 mapping in pkg_command_map.conf: the distro repositories do not ship it"
            return 2
            ;;
    esac
    if ! pkg_network_status; then
        DCP_RECOVER_WHY="package-set:$1 ($(pkg_lookup_package_set "$1" 2>/dev/null)) is not installed on os=$drs_os (the image does not ship it) and the DUT has no network uplink (not connected) to install it"
        return 3
    fi
    DCP_RECOVER_WHY="installing package-set:$1 ($(pkg_lookup_package_set "$1" 2>/dev/null)) on os=$drs_os failed with a network uplink (provider output above)"
    return 1
}

# dcp_prepare_recover <recover-rc> <require> <reason>: map a dcp_recover_set
# result that left the docker or compose CLI missing to the dcp_prepare return
# code, with the reason and DCP_RECOVER_WHY in DCP_REASON: 11 for a FAIL
# (REQUIRE_COMPOSE=true, the install failed with an uplink, or a qcom Yocto
# image, which ships both: qcom-base.inc sets the virtualization
# DISTRO_FEATURE and qcom-multimedia-image.bb installs docker-compose and
# packagegroup-container, so a missing one is a packaging regression), 10 for
# a SKIP (recovery does not apply, or no uplink).
dcp_prepare_recover() {
    dpr_rc=$1
    DCP_REASON="$3${DCP_RECOVER_WHY:+; $DCP_RECOVER_WHY}"
    [ "$2" = "true" ] && return 11
    [ "$dpr_rc" -eq 1 ] && return 11
    dpr_os=$(. /etc/os-release 2>/dev/null && printf '%s' "${ID:-}" | tr '[:upper:]' '[:lower:]')
    case "$dpr_os" in
        qcom-distro | poky | openembedded | oe)
            DCP_REASON="$DCP_REASON; os=$dpr_os is a Yocto image that ships docker and compose (qcom-base.inc virtualization, qcom-multimedia-image.bb), so this is a packaging regression"
            return 11
            ;;
    esac
    return 10
}

# dcp_prepare <require true|false> <image> <pull-timeout>
# Check the docker CLI, the daemon, the compose CLI and an image whose busybox
# has wget and sh, and pick the web workload into DCP_WEB: busybox httpd,
# the nc -l responder (srv.sh) or the staged python3 responder (srv.py).
# Returns 0 when ready, 10 for a SKIP (reason in DCP_REASON), 11 for a FAIL
# (REQUIRE_COMPOSE=true, a daemon that does not answer within the readiness
# wait, a broken image, or a staged python3 that does not start in the image).
dcp_prepare() {
    dcn_req="$1"
    DCP_REASON=""
    if ! command -v docker >/dev/null 2>&1; then
        dcp_recover_set docker-engine "packaged by packagegroup-container in qcom-multimedia-image when DISTRO_FEATURES has virtualization"
        dcn_rrc=$?
        if [ "$dcn_rrc" -eq 0 ] && ! command -v docker >/dev/null 2>&1; then
            dcn_rrc=1
            DCP_RECOVER_WHY="package-set:docker-engine installed but no docker CLI in PATH"
        fi
        if [ "$dcn_rrc" -ne 0 ]; then
            dcp_prepare_recover "$dcn_rrc" "$dcn_req" "docker CLI not found on the DUT"
            return $?
        fi
    fi
    dcp_say "docker CLI: $(command -v docker)"
    # The CLI ships with the daemon (packagegroup-container), so a daemon that
    # does not answer within the readiness wait is unusable: FAIL, never SKIP.
    if ! dcp_daemon_ready; then
        DCP_REASON="docker daemon did not answer 'docker info' within ${DCP_DAEMON_WAIT}s (last rc=$DCP_RC timed_out=$DCP_TO, $dcd_n tries)"
        return 11
    fi
    dcp_say "docker daemon: $(tr -d '\r' <"$DCP_OUT" | sed -n '1p')"
    if ! dcp_detect; then
        dcn_why="neither 'docker compose' nor docker-compose answers 'version'"
        dcp_recover_set docker-compose "packaged as docker-compose in qcom-multimedia-image when DISTRO_FEATURES has virtualization"
        dcn_rrc=$?
        if [ "$dcn_rrc" -eq 0 ] && ! dcp_detect; then
            dcn_rrc=1
            DCP_RECOVER_WHY="package-set:docker-compose installed but compose still does not answer 'version'"
        fi
        if [ "$dcn_rrc" -ne 0 ]; then
            dcp_prepare_recover "$dcn_rrc" "$dcn_req" "$dcn_why"
            return $?
        fi
    fi
    dcp_say "compose CLI: mode=$DCP_MODE version='$DCP_VERSION'"
    if [ -n "$2" ]; then
        if dcp_run 30 docker image inspect "$2"; then
            DCP_IMG="$2"
            dcp_say "image $2 present locally"
        elif dcp_run "$3" docker pull "$2"; then
            DCP_IMG="$2"
        else
            dcp_say "image $2 neither local nor pullable (registry unreachable), building a local busybox image"
        fi
    fi
    if [ -z "$DCP_IMG" ]; then
        dcp_build_image
        dcn_rc=$?
        if [ "$dcn_rc" -eq 1 ] && ! dcp_find_busybox >/dev/null; then
            # No DUT busybox to build from: native distros install it.
            dcp_recover_set docker-compose-busybox
            dcn_rrc=$?
            if [ "$dcn_rrc" -eq 0 ]; then
                dcp_build_image
                dcn_rc=$?
            else
                DCP_BUILD_WHY="$DCP_BUILD_WHY; ${DCP_RECOVER_WHY}"
                [ "$dcn_rrc" -eq 1 ] && dcn_rc=2
            fi
        fi
        if [ "$dcn_rc" -eq 1 ]; then
            DCP_REASON="no image source: IMAGE not available and cannot build one: $DCP_BUILD_WHY"
            [ "$dcn_req" = "true" ] && return 11
            return 10
        elif [ "$dcn_rc" -ne 0 ]; then
            DCP_REASON="image build failed: $DCP_BUILD_WHY"
            return 11
        fi
        dcp_say "built local test image $DCP_IMG"
    fi
    if ! dcp_run "$DCP_CMD_TIMEOUT" docker run --rm --label "testkit-dcp=$DCP_RUNID" "$DCP_IMG" busybox --list; then
        DCP_REASON="image $DCP_IMG cannot run 'busybox --list' (docker run rc=$DCP_RC): $(sed -n '1p' "$DCP_OUT")"
        return 11
    fi
    tr -d '\r' <"$DCP_OUT" >"$DCP_EVID/busybox.applets"
    dcp_say "busybox applets in $DCP_IMG: $(wc -l <"$DCP_EVID/busybox.applets" | tr -d ' ') total"
    for dcn_app in wget sh; do
        if ! grep -qx "$dcn_app" "$DCP_EVID/busybox.applets"; then
            DCP_REASON="image $DCP_IMG busybox has no $dcn_app applet (the client service needs it); pass --image with a busybox that has wget"
            return 10
        fi
    done
    # The web service is busybox httpd when the applet exists, else a small
    # nc based responder (srv.sh) when nc listens, else the python3 responder
    # (srv.py) of a locally built image. All serve files of /www (HTTP/1.0).
    DCP_WEB=""
    dcn_nc=""
    if grep -qx httpd "$DCP_EVID/busybox.applets"; then
        DCP_WEB=httpd
    else
        dcn_miss=""
        for dcn_app in nc mkfifo cat wc; do
            grep -qx "$dcn_app" "$DCP_EVID/busybox.applets" || dcn_miss="$dcn_miss $dcn_app"
        done
        if [ -n "$dcn_miss" ]; then
            dcn_nc="lacks${dcn_miss} for the nc responder"
        else
            dcp_run "$DCP_CMD_TIMEOUT" docker run --rm --label "testkit-dcp=$DCP_RUNID" "$DCP_IMG" busybox nc --help
            if grep -q -e '-l' "$DCP_OUT"; then
                DCP_WEB=nc
            else
                dcn_nc="has an nc without listen mode (-l, no NC_SERVER)"
            fi
        fi
    fi
    if [ -z "$DCP_WEB" ] && [ -n "${DCP_PY:-}" ]; then
        if ! dcp_run "$DCP_CMD_TIMEOUT" docker run --rm --label "testkit-dcp=$DCP_RUNID" "$DCP_IMG" "$DCP_PY" -I -S -B -c 'import os, socket, sys; print("python-ok", sys.version.split()[0])'; then
            DCP_REASON="python3 responder staged in $DCP_IMG does not start (docker run rc=$DCP_RC): $(sed -n '1p' "$DCP_OUT")"
            return 11
        fi
        if ! grep -q '^python-ok ' "$DCP_OUT"; then
            DCP_REASON="python3 responder staged in $DCP_IMG printed no version line: $(sed -n '1p' "$DCP_OUT")"
            return 11
        fi
        DCP_WEB=python
    fi
    if [ -z "$DCP_WEB" ]; then
        if [ "$DCP_IMG_BUILT" -eq 1 ]; then
            DCP_REASON="no web server workload: the DUT busybox has no httpd applet and $dcn_nc, and no python3 responder could be staged (${DCP_PY_WHY:-python3 not staged}); pass --image with a busybox that has httpd or nc -l"
        else
            DCP_REASON="image $DCP_IMG has no web server workload: its busybox has no httpd applet and $dcn_nc; pass --image with a busybox that has httpd or nc -l, or leave --image empty to build one from the DUT"
        fi
        return 10
    fi
    dcp_say "web service mode: $DCP_WEB"
    return 0
}

# dcp_boot <require> <image> <pull-timeout>: dcp_prepare, finishing the suite
# with SKIP or FAIL when the prerequisites are not met.
dcp_boot() {
    dcp_prepare "$@"
    dcb_prc=$?
    case "$dcb_prc" in
        0) return 0 ;;
        10) test_result_finish SKIP "$DCP_REASON" ;;
        *) test_result_finish FAIL "$DCP_REASON" ;;
    esac
}

# dcp_project_new <suffix>: unique project name into DCP_PROJ and its working
# directory into DCP_DIR, recorded for cleanup.
dcp_project_new() {
    DCP_SEQ=$((DCP_SEQ + 1))
    DCP_PROJ="tkdcp${DCP_RUNID}${1}${DCP_SEQ}"
    DCP_DIR="$DCP_EVID/$DCP_PROJ"
    mkdir -p "$DCP_DIR" || return 1
    printf '%s %s\n' "$DCP_PROJ" "$DCP_DIR" >>"$DCP_EVID/projects.list"
}

# dcp_write_srv_py <dir>: write the python3 responder (srv.py) used when the
# image busybox has neither httpd nor nc -l. Same contract as srv.sh: one
# request per connection, the request path names a file directly under /www
# (empty, '..' or with a '/': token), the answer carries Content-Length.
dcp_write_srv_py() {
    cat >"$1/srv.py" <<'SRVEOF'
import os
import select
import socket
import sys

port = int(sys.argv[1])
# Dual stack like busybox httpd and nc -l; IPv4 only without IPv6 support.
try:
    srv = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    srv.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    addr = ("::", port)
except OSError:
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    addr = ("0.0.0.0", port)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(addr)
srv.listen(64)
sys.stdout.write("srv.py listening on [%s]:%d\n" % addr[:2])
sys.stdout.flush()
errors = 0
while True:
    try:
        conn, _ = srv.accept()
        errors = 0
    except OSError as exc:
        errors += 1
        sys.stdout.write("srv.py accept error %d: %s\n" % (errors, exc))
        sys.stdout.flush()
        if errors >= 50:
            sys.exit("srv.py: accept keeps failing, exiting")
        select.select([], [], [], 0.2)
        continue
    try:
        conn.settimeout(5)
        req = b""
        while b"\r\n\r\n" not in req and b"\n\n" not in req and len(req) < 8192:
            chunk = conn.recv(1024)
            if not chunk:
                break
            req += chunk
        parts = req.split(b"\n", 1)[0].split()
        name = parts[1].decode("ascii", "replace").lstrip("/") if len(parts) > 1 else ""
        if not name or ".." in name or "/" in name:
            name = "token"
        path = os.path.join("/www", name)
        if os.path.isfile(path):
            with open(path, "rb") as fh:
                body = fh.read()
            conn.sendall(b"HTTP/1.0 200 OK\r\nContent-Length: %d\r\n\r\n" % len(body) + body)
        else:
            conn.sendall(b"HTTP/1.0 404 Not Found\r\nContent-Length: 0\r\n\r\n")
        # Half-close and drain briefly, so unread request bytes cannot turn
        # the close into a reset that discards the answer at the client.
        conn.shutdown(socket.SHUT_WR)
        conn.settimeout(1)
        try:
            while conn.recv(1024):
                pass
        except socket.timeout:
            pass
    except OSError as exc:
        sys.stdout.write("srv.py request error: %s\n" % exc)
        sys.stdout.flush()
    finally:
        conn.close()
SRVEOF
    chmod 644 "$1/srv.py"
}

# dcp_write_srv <dir>: write the nc responder used when busybox has no httpd.
# One request per connection: the first line names the file under /www, the
# answer carries Content-Length so the client wget finishes without waiting
# for the connection to close.
dcp_write_srv() {
    cat >"$1/srv.sh" <<'SRVEOF'
b=busybox
port=$1
$b rm -f /tmp/f
$b mkfifo /tmp/f
exec 3<>/tmp/f
while :; do
    $b nc -l -p "$port" <&3 | {
        read -r m p v
        f=${p#/}
        case $f in
            '' | *..* | /*) f=token ;;
        esac
        if [ -f "/www/$f" ]; then
            n=$($b wc -c <"/www/$f")
            { printf 'HTTP/1.0 200 OK\r\nContent-Length: %s\r\n\r\n' "$n"; $b cat "/www/$f"; } >&3
        else
            printf 'HTTP/1.0 404 Not Found\r\nContent-Length: 0\r\n\r\n' >&3
        fi
        $b cat >/dev/null
    }
done
SRVEOF
    chmod 644 "$1/srv.sh"
}

# dcp_write_compose <dir> <token> [alias]
# Write the two-service project: web serves /www/token from the named volume
# wwwdata (the token is written only while the volume has none), client
# idles. [alias] adds a network alias to web.
dcp_write_compose() {
    dcp_write_srv "$1"
    if [ "${DCP_WEB:-httpd}" = "python" ]; then
        dcp_write_srv_py "$1"
    fi
    {
        printf 'services:\n'
        printf '  web:\n'
        printf '    image: %s\n' "$DCP_IMG"
        printf '    init: true\n'
        printf '    stop_grace_period: 5s\n'
        printf '    labels:\n'
        printf '      - "testkit-dcp=%s"\n' "$DCP_RUNID"
        if [ "${DCP_WEB:-httpd}" = "nc" ]; then
            printf '    command: ["busybox","sh","-c","[ -f /www/token ] || echo %s > /www/token; exec busybox sh /srv.sh %s"]\n' "$2" "$DCP_PORT"
            printf '    volumes:\n'
            printf '      - wwwdata:/www\n'
            printf '      - ./srv.sh:/srv.sh:ro\n'
        elif [ "${DCP_WEB:-httpd}" = "python" ]; then
            printf '    command: ["busybox","sh","-c","[ -f /www/token ] || echo %s > /www/token; exec %s -I -S -B /srv.py %s"]\n' "$2" "$DCP_PY" "$DCP_PORT"
            printf '    volumes:\n'
            printf '      - wwwdata:/www\n'
            printf '      - ./srv.py:/srv.py:ro\n'
        else
            printf '    command: ["busybox","sh","-c","[ -f /www/token ] || echo %s > /www/token; exec busybox httpd -f -p %s -h /www"]\n' "$2" "$DCP_PORT"
            printf '    volumes:\n'
            printf '      - wwwdata:/www\n'
        fi
        if [ -n "${3:-}" ]; then
            printf '    networks:\n'
            printf '      default:\n'
            printf '        aliases:\n'
            printf '          - %s\n' "$3"
        fi
        printf '  client:\n'
        printf '    image: %s\n' "$DCP_IMG"
        printf '    init: true\n'
        printf '    stop_grace_period: 5s\n'
        printf '    labels:\n'
        printf '      - "testkit-dcp=%s"\n' "$DCP_RUNID"
        printf '    command: ["busybox","sh","-c","while :; do sleep 1; done"]\n'
        printf '    depends_on:\n'
        printf '      - web\n'
        printf 'volumes:\n'
        printf '  wwwdata: {}\n'
    } >"$1/docker-compose.yml"
}

# dcp_show_compose <dir>: print the compose file on the console.
dcp_show_compose() {
    dcp_say "compose file $1/docker-compose.yml:"
    sed 's/^/  | /' "$1/docker-compose.yml" | while IFS= read -r dcs_line; do
        dcp_say "$dcs_line"
    done
}

# dcp_cid <project> <service>: first container id (running or not) of the
# service into DCP_CID, empty when none; looked up by the compose labels.
dcp_cid() {
    DCP_CID=""
    dcp_quiet 30 docker ps -aq --filter "label=com.docker.compose.project=$1" --filter "label=com.docker.compose.service=$2" || return 1
    DCP_CID=$(tr -d '\r' <"$DCP_OUT" | sed -n '1p')
    return 0
}

# dcp_inspect <id> <go-template>: value into DCP_VAL.
dcp_inspect() {
    DCP_VAL=""
    dcp_quiet 30 docker inspect -f "$2" "$1" || return 1
    DCP_VAL=$(tr -d '\r' <"$DCP_OUT" | sed -n '1p')
    return 0
}

# dcp_svc_status <project> <service>: docker ps Status column into DCP_VAL,
# empty when the service has no container.
dcp_svc_status() {
    DCP_VAL=""
    dcp_quiet 30 docker ps -a --no-trunc --filter "label=com.docker.compose.project=$1" --filter "label=com.docker.compose.service=$2" --format '{{.Status}}' || return 1
    DCP_VAL=$(tr -d '\r' <"$DCP_OUT" | sed -n '1p')
    return 0
}

# dcp_wait_running <project> <service> <seconds>: poll until docker ps shows
# the service container Up. DCP_VAL keeps the last status for the caller.
dcp_wait_running() {
    dcw_end=$(($(get_monotonic_seconds) + $3))
    while :; do
        dcp_svc_status "$1" "$2"
        case "$DCP_VAL" in
            Up*) return 0 ;;
        esac
        [ "$(get_monotonic_seconds)" -lt "$dcw_end" ] || break
        sleep 1
    done
    dcp_say "service $2 of $1 not Up within ${3}s, last docker ps status '$DCP_VAL'"
    return 1
}

# dcp_wait_status <project> <service> <State.Status> <seconds>: poll the
# inspect state of the service container.
dcp_wait_status() {
    dcz_end=$(($(get_monotonic_seconds) + $4))
    while :; do
        dcp_cid "$1" "$2"
        if [ -n "$DCP_CID" ] && dcp_inspect "$DCP_CID" '{{.State.Status}}' && [ "$DCP_VAL" = "$3" ]; then
            return 0
        fi
        [ "$(get_monotonic_seconds)" -lt "$dcz_end" ] || break
        sleep 1
    done
    dcp_say "service $2 of $1 did not reach state '$3' within ${4}s, last '$DCP_VAL'"
    return 1
}

# dcp_ps_lists <project> <dir> <service>: 0 when 'compose ps' lists the service
# container as Up or running.
dcp_ps_lists() {
    dcp_quiet 60 dcp_cx "$1" "$2" ps || return 1
    tr -d '\r' <"$DCP_OUT" | grep -E "${1}[-_]${3}[-_][0-9]+" | grep -Eqi 'Up|running'
}

# dcp_fetch <project> <dir> <host> <seconds> <expected> [path]
# From the client container wget http://<host>:PORT/<path> (default token),
# polling until a line equals <expected>. The last output stays in DCP_OUT.
dcp_fetch() {
    dcf_path="${6:-token}"
    dcf_end=$(($(get_monotonic_seconds) + $4))
    DCP_FETCH_TRIES=0
    while :; do
        DCP_FETCH_TRIES=$((DCP_FETCH_TRIES + 1))
        if dcp_quiet 30 dcp_cx "$1" "$2" exec -T client busybox wget -q -T 3 -O - "http://$3:$DCP_PORT/$dcf_path" &&
           tr -d '\r' <"$DCP_OUT" | grep -Fxq -- "$5"; then
            return 0
        fi
        [ "$(get_monotonic_seconds)" -lt "$dcf_end" ] || break
        sleep 1
    done
    dcp_say "fetch http://$3:$DCP_PORT/$dcf_path from the client of $1 did not return '$5' within ${4}s ($DCP_FETCH_TRIES tries, last rc=$DCP_RC); last output:"
    tr -d '\r' <"$DCP_OUT" | sed -n '1,5p' | while IFS= read -r dcf_line; do
        dcp_say "  | $dcf_line"
    done
    return 1
}

# dcp_counts <project>: containers, networks and volumes carrying the compose
# project label into DCP_NC, DCP_NN and DCP_NV. Returns 1 when docker fails.
dcp_counts() {
    # -1 = not counted: a failed listing must never leave an older count
    # (or the initial 0) for the caller to compare.
    DCP_NC=-1
    DCP_NN=-1
    DCP_NV=-1
    dcc_f="com.docker.compose.project=$1"
    for dcc_k in "ps -aq" "network ls -q" "volume ls -q"; do
        # shellcheck disable=SC2086  # $dcc_k is the docker subcommand words
        if ! dcp_quiet 30 docker $dcc_k --filter "label=$dcc_f"; then
            dcp_say "count of project $1 not available: docker $dcc_k rc=$DCP_RC timed_out=$DCP_TO, counts left at -1 (not counted)"
            DCP_NC=-1
            DCP_NN=-1
            DCP_NV=-1
            return 1
        fi
        dcc_n=$(tr -d '\r' <"$DCP_OUT" | grep -c .) || dcc_n=0
        case "$dcc_k" in
            ps*) DCP_NC=$dcc_n ;;
            network*) DCP_NN=$dcc_n ;;
            *) DCP_NV=$dcc_n ;;
        esac
    done
    return 0
}

# dcp_daemon_pid: set DCP_DPID to the oldest dockerd process (pidof, or a
# /proc/*/comm scan where pidof is missing) and DCP_DPID_HOW to the method;
# empty when none runs.
dcp_daemon_pid() {
    DCP_DPID=""
    DCP_DPID_HOW=""
    if command -v pidof >/dev/null 2>&1; then
        DCP_DPID=$(pidof dockerd 2>/dev/null | tr ' ' '\n' | sort -n | sed -n '1p')
        DCP_DPID_HOW=pidof
    fi
    if [ -z "$DCP_DPID" ]; then
        for dcdp_c in /proc/[0-9]*/comm; do
            if [ "$(cat "$dcdp_c" 2>/dev/null)" = dockerd ]; then
                dcdp_p=${dcdp_c%/comm}
                dcdp_p=${dcdp_p#/proc/}
                if [ -z "$DCP_DPID" ] || [ "$dcdp_p" -lt "$DCP_DPID" ]; then
                    DCP_DPID=$dcdp_p
                fi
            fi
        done
        [ -n "$DCP_DPID" ] && DCP_DPID_HOW=/proc/comm
    fi
}

# dcp_proc_counts <pid>: set DCP_PFD and DCP_PTH to the open descriptors and
# threads of <pid> (0 when it is gone or empty) and DCP_MEMAVAIL to
# MemAvailable in kB.
dcp_proc_counts() {
    DCP_PFD=0
    DCP_PTH=0
    if [ -n "$1" ] && [ -d "/proc/$1/fd" ]; then
        for dcpc_e in "/proc/$1"/fd/*; do
            [ -e "$dcpc_e" ] && DCP_PFD=$((DCP_PFD + 1))
        done
        for dcpc_e in "/proc/$1"/task/*; do
            [ -e "$dcpc_e" ] && DCP_PTH=$((DCP_PTH + 1))
        done
    fi
    DCP_MEMAVAIL=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null)
    DCP_MEMAVAIL=${DCP_MEMAVAIL:-0}
}

# dcp_count_trend <min-samples> <slack> <name> <baseline> [sample...]
# Judge a counter series for a steady leak: it rises against the previous
# sample on at least 75 percent of the samples and its net growth over the
# baseline exceeds <slack>. Prints the basis. Returns 0 (no leak), 1 (leak,
# DCP_TREND names it) or 2 (fewer than <min-samples> samples, not judged).
dcp_count_trend() {
    dcct_min=$1
    dcct_slack=$2
    dcct_name=$3
    dcct_base=$4
    shift 4
    dcct_prev=$dcct_base
    dcct_cnt=0
    dcct_up=0
    for dcct_v in "$@"; do
        dcct_cnt=$((dcct_cnt + 1))
        [ "$dcct_v" -gt "$dcct_prev" ] && dcct_up=$((dcct_up + 1))
        dcct_prev=$dcct_v
    done
    dcct_net=$((dcct_prev - dcct_base))
    dcp_say "$dcct_name: baseline $dcct_base, samples '$*', rises $dcct_up of $dcct_cnt, net growth $dcct_net (slack $dcct_slack, rule: rises >= 75 percent and net > slack)"
    if [ "$dcct_cnt" -lt "$dcct_min" ]; then
        DCP_TREND="$dcct_name: $dcct_cnt post-warm-up sample(s), at least $dcct_min needed"
        return 2
    fi
    if [ $((dcct_up * 4)) -ge $((dcct_cnt * 3)) ] && [ "$dcct_net" -gt "$dcct_slack" ]; then
        DCP_TREND="$dcct_name rose on $dcct_up of $dcct_cnt iterations after warm-up: $dcct_base -> $dcct_prev (samples: $*)"
        return 1
    fi
    DCP_TREND=""
    return 0
}

# dcp_veth_count: host veth interfaces (one per attached container).
dcp_veth_count() {
    DCP_VETH=0
    for dcv_if in /sys/class/net/veth*; do
        [ -e "$dcv_if" ] && DCP_VETH=$((DCP_VETH + 1))
    done
}

# dcp_up <project> <dir> <timeout>: compose up -d.
dcp_up() {
    dcp_run "$3" dcp_cx "$1" "$2" up -d
}

# dcp_down <project> <dir> [timeout]: compose down -v --remove-orphans.
dcp_down() {
    dcp_run "${3:-120}" dcp_cx "$1" "$2" down -v --remove-orphans
}

# dcp_evidence <project> <dir>: console evidence for a FAIL, compose ps -a,
# the service logs and the docker view of the project.
dcp_evidence() {
    dcp_say "evidence for project $1:"
    dcp_run 60 dcp_cx "$1" "$2" ps -a || true
    dcp_run 60 dcp_cx "$1" "$2" logs --tail 10 || true
    dcp_run 30 docker ps -a --filter "label=com.docker.compose.project=$1" --format '{{.Names}} {{.Status}}' || true
}

# dcp_fatal <project> <dir> <message>: record FAIL with evidence and finish.
dcp_fatal() {
    test_result_record FAIL "$3"
    dcp_evidence "$1" "$2"
    # an early FAIL still shows the kernel log window of the run so far
    if [ -n "${DCP_KMARK:-}" ]; then
        dcp_kernel_verdict "${OUT_DIR:-$DCP_EVID}"
    fi
    test_result_finish FAIL
}

# dcp_cleanup_project <project> <dir>: compose down -v, then remove by label
# whatever down left. Already-gone resources count as clean.
dcp_cleanup_project() {
    dck_f="com.docker.compose.project=$1"
    if [ -f "$2/docker-compose.yml" ]; then
        dcp_quiet 120 dcp_cx "$1" "$2" down -v --remove-orphans || dcp_say "cleanup: compose down of $1 rc=$DCP_RC"
    fi
    if dcp_quiet 30 docker ps -aq --filter "label=$dck_f"; then
        tr -d '\r' <"$DCP_OUT" >"$DCP_EVID/cleanup.list"
        while IFS= read -r dck_id || [ -n "$dck_id" ]; do
            [ -n "$dck_id" ] || continue
            dcp_quiet 60 docker rm -f "$dck_id" || dcp_say "cleanup: rm -f $dck_id rc=$DCP_RC"
        done <"$DCP_EVID/cleanup.list"
    fi
    if dcp_quiet 30 docker network ls -q --filter "label=$dck_f"; then
        tr -d '\r' <"$DCP_OUT" >"$DCP_EVID/cleanup.list"
        while IFS= read -r dck_id || [ -n "$dck_id" ]; do
            [ -n "$dck_id" ] || continue
            dcp_quiet 30 docker network rm "$dck_id" || dcp_say "cleanup: network rm $dck_id rc=$DCP_RC"
        done <"$DCP_EVID/cleanup.list"
    fi
    if dcp_quiet 30 docker volume ls -q --filter "label=$dck_f"; then
        tr -d '\r' <"$DCP_OUT" >"$DCP_EVID/cleanup.list"
        while IFS= read -r dck_id || [ -n "$dck_id" ]; do
            [ -n "$dck_id" ] || continue
            dcp_quiet 30 docker volume rm -f "$dck_id" || dcp_say "cleanup: volume rm $dck_id rc=$DCP_RC"
        done <"$DCP_EVID/cleanup.list"
    fi
}

# dcp_cleanup: remove every project of this run and the image it built. A
# signal may have interrupted a bounded call: stop that docker client first
# (dcp_exec makes it the bounded child itself), or every cleanup call below
# would return 125 and leak the projects.
dcp_cleanup() {
    [ -n "$DCP_OUT" ] || return 0
    command -v docker >/dev/null 2>&1 || return 0
    bounded_timeout_cancel || dcp_say "cleanup: the interrupted docker call survived TERM/KILL"
    [ -n "$DCP_MODE" ] || return 0
    if [ -f "$DCP_EVID/projects.list" ]; then
        while read -r dcl_p dcl_d; do
            [ -n "$dcl_p" ] || continue
            dcp_cleanup_project "$dcl_p" "$dcl_d"
        done <"$DCP_EVID/projects.list"
    fi
    if dcp_quiet 30 docker ps -aq --filter "label=testkit-dcp=$DCP_RUNID"; then
        tr -d '\r' <"$DCP_OUT" >"$DCP_EVID/cleanup.list"
        while IFS= read -r dcl_id || [ -n "$dcl_id" ]; do
            [ -n "$dcl_id" ] || continue
            dcp_quiet 60 docker rm -f "$dcl_id" || dcp_say "cleanup: rm -f $dcl_id rc=$DCP_RC"
        done <"$DCP_EVID/cleanup.list"
    fi
    if [ "$DCP_IMG_BUILT" -eq 1 ] && [ -n "$DCP_IMG" ]; then
        dcp_quiet 60 docker rmi -f "$DCP_IMG" || dcp_say "cleanup: rmi $DCP_IMG rc=$DCP_RC"
        DCP_IMG_BUILT=0
    fi
    return 0
}

# dcp_kernel_begin / dcp_kernel_end <evidence-dir>: kernel log window with
# attributed fault blocks. dcp_kernel_end returns 0 when no container-related
# fault block was found, 1 when one was and 2 when the log is unreadable.
dcp_kernel_begin() {
    DCP_KMARK=$(kernel_log_mark 2>/dev/null || printf '0\n')
}

dcp_kernel_end() {
    dck_log="$1/kernel-window.log"
    DCP_KFAULT_FIRST=""
    DCP_KFAULT_BLOCKS=0
    if ! kernel_log_since "$DCP_KMARK" "$dck_log" 2>/dev/null; then
        log_warn "[KERNEL-SCAN] kernel log unreadable (mark='$DCP_KMARK' window=${KERNEL_LOG_SINCE_STATUS:-unavailable}), container faults cannot be ruled out"
        return 2
    fi
    dck_lines=$(wc -l <"$dck_log" 2>/dev/null | tr -d '[:space:]')
    log_info "[KERNEL-SCAN] source=dmesg window=after mark '$DCP_KMARK' status=${KERNEL_LOG_SINCE_STATUS:-unknown} lines=${dck_lines:-0} counted: fault blocks (${KERNEL_FAULT_HEADER_ERE:-oops/BUG/WARNING headers}) attributed to modules /$DCP_FAULT_MODULES/ or raised by tasks /$DCP_FAULT_TASKS/; other: remaining fault blocks, printed, not counted; benign: lines outside any fault block"
    kernel_fault_report "$dck_log" "$DCP_FAULT_MODULES" "$1" "the docker compose project lifecycle" "" "$DCP_FAULT_TASKS"
    dck_rc=$?
    dck_hdr=${KERNEL_FAULT_HEADER_ERE:-'Oops|BUG:|WARNING:|Unable to handle|Internal error|general protection'}
    DCP_KFAULT_BLOCKS=$(grep -c -E "$dck_hdr" "$1/kernel-faults.log" 2>/dev/null) || DCP_KFAULT_BLOCKS=0
    DCP_KFAULT_FIRST=$(grep -m 1 -E "$dck_hdr" "$1/kernel-faults.log" 2>/dev/null)
    dck_other=$(grep -c -E "$dck_hdr" "$1/kernel-other-faults.log" 2>/dev/null) || dck_other=0
    dck_fl=$(wc -l <"$1/kernel-faults.log" 2>/dev/null | tr -d '[:space:]')
    dck_ol=$(wc -l <"$1/kernel-other-faults.log" 2>/dev/null | tr -d '[:space:]')
    log_info "[KERNEL-SCAN] summary: collected=${dck_lines:-0} counted_blocks=$DCP_KFAULT_BLOCKS (${dck_fl:-0} lines) other_blocks=$dck_other (${dck_ol:-0} lines) benign=$(( ${dck_lines:-0} - ${dck_fl:-0} - ${dck_ol:-0} ))${DCP_KFAULT_FIRST:+ first counted: $DCP_KFAULT_FIRST}"
    if [ "$dck_rc" -eq 0 ]; then
        return 1
    fi
    if [ "$dck_rc" -eq 2 ]; then
        return 2
    fi
    return 0
}

# dcp_kernel_verdict <evidence-dir>: record the kernel window result.
dcp_kernel_verdict() {
    dcp_kernel_end "$1"
    dcv_rc=$?
    case "$dcv_rc" in
        0) test_result_record PASS "no kernel fault attributed to overlayfs, veth, netfilter, cgroup or the docker tasks during the run" ;;
        1) test_result_record FAIL "$DCP_KFAULT_BLOCKS kernel fault block(s) attributed to the container path during the run, first: ${DCP_KFAULT_FIRST:-see KERNEL-FAULT lines above}" ;;
        *) log_info "kernel fault check not possible, see the warning above" ;;
    esac
}

# dcp_cycle <project> <dir> <token> <up-timeout> <with-restart 0|1>
# One full user cycle: up -d, both services Up, token fetched by service
# name, optional restart with token fetched again, down -v with nothing left
# behind. Sets DCP_STEP_FAIL to the failing step and returns 1 on it. Sets
# DCP_T_UP_MS (up -d until first good fetch), DCP_T_RESTART_MS (restart until
# good fetch, 0 without restart) and DCP_T_DOWN_MS.
dcp_cycle() {
    DCP_STEP_FAIL=""
    DCP_T_UP_MS=0
    DCP_T_RESTART_MS=0
    DCP_T_DOWN_MS=0
    dcy_t0=$(get_monotonic_ms)
    dcp_up "$1" "$2" "$4" || { DCP_STEP_FAIL="up -d rc=$DCP_RC timed_out=$DCP_TO"; return 1; }
    for dcy_s in web client; do
        dcp_wait_running "$1" "$dcy_s" 30 || { DCP_STEP_FAIL="service $dcy_s not Up, docker ps '$DCP_VAL'"; return 1; }
    done
    if ! dcp_ps_lists "$1" "$2" web || ! dcp_ps_lists "$1" "$2" client; then
        DCP_STEP_FAIL="compose ps does not list both services as Up"
        return 1
    fi
    dcp_fetch "$1" "$2" web 30 "$3" || { DCP_STEP_FAIL="client did not fetch token $3 from web"; return 1; }
    DCP_T_UP_MS=$(($(get_monotonic_ms) - dcy_t0))
    # Optional caller check while the project is up (isolation checks).
    DCP_HOOK_MSG=""
    if [ -n "${DCP_HOOK:-}" ] && ! "$DCP_HOOK" "$1" "$2" "$3"; then
        DCP_STEP_FAIL="hook $DCP_HOOK failed: $DCP_HOOK_MSG"
        return 1
    fi
    if [ "${5:-0}" -eq 1 ]; then
        dcy_t1=$(get_monotonic_ms)
        dcp_run "$4" dcp_cx "$1" "$2" restart || { DCP_STEP_FAIL="restart rc=$DCP_RC timed_out=$DCP_TO"; return 1; }
        dcp_wait_running "$1" web 30 || { DCP_STEP_FAIL="web not Up after restart, docker ps '$DCP_VAL'"; return 1; }
        dcp_fetch "$1" "$2" web 30 "$3" || { DCP_STEP_FAIL="token $3 not served after restart"; return 1; }
        DCP_T_RESTART_MS=$(($(get_monotonic_ms) - dcy_t1))
    fi
    dcy_t2=$(get_monotonic_ms)
    dcp_down "$1" "$2" || { DCP_STEP_FAIL="down -v rc=$DCP_RC timed_out=$DCP_TO"; return 1; }
    DCP_T_DOWN_MS=$(($(get_monotonic_ms) - dcy_t2))
    dcp_counts "$1" || { DCP_STEP_FAIL="docker could not list the project resources"; return 1; }
    if [ "$DCP_NC" -ne 0 ] || [ "$DCP_NN" -ne 0 ] || [ "$DCP_NV" -ne 0 ]; then
        DCP_STEP_FAIL="after down -v the project still has $DCP_NC container(s), $DCP_NN network(s), $DCP_NV volume(s)"
        return 1
    fi
    return 0
}
