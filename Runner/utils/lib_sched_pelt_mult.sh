#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Shared helpers of the Sched_PELT_Multiplier_* suites. Source after
# functestlib.sh and lib_sched_pelt.sh. The PELT half-life multiplier is a
# downstream kernel feature with two known interfaces: a runtime sysctl
# (/proc/sys/kernel/sched_pelt_multiplier) and, in the QLI 1.x kernel, a
# read-only boot parameter (kernel/sched/pelt.c module_param_cb with mode
# 0444 under MODULE_PARAM_PREFIX "kernel.", set by
# kernel.sched_pelt_multiplier= on the command line and read at
# /sys/module/kernel/parameters/sched_pelt_multiplier). Suites SKIP only when
# neither exists.

PMULT_SYSCTL=/proc/sys/kernel/sched_pelt_multiplier
PMULT_PARAM=/sys/module/kernel/parameters/sched_pelt_multiplier
PMULT_CMDLINE_NAME=kernel.sched_pelt_multiplier
PMULT_PATH="${PELT_MULT_PATH:-}"
PMULT_MODE=""
PMULT_RUNTIME=0
PMULT_CMDLINE=""
PMULT_CMDLINE_SET=0
PMULT_ORIG=""
PMULT_CHANGED=0
PMULT_CLIENT=""
PMULT_SYSROOT="${PELT_MULT_SYSROOT:-/sys/devices/system/cpu}"

# pmult_init <testname>
# pelt_init plus the multiplier restore in the cleanup hook.
pmult_init() {
    pelt_init "$1"
    # shellcheck disable=SC2034 # Read by test_result_finalize.
    TEST_RESULT_CLEANUP=pmult_cleanup
}

# pmult_cleanup
# Restore the tunable and the common PELT state. Return 1 on a failed restore.
pmult_cleanup() {
    pmc_rc=0
    if [ "$PMULT_CHANGED" -eq 1 ]; then
        if printf '%s\n' "$PMULT_ORIG" 2>/dev/null >"$PMULT_PATH" &&
           [ "$(cat "$PMULT_PATH" 2>/dev/null)" = "$PMULT_ORIG" ]; then
            log_info "$PMULT_PATH restored to $PMULT_ORIG"
            PMULT_CHANGED=0
        else
            log_error "could not restore $PMULT_PATH to $PMULT_ORIG (reads '$(cat "$PMULT_PATH" 2>/dev/null)')"
            pmc_rc=1
        fi
    fi
    pelt_cleanup || pmc_rc=1
    return "$pmc_rc"
}

# pmult_mode <path>
# Print the octal permission bits of <path> (empty when stat cannot read them).
pmult_mode() {
    stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null || printf '\n'
}

# pmult_detect
# Probe the runtime sysctl, then the boot parameter (or only PELT_MULT_PATH
# when set), printing each path, its mode and the command-line token. SKIP
# when none exists. Sets PMULT_PATH, PMULT_MODE, PMULT_RUNTIME (1 when the
# file mode has a write bit), PMULT_CMDLINE(_SET) and PMULT_ORIG.
pmult_detect() {
    pmd_tok=$(kernel_cmdline_param "$PMULT_CMDLINE_NAME")
    # shellcheck disable=SC2034 # PMULT_CMDLINE(_SET) are read by the suites.
    case $? in
        0) PMULT_CMDLINE_SET=1; PMULT_CMDLINE="$pmd_tok"
           log_info "cmdline: $PMULT_CMDLINE_NAME=$pmd_tok" ;;
        1) log_info "cmdline: no $PMULT_CMDLINE_NAME= token (kernel default applies)" ;;
        *) log_warn "cmdline: /proc/cmdline not readable" ;;
    esac
    if [ -n "$PMULT_PATH" ]; then
        pmd_list="$PMULT_PATH"
        log_info "probe: PELT_MULT_PATH override, only $PMULT_PATH is checked"
    else
        pmd_list="$PMULT_SYSCTL $PMULT_PARAM"
    fi
    PMULT_PATH=""
    for pmd_p in $pmd_list; do
        if [ -e "$pmd_p" ]; then
            log_info "probe: $pmd_p present, mode $(pmult_mode "$pmd_p")"
            [ -n "$PMULT_PATH" ] || PMULT_PATH="$pmd_p"
        else
            log_info "probe: $pmd_p absent"
        fi
    done
    if [ -z "$PMULT_PATH" ]; then
        if [ "$pmd_list" = "$PMULT_SYSCTL $PMULT_PARAM" ]; then
            test_result_finish SKIP "no PELT multiplier interface on kernel $(uname -r): $PMULT_SYSCTL (runtime sysctl) and $PMULT_PARAM ($PMULT_CMDLINE_NAME= boot parameter) both absent"
        fi
        test_result_finish SKIP "no PELT multiplier interface on kernel $(uname -r): $pmd_list absent"
    fi
    PMULT_MODE=$(pmult_mode "$PMULT_PATH")
    case "$PMULT_MODE" in
        *[2367]*) PMULT_RUNTIME=1 ;;
        "") [ "$PMULT_PATH" = "$PMULT_PARAM" ] || PMULT_RUNTIME=1 ;;
        *) PMULT_RUNTIME=0 ;;
    esac
    PMULT_ORIG=$(cat "$PMULT_PATH" 2>/dev/null)
    if ! is_unsigned_number "$PMULT_ORIG"; then
        test_result_finish FAIL "$PMULT_PATH exists but reads '$PMULT_ORIG' (not an integer)"
    fi
    PMULT_CLIENT="$TOOLS/sched_pelt_mult_client.py"
    [ -f "$PMULT_CLIENT" ] || test_result_finish FAIL "client missing: $PMULT_CLIENT"
    if [ "$PMULT_RUNTIME" -eq 1 ]; then
        pmd_kind="runtime writable (mode ${PMULT_MODE:-unknown})"
    else
        pmd_kind="read-only (mode ${PMULT_MODE:-unknown}), set at boot by $PMULT_CMDLINE_NAME="
    fi
    log_info "Selection: $PMULT_PATH $pmd_kind original=$PMULT_ORIG kernel=$(uname -r)"
}

# pmult_require_runtime <what>
# SKIP naming the interface and its mode when it cannot be changed at runtime.
pmult_require_runtime() {
    [ "$PMULT_RUNTIME" -eq 1 ] && return 0
    test_result_finish SKIP "$1 needs runtime multiplier switching: $PMULT_PATH is read-only (mode ${PMULT_MODE:-unknown}, set by $PMULT_CMDLINE_NAME= at boot, booted value $PMULT_ORIG), so one boot runs a single multiplier"
}

# pmult_write <value>
# Write <value> once and read back. Sets PMULT_WRC (write status), PMULT_WERR
# (error text) and PMULT_READ, and prints them. No verdict.
pmult_write() {
    PMULT_WERR=$(printf '%s\n' "$1" 2>&1 >"$PMULT_PATH")
    PMULT_WRC=$?
    PMULT_READ=$(cat "$PMULT_PATH" 2>/dev/null)
    log_info "write '$1' -> $PMULT_PATH rc=$PMULT_WRC readback=$PMULT_READ${PMULT_WERR:+ err=$PMULT_WERR}"
}

# pmult_set <value>
# Write and read back. Return 0 when the readback equals the value. On a
# read-only interface nothing is written: return 0 only when the booted value
# already equals <value>.
pmult_set() {
    pms_want="$1"
    if [ "$PMULT_RUNTIME" -ne 1 ]; then
        PMULT_READ=$(cat "$PMULT_PATH" 2>/dev/null)
        log_info "no write: $PMULT_PATH is read-only (mode ${PMULT_MODE:-unknown}), reads $PMULT_READ, wanted $pms_want"
        [ "$PMULT_READ" = "$pms_want" ]
        return
    fi
    PMULT_CHANGED=1
    pmult_write "$pms_want"
    [ "$PMULT_WRC" -eq 0 ] && [ "$PMULT_READ" = "$pms_want" ]
}

# pmult_cpu
# Print the CPU for the pinned workloads: the lowest-capacity usable CPU
# (first one), else the first usable CPU.
pmult_cpu() {
    pcp_best=""
    pcp_bestcap=""
    for pcp_c in $(printf '%s\n' "$PELT_CPUS" | tr ',' ' '); do
        pcp_cap=$(cat "$PMULT_SYSROOT/cpu$pcp_c/cpu_capacity" 2>/dev/null)
        is_unsigned_number "$pcp_cap" || pcp_cap=1024
        if [ -z "$pcp_best" ] || [ "$pcp_cap" -lt "$pcp_bestcap" ]; then
            pcp_best="$pcp_c"
            pcp_bestcap="$pcp_cap"
        fi
    done
    printf '%s\n' "$pcp_best"
}

# pmult_client <tag> <subcommand args...>
# Run the client into $OUT_DIR/<tag>.kv, echoing the command first.
pmult_client() {
    pmc_tag="$1"
    shift
    log_info "exec: python3 $PMULT_CLIENT --root $PMULT_SYSROOT $* (tag $pmc_tag)"
    python3 "$PMULT_CLIENT" --root "$PMULT_SYSROOT" "$@" >"$OUT_DIR/$pmc_tag.kv" 2>"$OUT_DIR/$pmc_tag.kv.err"
    pmc_crc=$?
    sed 's/^/    client: /' "$OUT_DIR/$pmc_tag.kv"
    if [ -s "$OUT_DIR/$pmc_tag.kv.err" ]; then
        sed 's/^/    client-stderr: /' "$OUT_DIR/$pmc_tag.kv.err"
    fi
    return "$pmc_crc"
}

# pmult_measure <ramp|migrate> <tag> <cpu> <timeout-ms>
# Set PMULT_MS to the measured milliseconds. Return the client code.
pmult_measure() {
    PMULT_MS=""
    case "$1" in
        ramp) pmult_client "$2" ramp --cpu "$3" --timeout-ms "$4"; pmm_rc=$?; pmm_key=ramp_ms ;;
        *) pmult_client "$2" migrate --timeout-ms "$4"; pmm_rc=$?; pmm_key=migrate_ms ;;
    esac
    [ "$pmm_rc" -eq 0 ] && PMULT_MS=$(pelt_kv "$OUT_DIR/$2.kv" "$pmm_key")
    return "$pmm_rc"
}

# pmult_series <ramp|migrate> <multiplier> <samples> <cpu> <timeout-ms>
# Set the multiplier, then take warm-up plus <samples> measurements. Sets
# PMULT_VALS (space separated ms) and PMULT_RC (0, 1 error, 3 unavailable,
# 4 multiplier not accepted). Failure reasons stay in $OUT_DIR/*.kv.
pmult_series() {
    PMULT_VALS=""
    PMULT_RC=0
    pmult_set "$2" || { PMULT_RC=4; return 4; }
    psr_i=0
    while [ "$psr_i" -le "$3" ]; do
        pmult_measure "$1" "$1-m$2-$psr_i" "$4" "$5"
        psr_rc=$?
        if [ "$psr_rc" -ne 0 ]; then
            PMULT_RC="$psr_rc"
            PMULT_FAIL_TAG="$1-m$2-$psr_i"
            return "$psr_rc"
        fi
        if [ "$psr_i" -gt 0 ]; then
            PMULT_VALS="$PMULT_VALS $PMULT_MS"
        else
            log_info "$1 multiplier=$2 warm-up sample ${PMULT_MS}ms discarded"
        fi
        psr_i=$((psr_i + 1))
    done
    return 0
}

# pmult_series_status <what>
# Record SKIP/FAIL from PMULT_RC after pmult_series. Return 0 when it was OK.
pmult_series_status() {
    case "$PMULT_RC" in
        0) return 0 ;;
        4) test_result_record FAIL "$1: multiplier not accepted (readback '$PMULT_READ')" ;;
        3) test_result_record SKIP "$1: $(pelt_kv "$OUT_DIR/$PMULT_FAIL_TAG.kv" reason)" ;;
        *) test_result_record FAIL "$1: $(pelt_kv "$OUT_DIR/$PMULT_FAIL_TAG.kv" reason)" ;;
    esac
    return 1
}

# pmult_fail_status <tag> <rc> <what>
# Record SKIP (rc 3) or FAIL with the reason the client printed for <tag>.
pmult_fail_status() {
    PMULT_FAIL_TAG="$1"
    PMULT_RC="$2"
    pmult_series_status "$3"
}

# pmult_restored
# Mark the original value as written back (nothing left for cleanup).
pmult_restored() {
    PMULT_CHANGED=0
}

# pmult_stats <space separated values>
# Print "median min max count" (pelt_stats on the split list).
pmult_stats() {
    # shellcheck disable=SC2086
    pelt_stats $1
}
