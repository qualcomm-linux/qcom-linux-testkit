#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Helpers for suites that reset the target through an APPS hardware watchdog
# bite and then check that the whole system came back.
#
# They build on lib_reboot_cycle.sh (arm and verify phases, state directory,
# journal, pstore) and lib_crashdump.sh (download_mode, SDI), which the
# caller sources first. The arm phase picks the watchdog, records it and the
# subsystems (subsystem_snapshot_capture) in the state directory, switches
# crash dumps off and records the bite (wdtbite_arm_pending). After the arm
# result is published, the trigger phase (wdtbite_trigger_pending) stops
# everything that feeds the watchdog, timed so that the next boot step of
# whichever job runs the definition sees the new boot (in the foreground on
# a quiet console, else detached once the step ended):
#   panic        a sysrq panic with kernel.panic=0. The panic disables
#                interrupts, so no bark is handled and only the bite resets.
#   feeder-stop  the trigger opens the watchdog, pings it and closes it
#                without the magic character: the kernel logs "watchdog did
#                not stop!", keeps it running and nobody pings it again
#                (watchdog_release in drivers/watchdog/watchdog_dev.c).
#   rt-stall     SCHED_FIFO loops on every CPU (cpu_rt_stall_start), with RT
#                throttling and the fair deadline server off, starve the
#                user space feeder while the kernel stays alive.
# qcom-wdt barks timeout - pretimeout seconds after the last ping (bark IRQ,
# pretimeout governor) and bites at timeout (drivers/watchdog/qcom-wdt.c).
# The verify phase checks the reset reason (bootstatus, pstore, the armed
# boot's journal, the time to the new boot) and the recovery of every
# recorded subsystem.
#
# Sourcing it has no side effect. Only wdtbite_trigger_pending resets the
# target.

# shellcheck disable=SC2034 # WDTBITE_* values are read by sourcing runners.
WDTBITE_REASON=""
WDTBITE_DIR=""
WDTBITE_NODE=""
WDTBITE_CONSOLE=""
WDTBITE_PANIC_FILE=/proc/sys/kernel/panic
WDTBITE_KEXEC_LOADED=/sys/kernel/kexec_crash_loaded
# Prefix of every subresult the verify helpers record, such as "Cycle 2/5"
# in a suite that bites repeatedly.
WDTBITE_LABEL=""
# Kernel messages of a remote processor, PIL authentication, SCM, GLINK,
# QRTR or FastRPC that failed. A line that the armed boot logged too is
# not counted as new.
WDTBITE_KLOG_FAILURES='remoteproc.*(fail|error|crash|watchdog bite|fatal)|q6v5.*(fail|error|fatal|timed out)|qcom_q6v5_pas.*(fail|error)|qcom_scm.*(fail|error|err:)|(qcom_pil_info|mdt_loader|qcom_mdt_|PIL).*(fail|error|authentication)|Direct firmware load for .*\.(mbn|mdt|b[0-9]+) failed|glink.*(fail|error)|qrtr.*(fail|error)|fastrpc.*(fail|error)|fatal error received'

# Kernel log lines the feeder-stop trigger keeps in <state-dir>/trigger-klog.txt
# until the bite: its own mark, the "did not stop" of watchdog_release and
# the bark of the noop pretimeout governor.
WDTBITE_TRIGGER_KLOG='testkit: watchdog bite trigger|watchdog[0-9]+: watchdog did not stop|watchdog[0-9]+: pretimeout event'

# wdtbite_record <PASS|FAIL|SKIP> <message>
# test_result_record with WDTBITE_LABEL in front of the message.
wdtbite_record() {
    test_result_record "$1" "${WDTBITE_LABEL:+$WDTBITE_LABEL: }$2"
}

# wdtbite_select_watchdog <watchdogN|auto>
# Pick the watchdog to bite: the named one, else the only one registered,
# else the one PID 1 (systemd RuntimeWatchdogSec) holds. Sets WDTBITE_DIR and
# WDTBITE_NODE (watchdog_provider_node). Returns 0; 1 with WDTBITE_REASON
# when the selection is wrong or the device tree describes a watchdog that
# did not register; 2 when no watchdog is described at all, neither in the
# device tree nor by the hypervisor (gunyah-wdt).
wdtbite_select_watchdog() {
    WDTBITE_REASON=""
    WDTBITE_DIR=""
    wsw_dirs=$(watchdog_sysfs_dirs 2>/dev/null | tr '\n' ' ')
    wsw_dirs=${wsw_dirs% }
    if [ -z "$wsw_dirs" ]; then
        if wsw_nodes=$(watchdog_dt_provider_nodes 2>/dev/null); then
            WDTBITE_REASON="no watchdog is registered under /sys/class/watchdog although the device tree enables $(printf '%s\n' "$wsw_nodes" | tr '\n' ';' | sed 's/;$//') (qcom_wdt CONFIG_QCOM_WDT=$(kernel_config_state_text CONFIG_QCOM_WDT))"
            return 1
        fi
        WDTBITE_REASON="no watchdog is registered and none is described: the device tree enables no qcom,kpss-wdt, qcom,kpss-timer, qcom,scss-timer, qcom,apss-wdt-ipq* or arm,sbsa-gwdt node and the hypervisor offers no gunyah-wdt device"
        return 2
    fi
    if [ "$1" != auto ]; then
        case "$1" in
            watchdog[0-9]*) WDTBITE_DIR=/sys/class/watchdog/$1 ;;
            *)
                WDTBITE_REASON="--watchdog must be auto or a watchdogN name, got '$1'"
                return 1
                ;;
        esac
        if [ ! -d "$WDTBITE_DIR" ]; then
            WDTBITE_REASON="$1 is not registered (registered: $wsw_dirs)"
            return 1
        fi
    else
        case "$wsw_dirs" in
            *" "*)
                for wsw_dir in $wsw_dirs; do
                    wsw_node=$(watchdog_provider_node "$wsw_dir" 2>/dev/null) || continue
                    case " $(watchdog_dev_holders "${wsw_dir##*/}" "$wsw_node" 2>/dev/null) " in
                        *" 1(systemd) "*) WDTBITE_DIR=$wsw_dir; break ;;
                    esac
                done
                if [ -z "$WDTBITE_DIR" ]; then
                    WDTBITE_REASON="several watchdogs are registered ($wsw_dirs) and PID 1 holds none of them; select one with --watchdog"
                    return 1
                fi
                ;;
            *) WDTBITE_DIR=$wsw_dirs ;;
        esac
    fi
    if ! WDTBITE_NODE=$(watchdog_provider_node "$WDTBITE_DIR"); then
        WDTBITE_REASON="${WDTBITE_DIR##*/} has no character device or no readable identity"
        return 1
    fi
    return 0
}

# wdtbite_record_watchdog <sysfs-dir> <node>
# Store the watchdog the arm phase bites in the state file: wdt_name,
# wdt_node, wdt_record (watchdog_identity_record), wdt_holders and
# wdt_runtime_usec, the systemd RuntimeWatchdogUSec, and print them.
wdtbite_record_watchdog() {
    wrw_record=$(watchdog_identity_record "$1")
    wrw_holders=$(watchdog_dev_holders "${1##*/}" "$2" 2>/dev/null) || wrw_holders=none
    wrw_usec=unknown
    if systemd_manager_property_get RuntimeWatchdogUSec >/dev/null 2>&1; then
        wrw_usec=$SYSTEMD_PROPERTY_VALUE
    fi
    reboot_state_set wdt_name "${1##*/}"
    reboot_state_set wdt_node "$2"
    reboot_state_set wdt_record "$wrw_record"
    reboot_state_set wdt_holders "$wrw_holders"
    reboot_state_set wdt_runtime_usec "$wrw_usec"
    log_info "Watchdog ${1##*/} ($2): $wrw_record; holders: $wrw_holders; systemd RuntimeWatchdogUSec=$wrw_usec"
    log_info "Watchdog ${1##*/} limits: min_timeout=$(kernel_attribute_value "$1/min_timeout" 2>/dev/null) max_timeout=$(kernel_attribute_value "$1/max_timeout" 2>/dev/null) available governors: $(kernel_attribute_value "$1/pretimeout_available_governors" 2>/dev/null || printf 'none')"
}

# wdtbite_systemd_feeder <sysfs-dir> <node> <seconds>
# Make PID 1 the watchdog's feeder. When systemd already holds it, nothing
# changes. When nobody holds it and RuntimeWatchdogUSec is 0, sets the
# runtime manager property to <seconds> (systemd_manager_property_set, lost
# at the next boot, so a reset restores it), records feeder_set=1 for
# wdtbite_arm_undo and waits up to 10 s for systemd to hold it. Returns 0
# when PID 1 holds it; 1 with WDTBITE_REASON when that failed; 2 when
# another process holds it (FF04) or systemd is not running.
wdtbite_systemd_feeder() {
    wsf_name=${1##*/}
    wsf_holders=$(watchdog_dev_holders "$wsf_name" "$2" 2>/dev/null) || wsf_holders=""
    case "$wsf_holders" in
        "1(systemd)") return 0 ;;
        "") ;;
        *)
            WDTBITE_REASON="$2 is held by $wsf_holders, not by PID 1 systemd, so that process owns the watchdog and its feeding"
            return 2
            ;;
    esac
    if ! command -v systemctl >/dev/null 2>&1 || [ ! -d /run/systemd/system ]; then
        WDTBITE_REASON="nobody holds $2 and systemd is not running, so there is no system feeder to stop"
        return 2
    fi
    if ! systemd_manager_property_get RuntimeWatchdogUSec; then
        WDTBITE_REASON="nobody holds $2 and RuntimeWatchdogUSec cannot be read: $SYSTEMD_BUS_ERROR"
        return 1
    fi
    wsf_old=$SYSTEMD_PROPERTY_VALUE
    log_info "Nobody holds $2 and RuntimeWatchdogUSec=$wsf_old; setting it to ${3}s through $SYSTEMD_BUS_TOOL for this boot"
    reboot_state_set feeder_set "$wsf_old"
    if ! systemd_manager_property_set RuntimeWatchdogUSec t "$(($3 * 1000000))"; then
        WDTBITE_REASON="setting RuntimeWatchdogUSec=${3}s failed: $SYSTEMD_BUS_ERROR"
        return 1
    fi
    wsf_i=0
    while [ "$wsf_i" -lt 10 ]; do
        [ "$(watchdog_dev_holders "$wsf_name" "$2" 2>/dev/null)" != "1(systemd)" ] || return 0
        sleep 1
        wsf_i=$((wsf_i + 1))
    done
    WDTBITE_REASON="systemd accepted RuntimeWatchdogUSec=${3}s but does not hold $2 after 10 s (holders: $(watchdog_dev_holders "$wsf_name" "$2" 2>/dev/null || printf 'none'))"
    return 1
}

# wdtbite_kdump_disable
# Unload a loaded crash kernel (/sys/kernel/kexec_crash_loaded 1) with
# "kexec -p -u", because a panic would boot it instead of waiting for the
# bite. Stores kdump_before (loaded, unloaded or absent). Returns 1 with
# WDTBITE_REASON when it stays loaded.
wdtbite_kdump_disable() {
    wkd_state=$(kernel_attribute_value "$WDTBITE_KEXEC_LOADED" 2>/dev/null) || wkd_state=""
    case "$wkd_state" in
        1) ;;
        0) reboot_state_set kdump_before unloaded; return 0 ;;
        *) reboot_state_set kdump_before absent; return 0 ;;
    esac
    reboot_state_set kdump_before loaded
    if command -v kexec >/dev/null 2>&1 && kexec -p -u >/dev/null 2>&1 &&
       [ "$(kernel_attribute_value "$WDTBITE_KEXEC_LOADED" 2>/dev/null)" = 0 ]; then
        log_info "Unloaded the crash kernel (kexec -p -u), so the panic waits for the bite"
        return 0
    fi
    WDTBITE_REASON="a crash kernel is loaded ($WDTBITE_KEXEC_LOADED=1) and kexec -p -u did not unload it, so a panic would boot the kdump kernel instead of waiting for the watchdog bite"
    return 1
}

# wdtbite_kdump_restore
# After a kdump_before=loaded arm, load the crash kernel again when the new
# boot did not: through a kdump service unit when one exists. Returns 0
# when the crash kernel is in the recorded state, 1 with WDTBITE_REASON
# otherwise, 2 when the arm did not change it.
wdtbite_kdump_restore() {
    [ "$(reboot_state_get kdump_before || true)" = loaded ] || return 2
    [ "$(kernel_attribute_value "$WDTBITE_KEXEC_LOADED" 2>/dev/null)" != 1 ] || return 0
    for wkr_unit in kdump.service kdump-tools.service; do
        systemd_service_exists "$wkr_unit" 2>/dev/null || continue
        systemctl restart "$wkr_unit" >/dev/null 2>&1 || true
        [ "$(kernel_attribute_value "$WDTBITE_KEXEC_LOADED" 2>/dev/null)" != 1 ] || return 0
    done
    WDTBITE_REASON="a crash kernel was loaded before the arm phase and is not loaded now ($WDTBITE_KEXEC_LOADED=$(kernel_attribute_value "$WDTBITE_KEXEC_LOADED" 2>/dev/null)), and no kdump service reloaded it"
    return 1
}

# wdtbite_klog_failures <output-file>
# Save this boot's kernel log lines that match WDTBITE_KLOG_FAILURES, without
# their timestamps, sorted and unique, so two boots can be compared line by
# line. Returns 1 when the kernel log cannot be read.
wdtbite_klog_failures() {
    wkf_log="$1.raw"
    kernel_boot_log_capture "$wkf_log" >/dev/null 2>&1 || true
    if [ ! -s "$wkf_log" ]; then
        rm -f "$wkf_log"
        : >"$1"
        return 1
    fi
    grep -E "$WDTBITE_KLOG_FAILURES" "$wkf_log" 2>/dev/null |
        sed 's/^\[[ 0-9.]*\] *//; s/remoteproc[0-9][0-9]*/remoteprocN/g' | sort -u >"$1"
    rm -f "$wkf_log"
    return 0
}

# wdtbite_remoteproc_settle <seconds>
# Wait up to <seconds> while a remoteproc instance is in a transitional state
# (remoteproc_transitional_instances), so the arm snapshot does not record
# a recovery in progress. Prints the instances still transitional. Returns 1
# when one is.
wdtbite_remoteproc_settle() {
    wrs_i=0
    while wrs_left=$(remoteproc_transitional_instances 2>/dev/null); do
        if [ "$wrs_i" -ge "$1" ]; then
            printf '%s\n' "$wrs_left" | tr '\n' ' '
            return 1
        fi
        sleep 1
        wrs_i=$((wrs_i + 1))
    done
    return 0
}

# wdtbite_arm_prepare <evidence-dir> <allow-sdi 0|1> <governor|-> <panic 0|1>
# The arm steps every watchdog bite suite shares, after
# wdtbite_select_watchdog: record the watchdog (wdtbite_record_watchdog) and
# the subsystems in <state-dir>/before (subsystem_snapshot_capture, with this
# boot's remoteproc/PIL/SCM failure lines), switch download_mode off and
# check the SDI state (lib_crashdump.sh), unload a crash kernel, select the
# pretimeout governor (- leaves it), set kernel.panic=0 when <panic> is 1,
# then mark the boot in the journal and take reboot_snapshot. Every change is
# recorded for wdtbite_arm_undo. Returns 0; 1 with WDTBITE_REASON when a step
# failed; 2 with WDTBITE_REASON when SDI stays at the firmware default and
# <allow-sdi> is 0: the bite would then go through the secure debug image,
# which can keep the target in RAM dump mode instead of resetting it.
wdtbite_arm_prepare() {
    wap_out=$1
    wap_before="$REBOOT_STATE_DIR/before"
    # Record a settled system: a unit that fails late in this boot must be
    # in the baseline, or the same failure after the reset counts as new.
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        wap_sys=$(run_with_timeout 120 systemctl is-system-running --wait 2>/dev/null) || true
        log_info "systemctl is-system-running before the snapshot: ${wap_sys:-no answer within 120s}"
    fi
    if ! wap_left=$(wdtbite_remoteproc_settle 60); then
        log_warn "Remote processors still in transition after 60 s, recorded as they are: $wap_left"
    fi
    wdtbite_record_watchdog "$WDTBITE_DIR" "$WDTBITE_NODE"
    if ! subsystem_snapshot_capture "$wap_before"; then
        WDTBITE_REASON="cannot write the subsystem snapshot in $wap_before"
        return 1
    fi
    wdtbite_klog_failures "$wap_before/klog-failures.txt" ||
        log_warn "This boot's kernel log cannot be read, new remoteproc/PIL/SCM failures cannot be told from old ones"
    subsystem_snapshot_log "$wap_before" "Before the bite:"
    log_info "Before the bite: $(remoteproc_state_summary)"
    if [ -s "$wap_before/klog-failures.txt" ]; then
        log_info "This boot already logged $(wc -l <"$wap_before/klog-failures.txt" | tr -d ' ') remoteproc/PIL/SCM failure lines; only new ones count after the bite:"
        sed 's/^/    /' "$wap_before/klog-failures.txt" | head -n 20
    fi

    if wap_file=$(crashdump_param_file download_mode); then
        wap_mode=$(crashdump_attr_read "$wap_file" || true)
        wap_boot=$(crashdump_mode_boot_default || printf '%s\n' "$wap_mode")
        reboot_state_set mode_before "$wap_mode"
        reboot_state_set boot_mode "$wap_boot"
        if ! crashdump_mode_set off "$wap_out" off; then
            WDTBITE_REASON="crash dump collection could not be switched off: $CRASHDUMP_REASON"
            return 1
        fi
        crashdump_sdi_state >/dev/null
        reboot_state_set sdi_state "$CRASHDUMP_SDI_STATE"
        log_info "download_mode $wap_mode -> off (boot default $wap_boot); SDI: $CRASHDUMP_SDI_STATE ($CRASHDUMP_REASON)"
        if [ "$CRASHDUMP_SDI_STATE" != disabled ] && [ "$2" != 1 ]; then
            WDTBITE_REASON="SDI stays at the firmware default: $CRASHDUMP_REASON. A watchdog bite then goes through the secure debug image and can stay in RAM dump mode instead of resetting (qualcomm-linux/kernel#1773). Boot with qcom_scm.download_mode=0, as the performance build does, or pass --allow-sdi 1 to bite anyway"
            return 2
        fi
    else
        log_info "qcom_scm has no download_mode parameter, the firmware's crash dump setting applies"
    fi
    wdtbite_kdump_disable || return 1

    if [ "$3" != - ]; then
        wap_gov_file="$WDTBITE_DIR/pretimeout_governor"
        if [ ! -e "$wap_gov_file" ]; then
            log_info "${WDTBITE_DIR##*/} has no pretimeout governor (no pretimeout), so no bark precedes the bite"
        else
            wap_gov=$(kernel_attribute_value "$wap_gov_file" 2>/dev/null) || wap_gov=""
            reboot_state_set governor_before "$wap_gov"
            if ! sysfs_attr_write "$wap_gov_file" "$3" "$wap_out/governor.err" ||
               [ "$(kernel_attribute_value "$wap_gov_file" 2>/dev/null)" != "$3" ]; then
                WDTBITE_REASON="the pretimeout governor could not be set to $3 (it is '$(kernel_attribute_value "$wap_gov_file" 2>/dev/null)': $(cat "$wap_out/governor.err" 2>/dev/null)); available: $(kernel_attribute_value "$WDTBITE_DIR/pretimeout_available_governors" 2>/dev/null)"
                return 1
            fi
            reboot_state_set governor_set "$3"
            log_info "Pretimeout governor $wap_gov -> $3"
        fi
    fi

    wap_panic=$(kernel_attribute_value "$WDTBITE_PANIC_FILE" 2>/dev/null) || wap_panic=""
    reboot_state_set panic_before "$wap_panic"
    if [ "$4" = 1 ]; then
        if ! sysfs_attr_write "$WDTBITE_PANIC_FILE" 0 "$wap_out/panic.err" ||
           [ "$(kernel_attribute_value "$WDTBITE_PANIC_FILE" 2>/dev/null)" != 0 ]; then
            WDTBITE_REASON="kernel.panic could not be set to 0 (it is '$(kernel_attribute_value "$WDTBITE_PANIC_FILE" 2>/dev/null)'), so the panic would restart the kernel instead of waiting for the bite"
            return 1
        fi
        reboot_state_set panic_set 0
        log_info "kernel.panic $wap_panic -> 0: the panicked kernel waits for the watchdog"
    fi

    reboot_mark_boot "${TESTNAME:-wdtbite}" "$REBOOT_STATE_DIR"
    case $? in
        0) log_info "Marker $(reboot_state_get marker || true) is in the $(reboot_state_get journal || true) journal" ;;
        1) log_warn "$REBOOT_REASON; pstore records are matched by their messages only" ;;
        *) log_warn "$REBOOT_REASON; the armed boot's journal cannot be read after the reset" ;;
    esac
    if ! reboot_snapshot "$wap_out"; then
        WDTBITE_REASON="cannot record the boot state in $REBOOT_STATE_FILE"
        return 1
    fi
    reboot_state_set clock_synced_arm "$(clock_is_synchronized && printf 1 || printf 0)"
    return 0
}

# wdtbite_arm_undo <evidence-dir>
# Undo what wdtbite_arm_prepare and wdtbite_systemd_feeder changed, for an
# arm phase that ends without scheduling the bite: download_mode, the
# pretimeout governor, kernel.panic, the runtime RuntimeWatchdogUSec and a
# watchdog_systemd_release hand-off. A crash kernel that was unloaded is
# reloaded through its service when one exists. Returns 1 when a value could
# not be restored.
wdtbite_arm_undo() {
    wau_rc=0
    wau_v=$(reboot_state_get mode_before || true)
    if [ -n "$wau_v" ] && ! crashdump_mode_set "$wau_v" "$1" restore; then
        log_fail "Could not restore download_mode=$wau_v: $CRASHDUMP_REASON"
        wau_rc=1
    fi
    wau_v=$(reboot_state_get governor_before || true)
    if [ -n "$(reboot_state_get governor_set || true)" ] && [ -n "$wau_v" ]; then
        if ! sysfs_attr_write "$WDTBITE_DIR/pretimeout_governor" "$wau_v" "$1/governor-restore.err"; then
            log_fail "Could not restore the pretimeout governor $wau_v: $(cat "$1/governor-restore.err" 2>/dev/null)"
            wau_rc=1
        fi
    fi
    wau_v=$(reboot_state_get panic_before || true)
    if [ -n "$(reboot_state_get panic_set || true)" ] && [ -n "$wau_v" ] &&
       ! sysfs_attr_write "$WDTBITE_PANIC_FILE" "$wau_v" /dev/null; then
        log_fail "Could not restore kernel.panic=$wau_v"
        wau_rc=1
    fi
    wau_v=$(reboot_state_get feeder_set || true)
    if [ -n "$wau_v" ] && ! systemd_manager_property_set RuntimeWatchdogUSec t "$wau_v"; then
        log_fail "Could not set RuntimeWatchdogUSec back to $wau_v: $SYSTEMD_BUS_ERROR"
        wau_rc=1
    fi
    watchdog_systemd_restore || wau_rc=1
    if [ "$(reboot_state_get kdump_before || true)" = loaded ] && ! wdtbite_kdump_restore; then
        log_fail "$WDTBITE_REASON"
        wau_rc=1
    fi
    for wau_k in mode_before governor_set panic_set feeder_set kdump_before; do
        reboot_state_set "$wau_k" "" || true
    done
    return "$wau_rc"
}

# wdtbite_arm_pending <action> <delay> [argument]...
# Record the bite that wdtbite_trigger_pending runs with wdtbite_trigger
# <state-dir> <action> <delay> [argument]... in the trigger phase of this
# boot, and trigger "watchdog bite (<action>)" for reboot_verify_load. No
# argument may contain white space. Call it last, just before the arm PASS.
# Returns 1 when the state file cannot be written.
wdtbite_arm_pending() {
    reboot_state_set bite_pending "$*" || return 1
    reboot_state_set pending_boot "$(reboot_boot_id)" || return 1
    reboot_state_set trigger "watchdog bite ($1)" || return 1
    REBOOT_TRIGGER_SCHEDULED=1
}

# wdtbite_arm_finish <PASS|FAIL|SKIP> <message> <log-file>
# reboot_arm_finish for the bite suites. An arm phase that recorded no bite
# records an orderly reboot for the trigger phase instead of the delayed
# fallback reboot of reboot_arm_finish (--fallback-reboot 1); the trigger
# phase decides whether a job needs it (wdtbite_trigger_pending).
wdtbite_arm_finish() {
    if [ "$REBOOT_TRIGGER_SCHEDULED" -eq 0 ] && [ "$REBOOT_FALLBACK" = 1 ]; then
        if wdtbite_fallback_pending; then
            REBOOT_TRIGGER_SCHEDULED=1
            log_info "No bite was armed; --phase trigger reboots the target when the job's next boot step needs a new boot (--fallback-reboot 0 disables it)"
        fi
    fi
    reboot_arm_finish "$@"
}

# wdtbite_fallback_pending
# Record the orderly reboot of wdtbite_arm_finish outside an arm phase, such
# as a verify phase that ends a multi-cycle run early. Returns 1 when the
# state file cannot be written.
wdtbite_fallback_pending() {
    reboot_state_set fallback_pending 1 || return 1
    reboot_state_set pending_boot "$(reboot_boot_id)"
}

# wdtbite_console_quiet
# Return 0 when this boot kept the kernel banner ("Linux version", a
# KERN_NOTICE line) off the console: the console log level the command line
# leaves (quiet 4, debug 10, loglevel=N, the last one wins, else 7) is 5 or
# lower. Sets WDTBITE_CONSOLE to the evidence.
wdtbite_console_quiet() {
    wcq_level=7
    wcq_why="no quiet, debug or loglevel= on the command line"
    wcq_cmdline=""
    read -r wcq_cmdline </proc/cmdline 2>/dev/null || true
    for wcq_word in $wcq_cmdline; do
        case "$wcq_word" in
            quiet) wcq_level=4; wcq_why="quiet" ;;
            debug) wcq_level=10; wcq_why="debug" ;;
            loglevel=*)
                case "${wcq_word#loglevel=}" in
                    ''|*[!0-9]*) ;;
                    *) wcq_level=${wcq_word#loglevel=}; wcq_why=$wcq_word ;;
                esac
                ;;
        esac
    done
    WDTBITE_CONSOLE="console log level $wcq_level ($wcq_why)"
    [ "$wcq_level" -le 5 ]
}

# wdtbite_trigger_detached <log-file> <action> <delay> [argument]...
# Start wdtbite_trigger in its own session. Returns 1 when setsid and nohup
# are both missing.
wdtbite_trigger_detached() {
    wtd_log=$1
    shift
    # shellcheck disable=SC2016 # Expanded by the trigger shell.
    wtd_script='. "$1/functestlib.sh" && . "$1/lib_reboot_cycle.sh" && . "$1/lib_watchdog_bite.sh" && shift && wdtbite_trigger "$@"'
    if command -v setsid >/dev/null 2>&1; then
        setsid sh -c "$wtd_script" wdtbite-trigger "$TOOLS" "$REBOOT_STATE_DIR" "$@" </dev/null >>"$wtd_log" 2>&1 &
    elif command -v nohup >/dev/null 2>&1; then
        nohup sh -c "$wtd_script" wdtbite-trigger "$TOOLS" "$REBOOT_STATE_DIR" "$@" </dev/null >>"$wtd_log" 2>&1 &
    else
        return 1
    fi
    reboot_state_set trigger_pid "$!" || true
    return 0
}

# wdtbite_trigger_pending <log-file>
# Body of --phase trigger: run the bite that a passing arm phase of this
# boot recorded (wdtbite_arm_pending), or the orderly reboot recorded
# instead (wdtbite_arm_finish, wdtbite_fallback_pending). The records are
# cleared first, so a rerun never resets twice.
# A job's next boot step waits for the kernel banner of the new boot unless
# the console is quiet (wdtbite_console_quiet); then it cannot tell the new
# boot from the shell of this one. So on a quiet console the bite runs in the
# foreground, inside this test action, and the reboot is left out because
# the next steps of the job proceed in this boot; otherwise both start
# detached, after their delay, once this step has ended.
# Returns 0 when a reset was started in the background or is not needed, 2
# when nothing is pending or the target already reset since, and 1 when the
# reset did not happen; it does not return when a foreground bite reset the
# target. WDTBITE_REASON explains every return.
wdtbite_trigger_pending() {
    wtp_bite=$(reboot_state_get bite_pending || true)
    wtp_fallback=$(reboot_state_get fallback_pending || true)
    wtp_status=$(reboot_state_get arm_status || true)
    [ "$wtp_status" = PASS ] || wtp_bite=""
    if [ -z "$wtp_bite" ] && [ "$wtp_fallback" != 1 ]; then
        WDTBITE_REASON="No bite or reboot is pending (arm phase: ${wtp_status:-no record})"
        return 2
    fi
    if [ "$(reboot_state_get pending_boot || true)" != "$(reboot_boot_id)" ]; then
        WDTBITE_REASON="The target already reset since the arm phase"
        return 2
    fi
    if ! reboot_state_set bite_pending "" || ! reboot_state_set fallback_pending ""; then
        WDTBITE_REASON="Cannot clear the pending reset in $REBOOT_STATE_FILE"
        return 1
    fi
    sync
    if wdtbite_console_quiet; then
        wtp_quiet=1
    else
        wtp_quiet=0
    fi
    log_info "Kernel banner on the console: $([ "$wtp_quiet" -eq 1 ] && printf 'no' || printf 'yes'), $WDTBITE_CONSOLE"
    if [ -z "$wtp_bite" ]; then
        if [ "$wtp_quiet" -eq 1 ]; then
            WDTBITE_REASON="No reboot needed: the job's next boot step cannot wait for a kernel banner on this quiet console and proceeds in this boot"
            return 0
        fi
        if ! reboot_schedule "$REBOOT_DELAY" reboot "$1"; then
            WDTBITE_REASON="Could not start the orderly reboot, setsid and nohup are unavailable"
            return 1
        fi
        reboot_state_set trigger fallback-reboot || true
        WDTBITE_REASON="An orderly reboot follows in ${REBOOT_DELAY}s, so the job's next boot step sees a new boot"
        return 0
    fi
    # shellcheck disable=SC2086 # Action and arguments, without white space.
    set -- "$1" $wtp_bite
    if [ "$wtp_quiet" -eq 1 ]; then
        log_info "Triggering the recorded watchdog bite in the foreground: $wtp_bite"
        shift
        wdtbite_trigger "$REBOOT_STATE_DIR" "$@"
        WDTBITE_REASON="The $1 trigger returned without a reset: $(reboot_state_get trigger_result || printf 'no trigger result')"
        return 1
    fi
    wtp_log=$1
    shift
    if ! wdtbite_trigger_detached "$wtp_log" "$@"; then
        WDTBITE_REASON="Could not start the $1 trigger, setsid and nohup are unavailable"
        return 1
    fi
    WDTBITE_REASON="The $1 trigger starts in the background and stops the feeders in ${2}s, after this step ended, so the job's next boot step sees the new boot's kernel banner"
    return 0
}

# wdtbite_trigger_mark <what>
# Record when the last feeder stops: trigger_uptime (boot time), trigger_wall
# (UTC seconds; the reset ends this boot, so only the wall clock spans it)
# and trigger_clock_synced, and write "testkit: watchdog bite trigger
# <what>" to the kernel log, then flush both to storage before the reset.
wdtbite_trigger_mark() {
    reboot_state_set trigger_uptime "$(awk '{ print $1 }' /proc/uptime 2>/dev/null)" || true
    reboot_state_set trigger_wall "$(date -u '+%s' 2>/dev/null)" || true
    reboot_state_set trigger_clock_synced "$(clock_is_synchronized && printf 1 || printf 0)" || true
    printf 'testkit: watchdog bite trigger %s\n' "$1" >/dev/kmsg 2>/dev/null || true
    journalctl --sync >/dev/null 2>&1 || true
    sync
}

# wdtbite_no_bite <seconds> <what>
# Fallback of a trigger whose target is still alive <seconds> after it
# stopped the feeders: record trigger_result "no bite ..." and reboot, so
# the verify phase runs and fails on the missing watchdog reset instead of
# the job waiting for a boot that never comes. Does not return when the
# reboot happens.
wdtbite_no_bite() {
    reboot_state_set trigger_result "no watchdog bite within ${1}s after $2" || true
    printf 'testkit: no watchdog bite within %ss after %s, rebooting\n' "$1" "$2" >/dev/kmsg 2>/dev/null || true
    sync
    if command -v systemctl >/dev/null 2>&1; then
        systemctl reboot >/dev/null 2>&1 || true
    else
        reboot >/dev/null 2>&1 || true
    fi
    sleep 90
    echo 1 >/proc/sys/kernel/sysrq 2>/dev/null
    echo b >/proc/sysrq-trigger 2>/dev/null
}

# wdtbite_trigger <state-dir> <action> <delay> [argument]...
# The trigger that wdtbite_trigger_pending runs, after <delay> seconds:
#   panic                         sysrq crash (kernel.panic=0 set by the arm);
#                                 load_pids in the state file, when set, are
#                                 checked and recorded as load_at_trigger.
#   feeder-stop <node> <timeout>  open <node>, ping, close without the magic
#                                 character; reboot when no bite comes within
#                                 2 x <timeout> + 30 s.
#   rt-stall <seconds> <prio>     cpu_rt_stall_start for <seconds>, then
#                                 restore and reboot when no bite came.
wdtbite_trigger() {
    reboot_state_init "$1" || exit 1
    wt_action=$2
    sleep "$3"
    case "$wt_action" in
        panic)
            wt_pids=$(reboot_state_get load_pids || true)
            if [ -n "$wt_pids" ]; then
                wt_alive=""
                wt_dead=""
                for wt_pid in $wt_pids; do
                    if kill -0 "$wt_pid" 2>/dev/null; then
                        wt_alive="${wt_alive:+$wt_alive }$wt_pid"
                    else
                        wt_dead="${wt_dead:+$wt_dead }$wt_pid"
                    fi
                done
                reboot_state_set load_at_trigger "alive=${wt_alive:-none} exited=${wt_dead:-none}" || true
            fi
            wdtbite_trigger_mark "panic with kernel.panic=$(cat "$WDTBITE_PANIC_FILE" 2>/dev/null)"
            echo 1 >/proc/sys/kernel/sysrq
            echo c >/proc/sysrq-trigger
            ;;
        feeder-stop)
            if ! { command exec 3>"$4"; } 2>/dev/null; then
                reboot_state_set trigger_result "could not open $4 to stop the feeder" || true
                wdtbite_no_bite 0 "a failed open of $4"
                return 1
            fi
            printf '.' >&3
            wdtbite_trigger_mark "closing $4 without the magic character"
            exec 3>&-
            # The kernel stays alive until the bite: keep its watchdog lines
            # on storage as they come, the journal may not flush them in
            # the last second before the reset.
            wt_end=$(($(get_monotonic_seconds) + $5 * 2 + 30))
            wt_seen=""
            while [ "$(get_monotonic_seconds)" -lt "$wt_end" ]; do
                wt_lines=$(dmesg 2>/dev/null | grep -E "$WDTBITE_TRIGGER_KLOG")
                if [ "$wt_lines" != "$wt_seen" ]; then
                    printf '%s\n' "$wt_lines" >"$REBOOT_STATE_DIR/trigger-klog.txt" 2>/dev/null && sync
                    wt_seen=$wt_lines
                fi
                sleep 0.2 2>/dev/null || sleep 1
            done
            wdtbite_no_bite $(($5 * 2 + 30)) "$4 was closed without the magic character"
            ;;
        rt-stall)
            wdtbite_trigger_mark "SCHED_FIFO $5 busy loops on every CPU for ${4}s"
            if ! cpu_rt_stall_start "$4" "$5"; then
                reboot_state_set trigger_result "the CPU stall did not start: $CPU_RT_STALL_REASON" || true
                wdtbite_no_bite 0 "a CPU stall that did not start"
                return 1
            fi
            reboot_state_set stall_state "$CPU_RT_STALL_FAIR_STATE" || true
            sleep "$4"
            wt_fair=$CPU_RT_STALL_FAIR_STATE
            cpu_rt_stall_stop || true
            wdtbite_no_bite "$4" "SCHED_FIFO loops on CPUs $CPU_RT_STALL_CPUS, RT throttling off, $wt_fair"
            ;;
        *)
            return 3
            ;;
    esac
}

# wdtbite_verify_watchdog <wait-seconds>
# After the reset, find the recorded watchdog by identity within
# <wait-seconds> (qcom_wdt is a module) and check that it registered again
# with the timeout, pretimeout and governor it had before the arm phase
# changed it, and that PID 1 holds it again when it did. Records PASS or FAIL.
# Sets WDTBITE_DIR to the directory found. Returns 1 when it is not found.
wdtbite_verify_watchdog() {
    wvw_rec=$(reboot_state_get wdt_record || true)
    wvw_id=$(watchdog_record_field "$wvw_rec" identity || true)
    WDTBITE_DIR=""
    wvw_i=0
    while :; do
        if wvw_dirs=$(watchdog_dir_by_identity "$wvw_id"); then
            WDTBITE_DIR=$wvw_dirs
            break
        fi
        if [ "$wvw_i" -ge "$1" ]; then
            wdtbite_record FAIL "The watchdog '$wvw_id' ($(reboot_state_get wdt_name || true) before the reset) did not register again within ${1}s; registered now: $(watchdog_sysfs_dirs 2>/dev/null | tr '\n' ' ')${wvw_dirs:+, several match: $wvw_dirs}"
            return 1
        fi
        sleep 1
        wvw_i=$((wvw_i + 1))
    done
    wvw_now=$(watchdog_identity_record "$WDTBITE_DIR")
    log_info "Watchdog after the reset: ${WDTBITE_DIR##*/} $wvw_now"
    wvw_bad=""
    for wvw_f in timeout pretimeout; do
        wvw_want=$(watchdog_record_field "$wvw_rec" "$wvw_f" || true)
        wvw_got=$(watchdog_record_field "$wvw_now" "$wvw_f" || true)
        [ "$wvw_got" = "$wvw_want" ] || wvw_bad="${wvw_bad:+$wvw_bad; }$wvw_f $wvw_got, expected $wvw_want"
    done
    wvw_want=$(reboot_state_get governor_before || true)
    [ -n "$wvw_want" ] || wvw_want=$(watchdog_record_field "$wvw_rec" governor || true)
    wvw_got=$(watchdog_record_field "$wvw_now" governor || true)
    [ "$wvw_got" = "$wvw_want" ] || wvw_bad="${wvw_bad:+$wvw_bad; }pretimeout governor $wvw_got, expected the default $wvw_want"
    if [ "$(reboot_state_get wdt_holders || true)" = "1(systemd)" ]; then
        wvw_node=$(watchdog_provider_node "$WDTBITE_DIR" 2>/dev/null) || wvw_node=""
        wvw_j=0
        wvw_h=""
        while [ "$wvw_j" -le 30 ]; do
            wvw_h=$(watchdog_dev_holders "${WDTBITE_DIR##*/}" "$wvw_node" 2>/dev/null) || wvw_h=""
            [ "$wvw_h" != "1(systemd)" ] || break
            sleep 1
            wvw_j=$((wvw_j + 1))
        done
        [ "$wvw_h" = "1(systemd)" ] || wvw_bad="${wvw_bad:+$wvw_bad; }held by ${wvw_h:-nobody}, expected PID 1 systemd as before"
        if [ -n "$(reboot_state_get feeder_set || true)" ] && systemd_manager_property_get RuntimeWatchdogUSec >/dev/null 2>&1 &&
           [ "$SYSTEMD_PROPERTY_VALUE" != "$(reboot_state_get feeder_set || true)" ]; then
            log_info "RuntimeWatchdogUSec is $SYSTEMD_PROPERTY_VALUE in this boot, the image configuration"
        fi
    fi
    if [ -n "$wvw_bad" ]; then
        wdtbite_record FAIL "The watchdog registered again as ${WDTBITE_DIR##*/} but its state differs from before the arm phase: $wvw_bad"
    else
        wdtbite_record PASS "The watchdog registered again as ${WDTBITE_DIR##*/} with timeout $(watchdog_record_field "$wvw_now" timeout), pretimeout $(watchdog_record_field "$wvw_now" pretimeout) and governor $(watchdog_record_field "$wvw_now" governor) as before, holder $(reboot_state_get wdt_holders || true)"
    fi
    return 0
}

# wdtbite_verify_cardreset
# Check that the watchdog found by wdtbite_verify_watchdog reports the
# reset as its bite (watchdog_bootstatus_cardreset). Records PASS or FAIL;
# a driver whose options lack WDIOF_CARDRESET is only logged, the reset
# reason is then judged from the other evidence.
wdtbite_verify_cardreset() {
    [ -n "$WDTBITE_DIR" ] || return 0
    wvc_got=$(watchdog_bootstatus_cardreset "$WDTBITE_DIR")
    case $? in
        0) wdtbite_record PASS "${WDTBITE_DIR##*/} reports the reset as a watchdog bite: $wvc_got has WDIOF_CARDRESET (0x20)" ;;
        1) wdtbite_record FAIL "${WDTBITE_DIR##*/} does not report a watchdog reset: expected WDIOF_CARDRESET (0x20) in bootstatus, got $wvc_got (bootstatus before the arm: $(watchdog_record_field "$(reboot_state_get wdt_record || true)" bootstatus || printf 'unknown')). The target was reset by something else, such as a lab power cycle or a kernel restart, or the driver lost the watchdog status" ;;
        *) log_info "${WDTBITE_DIR##*/} does not report its boot status ($wvc_got, WDIOF_CARDRESET not in options), the reset reason rests on the remaining evidence" ;;
    esac
}

# wdtbite_reset_seconds <boot-wall-start-file>
# Print the seconds from the trigger mark (wdtbite_trigger_mark) to the
# start of this boot, from the wall clock: trigger_wall against now minus
# /proc/uptime. Valid only when the clock was synchronized at the trigger
# and is now; returns 1 otherwise, printing why.
wdtbite_reset_seconds() {
    wrsec_t=$(reboot_state_get trigger_wall || true)
    wrsec_up=$(reboot_uptime_seconds)
    wrsec_now=$(date -u '+%s' 2>/dev/null)
    if [ "$(reboot_state_get trigger_clock_synced || true)" != 1 ]; then
        printf 'the clock was not synchronized at the trigger (trigger_wall=%s)\n' "${wrsec_t:-none}"
        return 1
    fi
    if ! clock_is_synchronized; then
        printf 'the clock is not synchronized in this boot\n'
        return 1
    fi
    for wrsec_v in "$wrsec_t" "$wrsec_up" "$wrsec_now"; do
        is_unsigned_number "$wrsec_v" || {
            printf 'a clock value is unreadable (trigger_wall=%s uptime=%s now=%s)\n' "$wrsec_t" "$wrsec_up" "$wrsec_now"
            return 1
        }
    done
    wrsec_s=$((wrsec_now - wrsec_up - wrsec_t))
    if [ "$wrsec_s" -lt 0 ]; then
        printf 'this boot started %ss before the trigger by the wall clock, which was stepped\n' "$((-wrsec_s))"
        return 1
    fi
    printf '%s\n' "$wrsec_s"
}

# wdtbite_verify_recovery <evidence-dir> <wait-seconds>
# The recovery checks every watchdog bite suite shares, recorded as PASS or
# FAIL: within <wait-seconds> after the reset (systemd boot finished,
# polled every 2 s) every remoteproc running before runs again with its
# rpmsg channels, the QRTR services and FastRPC nodes are back and no unit
# failed that had not failed before (subsystem_snapshot_regressions against
# <state-dir>/before); this boot logged no remoteproc/PIL/SCM failure line
# the armed boot did not; download_mode is back at its boot default and a
# crash kernel that was loaded is loaded again. Snapshots go to
# <evidence-dir>/after.
wdtbite_verify_recovery() {
    wvr_out=$1
    wvr_before="$REBOOT_STATE_DIR/before"
    wvr_after="$wvr_out/after"
    wvr_start=$(get_monotonic_seconds)
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        wvr_sys=$(run_with_timeout "$2" systemctl is-system-running --wait 2>/dev/null) || true
        log_info "systemctl is-system-running: ${wvr_sys:-no answer within ${2}s}"
    fi
    while :; do
        subsystem_snapshot_capture "$wvr_after" >/dev/null 2>&1
        wvr_reg=$(subsystem_snapshot_regressions "$wvr_before" "$wvr_after") && break
        [ $(($(get_monotonic_seconds) - wvr_start)) -lt "$2" ] || break
        sleep 2
    done
    wvr_secs=$(($(get_monotonic_seconds) - wvr_start))
    subsystem_snapshot_log "$wvr_before" "Expected (before the bite):"
    subsystem_snapshot_log "$wvr_after" "Seen after the reset:"
    if [ -s "$wvr_before/remoteproc.txt" ]; then
        wvr_rp=$(printf '%s\n' "$wvr_reg" | grep '^remoteproc ')
        if [ -n "$wvr_rp" ]; then
            wdtbite_record FAIL "Remote processors running before the bite are not running ${wvr_secs}s after the verify phase started: $(printf '%s\n' "$wvr_rp" | sed 's/^remoteproc //' | tr '\n' ';' | sed 's/;$//')"
            wvr_log="$wvr_out/after/kernel.log"
            kernel_boot_log_capture "$wvr_log" >/dev/null 2>&1 || true
            printf '%s\n' "$wvr_rp" | sed -n 's/^remoteproc \([^ ]*\) .*/\1/p' | while read -r wvr_name; do
                for wvr_path in /sys/class/remoteproc/remoteproc*; do
                    [ "$(kernel_attribute_value "$wvr_path/name" 2>/dev/null)" = "$wvr_name" ] || continue
                    log_info "Evidence for $wvr_name (${wvr_path##*/}):"
                    remoteproc_log_failure_evidence "$wvr_path" "$wvr_out/after/$wvr_name" "$wvr_log"
                done
            done
        else
            wdtbite_record PASS "Every remote processor running before the bite runs again: $(remoteproc_state_summary)"
        fi
        wvr_ch=$(printf '%s\n' "$wvr_reg" | grep '^rpmsg ')
        if [ -n "$wvr_ch" ]; then
            wdtbite_record FAIL "rpmsg channels the remote processors had open before the bite are missing: $(printf '%s\n' "$wvr_ch" | sed 's/^rpmsg //' | tr '\n' ';' | sed 's/;$//')"
        elif [ -s "$wvr_before/rpmsg.txt" ]; then
            wdtbite_record PASS "All $(wc -l <"$wvr_before/rpmsg.txt" | tr -d ' ') rpmsg channels of the running remote processors are open again"
        else
            log_info "No rpmsg channel was open before the bite, none is required"
        fi
    else
        log_info "No remoteproc instance was registered before the bite, the remote processor checks do not apply"
    fi
    wvr_q=$(printf '%s\n' "$wvr_reg" | grep '^qrtr ')
    if [ -n "$wvr_q" ]; then
        wdtbite_record FAIL "QRTR services registered before the bite are missing: $(printf '%s\n' "$wvr_q" | sed 's/^qrtr //' | tr '\n' ';' | sed 's/;$//')"
    elif [ "$(cat "$wvr_before/qrtr.status" 2>/dev/null)" = ok ]; then
        wdtbite_record PASS "All $(awk 'NR > 1' "$wvr_before/qrtr.txt" | wc -l | tr -d ' ') QRTR services of the armed boot are registered again (by service, version, instance and node)"
    else
        log_info "The QRTR topology was $(cat "$wvr_before/qrtr.status" 2>/dev/null) before the bite (lookup provider ${QRTR_LOOKUP_PROVIDER:-none}), QRTR services are not compared"
    fi
    wvr_f=$(printf '%s\n' "$wvr_reg" | grep '^fastrpc ')
    if [ -n "$wvr_f" ]; then
        wdtbite_record FAIL "FastRPC device nodes present before the bite are missing: $(printf '%s\n' "$wvr_f" | sed 's/^fastrpc //' | tr '\n' ';' | sed 's/;$//')"
    elif [ -s "$wvr_before/fastrpc.txt" ]; then
        wdtbite_record PASS "The FastRPC nodes are back: $(tr '\n' ' ' <"$wvr_after/fastrpc.txt")"
    fi
    wvr_u=$(printf '%s\n' "$wvr_reg" | grep '^unit ')
    if [ -n "$wvr_u" ]; then
        wdtbite_record FAIL "Units failed after the reset that had not failed before the bite: $(printf '%s\n' "$wvr_u" | sed 's/^unit //; s/ failed$//' | tr '\n' ' ')"
        # As the Canonical Dragonwing post-check: status and the last 50
        # journal lines of every newly failed unit (at most 10 units).
        printf '%s\n' "$wvr_u" | sed -n 's/^unit \(.*\) failed$/\1/p' | head -n 10 | while read -r wvr_unit; do
            systemd_service_status_log "$wvr_unit" "$wvr_out/failed-units.log" "$wvr_unit" 2>/dev/null || true
            log_info "Last 50 journal lines of $wvr_unit in this boot:"
            journalctl -b -u "$wvr_unit" -n 50 --no-pager 2>&1 | tee -a "$wvr_out/failed-units.log" | sed 's/^/    /'
        done
    elif [ "$(cat "$wvr_after/failed-units.status" 2>/dev/null)" = ok ]; then
        wdtbite_record PASS "No unit failed that had not failed before the bite ($(wc -l <"$wvr_after/failed-units.txt" | tr -d ' ') failed now, $(wc -l <"$wvr_before/failed-units.txt" | tr -d ' ') before)"
    fi

    if wdtbite_klog_failures "$wvr_out/klog-failures.txt"; then
        if [ -s "$wvr_before/klog-failures.txt" ]; then
            grep -vxF -f "$wvr_before/klog-failures.txt" "$wvr_out/klog-failures.txt" >"$wvr_out/klog-failures-new.txt" ||
                : >"$wvr_out/klog-failures-new.txt"
        else
            cp "$wvr_out/klog-failures.txt" "$wvr_out/klog-failures-new.txt"
        fi
        if [ -s "$wvr_out/klog-failures-new.txt" ]; then
            wdtbite_record FAIL "This boot logged $(wc -l <"$wvr_out/klog-failures-new.txt" | tr -d ' ') remoteproc/PIL/SCM/IPC failure lines the armed boot did not, first: $(head -n 1 "$wvr_out/klog-failures-new.txt")"
            sed 's/^/    /' "$wvr_out/klog-failures-new.txt" | head -n 30
        else
            wdtbite_record PASS "No remoteproc/PIL/SCM/IPC failure line that the armed boot did not log"
        fi
    else
        log_warn "This boot's kernel log cannot be read, new remoteproc/PIL/SCM failure lines are not checked"
    fi

    wvr_boot=$(reboot_state_get boot_mode || true)
    if [ -n "$wvr_boot" ]; then
        wvr_mode=$(crashdump_attr_read "$CRASHDUMP_PARAM_DIR/download_mode" || printf 'unreadable\n')
        if [ "$wvr_mode" = "$wvr_boot" ]; then
            wdtbite_record PASS "The new boot restored download_mode=$wvr_mode"
        else
            wdtbite_record FAIL "download_mode is $wvr_mode after the reset, expected the boot default $wvr_boot"
        fi
    fi
    wdtbite_kdump_restore
    case $? in
        0) wdtbite_record PASS "The crash kernel that was loaded before the arm phase is loaded again" ;;
        1) wdtbite_record FAIL "$WDTBITE_REASON" ;;
    esac
    wvr_p=$(reboot_state_get panic_before || true)
    wvr_pn=$(kernel_attribute_value "$WDTBITE_PANIC_FILE" 2>/dev/null) || wvr_pn=""
    if [ -n "$(reboot_state_get panic_set || true)" ] && [ "$wvr_pn" != "$wvr_p" ]; then
        wdtbite_record FAIL "kernel.panic is $wvr_pn after the reset, expected the image setting $wvr_p"
    fi
}

# wdtbite_armed_log <output-file>
# Save the armed boot's kernel log from the journal, the earlier boot whose
# log holds the arm marker (reboot_marker_boot_log). Prints its boot offset.
# Returns 1 when no journal boot holds the marker.
wdtbite_armed_log() {
    wal_marker=$(reboot_state_get marker || true)
    [ -n "$wal_marker" ] || return 1
    reboot_marker_boot_log "$wal_marker" "$1" 5
}

# wdtbite_verify_trigger
# Records FAIL when the trigger fell back to a reboot (trigger_result) or
# never marked its start (no trigger_wall): the feeders were not stopped or
# the watchdog did not bite. Returns 1 then.
wdtbite_verify_trigger() {
    wvt_res=$(reboot_state_get trigger_result || true)
    if [ -n "$wvt_res" ]; then
        wdtbite_record FAIL "The trigger reports $wvt_res; the target was rebooted by the test's fallback, not by the watchdog"
        return 1
    fi
    if [ -z "$(reboot_state_get trigger_wall || true)" ]; then
        wdtbite_record FAIL "The trigger never recorded that it stopped the feeders (no trigger_wall in $REBOOT_STATE_FILE): the target reset before the trigger ran, or the state was not flushed"
        return 1
    fi
    log_info "Trigger: $(reboot_state_get trigger || true) at uptime $(reboot_state_get trigger_uptime || true)s of the armed boot"
    return 0
}

# wdtbite_verify_reset_time <minimum-seconds>
# Check, when the wall clock spans the reset (wdtbite_reset_seconds), that
# the new boot started at least <minimum-seconds> after the trigger, the
# earliest a bite can come; a quicker reset was not the watchdog. Records
# PASS or FAIL, or logs why the time is not measurable.
wdtbite_verify_reset_time() {
    if wvrt_s=$(wdtbite_reset_seconds); then
        reboot_state_set reset_seconds "$wvrt_s" || true
        if [ "$wvrt_s" -ge "$1" ]; then
            wdtbite_record PASS "This boot started ${wvrt_s}s after the trigger, not before the earliest bite at ${1}s"
        else
            wdtbite_record FAIL "This boot started ${wvrt_s}s after the trigger, earlier than a bite can come (${1}s): the reset was not the watchdog"
        fi
    else
        reboot_state_set reset_seconds "not measurable: $wvrt_s" || true
        log_info "The time from the trigger to this boot is not measurable: $wvrt_s"
    fi
}

# wdtbite_pstore_check <evidence-dir> <expected|-> <forbidden>...
# Judge the pstore crash records of the armed boot: a dmesg record that
# holds the arm marker (or, without one, any dmesg record that names the
# expected text) must contain the fixed string <expected> and none of the
# <forbidden> strings, such as "Rebooting in", which the kernel prints only
# when it restarts by itself. With <expected> "-" no crash was expected and
# a crash record of the armed boot FAILs. A missing record is judged as
# in Panic_Warm_Reset_Pstore_Validation: no backend, a backend without a
# crash dump front end or a UEFI store that loses runtime writes is a SKIP
# of the evidence class; a backend that should have kept it FAILs.
wdtbite_pstore_check() {
    wpc_out=$1
    wpc_want=$2
    shift 2
    wpc_marker=$(reboot_state_get marker || true)
    wpc_backend=$(reboot_state_get pstore_backend || true)
    reboot_pstore_list "$wpc_out/pstore-after.txt"
    wpc_rec=""
    if [ -n "$wpc_marker" ]; then
        wpc_rec=$(reboot_pstore_find "$wpc_marker" dmesg | head -n 1) || wpc_rec=""
    fi
    if [ -z "$wpc_rec" ] && [ -z "$wpc_marker" ] && [ "$wpc_want" != - ]; then
        wpc_rec=$(reboot_pstore_find "$wpc_want" dmesg | head -n 1) || wpc_rec=""
    fi
    if [ "$wpc_want" = - ]; then
        if [ -n "$wpc_rec" ]; then
            cp "$wpc_rec" "$wpc_out/pstore-record.txt" 2>/dev/null || true
            wdtbite_record FAIL "The armed boot left a crash record $wpc_rec although no panic was expected: $(tr -d '\000' <"$wpc_rec" | grep -m 1 -E 'Kernel panic|Oops|BUG' || printf 'see pstore-record.txt')"
        else
            wdtbite_record PASS "pstore holds no crash record of the armed boot: the reset came without a kernel panic"
        fi
        return 0
    fi
    if [ -n "$wpc_rec" ]; then
        cp "$wpc_rec" "$wpc_out/pstore-record.txt" 2>/dev/null || true
        log_info "pstore record of the armed boot: $wpc_rec"
        tr -d '\000' <"$wpc_rec" | grep -E 'Kernel panic|pretimeout|Rebooting in|end Kernel panic' | sed 's/^/    /' | head -n 10
        if ! tr -d '\000' <"$wpc_rec" | grep -qF -- "$wpc_want"; then
            wdtbite_record FAIL "The pstore record $wpc_rec of the armed boot lacks '$wpc_want', see pstore-record.txt"
            return 0
        fi
        for wpc_bad in "$@"; do
            if tr -d '\000' <"$wpc_rec" | grep -qF -- "$wpc_bad"; then
                wdtbite_record FAIL "The pstore record $wpc_rec has '$wpc_bad': the kernel restarted itself, the reset was not the watchdog bite"
                return 0
            fi
        done
        wdtbite_record PASS "The pstore record of the armed boot has '$wpc_want' and no '$*': the kernel did not restart itself"
        return 0
    fi
    wpc_front=$(reboot_state_get pstore_dmesg || printf 'unknown\n')
    if [ -z "$wpc_backend" ]; then
        wdtbite_record SKIP "No pstore backend was registered in the armed boot, so it cannot keep the panic record (enable ramoops or efi_pstore); the reset reason rests on the remaining evidence"
    elif [ "${wpc_front%%:*}" = no ]; then
        wdtbite_record SKIP "The $wpc_backend pstore backend keeps no crash dumps: ${wpc_front#no: }"
    elif [ "$wpc_backend" = efi_pstore ] && [ "$(reboot_state_get efi_probe || true)" = written ]; then
        reboot_efi_probe_verify "$wpc_out"
        case $? in
            0) wdtbite_record FAIL "efi_pstore kept no record of the armed boot's panic although the UEFI variable probe written in that boot survived the reset (see qualcomm-linux/kernel#1773 for an efi_pstore panic write that hangs)" ;;
            1) wdtbite_record SKIP "The UEFI variable store does not keep runtime writes across this reset ($REBOOT_REASON), so efi_pstore cannot keep the panic record" ;;
            *) wdtbite_record SKIP "efi_pstore kept no panic record and whether the UEFI variable store keeps runtime writes across the reset cannot be told: $REBOOT_REASON" ;;
        esac
    else
        wdtbite_record FAIL "The $wpc_backend pstore backend kept no record of the armed boot's panic (looked in $REBOOT_PSTORE_DIRS, see pstore-after.txt)"
    fi
    return 0
}

# wdtbite_pstore_arm <evidence-dir>
# Record the pstore backend and whether it keeps crash dumps, for
# wdtbite_pstore_check, and with efi_pstore write the UEFI variable
# persistence probe (reboot_efi_probe_arm).
wdtbite_pstore_arm() {
    wpa_backend=$(reboot_pstore_backend "$1/boot-kernel.log" || true)
    reboot_state_set pstore_backend "$wpa_backend"
    wpa_front=unknown
    [ -z "$wpa_backend" ] || wpa_front=$(reboot_pstore_dmesg_frontend "$wpa_backend")
    reboot_state_set pstore_dmesg "$wpa_front"
    log_info "pstore backend: ${wpa_backend:-none}, crash dump records: $wpa_front, panic writer: $(reboot_pstore_panic_writer "$wpa_backend")"
    if [ "$wpa_backend" = efi_pstore ]; then
        reboot_efi_probe_arm "$1" || log_warn "No UEFI variable persistence probe: $(reboot_state_get efi_probe || true)"
    fi
}

# wdtbite_journal_expect <evidence-dir> <text>...
# Check the armed boot's kernel log after the arm marker (wdtbite_armed_log,
# saved as <evidence-dir>/armed-boot-kernel.log) together with the lines a
# feeder-stop trigger kept until the bite (<state-dir>/trigger-klog.txt),
# since the journal can lose the last second before the reset: each fixed
# string <text> must be there, and each "!<text>" must not; a "!<text>"
# needs the journal. Prints the matching lines. Records PASS or FAIL; SKIP
# when neither source holds the armed boot, because the arm phase found the
# journal volatile (journal state in the state file).
wdtbite_journal_expect() {
    wje_log="$1/armed-boot-kernel.log"
    wje_klog="$REBOOT_STATE_DIR/trigger-klog.txt"
    shift
    wje_src=""
    wje_journal=0
    : >"$wje_log.after"
    if wje_off=$(wdtbite_armed_log "$wje_log"); then
        wje_marker=$(reboot_state_get marker || true)
        awk -v m="$wje_marker" 'found || index($0, m) { found = 1; print }' "$wje_log" >"$wje_log.after"
        wje_src="journal boot -$wje_off"
        wje_journal=1
    fi
    if [ -s "$wje_klog" ]; then
        cat "$wje_klog" >>"$wje_log.after"
        wje_src="${wje_src:+$wje_src and }the lines the trigger kept until the bite"
    fi
    if [ -z "$wje_src" ]; then
        wdtbite_record SKIP "The journal holds no kernel log of the armed boot (arm phase journal: $(reboot_state_get journal || printf 'no record')), so its last messages before the bite cannot be checked"
        return 0
    fi
    log_info "Armed boot ($wje_src), kernel lines after the arm marker that name the watchdog, a panic or a stall:"
    grep -E 'watchdog|wdt|panic|pretimeout|rcu|soft lockup|hung_task|testkit:' "$wje_log.after" | tail -n 25 | sed 's/^/    /'
    wje_miss=""
    wje_bad=""
    for wje_t in "$@"; do
        case "$wje_t" in
            !*)
                if [ "$wje_journal" -eq 0 ]; then
                    log_info "Not checked without the armed boot's journal: no '${wje_t#!}'"
                elif grep -qF -- "${wje_t#!}" "$wje_log.after"; then
                    wje_bad="${wje_bad:+$wje_bad; }$(grep -F -m 1 -- "${wje_t#!}" "$wje_log.after")"
                fi
                ;;
            *)
                grep -qF -- "$wje_t" "$wje_log.after" || wje_miss="${wje_miss:+$wje_miss; }'$wje_t'"
                ;;
        esac
    done
    if [ -n "$wje_miss" ] || [ -n "$wje_bad" ]; then
        wdtbite_record FAIL "The armed boot's kernel log after the arm marker ($wje_src) ${wje_miss:+lacks $wje_miss}${wje_miss:+${wje_bad:+ and }}${wje_bad:+has unexpected $wje_bad}, see armed-boot-kernel.log"
    else
        wje_none=""
        [ "$wje_journal" -eq 0 ] || wje_none="and none of $(printf '%s\n' "$@" | sed -n 's/^!\(.*\)/'"'"'\1'"'"'/p' | tr '\n' ' ')"
        wdtbite_record PASS "The armed boot's kernel log ($wje_src) has $(printf '%s\n' "$@" | grep -v '^!' | sed "s/.*/'&'/" | tr '\n' ' ')$wje_none"
    fi
    return 0
}

# wdtbite_pstore_console_expect <text>
# When pstore kept a console record of the armed boot (a console-<backend>
# record holding the arm marker, as ramoops keeps with a console zone),
# require the fixed string <text> in it: the kernel printed it before the
# bite although user space could not log it. Records PASS or FAIL; without
# such a record it only logs that the text was visible on the serial
# console alone.
wdtbite_pstore_console_expect() {
    wpce_marker=$(reboot_state_get marker || true)
    wpce_rec=""
    [ -z "$wpce_marker" ] || wpce_rec=$(reboot_pstore_find "$wpce_marker" console | head -n 1) || wpce_rec=""
    if [ -z "$wpce_rec" ]; then
        log_info "No pstore console record kept the armed boot's console (backend $(reboot_state_get pstore_backend || printf 'none')), so '$1' was visible only on the serial console of the armed boot"
        return 0
    fi
    if tr -d '\000' <"$wpce_rec" | grep -qF -- "$1"; then
        wdtbite_record PASS "The pstore console record $wpce_rec of the armed boot has '$1': $(tr -d '\000' <"$wpce_rec" | grep -F -m 1 -- "$1")"
    else
        wdtbite_record FAIL "The pstore console record $wpce_rec of the armed boot lacks '$1'; its last lines:"
        tr -d '\000' <"$wpce_rec" | tail -n 10 | sed 's/^/    /'
    fi
}

# wdtbite_load_start <scratch-dir> <seconds> <vm-percent> <io-mib>
# Start detached CPU, memory and I/O load for a bite under load, each worker
# in its own session so it outlives the arm phase, ending by itself after
# <seconds>: stress-ng when the image ships it (one --cpu worker per online
# CPU, two --vm workers of <vm-percent> % of memory each, one --hdd worker
# writing <io-mib> MiB in <scratch-dir>), else shell busy loops per CPU and
# a dd write loop in <scratch-dir>, without memory load. Appends the PIDs to
# WDTBITE_LOAD_PIDS and the workers to WDTBITE_LOAD_DESC. Logs to
# <scratch-dir>/load.log. Returns 1 when a worker did not start.
wdtbite_load_start() {
    wls_dir=$1
    mkdir -p "$wls_dir" 2>/dev/null || return 1
    wls_cpus=$(get_online_cpus | wc -l | tr -d ' ')
    wls_up=$(reboot_uptime_seconds)
    wls_end=$((wls_up + $2))
    if command -v stress-ng >/dev/null 2>&1; then
        log_info "Load: stress-ng --cpu $wls_cpus --vm 2 --vm-bytes $3% --hdd 1 --hdd-bytes ${4}M --temp-path $wls_dir --timeout ${2}s ($(stress-ng --version 2>/dev/null | head -n 1))"
        setsid stress-ng --cpu "$wls_cpus" --vm 2 --vm-bytes "$3%" --hdd 1 --hdd-bytes "${4}M" \
            --temp-path "$wls_dir" --timeout "${2}s" --metrics-brief </dev/null >>"$wls_dir/load.log" 2>&1 &
        WDTBITE_LOAD_PIDS="${WDTBITE_LOAD_PIDS:+$WDTBITE_LOAD_PIDS }$!"
        WDTBITE_LOAD_DESC="${WDTBITE_LOAD_DESC:+$WDTBITE_LOAD_DESC, }stress-ng cpu x$wls_cpus vm x2 ($3%) hdd ${4}MiB"
    else
        log_info "Load: stress-ng is not installed; $wls_cpus shell busy loops and a dd write loop of ${4} MiB, no memory load"
        for wls_cpu in $(get_online_cpus); do
            # shellcheck disable=SC2016 # Expanded by the loop shell.
            setsid sh -c 'while read -r up _ </proc/uptime && [ "${up%%.*}" -lt "$1" ]; do :; done' cpu-load "$wls_end" \
                </dev/null >/dev/null 2>&1 &
            WDTBITE_LOAD_PIDS="${WDTBITE_LOAD_PIDS:+$WDTBITE_LOAD_PIDS }$!"
        done
        # shellcheck disable=SC2016 # Expanded by the loop shell.
        setsid sh -c 'while read -r up _ </proc/uptime && [ "${up%%.*}" -lt "$1" ]; do
                dd if=/dev/zero of="$2/io-load.bin" bs=1M count="$3" conv=fsync 2>/dev/null; done; rm -f "$2/io-load.bin"' \
            io-load "$wls_end" "$wls_dir" "$4" </dev/null >>"$wls_dir/load.log" 2>&1 &
        WDTBITE_LOAD_PIDS="${WDTBITE_LOAD_PIDS:+$WDTBITE_LOAD_PIDS }$!"
        WDTBITE_LOAD_DESC="${WDTBITE_LOAD_DESC:+$WDTBITE_LOAD_DESC, }shell cpu x$wls_cpus, dd ${4}MiB"
    fi
    sleep 2
    for wls_pid in $WDTBITE_LOAD_PIDS; do
        kill -0 "$wls_pid" 2>/dev/null && continue
        WDTBITE_REASON="the load worker $wls_pid exited at once, see $wls_dir/load.log: $(tail -n 3 "$wls_dir/load.log" 2>/dev/null | tr '\n' ' ')"
        return 1
    done
    return 0
}

# wdtbite_load_stop
# Stop every worker in WDTBITE_LOAD_PIDS, for an arm phase that does not
# bite. Safe to call twice.
wdtbite_load_stop() {
    for wlst_pid in ${WDTBITE_LOAD_PIDS:-}; do
        kill "$wlst_pid" 2>/dev/null || true
        pkill -P "$wlst_pid" 2>/dev/null || true
    done
    WDTBITE_LOAD_PIDS=""
}

# wdtbite_verify_load
# Check the load_at_trigger record of the panic trigger: every load worker
# was still running when the kernel was stopped. Records PASS or FAIL.
wdtbite_verify_load() {
    wvl=$(reboot_state_get load_at_trigger || true)
    if [ -z "$wvl" ]; then
        wdtbite_record FAIL "The trigger recorded no load state before the panic (load workers: $(reboot_state_get load_desc || printf 'none'))"
        return 0
    fi
    case "$wvl" in
        *"exited=none"*) wdtbite_record PASS "The load ran when the kernel was stopped: $(reboot_state_get load_desc || true) ($wvl)" ;;
        *) wdtbite_record FAIL "Load workers had exited before the panic: $wvl ($(reboot_state_get load_desc || true)); the bite did not happen under the requested load" ;;
    esac
}

# First line of the boot timeline unit, so only a unit testkit wrote is
# removed.
WDTBITE_TIMELINE_HEADER="# Created by qcom-linux-testkit watchdog bite timing, removed by its verify phase."
WDTBITE_TIMELINE_UNIT=testkit-wdtbite-timeline.service

# wdtbite_timeline_install <limit-seconds>
# Make the next boot sample when the subsystems recorded in
# <state-dir>/before come back: a unit, started as soon as the local
# file systems are mounted, runs wdtbite_timeline_poll until everything is
# back or the boot is <limit-seconds> old. The unit goes to
# REBOOT_JOURNAL_UNIT_DIR with WDTBITE_TIMELINE_HEADER as its first line and
# is removed by wdtbite_timeline_remove. Stores timeline_unit. Returns 1
# with WDTBITE_REASON when it cannot be installed.
wdtbite_timeline_install() {
    wti_unit="$REBOOT_JOURNAL_UNIT_DIR/$WDTBITE_TIMELINE_UNIT"
    wti_script="$REBOOT_STATE_DIR/timeline.sh"
    if ! command -v systemctl >/dev/null 2>&1 || [ ! -d /run/systemd/system ]; then
        WDTBITE_REASON="systemd is not running, so no unit can sample the next boot"
        return 1
    fi
    case "$REBOOT_STATE_DIR$TOOLS" in
        *[!A-Za-z0-9/._-]*)
            WDTBITE_REASON="the state directory $REBOOT_STATE_DIR or $TOOLS has characters a unit file cannot hold"
            return 1
            ;;
    esac
    if [ -e "$wti_unit" ] && [ "$(head -n 1 "$wti_unit" 2>/dev/null)" != "$WDTBITE_TIMELINE_HEADER" ]; then
        WDTBITE_REASON="$wti_unit exists and testkit did not write it"
        return 1
    fi
    rm -f "$REBOOT_STATE_DIR/timeline.txt"
    # shellcheck disable=SC2016 # Expanded by the timeline script.
    if ! printf '#!/bin/sh\nTOOLS=%s\n. "$TOOLS/functestlib.sh" && . "$TOOLS/lib_reboot_cycle.sh" && . "$TOOLS/lib_watchdog_bite.sh" && wdtbite_timeline_poll %s %s\n' \
            "$TOOLS" "$REBOOT_STATE_DIR" "$1" >"$wti_script" 2>/dev/null ||
       ! mkdir -p "$REBOOT_JOURNAL_UNIT_DIR/sysinit.target.wants" 2>/dev/null ||
       ! cat >"$wti_unit" 2>/dev/null <<EOT
$WDTBITE_TIMELINE_HEADER
[Unit]
Description=Testkit boot timeline after a watchdog bite
DefaultDependencies=no
After=local-fs.target
RequiresMountsFor=$REBOOT_STATE_DIR $TOOLS
ConditionPathExists=$wti_script

[Service]
Type=simple
ExecStart=/bin/sh $wti_script

[Install]
WantedBy=sysinit.target
EOT
    then
        WDTBITE_REASON="cannot write $wti_script or the unit $wti_unit"
        return 1
    fi
    ln -sf "../$WDTBITE_TIMELINE_UNIT" "$REBOOT_JOURNAL_UNIT_DIR/sysinit.target.wants/$WDTBITE_TIMELINE_UNIT" 2>/dev/null || true
    systemctl daemon-reload >/dev/null 2>&1 || true
    reboot_state_set timeline_unit "$wti_unit"
    if [ "$(systemctl is-enabled "$WDTBITE_TIMELINE_UNIT" 2>/dev/null)" != enabled ]; then
        WDTBITE_REASON="systemd does not report $WDTBITE_TIMELINE_UNIT enabled after writing it ($(systemctl is-enabled "$WDTBITE_TIMELINE_UNIT" 2>&1 | head -n 1))"
        wdtbite_timeline_remove
        return 1
    fi
    return 0
}

# wdtbite_timeline_remove
# Remove the unit wdtbite_timeline_install wrote, only while its first line
# is WDTBITE_TIMELINE_HEADER. Returns 1 when it stays.
wdtbite_timeline_remove() {
    wtr_unit=$(reboot_state_get timeline_unit || true)
    [ -n "$wtr_unit" ] || return 0
    reboot_state_set timeline_unit "" || true
    if [ -e "$wtr_unit" ] && [ "$(head -n 1 "$wtr_unit" 2>/dev/null)" != "$WDTBITE_TIMELINE_HEADER" ]; then
        log_warn "Left $wtr_unit in place, testkit did not write it"
        return 1
    fi
    rm -f "$REBOOT_JOURNAL_UNIT_DIR/sysinit.target.wants/${wtr_unit##*/}" "$wtr_unit" 2>/dev/null
    systemctl daemon-reload >/dev/null 2>&1 || true
    [ ! -e "$wtr_unit" ]
}

# wdtbite_timeline_poll <state-dir> <limit-seconds>
# Body of the boot timeline unit. Every 0.5 s until the boot is
# <limit-seconds> old, capture the subsystems (subsystem_snapshot_capture)
# and compare them with <state-dir>/before (subsystem_snapshot_regressions).
# Writes <state-dir>/timeline.txt: "start <uptime>", then for each item the
# first sample without its regression, "<item> <uptime> <previous-sample>",
# or "<item> timeout"; items are "remoteproc:<name>" and "rpmsg:<name>" for
# every remote processor running before (rpmsg only with channels), "qrtr"
# when the QRTR lookup worked before and "fastrpc" when it had nodes; last
# "end <uptime>". Uptimes are /proc/uptime seconds.
wdtbite_timeline_poll() {
    wtp_b="$1/before"
    wtp_out="$1/timeline.txt"
    wtp_snap="$1/timeline-snapshot"
    wtp_items=$(awk -F '|' '$3 == "running" || $3 == "attached" { print "remoteproc:" $2 }' "$wtp_b/remoteproc.txt" 2>/dev/null)
    wtp_items="$wtp_items $(awk -v procs="$wtp_b/remoteproc.txt" '
        BEGIN { while ((getline l < procs) > 0) { split(l, f, "|"); if (f[3] == "running" || f[3] == "attached") up[f[1]] = f[2] } }
        ($1 in up) && !seen[$1]++ { print "rpmsg:" up[$1] }' "$wtp_b/rpmsg.txt" 2>/dev/null)"
    [ "$(cat "$wtp_b/qrtr.status" 2>/dev/null)" != ok ] || wtp_items="$wtp_items qrtr"
    [ ! -s "$wtp_b/fastrpc.txt" ] || wtp_items="$wtp_items fastrpc"
    wtp_now=$(awk '{ print $1 }' /proc/uptime)
    printf 'start %s\n' "$wtp_now" >"$wtp_out"
    wtp_prev=$wtp_now
    while [ -n "$(printf '%s' "$wtp_items" | tr -d ' \n')" ]; do
        wtp_now=$(awk '{ print $1 }' /proc/uptime)
        decimal_greater_than "$2" "$wtp_now" || break
        subsystem_snapshot_capture "$wtp_snap" 2 >/dev/null 2>&1
        wtp_reg=$(subsystem_snapshot_regressions "$wtp_b" "$wtp_snap")
        wtp_left=""
        for wtp_i in $wtp_items; do
            case "$wtp_i" in
                remoteproc:*) wtp_pat="remoteproc ${wtp_i#remoteproc:} (" ;;
                rpmsg:*) wtp_pat="rpmsg ${wtp_i#rpmsg:}:" ;;
                *) wtp_pat="$wtp_i " ;;
            esac
            if printf '%s\n' "$wtp_reg" | grep -qF -- "$wtp_pat"; then
                wtp_left="$wtp_left $wtp_i"
            else
                printf '%s %s %s\n' "$wtp_i" "$wtp_now" "$wtp_prev" >>"$wtp_out"
            fi
        done
        wtp_items=$wtp_left
        wtp_prev=$wtp_now
        sleep 0.5 2>/dev/null || sleep 1
    done
    for wtp_i in $wtp_items; do
        printf '%s timeout\n' "$wtp_i" >>"$wtp_out"
    done
    printf 'end %s\n' "$(awk '{ print $1 }' /proc/uptime)" >>"$wtp_out"
    rm -rf "$wtp_snap"
    sync
}
