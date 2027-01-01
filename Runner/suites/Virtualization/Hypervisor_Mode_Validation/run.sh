#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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
. "$TOOLS/lib_hypervisor_mode.sh"

TESTNAME="Hypervisor_Mode_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

EXPECTED_MODE="${EXPECTED_MODE:-}"
DEV_ROOT="/dev"
DT_ROOT="/proc/device-tree"
DMESG_FILE=""

usage() {
    cat <<EOF
Usage: $0 [--expected-mode kvm|gunyah] [--dev-root DIR] [--dt-root DIR] [--dmesg-file FILE]
  --expected-mode  hypervisor mode the job booted: kvm, gunyah or auto (default: \$EXPECTED_MODE,
                   unset = auto: kvm when the kernel started at EL2, gunyah when it started
                   at EL1 and /dev/gunyah exists, SKIP for an EL1 boot without it)
  --dev-root       device node directory (default /dev)
  --dt-root        device tree root (default /proc/device-tree)
  --dmesg-file     read the kernel log from FILE instead of dmesg
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --expected-mode) EXPECTED_MODE="${2:-}"; shift 2 ;;
        --dev-root) DEV_ROOT="${2:-}"; shift 2 ;;
        --dt-root) DT_ROOT="${2:-}"; shift 2 ;;
        --dmesg-file) DMESG_FILE="${2:-}"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "help requested" ;;
        *)
            usage
            log_fail "$TESTNAME FAIL - unknown option: $1"
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

log_info "-------------------Starting $TESTNAME Testcase----------------------------"
log_info "kernel='$(uname -r 2>/dev/null)' arch='$(uname -m 2>/dev/null)' expected_mode='${EXPECTED_MODE:-<unset>}' dev_root=$DEV_ROOT dt_root=$DT_ROOT"

ensure_reasonable_clock || log_warn "System clock still looks invalid; log timestamps may be wrong"
wait_for_time_sync || log_warn "System clock is not synchronized after the bounded wait"

EXPECTED_MODE=$(printf '%s' "${EXPECTED_MODE:-auto}" | tr '[:upper:]' '[:lower:]')
case "$EXPECTED_MODE" in
    kvm|gunyah|auto) ;;
    *)
        log_fail "$TESTNAME FAIL - EXPECTED_MODE='$EXPECTED_MODE' is not kvm, gunyah or auto"
        test_result_finish FAIL "invalid EXPECTED_MODE $EXPECTED_MODE"
        ;;
esac

OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"
mkdir -p "$OUT_DIR" 2>/dev/null || true
if [ -n "$DMESG_FILE" ]; then
    if [ ! -r "$DMESG_FILE" ]; then
        log_fail "$TESTNAME FAIL - dmesg file $DMESG_FILE is not readable"
        test_result_finish FAIL "dmesg file unreadable"
    fi
    log_info "run: cat $DMESG_FILE (kernel log from --dmesg-file)"
    LOG_TEXT=$(cat "$DMESG_FILE" 2>/dev/null)
else
    log_info "run: dmesg (kernel log)"
    LOG_TEXT=$(dmesg 2>/dev/null)
fi
printf '%s\n' "$LOG_TEXT" >"$OUT_DIR/kernel.log" 2>/dev/null || true

# Auto mode: the job did not name the mode, so take it from the boot exception
# level the kernel reported (hyp_mode_check(), arch/arm64/kernel/smp.c).
if [ "$EXPECTED_MODE" = "auto" ]; then
    hvmode_boot_el "$OUT_DIR/kernel.log"
    log_info "auto mode: boot exception level $HV_BOOT_EL from ${HV_BOOT_LOG_LINES:-0} kernel log line(s): ${HV_BOOT_EL_LINE:-<no hyp_mode_check line>}"
    case "$HV_BOOT_EL" in
        EL2)
            EXPECTED_MODE=kvm
            ;;
        EL1)
            if [ -c "$DEV_ROOT/kvm" ]; then
                log_fail "$TESTNAME FAIL - kernel started at EL1 ('$HV_BOOT_EL_LINE') but $DEV_ROOT/kvm is a char device: KVM claims EL2 that the resident hypervisor owns"
                test_result_finish FAIL "EL1 boot with /dev/kvm"
            fi
            if [ ! -c "$DEV_ROOT/gunyah" ]; then
                log_skip "$TESTNAME SKIP - kernel started at EL1 ('$HV_BOOT_EL_LINE'): the resident hypervisor owns EL2 and this kernel exposes no Gunyah VM-manager node $DEV_ROOT/gunyah, so the booted mode has no node to verify"
                test_result_finish SKIP "EL1 boot, no $DEV_ROOT/gunyah"
            fi
            EXPECTED_MODE=gunyah
            ;;
        mismatch)
            log_fail "$TESTNAME FAIL - CPUs started in inconsistent exception levels ('$HV_BOOT_EL_LINE')"
            test_result_finish FAIL "CPUs in inconsistent boot modes"
            ;;
        *)
            log_skip "$TESTNAME SKIP - the kernel log (${HV_BOOT_LOG_LINES:-0} line(s)) has no 'CPU: All CPU(s) started at EL' line to derive the booted mode; pass --expected-mode kvm|gunyah"
            test_result_finish SKIP "boot exception level unknown"
            ;;
    esac
    log_info "auto mode: expected mode $EXPECTED_MODE (from $HV_BOOT_EL)"
fi

# Evidence collection: each source prints what it found.
hvmode_detect "$DEV_ROOT"
BOOTED="$HVMODE"
has_kvm_node=0
has_gh_node=0
[ -c "$DEV_ROOT/kvm" ] && has_kvm_node=1
[ -c "$DEV_ROOT/gunyah" ] && has_gh_node=1
log_info "device nodes: $DEV_ROOT/kvm char=$has_kvm_node, $DEV_ROOT/gunyah char=$has_gh_node"

el2_lines=$(printf '%s\n' "$LOG_TEXT" | grep -iE 'started at EL2|kvm.*Hyp mode initialized|kvm.*(nVHE|VHE|hVHE) mode' | head -5)
gh_lines=$(printf '%s\n' "$LOG_TEXT" | grep -iE 'gunyah.*(hypervisor|registered|detected)' | head -5)
log_info "kernel log EL2/KVM lines: ${el2_lines:-<none>}"
log_info "kernel log gunyah lines: ${gh_lines:-<none>}"

dt_hyp=""
if [ -r "$DT_ROOT/hypervisor/compatible" ]; then
    dt_hyp=$(tr '\000' ' ' < "$DT_ROOT/hypervisor/compatible" 2>/dev/null)
fi
log_info "DT hypervisor compatible: ${dt_hyp:-<none>}"

# Booted mode: the device node is the deciding evidence (hvmode_detect).
log_info "booted hypervisor mode=$BOOTED expected=$EXPECTED_MODE"

if [ "$BOOTED" != "$EXPECTED_MODE" ]; then
    log_fail "$TESTNAME FAIL - booted mode '$BOOTED' differs from expected '$EXPECTED_MODE' (kvm node=$has_kvm_node gunyah node=$has_gh_node)"
    test_result_finish FAIL "booted $BOOTED expected $EXPECTED_MODE"
fi

# Cross-check the decisive node with an independent source.
case "$EXPECTED_MODE" in
    kvm)
        # /dev/kvm is registered by kvm_init() only after Hyp mode came up, so
        # the node is the verdict; the boot log line only corroborates it.
        if [ -n "$el2_lines" ]; then
            log_info "EL2 corroboration: $(printf '%s\n' "$el2_lines" | head -n 1)"
        elif [ -z "$LOG_TEXT" ]; then
            log_warn "kernel log unreadable or empty (DMESG_ACCESS_STATUS=${DMESG_ACCESS_STATUS:-unknown}); EL2 line not checked, verdict from $DEV_ROOT/kvm"
        elif printf '%s\n' "$LOG_TEXT" | grep -q 'Linux version'; then
            log_fail "$TESTNAME FAIL - $DEV_ROOT/kvm present and the kernel log is complete (has 'Linux version') but holds no EL2/Hyp-mode line"
            test_result_finish FAIL "no EL2 evidence in complete kernel log"
        else
            log_warn "kernel log has no 'Linux version' line (ring buffer wrapped); EL2 line not checked, verdict from $DEV_ROOT/kvm"
        fi
        ;;
    gunyah)
        case "$dt_hyp" in
            *gunyah*) ;;
            *)
                if [ -z "$gh_lines" ]; then
                    log_fail "$TESTNAME FAIL - /dev/gunyah present but neither the DT hypervisor compatible ('${dt_hyp:-<none>}') nor a gunyah driver registered/detected log line confirm it"
                    test_result_finish FAIL "no gunyah cross-check evidence"
                fi
                log_info "gunyah corroboration (log): $(printf '%s\n' "$gh_lines" | head -n 1)"
                ;;
        esac
        ;;
esac

log_pass "$TESTNAME PASS - booted hypervisor mode '$BOOTED' matches expected '$EXPECTED_MODE'"
test_result_finish PASS "mode $BOOTED"
