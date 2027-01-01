#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Host regression cases for the six Runner/suites/System/SELinux_* runners.
#
# Each case builds a fake proc/sys/etc tree (SELINUX_TEST_ROOT) and stubs for
# getenforce, sestatus, matchpathcon and stat -c %C, then runs every runner
# from a temporary copy of Runner/ and compares the .res verdict and, where
# given, a reason fragment in the console output. PATH holds only the case
# stubs and links to the host tools minus any real SELinux tools, so the
# cases behave the same on a host with or without SELinux.
#
# Usage: tests/selinux_runners.sh [case-name...]
# Exit status: 0 when all selected cases pass, 1 otherwise.

set -u
unset ROOT_DIR TOOLS __INIT_ENV_LOADED __RUN_STDOUT_ACTIVE

TESTS_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="${TESTS_DIR%/*}"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/selinux-runners.XXXXXX")" || exit 1
trap 'rm -rf "$WORK_DIR"' 0
trap 'exit 1' HUP INT TERM

SUITES="SELinux_Mode_Validation SELinux_Config_Consistency_Validation SELinux_Userspace_Validation SELinux_Mode_Concurrency SELinux_Mode_Stability SELinux_Mode_KPI"
RUNNER="$WORK_DIR/Runner"
mkdir -p "$RUNNER/suites/System" || exit 1
cp "$REPO_DIR/Runner/init_env" "$RUNNER/" || exit 1
cp -R "$REPO_DIR/Runner/utils" "$RUNNER/" || exit 1
for s in $SUITES; do
    mkdir -p "$RUNNER/suites/System/$s" || exit 1
    cp "$REPO_DIR/Runner/suites/System/$s/run.sh" "$RUNNER/suites/System/$s/" || exit 1
done

# Host tools without SELinux tools and kernel log readers.
HOST_BIN="$WORK_DIR/hostbin"
mkdir "$HOST_BIN" || exit 1
for d in /usr/local/bin /usr/bin /bin /usr/sbin /sbin; do
    [ -d "$d" ] || continue
    for t in "$d"/*; do
        n=${t##*/}
        case "$n" in
            getenforce|sestatus|setenforce|matchpathcon|selinuxenabled|journalctl|dmesg) continue ;;
        esac
        [ -e "$HOST_BIN/$n" ] || ln -s "$t" "$HOST_BIN/$n" 2>/dev/null
    done
done
REAL_STAT=$(command -v stat)

cases_run=0
cases_failed=0

# ---------- Fixture builders, acting on $CASE_DIR ($R is the fake root) ----------

new_case() {
    CASE_NAME=$1
    CASE_DIR="$WORK_DIR/case-$1"
    R="$CASE_DIR/root"
    mkdir -p "$R/proc/self/attr" "$R/sys/kernel/security" "$R/etc" "$R/usr/bin" "$R/usr/lib" "$CASE_DIR/bin" || exit 1
    echo "root=/dev/sda1 console=ttyMSM0" >"$R/proc/cmdline"
    printf 'nodev\tsysfs\nnodev\tproc\n' >"$R/proc/filesystems"
    : >"$R/proc/mounts"
    : >"$R/etc/passwd"
    : >"$CASE_DIR/labels"
    kconfig y n y
}

# kconfig SELINUX BOOTPARAM DEVELOP
kconfig() {
    {
        echo "CONFIG_SECURITY=y"
        [ "$1" = y ] && echo "CONFIG_SECURITY_SELINUX=y" || echo "# CONFIG_SECURITY_SELINUX is not set"
        [ "$2" = y ] && echo "CONFIG_SECURITY_SELINUX_BOOTPARAM=y" || echo "# CONFIG_SECURITY_SELINUX_BOOTPARAM is not set"
        [ "$3" = y ] && echo "CONFIG_SECURITY_SELINUX_DEVELOP=y" || echo "# CONFIG_SECURITY_SELINUX_DEVELOP is not set"
    } | gzip -c >"$R/proc/config.gz"
}

cmdline() { echo "root=/dev/sda1 console=ttyMSM0 $*" >"$R/proc/cmdline"; }
lsm() { echo "$1" >"$R/sys/kernel/security/lsm"; }
etc_config() {
    mkdir -p "$R/etc/selinux"
    printf 'SELINUX=%s\nSELINUXTYPE=%s\n' "$1" "${2:-targeted}" >"$R/etc/selinux/config"
}
policy_store() {
    mkdir -p "$R/etc/selinux/${2:-targeted}/policy"
    : >"$R/etc/selinux/${2:-targeted}/policy/policy.$1"
}
selinuxfs_registered() { printf 'nodev\tselinuxfs\n' >>"$R/proc/filesystems"; }

# selinuxfs_mounted ENFORCE [loaded]: mount a fake selinuxfs, with a loaded
# policy (class/ populated) unless the second argument is "noload".
selinuxfs_mounted() {
    selinuxfs_registered
    mkdir -p "$R/sys/fs/selinux/class"
    # selinuxfs prints these values without a newline (sel_read_enforce,
    # sel_read_policyvers).
    printf '%s' "$1" >"$R/sys/fs/selinux/enforce"
    printf '33' >"$R/sys/fs/selinux/policyvers"
    status_file "$1" 1 >"$R/sys/fs/selinux/status"
    [ "${2:-}" = noload ] || mkdir -p "$R/sys/fs/selinux/class/file" "$R/sys/fs/selinux/class/process"
    echo "selinuxfs /sys/fs/selinux selinuxfs rw,nosuid,noexec,relatime 0 0" >"$R/proc/mounts"
}

# status_file ENFORCE LOADS: print a /sys/fs/selinux/status image (struct
# selinux_kernel_status: version, sequence, enforcing, policyload,
# deny_unknown; 32-bit little-endian, the host and target byte order).
status_file() {
    sf_fmt=$(printf '\\001\\000\\000\\000\\000\\000\\000\\000\\00%s\\000\\000\\000\\%03o\\000\\000\\000\\000\\000\\000\\000' "$1" "$2")
    # shellcheck disable=SC2059 # the format carries the octal byte escapes
    printf "$sf_fmt"
}

# stub_getenforce_after N MODE ACTION: getenforce prints MODE for its first N
# runs, then "fail": exits 1 with an error, or "reload": replaces the status
# file with one whose policy change sequence is 2 and keeps printing MODE.
stub_getenforce_after() {
    status_file 1 2 >"$CASE_DIR/status.reload"
    {
        echo '#!/bin/sh'
        echo "c=$CASE_DIR/ge.count"
        # shellcheck disable=SC2016 # written into the stub unexpanded
        echo 'n=$(cat "$c" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" >"$c"'
        echo "if [ \"\$n\" -gt $1 ]; then"
        case "$3" in
            fail) echo '    echo "getenforce: security_getenforce() failed" >&2; exit 1' ;;
            reload) echo "    cp \"$CASE_DIR/status.reload\" \"$R/sys/fs/selinux/status\"" ;;
        esac
        echo 'fi'
        echo "echo $2"
    } >"$CASE_DIR/bin/getenforce"
    chmod +x "$CASE_DIR/bin/getenforce"
}

stub_getenforce() {
    printf '#!/bin/sh\necho %s\n' "$1" >"$CASE_DIR/bin/getenforce"
    printf '#!/bin/sh\nexit 0\n' >"$CASE_DIR/bin/setenforce"
    chmod +x "$CASE_DIR/bin/getenforce" "$CASE_DIR/bin/setenforce"
}

# stub_sestatus STATUS CURRENT CONFIG POLICY
stub_sestatus() {
    cat >"$CASE_DIR/bin/sestatus" <<EOF
#!/bin/sh
cat <<'OUT'
SELinux status:                 $1
SELinuxfs mount:                /sys/fs/selinux
SELinux root directory:         /etc/selinux
Loaded policy name:             $4
Current mode:                   $2
Mode from config file:          $3
Policy MLS status:              enabled
Max kernel policy version:      33
OUT
EOF
    chmod +x "$CASE_DIR/bin/sestatus"
}

# label PATH CONTEXT: stat -c %C prints CONTEXT for the fake root's PATH.
label() { echo "$1 $2" >>"$CASE_DIR/labels"; }

stub_labels() {
    cat >"$CASE_DIR/bin/stat" <<EOF
#!/bin/sh
if [ "\${1:-}" = -c ] && [ "\${2:-}" = %C ]; then
    p=\${3#"\$SELINUX_TEST_ROOT"}
    awk -v p="\$p" '\$1 == p { print \$2; found = 1 } END { exit !found }' "$CASE_DIR/labels"
    exit
fi
exec "$REAL_STAT" "\$@"
EOF
    cat >"$CASE_DIR/bin/matchpathcon" <<'EOF'
#!/bin/sh
[ "$1" = -n ] && shift
case "$1" in
    /etc) echo system_u:object_r:etc_t:s0 ;;
    /etc/passwd) echo system_u:object_r:etc_t:s0 ;;
    /etc/selinux/config) echo system_u:object_r:selinux_config_t:s0 ;;
    /usr/bin) echo system_u:object_r:bin_t:s0 ;;
    *) exit 1 ;;
esac
EOF
    chmod +x "$CASE_DIR/bin/stat" "$CASE_DIR/bin/matchpathcon"
}

# selinux_image MODE: a complete SELinux image in MODE (enforcing|permissive):
# kernel, selinuxfs with a loaded policy, config, policy store, libselinux,
# tools, process context and file labels.
selinux_image() {
    case "$1" in
        enforcing) en=1; ge=Enforcing ;;
        *) en=0; ge=Permissive ;;
    esac
    kconfig y y y
    lsm "capability,landlock,yama,selinux"
    selinuxfs_mounted "$en"
    etc_config "$1"
    policy_store 33
    : >"$R/usr/lib/libselinux.so.1"
    printf 'root:sysadm_r:sysadm_t:s0-s15:c0.c1023' >"$R/proc/self/attr/current"
    stub_getenforce "$ge"
    stub_sestatus enabled "$1" "$1" targeted
    stub_labels
    label /etc system_u:object_r:etc_t:s0
    label /etc/passwd system_u:object_r:etc_t:s0
    label /etc/selinux/config system_u:object_r:selinux_config_t:s0
    label /usr/bin system_u:object_r:bin_t:s0
}

# ---------- Runner ----------

# expect SUITE VERDICT [reason-fragment] [args...]
expect() {
    ex_suite=$1
    ex_want=$2
    ex_frag=${3:-}
    shift 2
    [ $# -gt 0 ] && shift
    cases_run=$((cases_run + 1))
    ex_dir="$RUNNER/suites/System/$ex_suite"
    ex_log="$CASE_DIR/$ex_suite.log"
    rm -f "$ex_dir/$ex_suite.res"
    (
        cd "$ex_dir" || exit 1
        unset ROOT_DIR TOOLS __INIT_ENV_LOADED __RUN_STDOUT_ACTIVE
        SELINUX_TEST_ROOT="$R" TIME_SYNC_WAIT=0 PATH="$CASE_DIR/bin:$HOST_BIN" \
            sh ./run.sh "$@"
    ) >"$ex_log" 2>&1
    ex_got=$(cut -d' ' -f2 "$ex_dir/$ex_suite.res" 2>/dev/null)
    if [ "$ex_got" != "$ex_want" ]; then
        echo "FAIL $CASE_NAME/$ex_suite: got '${ex_got:-no result}', want $ex_want"
        sed -n '1,200p' "$ex_log" | grep -E '\[(PASS|FAIL|SKIP|ERROR|WARN)\]' | sed 's/^/    /' | tail -n 20
        cases_failed=$((cases_failed + 1))
        return 1
    fi
    if [ -n "$ex_frag" ] && ! grep -F -- "$ex_frag" "$ex_log" >/dev/null; then
        echo "FAIL $CASE_NAME/$ex_suite: $ex_want but the console lacks '$ex_frag'"
        grep -E '\[(PASS|FAIL|SKIP)\]' "$ex_log" | sed 's/^/    /' | tail -n 10
        cases_failed=$((cases_failed + 1))
        return 1
    fi
    echo "ok   $CASE_NAME/$ex_suite $ex_want"
}

KPI_FAST="--samples 3 --warmup 0 --sample-ms 50"
STAB_FAST="--iterations 5"
CONC_FAST="--workers 2 --iterations 3"

# expect_all VERDICT [reason-fragment]: the same verdict from all six.
expect_all() {
    expect SELinux_Mode_Validation "$1" "${2:-}"
    expect SELinux_Config_Consistency_Validation "$1" "${2:-}"
    expect SELinux_Userspace_Validation "$1" "${2:-}"
    # shellcheck disable=SC2086 # option lists split on purpose
    expect SELinux_Mode_Concurrency "$1" "${2:-}" $CONC_FAST
    # shellcheck disable=SC2086
    expect SELinux_Mode_Stability "$1" "${2:-}" $STAB_FAST
    # shellcheck disable=SC2086
    expect SELinux_Mode_KPI "$1" "${2:-}" $KPI_FAST
}

# ---------- Cases ----------

# Ubuntu (LAVA job 772333): SELinux built in, not in the LSM list, no config.
case_absent_builtin() {
    new_case absent_builtin
    kconfig y n y
    lsm capability
    expect_all SKIP "SELinux is not enabled on this image: lsm list 'capability'"
}

# Yocto base and the CentOS kiwi image: kernel without SELinux.
case_absent_nokernel() {
    new_case absent_nokernel
    kconfig n n n
    lsm "capability,landlock,yama"
    expect_all SKIP "CONFIG_SECURITY_SELINUX=n"
    expect SELinux_Mode_Validation FAIL "--expected-mode enforcing but SELinux is not enabled" --expected-mode enforcing
    expect SELinux_Mode_Validation SKIP "" --expected-mode disabled
}

# SELinux in the kernel, selinuxfs mounted, but no policy and no config
# (a distro kernel with SELinux in CONFIG_LSM): nothing declared, SKIP.
case_absent_nopolicy() {
    new_case absent_nopolicy
    kconfig y n y
    lsm "capability,selinux"
    selinuxfs_mounted 0 noload
    expect_all SKIP "running state nopolicy"
}

case_enforcing() {
    new_case enforcing
    selinux_image enforcing
    expect SELinux_Mode_Validation PASS "Running SELinux mode is enforcing as declared"
    expect SELinux_Config_Consistency_Validation PASS "Rule 4: policy store"
    expect SELinux_Userspace_Validation PASS "/etc/passwd labeled system_u:object_r:etc_t:s0 (matchpathcon"
    # shellcheck disable=SC2086
    expect SELinux_Mode_Concurrency PASS "kept reading mode enforcing" $CONC_FAST
    expect SELinux_Mode_Concurrency PASS "Workers: auto" --iterations 3
    # shellcheck disable=SC2086
    expect SELinux_Mode_Stability PASS "stayed enforcing with no policy load or boolean commit (policy change sequence 1)" $STAB_FAST
    # shellcheck disable=SC2086
    expect SELinux_Mode_KPI PASS "selinuxfs_enforce_read median" $KPI_FAST
    # shellcheck disable=SC2086
    expect SELinux_Mode_KPI FAIL "A KPI needs a goal" $KPI_FAST --max-median-us 0
    expect SELinux_Mode_Validation FAIL "Expected SELinux mode permissive" --expected-mode permissive
}

case_permissive() {
    new_case permissive
    selinux_image permissive
    expect_all PASS
}

# Config enforcing, kernel command line enforcing=0: permissive is declared.
case_cmdline_permissive() {
    new_case cmdline_permissive
    selinux_image permissive
    etc_config enforcing
    stub_sestatus enabled permissive enforcing targeted
    cmdline enforcing=0
    expect SELinux_Mode_Validation PASS "overridden by kernel command line enforcing=0"
    expect SELinux_Config_Consistency_Validation PASS "Rule 5"
}

# The image declares SELINUX=disabled; the kernel has SELinux but no policy.
case_declared_disabled() {
    new_case declared_disabled
    kconfig y n y
    lsm "capability,selinux"
    selinuxfs_registered
    etc_config disabled
    stub_getenforce Disabled
    expect SELinux_Mode_Validation PASS "SELinux is off as declared (image: /etc/selinux/config SELINUX=disabled)"
    expect SELinux_Config_Consistency_Validation PASS "Rule 3: /etc/selinux/config SELINUX=disabled"
    expect SELinux_Userspace_Validation SKIP "The image declares SELinux disabled"
    # shellcheck disable=SC2086
    expect SELinux_Mode_Concurrency SKIP "The image declares SELinux disabled" $CONC_FAST
    # shellcheck disable=SC2086
    expect SELinux_Mode_Stability SKIP "The image declares SELinux disabled" $STAB_FAST
    # shellcheck disable=SC2086
    expect SELinux_Mode_KPI SKIP "The image declares SELinux disabled" $KPI_FAST
}

# selinux=0 on a kernel built with BOOTPARAM: declared disabled, no config.
case_cmdline_disabled() {
    new_case cmdline_disabled
    kconfig y y y
    lsm capability
    cmdline selinux=0
    expect SELinux_Mode_Validation PASS "kernel command line selinux=0"
    expect SELinux_Config_Consistency_Validation PASS "Rule 2: cmdline selinux=0"
    expect SELinux_Userspace_Validation SKIP "The image declares SELinux disabled"
}

# selinux=0 without BOOTPARAM is ignored by the kernel: no declaration.
case_cmdline_disabled_nobootparam() {
    new_case cmdline_disabled_nobootparam
    kconfig y n y
    lsm capability
    cmdline selinux=0
    expect SELinux_Mode_Validation SKIP "SELinux is not enabled on this image"
}

# Negative: the image declares enforcing but runs permissive.
case_mode_mismatch() {
    new_case mode_mismatch
    selinux_image permissive
    etc_config enforcing
    expect SELinux_Mode_Validation FAIL "Expected SELinux mode enforcing"
    expect SELinux_Config_Consistency_Validation FAIL "Rule 3"
    # shellcheck disable=SC2086
    expect SELinux_Mode_Stability FAIL "Expected SELinux mode enforcing" $STAB_FAST
}

# Negative: the image declares enforcing but the kernel lacks SELinux.
case_declared_no_kernel() {
    new_case declared_no_kernel
    kconfig n n n
    lsm capability
    etc_config enforcing
    policy_store 33
    stub_getenforce Disabled
    expect SELinux_Mode_Validation FAIL "running state is disabled"
    expect SELinux_Config_Consistency_Validation FAIL "Rule 1"
    expect SELinux_Userspace_Validation FAIL "running state is disabled"
    # shellcheck disable=SC2086
    expect SELinux_Mode_KPI FAIL "running state is disabled" $KPI_FAST
}

# Negative: enforcing with no policy loaded.
case_no_policy_loaded() {
    new_case no_policy_loaded
    selinux_image enforcing
    rmdir "$R/sys/fs/selinux/class/file" "$R/sys/fs/selinux/class/process"
    expect SELinux_Mode_Validation FAIL "no policy is loaded"
    # shellcheck disable=SC2086
    expect SELinux_Mode_Concurrency FAIL "no policy is loaded" $CONC_FAST
}

# Negative: a file label differs from the policy's file_contexts.
case_bad_label() {
    new_case bad_label
    selinux_image enforcing
    : >"$CASE_DIR/labels"
    label /etc system_u:object_r:etc_t:s0
    label /etc/passwd system_u:object_r:unlabeled_t:s0
    label /etc/selinux/config system_u:object_r:etc_t:s0
    label /usr/bin system_u:object_r:bin_t:s0
    expect SELinux_Userspace_Validation FAIL "/etc/passwd is not labeled"
}

# Negative: an invalid SELINUX= value.
case_invalid_config() {
    new_case invalid_config
    selinux_image enforcing
    printf 'SELINUX=enforced\nSELINUXTYPE=targeted\n' >"$R/etc/selinux/config"
    expect SELinux_Mode_Validation FAIL "is not disabled, permissive or enforcing"
    expect SELinux_Config_Consistency_Validation FAIL "is not disabled, permissive or enforcing"
}

# Negative: a policy store is installed but no config declares the mode.
case_store_no_config() {
    new_case store_no_config
    kconfig y n y
    lsm "capability,selinux"
    selinuxfs_mounted 0 noload
    policy_store 33
    expect SELinux_Mode_Validation FAIL "declares no SELINUX= mode"
    expect SELinux_Config_Consistency_Validation FAIL "declares no SELINUX= mode"
    # shellcheck disable=SC2086
    expect SELinux_Mode_KPI FAIL "declares no SELINUX= mode" $KPI_FAST
}

# matchpathcon absent: the reference types apply; /etc/passwd may carry the
# refpolicy etc_t or the Fedora/CentOS passwd_file_t.
case_labels_fallback() {
    new_case labels_fallback
    selinux_image enforcing
    rm -f "$CASE_DIR/bin/matchpathcon"
    expect SELinux_Userspace_Validation PASS "/etc/passwd labeled system_u:object_r:etc_t:s0 (reference policy type)"
    : >"$CASE_DIR/labels"
    label /etc system_u:object_r:etc_t:s0
    label /etc/passwd system_u:object_r:passwd_file_t:s0
    label /etc/selinux/config system_u:object_r:selinux_config_t:s0
    label /usr/bin system_u:object_r:bin_t:s0
    expect SELinux_Userspace_Validation PASS "/etc/passwd labeled system_u:object_r:passwd_file_t:s0 (reference policy type)"
    sed -i 's|^/usr/bin .*|/usr/bin system_u:object_r:etc_t:s0|' "$CASE_DIR/labels"
    expect SELinux_Userspace_Validation FAIL "/usr/bin labeled system_u:object_r:etc_t:s0, expected type bin_t"
}

# A policy store newer than the kernel policyvers loads downgraded
# (libselinux load_policy.c): PASS with a policy loaded, FAIL without.
case_store_newer() {
    new_case store_newer
    selinux_image enforcing
    rm -f "$R/etc/selinux/targeted/policy/policy.33"
    policy_store 35
    expect SELinux_Config_Consistency_Validation PASS "libselinux downgraded it at load"
    rmdir "$R/sys/fs/selinux/class/file" "$R/sys/fs/selinux/class/process"
    expect SELinux_Config_Consistency_Validation FAIL "is newer than the kernel policyvers 33 and no policy is loaded"
}

# Disabled expected while a policy is in force: FAIL, not SKIP.
case_disabled_but_running() {
    new_case disabled_but_running
    selinux_image enforcing
    # shellcheck disable=SC2086
    expect SELinux_Mode_Stability FAIL "--expected-mode disabled but SELinux is enforcing" $STAB_FAST --expected-mode disabled
    etc_config disabled
    expect SELinux_Mode_Validation FAIL "Declared disabled"
    # shellcheck disable=SC2086
    expect SELinux_Mode_KPI FAIL "The image declares SELinux disabled (/etc/selinux/config SELINUX=disabled) but SELinux is enforcing" $KPI_FAST
    expect SELinux_Userspace_Validation FAIL "but SELinux is enforcing with a policy loaded"
}

# Observability: every tool run is printed with its exit status and output,
# an unparsable getenforce names what it printed, and the AVC scan prints its
# source, pattern, counted lines and summary.
case_observability() {
    new_case observability
    selinux_image enforcing
    cat >"$CASE_DIR/bin/dmesg" <<'EOF2'
#!/bin/sh
echo "[    5.100000] audit: type=1400 audit(5.1:3): avc:  denied  { read } for  pid=200 comm=\"svc\" scontext=system_u:system_r:svc_t:s0 tcontext=system_u:object_r:etc_t:s0 tclass=file permissive=0"
echo "[    6.000000] random: crng init done"
EOF2
    chmod +x "$CASE_DIR/bin/dmesg"
    expect SELinux_Mode_Validation PASS "Running: getenforce (timeout 30s)"
    expect SELinux_Mode_Validation PASS "AVC counted (rule: line contains 'avc: '): [    5.100000] audit"
    expect SELinux_Mode_Validation PASS "AVC scan summary: source=dmesg lines_read=2 collected=1 benign=0 counted=1"
    expect SELinux_Userspace_Validation PASS "Running: matchpathcon -n /etc/passwd"
    expect SELinux_Config_Consistency_Validation PASS "Running: sestatus"
    # shellcheck disable=SC2086
    expect SELinux_Mode_Stability PASS "reported=0 (after the first 1)" $STAB_FAST
    printf '#!/bin/sh\necho "getenforce: policy file unreadable" >&2\nexit 1\n' >"$CASE_DIR/bin/getenforce"
    expect SELinux_Mode_Validation FAIL "getenforce exit 1, output 'getenforce: policy file unreadable'"
    expect SELinux_Userspace_Validation FAIL "getenforce printed no SELinux mode (getenforce exit 1"
}

# getenforce answers the bounded evidence run and two loop reads, then fails
# (review probe): the loop suites FAIL quoting its exit status and output.
case_getenforce_flaky() {
    new_case getenforce_flaky
    selinux_image enforcing
    stub_getenforce_after 3 Enforcing fail
    # shellcheck disable=SC2086
    expect SELinux_Mode_Stability FAIL "getenforce exit 1, output 'getenforce: security_getenforce() failed'" --iterations 10
    rm -f "$CASE_DIR/ge.count"
    expect SELinux_Mode_Concurrency FAIL "getenforce exit 1, output 'getenforce: security_getenforce() failed'" --workers 2 --iterations 5
    rm -f "$CASE_DIR/ge.count"
    # shellcheck disable=SC2086
    expect SELinux_Mode_KPI FAIL "getenforce exit 1, output 'getenforce: security_getenforce() failed' at sample" $KPI_FAST
    # The bounded run already fails: the suites stop before the loop.
    rm -f "$CASE_DIR/ge.count"
    stub_getenforce_after 0 Enforcing fail
    # shellcheck disable=SC2086
    expect SELinux_Mode_Stability FAIL "getenforce does not report the kernel state enforcing (getenforce exit 1" $STAB_FAST
}

# getenforce absent with a policy in force: the loop suites FAIL up front.
case_getenforce_absent() {
    new_case getenforce_absent
    selinux_image enforcing
    rm -f "$CASE_DIR/bin/getenforce"
    # shellcheck disable=SC2086
    expect SELinux_Mode_Stability FAIL "getenforce not found on an image with SELinux enforcing" $STAB_FAST
    # shellcheck disable=SC2086
    expect SELinux_Mode_Concurrency FAIL "getenforce not found on an image with SELinux enforcing" $CONC_FAST
    # shellcheck disable=SC2086
    expect SELinux_Mode_KPI FAIL "getenforce not found on an image with SELinux enforcing" $KPI_FAST
}

# A policy load during the stability run moves the policy change sequence.
case_policy_reload() {
    new_case policy_reload
    selinux_image enforcing
    stub_getenforce_after 3 Enforcing reload
    expect SELinux_Mode_Stability FAIL "the policy change sequence moved from '1' to '2'" --iterations 10
    stub_getenforce Enforcing
    rm -f "$R/sys/fs/selinux/status"
    # shellcheck disable=SC2086
    expect SELinux_Mode_Stability FAIL "Cannot read the policy change sequence" $STAB_FAST
}

ALL_CASES="absent_builtin absent_nokernel absent_nopolicy enforcing permissive cmdline_permissive declared_disabled cmdline_disabled cmdline_disabled_nobootparam mode_mismatch declared_no_kernel no_policy_loaded bad_label invalid_config store_no_config labels_fallback store_newer disabled_but_running observability getenforce_flaky getenforce_absent policy_reload"
if [ $# -gt 0 ]; then
    SELECTED="$*"
else
    SELECTED=$ALL_CASES
fi
for c in $SELECTED; do
    "case_$c"
done
echo "$cases_run checks, $cases_failed failed"
[ "$cases_failed" -eq 0 ]
