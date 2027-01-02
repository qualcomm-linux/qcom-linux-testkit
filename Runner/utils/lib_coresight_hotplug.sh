#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Shared engine of the CoreSight CPU hotplug trace suites. The sourcing run.sh
# sets TESTNAME, HOTPLUG_DEFAULT_CYCLES, HOTPLUG_DEFAULT_CONCURRENT,
# HOTPLUG_DEFAULT_CPUS (all: every hot-pluggable traced CPU, policy: one per
# CPUFreq policy), HOTPLUG_DEFAULT_MAX_SECONDS (time budget, 0: none),
# HOTPLUG_REQUIRE_PEER (1: a concurrent peer source is mandatory) and
# HOTPLUG_FD_CHECK (1: this shell's open descriptors must not grow, counted
# with cpufreq_fd_count, so the run.sh also sources lib_performance.sh), after
# it sourced functestlib.sh and coresight_common.sh. Runs the whole test.
# Trace through CPU hotplug: enable a sink and the ETM/ETE source of each
# selected hot-pluggable CPU, offline and online that CPU CYCLES times, optionally while
# another CPU's source is enabled and disabled, and on every cycle check that
# the source is enabled again, that its trace ID is valid, that a capture
# holds framed trace with that ID, that the CPU and every control are
# restored and that the kernel log has no fault. Every online CPU is held out
# of power-down idle while a source is enabled (coresight_idle_hold_all). The
# boot CPU0 is cycled only when selected (--include-boot-cpu 1 or --cpus),
# and then last.

RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
HOTPLUG_START_S=$(get_monotonic_seconds)

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
HOTPLUG_REQUIRE_PEER=${HOTPLUG_REQUIRE_PEER:-0}
HOTPLUG_FD_CHECK=${HOTPLUG_FD_CHECK:-0}
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
# CORESIGHT_ROOT and CORESIGHT_DEV_ROOT exist for the host test fixtures.
CS_ROOT="${CORESIGHT_ROOT:-/sys/bus/coresight/devices}"
CS_DEV_ROOT="${CORESIGHT_DEV_ROOT:-/dev}"
CPU_SYS="/sys/devices/system/cpu"
# CORESIGHT_CPU_SYS only redirects the hot-pluggable check and the CPUFreq
# policy lookup (cpufreq_policy_of_cpu reads CPUFREQ_SYS_CPU_ROOT) for host
# fixtures.
CPU_ONLINE_ROOT="${CORESIGHT_CPU_SYS:-$CPU_SYS}"
# shellcheck disable=SC2034 # Read by cpufreq_policy_of_cpu.
[ -z "${CORESIGHT_CPU_SYS:-}" ] || CPUFREQ_SYS_CPU_ROOT=$CORESIGHT_CPU_SYS
CYCLES=${HOTPLUG_DEFAULT_CYCLES:-3}
HOTPLUG_DEFAULT_CPUS=${HOTPLUG_DEFAULT_CPUS:-all}
CPUS=$HOTPLUG_DEFAULT_CPUS
HOTPLUG_DEFAULT_MAX_SECONDS=${HOTPLUG_DEFAULT_MAX_SECONDS:-900}
MAX_SECONDS=$HOTPLUG_DEFAULT_MAX_SECONDS
CONCURRENT=${HOTPLUG_DEFAULT_CONCURRENT:-0}
INCLUDE_BOOT_CPU=0
SINK=""

usage() {
    cat <<EOF
Usage: $0 [--cycles N] [--cpus all|policy|LIST] [--include-boot-cpu 0|1]
          [--concurrent 0|1] [--max-seconds N] [--sink NAME] [--help]

  --cycles      Offline/online cycles per traced CPU, 1 to 1000 (default $HOTPLUG_DEFAULT_CYCLES).
  --concurrent  1 enables and disables another CPU's source while the traced
                CPU is hot-plugged, 0 does not (default $HOTPLUG_DEFAULT_CONCURRENT).
  --cpus        all: every hot-pluggable CPU with a CoreSight source,
                except the boot CPU0 (see --include-boot-cpu).
                policy: one such CPU per CPUFreq policy (core type), the
                first in CPU order that can be cycled.
                LIST: comma-separated CPU numbers, for example 2,3, cycled
                as given, the boot CPU0 included when listed.
                Default $HOTPLUG_DEFAULT_CPUS. The boot CPU0 is cycled last.
  --include-boot-cpu
                1 adds the boot CPU0 to the all and policy selections, cycled
                last, where it stands for its policy only when no other CPU
                of the policy can be cycled (default $INCLUDE_BOOT_CPU). A boot
                CPU that does not come back online, or panics doing so, takes
                the rest of the boot with it (qualcomm-linux/kernel#1744).
  --max-seconds Time budget of the run in seconds, 0 to 86400, 0 for none
                (default $HOTPLUG_DEFAULT_MAX_SECONDS). No cycle or CPU is started that
                would end past it; the CPUs and cycles left out are reported.
  --sink        Sink device the route must end at, for example tmc_etf0. By
                default the first readable sink of each source.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --cycles)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--cycles needs a value"
            CYCLES=$2
            shift 2
            ;;
        --cpus)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--cpus needs a value"
            CPUS=$2
            shift 2
            ;;
        --max-seconds)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--max-seconds needs a value"
            MAX_SECONDS=$2
            shift 2
            ;;
        --include-boot-cpu)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--include-boot-cpu needs a value"
            INCLUDE_BOOT_CPU=$2
            shift 2
            ;;
        --concurrent)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--concurrent needs a value"
            CONCURRENT=$2
            shift 2
            ;;
        --sink)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--sink needs a value"
            SINK=$2
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
is_decimal_in_range "$CYCLES" 1 1000 ||
    test_result_finish FAIL "--cycles must be a decimal number from 1 to 1000, got '$CYCLES'"
case "$CONCURRENT" in
    0|1) ;;
    *) test_result_finish FAIL "--concurrent must be 0 or 1, got '$CONCURRENT'" ;;
esac
case "$INCLUDE_BOOT_CPU" in
    0|1) ;;
    *) test_result_finish FAIL "--include-boot-cpu must be 0 or 1, got '$INCLUDE_BOOT_CPU'" ;;
esac
if [ "$HOTPLUG_REQUIRE_PEER" -eq 1 ] && [ "$CONCURRENT" -ne 1 ]; then
    test_result_finish FAIL "$TESTNAME needs --concurrent 1, its objective is hotplug with a concurrent source"
fi
if [ "$MAX_SECONDS" != 0 ] && ! is_decimal_in_range "$MAX_SECONDS" 1 86400; then
    test_result_finish FAIL "--max-seconds must be a decimal number from 0 to 86400, got '$MAX_SECONDS'"
fi
case "$CPUS" in
    all|policy) ;;
    ''|*[!0-9,]*|,*|*,|*,,*) test_result_finish FAIL "--cpus must be all, policy or a comma-separated list of CPU numbers, got '$CPUS'" ;;
esac
case "$SINK" in
    *[!A-Za-z0-9_.-]*) test_result_finish FAIL "--sink must be a device name such as tmc_etf0, got '$SINK'" ;;
esac

if [ "$HOTPLUG_FD_CHECK" -eq 1 ] && ! command -v cpufreq_fd_count >/dev/null 2>&1; then
    test_result_finish FAIL "HOTPLUG_FD_CHECK=1 needs cpufreq_fd_count: $TESTNAME/run.sh must source lib_performance.sh"
fi
for fn in coresight_idle_hold_all cpuidle_hold_shallow cpuidle_release cpuidle_state_report cpu_hotplug_boot_cpu_last cpu_hotplug_without_boot_cpu kernel_log_scan_annotate; do
    command -v "$fn" >/dev/null 2>&1 ||
        test_result_finish FAIL "$fn is not defined: Runner/utils (functestlib.sh, coresight_common.sh) is older than this engine, use the matching Testkit tree"
done
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat taskset wc sort tr; then
    test_result_finish SKIP "Image-provided utilities for the hotplug trace test are unavailable (awk od cat taskset wc sort tr)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Selection: cycles=$CYCLES cpus=$CPUS include_boot_cpu=$INCLUDE_BOOT_CPU concurrent=$CONCURRENT max_seconds=$MAX_SECONDS sink=${SINK:-auto} coresight=$CS_ROOT"
# Seed the wall clock (RTC, then the kernel build time) and give time
# synchronization a bounded chance before the first cycle, so console and
# kernel-log timestamps are real. Durations and the budget stay monotonic:
# NTP can still step the clock after it was seeded.
ensure_reasonable_clock || :
wait_for_time_sync || log_warn "System clock is not synchronized; durations are still measured monotonically"

OWNED_SRC=""
OWNED_SINK=""
IDLE_FILES=""
TOG_PID=""
TOG_STOP=""
TOG_HUNG=0
CYCLE_FAIL=""
LOST_CPUS=""
CAP_ITER=10000
# Sources that stay enabled whatever is written to them (on kernels before
# the v7.2 CoreSight hotplug rework a disable written while the CPU is
# offline leaves them so, qualcomm-linux/kernel#1839): each is failed once,
# then left alone, and its CPU is not cycled.
WEDGED_SRC=""
rc_tog_cpu=""
cpu_hotplug_reset_registry

# stop_toggler: end the background source toggler, bounded. A toggler that
# does not end within 20 s is killed and reported through TOG_HUNG.
stop_toggler() {
    [ -n "$TOG_PID" ] || return 0
    : >"$TOG_STOP"
    st_n=0
    while kill -0 "$TOG_PID" 2>/dev/null && [ "$st_n" -lt 20 ]; do
        sleep 1
        st_n=$((st_n + 1))
    done
    if kill -0 "$TOG_PID" 2>/dev/null; then
        TOG_HUNG=1
        kill -9 "$TOG_PID" 2>/dev/null || true
    fi
    wait "$TOG_PID" 2>/dev/null || true
    TOG_PID=""
}

# bringup_failed <cpu>: print the line of this boot's kernel log, saved to
# $OUT_DIR/boot-kernel.log, that reports a failed bring-up of the offline
# <cpu> (cpu_hotplug_bringup_failure). Return 1 when the CPU is online,
# there is no such line or the kernel log is unavailable. Such a CPU is
# never written online again: each try can take the 5 s arm64 online
# timeout, and for the boot CPU0 it can panic or reset the SoC
# (qualcomm-linux/kernel#1744).
bringup_failed() {
    [ "$(cpu_hotplug_read_state "$1")" = 0 ] || return 1
    kernel_log_since 0 "$OUT_DIR/boot-kernel.log" 2>/dev/null || return 1
    cpu_hotplug_bringup_failure "$1" "$OUT_DIR/boot-kernel.log"
}

# restore_all: bring every CPU online first (a source cannot be disabled on
# an offline CPU), then disable the sources and sinks this run enabled and
# restore cpuidle. A lost CPU is tried once more, unless its bring-up failed
# in this boot. Return 1 when something could not be restored.
restore_all() {
    ra_rc=0
    stop_toggler
    for ra_cpu in $LOST_CPUS; do
        if ra_line=$(bringup_failed "$ra_cpu"); then
            test_result_record FAIL "Cleanup: CPU$ra_cpu is left offline, its bring-up failed in this boot ($ra_line) and it is not retried: reboot the board to restore it"
            continue
        fi
        cpu_hotplug_record_offlined_cpu "$ra_cpu"
    done
    cpu_hotplug_cleanup_registered || ra_rc=1
    for ra_src in $WEDGED_SRC; do
        log_warn "Cleanup: ${ra_src##*/} stays enabled, no sysfs write disables it on this kernel (failed above); reboot the board to clear it"
    done
    for ra_src in $OWNED_SRC; do
        [ -e "$ra_src/enable_source" ] || continue
        case "$WEDGED_SRC " in
            *" $ra_src "*) continue ;;
        esac
        if [ "$(cat "$ra_src/enable_source" 2>/dev/null)" != 0 ]; then
            if ! coresight_write "$ra_src/enable_source" 0; then
                log_warn "Cleanup could not disable ${ra_src##*/}"
                ra_rc=1
            fi
        fi
    done
    for ra_sink in $OWNED_SINK; do
        [ -e "$ra_sink/enable_sink" ] || continue
        if [ "$(cat "$ra_sink/enable_sink" 2>/dev/null)" != 0 ]; then
            if ! coresight_write "$ra_sink/enable_sink" 0; then
                log_warn "Cleanup could not disable ${ra_sink##*/}"
                ra_rc=1
            fi
        fi
    done
    # IDLE_FILES is newest first: a later hold recorded the values an
    # earlier one set, so the earliest file is written back last.
    for ra_idle in $IDLE_FILES; do
        if ! cpuidle_release "$ra_idle" 2>/dev/null; then
            log_warn "Cleanup could not restore the cpuidle states recorded in $ra_idle"
            ra_rc=1
        fi
    done
    IDLE_FILES=""
    return "$ra_rc"
}

finish() {
    if ! restore_all; then
        test_result_record FAIL "Cleanup could not restore every CPU, source or sink this test changed, see the Cleanup lines above"
    fi
    test_result_finish "$@"
}
trap 'finish FAIL "CoreSight hotplug trace test interrupted, CPUs, sources and sinks were restored where possible, see $OUT_DIR"' HUP INT TERM

if [ ! -d "$CS_ROOT" ]; then
    reason=$(coresight_bus_absent_reason)
    case $? in
        1) finish FAIL "$reason" ;;
        *) finish SKIP "$reason" ;;
    esac
fi

# Another trace session would be disturbed by this test and would corrupt
# it. A session needs an enabled sink; a source left enabled while no sink
# is enabled is residue that no session owns (on kernels before the v7.2
# CoreSight hotplug rework, a source wedged by a disable written while its
# CPU was offline, qualcomm-linux/kernel#1839). Its CPU is failed and left
# out, the other CPUs still run.
for flag in "$CS_ROOT"/*/enable_sink; do
    [ -e "$flag" ] || continue
    if [ "$(cat "$flag" 2>/dev/null)" != 0 ]; then
        finish SKIP "Trace component already active: $flag is not 0, another trace session owns a sink, leaving the existing tracing untouched"
    fi
done
for flag in "$CS_ROOT"/*/enable_source; do
    [ -e "$flag" ] || continue
    if [ "$(cat "$flag" 2>/dev/null)" != 0 ]; then
        log_warn "${flag%/enable_source} is enabled while no sink is: residue of an earlier session or run, not another session; it is left as it is (a further disable can wedge it, qualcomm-linux/kernel#1839) and its CPU is not cycled"
        WEDGED_SRC="$WEDGED_SRC ${flag%/enable_source}"
    fi
done

# report_kernel_scan <label> <mark> <log> <counted> [known] [unrelated]
# Print one kernel-log scan of this test: its parameters (window, lines
# read, the counted and benign rules), each counted line with the rule it
# matched, each collected line that was not counted with the rule that
# dropped it, and the collected/benign/counted summary. [known] holds the
# CoreSight known-issue lines (CORESIGHT_KNOWN_FAULT_REGEX), [unrelated]
# the fault headers outside CoreSight and the CPU hotplug path. Annotation
# only: the caller's scan decides the verdict.
report_kernel_scan() {
    rks_read=$(awk 'END { print NR }' "$3" 2>/dev/null)
    rks_counted=$(awk 'END { print NR }' "$4" 2>/dev/null)
    rks_known=0
    [ -z "${5:-}" ] || rks_known=$(awk 'END { print NR }' "$5" 2>/dev/null)
    rks_other=0
    [ -z "${6:-}" ] || rks_other=$(awk 'END { print NR }' "$6" 2>/dev/null)
    rks_benign=$(( ${rks_known:-0} + ${rks_other:-0} ))
    log_info "[$1] window: kernel log since mark '$2', lines_read=${rks_read:-0}, log=$3"
    rks_cs=""
    rks_csk=""
    if [ -n "${5:-}" ]; then
        rks_cs="CoreSight fault blocks and CoreSight device error/fail/timeout/unable messages (coresight_kernel_faults); "
        rks_csk="'$CORESIGHT_KNOWN_FAULT_REGEX' ($CORESIGHT_KNOWN_FAULT_ISSUE); "
    fi
    log_info "[$1] counted: ${rks_cs}CPU hotplug, PSCI, cpuidle, stall and lockup messages and fault blocks in the hotplug path (cpu_hotplug_scan_kernel_faults)"
    log_info "[$1] benign: ${rks_csk}BUG/WARNING/Oops/panic headers outside the counted rules"
    kernel_log_scan_annotate "$1-COUNTED" 'rule?' "$4" 40 'coresight|tmc_|etm|CPU[0-9]+|psci|cpuidle|cpuhp|blocked for more than|soft lockup|hard LOCKUP|stall|workqueue lockup'
    [ -z "${5:-}" ] || kernel_log_scan_annotate "$1-BENIGN" rule "$5" 20 "$CORESIGHT_KNOWN_FAULT_REGEX"
    [ -z "${6:-}" ] || kernel_log_scan_annotate "$1-BENIGN" rule "$6" 20 'BUG:|WARNING:|Oops|Internal error:|Unable to handle kernel|Kernel panic|kernel BUG at'
    rks_verdict=clean
    [ "${rks_counted:-0}" -eq 0 ] || rks_verdict=fault
    log_info "[$1] summary: collected=$(( ${rks_counted:-0} + rks_benign )) benign=$rks_benign counted=${rks_counted:-0} verdict=$rks_verdict"
}

# A CPU found offline, such as the boot CPU0 lost by an earlier run
# (qualcomm-linux/kernel#1744), leaves the system degraded: on glymur-crd,
# offlining CPU1 while CPU0 was lost reset the SoC and the run published no
# result. Every hot-pluggable CPU found offline is brought online once
# (and left online), unless this boot's kernel log already reports that its
# bring-up failed (bringup_failed). If one cannot be, the run ends before
# any CPU is hot-plugged.
start_mark=$(kernel_log_mark || printf '0\n')
start_lost=""
start_err=""
for online in "$CPU_ONLINE_ROOT"/cpu[0-9]*/online; do
    [ -w "$online" ] || continue
    st_cpu=${online%/online}
    st_cpu=${st_cpu##*/cpu}
    is_unsigned_number "$st_cpu" || continue
    [ "$(cpu_hotplug_read_state "$st_cpu")" = 0 ] || continue
    if st_line=$(bringup_failed "$st_cpu"); then
        log_warn "CPU$st_cpu is offline at the start of the run and its bring-up failed in this boot ($st_line), it is not brought online again"
        start_lost="$start_lost $st_cpu"
        start_err="${start_err:+$start_err; }CPU$st_cpu: bring-up failed in this boot, not retried: $st_line"
        continue
    fi
    log_warn "CPU$st_cpu is offline at the start of the run (left offline by an earlier run?), bringing it online before any CPU is hot-plugged"
    st_out=$(cpu_hotplug_write_state "$st_cpu" 1 start "$OUT_DIR")
    st_n=0
    while ! cpu_hotplug_in_online_mask "$st_cpu" && [ "$st_n" -lt 5 ]; do
        sleep 1
        st_n=$((st_n + 1))
    done
    if cpu_hotplug_in_online_mask "$st_cpu"; then
        log_info "CPU$st_cpu is online again, it is left online"
    else
        start_lost="$start_lost $st_cpu"
        start_err="${start_err:+$start_err; }CPU$st_cpu: ${st_out:-no error text}"
    fi
done
if [ -n "$start_lost" ]; then
    start_note=""
    if kernel_log_since "$start_mark" "$OUT_DIR/start-kernel.log"; then
        cpu_hotplug_scan_kernel_faults "$OUT_DIR/start-kernel.log" "$OUT_DIR/start-hotplug-faults.log" \
            "$OUT_DIR/start-other-faults.log" || :
        report_kernel_scan START-KERNEL-SCAN "$start_mark" "$OUT_DIR/start-kernel.log" \
            "$OUT_DIR/start-hotplug-faults.log" "" "$OUT_DIR/start-other-faults.log"
    fi
    # The whole log of this boot: a CPU not retried failed before the run.
    kernel_log_since 0 "$OUT_DIR/boot-kernel.log" 2>/dev/null || : >"$OUT_DIR/boot-kernel.log"
    for st_cpu in $start_lost; do
        if ki=$(cpu_hotplug_known_issue "$st_cpu" "$start_err" "$OUT_DIR/boot-kernel.log"); then
            start_note=", known product defect: $ki"
        fi
    done
    finish FAIL "CPUs found offline at the start of the run could not be brought online, or were not retried because their bring-up failed in this boot ($start_err)$start_note. No CPU is hot-plugged while a CPU is lost (on glymur-crd, offlining another CPU with CPU0 lost reset the SoC): reboot the board to restore every CPU, see $OUT_DIR"
fi

coresight_cpu_sources "$CS_ROOT" >"$OUT_DIR/cpu-sources.txt"
: >"$OUT_DIR/candidates.txt"
while read -r name cpu; do
    case "$CPUS" in
        all|policy) ;;
        *) cpu_in_list "$cpu" "$CPUS" || continue ;;
    esac
    case "$WEDGED_SRC " in
        *"/$name "*)
            test_result_record FAIL "CPU$cpu ($name): $name was already enabled with no sink enabled when the run started, residue that no sysfs write clears (on kernels before the v7.2 CoreSight hotplug rework: qualcomm-linux/kernel#1839); CPU$cpu is not cycled, the other CPUs are"
            continue
            ;;
    esac
    if [ -w "$CPU_ONLINE_ROOT/cpu$cpu/online" ]; then
        # One CPUFreq policy per core type, even where the DT cpu-map puts
        # every core in one cluster (DynamIQ); without CPUFreq the cluster.
        if cand_policy=$(cpufreq_policy_of_cpu "$cpu"); then
            cand_policy=${cand_policy##*/}
        else
            cand_policy=$(cpu_cluster_key "$cpu" "$CPU_ONLINE_ROOT")
        fi
        printf '%s %s %s\n' "$name" "$cpu" "$cand_policy" >>"$OUT_DIR/candidates.txt"
    else
        log_info "$name (CPU $cpu) is not hot-pluggable: $CPU_ONLINE_ROOT/cpu$cpu/online is not writable"
    fi
done <"$OUT_DIR/cpu-sources.txt"
# The boot CPU0 is cycled only when selected: its online can fail, or panic
# and reset the SoC (qualcomm-linux/kernel#1744 on glymur), which ends the
# run and every later suite of the boot without a result. When selected it
# is cycled last and stands for its policy only when no other CPU of the
# policy can be, so the other CPUs log their verdicts first.
cand_cpus=$(awk '{ print $2 }' "$OUT_DIR/candidates.txt" | tr '\n' ' ')
boot_left_out=0
boot_left_word=no
case "$CPUS" in
    all|policy)
        # shellcheck disable=SC2086 # One CPU number per word.
        if [ "$INCLUDE_BOOT_CPU" -eq 0 ] && cand_cpus=$(cpu_hotplug_without_boot_cpu $cand_cpus); then
            boot_left_out=1
            boot_left_word=yes
            log_info "The boot CPU0 is not cycled (--include-boot-cpu 0): a CPU0 that does not come back online, or panics doing so, ends the boot; cycle it with --include-boot-cpu 1 (INCLUDE_BOOT_CPU) or --cpus"
        fi
        ;;
    *)
        if [ "$INCLUDE_BOOT_CPU" -eq 1 ] && ! cpu_in_list 0 "$CPUS"; then
            log_info "--include-boot-cpu 1 is ignored: --cpus '$CPUS' does not list the boot CPU0, only the listed CPUs are cycled"
        fi
        ;;
esac
# shellcheck disable=SC2086 # One CPU number per word.
for cpu in $(cpu_hotplug_boot_cpu_last $cand_cpus); do
    awk -v c="$cpu" '$2 == c' "$OUT_DIR/candidates.txt"
done >"$OUT_DIR/candidates-order.txt"
mv "$OUT_DIR/candidates-order.txt" "$OUT_DIR/candidates.txt" ||
    finish FAIL "Cannot write $OUT_DIR/candidates.txt"
log_info "CPU trace sources: $(tr '\n' ';' <"$OUT_DIR/cpu-sources.txt")"
log_info "Hot-pluggable traced CPUs in cycle order, the boot CPU0 last when selected (source cpu policy): $(tr '\n' ';' <"$OUT_DIR/candidates.txt")"
if [ "$CPUS" = policy ]; then
    log_info "--cpus policy: one CPU of each CPUFreq policy is cycled, the first in the order above that can be (no route, no peer or EBUSY moves to the next CPU of that policy); --cpus all cycles every CPU above"
fi
case "$CPUS" in
    all|policy) ;;
    *)
        for want in $(printf '%s\n' "$CPUS" | tr ',' ' '); do
            # A CPU with a wedged source is already failed above.
            want_src=$(awk -v c="$want" '$2 == c { print $1; exit }' "$OUT_DIR/cpu-sources.txt")
            case "$WEDGED_SRC " in
                *"/${want_src:-none} "*) continue ;;
            esac
            awk -v c="$want" '$2 == c { f = 1 } END { exit !f }' "$OUT_DIR/candidates.txt" ||
                finish FAIL "--cpus names CPU $want, which has no hot-pluggable CPU trace source (candidates: $(tr '\n' ';' <"$OUT_DIR/candidates.txt"))"
        done
        ;;
esac
if [ ! -s "$OUT_DIR/candidates.txt" ]; then
    if [ ! -s "$OUT_DIR/cpu-sources.txt" ]; then
        finish FAIL "The CoreSight bus has no CPU trace source on a schedulable CPU (no ete or etm device with a cpu attribute), see $CS_ROOT"
    fi
    # Every candidate left out for a wedged source keeps its FAIL above.
    [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ] || finish FAIL
    if [ "$boot_left_out" -eq 1 ]; then
        finish SKIP "Only the boot CPU0 is a hot-pluggable CPU with a CoreSight trace source ($(tr '\n' ' ' <"$OUT_DIR/cpu-sources.txt")), and it is not cycled by default: cycle it with --include-boot-cpu 1 (INCLUDE_BOOT_CPU) or --cpus 0"
    fi
    finish SKIP "No hot-pluggable CPU has a CoreSight trace source: $CPU_ONLINE_ROOT/cpuN/online is absent or read-only for $(tr '\n' ' ' <"$OUT_DIR/cpu-sources.txt")"
fi
if [ -n "$SINK" ] && [ ! -d "$CS_ROOT/$SINK" ]; then
    finish FAIL "--sink $SINK is not a registered CoreSight device under $CS_ROOT"
fi
SINK_ARG=""
[ -z "$SINK" ] || SINK_ARG="$CS_ROOT/$SINK"

TABLE="$OUT_DIR/cycles.tsv"
printf 'cpu\tcycle\toffline_ms\tonline_ms\treenable_ms\tcapture_ms\ttoggle_rounds\ttoggle_enable_fail\ttoggle_disable_fail\tresult\n' >"$TABLE"

# check_kernel <mark> <dir>: save the kernel log since <mark> and fail on a
# CoreSight fault or a CPU hotplug fault (cpu_hotplug_scan_kernel_faults),
# appending the first fault to CYCLE_FAIL. Return 1 on a fault.
check_kernel() {
    ck_mark=$1
    ck_dir=$2
    if ! kernel_log_since "$ck_mark" "$ck_dir/kernel.log"; then
        log_warn "Kernel log is unavailable, the hotplug window was not checked"
        return 0
    fi
    ck_bad=0
    if coresight_kernel_faults "$ck_dir/kernel.log" "$ck_dir/kernel-faults.log" "$ck_dir/kernel-known-issues.log"; then
        ck_bad=1
    fi
    # CPU hotplug, PSCI and cpuidle failure messages, stalls and lockups,
    # and fault blocks whose header or stack is in the hotplug path. Other
    # drivers' fault blocks are logged and not counted.
    if cpu_hotplug_scan_kernel_faults "$ck_dir/kernel.log" "$ck_dir/kernel-hotplug-faults.log" "$ck_dir/kernel-other-faults.log"; then
        cat "$ck_dir/kernel-hotplug-faults.log" >>"$ck_dir/kernel-faults.log"
        ck_bad=1
    fi
    # An empty pattern file matches every line in busybox grep and none in
    # GNU grep, so only filter against CoreSight faults when there are some.
    if [ -s "$ck_dir/kernel-faults.log" ]; then
        grep -vxF -f "$ck_dir/kernel-faults.log" "$ck_dir/kernel-other-faults.log" >"$ck_dir/kernel-unrelated.log" 2>/dev/null
    else
        cat "$ck_dir/kernel-other-faults.log" >"$ck_dir/kernel-unrelated.log" 2>/dev/null
    fi
    # In a failing cycle the lines before an attributed block (such as the
    # "Unable to handle" line of its oops) would be named unrelated.
    if [ "$ck_bad" -eq 0 ] && [ -s "$ck_dir/kernel-unrelated.log" ]; then
        log_warn "Kernel faults outside CoreSight and the CPU hotplug path were logged during the cycle, not counted: $(head -n 1 "$ck_dir/kernel-unrelated.log"), see $ck_dir/kernel-unrelated.log"
    fi
    report_kernel_scan KERNEL-SCAN "$ck_mark" "$ck_dir/kernel.log" "$ck_dir/kernel-faults.log" \
        "$ck_dir/kernel-known-issues.log" "$ck_dir/kernel-unrelated.log"
    if [ "$ck_bad" -eq 1 ]; then
        CYCLE_FAIL="${CYCLE_FAIL:+$CYCLE_FAIL; }kernel fault during the hotplug cycle: $(head -n 1 "$ck_dir/kernel-faults.log")"
        return 1
    fi
    return 0
}

# bounded_write <file> <value> <err-file>: write with a 6 s bound. Return the
# write status, 124 for a hang.
bounded_write() {
    # shellcheck disable=SC2016 # Positional arguments belong to the child shell.
    run_with_bounded_timeout 6 sh -c 'printf "%s\n" "$2" >"$1"' sh "$1" "$2" 2>"$3"
}

# wrap_iterations <sink>: workload rounds for a capture that should not fill
# <sink>. The 10000-round default put about 6 bytes a round into a 64 KiB
# ETF; a sixteenth of the capacity in rounds stays well below it. 100 when
# the capacity is unknown, at most 10000.
wrap_iterations() {
    wi_cap=$(coresight_sink_capacity "$1") || wi_cap=0
    [ "$wi_cap" -gt 0 ] || { printf '100\n'; return 0; }
    wi_n=$((wi_cap / 16))
    [ "$wi_n" -ge 32 ] || wi_n=32
    [ "$wi_n" -le 10000 ] || wi_n=10000
    printf '%s\n' "$wi_n"
}

# wrap_repeat <cpu> <source> <sink> <dir> <stream-check message>
# Run after coresight_source_stream_check failed on the capture in <dir>.
# When that capture wrapped while the source's trace ID has data, the window
# holds only the newest trace, without the synchronization packet the trace
# unit emits at enable: that is a full buffer, not lost trace. The source is
# enabled once more into the still enabled sink and captured into
# <dir>/repeat with wrap_iterations rounds, and that capture keeps the
# synchronization check. Prints the result. Returns 0 when the repeat holds
# the trace with a synchronization packet, 1 when it does not, 2 when the
# first capture did not wrap or holds no data for the ID (no repeat made).
wrap_repeat() {
    case "$5" in
        [0-9]*" bytes for the source trace ID "*) ;;
        *) return 2 ;;
    esac
    coresight_capture_wrapped "$4" || return 2
    wr_cap=$(coresight_sink_capacity "$3") || wr_cap=unknown
    wr_iter=$(wrap_iterations "$3")
    wr_desc="wrapped $wr_cap-byte window, no sync packet in ${5%% bytes for*} bytes for the source trace ID"
    if ! mkdir -p "$4/repeat"; then
        printf '%s; cannot create %s for the repeat capture\n' "$wr_desc" "$4/repeat"
        return 1
    fi
    if ! coresight_write "$3/enable_sink" 1 || ! coresight_write "$2/enable_source" 1; then
        printf '%s; enabling %s into %s again for the repeat capture failed\n' "$wr_desc" "${2##*/}" "${3##*/}"
        return 1
    fi
    if ! wr_msg=$(coresight_trace_enabled_source "$2" "$3" "$1" "$CS_DEV_ROOT" "$4/repeat" "$wr_iter"); then
        printf '%s; the repeat capture with %s workload rounds failed: %s\n' "$wr_desc" "$wr_iter" "$wr_msg"
        return 1
    fi
    if wr_msg=$(coresight_source_stream_check "$4/repeat"); then
        printf '%s; repeated with %s workload rounds, below the sink capacity: %s\n' "$wr_desc" "$wr_iter" "$wr_msg"
        return 0
    fi
    wr_again=""
    ! coresight_capture_wrapped "$4/repeat" || wr_again=", the repeat wrapped too"
    printf '%s; repeated with %s workload rounds: %s%s\n' "$wr_desc" "$wr_iter" "$wr_msg" "$wr_again"
    return 1
}

# run_baseline <cpu> <source> <sink> <dir>
# One capture before any hotplug, with the same idle hold, sink and source
# enables and capture as a cycle, so a CPU whose trace never reaches the
# sink is told apart from trace lost after a hotplug. Sets BASE_MSG to the
# capture result and BASE_MARK to the kernel log mark of the capture. A
# capture that wrapped is repeated below the sink capacity (wrap_repeat);
# when that repeat holds, CAP_ITER is set to its rounds for the cycles.
# Return 0 when the capture holds data for the source's trace ID with a
# synchronization packet, 1 when the capture ran without that, 3 when the
# sink or the source could not be enabled, 4 when the CPUs could not be
# held out of power-down idle (CYCLE_FAIL set). cycle_teardown undoes it.
run_baseline() {
    rb_src=$2
    rb_sink=$3
    rb_dir=$4
    BASE_MSG=""
    BASE_MARK=$(kernel_log_mark || printf '0\n')
    mkdir -p "$rb_dir" || { CYCLE_FAIL="cannot create $rb_dir"; return 4; }
    IDLE_FILES="$rb_dir/cpuidle-all.txt $IDLE_FILES"
    rb_hold=0
    coresight_idle_hold_all "$rb_dir/cpuidle-all.txt" || rb_hold=$?
    if [ "$rb_hold" -ne 0 ] && [ "$rb_hold" -ne 2 ]; then
        CYCLE_FAIL="could not hold every online CPU out of power-down idle before the baseline capture of ${rb_src##*/} (rc=$rb_hold, needs root and cpuidle sysfs), see $rb_dir/cpuidle-all.txt"
        return 4
    fi
    if ! coresight_write "$rb_sink/enable_sink" 1; then
        BASE_MSG="enabling the sink failed"
        return 3
    fi
    if ! coresight_write "$rb_src/enable_source" 1; then
        BASE_MSG="the kernel refused to enable ${rb_src##*/} into it"
        return 3
    fi
    if ! rb_msg=$(coresight_trace_enabled_source "$rb_src" "$rb_sink" "$1" "$CS_DEV_ROOT" "$rb_dir"); then
        BASE_MSG="the capture failed: $rb_msg"
        return 1
    fi
    if ! BASE_MSG=$(coresight_source_stream_check "$rb_dir"); then
        rb_wr=0
        rb_msg=$(wrap_repeat "$1" "$rb_src" "$rb_sink" "$rb_dir" "$BASE_MSG") || rb_wr=$?
        [ "$rb_wr" -eq 2 ] || BASE_MSG=$rb_msg
        [ "$rb_wr" -eq 0 ] || return 1
        CAP_ITER=$(wrap_iterations "$rb_sink")
    fi
    return 0
}

# run_cycle <cpu> <source> <sink> <cycle> <toggler-source|"">
# One hotplug cycle. Return 0 pass, 1 fail (CYCLE_FAIL set), 2 CPU busy.
run_cycle() {
    rc_cpu=$1
    rc_src=$2
    rc_sink=$3
    rc_i=$4
    rc_tog=$5
    rc_dir="$OUT_DIR/cpu$rc_cpu/cycle$rc_i"
    mkdir -p "$rc_dir" || { CYCLE_FAIL="cannot create $rc_dir"; return 1; }
    rc_mark=$(kernel_log_mark || printf '0\n')
    RC_KERNEL_CHECKED=0
    T_OFF=0
    T_ON=0
    T_RE=0
    T_CAP=0
    TOG_ROUNDS=0
    TOG_EF=0
    TOG_DF=0

    # An enabled ETM/ETE meets the CPU PM save on every power-down idle entry:
    # ETE waits for PM Stable Status and times out, an ETM without
    # save/restore loses its state, claim tag included, and
    # coresight_pm_save() disables shared links from the idle task. Hold
    # every online CPU, the traced and the toggler CPU included, at WFI
    # until the capture is read.
    IDLE_FILES="$rc_dir/cpuidle-all.txt $IDLE_FILES"
    rc_hold=0
    coresight_idle_hold_all "$rc_dir/cpuidle-all.txt" || rc_hold=$?
    # 2: no CPU has a state deeper than WFI.
    if [ "$rc_hold" -ne 0 ] && [ "$rc_hold" -ne 2 ]; then
        CYCLE_FAIL="could not hold every online CPU out of power-down idle before enabling ${rc_src##*/} (rc=$rc_hold, needs root and cpuidle sysfs), see $rc_dir/cpuidle-all.txt"
        return 1
    fi
    coresight_write "$rc_sink/enable_sink" 1 ||
        { CYCLE_FAIL="enabling sink ${rc_sink##*/} failed"; return 1; }
    coresight_write "$rc_src/enable_source" 1 ||
        { CYCLE_FAIL="enabling ${rc_src##*/} before the hotplug failed"; return 1; }
    rc_id_before=$(cat "$rc_src/mgmt/trctraceid" 2>/dev/null || printf 'none')

    if [ -n "$rc_tog" ]; then
        TOG_STOP="$rc_dir/toggler.stop"
        rm -f "$TOG_STOP" "$rc_dir/toggler.res"
        coresight_toggle_source "$rc_tog" "$TOG_STOP" "$rc_dir/toggler.res" 20000 &
        TOG_PID=$!
    fi

    # Recorded before the write, so a write that times out with the CPU
    # offline is still restored; an online CPU is left alone by the cleanup.
    cpu_hotplug_record_offlined_cpu "$rc_cpu"
    t0=$(get_monotonic_ms)
    rc_out=$(cpu_hotplug_write_state "$rc_cpu" 0 "off$rc_i" "$rc_dir")
    rc_rc=$?
    t1=$(get_monotonic_ms)
    T_OFF=$((t1 - t0))
    if [ "$rc_rc" -ne 0 ]; then
        stop_toggler
        case "$rc_out" in
            *[Bb]usy*)
                log_warn "CPU$rc_cpu cycle $rc_i: offline refused with EBUSY ($rc_out)"
                return 2
                ;;
        esac
        CYCLE_FAIL="offline of CPU$rc_cpu failed: ${rc_out:-no error text} (rc=$rc_rc)"
        return 1
    fi
    rc_n=0
    while [ "$(cpu_hotplug_read_state "$rc_cpu")" != 0 ] && [ "$rc_n" -lt 3 ]; do
        sleep 1
        rc_n=$((rc_n + 1))
    done
    if [ "$(cpu_hotplug_read_state "$rc_cpu")" != 0 ] || cpu_hotplug_in_online_mask "$rc_cpu"; then
        stop_toggler
        CYCLE_FAIL="CPU$rc_cpu is still online after the offline write was accepted"
        return 1
    fi

    # While the CPU is away its trace unit has no power: a disable must not
    # hang and an enable must be refused, see etm4_enable_sysfs().
    rc_off_state=$(cat "$rc_src/enable_source" 2>/dev/null || printf 'unreadable')
    bounded_write "$rc_src/enable_source" 0 "$rc_dir/offline-disable.err"
    rc_rc=$?
    if [ "$rc_rc" -eq 124 ]; then
        stop_toggler
        CYCLE_FAIL="disabling ${rc_src##*/} while CPU$rc_cpu is offline hung for 6 s"
        return 1
    fi
    rc_off_after=$(cat "$rc_src/enable_source" 2>/dev/null || printf 'unreadable')
    log_info "CPU$rc_cpu cycle $rc_i offline: enable_source=$rc_off_state, after disable write (rc=$rc_rc) $rc_off_after"
    if [ "$rc_off_state" = 1 ]; then
        # The per-driver hotplug model of kernels before the v7.2 CoreSight
        # rework keeps the sysfs mode across the offline; the disable just
        # written cannot reach the offline CPU and is known to wedge the
        # source once the CPU is back (qualcomm-linux/kernel#1839).
        log_info "CPU$rc_cpu cycle $rc_i offline: ${rc_src##*/} still read enable_source=1 with its CPU offline (per-driver hotplug, kernels before v7.2); the disable written now is known to wedge the source on such kernels, qualcomm-linux/kernel#1839"
    fi
    if [ "$rc_off_after" = 0 ]; then
        bounded_write "$rc_src/enable_source" 1 "$rc_dir/offline-enable.err"
        rc_rc=$?
        rc_off_enabled=$(cat "$rc_src/enable_source" 2>/dev/null || printf 'unreadable')
        log_info "CPU$rc_cpu cycle $rc_i offline: enable write rc=$rc_rc readback=$rc_off_enabled error='$(head -n 1 "$rc_dir/offline-enable.err" 2>/dev/null)'"
        if [ "$rc_rc" -eq 124 ]; then
            stop_toggler
            CYCLE_FAIL="enabling ${rc_src##*/} while CPU$rc_cpu is offline hung for 6 s"
            return 1
        fi
        if [ "$rc_rc" -eq 0 ] || [ "$rc_off_enabled" != 0 ]; then
            stop_toggler
            CYCLE_FAIL="${rc_src##*/} accepted an enable while its CPU$rc_cpu is offline (readback $rc_off_enabled)"
            return 1
        fi
    fi

    t0=$(get_monotonic_ms)
    rc_out=$(cpu_hotplug_write_state "$rc_cpu" 1 "on$rc_i" "$rc_dir")
    rc_rc=$?
    t1=$(get_monotonic_ms)
    T_ON=$((t1 - t0))
    if [ "$rc_rc" -ne 0 ]; then
        stop_toggler
        CYCLE_FAIL="online of CPU$rc_cpu failed: ${rc_out:-no error text} (rc=$rc_rc), the CPU is lost"
        return 1
    fi
    rc_n=0
    while ! cpu_hotplug_in_online_mask "$rc_cpu" && [ "$rc_n" -lt 5 ]; do
        sleep 1
        rc_n=$((rc_n + 1))
    done
    if ! cpu_hotplug_in_online_mask "$rc_cpu" || [ "$(cpu_hotplug_read_state "$rc_cpu")" != 1 ]; then
        stop_toggler
        CYCLE_FAIL="CPU$rc_cpu is not in the online mask after the online write: $(cat "$CPU_SYS/online" 2>/dev/null)"
        return 1
    fi
    # Hold the cycled CPU again at once, in case the online recreated its
    # cpuidle controls; before=1 in the report shows the hold of the whole
    # cycle survived the hotplug.
    IDLE_FILES="$rc_dir/cpuidle-online.txt $IDLE_FILES"
    rc_hold=0
    cpuidle_hold_shallow "$rc_cpu" "$rc_dir/cpuidle-online.txt" 2>/dev/null || rc_hold=$?
    if [ "$rc_hold" -ne 0 ] && [ "$rc_hold" -ne 2 ]; then
        stop_toggler
        CYCLE_FAIL="could not hold CPU$rc_cpu out of power-down idle after its online, see $rc_dir/cpuidle-online.txt"
        return 1
    fi
    if [ "$rc_hold" -eq 2 ]; then
        log_info "CPU$rc_cpu cycle $rc_i: no cpuidle state deeper than WFI after the online"
    else
        log_info "CPU$rc_cpu cycle $rc_i: cpuidle after the online, $(cpuidle_state_report "$rc_dir/cpuidle-online.txt" | tr '\n' ' ')"
    fi

    stop_toggler
    if [ -n "$rc_tog" ]; then
        if [ "$TOG_HUNG" -eq 1 ]; then
            CYCLE_FAIL="the concurrent toggler of ${rc_tog##*/} did not finish within 20 s, a source write is hung"
            return 1
        fi
        if [ ! -s "$rc_dir/toggler.res" ]; then
            CYCLE_FAIL="the concurrent toggler of ${rc_tog##*/} left no result"
            return 1
        fi
        read -r TOG_ROUNDS TOG_EF TOG_DF <"$rc_dir/toggler.res"
        log_info "CPU$rc_cpu cycle $rc_i concurrent ${rc_tog##*/}: rounds=$TOG_ROUNDS enable_fail=$TOG_EF disable_fail=$TOG_DF"
        if [ "$TOG_ROUNDS" -gt 0 ] && [ "$TOG_EF" -ge "$TOG_ROUNDS" ]; then
            CYCLE_FAIL="the concurrent source ${rc_tog##*/} could not be enabled in any of $TOG_ROUNDS rounds"
            return 1
        fi
        if [ "$TOG_EF" -gt 0 ]; then
            log_warn "CPU$rc_cpu cycle $rc_i: ${rc_tog##*/} enable failed $TOG_EF of $TOG_ROUNDS rounds"
        fi
        if [ "$TOG_DF" -gt 0 ] || [ "$(cat "$rc_tog/enable_source" 2>/dev/null)" != 0 ]; then
            CYCLE_FAIL="the concurrent source ${rc_tog##*/} was left enabled or failed $TOG_DF disables"
            return 1
        fi
    fi

    # The hotplug dropped the trace unit state: after online the source has
    # to be usable again.
    rc_after=$(cat "$rc_src/enable_source" 2>/dev/null || printf 'unreadable')
    if [ "$rc_after" != 0 ]; then
        if ! coresight_write "$rc_src/enable_source" 0; then
            CYCLE_FAIL="${rc_src##*/} cannot be disabled after CPU$rc_cpu came online (enable_source=$rc_after)"
            if [ "$rc_off_state" = 1 ]; then
                CYCLE_FAIL="$CYCLE_FAIL after the disable written while the CPU was offline, known product defect: qualcomm-linux/kernel#1839 (the source stays enabled until reboot; it is left alone and the other CPUs are still cycled)"
            fi
            WEDGED_SRC="$WEDGED_SRC $rc_src"
            return 1
        fi
    fi
    if ! coresight_write "$rc_sink/enable_sink" 1; then
        CYCLE_FAIL="re-enabling sink ${rc_sink##*/} after the hotplug failed"
        return 1
    fi
    t0=$(get_monotonic_ms)
    if ! coresight_write "$rc_src/enable_source" 1; then
        CYCLE_FAIL="${rc_src##*/} cannot be enabled again after CPU$rc_cpu came online"
        return 1
    fi
    t1=$(get_monotonic_ms)
    T_RE=$((t1 - t0))
    if ! rc_id=$(coresight_source_traceid "$rc_src"); then
        CYCLE_FAIL="${rc_src##*/} reports no trace ID after CPU$rc_cpu came online"
        return 1
    fi
    if [ "$rc_id" -lt 1 ] || [ "$rc_id" -gt 111 ]; then
        CYCLE_FAIL="${rc_src##*/} reports trace ID $rc_id after CPU$rc_cpu came online, outside the valid 1-111 range"
        return 1
    fi
    t0=$(get_monotonic_ms)
    if ! rc_msg=$(coresight_trace_enabled_source "$rc_src" "$rc_sink" "$rc_cpu" "$CS_DEV_ROOT" "$rc_dir" "$CAP_ITER"); then
        CYCLE_FAIL="capture from ${rc_src##*/} after the hotplug failed: $rc_msg"
        return 1
    fi
    t1=$(get_monotonic_ms)
    T_CAP=$((t1 - t0))
    if ! rc_msg=$(coresight_source_stream_check "$rc_dir"); then
        coresight_log_hex "CPU$rc_cpu cycle $rc_i capture" "$rc_dir/trace.bin" 64
        rc_wr=0
        rc_rmsg=$(wrap_repeat "$rc_cpu" "$rc_src" "$rc_sink" "$rc_dir" "$rc_msg") || rc_wr=$?
        case "$rc_wr:$rc_msg" in
            0:*)
                rc_msg=$rc_rmsg
                ;;
            1:*)
                CYCLE_FAIL="capture after the hotplug of CPU$rc_cpu: $rc_rmsg, while the baseline capture before the first hotplug into the same sink held $BASE_DESC: the source's trace reaches the sink after the hotplug, but not with a synchronization packet (see $rc_dir/repeat/trace.bin)"
                return 1
                ;;
            *:[0-9]*" bytes for the source trace ID "*)
                CYCLE_FAIL="capture after the hotplug of CPU$rc_cpu: $rc_msg, while the baseline capture before the first hotplug into the same sink held $BASE_DESC: the source's trace reaches the sink after the hotplug, but without the synchronization packet the trace unit emits at enable (see $rc_dir/trace.bin)"
                return 1
                ;;
            *)
                CYCLE_FAIL="capture after the hotplug of CPU$rc_cpu: $rc_msg, while the baseline capture before the first hotplug into the same sink held $BASE_DESC: the trace is lost after the hotplug (see $rc_dir/trace.bin)"
                return 1
                ;;
        esac
    fi
    log_info "CPU$rc_cpu cycle $rc_i: trace ID before=$rc_id_before after=$rc_id, $rc_msg"
    RC_KERNEL_CHECKED=1
    check_kernel "$rc_mark" "$rc_dir" || return 1
    return 0
}

# cycle_teardown <sink>: undo what one cycle left behind. A CPU that cannot
# be restored online fails the cycle that lost it, once: later cycles of
# other CPUs are not failed for it again, the final cleanup still is.
cycle_teardown() {
    stop_toggler
    # A CPU whose bring-up failed in this boot is lost at once, not retried.
    ct_keep=""
    for ct_cpu in $CPU_HOTPLUG_OFFLINED_CPUS; do
        if ct_line=$(bringup_failed "$ct_cpu"); then
            case "$LOST_CPUS " in
                *" $ct_cpu "*) ;;
                *)
                    LOST_CPUS="$LOST_CPUS $ct_cpu"
                    CYCLE_FAIL="${CYCLE_FAIL:+$CYCLE_FAIL; }CPU$ct_cpu could not be restored online, its bring-up failed in this boot ($ct_line) and it is not retried"
                    ;;
            esac
        else
            ct_keep="$ct_keep $ct_cpu"
        fi
    done
    CPU_HOTPLUG_OFFLINED_CPUS=$ct_keep
    if ! cpu_hotplug_cleanup_registered; then
        for ct_cpu in $CPU_HOTPLUG_OFFLINED_CPUS; do
            [ "$(cpu_hotplug_read_state "$ct_cpu")" != 1 ] || continue
            case "$LOST_CPUS " in
                *" $ct_cpu "*) continue ;;
            esac
            LOST_CPUS="$LOST_CPUS $ct_cpu"
            CYCLE_FAIL="${CYCLE_FAIL:+$CYCLE_FAIL; }CPU$ct_cpu could not be restored online"
        done
        # Later cycles do not retry a lost CPU (each try can take the 5 s
        # arm64 online timeout); restore_all tries it once more at the end.
        ct_keep=""
        for ct_cpu in $CPU_HOTPLUG_OFFLINED_CPUS; do
            case "$LOST_CPUS " in
                *" $ct_cpu "*) ;;
                *) ct_keep="$ct_keep $ct_cpu" ;;
            esac
        done
        CPU_HOTPLUG_OFFLINED_CPUS=$ct_keep
    fi
    # A source that cannot be disabled is failed once and dropped from the
    # sources this run owns: every later write only drives it further from
    # recovery, and failing every later cycle for it would hide the CPUs
    # that still work.
    ct_keep=""
    for ct_src in $OWNED_SRC; do
        case "$WEDGED_SRC " in
            *" $ct_src "*) continue ;;
        esac
        if [ "$(cat "$ct_src/enable_source" 2>/dev/null)" != 0 ] &&
           ! coresight_write "$ct_src/enable_source" 0; then
            CYCLE_FAIL="${CYCLE_FAIL:+$CYCLE_FAIL; }could not disable ${ct_src##*/}, it is left alone from now on"
            WEDGED_SRC="$WEDGED_SRC $ct_src"
            continue
        fi
        ct_keep="$ct_keep $ct_src"
    done
    OWNED_SRC=$ct_keep
    if [ "$(cat "$1/enable_sink" 2>/dev/null)" != 0 ]; then
        coresight_write "$1/enable_sink" 0 ||
            CYCLE_FAIL="${CYCLE_FAIL:+$CYCLE_FAIL; }could not disable ${1##*/}"
    fi
    # Newest first, see restore_all. cpuidle_release empties a restored file;
    # a file that could not be restored stays listed for restore_all, after
    # the next cycle's files, so the values found first are still written
    # back last.
    ct_left=""
    for ct_idle in $IDLE_FILES; do
        if ! cpuidle_release "$ct_idle" 2>/dev/null; then
            ct_left="${ct_left:+$ct_left }$ct_idle"
            CYCLE_FAIL="${CYCLE_FAIL:+$CYCLE_FAIL; }could not restore the cpuidle states recorded in $ct_idle"
        fi
    done
    IDLE_FILES=$ct_left
}

tested=0
busy=0
peerless=0
no_route=0
# CPUs whose baseline capture failed or held no trace, and CPUs left out
# because a CPU was lost.
untraced=""
lost_left_out=""
BASE_DESC=""
cycles_run=0
# Policies already covered as "<policy>=<cpu>" words, for --cpus policy.
covered=" "
tested_cpus=""
not_selected=""
# CPUs left out by the time budget, or with --cpus policy the policies left
# out, named by their first candidate CPU; budget_stop is set once the
# budget has stopped the run.
budget_left_out=""
budget_stop=0
budget_partial=""
# Longest wall time of one cycle with its teardown, the estimate the time
# budget is checked with before the next cycle or CPU is started.
cycle_max_ms=0
# fd_count_min: the fewest descriptors of this shell over three samples.
# A sample can still see the write end of its own command substitution
# pipe, which the shell closes only after the fork, so one sample can read
# one too many; a real leak is in every sample.
fd_count_min() {
    fcm_min=$(cpufreq_fd_count)
    fcm_i=1
    while [ "$fcm_i" -lt 3 ]; do
        fcm_n=$(cpufreq_fd_count)
        [ "$fcm_n" -ge "$fcm_min" ] || fcm_min=$fcm_n
        fcm_i=$((fcm_i + 1))
    done
    printf '%s\n' "$fcm_min"
}
fd_before=""
[ "$HOTPLUG_FD_CHECK" -ne 1 ] || fd_before=$(fd_count_min)
while read -r name cpu policy; do
    src="$CS_ROOT/$name"
    if [ "$CPUS" = policy ]; then
        case "$budget_left_out, " in
            "$policy ("*|*", $policy ("*)
                log_info "CPU$cpu ($name, $policy): not cycled, $policy was left out by the time budget"
                not_selected="$not_selected $cpu"
                continue
                ;;
        esac
        case "$covered" in
            *" $policy="*)
                by=${covered#* "$policy"=}
                log_info "CPU$cpu ($name, $policy): not cycled, $policy is covered by CPU${by%% *} (--cpus all cycles every CPU)"
                not_selected="$not_selected $cpu"
                continue
                ;;
        esac
    fi
    # A lost CPU leaves the system degraded (on glymur-crd, offlining a CPU
    # with CPU0 lost reset the SoC), so no further CPU is hot-plugged.
    if [ -n "$LOST_CPUS" ]; then
        log_warn "CPU$cpu ($name): not cycled, CPU${LOST_CPUS# } was lost and no further CPU is hot-plugged"
        lost_left_out="$lost_left_out $cpu"
        continue
    fi
    if [ "$budget_stop" -eq 0 ]; then
        cycle_max_s=$(((cycle_max_ms + 999) / 1000))
        # CYCLES cycles and the baseline capture, which is shorter than a cycle.
        if [ "$MAX_SECONDS" -gt 0 ] && ! time_budget_fits "$HOTPLUG_START_S" "$MAX_SECONDS" $(((CYCLES + 1) * cycle_max_s)) >/dev/null; then
            log_warn "CPU$cpu ($name): not started, its baseline capture and $CYCLES cycles of up to ${cycle_max_s} s each would end past the --max-seconds $MAX_SECONDS time budget ($(($(get_monotonic_seconds) - HOTPLUG_START_S)) s elapsed)"
            budget_stop=1
        fi
    fi
    if [ "$budget_stop" -eq 1 ]; then
        if [ "$CPUS" = policy ]; then
            # The first candidate stands for its policy, the others of the
            # policy are not selected.
            budget_left_out="${budget_left_out:+$budget_left_out, }$policy (CPU$cpu)"
        else
            budget_left_out="${budget_left_out:+$budget_left_out }$cpu"
        fi
        continue
    fi
    case "$WEDGED_SRC " in
        *" $src "*)
            test_result_record FAIL "CPU$cpu ($name): not cycled, $name was wedged earlier in this run (see the FAIL above that names it) and no sysfs write clears it"
            untraced="$untraced $cpu"
            continue
            ;;
    esac
    coresight_log_device "$CS_ROOT" "$name"
    if ! pair=$(coresight_find_pair "$CS_ROOT" "$CS_DEV_ROOT" "$name" "$SINK_ARG" 2>"$OUT_DIR/route-$name.err"); then
        # Output connections exist only between available, registered
        # device-tree nodes (of_coresight_parse_endpoint), so the device
        # tree describes no enabled route from this ETM to a readable sink.
        outs=$(coresight_out_targets "$src" | tr '\n' ' ')
        if [ -n "$SINK" ]; then
            test_result_record SKIP "CPU$cpu ($name): not traced, no output-connection route from $name to --sink $SINK ($name outputs: ${outs:-none}), choose a sink that $name reaches or leave --sink unset, see $CS_ROOT/$name/connections"
        else
            test_result_record SKIP "CPU$cpu ($name): not traced, no output-connection route to a readable sink ($(tail -n 1 "$OUT_DIR/route-$name.err"); $name outputs: ${outs:-none}), the device tree enables no route from $name to a sink (a link or sink node on the way is disabled or not registered, or the sink has no device node), see $CS_ROOT/$name/connections"
        fi
        no_route=$((no_route + 1))
        continue
    fi
    sink_tail=${pair#*|}
    sink=${sink_tail%%|*}

    # Baseline before the first hotplug, through the same source, sink and
    # capture as the cycles: the hotplug cycles of a CPU are only judged
    # when its trace reaches the sink before any hotplug. Without --sink,
    # every other ETF and ETR the source reaches is tried in turn.
    try_sinks=${sink##*/}
    if [ -z "$SINK" ]; then
        # Named for the STM it was added for, it serves any source device.
        for bsink in $(coresight_stm_reachable_sinks "$CS_ROOT" "$CS_DEV_ROOT" "$name"); do
            [ "$bsink" = "${sink##*/}" ] || try_sinks="$try_sinks $bsink"
        done
    fi
    OWNED_SRC="$OWNED_SRC $src"
    CAP_ITER=10000
    base_sink=""
    base_tried=""
    base_captured=0
    base_fail=0
    # The sinks whose capture ran without the trace, as "sink<TAB>route<TAB>
    # result" lines: each is a FAIL once another sink holds the trace.
    base_empty="$OUT_DIR/cpu$cpu/baseline-no-trace.txt"
    if ! { mkdir -p "$OUT_DIR/cpu$cpu" && : >"$base_empty"; }; then
        finish FAIL "Cannot write $base_empty"
    fi
    # The sysfs filter the ETM keeps from earlier sessions.
    bconf=$(coresight_source_config "$src")
    for bsink in $try_sinks; do
        OWNED_SINK="$OWNED_SINK $CS_ROOT/$bsink"
        broute=$(coresight_route_path "$src" "$bsink") || broute="no output-connection route from $name to $bsink"
        log_info "CPU$cpu baseline: $name into $bsink, route $broute, $name config $bconf"
        CYCLE_FAIL=""
        run_baseline "$cpu" "$src" "$CS_ROOT/$bsink" "$OUT_DIR/cpu$cpu/baseline-$bsink"
        base_rc=$?
        cycle_teardown "$CS_ROOT/$bsink"
        if [ "$base_rc" -ne 4 ] && ! check_kernel "$BASE_MARK" "$OUT_DIR/cpu$cpu/baseline-$bsink"; then
            base_rc=4
        fi
        if [ "$base_rc" -eq 4 ] || [ -n "$CYCLE_FAIL" ]; then
            test_result_record FAIL "CPU$cpu ($name) baseline capture into $bsink: $CYCLE_FAIL, see $OUT_DIR/cpu$cpu/baseline-$bsink"
            base_fail=1
            break
        fi
        log_info "CPU$cpu baseline into $bsink: $BASE_MSG"
        if [ "$base_rc" -eq 0 ]; then
            base_sink=$bsink
            BASE_DESC=$BASE_MSG
            break
        fi
        if [ "$base_rc" -eq 1 ]; then
            base_captured=1
            printf '%s\t%s\t%s\n' "$bsink" "$broute" "$BASE_MSG" >>"$base_empty"
        fi
        [ ! -s "$OUT_DIR/cpu$cpu/baseline-$bsink/trace.bin" ] ||
            coresight_log_hex "CPU$cpu baseline $bsink" "$OUT_DIR/cpu$cpu/baseline-$bsink/trace.bin" 64
        base_tried="${base_tried:+$base_tried; }$bsink: $BASE_MSG"
    done
    if [ "$base_fail" -eq 1 ]; then
        untraced="$untraced $cpu"
        continue
    fi
    if [ -z "$base_sink" ]; then
        if [ "$base_captured" -eq 1 ]; then
            test_result_record FAIL "CPU$cpu ($name): no trace for $name with an alignment synchronization packet before any hotplug in any sink it reaches ($base_tried; routes logged above). The device tree enables $name and every component of its routes (output connections exist only between available, registered device-tree nodes) and the kernel built and enabled the route on each enable it accepted ($name config $bconf), so the trace is missing without any hotplug: an ETM, route or firmware defect, or a filter left in that config by an earlier session. The hotplug cycles of CPU$cpu were not run, see $OUT_DIR/cpu$cpu"
        else
            test_result_record FAIL "CPU$cpu ($name): $name could not be enabled into any sink it reaches before any hotplug ($base_tried), the hotplug cycles of CPU$cpu were not run, see $OUT_DIR/cpu$cpu"
        fi
        untraced="$untraced $cpu"
        continue
    fi
    # The route into a sink that captured nothing was built and enabled
    # while another sink holds the trace: the trace is lost on that route
    # without any hotplug.
    while IFS="$(printf '\t')" read -r e_sink e_route e_msg; do
        case "$e_msg" in
            wrapped*|[0-9]*" bytes for the source trace ID "*)
                # The ID has data in that sink: the route carries the trace.
                test_result_record FAIL "CPU$cpu ($name): the capture of $name in $e_sink before any hotplug holds data for its trace ID but no alignment synchronization packet ($e_msg) through the route $e_route ($name config $bconf), while $base_sink holds the trace with one: the route carries the trace, the synchronization packet is missing from what $e_sink returned. The hotplug cycles of CPU$cpu use $base_sink, see $OUT_DIR/cpu$cpu/baseline-$e_sink"
                continue
                ;;
        esac
        test_result_record FAIL "CPU$cpu ($name): no trace for $name in $e_sink before any hotplug ($e_msg) although the kernel built and enabled the route $e_route ($name config $bconf), while $base_sink holds it: the trace is lost on the route into $e_sink without any hotplug, an ETM, route or firmware defect. The hotplug cycles of CPU$cpu use $base_sink, see $OUT_DIR/cpu$cpu/baseline-$e_sink"
    done <"$base_empty"
    if [ "$base_sink" != "${sink##*/}" ]; then
        log_warn "CPU$cpu: no trace for $name in its first sink ($base_tried), the cycles use $base_sink, which holds it"
    fi
    sink="$CS_ROOT/$base_sink"
    tog=""
    rc_tog_cpu=""
    if [ "$CONCURRENT" -eq 1 ]; then
        while read -r tname tcpu; do
            [ "$tcpu" != "$cpu" ] || continue
            # A peer on an offline CPU, for example one lost earlier, cannot
            # be enabled and would fail this CPU for it.
            [ "$(cpu_hotplug_read_state "$tcpu")" != 0 ] || continue
            case "$WEDGED_SRC " in
                *" $CS_ROOT/$tname "*) continue ;;
            esac
            if coresight_find_pair "$CS_ROOT" "$CS_DEV_ROOT" "$tname" "$sink" >/dev/null 2>&1; then
                tog="$CS_ROOT/$tname"
                rc_tog_cpu=$tcpu
                break
            fi
        done <"$OUT_DIR/cpu-sources.txt"
    fi
    if [ "$HOTPLUG_REQUIRE_PEER" -eq 1 ] && [ -z "$tog" ]; then
        log_warn "CPU$cpu: no other CPU source shares ${sink##*/}, skipped, this suite needs a concurrent peer"
        peerless=$((peerless + 1))
        continue
    fi
    OWNED_SRC="$OWNED_SRC${tog:+ $tog}"
    tog_desc=none
    [ -z "$tog" ] || tog_desc="${tog##*/} on CPU$rc_tog_cpu"
    log_info "CPU$cpu: source=$name sink=${sink##*/} concurrent source=$tog_desc, $CYCLES cycles"
    if [ "$CONCURRENT" -eq 1 ] && [ -z "$tog" ]; then
        log_warn "CPU$cpu: no other CPU source shares ${sink##*/}, the concurrent enable/disable is not exercised for this CPU"
    fi
    if [ "$cpu" = 0 ]; then
        log_warn "CPU0: the boot CPU is about to be cycled. On a board with qualcomm-linux/kernel#1744 (glymur, CPU0 does not come back online: 'CPU0: failed in unknown state', or PSCI -22 on a retry, or a NULL pointer dereference in the idle path right after it booted) the online can panic or reset the SoC and no result file is then published: a reset here is that known defect, the verdicts of the other CPUs are above"
    fi
    cpu_failed=0
    cpu_done=0
    cpu_stop=""
    i=1
    while [ "$i" -le "$CYCLES" ]; do
        cycle_max_s=$(((cycle_max_ms + 999) / 1000))
        if [ "$MAX_SECONDS" -gt 0 ] && ! time_budget_fits "$HOTPLUG_START_S" "$MAX_SECONDS" "$cycle_max_s" >/dev/null; then
            cpu_stop=budget
            log_warn "CPU$cpu: cycle $i not started, a cycle of up to ${cycle_max_s} s would end past the --max-seconds $MAX_SECONDS time budget ($(($(get_monotonic_seconds) - HOTPLUG_START_S)) s elapsed)"
            break
        fi
        CYCLE_FAIL=""
        cyc_t0=$(get_monotonic_ms)
        run_cycle "$cpu" "$src" "$sink" "$i" "$tog"
        cyc_rc=$?
        cycle_teardown "$sink"
        cyc_ms=$(($(get_monotonic_ms) - cyc_t0))
        [ "$cyc_ms" -le "$cycle_max_ms" ] || cycle_max_ms=$cyc_ms
        cycles_run=$((cycles_run + 1))
        res=PASS
        if [ "$cyc_rc" -eq 2 ]; then
            res=BUSY
        elif [ "$cyc_rc" -ne 0 ] || [ -n "$CYCLE_FAIL" ]; then
            res=FAIL
            # A cycle that failed before its kernel check still has its
            # window scanned, so the reason carries the kernel evidence
            # (for example "CPU0: failed to come online").
            if [ "${RC_KERNEL_CHECKED:-0}" -eq 0 ]; then
                check_kernel "$rc_mark" "$OUT_DIR/cpu$cpu/cycle$i" || true
            fi
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$cpu" "$i" "$T_OFF" "$T_ON" "$T_RE" "$T_CAP" "$TOG_ROUNDS" "$TOG_EF" "$TOG_DF" "$res" >>"$TABLE"
        log_info "CPU$cpu cycle $i/$CYCLES: $res offline=${T_OFF}ms online=${T_ON}ms reenable=${T_RE}ms capture=${T_CAP}ms toggler=$TOG_ROUNDS/$TOG_EF/$TOG_DF"
        if [ "$res" = BUSY ]; then
            busy=$((busy + 1))
            cpu_stop=busy
            break
        fi
        if [ "$res" = FAIL ]; then
            case "$LOST_CPUS " in
                *" $cpu "*)
                    if ki=$(cpu_hotplug_known_issue "$cpu" "$CYCLE_FAIL" "$OUT_DIR/cpu$cpu/cycle$i/kernel.log"); then
                        CYCLE_FAIL="$CYCLE_FAIL; known product defect: $ki"
                    fi
                    ;;
            esac
            test_result_record FAIL "CPU$cpu ($name) cycle $i of $CYCLES: $CYCLE_FAIL, see $OUT_DIR/cpu$cpu/cycle$i"
            cpu_failed=1
            break
        fi
        cpu_done=$((cpu_done + 1))
        i=$((i + 1))
    done
    if [ "$cpu_stop" = busy ] && [ "$cpu_done" -gt 0 ]; then
        test_result_record SKIP "CPU$cpu ($name): offline refused with EBUSY after $cpu_done of $CYCLES requested cycles, the remaining cycles were not run, see $OUT_DIR/cpu$cpu"
    fi
    if [ "$cpu_stop" = budget ]; then
        test_result_record SKIP "CPU$cpu ($name): the --max-seconds $MAX_SECONDS time budget ended the run after $cpu_done of $CYCLES cycles (each passed), the remaining cycles were not run, see $OUT_DIR/cpu$cpu"
        budget_partial=$cpu
        covered="$covered$policy=$cpu "
        # Every later CPU is left out as well.
        budget_stop=1
    fi
    if [ "$cpu_failed" -eq 1 ] || [ "$cpu_done" -eq "$CYCLES" ]; then
        tested=$((tested + 1))
        tested_cpus="$tested_cpus $cpu"
        covered="$covered$policy=$cpu "
    fi
    if [ "$cpu_failed" -eq 0 ] && [ "$cpu_done" -eq "$CYCLES" ]; then
        test_result_record PASS "CPU$cpu ($name): $CYCLES offline/online cycles with the source re-enabled and a trace ID capture after each${tog:+, ${tog##*/} toggling concurrently}"
    fi
done <"$OUT_DIR/candidates.txt"

echo "Cycle table ($TABLE):"
cat "$TABLE"
for col in 3 4 5 6; do
    awk -F'\t' -v c="$col" 'NR > 1 && $10 == "PASS" { print $c }' "$TABLE" | sort -n |
        awk -v c="$col" '
            BEGIN { split("offline_ms online_ms reenable_ms capture_ms", n, " ") }
            { v[NR] = $1 }
            END {
                if (NR == 0) exit
                printf "[summary] %s: samples=%d min=%d median=%d max=%d\n", n[c - 2], NR, v[1], v[int((NR + 1) / 2)], v[NR]
            }'
done

budget_what=CPUs
[ "$CPUS" != policy ] || budget_what="CPUFreq policies"
if [ -n "$lost_left_out" ]; then
    test_result_record SKIP "CPUs${lost_left_out} were not cycled: CPU${LOST_CPUS# } was lost and no further CPU is hot-plugged on a degraded system; reboot the board and run with --cpus to cover them"
fi
if [ -n "$budget_left_out" ]; then
    test_result_record SKIP "The --max-seconds $MAX_SECONDS time budget left no room to start $budget_what $budget_left_out, $CYCLES cycles each of up to $(((cycle_max_ms + 999) / 1000)) s: they were not cycled, raise --max-seconds or narrow --cpus"
fi
log_info "Run summary: $cycles_run cycles run in $(($(get_monotonic_seconds) - HOTPLUG_START_S)) s, CPUs completed or failed:${tested_cpus:- none}, without a baseline trace (not cycled):${untraced:- none}, lost:${LOST_CPUS:- none}, left out after a lost CPU:${lost_left_out:- none}, stopped by the time budget: ${budget_partial:-none}, left out by the time budget: ${budget_left_out:-none}, not selected by --cpus policy:${not_selected:- none}, boot CPU0 left out by --include-boot-cpu 0: $boot_left_word (cpus=$CPUS include_boot_cpu=$INCLUDE_BOOT_CPU cycles=$CYCLES max_seconds=$MAX_SECONDS)"

if [ "$HOTPLUG_FD_CHECK" -eq 1 ] && [ "$tested" -gt 0 ]; then
    fd_after=$(fd_count_min)
    log_info "Open descriptors of the test shell: before=$fd_before after=$fd_after"
    if [ "$fd_after" -gt "$fd_before" ]; then
        test_result_record FAIL "The test shell leaked descriptors over $CYCLES cycles: $fd_before before, $fd_after after"
    fi
fi
if [ "$tested" -eq 0 ] && [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    budget_why=""
    [ -z "$budget_partial" ] || budget_why=", CPU$budget_partial stopped by the --max-seconds $MAX_SECONDS time budget before its last cycle"
    [ -z "$budget_left_out" ] || budget_why="$budget_why, $budget_what $budget_left_out not started within the --max-seconds $MAX_SECONDS time budget"
    finish SKIP "No traced CPU completed its hotplug cycles: $peerless without a concurrent peer source, $busy offline refusals with EBUSY, $no_route without a route to a readable sink${SINK:+ ending at $SINK}$budget_why, see $OUT_DIR"
fi
finish
