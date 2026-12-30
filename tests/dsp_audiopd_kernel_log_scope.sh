#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Regression cases for the kernel log scope used by DSP_AudioPD.
#
# Each case builds a fake remoteproc sysfs tree and a fake dmesg, then checks
# remoteproc_kernel_log_regex(), scan_dmesg_errors() with the resulting regex,
# and the fault-block filter with the regexes DSP_AudioPD/run.sh passes. ADSP
# lines must be kept and WPSS lines dropped. No target hardware is needed.
#
# Usage: tests/dsp_audiopd_kernel_log_scope.sh
# Exit status: 0 when all cases pass, 1 otherwise.

unset ROOT_DIR TOOLS __INIT_ENV_LOADED __RUN_STDOUT_ACTIVE
TESTS_DIR="$(cd "$(dirname "$0")" && pwd)" || exit 1
REPO_DIR="${TESTS_DIR%/*}"
# shellcheck disable=SC1091
. "$REPO_DIR/Runner/utils/functestlib.sh"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/audiopd-log-scope.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT
failures=0
checks=0

# check <name> <expected-rc> <command...>
check() {
    c_name="$1"
    c_want="$2"
    shift 2
    c_out=$("$@" 2>&1)
    c_rc=$?
    checks=$((checks + 1))
    if [ "$c_rc" -eq "$c_want" ]; then
        printf 'ok   %s\n' "$c_name"
    else
        printf 'FAIL %s: rc=%s want=%s out=%s\n' "$c_name" "$c_rc" "$c_want" "$c_out"
        failures=$((failures + 1))
    fi
}

# same <name> <want> <got>
same() {
    checks=$((checks + 1))
    if [ "$2" = "$3" ]; then
        printf 'ok   %s\n' "$1"
    else
        printf 'FAIL %s: got=%s want=%s\n' "$1" "$3" "$2"
        failures=$((failures + 1))
    fi
}

# contains <text> <fixed-string>
contains() {
    printf '%s\n' "$1" | grep -qF -- "$2"
}

# make_remoteproc <name> [platform-device]
make_remoteproc() {
    mkdir -p "$WORK/sys/class/remoteproc/$1"
    if [ -n "${2:-}" ]; then
        mkdir -p "$WORK/sys/devices/platform/soc@0/$2/remoteproc/$1"
        ln -sfn "$WORK/sys/devices/platform/soc@0/$2" "$WORK/sys/class/remoteproc/$1/device"
    fi
}

# Fake dmesg that prints $FAKE_DMESG, so scan_dmesg_errors runs unchanged.
mkdir -p "$WORK/bin"
cat >"$WORK/bin/dmesg" <<'EOF'
#!/bin/sh
cat "$FAKE_DMESG"
EOF
chmod +x "$WORK/bin/dmesg"
PATH="$WORK/bin:$PATH"
export PATH

# scan <name> <dmesg-file> <regex>: prints the error lines kept for regex.
scan() {
    FAKE_DMESG="$2"
    export FAKE_DMESG
    rm -rf "$WORK/out/$1"
    scan_dmesg_errors "$WORK/out/$1" "$3" 'not a crash|non-fatal' 'a^' >/dev/null 2>&1 || true
    cat "$WORK/out/$1/dmesg_errors.log"
}

make_remoteproc remoteproc0 3700000.remoteproc
make_remoteproc remoteproc1 8a00000.remoteproc
make_remoteproc remoteproc10 a300000.remoteproc
make_remoteproc remoteproc2

# remoteproc_kernel_log_regex
adsp_regex=$(remoteproc_kernel_log_regex "$WORK/sys/class/remoteproc/remoteproc0")
same "regex names the instance and its escaped platform device" \
    'remoteproc remoteproc0|[^ :]+ 3700000\.remoteproc' "$adsp_regex"
same "regex without a platform device names only the instance" \
    'remoteproc remoteproc2' "$(remoteproc_kernel_log_regex "$WORK/sys/class/remoteproc/remoteproc2")"
check "missing remoteproc path is an error" 1 remoteproc_kernel_log_regex "$WORK/sys/class/remoteproc/remoteproc9"
check "empty remoteproc path is an error" 1 remoteproc_kernel_log_regex ""

# scan_dmesg_errors with the ADSP scope, as run.sh builds it.
scope="fastrpc|$adsp_regex"
# WPSS lines from the rb3gen2 crash in LAVA job 684503.
cat >"$WORK/wpss.log" <<'EOF'
[   17.448092] qcom_q6v5_pas 8a00000.remoteproc: fatal error received: pcie_host_core.c:1635:pcierc_link_start : Link Up Event Failed 0x0
[   17.448118] remoteproc remoteproc1: crash detected in wpss: type fatal error
[   12.000003] remoteproc remoteproc10: failed to load firmware
[   12.000004] qcom_q6v5_pas 3700000xremoteproc: failed to start
EOF
same "WPSS, other instance and unescaped-dot lines are not ADSP errors" "" "$(scan wpss "$WORK/wpss.log" "$scope")"

cat >"$WORK/adsp.log" <<'EOF'
[   13.000001] qcom_q6v5_pas 8a00000.remoteproc: fatal error received: pcie_host_core.c:1635:pcierc_link_start : Link Up Event Failed 0x0
[   13.000002] qcom_q6v5_pas 3700000.remoteproc: fatal error without message
[   13.000003] remoteproc remoteproc0: crash detected in adsp: type fatal error, recovery failed
[   13.000004] qcom,fastrpc 3700000.remoteproc:glink-edge.fastrpcglink-apps-dsp.-1.-1: Error: dsp information is incorrect
[   13.000005] remoteproc remoteproc0: this is not a crash
EOF
adsp_errors=$(scan adsp "$WORK/adsp.log" "$scope")
same "ADSP device, instance and fastrpc errors are kept, WPSS and benign lines dropped" \
    "$(sed -n '2,4p' "$WORK/adsp.log")" "$adsp_errors"

# Fault blocks: the regexes and identity pattern DSP_AudioPD/run.sh uses.
# The filter reads a device name only from lines that stay in the block
# (header, CPU line, registers, stack), so the samples carry it as the task
# name on the CPU line.
# Both are read from run.sh, so the cases always use what it passes.
run_sh="$REPO_DIR/Runner/suites/Multimedia/DSP_AudioPD/run.sh"
fault_regex=$(sed -n "s/^adsp_fault_regex='\(.*\)'\$/\1/p" "$run_sh")
identity_regex=$(sed -n "s/^adsp_identity_regex='\(.*\)'\$/\1/p" "$run_sh")
same "fault regex read from run.sh" 'fastrpc|remoteproc|qcom.*pas|qcom_q6v5' "$fault_regex"
check "identity regex read from run.sh" 0 test -n "$identity_regex"
cat >"$WORK/faults.log" <<'EOF'
[   20.000001] ------------[ cut here ]------------
[   20.000002] WARNING: CPU: 2 PID: 120 at drivers/remoteproc/qcom_q6v5.c:200 q6v5_wdog_interrupt+0x40/0x80 [qcom_q6v5]
[   20.000003] CPU: 2 UID: 0 PID: 120 Comm: 8a00000.remoteproc Not tainted 6.18.0 #1
[   20.000004] Call trace:
[   20.000005]  q6v5_wdog_interrupt+0x40/0x80 [qcom_q6v5]
[   20.000006] ---[ end trace 0000000000000000 ]---
[   21.000001] WARNING: CPU: 1 PID: 130 at drivers/remoteproc/qcom_q6v5.c:200 q6v5_wdog_interrupt+0x40/0x80 [qcom_q6v5]
[   21.000002] CPU: 1 UID: 0 PID: 130 Comm: 3700000.remoteproc Not tainted 6.18.0 #1
[   21.000003] Call trace:
[   21.000004]  q6v5_wdog_interrupt+0x40/0x80 [qcom_q6v5]
[   21.000005] ---[ end trace 0000000000000000 ]---
[   22.000001] WARNING: CPU: 3 PID: 140 at drivers/remoteproc/qcom_q6v5_pas.c:300 adsp_start+0x10/0x90 [qcom_q6v5_pas]
[   22.000002] Call trace:
[   22.000003]  adsp_start+0x10/0x90 [qcom_q6v5_pas]
[   22.000004] ---[ end trace 0000000000000000 ]---
[   23.000001] WARNING: CPU: 0 PID: 150 at drivers/remoteproc/qcom_q6v5.c:200 q6v5_wdog_interrupt+0x40/0x80 [qcom_q6v5]
[   23.000002] CPU: 0 UID: 0 PID: 150 Comm: irq/150-a300000.remoteproc Not tainted 6.18.0 #1
[   23.000003] Call trace:
[   23.000004]  q6v5_wdog_interrupt+0x40/0x80 [qcom_q6v5]
[   23.000005] ---[ end trace 0000000000000000 ]---
[   24.000001] WARNING: CPU: 0 PID: 160 at drivers/remoteproc/qcom_q6v5.c:200 q6v5_wdog_interrupt+0x40/0x80 [qcom_q6v5]
[   24.000002] CPU: 0 UID: 0 PID: 160 Comm: irq/142-3700000.remoteproc Not tainted 6.18.0 #1
[   24.000003] Call trace:
[   24.000004]  q6v5_wdog_interrupt+0x40/0x80 [qcom_q6v5]
[   24.000005] ---[ end trace 0000000000000000 ]---
EOF
faults=$(kernel_log_filter_instance_faults "$WORK/faults.log" "$fault_regex" "$identity_regex" 3700000.remoteproc)
check "fault filter succeeds" 0 kernel_log_filter_instance_faults "$WORK/faults.log" "$fault_regex" "$identity_regex" 3700000.remoteproc
check "WPSS-named fault block is dropped" 1 contains "$faults" 8a00000.remoteproc
check "ADSP-named fault block is kept" 0 contains "$faults" 'Comm: 3700000.remoteproc'
check "unnamed driver fault block is kept" 0 contains "$faults" 'adsp_start+0x10'
check "hyphen-joined CDSP fault block is dropped" 1 contains "$faults" 'irq/150-a300000.remoteproc'
check "hyphen-joined ADSP fault block is kept" 0 contains "$faults" 'irq/142-3700000.remoteproc'

printf '%s checks, %s failures\n' "$checks" "$failures"
[ "$failures" -eq 0 ]
