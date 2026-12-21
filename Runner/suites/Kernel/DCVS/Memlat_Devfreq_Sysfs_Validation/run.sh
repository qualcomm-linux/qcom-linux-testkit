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

# Validates the sysfs interface of every SCMI memlat devfreq device (ddr,
# llcc, ddr-qos and any other device on the "remote" governor), on the SoCs
# whose CPUCP firmware votes the memory buses: attributes and their values,
# the immutable governor, rejection of malformed writes with the state kept,
# the trans_stat table and its reset, the governor polling_interval and timer
# attributes, and stopping and restarting the devfreq monitor, which must
# freeze and then resume trans_stat tracking of the firmware vote.

TESTNAME="Memlat_Devfreq_Sysfs_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CYCLES=3
LOAD_MS=4000
SIZE_MIB=64

usage() {
    printf '%s\n' "Usage: $0 [options]" \
        "  --cycles N     repetitions of each lifecycle transition, 1 to 20, default $CYCLES" \
        "  --load-ms N    pointer-chase load window that moves the vote, 1000 to 60000, default $LOAD_MS" \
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

SAVED_STATE=""
MON_DIR=""

# cleanup
# Stops the load and writes back the polling_interval and timer this test
# changed. Returns 1 when a value could not be restored.
# shellcheck disable=SC2317
cleanup() {
    memory_load_workers_stop >/dev/null 2>&1 || true
    cl_rc=0
    for cl_entry in $SAVED_STATE; do
        cl_file=${cl_entry%=*}
        cl_value=${cl_entry##*=}
        [ "$(sysfs_attr_read "$cl_file" 2>/dev/null)" = "$cl_value" ] && continue
        if ! sysfs_attr_write "$cl_file" "$cl_value" "$OUT_DIR/restore.err" ||
           [ "$(sysfs_attr_read "$cl_file" 2>/dev/null)" != "$cl_value" ]; then
            log_fail "Cleanup could not restore $cl_file to $cl_value: $(cat "$OUT_DIR/restore.err" 2>/dev/null)"
            cl_rc=1
        fi
    done
    if [ -n "$MON_DIR" ] && ! tracefs_instance_remove "$MON_DIR"; then
        log_warn "Cleanup could not remove the trace instance $MON_DIR"
    fi
    MON_DIR=""
    return "$cl_rc"
}

# drive_load <tag>
# Run pointer-chase workers on every online CPU for LOAD_MS and
# let the vote settle for LOAD_MS after, sampling every device's cur_freq into
# cur-<tag>.txt. Returns 1 when no load tool is available.
# shellcheck disable=SC2317
drive_load() {
    memory_load_workers_start chase "$((LOAD_MS / 1000 + 10))" "$LOAD_WORKERS" "$SIZE_MIB" "$OUT_DIR" "$LOAD_CPUS" || return 1
    mon_start
    LOAD_TOOL=$MEMORY_LOAD_TOOL
    memlat_sample_window "load-$1" "$OUT_DIR/cur-$1.txt" "$LOAD_MS" 100 || true
    memory_load_workers_stop "$OUT_DIR/status-$1.txt" ||
        test_result_record FAIL "$1: the pointer-chase load failed, see $OUT_DIR/memory-load-0.log"
    memlat_sample_window "drop-$1" "$OUT_DIR/cur-$1.txt" "$LOAD_MS" 100 || true
    mon_stop "$1"
}

# mon_start
# Clear and start the private devfreq trace instance (devfreq_monitor runs
# and devfreq_frequency changes) for one drive_load window.
# shellcheck disable=SC2317
mon_start() {
    [ -n "$MON_DIR" ] || return 0
    : >"$MON_DIR/trace" 2>/dev/null || true
    printf '1\n' >"$MON_DIR/tracing_on" 2>/dev/null || true
}

# mon_stop <tag>
# Stop the instance and write "<device> <monitor-runs> <frequency-events>
# <polling_ms seen>" per device to mon-<tag>.txt.
# shellcheck disable=SC2317
mon_stop() {
    [ -n "$MON_DIR" ] || return 0
    printf '0\n' >"$MON_DIR/tracing_on" 2>/dev/null || true
    awk '
        / devfreq_monitor: / || / devfreq_frequency: / {
            ev = ($0 ~ / devfreq_monitor: /) ? "m" : "f"
            d = $0; sub(/.*dev_name=/, "", d); sub(/ .*/, "", d)
            n[d] = n[d]; if (ev == "m") m[d]++; else f[d]++
            if (ev == "m") { p = $0; sub(/.*polling_ms=/, "", p); sub(/ .*/, "", p); pm[d] = p }
        }
        END { for (d in n) printf "%s %d %d %s\n", d, m[d], f[d], (pm[d] == "" ? "-" : pm[d]) }
    ' "$MON_DIR/trace" >"$OUT_DIR/mon-$1.txt" 2>/dev/null || : >"$OUT_DIR/mon-$1.txt"
}

# mon_note <tag> <device>
# Print the device's devfreq_monitor runs and devfreq_frequency events in
# drive_load <tag>, or why they are not known.
# shellcheck disable=SC2317
mon_note() {
    if [ -z "$MON_DIR" ]; then
        printf 'devfreq monitor runs not traced'
        return 0
    fi
    awk -v d="$2" '$1 == d { printf "%d devfreq_monitor run(s) (polling_ms %s), %d devfreq_frequency event(s)", $2, $4, $3; f = 1 }
        END { if (!f) printf "0 devfreq_monitor runs and 0 devfreq_frequency events (the monitor work did not run)" }' "$OUT_DIR/mon-$1.txt" 2>/dev/null
}

# tracking_check <tag> <totals-file> <what>
# For every device: PASS when trans_stat Total transition rose over drive_load
# <tag> while cur_freq moved, FAIL with the monitor runs when it did not.
# shellcheck disable=SC2317
tracking_check() {
    for tc_dir in $MEMLAT_DEVICES; do
        tc_dev=${tc_dir##*/}
        tc_before=$(awk -v k="$tc_dev" '$1 == k { print $2 }' "$2")
        tc_after=$(stat_field "$tc_dir" total)
        if ! vote_moved "$1" "$tc_dev"; then
            test_result_record SKIP "$tc_dev $3: the firmware vote stayed at $(sysfs_attr_read "$tc_dir/cur_freq") through the load, trans_stat tracking cannot be observed"
        elif [ -n "$tc_before" ] && [ -n "$tc_after" ] && [ "$tc_after" -gt "$tc_before" ]; then
            test_result_record PASS "$tc_dev $3: trans_stat tracks the firmware vote (Total transition $tc_before -> $tc_after; $(mon_note "$1" "$tc_dev"))"
        else
            test_result_record FAIL "$tc_dev $3: cur_freq moved under load but trans_stat Total transition stayed '$tc_before' -> '$tc_after' ($(mon_note "$1" "$tc_dev"), polling_interval $(sysfs_attr_read "$tc_dir/polling_interval"), timer $(sysfs_attr_read "$tc_dir/timer")); the devfreq monitor stopped tracking"
        fi
    done
}

# vote_moved <tag> <device>
# Return 0 when the device's cur_freq took more than one value in drive_load
# <tag>, i.e. the firmware changed its vote.
# shellcheck disable=SC2317
vote_moved() {
    awk -v k="$2" '$2 == k { seen[$3] = 1 } END { n = 0; for (v in seen) n++; exit n < 2 }' "$OUT_DIR/cur-$1.txt"
}

# stat_field <device-dir> <field>
# Print one field of the device's parsed trans_stat, empty when unparsable.
# shellcheck disable=SC2317
stat_field() {
    sf_parsed=$(devfreq_trans_stat_parse "$1/trans_stat" 2>/dev/null) || true
    devfreq_trans_stat_field "$sf_parsed" "$2" 2>/dev/null || true
}

# expect_rejected <device> <attr> <value> <errno-text>
# Write a malformed value and require that the kernel rejects it with
# <errno-text> and that the attribute and governor keep their values.
# shellcheck disable=SC2317
expect_rejected() {
    er_dir=$DEV_DIR
    er_before=$(sysfs_attr_read "$er_dir/$2" 2>/dev/null || printf 'unreadable\n')
    [ "$2" != trans_stat ] || er_before=$(stat_field "$er_dir" total)
    if sysfs_attr_write "$er_dir/$2" "$3" "$OUT_DIR/write.err"; then
        test_result_record FAIL "$1: writing '$3' to $2 was accepted, devfreq must reject it with $4"
        return 0
    fi
    er_err=$(cat "$OUT_DIR/write.err" 2>/dev/null)
    er_after=$(sysfs_attr_read "$er_dir/$2" 2>/dev/null || printf 'unreadable\n')
    [ "$2" != trans_stat ] || er_after=$(stat_field "$er_dir" total)
    er_gov=$(sysfs_attr_read "$er_dir/governor" 2>/dev/null || true)
    if [ "$er_err" != "$4" ]; then
        test_result_record FAIL "$1: writing '$3' to $2 failed with '$er_err', expected $4"
    elif [ "$2" = trans_stat ] && [ -n "$er_after" ] && [ -n "$er_before" ] && [ "$er_after" -lt "$er_before" ]; then
        test_result_record FAIL "$1: the rejected trans_stat write '$3' still reset the statistics (total $er_before -> $er_after)"
    elif [ "$2" != trans_stat ] && [ "$er_after" != "$er_before" ]; then
        test_result_record FAIL "$1: the rejected write '$3' changed $2 from $er_before to $er_after"
    elif [ "$er_gov" != remote ]; then
        test_result_record FAIL "$1: after the rejected write '$3' to $2 the governor reads '$er_gov', expected remote"
    else
        test_result_record PASS "$1: writing '$3' to $2 is rejected with $4 and $2 keeps its value"
    fi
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

memlat_path_discover
case $? in
    0) ;;
    1) test_result_finish FAIL "$TESTNAME FAIL: $MEMLAT_REASON" ;;
    *) test_result_finish SKIP "$TESTNAME SKIP: $MEMLAT_REASON" ;;
esac
if [ "$MEMLAT_MODE" != devfreq ]; then
    test_result_finish SKIP "$TESTNAME SKIP: $MEMLAT_MACHINE scales L3 and DDR through CPU OPP bandwidth votes (consumers ${MEMLAT_CPU_CONSUMERS}), it has no SCMI memlat devfreq device; Memlat_Vote_Crosscheck_Validation covers that path"
fi
# The tracking checks load every online CPU: the devfreq monitor runs from a
# deferrable timer on the CPU its work last ran on, and a deferrable timer does
# not fire while that CPU idles, so a load on some CPUs only can leave the
# monitor stalled whatever the firmware vote does.
LOAD_CPUS=$(get_online_cpus 2>/dev/null | awk '{ printf "%s%s", sep, $1; sep = " " }')
LOAD_WORKERS=$(printf '%s\n' "$LOAD_CPUS" | awk '{ print NF }')
[ "${LOAD_WORKERS:-0}" -gt 0 ] || LOAD_WORKERS=1
LOAD_TOOL=""
log_info "[MEMLAT-SYSFS] kernel=$(uname -r 2>/dev/null) machine=$MEMLAT_MACHINE devices='$MEMLAT_DEVICES' load cpus='$LOAD_CPUS' (every online CPU, $SIZE_MIB MiB each)"
log_mark=$(kernel_log_mark 2>/dev/null || true)

# devfreq_monitor and devfreq_frequency per load window, in a private trace
# instance, show whether a stalled trans_stat means the monitor work stopped
# running or ran without recording a transition.
if MON_DIR=$(tracefs_instance_create "memlat_sysfs_$$"); then
    printf '0\n' >"$MON_DIR/tracing_on" 2>/dev/null || true
    if mon_missing=$(tracefs_instance_enable_events "$MON_DIR" devfreq/devfreq_monitor devfreq/devfreq_frequency); then
        log_info "devfreq:devfreq_monitor and devfreq:devfreq_frequency are traced per load window in $MON_DIR"
    else
        log_warn "devfreq event $mon_missing cannot be enabled, the monitor runs are not traced"
        tracefs_instance_remove "$MON_DIR" || true
        MON_DIR=""
    fi
else
    MON_DIR=""
    log_warn "No tracefs instance could be created, the devfreq monitor runs are not traced"
fi

# Every field this test writes, as read before any write; compared at the end.
for DEV_DIR in $MEMLAT_DEVICES; do
    printf '%s governor=%s polling_interval=%s timer=%s min_freq=%s max_freq=%s\n' "${DEV_DIR##*/}" \
        "$(sysfs_attr_read "$DEV_DIR/governor" 2>/dev/null)" "$(sysfs_attr_read "$DEV_DIR/polling_interval" 2>/dev/null)" \
        "$(sysfs_attr_read "$DEV_DIR/timer" 2>/dev/null)" "$(sysfs_attr_read "$DEV_DIR/min_freq" 2>/dev/null)" \
        "$(sysfs_attr_read "$DEV_DIR/max_freq" 2>/dev/null)"
done >"$OUT_DIR/initial.txt"
log_file_with_label "sysfs fields before any write" "$OUT_DIR/initial.txt" 20

# Baseline: the monitor tracks the firmware vote before any write, so a later
# stall can be tied to the write that preceded it.
for DEV_DIR in $MEMLAT_DEVICES; do
    printf '%s %s\n' "${DEV_DIR##*/}" "$(stat_field "$DEV_DIR" total)"
done >"$OUT_DIR/total-pre.txt"
drive_load pre ||
    test_result_finish SKIP "$TESTNAME SKIP: no pointer-chase load tool is available to move the firmware vote, provide stress-ng (randlist stressor) or lmbench lat_mem_rd in the image"
tracking_check pre "$OUT_DIR/total-pre.txt" "before any write"

for DEV_DIR in $MEMLAT_DEVICES; do
    dev=${DEV_DIR##*/}
    name=$(read_first_line "$DEV_DIR/name" 2>/dev/null || true)
    label="$dev${name:+ ($name)}"
    for attr in name governor available_governors cur_freq available_frequencies min_freq max_freq trans_stat polling_interval timer; do
        cat "$DEV_DIR/$attr" >"$OUT_DIR/$dev.$attr" 2>"$OUT_DIR/$dev.$attr.err" || true
    done

    # 1. Attribute set.
    missing=""
    for attr in name governor available_governors cur_freq available_frequencies min_freq max_freq trans_stat polling_interval timer; do
        [ -s "$OUT_DIR/$dev.$attr" ] || missing="$missing $attr($(sed 's/.*: //' "$OUT_DIR/$dev.$attr.err" 2>/dev/null))"
    done
    if [ -n "$missing" ]; then
        test_result_record FAIL "$label: attributes missing or unreadable:$missing"
    else
        test_result_record PASS "$label: every devfreq and remote-governor attribute is readable"
    fi

    # 2. Immutable governor listing.
    gov=$(sysfs_attr_read "$DEV_DIR/governor" 2>/dev/null || true)
    govs=$(tr -s ' \n' ' ' <"$DEV_DIR/available_governors" 2>/dev/null | sed 's/^ //; s/ $//')
    if [ "$gov" = remote ] && [ "$govs" = remote ]; then
        test_result_record PASS "$label: governor and available_governors both read remote, the immutable governor alone"
    else
        test_result_record FAIL "$label: governor '$gov', available_governors '$govs'; an immutable governor must list only itself"
    fi

    # 3. Frequency table and current values.
    freqs=$(tr -s ' \n' ' ' <"$DEV_DIR/available_frequencies" 2>/dev/null | sed 's/^ //; s/ $//')
    if printf '%s\n' "$freqs" | awk '{ if (NF < 1) exit 1; for (i = 1; i <= NF; i++) { if ($i !~ /^[0-9]+$/ || (i > 1 && $i + 0 <= $(i - 1) + 0)) exit 1 } }'; then
        test_result_record PASS "$label: available_frequencies is strictly ascending: $freqs"
    else
        test_result_record FAIL "$label: available_frequencies is not a strictly ascending list of frequencies: '$freqs'"
    fi
    lowest=${freqs%% *}
    highest=${freqs##* }
    cur=$(sysfs_attr_read "$DEV_DIR/cur_freq" 2>/dev/null || true)
    minf=$(sysfs_attr_read "$DEV_DIR/min_freq" 2>/dev/null || true)
    maxf=$(sysfs_attr_read "$DEV_DIR/max_freq" 2>/dev/null || true)
    case " $freqs " in
        *" $cur "*) test_result_record PASS "$label: cur_freq $cur, the firmware vote, is an available frequency" ;;
        *) test_result_record FAIL "$label: cur_freq '$cur' read from the firmware is not in available_frequencies ($freqs); devfreq cannot account a vote outside its table" ;;
    esac
    if [ "$minf" = "$lowest" ] && [ "$maxf" = "$highest" ]; then
        test_result_record PASS "$label: min_freq $minf and max_freq $maxf span the table without a user limit"
    else
        test_result_record FAIL "$label: min_freq '$minf' and max_freq '$maxf' do not match the table range $lowest..$highest with no user limit set"
    fi

    # 4. trans_stat table.
    parsed=$(devfreq_trans_stat_parse "$DEV_DIR/trans_stat")
    parse_rc=$?
    printf '%s\n' "$parsed" >"$OUT_DIR/$dev.trans_stat.parsed"
    header=$(devfreq_trans_stat_field "$parsed" freqs 2>/dev/null | sed 's/^ //')
    rows=$(devfreq_trans_stat_field "$parsed" row_freqs 2>/dev/null | sed 's/^ //')
    marked=$(devfreq_trans_stat_field "$parsed" marked 2>/dev/null || true)
    current=$(devfreq_trans_stat_field "$parsed" current 2>/dev/null || true)
    total=$(devfreq_trans_stat_field "$parsed" total 2>/dev/null || true)
    tsum=$(devfreq_trans_stat_field "$parsed" trans_sum 2>/dev/null || true)
    dsum=$(devfreq_trans_stat_field "$parsed" diag_sum 2>/dev/null || true)
    header_ok=$(devfreq_trans_stat_field "$parsed" header_ok 2>/dev/null || true)
    case "$parse_rc" in
        0)
            if [ "$rows" != "$freqs" ]; then
                test_result_record FAIL "$label: trans_stat rows '$rows' do not list available_frequencies '$freqs'"
            elif [ "$marked" != 1 ]; then
                test_result_record FAIL "$label: trans_stat marks $marked rows with '*', exactly one (the last frequency devfreq set) is expected"
            elif [ "$total" != "$tsum" ] || [ "$dsum" != 0 ]; then
                test_result_record FAIL "$label: trans_stat 'Total transition' $total differs from the table sum $tsum or the table counts $dsum self-transitions"
            else
                test_result_record PASS "$label: trans_stat rows list the table, mark $current and its $total transitions add up"
            fi
            if [ "$header_ok" = 1 ]; then
                test_result_record PASS "$label: the trans_stat header lists the table frequencies as separate columns"
            else
                test_result_record FAIL "$label: the trans_stat header '$header' does not list the table frequencies '$freqs' as separate columns; devfreq prints them as %10lu, so frequencies of 1 GHz and above in Hz run together and the To columns cannot be read (kernel devfreq trans_stat format)"
            fi
            ;;
        1) test_result_record FAIL "$label: trans_stat reads empty, devfreq could not update its statistics (its last frequency is not in the table?)" ;;
        3) test_result_record FAIL "$label: trans_stat reads 'Not Supported.', the device has no frequency table" ;;
        *) test_result_record FAIL "$label: trans_stat is malformed, see $OUT_DIR/$dev.trans_stat" ;;
    esac
    if [ "$parse_rc" -ne 0 ] || [ "$header_ok" != 1 ]; then
        log_info "$label trans_stat as read:"
        while IFS= read -r line; do
            log_info "  $line"
        done <"$OUT_DIR/$dev.trans_stat"
    fi

    # 5. Governor switch is rejected, rewriting remote is accepted.
    for g in performance powersave simple_ondemand userspace passive; do
        expect_rejected "$label" governor "$g" "Invalid argument"
    done
    if sysfs_attr_write "$DEV_DIR/governor" remote "$OUT_DIR/write.err" &&
       [ "$(sysfs_attr_read "$DEV_DIR/governor")" = remote ]; then
        test_result_record PASS "$label: rewriting the current governor remote is accepted as a no-op"
    else
        test_result_record FAIL "$label: rewriting the current governor remote failed: $(cat "$OUT_DIR/write.err" 2>/dev/null)"
    fi

    # 6. Malformed writes.
    expect_rejected "$label" min_freq abc "Invalid argument"
    expect_rejected "$label" max_freq abc "Invalid argument"
    expect_rejected "$label" polling_interval abc "Invalid argument"
    expect_rejected "$label" timer bogus "Invalid argument"
    expect_rejected "$label" trans_stat 1 "Invalid argument"

    # 7. polling_interval and timer write, read back and restore.
    poll=$(sysfs_attr_read "$DEV_DIR/polling_interval" 2>/dev/null || true)
    timer=$(sysfs_attr_read "$DEV_DIR/timer" 2>/dev/null || true)
    SAVED_STATE="$SAVED_STATE $DEV_DIR/polling_interval=$poll $DEV_DIR/timer=$timer"
    if is_unsigned_number "$poll" && [ "$poll" -gt 0 ]; then
        new_poll=$((poll * 2))
        if got=$(sysfs_attr_write_verify "$DEV_DIR/polling_interval" "$new_poll" "$OUT_DIR/write.err" 0) &&
           sysfs_attr_write_verify "$DEV_DIR/polling_interval" "$poll" "$OUT_DIR/write.err" 0 >/dev/null; then
            test_result_record PASS "$label: polling_interval reads back $new_poll after the write and $poll after the restore"
        else
            test_result_record FAIL "$label: polling_interval write $new_poll or restore $poll failed (read back '${got:-}': $(cat "$OUT_DIR/write.err" 2>/dev/null))"
        fi
    else
        test_result_record FAIL "$label: polling_interval reads '$poll', the remote governor polls the firmware vote at a positive interval"
    fi
    case "$timer" in
        deferrable) other=delayed ;;
        delayed) other=deferrable ;;
        *) other="" ;;
    esac
    if [ -z "$other" ]; then
        test_result_record FAIL "$label: timer reads '$timer', expected deferrable or delayed"
    fi

    # 8. trans_stat reset, then tracking of the firmware vote under load.
    if sysfs_attr_write "$DEV_DIR/trans_stat" 0 "$OUT_DIR/write.err"; then
        after=$(stat_field "$DEV_DIR" total)
        if [ "$after" = 0 ]; then
            test_result_record PASS "$label: writing 0 to trans_stat resets Total transition to 0"
        else
            test_result_record FAIL "$label: after writing 0 to trans_stat Total transition reads '$after'"
        fi
    else
        test_result_record FAIL "$label: writing 0 to trans_stat failed: $(cat "$OUT_DIR/write.err" 2>/dev/null)"
    fi
done

# Focused repeat of the polling_interval write: double it, restore it, then
# the monitor must still track the firmware vote.
repro=1
while [ "$repro" -le "$CYCLES" ]; do
    for DEV_DIR in $MEMLAT_DEVICES; do
        rp_poll=$(sysfs_attr_read "$DEV_DIR/polling_interval" 2>/dev/null || true)
        if ! is_unsigned_number "$rp_poll" || [ "$rp_poll" -eq 0 ]; then
            continue
        fi
        if ! sysfs_attr_write_verify "$DEV_DIR/polling_interval" "$((rp_poll * 2))" "$OUT_DIR/write.err" 0 >/dev/null ||
           ! sysfs_attr_write_verify "$DEV_DIR/polling_interval" "$rp_poll" "$OUT_DIR/write.err" 0 >/dev/null; then
            test_result_record FAIL "${DEV_DIR##*/} interval write $repro: polling_interval $rp_poll -> $((rp_poll * 2)) -> $rp_poll failed: $(cat "$OUT_DIR/write.err" 2>/dev/null)"
        fi
        printf '%s %s\n' "${DEV_DIR##*/}" "$(stat_field "$DEV_DIR" total)"
    done >"$OUT_DIR/total-interval-$repro.txt"
    drive_load "interval-$repro" || true
    tracking_check "interval-$repro" "$OUT_DIR/total-interval-$repro.txt" "after polling_interval write and restore $repro"
    repro=$((repro + 1))
done

# Lifecycle, every device at once since one load moves all firmware votes.
cycle=1
while [ "$cycle" -le "$CYCLES" ]; do
    # Tracking with the monitor running.
    for DEV_DIR in $MEMLAT_DEVICES; do
        printf '%s %s\n' "${DEV_DIR##*/}" "$(stat_field "$DEV_DIR" total)"
    done >"$OUT_DIR/total-run-$cycle.txt"
    drive_load "run-$cycle" ||
        test_result_finish SKIP "$TESTNAME SKIP: no pointer-chase load tool is available to move the firmware vote, provide stress-ng (randlist stressor) or lmbench lat_mem_rd in the image"
    for DEV_DIR in $MEMLAT_DEVICES; do
        dev=${DEV_DIR##*/}
        before=$(awk -v k="$dev" '$1 == k { print $2 }' "$OUT_DIR/total-run-$cycle.txt")
        after=$(stat_field "$DEV_DIR" total)
        if ! vote_moved "run-$cycle" "$dev"; then
            test_result_record SKIP "$dev cycle $cycle: the firmware vote stayed at $(sysfs_attr_read "$DEV_DIR/cur_freq") through the load, trans_stat tracking cannot be observed"
        elif [ -n "$before" ] && [ -n "$after" ] && [ "$after" -gt "$before" ]; then
            test_result_record PASS "$dev cycle $cycle: trans_stat counted the vote changes under load (Total transition $before -> $after)"
        else
            test_result_record FAIL "$dev cycle $cycle: cur_freq changed under load but trans_stat Total transition stayed '$before' -> '$after' ($(mon_note "run-$cycle" "$dev")), the monitor does not track the firmware vote"
        fi
    done

    # Monitor stopped: polling_interval 0 freezes the kernel view.
    for DEV_DIR in $MEMLAT_DEVICES; do
        printf '%s %s\n' "${DEV_DIR##*/}" "$(sysfs_attr_read "$DEV_DIR/polling_interval")"
    done >"$OUT_DIR/poll-$cycle.txt"
    for DEV_DIR in $MEMLAT_DEVICES; do
        sysfs_attr_write "$DEV_DIR/polling_interval" 0 "$OUT_DIR/write.err" ||
            test_result_record FAIL "${DEV_DIR##*/} cycle $cycle: writing polling_interval 0 failed: $(cat "$OUT_DIR/write.err" 2>/dev/null)"
    done
    sleep 1
    while read -r dev poll; do
        printf '%s %s %s %s\n' "$dev" "$poll" "$(stat_field "${DEVFREQ_CLASS_ROOT:-/sys/class/devfreq}/$dev" total)" \
            "$(stat_field "${DEVFREQ_CLASS_ROOT:-/sys/class/devfreq}/$dev" current)"
    done <"$OUT_DIR/poll-$cycle.txt" >"$OUT_DIR/total-stop-$cycle.txt"
    drive_load "stop-$cycle" || true
    while read -r dev poll before marked_before; do
        DEV_DIR="${DEVFREQ_CLASS_ROOT:-/sys/class/devfreq}/$dev"
        after=$(stat_field "$DEV_DIR" total)
        if ! vote_moved "stop-$cycle" "$dev"; then
            test_result_record SKIP "$dev cycle $cycle: the firmware vote did not move with the monitor stopped, the freeze cannot be observed"
        elif [ "$after" = "$before" ]; then
            test_result_record PASS "$dev cycle $cycle: with polling_interval 0 trans_stat stayed at $before transitions while cur_freq moved (last set $marked_before)"
        else
            test_result_record FAIL "$dev cycle $cycle: with polling_interval 0 the monitor kept running, trans_stat went $before -> $after"
        fi
        # Restart: the monitor resumes from 0 and must track again.
        if ! sysfs_attr_write_verify "$DEV_DIR/polling_interval" "$poll" "$OUT_DIR/write.err" 0 >/dev/null; then
            test_result_record FAIL "$dev cycle $cycle: restoring polling_interval $poll failed: $(cat "$OUT_DIR/write.err" 2>/dev/null)"
        fi
    done <"$OUT_DIR/total-stop-$cycle.txt"
    for DEV_DIR in $MEMLAT_DEVICES; do
        printf '%s %s\n' "${DEV_DIR##*/}" "$(stat_field "$DEV_DIR" total)"
    done >"$OUT_DIR/total-resume-$cycle.txt"
    drive_load "resume-$cycle" || true
    for DEV_DIR in $MEMLAT_DEVICES; do
        dev=${DEV_DIR##*/}
        before=$(awk -v k="$dev" '$1 == k { print $2 }' "$OUT_DIR/total-resume-$cycle.txt")
        after=$(stat_field "$DEV_DIR" total)
        if ! vote_moved "resume-$cycle" "$dev"; then
            test_result_record SKIP "$dev cycle $cycle: the firmware vote did not move after the monitor restart, resumed tracking cannot be observed"
        elif [ -n "$before" ] && [ -n "$after" ] && [ "$after" -gt "$before" ]; then
            test_result_record PASS "$dev cycle $cycle: after polling_interval went from 0 back to its value trans_stat tracks again ($before -> $after)"
        else
            test_result_record FAIL "$dev cycle $cycle: polling_interval was restored from 0 but trans_stat stayed '$before' -> '$after' while cur_freq moved ($(mon_note "resume-$cycle" "$dev")), the monitor did not restart"
        fi
    done

    # Timer switch restarts the governor; tracking must continue.
    for DEV_DIR in $MEMLAT_DEVICES; do
        dev=${DEV_DIR##*/}
        timer=$(sysfs_attr_read "$DEV_DIR/timer" 2>/dev/null || true)
        case "$timer" in
            deferrable) other=delayed ;;
            delayed) other=deferrable ;;
            *) continue ;;
        esac
        if got=$(sysfs_attr_write_verify "$DEV_DIR/timer" "$other" "$OUT_DIR/write.err" 0) &&
           [ "$(sysfs_attr_read "$DEV_DIR/governor")" = remote ] &&
           [ "$(stat_field "$DEV_DIR" marked)" = 1 ] &&
           sysfs_attr_write_verify "$DEV_DIR/timer" "$timer" "$OUT_DIR/write.err" 0 >/dev/null; then
            test_result_record PASS "$dev cycle $cycle: timer switches $timer -> $other -> $timer with the governor kept and trans_stat intact"
        else
            test_result_record FAIL "$dev cycle $cycle: timer switch $timer -> $other -> $timer failed (read back '${got:-}', governor $(sysfs_attr_read "$DEV_DIR/governor"), trans_stat marked $(stat_field "$DEV_DIR" marked): $(cat "$OUT_DIR/write.err" 2>/dev/null))"
        fi
    done
    cycle=$((cycle + 1))
done
log_info "Load tool: ${LOAD_TOOL:-none}"

# Every field the test wrote is back at its value from before any write.
for DEV_DIR in $MEMLAT_DEVICES; do
    printf '%s governor=%s polling_interval=%s timer=%s min_freq=%s max_freq=%s\n' "${DEV_DIR##*/}" \
        "$(sysfs_attr_read "$DEV_DIR/governor" 2>/dev/null)" "$(sysfs_attr_read "$DEV_DIR/polling_interval" 2>/dev/null)" \
        "$(sysfs_attr_read "$DEV_DIR/timer" 2>/dev/null)" "$(sysfs_attr_read "$DEV_DIR/min_freq" 2>/dev/null)" \
        "$(sysfs_attr_read "$DEV_DIR/max_freq" 2>/dev/null)"
done >"$OUT_DIR/final.txt"
if [ "$(cat "$OUT_DIR/initial.txt")" = "$(cat "$OUT_DIR/final.txt")" ]; then
    test_result_record PASS "every devfreq field the test wrote (governor, polling_interval, timer; min_freq and max_freq only by rejected writes) reads its value from before any write"
else
    test_result_record FAIL "devfreq fields differ from their values before any write: $(awk 'NR == FNR { b[FNR] = $0; next } $0 != b[FNR] { printf "before [%s] after [%s] ", b[FNR], $0 }' "$OUT_DIR/initial.txt" "$OUT_DIR/final.txt")"
fi

# Console evidence: the firmware vote around every lifecycle load and the
# trans_stat totals before and after.
for cur_file in "$OUT_DIR"/cur-*.txt; do
    [ -e "$cur_file" ] || continue
    memlat_log_samples "sysfs ${cur_file##*/cur-}" "$cur_file" "" 0
done
for total_file in "$OUT_DIR"/total-*.txt "$OUT_DIR"/poll-*.txt "$OUT_DIR"/mon-*.txt; do
    [ -e "$total_file" ] || continue
    log_file_with_label "sysfs ${total_file##*/}" "$total_file" 20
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
