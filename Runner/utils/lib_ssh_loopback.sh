#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Shared helpers of the SSH_Server_Loopback_* suites. Source after
# functestlib.sh. The suites log in to the device's own sshd over loopback
# and over its first global IPv4 address with an ephemeral key. Everything
# the library creates (key, authorized_keys line, temporary user, files) is
# removed by sshlb_cleanup, which suites install as TEST_RESULT_CLEANUP.
#
# Variables read: SSH_PORT (empty = sshd -T port, else 22), SSHLB_TIMEOUT,
# REQUIRE_SSHD (0|1), SSHLB_SEARCH_DIRS (directories searched for binaries
# that are not in PATH).
# Variables set: SSHD_BIN SSH_BIN SCP_BIN SFTP_BIN KEYGEN_BIN SSHLB_USER
# SSHLB_KEY SSHLB_TMP SSHLB_RTMP SSHLB_PORT SSHLB_COMMENT SSHLB_GLOBAL_IP
# SSHLB_GLOBAL_IF SSHLB_GLOBAL_DEV SSHLB_CAP SSHLB_CAP_SRC.

SSHLB_SEARCH_DIRS="${SSHLB_SEARCH_DIRS:-/usr/sbin /sbin /usr/bin /bin /usr/local/sbin /usr/local/bin}"
SSHLB_TIMEOUT="${SSHLB_TIMEOUT:-30}"
SSHLB_CLEANED=0
SSHLB_WORK=""
SSHLB_TMP=""
SSHLB_RTMP=""
SSHLB_KMARK=""
SSHLB_AK_KEPT=""
SSHLB_AK_FAILED=""
SSHLB_KEEP_WORK=0
SSHLB_USER=""
SSHLB_USER_CREATED=0
SSHLB_AK_FILE=""
SSHLB_AK_CREATED=0
SSHLB_AK_BACKUP=""
SSHLB_SSHDIR=""
SSHLB_SSHDIR_CREATED=0
SSHLB_COMMENT=""
SSHLB_KEY=""
SSHLB_PORT=""
SSHLB_GLOBAL_IP=""
SSHLB_GLOBAL_IF=""
SSHLB_GLOBAL_DEV=""
SSHLB_SSHD_T=""
SSHLB_SCP_OPTS=""

# sshlb_bad_option <message>: publish FAIL for a command line error.
sshlb_bad_option() {
    if command -v usage >/dev/null 2>&1; then
        usage >&2
    fi
    test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
    test_result_finish FAIL "$1"
}

# sshlb_uint <value>: 0 when value is 0 or a decimal integer without a
# leading zero. Shell arithmetic reads 08 or 09 as a bad octal number and
# aborts the script, so such values are rejected before they reach $(( )).
sshlb_uint() {
    case "$1" in
        0) return 0 ;;
        ''|*[!0-9]*|0*) return 1 ;;
    esac
    [ "${#1}" -le 9 ]
}

# sshlb_pos_int <value>: 0 when value is a positive sshlb_uint.
sshlb_pos_int() {
    sshlb_uint "$1" && [ "$1" != 0 ]
}

# sshlb_bool <value>: print 1 for true/1/yes, else 0.
sshlb_bool() {
    case "$1" in
        true|TRUE|1|yes|YES) echo 1 ;;
        *) echo 0 ;;
    esac
}

# sshlb_show <label> <file> [max-lines]: print the first lines of a file on
# the console through log_file_with_label_escaped, so remote output cannot
# emit LAVA signal markers; an empty or missing file is named as such.
sshlb_show() {
    if [ ! -s "$2" ]; then
        log_info "$1: <empty>"
        return 0
    fi
    log_file_with_label_escaped "$1" "$2" "${3:-15}"
}

# sshlb_find_bin <name>: print the path of an executable, PATH first.
sshlb_find_bin() {
    if command -v "$1" 2>/dev/null; then
        return 0
    fi
    for sfb_dir in $SSHLB_SEARCH_DIRS; do
        if [ -x "$sfb_dir/$1" ]; then
            echo "$sfb_dir/$1"
            return 0
        fi
    done
    return 1
}

# sshlb_cfg <keyword>: first value of an `sshd -T` keyword (lower case).
sshlb_cfg() {
    [ -s "$SSHLB_SSHD_T" ] || return 1
    awk -v k="$1" 'tolower($1)==k { print $2; exit }' "$SSHLB_SSHD_T"
}

# sshlb_tmp_init: create the work directories under the invocation CWD:
# SSHLB_TMP (private, 0700) and SSHLB_RTMP (the remote side's directory,
# 0700, handed to the temporary user when one is created), and mark the
# kernel log so the fault gate reads exactly the lines of this run.
sshlb_tmp_init() {
    [ -z "$SSHLB_TMP" ] || return 0
    sti_base=$(pwd -P 2>/dev/null) || sti_base=""
    # The work paths are passed inside remote ssh commands, sftp batch lines
    # and scp remote paths, which the remote side parses again.
    case "$sti_base" in
        *[!A-Za-z0-9._/+-]*)
            test_result_finish FAIL "the current directory '$sti_base' contains characters the remote ssh/scp/sftp commands cannot carry; run the suite from a directory whose path has only letters, digits and . _ / + -"
            ;;
    esac
    SSHLB_WORK=""
    if [ -n "$sti_base" ]; then
        SSHLB_WORK=$(mktemp -d "$sti_base/sshlb_work.XXXXXX" 2>/dev/null) || SSHLB_WORK=""
    fi
    if [ -z "$SSHLB_WORK" ] || ! mkdir -m 700 "$SSHLB_WORK/private" "$SSHLB_WORK/remote" 2>/dev/null; then
        test_result_finish FAIL "cannot create the work directory under the current directory '${sti_base:-?}': run the suite from a writable directory"
    fi
    chmod 711 "$SSHLB_WORK"
    SSHLB_TMP="$SSHLB_WORK/private"
    SSHLB_RTMP="$SSHLB_WORK/remote"
    log_info "work directory: $SSHLB_WORK (removed on exit)"
    SSHLB_KMARK=$(kernel_log_mark 2>/dev/null) || SSHLB_KMARK=""
    if [ -n "$SSHLB_KMARK" ]; then
        log_info "kernel log window starts at mark: $SSHLB_KMARK"
    else
        log_warn "kernel log unavailable (dmesg), the kernel fault gate cannot be evaluated"
    fi
}

# sshlb_path_traversable <dir>: 0 when every ancestor of <dir> lets other
# users search it (o+x), so a temporary user can reach <dir>.
sshlb_path_traversable() {
    spt_d=$(dirname "$1")
    while [ -n "$spt_d" ] && [ "$spt_d" != / ]; do
        if [ -z "$(find "$spt_d" -maxdepth 0 -perm -001 2>/dev/null)" ]; then
            SSHLB_BLOCKING_DIR=$spt_d
            return 1
        fi
        spt_d=$(dirname "$spt_d")
    done
    return 0
}

# sshlb_detect_server <require 0|1>: SKIP (FAIL when required) when sshd is
# not installed. Sets SSHD_BIN and the sshd -T snapshot.
sshlb_detect_server() {
    SSHD_BIN=$(sshlb_find_bin sshd) || SSHD_BIN=""
    if [ -z "$SSHD_BIN" ]; then
        test_result_finish_unavailable "$1" "sshd is not installed (searched PATH and: $SSHLB_SEARCH_DIRS); install openssh-sshd in the image, or run with REQUIRE_SSHD=true to make this a FAIL"
    fi
    sshlb_tmp_init
    SSHLB_SSHD_T="$SSHLB_TMP/sshd_T.txt"
    log_info "sshd config: $SSHD_BIN -T"
    if "$SSHD_BIN" -T >"$SSHLB_SSHD_T" 2>"$SSHLB_TMP/sshd_T.err"; then
        log_info "sshd binary: $SSHD_BIN, effective configuration read with sshd -T ($(wc -l <"$SSHLB_SSHD_T") lines)"
    else
        log_warn "sshd -T failed (rc=$?), configuration keywords fall back to defaults"
        sshlb_show "sshd -T stderr" "$SSHLB_TMP/sshd_T.err" 5
        : >"$SSHLB_SSHD_T"
    fi
    if [ -n "${SSH_PORT:-}" ]; then
        SSHLB_PORT="$SSH_PORT"
    else
        SSHLB_PORT=$(sshlb_cfg port)
        [ -n "$SSHLB_PORT" ] || SSHLB_PORT=22
    fi
    if ! sshlb_pos_int "$SSHLB_PORT" || [ "$SSHLB_PORT" -gt 65535 ]; then
        test_result_finish FAIL "invalid ssh port '$SSHLB_PORT'"
    fi
}

# sshlb_port_listening <port>: 0 when a TCP listener owns the port.
sshlb_port_listening() {
    spl_hex=$(printf '%04X' "$1")
    if command -v ss >/dev/null 2>&1; then
        if ss -ltn 2>/dev/null | awk -v p=":$1" '$1=="LISTEN" { n=length($4); if (substr($4, n-length(p)+1)==p) f=1 } END { exit !f }'; then
            return 0
        fi
    fi
    for spl_f in /proc/net/tcp /proc/net/tcp6; do
        [ -r "$spl_f" ] || continue
        if awk -v h=":$spl_hex" '$4=="0A" { n=length($2); if (substr($2, n-3)==substr(h,2)) f=1 } END { exit !f }' "$spl_f"; then
            return 0
        fi
    done
    return 1
}

# sshlb_session_capacity <bound>: set SSHLB_CAP (concurrent sessions the
# serving sshd accepts, two slots kept free for other logins, at most
# <bound>) and SSHLB_CAP_SRC (how it was derived).
# - A systemd socket with Accept=yes runs one "sshd -i" per connection, which
#   never applies MaxStartups; systemd MaxConnections (and
#   MaxConnectionsPerSource when set) is the limit.
# - A listening sshd (service, or a socket without Accept) drops new
#   unauthenticated connections once MaxStartups "start" are pending
#   (sshd_config(5)); the capacity is start - 2.
sshlb_session_capacity() {
    ssc_bound=$1
    SSHLB_CAP=""
    SSHLB_CAP_SRC=""
    ssc_unit=$(sshlb_active_unit 2>/dev/null) || ssc_unit=""
    case "$ssc_unit" in
        *.socket)
            ssc_show=$(systemctl show -p Accept -p MaxConnections -p MaxConnectionsPerSource "$ssc_unit" 2>/dev/null)
            ssc_acc=$(printf '%s\n' "$ssc_show" | sed -n 's/^Accept=//p')
            ssc_max=$(printf '%s\n' "$ssc_show" | sed -n 's/^MaxConnections=//p')
            ssc_per=$(printf '%s\n' "$ssc_show" | sed -n 's/^MaxConnectionsPerSource=//p')
            log_info "ssh unit $ssc_unit: Accept=${ssc_acc:-?} MaxConnections=${ssc_max:-?} MaxConnectionsPerSource=${ssc_per:-?}"
            if [ "$ssc_acc" = yes ] && sshlb_pos_int "$ssc_max"; then
                ssc_lim=$ssc_max
                SSHLB_CAP_SRC="$ssc_unit Accept=yes (sshd -i per connection, MaxStartups not applied): MaxConnections=$ssc_max"
                if sshlb_pos_int "$ssc_per" && [ "$ssc_per" -lt "$ssc_lim" ]; then
                    ssc_lim=$ssc_per
                    SSHLB_CAP_SRC="$SSHLB_CAP_SRC, MaxConnectionsPerSource=$ssc_per"
                fi
                SSHLB_CAP=$((ssc_lim - 2))
                SSHLB_CAP_SRC="$SSHLB_CAP_SRC, minus 2"
            fi
            ;;
    esac
    if [ -z "$SSHLB_CAP" ]; then
        ssc_ms=$(sshlb_cfg maxstartups | awk -F: '{ print $1 }')
        if sshlb_pos_int "$ssc_ms"; then
            SSHLB_CAP=$((ssc_ms - 2))
            SSHLB_CAP_SRC="listening sshd (${ssc_unit:-no active unit found}): sshd -T maxstartups start=$ssc_ms, minus 2"
        else
            SSHLB_CAP=8
            SSHLB_CAP_SRC="listening sshd (${ssc_unit:-no active unit found}): sshd -T did not report maxstartups, OpenSSH default start=10, minus 2"
        fi
    fi
    if [ "$SSHLB_CAP" -lt 0 ]; then
        SSHLB_CAP=0
    fi
    if [ "$SSHLB_CAP" -gt "$ssc_bound" ]; then
        SSHLB_CAP_SRC="$SSHLB_CAP_SRC = $SSHLB_CAP, limited by the generic safety bound $ssc_bound"
        SSHLB_CAP=$ssc_bound
    fi
}

# sshlb_active_unit: print the first active ssh service or socket unit.
sshlb_active_unit() {
    command -v systemctl >/dev/null 2>&1 || return 2
    for sau_u in sshd.socket ssh.socket sshd.service ssh.service sshd@.service; do
        if systemctl is-active --quiet "$sau_u" 2>/dev/null; then
            echo "$sau_u"
            return 0
        fi
    done
    return 1
}

# sshlb_hostkeys: print the host key private files, one per line.
sshlb_hostkeys() {
    if [ -s "$SSHLB_SSHD_T" ]; then
        awk 'tolower($1)=="hostkey" { print $2 }' "$SSHLB_SSHD_T" | while IFS= read -r sh_k; do
            [ -e "$sh_k" ] && echo "$sh_k"
        done
    fi
    for sh_k in /etc/ssh/ssh_host_*_key; do
        [ -e "$sh_k" ] && echo "$sh_k"
    done
}

# sshlb_find_sftp_server: print the sftp-server path from sshd -T or the
# usual libexec directories.
sshlb_find_sftp_server() {
    sfs_sub=$(awk 'tolower($1)=="subsystem" && $2=="sftp" { print $3; exit }' "$SSHLB_SSHD_T" 2>/dev/null)
    if [ -n "$sfs_sub" ] && [ "$sfs_sub" != "internal-sftp" ] && [ -x "$sfs_sub" ]; then
        echo "$sfs_sub"
        return 0
    fi
    if [ "$sfs_sub" = "internal-sftp" ]; then
        echo internal-sftp
        return 0
    fi
    for sfs_d in /usr/libexec /usr/libexec/openssh /usr/lib/openssh /usr/lib/ssh /usr/lib/sftp-server /usr/lib; do
        if [ -x "$sfs_d/sftp-server" ]; then
            echo "$sfs_d/sftp-server"
            return 0
        fi
    done
    return 1
}

# sshlb_server_checks: FAIL records for a missing listener, an inactive unit
# or a failing `sshd -t`. Host keys are generated on first use by the
# Yocto sshdgenkeys service, so a probe connection runs first.
sshlb_server_checks() {
    log_info "sshd config test: $SSHD_BIN -t"
    if "$SSHD_BIN" -t >"$SSHLB_TMP/sshd_t.out" 2>&1; then
        test_result_record PASS "sshd -t accepts the configuration"
    else
        sshlb_show "sshd -t" "$SSHLB_TMP/sshd_t.out" 10
        test_result_record FAIL "sshd -t rejects the configuration (see sshd -t lines above)"
    fi
    sc_unit=$(sshlb_active_unit)
    sc_rc=$?
    if [ "$sc_rc" -eq 0 ]; then
        test_result_record PASS "ssh unit $sc_unit is active"
    elif [ "$sc_rc" -eq 2 ]; then
        log_info "systemctl is not available, unit state not checked"
    else
        systemctl list-units --all 'ssh*' 'sshd*' --no-pager 2>&1 | sed -n '1,10p'
        test_result_record FAIL "sshd is installed but none of sshd.socket, ssh.socket, sshd.service, ssh.service is active"
    fi
    if sshlb_port_listening "$SSHLB_PORT"; then
        test_result_record PASS "TCP port $SSHLB_PORT is listening"
    else
        { ss -ltn 2>/dev/null || sed -n '1,15p' /proc/net/tcp; } | sed -n '1,15p'
        test_result_record FAIL "sshd is installed but nothing listens on TCP port $SSHLB_PORT"
        return 0
    fi
    sshlb_probe_connection
    sc_n=0
    sc_bad=0
    sc_try=0
    while [ "$sc_try" -lt 10 ]; do
        sc_n=$(sshlb_hostkeys | sort -u | wc -l)
        [ "$sc_n" -gt 0 ] && break
        sleep 1
        sc_try=$((sc_try + 1))
    done
    if [ "$sc_n" -eq 0 ]; then
        test_result_record FAIL "no sshd host key found in sshd -T hostkey lines or /etc/ssh/ssh_host_*_key"
        return 0
    fi
    for sc_k in $(sshlb_hostkeys | sort -u); do
        sc_mode=$(stat -c '%a' "$sc_k" 2>/dev/null)
        sc_own=$(stat -c '%U' "$sc_k" 2>/dev/null)
        log_info "host key $sc_k mode=$sc_mode owner=$sc_own"
        if [ "$sc_mode" != 600 ]; then
            sc_bad=$((sc_bad + 1))
            test_result_record FAIL "host key $sc_k has mode $sc_mode, expected 600"
        fi
    done
    if [ "$sc_bad" -eq 0 ]; then
        test_result_record PASS "$sc_n host key(s) present with mode 600"
    fi
}

# sshlb_probe_connection: touch the listener once so a socket-activated sshd
# generates its host keys. The result is not a verdict.
sshlb_probe_connection() {
    spc_scan=$(sshlb_find_bin ssh-keyscan) || spc_scan=""
    if [ -n "$spc_scan" ]; then
        log_info "ssh-keyscan probe: timeout 15s: $spc_scan -T 10 -p $SSHLB_PORT 127.0.0.1"
        run_with_bounded_timeout 15 "$spc_scan" -T 10 -p "$SSHLB_PORT" 127.0.0.1 >"$SSHLB_TMP/keyscan.out" 2>&1 </dev/null
        spc_rc=$?
        log_info "ssh-keyscan probe rc=$spc_rc, $(wc -l <"$SSHLB_TMP/keyscan.out") key line(s)"
    else
        log_info "ssh-keyscan not installed, no probe connection made"
    fi
}

# sshlb_detect_client: set SSH_BIN SCP_BIN SFTP_BIN KEYGEN_BIN. SKIP when
# the client or ssh-keygen is missing.
sshlb_detect_client() {
    SSH_BIN=$(sshlb_find_bin ssh) || SSH_BIN=""
    KEYGEN_BIN=$(sshlb_find_bin ssh-keygen) || KEYGEN_BIN=""
    SCP_BIN=$(sshlb_find_bin scp) || SCP_BIN=""
    SFTP_BIN=$(sshlb_find_bin sftp) || SFTP_BIN=""
    if [ -z "$SSH_BIN" ] || [ -z "$KEYGEN_BIN" ]; then
        test_result_finish SKIP "ssh client or ssh-keygen is not installed (ssh=${SSH_BIN:-none} ssh-keygen=${KEYGEN_BIN:-none}); install openssh-ssh and openssh-keygen"
    fi
    log_info "client tools: ssh=$SSH_BIN scp=${SCP_BIN:-none} sftp=${SFTP_BIN:-none} ssh-keygen=$KEYGEN_BIN"
}


# sshlb_log_client_commands: print the exact ssh and scp command lines
# that sshlb_exec and sshlb_scp run for the current login, with
# HOST, CMD, FROM and TO standing for the per-step arguments the steps log,
# so every client call can be rerun by hand from the console.
sshlb_log_client_commands() {
    slc_opts="-F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o IdentitiesOnly=yes -o PasswordAuthentication=no -o ConnectTimeout=10 -i $SSHLB_KEY"
    log_info "client command: timeout ${SSHLB_TIMEOUT}s: $SSH_BIN $slc_opts -p $SSHLB_PORT $SSHLB_USER@HOST CMD </dev/null"
    if [ -n "${SCP_BIN:-}" ]; then
        log_info "client command: timeout ${SSHLB_TIMEOUT}s: $SCP_BIN${SSHLB_SCP_OPTS:+ $SSHLB_SCP_OPTS} $slc_opts -P $SSHLB_PORT FROM TO </dev/null"
    fi
}

# sshlb_step <label> <host> <command...>: log the effective ssh command line of
# the next sshlb_exec (key, user, port, host and remote command), for steps
# that change the key, user or port from the ones in the client command line.
sshlb_step() {
    ss_label=$1
    ss_host=$2
    shift 2
    log_info "step $ss_label: timeout ${SSHLB_TIMEOUT}s: $SSH_BIN -i $SSHLB_KEY -p $SSHLB_PORT $SSHLB_USER@$ss_host $*"
}

# sshlb_exec <outfile> <host> <command...>: bounded ssh, stdout to outfile and
# stderr to outfile.err. Returns the ssh status, 124 on timeout. The ssh
# binary itself is the bounded child, so a timeout or bounded_timeout_cancel
# signals the client and leaves no orphaned session behind.
sshlb_exec() {
    se_out=$1
    se_host=$2
    shift 2
    run_with_bounded_timeout "$SSHLB_TIMEOUT" "$SSH_BIN" -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o IdentitiesOnly=yes \
        -o PasswordAuthentication=no -o ConnectTimeout=10 -i "$SSHLB_KEY" \
        -p "$SSHLB_PORT" "$SSHLB_USER@$se_host" "$@" </dev/null >"$se_out" 2>"$se_out.err"
}

# sshlb_scp <from> <to>: bounded scp with the same options.
sshlb_scp() {
    # SSHLB_SCP_OPTS is intentionally unquoted: it holds at most "-O".
    # shellcheck disable=SC2086
    run_with_bounded_timeout "$SSHLB_TIMEOUT" "$SCP_BIN" $SSHLB_SCP_OPTS -F /dev/null -o BatchMode=yes \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
        -o IdentitiesOnly=yes -o PasswordAuthentication=no -o ConnectTimeout=10 \
        -i "$SSHLB_KEY" -P "$SSHLB_PORT" "$1" "$2" </dev/null
}

# sshlb_global_ip: set SSHLB_GLOBAL_IP to a global IPv4 address served by sshd,
# preferring an interface that is not on a USB bus, and SSHLB_GLOBAL_IF and
# SSHLB_GLOBAL_DEV to its interface and sysfs device path.
sshlb_global_ip() {
    SSHLB_GLOBAL_IP=""
    SSHLB_GLOBAL_IF=""
    SSHLB_GLOBAL_DEV=""
    if command -v ip >/dev/null 2>&1; then
        # A connection to the device's own address is routed over lo, but the
        # address lives only as long as its interface. Prefer an interface that
        # is not on a removable USB bus, so a dropped USB adapter cannot remove
        # the address under the test.
        sg_list=$(ip -4 -o addr show scope global 2>/dev/null |
            awk '{ sub(/@.*/, "", $2); split($4, a, "/"); if (a[1] != "") print $2, a[1] }')
        sg_usb_if=""
        sg_usb_ip=""
        while read -r sg_if sg_ip; do
            [ -n "$sg_if" ] || continue
            if sshlb_iface_is_usb "$sg_if"; then
                if [ -z "$sg_usb_if" ]; then
                    sg_usb_if=$sg_if
                    sg_usb_ip=$sg_ip
                fi
                continue
            fi
            SSHLB_GLOBAL_IF=$sg_if
            SSHLB_GLOBAL_IP=$sg_ip
            break
        done <<EOF
$sg_list
EOF
        if [ -z "$SSHLB_GLOBAL_IP" ] && [ -n "$sg_usb_ip" ]; then
            SSHLB_GLOBAL_IF=$sg_usb_if
            SSHLB_GLOBAL_IP=$sg_usb_ip
            log_info "only USB network interfaces hold a global IPv4 address, using $sg_usb_ip on $sg_usb_if"
        fi
        if [ -n "$SSHLB_GLOBAL_IF" ]; then
            SSHLB_GLOBAL_DEV=$(readlink -f "/sys/class/net/$SSHLB_GLOBAL_IF/device" 2>/dev/null)
        fi
    fi
    if [ -z "$SSHLB_GLOBAL_IP" ] && command -v hostname >/dev/null 2>&1; then
        SSHLB_GLOBAL_IP=$(hostname -I 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $i !~ /^127\./) { print $i; exit } }')
    fi
    if [ -n "$SSHLB_GLOBAL_IP" ]; then
        sg_la=$(awk 'tolower($1)=="listenaddress" { print $2 }' "$SSHLB_SSHD_T" 2>/dev/null)
        # sshd -T prints one "listenaddress ADDR:PORT" line per address; the
        # global address is served when any line is a wildcard or that exact
        # address (so 192.168.1.5 does not accept 192.168.1.50)
        if [ -n "$sg_la" ] && ! printf '%s\n' "$sg_la" | awk -v ip="$SSHLB_GLOBAL_IP" '{ a = $0; sub(/:[0-9]+$/, "", a); if (a == ip || a == "0.0.0.0" || a == "[::]" || a == "::") f = 1 } END { exit !f }'; then
            log_info "sshd ListenAddress is restricted ($(printf '%s' "$sg_la" | tr '\n' ' ')), global address $SSHLB_GLOBAL_IP is not served by configuration"
            SSHLB_GLOBAL_IP=""
        fi
    fi
    if [ -n "$SSHLB_GLOBAL_IP" ]; then
        log_info "global IPv4 address: $SSHLB_GLOBAL_IP on ${SSHLB_GLOBAL_IF:-unknown interface} (device ${SSHLB_GLOBAL_DEV:-none})"
    else
        log_info "no global IPv4 address served by sshd; only the loopback path is exercised"
    fi
}

# sshlb_iface_is_usb <ifname>: 0 when the network interface's device sits
# on a USB bus (a removable adapter), 1 otherwise or when unknown.
sshlb_iface_is_usb() {
    siu_dev=$(readlink -f "/sys/class/net/$1/device" 2>/dev/null)
    case "$siu_dev" in
        */usb[0-9]*/*) return 0 ;;
    esac
    return 1
}

# sshlb_global_ip_present: 0 when SSHLB_GLOBAL_IP is still assigned (to
# SSHLB_GLOBAL_IF when it is known). Also 0 when ip is missing, since the
# address cannot be checked again then.
sshlb_global_ip_present() {
    [ -n "$SSHLB_GLOBAL_IP" ] || return 1
    command -v ip >/dev/null 2>&1 || return 0
    if [ -n "$SSHLB_GLOBAL_IF" ]; then
        ip -4 -o addr show dev "$SSHLB_GLOBAL_IF" 2>/dev/null
    else
        ip -4 -o addr show 2>/dev/null
    fi | awk -v want="$SSHLB_GLOBAL_IP" '{ split($4, a, "/"); if (a[1] == want) found = 1 } END { exit !found }'
}

# sshlb_global_ip_lost_report <context>: print the evidence after the global
# address disappeared: the IPv4 addresses, the interface link state and the
# kernel lines logged since the suite started that name the interface or its
# bus device.
sshlb_global_ip_lost_report() {
    log_info "$1: global address $SSHLB_GLOBAL_IP on ${SSHLB_GLOBAL_IF:-unknown interface} is no longer assigned"
    if command -v ip >/dev/null 2>&1; then
        ip -4 -o addr show 2>&1 | while IFS= read -r gl_line; do
            log_info "$1: ip -4 addr: $gl_line"
        done
        if [ -n "$SSHLB_GLOBAL_IF" ]; then
            ip link show "$SSHLB_GLOBAL_IF" 2>&1 | while IFS= read -r gl_line; do
                log_info "$1: ip link: $gl_line"
            done
        fi
    fi
    command -v dmesg >/dev/null 2>&1 || return 0
    gl_re=""
    if [ -n "$SSHLB_GLOBAL_IF" ]; then
        gl_re=$SSHLB_GLOBAL_IF
    fi
    # USB port names in the device path (for example 4-1 and 4-1.1).
    for gl_part in $(printf '%s\n' "$SSHLB_GLOBAL_DEV" | tr '/' ' '); do
        case "$gl_part" in
            [0-9]*-[0-9]*)
                gl_port=${gl_part%%:*}
                gl_re="${gl_re:+$gl_re|}[ ]${gl_port}[:-]|usb ${gl_port}[: ]"
                ;;
        esac
    done
    [ -n "$gl_re" ] || return 0
    [ -n "$SSHLB_KMARK" ] || return 0
    kernel_log_since "$SSHLB_KMARK" "$SSHLB_TMP/kernel.lost" || return 0
    grep -E "$gl_re" "$SSHLB_TMP/kernel.lost" | tail -n 20 |
        while IFS= read -r gl_line; do
            log_info "$1: kernel: $gl_line"
        done
}

# sshlb_setup_auth: ephemeral key plus an authorized_keys entry for root, or
# for a temporary user when root login is disabled or refused. SKIP when
# neither is possible.
sshlb_setup_auth() {
    if [ "$(id -u)" != 0 ]; then
        test_result_finish SKIP "root is required to install an authorized key and read sshd -T, running as uid $(id -u)"
    fi
    sshlb_tmp_init
    SSHLB_COMMENT="sshlb-$$-$(get_monotonic_ms)"
    SSHLB_KEY="$SSHLB_TMP/id_ed25519"
    log_info "ephemeral key: $KEYGEN_BIN -q -t ed25519 -N '' -C $SSHLB_COMMENT -f $SSHLB_KEY"
    if ! "$KEYGEN_BIN" -q -t ed25519 -N '' -C "$SSHLB_COMMENT" -f "$SSHLB_KEY" >"$SSHLB_TMP/keygen.out" 2>&1; then
        sshlb_show "ssh-keygen" "$SSHLB_TMP/keygen.out" 5
        test_result_finish FAIL "ssh-keygen could not create an ed25519 key"
    fi
    sa_pub=$(cat "$SSHLB_KEY.pub")
    log_info "ephemeral key comment: $SSHLB_COMMENT"
    sa_pk=$(sshlb_cfg pubkeyauthentication)
    case "$sa_pk" in
        no)
            test_result_finish SKIP "sshd has PubkeyAuthentication disabled (sshd -T), key based loopback login is impossible"
            ;;
    esac
    sa_prl=$(sshlb_cfg permitrootlogin)
    log_info "sshd -T permitrootlogin=${sa_prl:-<unknown>} pubkeyauthentication=${sa_pk:-<unknown>}"
    sa_try_root=1
    case "$sa_prl" in
        no) sa_try_root=0 ;;
    esac
    if [ "$sa_try_root" -eq 1 ]; then
        SSHLB_USER=root
        sshlb_install_key root "$sa_pub"
        if sshlb_login_ok; then
            return 0
        fi
        log_info "root key login refused, removing the root key and trying a temporary user"
        sshlb_remove_key || test_result_finish FAIL "the root authorized_keys file could not be restored after the refused root login: $SSHLB_AK_FAILED"
    fi
    if ! command -v useradd >/dev/null 2>&1; then
        test_result_finish SKIP "root login is not possible (PermitRootLogin=${sa_prl:-?}) and useradd is not installed for a temporary user"
    fi
    SSHLB_USER="sshlb$$"
    log_info "temporary user: useradd -m -s /bin/sh -p '*' $SSHLB_USER"
    if ! useradd -m -s /bin/sh -p '*' "$SSHLB_USER" >"$SSHLB_TMP/useradd.out" 2>&1; then
        sshlb_show "useradd" "$SSHLB_TMP/useradd.out" 5
        SSHLB_USER=""
        test_result_finish SKIP "root login is not possible and useradd could not create a temporary user"
    fi
    SSHLB_USER_CREATED=1
    log_info "created temporary user $SSHLB_USER"
    chown "$SSHLB_USER" "$SSHLB_RTMP" 2>/dev/null
    if ! sshlb_path_traversable "$SSHLB_RTMP"; then
        test_result_finish FAIL "temporary user $SSHLB_USER cannot reach the work directory $SSHLB_RTMP: $SSHLB_BLOCKING_DIR is not searchable by other users; run the suite from a directory whose parents allow o+x"
    fi
    sshlb_install_key "$SSHLB_USER" "$sa_pub"
    if ! sshlb_login_ok; then
        sshlb_show "ssh stderr" "$SSHLB_TMP/login.out.err" 10
        test_result_finish FAIL "key login as temporary user $SSHLB_USER to 127.0.0.1:$SSHLB_PORT failed (sshd authorizedkeysfile=$(sshlb_cfg authorizedkeysfile))"
    fi
    return 0
}

# sshlb_install_key <user> <pubkey line>
sshlb_install_key() {
    sik_home=$(awk -F: -v u="$1" '$1==u { print $6; exit }' /etc/passwd)
    [ -n "$sik_home" ] || sik_home=/root
    SSHLB_SSHDIR="$sik_home/.ssh"
    SSHLB_AK_FILE="$SSHLB_SSHDIR/authorized_keys"
    if [ ! -d "$SSHLB_SSHDIR" ]; then
        mkdir -p "$SSHLB_SSHDIR" && chmod 700 "$SSHLB_SSHDIR"
        chown "$1" "$SSHLB_SSHDIR" 2>/dev/null
        SSHLB_SSHDIR_CREATED=1
    fi
    SSHLB_AK_BACKUP=""
    if [ ! -e "$SSHLB_AK_FILE" ]; then
        : >"$SSHLB_AK_FILE"
        chmod 600 "$SSHLB_AK_FILE"
        chown "$1" "$SSHLB_AK_FILE" 2>/dev/null
        SSHLB_AK_CREATED=1
    else
        # An exact copy is restored on removal, so the operator's keys come
        # back byte for byte whatever the file looked like.
        SSHLB_AK_BACKUP="$SSHLB_TMP/authorized_keys.orig"
        if ! cp -p "$SSHLB_AK_FILE" "$SSHLB_AK_BACKUP" 2>/dev/null; then
            SSHLB_AK_BACKUP=""
            test_result_finish FAIL "cannot save a copy of $SSHLB_AK_FILE before adding the ephemeral key"
        fi
        # A last line without a newline would be joined with the new key.
        if [ -s "$SSHLB_AK_FILE" ] && [ "$(tail -c 1 "$SSHLB_AK_FILE" | wc -l)" -eq 0 ]; then
            echo >>"$SSHLB_AK_FILE"
            log_info "$SSHLB_AK_FILE had no trailing newline, one was added before the ephemeral key (the original is restored on exit)"
        fi
    fi
    printf '%s\n' "$2" >>"$SSHLB_AK_FILE"
    log_info "installed key $SSHLB_COMMENT in $SSHLB_AK_FILE for $1"
}

# sshlb_remove_key: restore the saved authorized_keys byte for byte, or
# remove the file when the library created it.
sshlb_remove_key() {
    [ -n "$SSHLB_AK_FILE" ] || return 0
    srk_rc=0
    if [ -n "$SSHLB_AK_BACKUP" ] && [ -f "$SSHLB_AK_BACKUP" ]; then
        # cat keeps the inode, owner and mode of the live file.
        if cat "$SSHLB_AK_BACKUP" >"$SSHLB_AK_FILE" &&
            [ "$(sha256sum <"$SSHLB_AK_BACKUP")" = "$(sha256sum <"$SSHLB_AK_FILE")" ]; then
            log_info "restored $SSHLB_AK_FILE to its original content"
        else
            # The backup lives in the work directory, which cleanup removes:
            # keep a copy next to the live file so it can be restored by hand.
            SSHLB_AK_KEPT="$SSHLB_AK_FILE.sshlb-orig.$$"
            if cp "$SSHLB_AK_BACKUP" "$SSHLB_AK_KEPT" 2>/dev/null && chmod 600 "$SSHLB_AK_KEPT" 2>/dev/null; then
                log_warn "could not restore $SSHLB_AK_FILE, the ephemeral key line ($SSHLB_COMMENT) may remain; the original content is kept in $SSHLB_AK_KEPT (restore it with: cat $SSHLB_AK_KEPT > $SSHLB_AK_FILE)"
            else
                SSHLB_AK_KEPT="$SSHLB_AK_BACKUP"
                SSHLB_KEEP_WORK=1
                log_warn "could not restore $SSHLB_AK_FILE nor copy its original next to it; the original stays in $SSHLB_AK_BACKUP and the work directory is kept"
            fi
            SSHLB_AK_FAILED="authorized_keys $SSHLB_AK_FILE not restored (original kept in $SSHLB_AK_KEPT)"
            srk_rc=1
        fi
    elif [ "$SSHLB_AK_CREATED" -eq 1 ]; then
        rm -f "$SSHLB_AK_FILE"
        if [ -e "$SSHLB_AK_FILE" ]; then
            log_warn "could not remove $SSHLB_AK_FILE, which holds the ephemeral key line ($SSHLB_COMMENT)"
            SSHLB_AK_FAILED="authorized_keys $SSHLB_AK_FILE holding the ephemeral key could not be removed"
            srk_rc=1
        fi
    fi
    if [ "$SSHLB_SSHDIR_CREATED" -eq 1 ]; then
        rmdir "$SSHLB_SSHDIR" 2>/dev/null
    fi
    SSHLB_AK_FILE=""
    SSHLB_AK_BACKUP=""
    SSHLB_SSHDIR_CREATED=0
    SSHLB_AK_CREATED=0
    return "$srk_rc"
}

# sshlb_login_ok: 0 when `echo ok` over 127.0.0.1 works.
sshlb_login_ok() {
    sshlb_log_client_commands
    sshlb_exec "$SSHLB_TMP/login.out" 127.0.0.1 echo ok
    sl_rc=$?
    log_info "login probe as $SSHLB_USER rc=$sl_rc"
    [ "$sl_rc" -eq 0 ] && [ "$(cat "$SSHLB_TMP/login.out")" = ok ]
}

# sshlb_user_pids <uid>: pids of the processes whose real uid is <uid>, from
# /proc/<pid>/status (no pkill or pgrep needed).
sshlb_user_pids() {
    for sup_s in /proc/[0-9]*/status; do
        awk -v u="$1" '$1 == "Uid:" { if ($2 == u) f = 1; exit } END { exit !f }' "$sup_s" 2>/dev/null || continue
        sup_p=${sup_s#/proc/}
        printf '%s\n' "${sup_p%/status}"
    done
}

# sshlb_stop_user_procs <user>: stop every process of the temporary user
# before userdel (an sshd session still exiting, or a remote command left by
# a cancelled session): TERM, a bounded 5 s wait, then KILL; each step and the
# pids are printed.
sshlb_stop_user_procs() {
    ssu_uid=$(awk -F: -v u="$1" '$1 == u { print $3; exit }' /etc/passwd 2>/dev/null)
    [ -n "$ssu_uid" ] || return 0
    ssu_pids=$(sshlb_user_pids "$ssu_uid" | tr '\n' ' ')
    [ -n "$ssu_pids" ] || return 0
    log_info "stopping processes of $1 (uid $ssu_uid): kill -TERM $ssu_pids"
    # shellcheck disable=SC2086
    kill -TERM $ssu_pids 2>/dev/null
    ssu_w=0
    while [ -n "$(sshlb_user_pids "$ssu_uid")" ] && [ "$ssu_w" -lt 5 ]; do
        sleep 1
        ssu_w=$((ssu_w + 1))
    done
    ssu_pids=$(sshlb_user_pids "$ssu_uid" | tr '\n' ' ')
    if [ -n "$ssu_pids" ]; then
        log_info "processes of $1 still running after ${ssu_w}s: kill -KILL $ssu_pids"
        # shellcheck disable=SC2086
        kill -KILL $ssu_pids 2>/dev/null
    fi
}

# sshlb_cleanup: remove every artefact; safe to call twice.
sshlb_cleanup() {
    [ "$SSHLB_CLEANED" -eq 0 ] || return 0
    SSHLB_CLEANED=1
    sc_failed=""
    # A bounded ssh or scp still running (a signal arrived during it) is
    # stopped first, so it cannot keep the temporary user or a session alive.
    bounded_timeout_cancel || sc_failed="$sc_failed bounded client pid ${BOUNDED_TIMEOUT_PID:-?} survived TERM/KILL;"
    # A restore failure is reported even when an earlier call (the root
    # fallback in sshlb_setup_auth) already hit it and cleared SSHLB_AK_FILE.
    sshlb_remove_key
    [ -z "$SSHLB_AK_FAILED" ] || sc_failed="$sc_failed $SSHLB_AK_FAILED;"
    if [ "$SSHLB_USER_CREATED" -eq 1 ] && [ -n "$SSHLB_USER" ]; then
        sshlb_stop_user_procs "$SSHLB_USER"
        sc_ud=/dev/null
        [ -z "$SSHLB_TMP" ] || sc_ud="$SSHLB_TMP/userdel.out"
        log_info "removing temporary user: userdel -r $SSHLB_USER"
        userdel -r "$SSHLB_USER" >"$sc_ud" 2>&1 || :
        if awk -F: -v u="$SSHLB_USER" '$1==u { f=1 } END { exit !f }' /etc/passwd; then
            [ "$sc_ud" = /dev/null ] || sshlb_show "userdel" "$sc_ud" 5
            log_warn "temporary user $SSHLB_USER still exists after userdel"
            sc_failed="$sc_failed temporary user $SSHLB_USER not removed;"
        else
            log_info "removed temporary user $SSHLB_USER"
        fi
    fi
    if [ -n "$SSHLB_WORK" ] && [ "$SSHLB_KEEP_WORK" -eq 1 ]; then
        # the public line may still be authorized: never leave its private key
        if [ -n "$SSHLB_KEY" ]; then
            log_info "removing the ephemeral key pair from the kept work directory: rm -f $SSHLB_KEY $SSHLB_KEY.pub"
            rm -f "$SSHLB_KEY" "$SSHLB_KEY.pub"
            if [ -e "$SSHLB_KEY" ]; then
                sc_failed="$sc_failed ephemeral private key $SSHLB_KEY not removed;"
            fi
        fi
        log_warn "work directory $SSHLB_WORK kept: it holds the only copy of the original authorized_keys"
        sc_failed="$sc_failed work directory kept;"
    elif [ -n "$SSHLB_WORK" ]; then
        rm -rf "$SSHLB_WORK"
        if [ -e "$SSHLB_WORK" ]; then
            log_warn "work directory $SSHLB_WORK could not be removed"
            sc_failed="$sc_failed work directory not removed;"
        fi
    fi
    if [ -n "$sc_failed" ]; then
        log_fail "cleanup incomplete:$sc_failed"
        return 1
    fi
    log_info "cleanup done: authorized_keys line, temporary user and work files removed"
    return 0
}

# sshlb_make_file <path> <KiB>: random payload; prints its sha256.
sshlb_make_file() {
    dd if=/dev/urandom of="$1" bs=1024 count="$2" >/dev/null 2>&1 || return 1
    sha256sum "$1" | awk '{ print $1 }'
}

# sshlb_scp_probe: choose -O when the server has no sftp-server so scp falls
# back to the legacy protocol. Sets SSHLB_SCP_OPTS.
sshlb_scp_probe() {
    SSHLB_SCP_OPTS=""
    if [ -z "$(sshlb_find_sftp_server)" ]; then
        if "$SCP_BIN" -O 2>&1 | grep -qi 'unknown option\|illegal option'; then
            :
        else
            SSHLB_SCP_OPTS="-O"
        fi
        log_info "no sftp-server found, scp uses legacy protocol options: '${SSHLB_SCP_OPTS:-none}'"
        [ -n "$SSHLB_KEY" ] && sshlb_log_client_commands
    fi
}

# sshlb_kernel_check <label>: gate kernel faults attributed to the OpenSSH
# processes (by module/stack symbol or by the faulting task) logged since
# sshlb_tmp_init marked the kernel log.
SSHLB_FAULT_TASKS='sshd|sshd-session|sshd-auth|sftp-server|ssh|scp|sftp'
sshlb_kernel_check() {
    if [ -z "$SSHLB_KMARK" ]; then
        log_warn "kernel log unavailable, fault gate not evaluated for $1"
        return 0
    fi
    sk_dir="$SSHLB_TMP/kernel"
    mkdir -p "$sk_dir"
    if ! kernel_log_since "$SSHLB_KMARK" "$sk_dir/dmesg.log"; then
        log_warn "kernel log unreadable, fault gate not evaluated for $1"
        return 0
    fi
    sk_status=${KERNEL_LOG_SINCE_STATUS:-unknown}
    sk_mods='sshd|sshd-session'
    sk_lines=$(wc -l <"$sk_dir/dmesg.log" | tr -d ' ')
    log_info "kernel fault scan for $1: $sk_lines kernel log lines since the mark (window $sk_status), modules: $sk_mods, tasks: $SSHLB_FAULT_TASKS"
    kernel_fault_report "$sk_dir/dmesg.log" "$sk_mods" "$sk_dir" "$1" '' "$SSHLB_FAULT_TASKS"
    sk_rc=$?
    sk_counted=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$sk_dir/kernel-faults.log" 2>/dev/null) || sk_counted=0
    sk_other=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$sk_dir/kernel-other-faults.log" 2>/dev/null) || sk_other=0
    log_info "kernel fault scan for $1: $sk_lines lines read, $sk_counted attributed fault header line(s), $sk_other other (not counted)"
    if [ "$sk_rc" -eq 0 ]; then
        sk_first=$(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$sk_dir/kernel-faults.log" 2>/dev/null | cut -c1-200)
        test_result_record FAIL "kernel fault attributed to sshd/ssh during $1 ($sk_counted fault header line(s)), first: ${sk_first:-see the KERNEL-FAULT lines}"
    elif [ "$sk_rc" -eq 2 ]; then
        log_warn "kernel log unreadable, fault gate not evaluated for $1"
    elif [ "$sk_status" = exact ]; then
        test_result_record PASS "no kernel fault attributed to sshd/ssh during $1"
    else
        log_warn "kernel fault gate for $1 incomplete: the window start is $sk_status (kernel log ring buffer wrapped), no attributed fault in the retained lines"
    fi
}

# sshlb_sshd_match: awk filter printing the sshd session lines of a process
# list (args in the last columns) owned by the suite login user. OpenSSH 9.8
# and later title them "sshd-session: $SSHLB_USER [priv]" and
# "sshd-session: $SSHLB_USER@notty", earlier releases "sshd: $SSHLB_USER ...".
# <args-column> is the field where the process title starts.
sshlb_sshd_match() {
    awk -v u="$SSHLB_USER" -v c="$1" '($c == "sshd:" || $c == "sshd-session:") && ($(c + 1) == u || index($(c + 1), u "@") == 1)'
}

# sshlb_sshd_count: number of sshd session processes owned by the suite login
# user, or "unknown" when ps gives no process list (no header line). Only the
# sessions of that user are counted, so logins of other users that open during
# a run do not change it; with the root fallback the suite login is root, and
# other root logins over ssh do count.
sshlb_sshd_count() {
    ps -eo args >"$SSHLB_TMP/ps.count" 2>/dev/null || :
    if ! head -n 1 "$SSHLB_TMP/ps.count" 2>/dev/null | grep -qE 'COMMAND|ARGS|CMD'; then
        echo unknown
        return 0
    fi
    sshlb_sshd_match 1 <"$SSHLB_TMP/ps.count" | wc -l | tr -d ' '
}

# sshlb_sshd_drain <label> <baseline> <grace-note>: wait up to 15 s for the
# suite login's sshd sessions to return to <baseline>, then record PASS or
# FAIL; the leftover sessions are printed with pid and ppid on FAIL. An
# unknown count (ps unusable) is a WARN, not a verdict. <grace-note>, when not
# empty, turns a non-drained count into an info line naming that reason.
sshlb_sshd_drain() {
    sd_w=0
    sd_now=$(sshlb_sshd_count)
    while [ "$sd_now" != unknown ] && [ "$2" != unknown ] && [ "$sd_now" -gt "$2" ] && [ "$sd_w" -lt 15 ]; do
        sleep 1
        sd_w=$((sd_w + 1))
        sd_now=$(sshlb_sshd_count)
    done
    log_info "$1: sshd sessions of $SSHLB_USER before=$2 after=$sd_now (waited ${sd_w}s)"
    if [ "$sd_now" = unknown ] || [ "$2" = unknown ]; then
        log_warn "$1: ps gave no process list, sshd session drain not evaluated"
    elif [ "$sd_now" -le "$2" ]; then
        test_result_record PASS "$1: sshd session processes drained to the baseline $2"
    elif [ -n "$3" ]; then
        log_info "$1: sshd drain not judged: $3"
    else
        ps -eo pid,ppid,args 2>/dev/null | sshlb_sshd_match 3 >"$SSHLB_TMP/ps.left"
        sshlb_show "$1: sshd sessions left (pid ppid args)" "$SSHLB_TMP/ps.left" 20
        test_result_record FAIL "$1: sshd session processes did not drain: before=$2 after=$sd_now"
    fi
}
