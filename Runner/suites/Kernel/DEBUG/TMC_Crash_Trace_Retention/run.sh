#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# TMC_Crash_Trace_Retention: DESTRUCTIVE phased suite. Debug build validation
# that a CoreSight TMC (ETF or ETR with a reserved region) keeps the trace of
# a CPU trace source (ETM/ETE) or of the STM across a panic reset:
#   arm     find a TMC that declares the "tracedata" and "metadata" regions
#           and a source routed to it, record them in --state-dir;
#   trigger enable the sink (ETR in resrv mode) and the source, keep the
#           source producing trace, record its trace ID and schedule
#           "echo c > /proc/sysrq-trigger" after --crash-delay seconds;
#   verify  after the reboot: /dev/crash_<sink> exists, its content is stable
#           and non-empty and carries data of the armed source's trace ID.
# The driver registers the device only when the metadata version, trace
# address and both CRCs match (is_tmc_crashdata_valid), so the device itself
# proves the metadata CRC; a "CRC mismatch" kernel line is a FAIL.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/coresight_common.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_tmc_crash.sh"

TESTNAME="TMC_Crash_Trace_Retention"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
PHASE="auto"
KIND="etm"
STATE_DIR=""
CS_ROOT="/sys/bus/coresight/devices"
DEV_DIR="/dev"
SYSRQ_FILE="/proc/sysrq-trigger"
SYSRQ_CTL="/proc/sys/kernel/sysrq"
PANIC_FILE="/proc/sys/kernel/panic"
BOOT_ID_FILE="/proc/sys/kernel/random/boot_id"
DL_MODE_FILE="/sys/module/qcom_scm/parameters/download_mode"
REBOOT_MODE_FILE="/sys/kernel/reboot/mode"
REBOOT_ON_ABORT=0
CRASH_DELAY=20
WINDOW=262144
SINK=""

usage() {
    cat <<EOF2
Usage: $0 [--phase arm|trigger|verify|auto] [--source-kind etm|stm]
          [--state-dir DIR] [--sink NAME] [--crash-delay SEC] [--window BYTES]
          [--reboot-on-abort] [--root DIR] [--dev-dir DIR] [--help]

DESTRUCTIVE: --phase trigger panics the target with sysrq-c. Debug build.
  --phase        arm, trigger, verify, or auto (verify after a trigger, else arm)
  --source-kind  etm: first CPU trace source (etm/ete); stm: the STM (default etm)
  --state-dir    persistent across the reset (default /var/tmp/$TESTNAME-<kind>)
  --sink NAME    use this TMC (for example tmc_etf0), default the first with regions
  --crash-delay  seconds between the trigger step returning and the panic (default $CRASH_DELAY)
  --window       bytes decoded at each end of the retained buffer (default $WINDOW, 0 = all)
  --reboot-on-abort  trigger: reboot the target after --crash-delay when the arm
                 phase did not arm or the trigger fails, so a job that waits for
                 the login and runs --phase verify reports the reason
  --root, --dev-dir  CoreSight sysfs root and /dev directory (host tests)
The trigger turns the qcom_scm download mode off and asks for a warm reset, so
the panic reboots into Linux with DDR kept; verify restores both modes.
Standalone: run --phase arm, --phase trigger, and after the boot --phase verify.
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --phase|--source-kind|--state-dir|--sink|--crash-delay|--window|--root|--dev-dir|--sysrq-file|--sysrq-ctl-file|--panic-file|--boot-id-file|--download-mode-file|--reboot-mode-file)
            if [ "$#" -lt 2 ]; then
                BAD_OPT="$1 needs a value"
                break
            fi
            case "$1" in
                --phase) PHASE=$2 ;;
                --source-kind) KIND=$2 ;;
                --state-dir) STATE_DIR=$2 ;;
                --sink) SINK=$2 ;;
                --crash-delay) CRASH_DELAY=$2 ;;
                --window) WINDOW=$2 ;;
                --root) CS_ROOT=$2 ;;
                --dev-dir) DEV_DIR=$2 ;;
                --sysrq-file) SYSRQ_FILE=$2 ;;
                --sysrq-ctl-file) SYSRQ_CTL=$2 ;;
                --panic-file) PANIC_FILE=$2 ;;
                --boot-id-file) BOOT_ID_FILE=$2 ;;
                --download-mode-file) DL_MODE_FILE=$2 ;;
                --reboot-mode-file) REBOOT_MODE_FILE=$2 ;;
            esac
            shift 2
            ;;
        --reboot-on-abort)
            REBOOT_ON_ABORT=1
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            BAD_OPT="Unsupported option: $1, see --help"
            break
            ;;
    esac
done

if [ "$PHASE" != "trigger" ]; then
    test_result_init "$TESTNAME" "$RES_FILE" || exit 1
fi

# finish <PASS|FAIL|SKIP> <reason>: the trigger phase writes no result (the
# arm result was already published), the others publish the .res file. The
# arm phase also records its verdict, so a verify phase after the reset (and
# the KPI and stability suites) can report why nothing was armed.
finish() {
    if [ "$PHASE" = "trigger" ]; then
        log_info "trigger phase $1: $2"
        [ "$1" = "FAIL" ] && exit 1
        exit 0
    fi
    if [ "$PHASE" = "arm" ] && [ -n "${STATE:-}" ] && [ -d "$STATE_DIR" ]; then
        tcr_state_put "$STATE" arm_result "$1"
        tcr_state_put "$STATE" arm_reason "$2"
    fi
    test_result_finish "$1" "$2"
}

# abort_reboot <why>: with --reboot-on-abort, reboot instead of panicking.
abort_reboot() {
    [ "$REBOOT_ON_ABORT" -eq 1 ] || return 0
    log_info "--reboot-on-abort: rebooting in ${CRASH_DELAY}s without a panic ($1), log $STATE_DIR/trigger.log"
    tcr_reboot_later "$CRASH_DELAY" "$STATE_DIR/trigger.log"
}

[ -z "${BAD_OPT:-}" ] || finish FAIL "$BAD_OPT"
case "$PHASE" in
    arm|trigger|verify|auto) ;;
    *) finish FAIL "--phase must be arm, trigger, verify or auto, got '$PHASE'" ;;
esac
case "$KIND" in
    etm|stm) ;;
    *) finish FAIL "--source-kind must be etm or stm, got '$KIND'" ;;
esac
case "$CRASH_DELAY" in
    ''|*[!0-9]*) finish FAIL "--crash-delay must be a decimal number of seconds, got '$CRASH_DELAY'" ;;
esac
case "$WINDOW" in
    ''|*[!0-9]*) finish FAIL "--window must be a decimal number of bytes, got '$WINDOW'" ;;
esac
[ -n "$STATE_DIR" ] || STATE_DIR="/var/tmp/$TESTNAME-$KIND"
STATE="$STATE_DIR/state"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed cat od cksum dd tr sync; then
    finish SKIP "Image-provided utilities are unavailable (awk sed cat od cksum dd tr sync)"
fi
# Seed the wall clock once (RTC, then the kernel build time) so log and evidence
# timestamps are usable; durations and deadlines stay monotonic. The trigger phase
# does not wait for NTP, so the panic follows the arm step without extra delay.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
if [ "$PHASE" != "trigger" ]; then
    wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
fi
mkdir -p "$STATE_DIR" || finish FAIL "Cannot create --state-dir $STATE_DIR"
if [ "$PHASE" = "trigger" ]; then
    OUT_DIR="$STATE_DIR/trigger-evidence"
    mkdir -p "$OUT_DIR" || finish FAIL "Cannot create $OUT_DIR"
else
    OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
        finish FAIL "Cannot create evidence under CWD=$PWD"
fi
log_info "Test: $TESTNAME phase=$PHASE kind=$KIND state=$STATE_DIR evidence=$OUT_DIR root=$CS_ROOT dev=$DEV_DIR"
log_info "Kernel: $(uname -r 2>/dev/null), boot_id $(cat "$BOOT_ID_FILE" 2>/dev/null)"

if [ "$PHASE" = "auto" ]; then
    if [ "$(tcr_state_get "$STATE" status)" = "triggered" ]; then
        PHASE=verify
    else
        PHASE=arm
    fi
    log_info "auto selected phase $PHASE"
fi

# ---------------------------------------------------------------- arm
phase_arm() {
    rm -f "$STATE"
    if [ "$(id -u 2>/dev/null)" != "0" ]; then
        finish SKIP "Root is required for sysfs, /dev and sysrq access"
    fi
    if [ ! -d "$CS_ROOT" ]; then
        if reason=$(coresight_bus_absent_reason); then
            finish SKIP "$reason"
        fi
        finish FAIL "No CoreSight bus at $CS_ROOT: $reason"
    fi
    tcr_log_tmc_inventory "$CS_ROOT"
    nodes=$(tcr_nodes)
    if [ -z "$nodes" ]; then
        finish SKIP "No enabled arm,coresight-tmc node has memory-region-names: the tracedata and metadata reserved regions are not declared in this DT (qualcomm-linux/kernel#1779)"
    fi
    : >"$OUT_DIR/candidates.txt"
    for node in $nodes; do
        names=$(tcr_region_names "$node" | tr '\n' ',')
        if ! tcr_has_region "$node" tracedata || ! tcr_has_region "$node" metadata; then
            echo "$node: regions '$names' lack tracedata or metadata" >>"$OUT_DIR/candidates.txt"
            continue
        fi
        if ! dev=$(coresight_device_for_dt_node "$CS_ROOT" "$node"); then
            finish FAIL "TMC node $node declares tracedata and metadata but no CoreSight device is registered for it under $CS_ROOT"
        fi
        name=${dev##*/}
        if [ -n "$SINK" ] && [ "$SINK" != "$name" ]; then
            echo "$name: not the requested --sink $SINK" >>"$OUT_DIR/candidates.txt"
            continue
        fi
        if [ -r "$dev/buf_modes_available" ] && ! grep -q -i resrv "$dev/buf_modes_available"; then
            echo "$name: buf_modes_available '$(cat "$dev/buf_modes_available")' has no resrv mode" >>"$OUT_DIR/candidates.txt"
            continue
        fi
        echo "$name: node $node regions $names usable" >>"$OUT_DIR/candidates.txt"
        printf '%s %s\n' "$name" "$node" >>"$OUT_DIR/sinks.txt"
    done
    log_file_with_label_escaped CANDIDATE "$OUT_DIR/candidates.txt" 40
    if [ ! -s "$OUT_DIR/sinks.txt" ]; then
        finish SKIP "No TMC with usable crash regions: the driver lacks the reserved buffer mode or the nodes lack tracedata/metadata, see the CANDIDATE lines"
    fi
    if [ "$KIND" = "stm" ]; then
        coresight_stm_device "$CS_ROOT" >"$OUT_DIR/sources.txt" 2>/dev/null || : >"$OUT_DIR/sources.txt"
        [ -s "$OUT_DIR/sources.txt" ] && sed -i 's/$/ -/' "$OUT_DIR/sources.txt"
    else
        coresight_cpu_sources "$CS_ROOT" >"$OUT_DIR/sources.txt"
    fi
    if [ ! -s "$OUT_DIR/sources.txt" ]; then
        finish SKIP "No $KIND trace source with enable_source (the STM needs a /dev node, etm/ete a schedulable CPU) under $CS_ROOT"
    fi
    chosen=""
    busy=""
    while read -r sname snode; do
        [ -n "$sname" ] || continue
        if [ "$(cat "$CS_ROOT/$sname/enable_sink" 2>/dev/null)" != "0" ]; then
            busy="$busy $sname"
            continue
        fi
        while read -r src cpu; do
            [ -n "$src" ] || continue
            if [ "$(cat "$CS_ROOT/$src/enable_source" 2>/dev/null)" != "0" ]; then
                busy="$busy $src"
                continue
            fi
            routed=$(coresight_active_sink_for "$CS_ROOT/$src" "$sname") || routed=""
            if [ "$routed" = "$sname" ]; then
                chosen="$sname $snode $src $cpu"
                break 2
            fi
            log_info "$src does not reach $sname through the output connections"
        done <"$OUT_DIR/sources.txt"
    done <"$OUT_DIR/sinks.txt"
    if [ -z "$chosen" ]; then
        if [ -n "$busy" ]; then
            finish SKIP "Trace components already enabled by another user:$busy"
        fi
        finish SKIP "No $KIND source is routed to a TMC with crash regions ($(awk '{printf "%s ", $1}' "$OUT_DIR/sinks.txt"))"
    fi
    read -r c_sink c_node c_src c_cpu <<EOF2
$chosen
EOF2
    if ! tcr_arm_state "$STATE" "$KIND" "$c_sink" "$c_node" "$c_src" "$c_cpu" "$(cat "$BOOT_ID_FILE" 2>/dev/null)"; then
        finish FAIL "Cannot write the arm state to $STATE"
    fi
    stale=$(tcr_crash_devices "$DEV_DIR" | tr '\n' ' ')
    [ -z "$stale" ] || log_info "Retained trace devices from an earlier crash exist: $stale"
    log_info "Armed: sink $c_sink (DT $c_node) source $c_src cpu $c_cpu"
    finish PASS "Armed: $c_src -> $c_sink with crash regions, run --phase trigger (panics the target after ${CRASH_DELAY}s)"
}

# ---------------------------------------------------------------- trigger
trigger_fail() {
    tcr_state_put "$STATE" trigger_error "$1"
    coresight_activity_stop
    [ -z "${T_SRC:-}" ] || printf '0\n' >"$CS_ROOT/$T_SRC/enable_source" 2>/dev/null
    [ -z "${T_SINK:-}" ] || printf '0\n' >"$CS_ROOT/$T_SINK/enable_sink" 2>/dev/null
    tcr_warm_panic_restore "$STATE" "$DL_MODE_FILE" "$REBOOT_MODE_FILE"
    log_error "trigger failed: $1"
    abort_reboot "trigger failed"
    finish FAIL "$1"
}

phase_trigger() {
    if [ "$(tcr_state_get "$STATE" status)" != "armed" ]; then
        abort_reboot "not armed: $(tcr_state_get "$STATE" arm_reason)"
        finish SKIP "Not armed in $STATE_DIR (status '$(tcr_state_get "$STATE" status)'), nothing to crash"
    fi
    T_SINK=$(tcr_state_get "$STATE" sink)
    T_SRC=$(tcr_state_get "$STATE" source)
    T_CPU=$(tcr_state_get "$STATE" cpu)
    tcr_state_put "$STATE" trigger_error ""
    tcr_state_put "$STATE" status triggering
    [ -w "$SYSRQ_FILE" ] || trigger_fail "$SYSRQ_FILE is not writable, cannot panic the target"
    if [ -r "$SYSRQ_CTL" ]; then
        sq=$(cat "$SYSRQ_CTL" 2>/dev/null)
        log_info "$SYSRQ_CTL = '$sq'"
        case "$sq" in
            ''|*[!0-9]*) trigger_fail "$SYSRQ_CTL holds '$sq', not a number" ;;
        esac
        if [ "$sq" -ne 1 ] && [ $((sq & 8)) -eq 0 ]; then
            printf '1\n' >"$SYSRQ_CTL" 2>/dev/null || true
            sq2=$(cat "$SYSRQ_CTL" 2>/dev/null)
            log_info "$SYSRQ_CTL was $sq (debugging bit 8 missing), now '$sq2'"
            if [ "$sq2" != "1" ]; then
                trigger_fail "sysrq-c is disabled ($SYSRQ_CTL = $sq without the debugging bit 8) and cannot be enabled, the panic would not happen"
            fi
        fi
    fi
    if [ -w "$CS_ROOT/$T_SINK/buf_mode_preferred" ]; then
        printf 'resrv\n' >"$CS_ROOT/$T_SINK/buf_mode_preferred" 2>"$OUT_DIR/mode.err" ||
            trigger_fail "$T_SINK refused buf_mode_preferred=resrv: $(cat "$OUT_DIR/mode.err")"
        log_info "$T_SINK buf_mode_preferred now '$(cat "$CS_ROOT/$T_SINK/buf_mode_preferred" 2>/dev/null)'"
    fi
    printf '1\n' >"$CS_ROOT/$T_SINK/enable_sink" 2>"$OUT_DIR/sink.err" ||
        trigger_fail "enable_sink of $T_SINK failed: $(cat "$OUT_DIR/sink.err")"
    [ "$(cat "$CS_ROOT/$T_SINK/enable_sink" 2>/dev/null)" = "1" ] ||
        trigger_fail "$T_SINK/enable_sink reads back '$(cat "$CS_ROOT/$T_SINK/enable_sink" 2>/dev/null)' after writing 1"
    if ! picked=$(coresight_pick_source "$CS_ROOT" "$STATE_DIR/stm-state" "$T_SRC" "$OUT_DIR" 2>"$OUT_DIR/pick.err"); then
        trigger_fail "source $T_SRC cannot be kept producing trace: $(cat "$OUT_DIR/pick.err")"
    fi
    read -r p_name p_cpu <<EOF2
$picked
EOF2
    if ! coresight_activity_start "$p_name" "$p_cpu" "$OUT_DIR"; then
        trigger_fail "no trace activity for $p_name: $(cat "$OUT_DIR/reason.txt" 2>/dev/null)"
    fi
    printf '1\n' >"$CS_ROOT/$T_SRC/enable_source" 2>"$OUT_DIR/src.err" ||
        trigger_fail "enable_source of $T_SRC failed: $(cat "$OUT_DIR/src.err")"
    [ "$(cat "$CS_ROOT/$T_SRC/enable_source" 2>/dev/null)" = "1" ] ||
        trigger_fail "$T_SRC/enable_source reads back '$(cat "$CS_ROOT/$T_SRC/enable_source" 2>/dev/null)' after writing 1"
    sleep 2
    if ! tid=$(coresight_source_traceid "$CS_ROOT/$T_SRC"); then
        trigger_fail "$T_SRC exports no trace ID, the retained data cannot be attributed"
    fi
    tcr_state_put "$STATE" traceid "$tid"
    tcr_state_put "$STATE" crash_delay "$CRASH_DELAY"
    log_info "Tracing: $T_SRC (cpu ${T_CPU}) id $tid -> $T_SINK, sink state $(coresight_tmc_state "$CS_ROOT/$T_SINK" 2>/dev/null)"
    tcr_warm_panic_prepare "$STATE" "$DL_MODE_FILE" "$REBOOT_MODE_FILE" || trigger_fail "$TCR_WARM_REASON"
    pt=$(cat "$PANIC_FILE" 2>/dev/null)
    if [ "$pt" = "0" ]; then
        if printf '10\n' >"$PANIC_FILE" 2>/dev/null; then
            log_info "kernel.panic was 0, set to 10 so the panic reboots the target"
        else
            log_warn "kernel.panic is 0 and cannot be set, the target waits for the job's power cycle after the panic"
        fi
    fi
    tcr_state_put "$STATE" status triggered || trigger_fail "Cannot record the triggered state"
    : >"$STATE_DIR/trigger.log"
    log_info "sysrq-c in ${CRASH_DELAY}s (background), log $STATE_DIR/trigger.log"
    (
        sleep "$CRASH_DELAY"
        printf 'panic requested\n'
        printf 'c\n' >"$SYSRQ_FILE"
        printf 'sysrq write returned %s\n' "$?"
    ) </dev/null >>"$STATE_DIR/trigger.log" 2>&1 &
    finish PASS "Trace enabled and sysrq-c scheduled"
}

# ---------------------------------------------------------------- verify
phase_verify() {
    tcr_warm_panic_restore "$STATE" "$DL_MODE_FILE" "$REBOOT_MODE_FILE"
    st=$(tcr_state_get "$STATE" status)
    if [ "$st" != "triggered" ] && [ "$st" != "done" ]; then
        [ -s "$STATE_DIR/trigger.log" ] && log_file_with_label_escaped TRIGGER-LOG "$STATE_DIR/trigger.log" 20
        why=$(tcr_crash_outcome "$STATE" "$BOOT_ID_FILE")
        rc=$?
        [ "$rc" -eq 1 ] && finish SKIP "$why"
        finish FAIL "$why"
    fi
    sink=$(tcr_state_get "$STATE" sink)
    src=$(tcr_state_get "$STATE" source)
    tid=$(tcr_state_get "$STATE" traceid)
    arm_boot=$(tcr_state_get "$STATE" boot_id)
    cur_boot=$(cat "$BOOT_ID_FILE" 2>/dev/null)
    log_info "Armed boot_id $arm_boot, current $cur_boot, sink $sink, source $src, trace id $tid"
    if [ -n "$cur_boot" ] && [ "$cur_boot" = "$arm_boot" ] &&
        ! grep -q "sysrq write returned" "$STATE_DIR/trigger.log" 2>/dev/null; then
        cd_s=$(tcr_state_get "$STATE" crash_delay)
        case "$cd_s" in ''|*[!0-9]*) cd_s=$CRASH_DELAY ;; esac
        wait_max=$((cd_s + 30))
        log_info "The scheduled panic has not fired yet, waiting up to ${wait_max}s for the reset"
        w=0
        while [ "$w" -lt "$wait_max" ]; do
            grep -q "sysrq write returned" "$STATE_DIR/trigger.log" 2>/dev/null && break
            sleep 1
            w=$((w + 1))
        done
        cur_boot=$(cat "$BOOT_ID_FILE" 2>/dev/null)
    fi
    if [ -z "$cur_boot" ] || [ "$cur_boot" = "$arm_boot" ]; then
        [ -s "$STATE_DIR/trigger.log" ] && log_file_with_label_escaped TRIGGER-LOG "$STATE_DIR/trigger.log" 20
        finish FAIL "No reset happened: boot_id is unchanged ($cur_boot), trigger error '$(tcr_state_get "$STATE" trigger_error)'"
    fi
    dmesg >"$OUT_DIR/dmesg.log" 2>&1 || log_warn "dmesg is not readable"
    grep -i -E "tmc|crash|coresight" "$OUT_DIR/dmesg.log" | tail -n 30 | while IFS= read -r l; do log_info "DMESG $l"; done
    dev="$DEV_DIR/crash_$sink"
    crc_n=$(grep -c "CRC mismatch in tmc crash" "$OUT_DIR/dmesg.log" 2>/dev/null) || crc_n=0
    log_info "CRC-SCAN source=$OUT_DIR/dmesg.log window=this boot lines=$(wc -l <"$OUT_DIR/dmesg.log" | tr -d ' ') pattern='CRC mismatch in tmc crash' counted=$crc_n"
    if [ "$crc_n" -gt 0 ]; then
        finish FAIL "The driver rejected the retained data: $(grep -m 1 'CRC mismatch in tmc crash' "$OUT_DIR/dmesg.log")"
    fi
    if [ ! -e "$dev" ]; then
        finish FAIL "$dev does not exist after the crash although $sink declares the regions and was tracing: retained devices '$(tcr_crash_devices "$DEV_DIR" | tr '\n' ' ')', the metadata was not valid (version, trace address or valid flag) or the reserved memory was not preserved"
    fi
    cat "$dev" >"$OUT_DIR/retained.bin" 2>"$OUT_DIR/read.err" ||
        finish FAIL "Reading $dev failed: $(cat "$OUT_DIR/read.err")"
    size=$(wc -c <"$OUT_DIR/retained.bin" | tr -d ' ')
    log_info "$dev: $size bytes, first 32: $(od -An -tx1 -N32 "$OUT_DIR/retained.bin" | tr -s ' ' | tr '\n' ' ')"
    [ "${size:-0}" -gt 0 ] || finish FAIL "$dev is readable but empty (0 bytes), the pre-crash trace was not retained"
    nz=$(tr -d '\000' <"$OUT_DIR/retained.bin" | wc -c | tr -d ' ')
    [ "$nz" -gt 0 ] || finish FAIL "$dev holds $size bytes that are all zero"
    c1=$(cksum <"$OUT_DIR/retained.bin")
    c2=$(cksum <"$dev" 2>/dev/null)
    log_info "checksums of two reads: '$c1' '$c2'"
    [ "$c1" = "$c2" ] || finish FAIL "Two reads of $dev differ: '$c1' then '$c2', the retained buffer is not stable"
    h1=$(od -An -tx1 -N16 "$OUT_DIR/retained.bin" | tr -d ' \n')
    h2=$(dd if="$dev" bs=16 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n')
    [ "$h1" = "$h2" ] || finish FAIL "A 16 byte read of $dev returned $h2, the full read starts with $h1"
    case "$tid" in
        ''|*[!0-9]*) finish FAIL "The state has no numeric trace ID ('$tid'), the trigger phase did not record the marker" ;;
    esac
    mkdir -p "$OUT_DIR/frames" || finish FAIL "Cannot create $OUT_DIR/frames"
    cp "$OUT_DIR/retained.bin" "$OUT_DIR/frames/trace.bin"
    if [ "$(tcr_state_get "$STATE" kind)" = "etm" ]; then
        printf '%s\n' "$tid" >"$OUT_DIR/frames/traceid.txt"
        if ! msg=$(coresight_source_window_check "$OUT_DIR/frames" "$WINDOW"); then
            log_info "trace IDs in the retained data: $(tr '\n' ';' <"$OUT_DIR/frames/trace-ids.txt" 2>/dev/null)"
            finish FAIL "The retained data holds no ETM trace of id $tid with a synchronization packet: $msg"
        fi
    else
        coresight_frame_id_bytes "$OUT_DIR/frames/trace.bin" >"$OUT_DIR/frames/trace-ids.txt"
        log_info "trace IDs in the retained data: $(tr '\n' ';' <"$OUT_DIR/frames/trace-ids.txt")"
        bytes=$(coresight_id_bytes "$OUT_DIR/frames/trace-ids.txt" "$tid")
        [ "$bytes" -gt 0 ] || finish FAIL "The retained data holds no STM data for trace id $tid"
        msg="$bytes bytes for the STM trace ID $tid"
    fi
    log_info "Marker check: $msg"
    if tcr_fault_scan "$OUT_DIR/dmesg.log" "the crash retention verify"; then
        finish FAIL "Kernel fault block attributed to CoreSight/TMC in the new boot, first: $TCR_FAULT_FIRST (see KERNEL-FAULT lines)"
    fi
    tcr_state_put "$STATE" status "done"
    finish PASS "$dev retained $size bytes of $src trace across the panic: $msg, content stable, metadata accepted by the driver"
}

trap 'finish FAIL "interrupted in phase $PHASE"' HUP INT TERM

case "$PHASE" in
    arm) phase_arm ;;
    trigger) phase_trigger ;;
    verify) phase_verify ;;
esac
