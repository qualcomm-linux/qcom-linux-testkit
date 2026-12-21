#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Robustly find and source init_env
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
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

# Only source if not already loaded (idempotent)
if [ -z "$__INIT_ENV_LOADED" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
fi
# Always source functestlib.sh, using $TOOLS exported by init_env
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_memlat.sh"

# Validates the devfreq user limits (min_freq, max_freq) of every SCMI memlat
# devfreq device against both views of the bus: the kernel view (the
# frequency trans_stat marks as last set, the clamped governor result) and
# the firmware vote (cur_freq, read from CPUCP). The scmi-qcom-memlat driver
# sends its min/max to the firmware only at probe and has no devfreq target
# callback, so a user limit may clamp the kernel view while the firmware keeps
# voting outside it; this suite measures that, clamp and release, repeated:
# max_freq at the lowest frequency under load, min_freq at the highest at
# idle, conflicting limits, out-of-range values, and the release to no limit.

TESTNAME="Memlat_Devfreq_User_Limit_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CYCLES=2
LOAD_MS=4000
SIZE_MIB=64

usage() {
    printf '%s\n' "Usage: $0 [options]" \
        "  --cycles N     clamp and release repetitions, 1 to 20, default $CYCLES" \
        "  --load-ms N    pointer-chase load window, 1000 to 60000, default $LOAD_MS" \
        "  --size-mib N   pointer-chase buffer, default $SIZE_MIB"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --cycles|--load-ms|--size-mib)
            if [ "$#" -lt 2 ]; then
                usage >&2
                exit 2
            fi
            case "$1" in
                --cycles) CYCLES=$2 ;;
                --load-ms) LOAD_MS=$2 ;;
                --size-mib) SIZE_MIB=$2 ;;
            esac
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            log_error "Unknown argument: $1"
            usage >&2
            exit 2
            ;;
    esac
done

# release_limits <device-dir>
# Remove the user limits: min_freq 0 and max_freq 0 (no limit). Returns 1
# when they do not read back the table range afterwards.
# shellcheck disable=SC2317
release_limits() {
    rl_freqs=$(tr -s ' \n' ' ' <"$1/available_frequencies" 2>/dev/null | sed 's/^ //; s/ $//')
    sysfs_attr_write "$1/min_freq" 0 "$OUT_DIR/release.err" || true
    sysfs_attr_write "$1/max_freq" 0 "$OUT_DIR/release.err" || true
    [ "$(sysfs_attr_read "$1/min_freq")" = "${rl_freqs%% *}" ] &&
        [ "$(sysfs_attr_read "$1/max_freq")" = "${rl_freqs##* }" ]
}

# cleanup
# Stops the load and releases every user limit. Returns 1 when a device keeps
# a limit.
# shellcheck disable=SC2317
cleanup() {
    memory_load_workers_stop >/dev/null 2>&1 || true
    cl_rc=0
    for cl_dev in $MEMLAT_DEVICES; do
        if ! release_limits "$cl_dev"; then
            log_fail "Cleanup could not release the user limits of $cl_dev: min_freq $(sysfs_attr_read "$cl_dev/min_freq") max_freq $(sysfs_attr_read "$cl_dev/max_freq")"
            cl_rc=1
        fi
    done
    return "$cl_rc"
}

# window <tag> <load 0|1>
# Sample every device's cur_freq for LOAD_MS, with pointer-chase workers on
# the first CPU of every policy when <load> is 1, then record the frequency
# trans_stat marks per device as "<device> <freq>" in kernel-<tag>.txt.
# Returns 1 when a load is requested and no load tool is available.
# shellcheck disable=SC2317
window() {
    if [ "$2" = 1 ]; then
        memory_load_workers_start chase "$((LOAD_MS / 1000 + 10))" "$LOAD_WORKERS" "$SIZE_MIB" "$OUT_DIR" "$LOAD_CPUS" || return 1
        LOAD_TOOL=$MEMORY_LOAD_TOOL
    fi
    memlat_sample_window "$1" "$SAMPLES" "$LOAD_MS" 100 || true
    for w_dev in $MEMLAT_DEVICES; do
        w_parsed=$(devfreq_trans_stat_parse "$w_dev/trans_stat" 2>/dev/null) || true
        printf '%s %s\n' "${w_dev##*/}" "$(devfreq_trans_stat_field "$w_parsed" current 2>/dev/null || printf 'unparsable\n')"
    done >"$OUT_DIR/kernel-$1.txt"
    if [ "$2" = 1 ]; then
        memory_load_workers_stop "$OUT_DIR/status-$1.txt" ||
            test_result_record FAIL "$1: the pointer-chase load failed, see $OUT_DIR/memory-load-0.log"
        sleep 2
    fi
    return 0
}

# stat_of <tag> <device> <min|median|max>
# Print the cur_freq statistic of <device> in window <tag>.
# shellcheck disable=SC2317
stat_of() {
    keyed_samples_stats "$SAMPLES" "$1" | awk -v k="$2" -v s="$3" '
        $1 == k {
            print (s == "min" ? $3 : (s == "median" ? $4 : $5))
        }
    '
}

# kernel_of <tag> <device>
# shellcheck disable=SC2317
kernel_of() {
    awk -v k="$2" '$1 == k { print $2 }' "$OUT_DIR/kernel-$1.txt"
}

# set_limit <label> <device-dir> <attr> <value> <expect>
# Write a user limit and require it to read back <expect>. Returns 1 when the
# write fails or reads back something else.
# shellcheck disable=SC2317
set_limit() {
    if ! sysfs_attr_write "$2/$3" "$4" "$OUT_DIR/write.err"; then
        test_result_record FAIL "$1: writing $3 $4 failed with '$(cat "$OUT_DIR/write.err" 2>/dev/null)', $3 reads $(sysfs_attr_read "$2/$3")"
        return 1
    fi
    sl_got=$(sysfs_attr_read "$2/$3")
    log_info "$1: wrote $3=$4, write ok, reads back $sl_got (expected $5)"
    if [ "$sl_got" != "$5" ]; then
        test_result_record FAIL "$1: after writing $3 $4 it reads $sl_got, expected $5; the limit is not applied as written (PM QoS keeps user limits in kHz, frequencies below 1 kHz cannot be limited)"
        return 1
    fi
    return 0
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM

log_info "-----------------------------------------------------------------------------------------"
log_info "-------------------Starting $TESTNAME Testcase----------------------------"

is_decimal_in_range "$CYCLES" 1 20 ||
    test_result_finish FAIL "$TESTNAME FAIL: --cycles must be an integer from 1 to 20, got '$CYCLES'"
is_decimal_in_range "$LOAD_MS" 1000 60000 ||
    test_result_finish FAIL "$TESTNAME FAIL: --load-ms must be an integer from 1000 to 60000, got '$LOAD_MS'"
is_decimal_in_range "$SIZE_MIB" 4 4096 ||
    test_result_finish FAIL "$TESTNAME FAIL: --size-mib must be an integer from 4 to 4096, got '$SIZE_MIB'"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities (awk grep sed sort tr) are missing from the image"
fi

OUT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $SCRIPT_DIR/results"
log_info "Evidence: $OUT_DIR"
SAMPLES="$OUT_DIR/samples.txt"
: >"$SAMPLES"

memlat_path_discover
case $? in
    0) ;;
    1) test_result_finish FAIL "$TESTNAME FAIL: $MEMLAT_REASON" ;;
    *) test_result_finish SKIP "$TESTNAME SKIP: $MEMLAT_REASON" ;;
esac
if [ "$MEMLAT_MODE" != devfreq ]; then
    test_result_finish SKIP "$TESTNAME SKIP: $MEMLAT_MACHINE scales L3 and DDR through CPU OPP bandwidth votes, it has no SCMI memlat devfreq device with user min_freq/max_freq limits"
fi
LOAD_CPUS=$(memlat_policies 2>/dev/null | awk '{ printf "%s%s", sep, $2; sep = " " }')
LOAD_WORKERS=$(printf '%s\n' "$LOAD_CPUS" | awk '{ print NF }')
[ "${LOAD_WORKERS:-0}" -gt 0 ] || LOAD_WORKERS=1
LOAD_TOOL=""
log_info "[MEMLAT-LIMIT] kernel=$(uname -r 2>/dev/null) machine=$MEMLAT_MACHINE devices='$MEMLAT_DEVICES' load cpus='$LOAD_CPUS'"
log_mark=$(kernel_log_mark 2>/dev/null || true)

for dev_dir in $MEMLAT_DEVICES; do
    if ! release_limits "$dev_dir"; then
        test_result_finish FAIL "$TESTNAME FAIL: ${dev_dir##*/} keeps a user limit after min_freq 0 and max_freq 0 (min_freq $(sysfs_attr_read "$dev_dir/min_freq") max_freq $(sysfs_attr_read "$dev_dir/max_freq")), another agent may own it"
    fi
done

# References without a limit: the vote at idle and under load.
window ref-idle 0
window ref-load 1 ||
    test_result_finish SKIP "$TESTNAME SKIP: no pointer-chase load tool is available to move the firmware vote, provide stress-ng (randlist stressor) or lmbench lat_mem_rd in the image"

cycle=1
while [ "$cycle" -le "$CYCLES" ]; do
    # max_freq at the lowest frequency, under load.
    for dev_dir in $MEMLAT_DEVICES; do
        freqs=$(tr -s ' \n' ' ' <"$dev_dir/available_frequencies" | sed 's/^ //; s/ $//')
        set_limit "${dev_dir##*/} cycle $cycle" "$dev_dir" max_freq "${freqs%% *}" "${freqs%% *}" || true
    done
    window "max-$cycle" 1 || true
    for dev_dir in $MEMLAT_DEVICES; do
        dev=${dev_dir##*/}
        freqs=$(tr -s ' \n' ' ' <"$dev_dir/available_frequencies" | sed 's/^ //; s/ $//')
        low=${freqs%% *}
        [ "$(sysfs_attr_read "$dev_dir/max_freq")" = "$low" ] || continue
        kernel=$(kernel_of "max-$cycle" "$dev")
        if [ "$kernel" = "$low" ]; then
            test_result_record PASS "$dev cycle $cycle: with max_freq $low the kernel view (trans_stat) stays at $low under load"
        else
            test_result_record FAIL "$dev cycle $cycle: with max_freq $low trans_stat marks $kernel under load, the governor result is not clamped"
        fi
        ref=$(stat_of ref-load "$dev" max)
        vote=$(stat_of "max-$cycle" "$dev" max)
        if [ -z "$ref" ] || [ "$ref" -le "$low" ]; then
            test_result_record SKIP "$dev cycle $cycle: without a limit the load never raised cur_freq above $low (max ${ref:-unsampled}), enforcement of max_freq on the firmware vote cannot be observed"
        elif [ "$vote" -le "$low" ]; then
            test_result_record PASS "$dev cycle $cycle: with max_freq $low the firmware vote stays at most $low under load (max $vote, $ref without the limit)"
        else
            test_result_record FAIL "$dev cycle $cycle: max_freq $low is not applied to the firmware vote: cur_freq reached $vote under load ($ref without the limit) while trans_stat marks $kernel; the scmi-qcom-memlat driver does not forward devfreq user limits to CPUCP (MEMLAT_SET_MAX_FREQ only at probe), so sysfs reports a limit the bus does not follow"
        fi
    done
    for dev_dir in $MEMLAT_DEVICES; do
        if release_limits "$dev_dir"; then
            test_result_record PASS "${dev_dir##*/} cycle $cycle: max_freq 0 releases the limit back to $(sysfs_attr_read "$dev_dir/max_freq")"
        else
            test_result_record FAIL "${dev_dir##*/} cycle $cycle: max_freq 0 did not release the limit, max_freq reads $(sysfs_attr_read "$dev_dir/max_freq")"
        fi
    done

    # min_freq at the highest frequency, at idle.
    for dev_dir in $MEMLAT_DEVICES; do
        freqs=$(tr -s ' \n' ' ' <"$dev_dir/available_frequencies" | sed 's/^ //; s/ $//')
        set_limit "${dev_dir##*/} cycle $cycle" "$dev_dir" min_freq "${freqs##* }" "${freqs##* }" || true
    done
    window "min-$cycle" 0
    for dev_dir in $MEMLAT_DEVICES; do
        dev=${dev_dir##*/}
        freqs=$(tr -s ' \n' ' ' <"$dev_dir/available_frequencies" | sed 's/^ //; s/ $//')
        high=${freqs##* }
        [ "$(sysfs_attr_read "$dev_dir/min_freq")" = "$high" ] || continue
        kernel=$(kernel_of "min-$cycle" "$dev")
        if [ "$kernel" = "$high" ]; then
            test_result_record PASS "$dev cycle $cycle: with min_freq $high the kernel view (trans_stat) holds $high at idle"
        else
            test_result_record FAIL "$dev cycle $cycle: with min_freq $high trans_stat marks $kernel at idle, the governor result is not clamped"
        fi
        ref=$(stat_of ref-idle "$dev" min)
        vote=$(stat_of "min-$cycle" "$dev" min)
        if [ -z "$ref" ] || [ "$ref" -ge "$high" ]; then
            test_result_record SKIP "$dev cycle $cycle: without a limit cur_freq already idles at $high (min ${ref:-unsampled}), enforcement of min_freq on the firmware vote cannot be observed"
        elif [ "$vote" -ge "$high" ]; then
            test_result_record PASS "$dev cycle $cycle: with min_freq $high the firmware vote stays at $high at idle ($ref without the limit)"
        else
            test_result_record FAIL "$dev cycle $cycle: min_freq $high is not applied to the firmware vote: cur_freq idles at $vote ($ref without the limit) while trans_stat marks $kernel; the scmi-qcom-memlat driver does not forward devfreq user limits to CPUCP (MEMLAT_SET_MIN_FREQ only at probe)"
        fi
    done
    for dev_dir in $MEMLAT_DEVICES; do
        if release_limits "$dev_dir"; then
            test_result_record PASS "${dev_dir##*/} cycle $cycle: min_freq 0 releases the limit back to $(sysfs_attr_read "$dev_dir/min_freq")"
        else
            test_result_record FAIL "${dev_dir##*/} cycle $cycle: min_freq 0 did not release the limit, min_freq reads $(sysfs_attr_read "$dev_dir/min_freq")"
        fi
    done
    cycle=$((cycle + 1))
done

# Conflicting and out-of-range limits.
for dev_dir in $MEMLAT_DEVICES; do
    dev=${dev_dir##*/}
    freqs=$(tr -s ' \n' ' ' <"$dev_dir/available_frequencies" | sed 's/^ //; s/ $//')
    low=${freqs%% *}
    high=${freqs##* }
    if sysfs_attr_write "$dev_dir/min_freq" "$high" "$OUT_DIR/write.err" &&
       sysfs_attr_write "$dev_dir/max_freq" "$low" "$OUT_DIR/write.err"; then
        rmin=$(sysfs_attr_read "$dev_dir/min_freq")
        rmax=$(sysfs_attr_read "$dev_dir/max_freq")
        if [ "$rmax" = "$low" ] && [ "$rmin" -le "$rmax" ]; then
            test_result_record PASS "$dev: conflicting min_freq $high and max_freq $low resolve to min_freq $rmin <= max_freq $rmax"
        else
            test_result_record FAIL "$dev: conflicting min_freq $high and max_freq $low read back min_freq $rmin and max_freq $rmax, min must not exceed max"
        fi
    else
        test_result_record FAIL "$dev: writing conflicting limits failed: $(cat "$OUT_DIR/write.err" 2>/dev/null)"
    fi
    release_limits "$dev_dir" || true
    over=$((high + 1000000))
    if sysfs_attr_write "$dev_dir/max_freq" "$over" "$OUT_DIR/write.err" &&
       [ "$(sysfs_attr_read "$dev_dir/max_freq")" = "$high" ]; then
        test_result_record PASS "$dev: max_freq $over above the table clamps to $high"
    else
        test_result_record FAIL "$dev: max_freq $over above the table reads $(sysfs_attr_read "$dev_dir/max_freq"), expected the clamp to $high ($(cat "$OUT_DIR/write.err" 2>/dev/null))"
    fi
    release_limits "$dev_dir" || true
    if sysfs_attr_write "$dev_dir/min_freq" 1 "$OUT_DIR/write.err" &&
       [ "$(sysfs_attr_read "$dev_dir/min_freq")" = "$low" ]; then
        test_result_record PASS "$dev: min_freq 1 below the table clamps to $low"
    else
        test_result_record FAIL "$dev: min_freq 1 below the table reads $(sysfs_attr_read "$dev_dir/min_freq"), expected the clamp to $low ($(cat "$OUT_DIR/write.err" 2>/dev/null))"
    fi
    if release_limits "$dev_dir"; then
        test_result_record PASS "$dev: after the limit cases min_freq and max_freq read the table range $low..$high again"
    else
        test_result_record FAIL "$dev: after the limit cases min_freq $(sysfs_attr_read "$dev_dir/min_freq") max_freq $(sysfs_attr_read "$dev_dir/max_freq") do not read the table range $low..$high"
    fi
done
log_info "Load tool: ${LOAD_TOOL:-none}"

# Console evidence: the firmware votes per window and the kernel view.
memlat_log_samples limit "$SAMPLES" "" 0
for kernel_file in "$OUT_DIR"/kernel-*.txt; do
    [ -e "$kernel_file" ] || continue
    log_file_with_label "limit trans_stat frequency ${kernel_file##*/kernel-}" "$kernel_file" 10
done

if [ -n "$log_mark" ] && kernel_log_since "$log_mark" "$OUT_DIR/kernel_log.txt" 2>/dev/null; then
    if memlat_scan_kernel_errors "$OUT_DIR/kernel_log.txt" "$OUT_DIR/kernel_errors.txt"; then
        test_result_record FAIL "memlat or devfreq errors were logged during the test: $(head -n 2 "$OUT_DIR/kernel_errors.txt" | tr '\n' ' ')"
        memlat_log_kernel_errors "$OUT_DIR/kernel_errors.txt"
    fi
else
    log_warn "The kernel log is not readable, devfreq errors during the test were not checked"
fi

test_result_finish
