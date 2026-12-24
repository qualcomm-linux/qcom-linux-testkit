#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure CoreSight trace KPIs for one CPU trace source (ETE or ETMv4):
# bytes captured and capture throughput for a fixed pinned workload into
# every reachable sysfs sink (ETF and ETR), and the time to fill an ETR
# buffer behind the SMMU. Reports median, minimum and maximum per metric
# after warm-up captures, with every sample's trace content verified.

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

TESTNAME="CoreSight-Trace-Throughput-KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"

SAMPLES=10
WARMUP=2
SOURCE_SEL=""
SINKS_SEL=""
WORKLOAD=200000
BUFFER_SIZE=0x1000000
FILL_BUFFER_SIZE=0x1000000
FILL_SAMPLES=5
FILL_TIMEOUT=10
MIN_THROUGHPUT_KBPS=""
MAX_FILL_MS=""
HEAD_BYTES=65536

usage() {
    cat <<EOF
Usage: $0 [options]

  --samples N             Measured captures per sink (default $SAMPLES, at least 3)
  --warmup N              Unmeasured captures per sink first (default $WARMUP)
  --source NAME           CPU trace source, for example ete0 (default: the
                          source of the lowest schedulable CPU)
  --sinks LIST            Comma-separated sinks to measure (default: every
                          readable sink the source reaches)
  --workload N            Shell loop iterations of the pinned workload (default
                          $WORKLOAD); reduced during warm-up while a capture
                          fills the sink buffer
  --buffer-size BYTES     ETR buffer size for the throughput captures (default $BUFFER_SIZE)
  --fill-buffer-size BYTES
                          ETR buffer size for the fill-time samples (default
                          $FILL_BUFFER_SIZE, 0x400000 when rejected, smaller
                          when the measured throughput cannot fill it in half
                          of --fill-timeout)
  --fill-samples N        Measured ETR fill-time samples (default $FILL_SAMPLES, 0 skips)
  --fill-timeout S        Seconds to wait for an ETR to fill (default $FILL_TIMEOUT)
  --min-throughput-kbps N Optional goal: FAIL when a sink's median throughput is lower
  --max-fill-ms N         Optional goal: FAIL when an ETR's median fill time is higher
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples|--warmup|--source|--sinks|--workload|--buffer-size|--fill-buffer-size|--fill-samples|--fill-timeout|--min-throughput-kbps|--max-fill-ms)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --samples) SAMPLES=$2 ;;
                --warmup) WARMUP=$2 ;;
                --source) SOURCE_SEL=$2 ;;
                --sinks) SINKS_SEL=$2 ;;
                --workload) WORKLOAD=$2 ;;
                --buffer-size) BUFFER_SIZE=$2 ;;
                --fill-buffer-size) FILL_BUFFER_SIZE=$2 ;;
                --fill-samples) FILL_SAMPLES=$2 ;;
                --fill-timeout) FILL_TIMEOUT=$2 ;;
                --min-throughput-kbps) MIN_THROUGHPUT_KBPS=$2 ;;
                --max-fill-ms) MAX_FILL_MS=$2 ;;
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
for spec in "samples:$SAMPLES:3" "warmup:$WARMUP:0" "workload:$WORKLOAD:100" "fill-samples:$FILL_SAMPLES:0" "fill-timeout:$FILL_TIMEOUT:1"; do
    name=${spec%%:*}
    val=${spec#*:}
    min=${val#*:}
    val=${val%:*}
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "--$name must be a number, got '$val'" ;;
    esac
    [ "$val" -ge "$min" ] || test_result_finish FAIL "--$name must be at least $min, got $val"
done
if [ "$FILL_SAMPLES" -gt 0 ] && [ "$FILL_SAMPLES" -lt 3 ]; then
    test_result_finish FAIL "--fill-samples must be 0 or at least 3, got $FILL_SAMPLES"
fi
for spec in "min-throughput-kbps:$MIN_THROUGHPUT_KBPS" "max-fill-ms:$MAX_FILL_MS"; do
    case "${spec#*:}" in
        *[!0-9]*) test_result_finish FAIL "--${spec%%:*} must be a whole number, got '${spec#*:}'" ;;
    esac
done
case "$SOURCE_SEL" in
    *[!A-Za-z0-9_.-]*) test_result_finish FAIL "--source must be a CoreSight source name, got '$SOURCE_SEL'" ;;
esac
case "$SINKS_SEL" in
    *[!A-Za-z0-9_.,-]*) test_result_finish FAIL "--sinks must be a comma-separated list of CoreSight sink names, got '$SINKS_SEL'" ;;
esac
PAGE_SIZE=$(getconf PAGESIZE 2>/dev/null || printf '4096\n')
for spec in "buffer-size:$BUFFER_SIZE" "fill-buffer-size:$FILL_BUFFER_SIZE"; do
    val=${spec#*:}
    case "$val" in
        0x*|0X*)
            case "${val#0[xX]}" in
                ''|*[!0-9a-fA-F]*) test_result_finish FAIL "--${spec%%:*} must be a decimal or 0x hex byte count, got '$val'" ;;
            esac
            ;;
        ''|*[!0-9]*) test_result_finish FAIL "--${spec%%:*} must be a decimal or 0x hex byte count, got '$val'" ;;
    esac
    if [ $((val)) -le 0 ] || [ $((val % PAGE_SIZE)) -ne 0 ]; then
        test_result_finish FAIL "--${spec%%:*} $val must be a positive multiple of the $PAGE_SIZE-byte page size"
    fi
done

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat head readlink taskset wc sort date; then
    test_result_finish SKIP "Image-provided utilities for CoreSight validation are unavailable (awk od cat head readlink taskset wc sort date)"
fi
if [ ! -d "$CS_ROOT" ]; then
    reason=$(coresight_bus_absent_reason)
    case $? in
        1) test_result_finish FAIL "$reason" ;;
        *) test_result_finish SKIP "$reason" ;;
    esac
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "Enabling CoreSight sources needs root"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
ETR_RESTORE="$OUT_DIR/etr-restore.txt"
: >"$ETR_RESTORE" || test_result_finish FAIL "Cannot write $ETR_RESTORE"
IDLE_RESTORE="$OUT_DIR/cpuidle-restore.txt"
WINDOWS="$OUT_DIR/capture-windows.tsv"
: >"$WINDOWS" || test_result_finish FAIL "Cannot write $WINDOWS"

# cleanup
# Free the retained ETR buffers, restore ETR buffer settings and the cpuidle
# states, and unload the CTCU driver when this test loaded it.
cleanup() {
    cleanup_rc=0
    for cl_s in $SINKS; do
        coresight_sink_drain "$CS_ROOT/$cl_s" /dev "$OUT_DIR"
    done
    coresight_idle_release_all "$IDLE_RESTORE" || cleanup_rc=1
    if ! coresight_etr_restore_buffers "$ETR_RESTORE"; then
        log_fail "Could not restore the ETR buffer settings recorded in $ETR_RESTORE"
        cleanup_rc=1
    fi
    if [ "${CORESIGHT_CTCU_LOADED:-0}" = 1 ]; then
        coresight_ctcu_release
        [ -e /sys/module/coresight_ctcu ] || log_info "Unloaded coresight_ctcu, which this test loaded"
    fi
    if [ "$cleanup_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    fi
    return "$cleanup_rc"
}
SINKS=""
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "CoreSight throughput KPI interrupted, inspect $OUT_DIR"' HUP INT TERM

LOG_MARK=$(kernel_log_mark || printf '0\n')
coresight_cpu_sources "$CS_ROOT" >"$OUT_DIR/cpu-sources.txt"
if [ -n "$SOURCE_SEL" ]; then
    SOURCE=$(awk -v n="$SOURCE_SEL" '$1 == n { print $1 }' "$OUT_DIR/cpu-sources.txt")
    [ -n "$SOURCE" ] ||
        test_result_finish FAIL "--source $SOURCE_SEL is not a CPU trace source on a schedulable CPU (available: $(awk '{ printf "%s ", $1 }' "$OUT_DIR/cpu-sources.txt"))"
else
    SOURCE=$(awk 'NR == 1 { print $1 }' "$OUT_DIR/cpu-sources.txt")
    [ -n "$SOURCE" ] ||
        test_result_finish SKIP "No CPU trace source (ETE or ETMv4) on a schedulable CPU"
fi
# Called directly so CORESIGHT_CTCU_LOADED reaches the cleanup.
coresight_ctcu_prepare "$CS_ROOT" >"$OUT_DIR/ctcu.txt"
log_info "$(cat "$OUT_DIR/ctcu.txt")"

for dev in "$CS_ROOT"/*; do
    [ -r "$dev/enable_sink" ] || continue
    [ -c "/dev/${dev##*/}" ] || continue
    name=${dev##*/}
    if [ -n "$SINKS_SEL" ]; then
        case ",$SINKS_SEL," in
            *",$name,"*) ;;
            *) continue ;;
        esac
    fi
    want=$(CDPATH='' cd "$dev" && pwd -P) || continue
    if coresight_find_sink "$CS_ROOT/$SOURCE" /dev "" "$want" >/dev/null 2>&1; then
        SINKS="$SINKS $name"
    elif [ -n "$SINKS_SEL" ]; then
        test_result_finish FAIL "--sinks $name is not reachable from $SOURCE"
    fi
done
[ -n "$SINKS" ] ||
    test_result_finish SKIP "No sysfs-readable sink is reachable from $SOURCE${SINKS_SEL:+ among $SINKS_SEL}"
log_info "Measuring $SOURCE into:$SINKS"

# verify_head <capture-file> <trace-id> <label>
# Require the first $HEAD_BYTES bytes of a capture, or else its first MiB,
# to hold data for <trace-id> with an alignment synchronization packet.
# Return 1 otherwise, naming the trace IDs that were found.
verify_head() {
    for vh_len in "$HEAD_BYTES" 1048576; do
        head -c "$vh_len" "$1" >"$1.head" 2>/dev/null || return 1
        coresight_frame_id_summary "$1.head" >"$1.ids"
        rm -f "$1.head"
        vh_line=$(awk -v id="$2" '$1 == id' "$1.ids")
        vh_bytes=$(printf '%s\n' "$vh_line" | awk '{ print $2 + 0 }')
        vh_async=$(printf '%s\n' "$vh_line" | awk '{ print $3 + 0 }')
        if [ "$vh_bytes" -gt 0 ] && [ "$vh_async" -eq 1 ]; then
            log_info "[$3] trace ID $2: $vh_bytes bytes async=$vh_async in the first $vh_len of $(wc -c <"$1" | tr -d ' ') bytes; IDs (id bytes async): $(tr '\n' ';' <"$1.ids")"
            rm -f "$1.ids"
            return 0
        fi
        [ "$(wc -c <"$1" | tr -d ' ')" -gt "$vh_len" ] || break
    done
    test_result_record FAIL "$3: the first $vh_len bytes hold $vh_bytes bytes for trace ID $2 with async=$vh_async, not $SOURCE trace (trace IDs, bytes, sync: $(tr '\n' ';' <"$1.ids"))"
    cp "$1" "$1.failed" 2>/dev/null || true
    rm -f "$1.ids"
    return 1
}

# verify_tail <capture-file> <trace-id> <label>
# A full, wrapped buffer starts at an arbitrary packet, so require its newest
# MiB to hold data for <trace-id>. Return 1 otherwise, naming the trace IDs
# that were found.
verify_tail() {
    tail -c 1048576 "$1" >"$1.tail" 2>/dev/null || return 1
    coresight_frame_id_summary "$1.tail" >"$1.ids"
    rm -f "$1.tail"
    vt_bytes=$(awk -v id="$2" '$1 == id { print $2 + 0 }' "$1.ids")
    if [ "${vt_bytes:-0}" -gt 0 ]; then
        log_info "[$3] trace ID $2: $vt_bytes bytes in the newest MiB of $(wc -c <"$1" | tr -d ' ') bytes; IDs (id bytes async): $(tr '\n' ';' <"$1.ids")"
        rm -f "$1.ids"
        return 0
    fi
    test_result_record FAIL "$3: the newest MiB holds no data for trace ID $2, not $SOURCE trace (trace IDs, bytes, sync: $(tr '\n' ';' <"$1.ids"))"
    cp "$1" "$1.failed" 2>/dev/null || true
    rm -f "$1.ids"
    return 1
}

# median_of <kpi-file> <metric>
# Print the median column of one kpi.tsv row.
median_of() {
    awk -F'\t' -v m="$2" '$1 == m { print $4 }' "$1"
}

KPI="$OUT_DIR/kpi.tsv"
printf 'metric\tunit\tsamples\tmedian\tmin\tmax\n' >"$KPI"
printf 'sink\tsample\tworkload\tbytes\twindow_us\tkbps\n' >"$OUT_DIR/samples.tsv"
printf 'sink\tcapacity\tworkload\tnote\n' >"$OUT_DIR/sinks.tsv"
discarded=0

# Every online CPU stays out of power-down idle for all captures, so the TMC
# ready timeouts the maintainers attribute to trace throughput
# (qualcomm-linux/kernel#1726) are not mixed with CPU PM saves of the path.
coresight_idle_hold_all "$IDLE_RESTORE"
[ "$?" -ne 1 ] || test_result_finish FAIL "Could not hold every online CPU out of power-down idle for the captures, see $IDLE_RESTORE"

# window <intact> [bytes-per-s]
# Record the capture that started at $w0 for the TMC ready timeout verdict.
window() {
    coresight_capture_window "$WINDOWS" "$sink-$run" "$sink loops=$loops full=$full" "$w0" "${bytes:--}" "$1" "${2:-}"
}

# kpi_row <metric> <unit> <values-file>
kpi_row() {
    if kr_stats=$(numeric_min_median_max "$3"); then
        # shellcheck disable=SC2086 # Four numeric words.
        set -- "$1" "$2" $kr_stats
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$5" "$4" "$6" >>"$KPI"
    fi
}

for sink in $SINKS; do
    sdir="$CS_ROOT/$sink"
    if [ -e "$sdir/buf_modes_available" ]; then
        if ! coresight_etr_set_buffer "$sdir" "$BUFFER_SIZE" "$ETR_RESTORE"; then
            test_result_record FAIL "$sink rejected buffer_size=$BUFFER_SIZE"
            continue
        fi
    fi
    capacity=$(coresight_sink_capacity "$sdir") || capacity=0
    loops=$WORKLOAD
    note=""
    : >"$OUT_DIR/$sink-bytes.txt"
    : >"$OUT_DIR/$sink-kbps.txt"
    warm=0
    meas=0
    run=0
    sink_ok=1
    full=0
    while [ "$meas" -lt "$SAMPLES" ]; do
        run=$((run + 1))
        cap="$OUT_DIR/$sink-$run"
        mkdir -p "$cap" || test_result_finish FAIL "Cannot create $cap"
        bytes=-
        w0=$(coresight_uptime)
        coresight_multi_capture "$CS_ROOT" /dev "$cap" "$sdir" "$SOURCE" "$loops" >"$cap/capture.log" 2>&1
        rc=$?
        if [ "$rc" -ne 0 ]; then
            window 0
            cat "$cap/capture.log"
            if [ "$rc" -eq 4 ]; then
                test_result_record SKIP "$sink was not measured: $(tail -n 1 "$cap/capture.log")"
            else
                test_result_record FAIL "Capture $run into $sink failed: $(tail -n 1 "$cap/capture.log"), see $cap"
            fi
            sink_ok=0
            break
        fi
        bytes=$(wc -c <"$cap/$sink.bin" | tr -d ' ')
        id=$(awk 'NR == 1 { print $2 }' "$cap/sources.txt")
        # A wrapped buffer holds only its capacity, not the bytes traced.
        if [ "$capacity" -gt 0 ] && [ "$bytes" -ge "$capacity" ]; then
            if [ "$full" -eq 0 ] && [ "$meas" -eq 0 ] && [ "$loops" -gt 100 ]; then
                rm -f "$cap/$sink.bin"
                window -
                loops=$((loops / 4))
                [ "$loops" -ge 100 ] || loops=100
                log_info "$sink filled its $capacity-byte buffer, reducing the workload to $loops iterations"
                warm=0
                continue
            fi
            if [ "$full" -eq 0 ] && [ "$meas" -eq 0 ]; then
                # The buffer fills within the minimum workload: every
                # sample is then a full buffer, which bounds the
                # throughput from below by capacity over the window.
                full=1
                note="lower bound"
                warm=0
                log_info "$sink fills its $capacity-byte buffer within $loops workload iterations, measuring a lower bound of its throughput from full-buffer captures"
            fi
            if [ "$full" -eq 0 ]; then
                rm -f "$cap/$sink.bin"
                window -
                discarded=$((discarded + 1))
                log_warn "Capture $run into $sink discarded: it filled the $capacity-byte buffer"
                [ "$discarded" -le $((SAMPLES * 2)) ] || break
                continue
            fi
            if ! verify_tail "$cap/$sink.bin" "$id" "Full capture $run into $sink"; then
                window 0
                sink_ok=0
                break
            fi
            rm -f "$cap/$sink.bin"
        elif [ "$full" -eq 1 ]; then
            rm -f "$cap/$sink.bin"
            window -
            discarded=$((discarded + 1))
            log_warn "Capture $run into $sink discarded: $bytes bytes did not fill the $capacity-byte buffer in lower-bound mode"
            [ "$discarded" -le $((SAMPLES * 2)) ] || break
            continue
        else
            if ! verify_head "$cap/$sink.bin" "$id" "Capture $run into $sink"; then
                window 0
                sink_ok=0
                break
            fi
            rm -f "$cap/$sink.bin"
        fi
        if [ "$warm" -lt "$WARMUP" ]; then
            window 1
            warm=$((warm + 1))
            continue
        fi
        read -r c0 c1 u0 u1 <"$cap/window.txt" || c0=""
        if ! win=$(clock_ns_interval "$c0" "$c1" "$u0" "$u1") || [ "$win" -le 0 ]; then
            window 1
            discarded=$((discarded + 1))
            log_warn "Capture $run into $sink discarded: the wall clock moved differently from /proc/uptime (clock step)"
            [ "$discarded" -le $((SAMPLES * 2)) ] || break
            continue
        fi
        meas=$((meas + 1))
        kbps=$(awk -v b="$bytes" -v w="$win" 'BEGIN { printf "%.1f", b / 1024 / (w / 1000000000) }')
        window 1 "$(awk -v b="$bytes" -v w="$win" 'BEGIN { printf "%.0f", b / (w / 1000000000) }')"
        printf '%s\t%d\t%d\t%d\t%.0f\t%s\n' "$sink" "$meas" "$loops" "$bytes" "$(awk -v w="$win" 'BEGIN { print w / 1000 }')" "$kbps" >>"$OUT_DIR/samples.tsv"
        printf '%s\n' "$bytes" >>"$OUT_DIR/$sink-bytes.txt"
        log_info "[SAMPLE] $sink run=$meas loops=$loops bytes=$bytes window_us=$(awk -v w="$win" 'BEGIN { printf "%.0f", w / 1000 }') kib_per_s=$kbps${note:+ ($note)}"
        printf '%s\n' "$kbps" >>"$OUT_DIR/$sink-kbps.txt"
    done
    printf '%s\t%s\t%s\t%s\n' "$sink" "$capacity" "$loops" "${note:-measured}" >>"$OUT_DIR/sinks.tsv"
    [ "$sink_ok" -eq 1 ] || continue
    if [ "$full" -eq 1 ]; then
        kpi_row "$sink throughput-lower-bound" KiB/s "$OUT_DIR/$sink-kbps.txt"
        n=$(awk -F'\t' -v m="$sink throughput-lower-bound" '$1 == m { print $3 }' "$KPI")
        if [ "${n:-0}" -lt 3 ]; then
            test_result_record FAIL "Fewer than 3 valid full-buffer samples into $sink ($discarded discarded so far), see $OUT_DIR/samples.tsv"
            continue
        fi
        test_result_record PASS "$SOURCE into $sink: every one of $n captures at $loops workload iterations filled the $capacity-byte buffer with $SOURCE trace, throughput into $sink is at least $(median_of "$KPI" "$sink throughput-lower-bound") KiB/s (median capacity over capture window)"
        continue
    fi
    kpi_row "$sink capture-bytes" bytes "$OUT_DIR/$sink-bytes.txt"
    kpi_row "$sink throughput" KiB/s "$OUT_DIR/$sink-kbps.txt"
    n=$(awk -F'\t' -v m="$sink throughput" '$1 == m { print $3 }' "$KPI")
    if [ "${n:-0}" -lt 3 ]; then
        test_result_record FAIL "Fewer than 3 valid throughput samples into $sink ($discarded discarded so far), see $OUT_DIR/samples.tsv"
        continue
    fi
    med=$(median_of "$KPI" "$sink throughput")
    test_result_record PASS "$SOURCE into $sink: median $(median_of "$KPI" "$sink capture-bytes") bytes and $med KiB/s for $loops workload iterations over $n verified captures"
    if [ -n "$MIN_THROUGHPUT_KBPS" ]; then
        if awk -v m="$med" -v g="$MIN_THROUGHPUT_KBPS" 'BEGIN { exit !(m < g) }'; then
            test_result_record FAIL "Median throughput into $sink $med KiB/s is below the goal of $MIN_THROUGHPUT_KBPS KiB/s"
        else
            test_result_record PASS "Median throughput into $sink $med KiB/s meets the goal of $MIN_THROUGHPUT_KBPS KiB/s"
        fi
    fi
done

# ETR fill time: the buffer size is chosen so the measured throughput fills
# it within half of the timeout.
if [ "$FILL_SAMPLES" -gt 0 ]; then
    for sink in $SINKS; do
        sdir="$CS_ROOT/$sink"
        [ -e "$sdir/buf_modes_available" ] || continue
        med=$(median_of "$KPI" "$sink throughput")
        sizes=""
        for size in "$FILL_BUFFER_SIZE" 0x400000 0x100000; do
            [ $((size)) -le $((FILL_BUFFER_SIZE)) ] || continue
            case " $sizes " in
                *" $((size)) "*) continue ;;
            esac
            if [ -n "$med" ] && awk -v s="$((size))" -v m="$med" -v t="$FILL_TIMEOUT" 'BEGIN { exit !(s / 1024 / m > t / 2) }'; then
                log_info "$sink at $med KiB/s would need more than $((FILL_TIMEOUT / 2))s to fill $(printf '%#x' "$((size))") bytes"
                continue
            fi
            sizes="$sizes $((size))"
        done
        [ -n "$sizes" ] || sizes=$((0x100000))
        fill_size=""
        : >"$OUT_DIR/$sink-fill-ms.txt"
        : >"$OUT_DIR/$sink-fill-kbps.txt"
        notfull=0
        fill_ok=1
        for size in $sizes; do
            if ! coresight_etr_set_buffer "$sdir" "$size" "$ETR_RESTORE"; then
                log_info "$sink rejected buffer_size=$(printf '%#x' "$size") for the fill samples"
                continue
            fi
            fdir="$OUT_DIR/$sink-fill-warmup-$size"
            mkdir -p "$fdir" || test_result_finish FAIL "Cannot create $fdir"
            w0=$(coresight_uptime)
            coresight_sink_fill_time "$CS_ROOT" /dev "$fdir" "$SOURCE" "$sdir" "$FILL_TIMEOUT" >"$fdir/fill.log" 2>&1
            rc=$?
            coresight_capture_window "$WINDOWS" "$sink-fill-warmup-$size" "$sink fill-warmup size=$size" "$w0" - -
            rm -f "$fdir/fill.bin"
            coresight_sink_drain "$sdir" /dev "$fdir"
            if [ "$rc" -eq 1 ] && grep -q 'Cannot enable sink' "$fdir/fill.log"; then
                log_info "$sink could not allocate a $(printf '%#x' "$size")-byte buffer: $(tail -n 1 "$fdir/fill.log")"
                continue
            fi
            fill_size=$size
            break
        done
        if [ -z "$fill_size" ]; then
            test_result_record FAIL "$sink could not be enabled with any fill buffer size ($sizes), see $OUT_DIR"
            continue
        fi
        if [ "$rc" -eq 4 ]; then
            test_result_record SKIP "$sink fill time was not measured: $(tail -n 1 "$fdir/fill.log")"
            continue
        fi
        if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then
            test_result_record FAIL "The $sink fill warm-up failed: $(tail -n 1 "$fdir/fill.log"), see $fdir"
            continue
        fi
        s=0
        while [ "$s" -lt "$FILL_SAMPLES" ]; do
            s=$((s + 1))
            fdir="$OUT_DIR/$sink-fill-$s"
            mkdir -p "$fdir" || test_result_finish FAIL "Cannot create $fdir"
            w0=$(coresight_uptime)
            coresight_sink_fill_time "$CS_ROOT" /dev "$fdir" "$SOURCE" "$sdir" "$FILL_TIMEOUT" >"$fdir/fill.log" 2>&1
            rc=$?
            case "$rc" in
                0|3) ;;
                *)
                    cat "$fdir/fill.log"
                    test_result_record FAIL "Fill sample $s of $sink failed: $(tail -n 1 "$fdir/fill.log"), see $fdir"
                    fill_ok=0
                    ;;
            esac
            if [ "$fill_ok" -eq 1 ]; then
                id=$(cat "$fdir/traceid.txt" 2>/dev/null)
                if ! verify_head "$fdir/fill.bin" "$((id))" "Fill sample $s of $sink"; then
                    fill_ok=0
                fi
            fi
            got=0
            [ ! -f "$fdir/fill.bin" ] || got=$(wc -c <"$fdir/fill.bin" | tr -d ' ')
            f_bps=-
            if [ "$fill_ok" -eq 1 ] && [ "$rc" -eq 0 ] && read -r c0 c1 u0 u1 <"$fdir/fill.txt" &&
               fill=$(clock_ns_interval "$c0" "$c1" "$u0" "$u1") && [ "$fill" -gt 0 ]; then
                f_bps=$(awk -v f="$fill" -v b="$fill_size" 'BEGIN { printf "%.0f", b / (f / 1000000000) }')
            fi
            coresight_capture_window "$WINDOWS" "$sink-fill-$s" "$sink fill size=$fill_size" "$w0" "$got" "$fill_ok" "$f_bps"
            rm -f "$fdir/fill.bin"
            coresight_sink_drain "$sdir" /dev "$fdir"
            [ "$fill_ok" -eq 1 ] || break
            if [ "$rc" -eq 3 ]; then
                log_info "[FILL] $sink sample $s: not full within ${FILL_TIMEOUT}s, $got bytes"
                notfull=$((notfull + 1))
                continue
            fi
            if [ "${got:-0}" -ne "$fill_size" ]; then
                log_warn "Fill sample $s of $sink reported Full but returned ${got:-0} of $fill_size bytes"
            fi
            read -r c0 c1 u0 u1 <"$fdir/fill.txt" || c0=""
            if ! fill=$(clock_ns_interval "$c0" "$c1" "$u0" "$u1") || [ "$fill" -le 0 ]; then
                discarded=$((discarded + 1))
                log_warn "Fill sample $s of $sink discarded: the wall clock moved differently from /proc/uptime (clock step)"
                continue
            fi
            awk -v f="$fill" 'BEGIN { printf "%.3f\n", f / 1000000 }' >>"$OUT_DIR/$sink-fill-ms.txt"
            log_info "[FILL] $sink sample $s: $got of $fill_size bytes in $(awk -v f="$fill" 'BEGIN { printf "%.3f", f / 1000000 }') ms"
            awk -v f="$fill" -v b="$fill_size" 'BEGIN { printf "%.1f\n", b / 1024 / (f / 1000000000) }' >>"$OUT_DIR/$sink-fill-kbps.txt"
        done
        [ "$fill_ok" -eq 1 ] || continue
        kpi_row "$sink fill-time-$(printf '%#x' "$fill_size")" ms "$OUT_DIR/$sink-fill-ms.txt"
        kpi_row "$sink fill-rate" KiB/s "$OUT_DIR/$sink-fill-kbps.txt"
        n=$(awk -F'\t' -v m="$sink fill-rate" '$1 == m { print $3 }' "$KPI")
        if [ "$notfull" -eq "$FILL_SAMPLES" ]; then
            log_info "$sink did not fill $(printf '%#x' "$fill_size") bytes within ${FILL_TIMEOUT}s in any sample, the fill time exceeds the timeout"
            if [ -n "$MAX_FILL_MS" ]; then
                test_result_record FAIL "$sink did not fill within ${FILL_TIMEOUT}s, above the goal of $MAX_FILL_MS ms"
            fi
            continue
        fi
        if [ "${n:-0}" -lt 3 ]; then
            test_result_record FAIL "Fewer than 3 valid fill samples for $sink ($notfull not full, $discarded discarded so far), see $OUT_DIR"
            continue
        fi
        fmed=$(median_of "$KPI" "$sink fill-time-$(printf '%#x' "$fill_size")")
        test_result_record PASS "$SOURCE filled the $(printf '%#x' "$fill_size")-byte $sink buffer in a median $fmed ms ($(median_of "$KPI" "$sink fill-rate") KiB/s) over $n samples"
        if [ -n "$MAX_FILL_MS" ]; then
            if awk -v m="$fmed" -v g="$MAX_FILL_MS" 'BEGIN { exit !(m > g) }'; then
                test_result_record FAIL "Median $sink fill time $fmed ms exceeds the goal of $MAX_FILL_MS ms"
            else
                test_result_record PASS "Median $sink fill time $fmed ms meets the goal of $MAX_FILL_MS ms"
            fi
        fi
    done
fi

log_info "Provenance: kernel $(uname -r), source $SOURCE (CPU $(awk -v n="$SOURCE" '$1 == n { print $2 }' "$OUT_DIR/cpu-sources.txt")), clock $(date +%s%N 2>/dev/null | grep -q '^[0-9]*$' && printf 'date +%%s%%N' || printf '/proc/uptime'), $WARMUP warm-up captures per sink, $discarded samples discarded"
log_info "Sinks (capacity bytes, workload iterations):"
while IFS= read -r row; do
    log_info "  $row"
done <"$OUT_DIR/sinks.tsv"
log_info "KPI:"
while IFS= read -r row; do
    log_info "  $row"
done <"$KPI"
coresight_idle_release_all "$IDLE_RESTORE" ||
    test_result_record FAIL "Could not restore the cpuidle states recorded in $IDLE_RESTORE"

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log" ||
        [ -s "$OUT_DIR/kernel-known-issues.log" ]; then
        coresight_tmc_ready_report "$OUT_DIR/kernel-faults.log" "$WINDOWS" "$OUT_DIR" measurements "$OUT_DIR/kernel-known-issues.log"
    fi
else
    log_warn "Kernel log is unavailable, trace driver messages during the measurements were not checked"
fi

test_result_finish
