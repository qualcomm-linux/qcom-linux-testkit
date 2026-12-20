#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_system.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_bootargs.sh"
TESTNAME="CPU_Boot_Online_Validation"
RES_FILE="$PWD/$TESTNAME.res"
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

PHASE=check
STATE_DIR="/var/lib/testkit/$TESTNAME"
MAXCPUS=auto
REBOOT_DELAY=20
ARG_ERROR=""
# udev rule directories in precedence order (a file in an earlier directory
# overrides or masks the same name in a later one).
: "${CPU_UDEV_RULE_DIRS:=/etc/udev/rules.d /run/udev/rules.d /usr/lib/udev/rules.d /lib/udev/rules.d}"
CPU_UDEV_RULE=""

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Validate first online transitions for CPUs excluded by maxcpus at boot.
  --phase check|arm|verify|trigger|restore
                       check (default): validate the current boot, which must
                         have maxcpus=N below the present CPU count; never
                         changes the boot configuration.
                       arm: DESTRUCTIVE, set maxcpus=N for the next boot
                         (Runner/utils/lib_bootargs.sh).
                       verify: run twice, on the maxcpus boot (require it,
                         run the check, restore the boot configuration) and on
                         the boot after it (require the baseline command
                         line, publish the verdict).
                       trigger: last step, reboot when a reboot is pending.
                       restore: undo an armed boot configuration.
  --maxcpus auto|N     Limit the arm phase sets (default auto: half the present
                         CPUs, rounded down, at least 1; N must be 1 to
                         present-1)
  --state-dir <dir>    Persistent state across reboots (default: $STATE_DIR)
  --reboot-delay <s>   Seconds between trigger returning and the reboot
                         (default: $REBOOT_DELAY)
EOF
}

# cpu_online_udev_rule
# Find an effective udev rule that writes online=1 for CPUs, so CPUs a boot
# left offline come online without this test (Red Hat systemd ships one:
# rules.d/40-redhat.rules on RHEL 9, 40-redhat-hotplug.rules on RHEL 10).
# Only a line that every CPU add event reaches counts: one with no LABEL= and
# no unconditional GOTO= before it (the Red Hat form). A line after a label
# runs only for the events a GOTO sends there (Ubuntu's 40-vm-hotadd.rules:
# Hyper-V and Xen guests); it is printed as conditional and not applied.
# Sets CPU_UDEV_RULE to the file and prints its matching lines. Returns 1
# when there is none.
cpu_online_udev_rule() {
    CPU_UDEV_RULE=""
    for cour_dir in $CPU_UDEV_RULE_DIRS; do
        for cour_file in "$cour_dir"/*.rules; do
            [ -f "$cour_file" ] || continue
            cour_name=${cour_file##*/}
            cour_eff=""
            for cour_d2 in $CPU_UDEV_RULE_DIRS; do
                if [ -e "$cour_d2/$cour_name" ] || [ -L "$cour_d2/$cour_name" ]; then
                    cour_eff="$cour_d2/$cour_name"
                    break
                fi
            done
            # Overridden or masked (a /dev/null link) by an earlier directory.
            [ "$cour_eff" = "$cour_file" ] || continue
            if awk -v f="$cour_file" '
                /^[[:space:]]*#/ { next }
                /^[[:space:]]*LABEL=/ { gated = 1; next }
                # A GOTO without a match key jumps for every event.
                /GOTO=/ && !/==|!=/ { gated = 1; next }
                index($0, "ATTR{online}=\"1\"") {
                    if (gated) {
                        print "[CPU-UDEV-RULE] conditional (after a label), not applied: " f ": " $0
                    } else {
                        found = 1
                    }
                }
                END { exit !found }
            ' "$cour_file" 2>/dev/null; then
                CPU_UDEV_RULE="$cour_file"
                log_info "udev rule that brings CPUs online: $cour_file"
                awk '!/^[[:space:]]*#/ && (index($0, "online") || index($0, "cpu")) { print "[CPU-UDEV-RULE] " $0 }' "$cour_file" 2>/dev/null
                return 0
            fi
        done
    done
    return 1
}

# parse_args <arguments>...
# Parse explicit values before accessing runtime evidence. Errors are kept in
# ARG_ERROR so the trigger phase never writes a result file.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            PHASE=help
            return 0
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            ARG_ERROR="Missing value for $1"
            return 0
        fi
        case "$2" in
            --*)
                ARG_ERROR="Missing value for $1 before option=$2"
                return 0
                ;;
        esac
        case "$1" in
            --phase) PHASE="$2" ;;
            --maxcpus) MAXCPUS="$2" ;;
            --state-dir) STATE_DIR="$2" ;;
            --reboot-delay) REBOOT_DELAY="$2" ;;
            *)
                ARG_ERROR="Unknown option=$1"
                return 0
                ;;
        esac
        shift 2
    done
}

# finish_precondition <SKIP|FAIL> <reason>
# End a run whose preconditions fail. In the arm phase the shared driver
# publishes <TESTNAME>_Arm and still requests the reboot the harness waits
# for, so the verify phases carry the verdict. A FAIL in the verify or restore
# phase also goes through the driver, which restores the boot configuration
# and keeps the reboot sequence going; other results finish directly.
finish_precondition() {
    case "$PHASE" in
        arm)
            if [ "$1" = FAIL ]; then
                # shellcheck disable=SC2034 # Read by bootargs_phase_main.
                BOOTARGS_ARM_FAIL="$2"
            else
                # shellcheck disable=SC2034 # Read by bootargs_phase_main.
                BOOTARGS_ARM_SKIP="$2"
            fi
            bootargs_phase_main arm "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" ""
            exit 0
            ;;
        verify|restore)
            if [ "$1" = FAIL ]; then
                # The driver still restores, advances the sequence and
                # requests the reboot, then publishes this FAIL.
                # shellcheck disable=SC2034 # Read by bootargs_phase_main.
                BOOTARGS_PHASE_FAIL="$2"
                bootargs_phase_main "$PHASE" "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" ""
                exit 0
            fi
            ;;
    esac
    test_result_finish "$1" "$2"
}

parse_args "$@"
[ "$PHASE" = help ] && exit 0
case "$REBOOT_DELAY" in
    ''|*[!0-9]*)
        delay_ok=0
        ;;
    *)
        delay_ok=1
        [ "$REBOOT_DELAY" -le 3600 ] || delay_ok=0
        ;;
esac
if [ "$delay_ok" = 0 ] && [ -z "$ARG_ERROR" ]; then
    ARG_ERROR="Invalid --reboot-delay=$REBOOT_DELAY, use 0..3600 seconds"
fi
if [ "$PHASE" = trigger ]; then
    if [ -n "$ARG_ERROR" ]; then
        log_warn "$ARG_ERROR, a pending reboot uses a 20 s delay"
        REBOOT_DELAY=20
    fi
    bootargs_phase_main trigger "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" ""
    exit 0
fi
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
[ -z "$ARG_ERROR" ] || finish_precondition FAIL "$ARG_ERROR"

case "$PHASE" in
    check)
        ;;
    arm)
        if [ "$(id -u 2>/dev/null)" != 0 ]; then
            finish_precondition SKIP "Changing the boot configuration needs root (--phase arm)"
        fi
        if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr tee od dd sync; then
            finish_precondition SKIP "Required tools are missing from the image: awk, sed, tr, tee, od, dd and sync"
        fi
        present_list=$(cat /sys/devices/system/cpu/present 2>/dev/null) || present_list=""
        present_count=0
        if kernel_cpu_list_valid "$present_list"; then
            present_count=$(expand_cpu_list "$present_list" | awk 'END {print NR}')
        fi
        log_info "CPU first-start arm: present=${present_list:-unreadable} ($present_count CPUs), --maxcpus $MAXCPUS"
        limit=""
        if [ "$present_count" -lt 1 ]; then
            finish_precondition FAIL "The present CPU mask is unreadable or malformed: '$present_list'"
        elif [ "$present_count" -lt 2 ]; then
            # shellcheck disable=SC2034 # Read by bootargs_phase_main.
            BOOTARGS_ARM_SKIP="Only one CPU is present ($present_list), so maxcpus cannot leave a CPU for a first start"
        elif cpu_online_udev_rule; then
            # shellcheck disable=SC2034 # Read by bootargs_phase_main.
            BOOTARGS_ARM_SKIP="The image's udev policy brings CPUs left offline by maxcpus online at boot ($CPU_UDEV_RULE, lines above), so no CPU would be left for a first start; that rule owns CPU online state on this image"
        elif [ "$MAXCPUS" = auto ]; then
            limit=$((present_count / 2))
            log_info "maxcpus auto: half of the $present_count present CPUs, so CPUs from $limit up start for the first time after boot"
        else
            case "$MAXCPUS" in
                ''|*[!0-9]*)
                    finish_precondition FAIL "--maxcpus must be auto or a decimal, got '$MAXCPUS'"
                    ;;
            esac
            if [ "$MAXCPUS" -lt 1 ] || [ "$MAXCPUS" -ge "$present_count" ]; then
                finish_precondition SKIP "--maxcpus $MAXCPUS is not offered by this target: with $present_count present CPUs the limit must be 1..$((present_count - 1))"
            fi
            limit="$MAXCPUS"
        fi
        bootargs_phase_main arm "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" "${limit:+maxcpus=$limit}"
        exit 0
        ;;
    verify)
        bootargs_phase_main verify "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" "" \
            "$SCRIPT_DIR/run.sh" --phase check
        exit 0
        ;;
    restore)
        bootargs_phase_main restore "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" ""
        exit 0
        ;;
    *)
        test_result_finish FAIL "Unsupported --phase $PHASE, use check, arm, verify, trigger or restore"
        ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed uname; then
    test_result_finish SKIP "Required shell tools are missing from the image, install awk, grep, sed and uname"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"
case "$(uname -m)" in
    aarch64|arm64)
        ;;
    *)
        test_result_finish SKIP "First-start evidence currently requires the Arm64 CPU boot-log interface"
        ;;
esac
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies taskset cmp sort id sh; then
    test_result_finish SKIP "CPU execution proof requires image-provided taskset, cmp, sort, id and sh"
fi
if [ "$(id -u)" != 0 ]; then
    test_result_finish SKIP "CPU online controls require root on an isolated validation target"
fi
if ! cat /proc/cmdline >"$OUT_DIR/cmdline.log"; then
    test_result_finish SKIP "Cannot read kernel boot arguments, provide procfs"
fi
limit=$(kernel_cmdline_param maxcpus || true)
if [ "$(kernel_config_state CONFIG_HOTPLUG_CPU 2>"$OUT_DIR/config.log")" = n ]; then
    test_result_finish SKIP "Running kernel disables CONFIG_HOTPLUG_CPU"
fi
cpu_root=/sys/devices/system/cpu
if ! cat "$cpu_root/online" >"$OUT_DIR/initial-online.list" ||
   ! cat "$cpu_root/present" >"$OUT_DIR/initial-present.list"; then
    test_result_finish SKIP "CPU online/present masks are unavailable, provide sysfs CPU topology"
fi
initial_online=$(cat "$OUT_DIR/initial-online.list")
initial_present=$(cat "$OUT_DIR/initial-present.list")
if ! kernel_cpu_list_valid "$initial_online" || ! kernel_cpu_list_valid "$initial_present"; then
    test_result_finish FAIL "CPU online/present masks are malformed"
fi
expand_cpu_list "$initial_online" >"$OUT_DIR/online-cpus.list"
expand_cpu_list "$initial_present" >"$OUT_DIR/present-cpus.list"
online_count=$(awk 'END {print NR}' "$OUT_DIR/online-cpus.list")
present_count=$(awk 'END {print NR}' "$OUT_DIR/present-cpus.list")
log_file_with_label "CPU-BOOT-CMDLINE" "$OUT_DIR/cmdline.log"
log_info "CPU first-start inventory present=$initial_present ($present_count CPUs), online=$initial_online ($online_count CPUs), maxcpus=${limit:-not-set}"
if [ -z "$limit" ]; then
    test_result_finish SKIP "Detected online=$initial_online and present=$initial_present without maxcpus: no CPU is left for a first start. Run the arm and verify phases (the YAML testkit.reboot sequence sets maxcpus for one boot), or boot with maxcpus=N; no boot settings were changed"
fi
if ! printf '%s\n' "$limit" | grep -Eq '^[1-9][0-9]*$'; then
    test_result_finish SKIP "Detected maxcpus=$limit, use a positive decimal maxcpus=N limit, maxcpus=0 disables SMP setup"
fi
if awk -v limit="$limit" -v present="$present_count" 'BEGIN {exit !(limit >= present)}'; then
    test_result_finish SKIP "maxcpus=$limit does not exclude any of the $present_count present CPUs, use a fresh boot with a smaller limit"
fi
expected_count=$(awk -v limit="$limit" -v present="$present_count" 'BEGIN {print limit < present ? limit : present}')
# The boot history must reach the boot banner to prove that no excluded CPU
# has started yet. kernel_boot_log_capture prefers the journal, which keeps
# early boot after the dmesg ring buffer wraps.
snapshot="$OUT_DIR/boot-kernel.log"
if ! kernel_boot_log_capture "$snapshot"; then
    test_result_finish SKIP "The kernel log no longer covers early boot (no journalctl boot log and the dmesg ring buffer has wrapped), first-start history cannot be established"
fi
scan_dmesg_errors "$OUT_DIR/before" 'CPU[0-9]+|smp|psci|cpuhp' '' || true
if [ "${DMESG_ACCESS_STATUS:-unavailable}" != available ]; then
    test_result_finish SKIP "First-start proof needs readable kernel logs, provide kernel-log access"
fi
if [ -s "$OUT_DIR/before/dmesg_errors.log" ]; then
    # Boot-time CPU, SMP and PSCI messages (firmware notices such as "psci:
    # [Firmware Bug]: failed to set PC mode") are not judged here: only lines
    # naming a first-start candidate are (below), and the after-scan reports
    # what the transitions add.
    log_info "CPU boot messages logged before the first starts (baseline, judged only for candidate CPUs): $OUT_DIR/before/dmesg_errors.log"
fi
boot_count=$(sed -n 's/.*SMP: Total of \([0-9]*\) processors activated.*/\1/p' "$snapshot")
log_info "CPU boot proof kernel-started=${boot_count:-unreported}, expected=$expected_count, initially-online=$online_count"
if [ "$boot_count" != "$expected_count" ]; then
    test_result_finish FAIL "Kernel booted CPU count=${boot_count:-unreported} differs from expected limit=$expected_count"
fi
if [ "$online_count" -ne "$expected_count" ] && cpu_online_udev_rule; then
    test_result_finish SKIP "Initial online CPU count=$online_count with boot limit=$expected_count: the image's udev policy ($CPU_UDEV_RULE, lines above) brought the CPUs excluded by maxcpus online at boot, so none is left for a first start"
fi
if [ "$online_count" -ne "$expected_count" ]; then
    test_result_finish SKIP "Initial online CPU count=$online_count differs from boot limit=$expected_count, use a fresh boot before other hotplug tests"
fi
: >"$OUT_DIR/candidates.list"
while IFS= read -r candidate; do
    if cpu_in_list "$candidate" "$initial_online"; then
        continue
    fi
    if grep -Eq "CPU${candidate}: Booted secondary processor " "$snapshot"; then
        test_result_finish SKIP "CPU$candidate already started during this boot, use a fresh maxcpus boot"
    fi
    if grep -Eq "CPU${candidate}[^0-9]" "$OUT_DIR/before/dmesg_errors.log" 2>/dev/null; then
        grep -E "CPU${candidate}[^0-9]" "$OUT_DIR/before/dmesg_errors.log" | sed "s/^/[CPU$candidate-BOOT-FAULT] /"
        test_result_finish FAIL "CPU$candidate reported a fault during boot, before its first start (lines above)"
    fi
    if [ ! -w "$cpu_root/cpu$candidate/online" ]; then
        test_result_finish SKIP "CPU$candidate has no writable online control, enable CPU hotplug and required privileges"
    fi
    printf '%s\n' "$candidate" >>"$OUT_DIR/candidates.list"
done <"$OUT_DIR/present-cpus.list"
if [ ! -s "$OUT_DIR/candidates.list" ]; then
    test_result_finish SKIP "All present CPUs already started, boot with maxcpus below the present CPU count"
fi
log_file_with_label "CPU-FIRST-START-CANDIDATES" "$OUT_DIR/candidates.list"
owned_cpus=""

# restore_boot_cpus
# Restore only initially offline CPUs whose startup this test attempted.
# Return nonzero on restoration or post-operation evidence failure.
restore_boot_cpus() {
    bounded_timeout_cancel || return 1
    restore_failed=0
    for restore_cpu in $owned_cpus; do
        if [ "$(cpu_hotplug_read_state "$restore_cpu")" != 0 ]; then
            cpu_hotplug_write_state "$restore_cpu" 0 restore "$OUT_DIR" || restore_failed=1
        fi
        if [ "$(cpu_hotplug_read_state "$restore_cpu")" != 0 ]; then
            log_fail "CPU$restore_cpu did not return to its initially offline state"
            restore_failed=1
        fi
    done
    if ! cmp -s "$OUT_DIR/initial-online.list" "$cpu_root/online" ||
       ! cmp -s "$OUT_DIR/initial-present.list" "$cpu_root/present"; then
        log_fail "CPU online/present masks were not restored to the initial state"
        restore_failed=1
    fi
    scan_dmesg_errors "$OUT_DIR/after" 'CPU[0-9]+|smp|psci|cpuhp' '' || true
    if [ "${DMESG_ACCESS_STATUS:-unavailable}" != available ]; then
        log_fail "CPU transition health is unverified: the kernel log is unreadable after the transitions, inspect $OUT_DIR/after"
        restore_failed=1
    else
        # Judge only what the transitions added: CPU, SMP, PSCI and hotplug
        # errors absent from the baseline scan, and kernel-wide faults
        # (oops, WARNING, lockups, SError) logged after the baseline.
        # awk, not grep -f: BusyBox grep -v -f with an empty pattern file
        # prints nothing.
        awk -v base="$OUT_DIR/before/dmesg_errors.log" '
            BEGIN { while ((getline line < base) > 0) seen[line] = 1 }
            !($0 in seen)
        ' "$OUT_DIR/after/dmesg_errors.log" >"$OUT_DIR/after/new-errors.log" 2>/dev/null || true
        if [ -s "$OUT_DIR/after/new-errors.log" ]; then
            log_file_with_label "CPU-TRANSITION-NEW-ERRORS" "$OUT_DIR/after/new-errors.log"
            log_fail "The CPU transitions logged new CPU, SMP, PSCI or hotplug errors (lines above)"
            restore_failed=1
        fi
        kfs_rc=0
        kernel_fault_scan "$OUT_DIR/before/dmesg_snapshot.log" "$OUT_DIR/after/dmesg_snapshot.log" \
            "$OUT_DIR/after/kernel-faults.log" || kfs_rc=$?
        case "$kfs_rc" in
            0)
                log_file_with_label "CPU-TRANSITION-KERNEL-FAULTS" "$OUT_DIR/after/kernel-faults.log"
                log_fail "Kernel faults were logged after the baseline, during the CPU transitions (lines above)"
                restore_failed=1
                ;;
            2)
                log_warn "Kernel-wide fault scan after the transitions is unavailable (no printk timestamps or the log wrapped); the CPU, SMP, PSCI and hotplug delta above still applies"
                ;;
        esac
    fi
    [ "$restore_failed" -eq 0 ]
}

# shellcheck disable=SC2034 # Invoked by shared test_result_finish.
TEST_RESULT_CLEANUP=restore_boot_cpus
trap 'test_result_finish FAIL "CPU first-start validation interrupted"' HUP INT TERM
while IFS= read -r candidate; do
    if [ "$(cpu_hotplug_read_state "$candidate")" != 0 ]; then
        test_result_finish FAIL "CPU$candidate changed state before the owned startup, isolate competing hotplug managers"
    fi
    owned_cpus="$owned_cpus $candidate"
    if ! cpu_hotplug_write_state "$candidate" 1 first_online "$OUT_DIR"; then
        test_result_record FAIL "CPU$candidate first startup failed, inspect retained errors and kernel capability conflicts"
        break
    fi
    log_info "CPU$candidate first-start online=$(cpu_hotplug_read_state "$candidate")"
    if [ "$(cpu_hotplug_read_state "$candidate")" != 1 ] || ! cpu_hotplug_in_online_mask "$candidate"; then
        test_result_record FAIL "CPU$candidate startup returned without a confirmed online state"
        break
    fi
    # /proc/self/stat belongs to the affinity-bound awk process. Strip pid/comm
    # before selecting the documented processor field, so spaces in comm are safe.
    execution_status=0
    # shellcheck disable=SC2016 # Field references belong to awk.
    run_with_bounded_timeout 10 taskset -c "$candidate" awk -v expected="$candidate" '
        {
            sub(/^.*\) /, "")
            print "processor=" $37, "expected=" expected
            if (NF < 37 || $37 !~ /^[0-9]+$/ || $37 != expected) exit 1
        }
    ' /proc/self/stat >"$OUT_DIR/cpu$candidate-execution.log" 2>&1 || execution_status=$?
    log_file_with_label "CPU$candidate-EXECUTION" "$OUT_DIR/cpu$candidate-execution.log"
    if [ "$execution_status" -eq 0 ]; then
        test_result_record PASS "CPU$candidate first startup completed and executed an affinity-bound process"
    else
        test_result_record FAIL "CPU$candidate did not execute the requested affinity-bound process, inspect $OUT_DIR/cpu$candidate-execution.log"
        break
    fi
done <"$OUT_DIR/candidates.list"

test_result_finish
