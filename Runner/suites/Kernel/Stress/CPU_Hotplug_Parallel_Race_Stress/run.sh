#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Race CPU hotplug on every hot-pluggable CPU at once: one worker per CPU,
# all started by one flag and stopped at one deadline, takes its CPU offline
# and at once back online, so PSCI CPU_ON reaches the firmware as soon as
# CPU_OFF completed, while the other CPUs go down and up around it, under a
# CPU load on every online CPU. One CPU stays online. Every write pair is
# time bounded; a hang, a rejected write, a CPU that does not come back, an
# online mask that is not restored, a load that died or a hotplug, PSCI,
# lockup or stall report in the kernel log fails.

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

TESTNAME="CPU_Hotplug_Parallel_Race_Stress"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DURATION=300
WRITE_TIMEOUT=20
LOAD=1
SEL_CPUS=""
IGNORE=""

usage() {
    cat <<EOF
Usage: $0 [--duration S] [--write-timeout S] [--load 0|1] [--cpus LIST]
          [--ignore REGEX] [--help]

  --duration S       Length of the race, 10 to 86400 (default $DURATION)
  --write-timeout S  Bound for one offline or online write, 2 to 600
                     (default $WRITE_TIMEOUT); a pair gets twice this
  --load 0|1         1 keeps every online CPU busy during the race, with
                     stress-ng when the image has it, else one shell loop per
                     CPU (default $LOAD)
  --cpus LIST        Hot-pluggable CPUs to race, Linux CPU list such as 1-7
                     (default: every online CPU with a writable cpuN/online,
                     less the lowest one when all of them are)
  --ignore REGEX     Extended regex of kernel log lines not to count as
                     faults (default: none)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --duration|--write-timeout|--load|--cpus|--ignore)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --duration) DURATION=$2 ;;
                --write-timeout) WRITE_TIMEOUT=$2 ;;
                --load) LOAD=$2 ;;
                --cpus) SEL_CPUS=$2 ;;
                --ignore) IGNORE=$2 ;;
            esac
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
is_decimal_in_range "$DURATION" 10 86400 || test_result_finish FAIL "--duration must be 10 to 86400, got '$DURATION'"
is_decimal_in_range "$WRITE_TIMEOUT" 2 600 || test_result_finish FAIL "--write-timeout must be 2 to 600, got '$WRITE_TIMEOUT'"
case "$LOAD" in
    0|1) ;;
    *) test_result_finish FAIL "--load must be 0 or 1, got '$LOAD'" ;;
esac
if [ -n "$IGNORE" ]; then
    printf '\n' | grep -E -- "$IGNORE" >/dev/null 2>&1
    [ "$?" -le 1 ] || test_result_finish FAIL "--ignore is not a valid extended regular expression: '$IGNORE'"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr cat sort wc sleep kill; then
    test_result_finish SKIP "Image-provided utilities for CPU hotplug are unavailable (awk grep sed tr cat sort wc sleep kill)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
# Seed, then sync, the wall clock before the first log line, so the log
# timestamps line up with the host; every deadline below is monotonic.
CLOCK_DIAG_FILE="$OUT_DIR/clock-diag.txt"
ensure_reasonable_clock || log_warn "The wall clock could not be seeded (see $CLOCK_DIAG_FILE); timestamps may be wrong, deadlines are monotonic"
wait_for_time_sync || log_info "Wall clock not synchronized, continuing (deadlines are monotonic)"
log_info "Wall clock: $(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null)"
log_info "Evidence: $OUT_DIR"

[ "$(id -u)" -eq 0 ] || test_result_finish FAIL "CPU hotplug needs root to write /sys/devices/system/cpu/cpuN/online"
BASE_ONLINE=$(read_first_line /sys/devices/system/cpu/online)
kernel_cpu_list_valid "$BASE_ONLINE" ||
    test_result_finish FAIL "/sys/devices/system/cpu/online is unreadable or malformed ('$BASE_ONLINE')"
ONLINE=$(expand_cpu_list "$BASE_ONLINE" | tr '\n' ' ')
online_count=$(printf '%s\n' "$ONLINE" | wc -w | tr -d '[:space:]')
CAPABLE=$(cpu_hotplug_capable_cpus | tr '\n' ' ')
cap_count=$(printf '%s\n' "$CAPABLE" | wc -w | tr -d '[:space:]')
if [ "$cap_count" -eq 0 ]; then
    hp_cfg=$(kernel_config_state CONFIG_HOTPLUG_CPU 2>/dev/null || printf 'unknown\n')
    if [ "$hp_cfg" = y ]; then
        test_result_finish FAIL "CONFIG_HOTPLUG_CPU=y but no online CPU of $BASE_ONLINE has a writable cpuN/online, the enable method refused hotplug for every CPU"
    fi
    test_result_finish SKIP "No online CPU has a writable cpuN/online (CONFIG_HOTPLUG_CPU=$hp_cfg)"
fi

if [ -n "$SEL_CPUS" ]; then
    kernel_cpu_list_valid "$SEL_CPUS" || test_result_finish FAIL "--cpus '$SEL_CPUS' is not a CPU list"
    RACE=$(expand_cpu_list "$SEL_CPUS" | sort -n -u | tr '\n' ' ')
    for rc_cpu in $RACE; do
        case " $CAPABLE " in
            *" $rc_cpu "*) ;;
            *) test_result_finish FAIL "--cpus: CPU$rc_cpu is not an online hot-pluggable CPU (hot-pluggable: $CAPABLE)" ;;
        esac
    done
    [ "$(printf '%s\n' "$RACE" | wc -w)" -lt "$online_count" ] ||
        test_result_finish FAIL "--cpus '$SEL_CPUS' names every online CPU, one must stay online"
else
    RACE=$CAPABLE
    if [ "$cap_count" -ge "$online_count" ]; then
        # Every online CPU is hot-pluggable: keep the lowest, normally the
        # boot CPU, online, since the last online CPU cannot go offline.
        keep=$(printf '%s\n' "$CAPABLE" | tr ' ' '\n' | grep . | sort -n | head -n 1)
        RACE=$(printf '%s\n' "$CAPABLE" | tr ' ' '\n' | grep . | grep -vx "$keep" | tr '\n' ' ')
    fi
fi
race_count=$(printf '%s\n' "$RACE" | wc -w | tr -d '[:space:]')
[ "$race_count" -ge 2 ] ||
    test_result_finish SKIP "Only $race_count CPU can race (online $BASE_ONLINE, hot-pluggable: $CAPABLE, one stays online); a parallel race needs two, CPU_Hotplug_Stability covers one CPU"
log_info "Kernel: $(uname -r), online: $BASE_ONLINE, hot-pluggable: $CAPABLE"
log_info "Racing CPUs: $RACE for $DURATION s, write bound ${WRITE_TIMEOUT} s, load: $([ "$LOAD" -eq 1 ] && printf 'on' || printf 'off')"
cpu_hotplug_log_topology 2>/dev/null || true

PAIR_POLL=0.02
sleep 0.001 2>/dev/null || PAIR_POLL=1
# The bound counts polls, and each poll also forks, so with 20 ms polls a
# hung pair can take several times its nominal bound to be stopped: give
# the workers four pair bounds past the deadline before they are killed.
if [ "$PAIR_POLL" = 1 ]; then
    WAIT_MARGIN=$((2 * WRITE_TIMEOUT + 30))
else
    WAIT_MARGIN=$((8 * WRITE_TIMEOUT + 30))
fi
log_info "Console loglevel (/proc/sys/kernel/printk): $(tr -s '[:space:]' ' ' </proc/sys/kernel/printk 2>/dev/null)"
log_info "Workers get $WAIT_MARGIN s past the deadline to finish their last pair (pair bound $((2 * WRITE_TIMEOUT)) s counted in $PAIR_POLL s polls)"

GO_FLAG="$OUT_DIR/go"
WORKER_PIDS=""
LOAD_PIDS=""
KMSG_PID=""
# stop_tasks
# Stop the workers, the load and the kernel log reader, and wait for them.
stop_tasks() {
    rm -f "$GO_FLAG"
    : >"$OUT_DIR/kmsg-stop" 2>/dev/null
    # The reader's cat runs in its own child: stop it by its recorded pid.
    st_cat=$(cat "$OUT_DIR/kmsg-cat.pid" 2>/dev/null)
    is_unsigned_number "$st_cat" && kill "$st_cat" 2>/dev/null
    for st_pid in $WORKER_PIDS $LOAD_PIDS $KMSG_PID; do
        kill "$st_pid" 2>/dev/null || true
    done
    for st_pid in $WORKER_PIDS $LOAD_PIDS $KMSG_PID; do
        wait "$st_pid" 2>/dev/null || true
    done
    WORKER_PIDS=""
    LOAD_PIDS=""
    KMSG_PID=""
}

cpu_hotplug_reset_registry
for rc_cpu in $RACE; do
    cpu_hotplug_record_offlined_cpu "$rc_cpu"
done
# cleanup
# Stop owned tasks, then bring every raced CPU back online.
cleanup() {
    stop_tasks
    if ! cpu_hotplug_cleanup_registered; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "CPU hotplug race interrupted"' HUP INT TERM

# The race logs more than the ring buffer holds: stream /dev/kmsg for the
# whole run, at a raised priority so the load cannot starve the reader. A
# reader that falls behind gets EPIPE and is restarted; records are kept
# once by sequence number.
MARK=$(kernel_log_mark 2>/dev/null || printf '0\n')
# A numeric mark is a line count (no writable /dev/kmsg), not a token.
case "$MARK" in
    testkit-log-mark-*) KMSG_TOKEN=$MARK ;;
    *) KMSG_TOKEN="" ;;
esac
KMSG_RAW="$OUT_DIR/kmsg-stream.txt"
: >"$KMSG_RAW"
rm -f "$OUT_DIR/kmsg-stop"
if [ -r /dev/kmsg ]; then
    nice_cmd=""
    command -v nice >/dev/null 2>&1 && nice -n -10 true 2>/dev/null && nice_cmd="nice -n -10"
    log_info "Kernel log reader: ${nice_cmd:+$nice_cmd }cat /dev/kmsg >>$KMSG_RAW (restarted when it falls behind, marker ${KMSG_TOKEN:-<none, numeric mark $MARK>})"
    (
        while [ ! -e "$OUT_DIR/kmsg-stop" ]; do
            # shellcheck disable=SC2086 # nice_cmd is empty or "nice -n -10".
            $nice_cmd cat /dev/kmsg 2>/dev/null &
            printf '%s\n' "$!" >"$OUT_DIR/kmsg-cat.pid"
            wait "$!"
            [ -e "$OUT_DIR/kmsg-stop" ] || sleep 0.1 2>/dev/null || sleep 1
        done
    ) >>"$KMSG_RAW" &
    KMSG_PID=$!
fi

if [ "$LOAD" -eq 1 ]; then
    if command -v stress-ng >/dev/null 2>&1; then
        load_cmd="stress-ng --cpu $online_count --timeout $((DURATION + WAIT_MARGIN + 60))s"
        log_info "Load command: $load_cmd >$OUT_DIR/stress-ng.log 2>&1 &"
        # shellcheck disable=SC2086 # load_cmd is split into its arguments.
        $load_cmd >"$OUT_DIR/stress-ng.log" 2>&1 &
        LOAD_PIDS=$!
        LOAD_KIND="stress-ng --cpu $online_count (pid $LOAD_PIDS)"
    else
        log_info "Load command, once per online CPU: sh -c 'while :; do :; done' &"
        for _ in $ONLINE; do
            sh -c 'while :; do :; done' >/dev/null 2>&1 &
            LOAD_PIDS="$LOAD_PIDS $!"
        done
        LOAD_KIND="$online_count unpinned shell loops (stress-ng is not in the image)"
    fi
    log_info "Load: $LOAD_KIND"
fi

# race_worker <cpu> <dir> <deadline-s>
# After the start flag, offline then online <cpu> in one bounded child
# until <deadline-s>, one "n rc ms" line per pair in <dir>/cycles.tsv.
# Ends with "cpu cycles failures hung max_ms" in <dir>/summary.
# shellcheck disable=SC2317
race_worker() {
    rw_cpu=$1
    rw_dir=$2
    rw_end=$3
    rw_ctl=$(cpu_hotplug_control_file "$rw_cpu")
    rw_n=0
    rw_fail=0
    rw_hung=0
    rw_max=0
    # A pair takes tens of ms: poll it at PAIR_POLL (20 ms), not the default
    # 1 s, so the race is not paced by the poll.
    # shellcheck disable=SC2034 # Read by run_with_bounded_timeout.
    BOUNDED_TIMEOUT_POLL_INTERVAL=$PAIR_POLL
    : >"$rw_dir/cycles.tsv"
    rw_w=0
    while [ ! -e "$GO_FLAG" ] && [ "$rw_w" -lt 300 ]; do
        sleep 0.1 2>/dev/null || sleep 1
        rw_w=$((rw_w + 1))
    done
    while [ -e "$GO_FLAG" ] && [ "$(get_monotonic_seconds)" -lt "$rw_end" ]; do
        rw_t0=$(get_monotonic_ms)
        # Not in a command substitution: a writer stuck in the kernel keeps
        # its output open, and $( ) would wait on it for ever.
        # shellcheck disable=SC2016 # Positional arguments belong to the child shell.
        # The child records its pid first, so main can still capture and
        # stop a writer whose worker it had to kill.
        run_with_bounded_timeout_capture "$((2 * WRITE_TIMEOUT))" "$rw_dir/pair.process" sh -c '
            printf "%s\n" "$$" >"$2"
            printf "0\n" >"$1" || { echo "offline write rejected"; exit 3; }
            printf "1\n" >"$1" || { echo "online write rejected"; exit 4; }
        ' sh "$rw_ctl" "$rw_dir/pair.pid" >"$rw_dir/pair.out" 2>&1
        rw_rc=$?
        rw_out=$(cat "$rw_dir/pair.out" 2>/dev/null)
        rw_ms=$(($(get_monotonic_ms) - rw_t0))
        rw_n=$((rw_n + 1))
        [ "$rw_ms" -le "$rw_max" ] || rw_max=$rw_ms
        printf '%s\t%s\t%s\n' "$rw_n" "$rw_rc" "$rw_ms" >>"$rw_dir/cycles.tsv"
        # 124: the pair was stopped at its bound; 125 after the bound: it
        # could not be stopped (a writer in uninterruptible sleep).
        if [ "$rw_rc" -eq 124 ] || [ "${BOUNDED_TIMEOUT_EXPIRED:-0}" = 1 ]; then
            rw_hung=1
            printf 'pair %s: the offline/online writes did not return within %s s\n' "$rw_n" "$((2 * WRITE_TIMEOUT))" >>"$rw_dir/failures.txt"
            bounded_timeout_log_wait_state "CPU$rw_cpu-pair" "$rw_dir/pair.process" >>"$rw_dir/failures.txt" 2>&1
            break
        fi
        rw_state=$(cpu_hotplug_read_state "$rw_cpu")
        if [ "$rw_rc" -ne 0 ] || [ "$rw_state" != 1 ]; then
            rw_fail=$((rw_fail + 1))
            printf 'pair %s: rc %s, cpu%s/online reads "%s" after the pair: %s\n' "$rw_n" "$rw_rc" "$rw_cpu" "$rw_state" "$(printf '%s' "$rw_out" | tr '\n' ' ')" >>"$rw_dir/failures.txt"
            # Bring it back before the next pair; a CPU that stays offline,
            # or a recovery write that hangs, ends this worker.
            printf 'pair %s: recovery: %s (bound %s s)\n' "$rw_n" "printf 1 >$rw_ctl" "$WRITE_TIMEOUT" >>"$rw_dir/failures.txt"
            # shellcheck disable=SC2016 # Positional arguments belong to the child shell.
            run_with_bounded_timeout_capture "$WRITE_TIMEOUT" "$rw_dir/recover.process" sh -c '
                printf "%s\n" "$$" >"$2"
                printf "1\n" >"$1"
            ' sh "$rw_ctl" "$rw_dir/pair.pid" >"$rw_dir/recover.out" 2>&1
            rw_rrc=$?
            printf 'pair %s: recovery rc %s, cpu%s/online reads "%s": %s\n' "$rw_n" "$rw_rrc" "$rw_cpu" "$(cpu_hotplug_read_state "$rw_cpu")" "$(tr '\n' ' ' <"$rw_dir/recover.out" 2>/dev/null)" >>"$rw_dir/failures.txt"
            if [ "$rw_rrc" -eq 124 ] || [ "${BOUNDED_TIMEOUT_EXPIRED:-0}" = 1 ]; then
                rw_hung=1
                printf 'pair %s: the recovery online write did not return within %s s\n' "$rw_n" "$WRITE_TIMEOUT" >>"$rw_dir/failures.txt"
                bounded_timeout_log_wait_state "CPU$rw_cpu-recovery" "$rw_dir/recover.process" >>"$rw_dir/failures.txt" 2>&1
                break
            fi
            [ "$(cpu_hotplug_read_state "$rw_cpu")" = 1 ] || break
        fi
    done
    printf '%s %s %s %s %s\n' "$rw_cpu" "$rw_n" "$rw_fail" "$rw_hung" "$rw_max" >"$rw_dir/summary"
}

for rc_cpu in $RACE; do
    # shellcheck disable=SC2016 # Printed as typed.
    log_info "CPU$rc_cpu pair command (bound $((2 * WRITE_TIMEOUT)) s, polled every $PAIR_POLL s): sh -c 'printf \"%s\\n\" \"\$\$\" >\"\$2\"; printf \"0\\n\" >\"\$1\" || exit 3; printf \"1\\n\" >\"\$1\" || exit 4' sh $(cpu_hotplug_control_file "$rc_cpu") $OUT_DIR/cpu$rc_cpu/pair.pid"
done
START_S=$(get_monotonic_seconds)
END_S=$((START_S + 2 + DURATION))
for rc_cpu in $RACE; do
    mkdir -p "$OUT_DIR/cpu$rc_cpu" || test_result_finish FAIL "Cannot create $OUT_DIR/cpu$rc_cpu"
    race_worker "$rc_cpu" "$OUT_DIR/cpu$rc_cpu" "$END_S" >"$OUT_DIR/cpu$rc_cpu/worker.log" 2>&1 &
    WORKER_PIDS="$WORKER_PIDS $!"
done
sleep 2
: >"$GO_FLAG"
log_info "Race started on CPUs $RACE, deadline in $DURATION s"

# Progress on the console every 30 s, so a hang shows where it stopped.
while [ "$(get_monotonic_seconds)" -lt "$END_S" ]; do
    left=$((END_S - $(get_monotonic_seconds)))
    [ "$left" -gt 30 ] && left=30
    [ "$left" -gt 0 ] && sleep "$left"
    pr_line=""
    for rc_cpu in $RACE; do
        pr_line="$pr_line CPU$rc_cpu=$(wc -l <"$OUT_DIR/cpu$rc_cpu/cycles.tsv" 2>/dev/null | tr -d '[:space:]')"
    done
    log_info "Race progress, $(($(get_monotonic_seconds) - START_S)) s:$pr_line online=$(read_first_line /sys/devices/system/cpu/online)"
done

# A worker is at most one bounded pair past the deadline.
hung=0
# shellcheck disable=SC2086 # One pid per word.
wait_pids_bounded "$WAIT_MARGIN" "$OUT_DIR/worker-wait.txt" $WORKER_PIDS || hung=1
WORKER_PIDS=""
rm -f "$GO_FLAG"

load_bad=""
if [ "$LOAD" -eq 1 ]; then
    for ld_pid in $LOAD_PIDS; do
        kill -0 "$ld_pid" 2>/dev/null || load_bad="$load_bad pid $ld_pid exited;"
    done
    if [ -z "$load_bad" ] && [ -n "${load_cmd:-}" ]; then
        # The stress-ng parent can outlive its workers: count them.
        ld_kids=$(grep -l "^PPid:[[:space:]]*$LOAD_PIDS\$" /proc/[0-9]*/status 2>/dev/null | wc -l | tr -d '[:space:]')
        log_info "stress-ng pid $LOAD_PIDS has ${ld_kids:-0} worker processes at the end of the race (started with $online_count)"
        [ "${ld_kids:-0}" -gt 0 ] || load_bad=" stress-ng pid $LOAD_PIDS has no worker process left"
        [ "${ld_kids:-0}" -ge "$online_count" ] || [ -n "$load_bad" ] ||
            log_warn "Only $ld_kids of the $online_count stress-ng workers are left: the load was partly lost during the race"
    fi
fi

TABLE="$OUT_DIR/race.tsv"
printf 'cpu\tcycles\tfailed\thung\tmin_pair_ms\tmedian_pair_ms\tmax_pair_ms\n' >"$TABLE"
total=0
for rc_cpu in $RACE; do
    d="$OUT_DIR/cpu$rc_cpu"
    if [ ! -r "$d/summary" ]; then
        printf '%s\t%s\t-\t1\t-\t-\t-\n' "$rc_cpu" "$(wc -l <"$d/cycles.tsv" 2>/dev/null | tr -d '[:space:]')" >>"$TABLE"
        log_file_with_label "CPU$rc_cpu-worker" "$d/worker.log" 20
        # The worker was killed while its pair was still writing: capture
        # where that writer waits from its recorded pid, then stop it, so it
        # cannot change the online mask after the checks below.
        hp_pid=$(cat "$d/pair.pid" 2>/dev/null)
        hp_alive=no
        if is_unsigned_number "$hp_pid" && tr '\0' ' ' <"/proc/$hp_pid/cmdline" 2>/dev/null | grep -q "cpu$rc_cpu/online"; then
            hp_alive=yes
            bounded_timeout_capture_process_state "$hp_pid" "$d/pair.process" 2>/dev/null || true
            kill -KILL "$hp_pid" 2>/dev/null || true
        fi
        log_info "CPU$rc_cpu: last pair writer pid ${hp_pid:-unknown}, still running: $hp_alive"
        bounded_timeout_log_wait_state "CPU$rc_cpu-pair" "$d/pair.process"
        log_file_with_label_escaped "CPU$rc_cpu-failures" "$d/failures.txt" 40
        test_result_record FAIL "CPU$rc_cpu: the race worker did not finish within $WAIT_MARGIN s of the deadline after $(wc -l <"$d/cycles.tsv" 2>/dev/null | tr -d '[:space:]') pairs, a hotplug write hung (writer pid ${hp_pid:-unknown} running: $hp_alive, wait state above)"
        continue
    fi
    read -r s_cpu s_n s_fail s_hung s_max <"$d/summary"
    cut -f3 "$d/cycles.tsv" >"$d/pair-ms.txt" 2>/dev/null
    s_min=-
    s_med=-
    if s_stats=$(numeric_min_median_max "$d/pair-ms.txt"); then
        read -r _ s_min s_med _ <<STATS
$s_stats
STATS
        s_min=${s_min%.000}
        s_med=${s_med%.000}
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$s_cpu" "$s_n" "$s_fail" "$s_hung" "$s_min" "$s_med" "$s_max" >>"$TABLE"
    total=$((total + s_n))
    if [ "$s_hung" -ne 0 ]; then
        log_file_with_label_escaped "CPU$rc_cpu-hang" "$d/failures.txt" 40
        test_result_record FAIL "CPU$rc_cpu: pair $s_n hung, $(head -n 1 "$d/failures.txt")"
    elif [ "$s_fail" -ne 0 ]; then
        log_file_with_label_escaped "CPU$rc_cpu-failures" "$d/failures.txt" 20
        test_result_record FAIL "CPU$rc_cpu: $s_fail of $s_n offline/online pairs failed, first: $(head -n 1 "$d/failures.txt")"
    elif [ "$s_n" -eq 0 ]; then
        test_result_record FAIL "CPU$rc_cpu: the worker ran no offline/online pair in $DURATION s (see $d/worker.log)"
    else
        s_rate=$(awk -v n="$s_n" -v d="$DURATION" 'BEGIN { printf "%.1f", n / d }')
        test_result_record PASS "CPU$rc_cpu: $s_n offline/online pairs raced with the other CPUs ($s_rate/s), pair ms min $s_min median $s_med max $s_max (poll $PAIR_POLL s)"
    fi
done
log_file_with_label RACE "$TABLE"
log_info "$total offline/online pairs in total over $DURATION s"
[ "$hung" -eq 0 ] || log_file_with_label "worker-wait" "$OUT_DIR/worker-wait.txt"

if [ "$LOAD" -eq 1 ]; then
    if [ -n "$load_bad" ]; then
        log_file_with_label stress-ng "$OUT_DIR/stress-ng.log" 20
        test_result_record FAIL "The CPU load ($LOAD_KIND) did not survive the race:$load_bad"
    else
        test_result_record PASS "The CPU load ($LOAD_KIND) kept running through the race"
    fi
fi
stop_tasks

if ! cpu_hotplug_cleanup_registered; then
    test_result_record FAIL "A raced CPU of $RACE could not be brought back online"
fi
final_online=$(read_first_line /sys/devices/system/cpu/online)
if [ "$final_online" = "$BASE_ONLINE" ]; then
    test_result_record PASS "The online mask is restored ($final_online)"
else
    test_result_record FAIL "Online CPUs are '$final_online' after the race, expected '$BASE_ONLINE'"
fi

# Kernel log of the run: the stream from the marker on, deduplicated by
# sequence number; the ring buffer from the marker when there is no stream.
KLOG="$OUT_DIR/kernel-during-test.log"
klog_ok=0
if [ -s "$KMSG_RAW" ]; then
    # /dev/kmsg records are "<prio>,<seq>,<usec>,<flags>[,...];<message>".
    awk -v m="$KMSG_TOKEN" '
        index($0, ";") {
            split(substr($0, 1, index($0, ";") - 1), h, ",")
            seq = h[2] + 0
            msg = substr($0, index($0, ";") + 1)
            if (seq in seen) next
            seen[seq] = 1
            if (m != "" && index(msg, m)) start = seq
            rec[seq] = msg
            if (min == "" || seq < min) min = seq
            if (seq > max) max = seq
        }
        END {
            if (start == "") start = min - 1
            n = 0
            lost = 0
            for (s = start + 1; s <= max; s++) {
                if (s in rec) { print rec[s]; n++ } else lost++
            }
            printf "%d %d\n", n, lost > "/dev/stderr"
        }' "$KMSG_RAW" >"$KLOG" 2>"$OUT_DIR/kmsg-count.txt"
    read -r k_n k_lost <"$OUT_DIR/kmsg-count.txt"
    log_info "Kernel log stream: ${k_n:-0} records since the start marker, ${k_lost:-0} sequence numbers missed by the reader"
    KLOG_SRC="/dev/kmsg stream from marker ${KMSG_TOKEN:-<none: whole stream>}, ${k_n:-0} records, ${k_lost:-0} sequence numbers not seen"
    if [ "${k_lost:-0}" -gt 0 ]; then
        log_warn "The /dev/kmsg reader missed ${k_lost} records while the ring wrapped; faults in them are not seen"
    fi
    klog_ok=1
elif kernel_log_since "$MARK" "$KLOG" 2>/dev/null; then
    klog_ok=1
    KLOG_SRC="kernel ring buffer from mark $MARK (status ${KERNEL_LOG_SINCE_STATUS:-unknown})"
    log_warn "No /dev/kmsg stream, the ring buffer from the start marker is checked (status ${KERNEL_LOG_SINCE_STATUS:-unknown}); lines pushed out of it are not"
fi
if [ "$klog_ok" -eq 1 ]; then
    : >"$KLOG.ignored"
    if [ -n "$IGNORE" ]; then
        grep -Ev -- "$IGNORE" "$KLOG" >"$KLOG.counted"
        grep -E -- "$IGNORE" "$KLOG" >"$KLOG.ignored"
    else
        cp "$KLOG" "$KLOG.counted"
    fi
    cpu_hotplug_scan_kernel_faults "$KLOG.counted" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-other-faults.log" || true
    PSCI_ERE='psci: .*([Ff]ail|[Ee]rror)'
    grep -E "$PSCI_ERE" "$KLOG.counted" | grep -vxF -f "$OUT_DIR/kernel-faults.log" >"$OUT_DIR/psci-faults.log" 2>/dev/null || true
    cat "$OUT_DIR/psci-faults.log" >>"$OUT_DIR/kernel-faults.log"
    cpu_hotplug_kernel_fault_report KERNEL-SCAN "$KLOG_SRC" "$KLOG" "$OUT_DIR/kernel-faults.log" \
        "$OUT_DIR/kernel-other-faults.log" "$KLOG.ignored" "$IGNORE" psci-error "$PSCI_ERE"
    if [ -s "$OUT_DIR/kernel-faults.log" ]; then
        test_result_record FAIL "The kernel logged $(wc -l <"$OUT_DIR/kernel-faults.log" | tr -d '[:space:]') hotplug, PSCI, cpuidle, lockup or stall fault lines during the race, first: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    else
        test_result_record PASS "No hotplug, PSCI, cpuidle, lockup or stall fault in $(wc -l <"$KLOG.counted" | tr -d '[:space:]') kernel log lines of the race ($KLOG_SRC)"
    fi
    if [ -s "$OUT_DIR/kernel-other-faults.log" ]; then
        log_warn "The kernel logged $(wc -l <"$OUT_DIR/kernel-other-faults.log" | tr -d '[:space:]') fault lines whose stack is outside the hotplug and idle paths, not counted against hotplug (listed above)"
    fi
    grep -iE 'psci|CPU[0-9]+: (shutdown|killed|failed)' "$KLOG" | tail -n 10 >"$OUT_DIR/psci-tail.log"
    log_file_with_label_escaped PSCI-TAIL "$OUT_DIR/psci-tail.log" 10
else
    test_result_record FAIL "The kernel log of the race is unreadable (no /dev/kmsg stream, no dmesg), hotplug faults cannot be ruled out"
fi

test_result_finish
