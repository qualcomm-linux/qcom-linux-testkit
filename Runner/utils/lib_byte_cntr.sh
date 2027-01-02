#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Shared helpers of the ETR byte-counter (CTCU byte-cntr) suites. Needs
# functestlib.sh and coresight_common.sh sourced first.
#
# Interface (posted series "coresight: ctcu: Enable byte-cntr function for TMC
# ETR", v27, https://lore.kernel.org/all/20261217-enable-byte-cntr-for-ctcu-v27-0-a74e60dc9011@oss.qualcomm.com/):
#   /sys/bus/coresight/devices/ctcuN/irq_enabled<port>  RW 0|1, per ETR port
#   /dev/tmc_etrN                                        byte-cntr read node
#   /proc/interrupts                                     one CTCU interrupt
#                                                        per ETR port, named
#                                                        after the CTCU device
# With irq_enabled<port>=1 and an ETR buffer_size of at least 1 MiB, enabling
# the trace path programs the CTCU IRQCTRL register with buffer_size / 20
# (coresight-ctcu-byte-cntr.c, ctcu_byte_cntr_start(): MAX_IRQ_CNT 20,
# BYTE_CNTR_MIN_BUF_SIZE 1 MiB, one register unit is 8 bytes), so the CTCU
# raises one interrupt per that many bytes entering the ETR.

BC_CS=${BC_CS:-/sys/bus/coresight/devices}
BC_CTCU=""
BC_ETR=""
BC_PORT=""
BC_DEV=""
BC_SRC=""
BC_SINK_ON=0
BC_SRC_ON=0
BC_READER=""
BC_ORIG_IRQ=""
BC_ORIG_SIZE=""
BC_ORIG_MODE=""
BC_IDLE_FILE=""
BC_IRQNAME=""
BC_DIV=20
BC_HOOK=""
BC_TOL_PCT=30
BC_TOL_ABS=2
BC_ETR_WANT=""
BC_ETRS=""
BC_OW_COUNT=0
BC_TAIL_WRAP=0
BC_EXTEND=4
BC_LOSS_RETRIES=2
BC_CC=0

# bc_kv <line> <key>: print the value of key=value in a client RESULT line.
bc_kv() {
    printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -n 1
}

# bc_threshold <buffer-size>: bytes per interrupt the driver programs.
bc_threshold() {
    printf '%s\n' "$(($1 / BC_DIV / 8 * 8))"
}

# bc_irq_total: sum of the per-CPU counts of every CTCU interrupt line in
# /proc/interrupts (the last column is the CTCU platform device name).
bc_irq_total() {
    awk -v name="$BC_IRQNAME" '
        NR == 1 { cpus = NF; next }
        $NF == name { for (i = 2; i <= cpus + 1; i++) sum += $i }
        END { print sum + 0 }' "${BC_INTERRUPTS:-/proc/interrupts}"
}

bc_irq_lines() {
    awk -v name="$BC_IRQNAME" '$NF == name { print }' "${BC_INTERRUPTS:-/proc/interrupts}"
}

bc_sleep() {
    sleep "$1" 2>/dev/null || sleep 1
}

# bc_set <attribute> <value>: write and read back, log the step.
bc_set() {
    if coresight_write "$1" "$2"; then
        log_info "[sysfs] ${1#"$BC_CS"/} <- $2: ok, reads back $(cat "$1" 2>/dev/null)"
        return 0
    fi
    log_info "[sysfs] ${1#"$BC_CS"/} <- $2: refused or not reflected, reads back $(cat "$1" 2>/dev/null)"
    return 1
}

# bc_try_write <attribute> <value>: write and print the kernel's errno text.
# Return 0 when accepted. Does not read back.
bc_try_write() {
    btw_err=$( (printf '%s\n' "$2" >"$1") 2>&1) || {
        printf '%s\n' "$btw_err" | sed '$!d; s/.*: //'
        return 1
    }
    return 0
}

# bc_require
# Discover the CTCU, ETR, port, source and interrupt, or finish SKIP naming
# what is missing. Needs TESTNAME and the result contract initialised.
bc_require() {
    # Seed the wall clock before the first step so console timestamps can be
    # correlated with the job; durations stay on the monotonic helpers.
    ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
    wait_for_time_sync || log_info "Time sync not confirmed; durations stay monotonic"
    if ! CHECK_DEPS_NO_EXIT=1 check_dependencies taskset awk grep od wc readlink python3 sed tr; then
        test_result_finish SKIP "Image-provided utilities for the byte-counter test are unavailable (taskset, python3, awk, od)"
    fi
    [ -d "$BC_CS" ] ||
        test_result_finish SKIP "No runtime CoreSight bus at $BC_CS, the kernel needs CONFIG_CORESIGHT and a TMC-ETR in the device tree"
    [ "$(id -u)" -eq 0 ] ||
        test_result_finish SKIP "Configuring the ETR, the CTCU and trace sources needs root"
    BC_OUT=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
        test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
    log_info "Evidence: $BC_OUT"
    log_info "Target: $(uname -r) $(uname -m), CTCU byte-cntr series: coresight: ctcu: Enable byte-cntr function for TMC ETR (v27, FROMLIST)"
    coresight_ctcu_prepare "$BC_CS"
    for br_ctcu in "$BC_CS"/ctcu*; do
        [ -d "$br_ctcu" ] || continue
        BC_CTCU_SEEN="${BC_CTCU_SEEN:-} ${br_ctcu##*/}"
        for br_attr in "$br_ctcu"/irq_enabled*; do
            if [ -e "$br_attr" ]; then
                BC_CTCU=$br_ctcu
                break
            fi
        done
        [ -z "$BC_CTCU" ] || break
    done
    if [ -z "$BC_CTCU" ]; then
        if [ -n "${BC_CTCU_SEEN:-}" ]; then
            test_result_finish SKIP "CTCU${BC_CTCU_SEEN} has no irq_enabled<port> attribute: the kernel lacks the byte-cntr series (coresight: ctcu: enable byte-cntr for TMC ETR devices, FROMLIST, coresight-ctcu-byte-cntr.c)"
        fi
        test_result_finish SKIP "No CTCU device with irq_enabled<port> attributes is registered under $BC_CS: the device tree has no CTCU or the byte-cntr series (FROMLIST, CONFIG_CORESIGHT_CTCU) is not in this kernel"
    fi
    br_parent=$(readlink -f "$BC_CTCU" 2>/dev/null) || br_parent=""
    br_parent=${br_parent%/*}
    BC_IRQNAME=${br_parent##*/}
    if [ -z "$BC_IRQNAME" ] || [ -z "$(bc_irq_lines)" ]; then
        test_result_finish SKIP "${BC_CTCU##*/} (${BC_IRQNAME:-unknown}) has no interrupt line in /proc/interrupts: the CTCU device tree node lacks the interrupts property (arm64: dts: qcom: add interrupts to CTCU device) or the IRQ registration failed"
    fi
    log_info "CTCU ${BC_CTCU##*/} (platform device $BC_IRQNAME) interrupt lines:"
    bc_irq_lines | cut -c1-160
    if ! coresight_etr_devices "$BC_CS" >"$BC_OUT/etr-devices.txt"; then
        test_result_finish SKIP "No CoreSight TMC-ETR with buffer mode controls is registered"
    fi
    for br_flag in "$BC_CS"/*/enable_source "$BC_CS"/*/enable_sink; do
        [ -e "$br_flag" ] || continue
        if [ "$(cat "$br_flag" 2>/dev/null)" = 1 ]; then
            test_result_finish SKIP "Trace component already active: $br_flag, existing tracing is left untouched"
        fi
    done
    while IFS= read -r br_etr; do
        [ -n "$br_etr" ] || continue
        br_name=${br_etr##*/}
        [ -z "$BC_ETR_WANT" ] || [ "$BC_ETR_WANT" = "$br_name" ] || continue
        br_port=$(coresight_in_port "$BC_CTCU" "$br_name") || {
            log_info "$br_name is not connected to ${BC_CTCU##*/}, skipped"
            continue
        }
        [ -e "$BC_CTCU/irq_enabled$br_port" ] || {
            log_info "$br_name feeds ${BC_CTCU##*/} port $br_port, which has no irq_enabled$br_port attribute, skipped"
            continue
        }
        [ -c "/dev/$br_name" ] || {
            log_info "/dev/$br_name is not a character device, skipped"
            continue
        }
        br_pair=$(coresight_find_pair "$BC_CS" /dev "" "$br_etr" 2>"$BC_OUT/pair-$br_name.err") || {
            log_info "$br_name: $(cat "$BC_OUT/pair-$br_name.err")"
            continue
        }
        BC_ETRS="$BC_ETRS $br_etr|$br_port|${br_pair%%|*}|${br_pair##*|}"
        if [ -z "$BC_ETR" ]; then
            BC_ETR=$br_etr
            BC_PORT=$br_port
            BC_SRC=${br_pair%%|*}
            BC_CPU=${br_pair##*|}
            BC_DEV=/dev/$br_name
        fi
    done <"$BC_OUT/etr-devices.txt"
    if [ -z "$BC_ETR" ]; then
        test_result_finish SKIP "No TMC-ETR connected to ${BC_CTCU##*/} with an irq_enabled<port> attribute, a /dev node and a schedulable CPU trace source${BC_ETR_WANT:+ (requested $BC_ETR_WANT)}"
    fi
    BC_ORIG_IRQ=$(cat "$BC_CTCU/irq_enabled$BC_PORT" 2>/dev/null) || BC_ORIG_IRQ=0
    BC_ORIG_SIZE=$(cat "$BC_ETR/buffer_size" 2>/dev/null) || BC_ORIG_SIZE=""
    BC_ORIG_MODE=$(cat "$BC_ETR/buf_mode_preferred" 2>/dev/null) || BC_ORIG_MODE=""
    BC_IDLE_FILE="$BC_OUT/cpuidle-restore.txt"
    log_info "Selected ${BC_ETR##*/} (port $BC_PORT of ${BC_CTCU##*/}), source ${BC_SRC##*/} on CPU $BC_CPU, node $BC_DEV"
    log_info "Saved state: irq_enabled$BC_PORT=$BC_ORIG_IRQ buffer_size=$BC_ORIG_SIZE buf_mode_preferred=$BC_ORIG_MODE"
    # byte-cntr does not start for the reserved and CATU modes (ctcu_byte_cntr_start).
    if [ -r "$BC_ETR/buf_modes_available" ]; then
        case " $(cat "$BC_ETR/buf_modes_available") " in
            *" tmc-sg "*) bc_set "$BC_ETR/buf_mode_preferred" tmc-sg || test_result_finish FAIL "${BC_ETR##*/} rejected buf_mode_preferred=tmc-sg although buf_modes_available lists it" ;;
        esac
    fi
    BC_KLOG_MARK=$(kernel_log_mark || printf '0\n')
}

# bc_cleanup: stop the reader and load, disable the path and restore every
# attribute this test changed. Return 1 on a failed restore.
bc_cleanup() {
    bcc_rc=0
    if [ -n "$BC_READER" ]; then
        kill "$BC_READER" 2>/dev/null || true
        wait "$BC_READER" 2>/dev/null || true
        BC_READER=""
    fi
    cpu_load_stop
    if [ "$BC_SRC_ON" = 1 ]; then
        BC_SRC_ON=0
        coresight_write "$BC_SRC/enable_source" 0 || { log_fail "Could not disable ${BC_SRC##*/}"; bcc_rc=1; }
    fi
    if [ "$BC_SINK_ON" = 1 ]; then
        BC_SINK_ON=0
        coresight_write "$BC_ETR/enable_sink" 0 || { log_fail "Could not disable ${BC_ETR##*/}"; bcc_rc=1; }
    fi
    if [ -n "$BC_ETR" ]; then
        coresight_sink_drain "$BC_ETR" /dev "$BC_OUT"
        if [ -n "$BC_ORIG_IRQ" ] && [ "$(cat "$BC_CTCU/irq_enabled$BC_PORT" 2>/dev/null)" != "$BC_ORIG_IRQ" ]; then
            coresight_write "$BC_CTCU/irq_enabled$BC_PORT" "$BC_ORIG_IRQ" ||
                { log_fail "Could not restore irq_enabled$BC_PORT=$BC_ORIG_IRQ"; bcc_rc=1; }
        fi
        if [ -n "$BC_ORIG_SIZE" ] && [ "$(cat "$BC_ETR/buffer_size" 2>/dev/null)" != "$BC_ORIG_SIZE" ]; then
            coresight_write "$BC_ETR/buffer_size" "$BC_ORIG_SIZE" ||
                { log_fail "Could not restore buffer_size=$BC_ORIG_SIZE"; bcc_rc=1; }
        fi
        if [ -n "$BC_ORIG_MODE" ] && [ "$(cat "$BC_ETR/buf_mode_preferred" 2>/dev/null)" != "$BC_ORIG_MODE" ]; then
            coresight_write "$BC_ETR/buf_mode_preferred" "$BC_ORIG_MODE" ||
                { log_fail "Could not restore buf_mode_preferred=$BC_ORIG_MODE"; bcc_rc=1; }
        fi
    fi
    if [ -n "$BC_IDLE_FILE" ] && [ -s "$BC_IDLE_FILE" ]; then
        cpuidle_restore "$BC_IDLE_FILE" || { log_fail "Could not restore cpuidle states held for CPU $BC_CPU"; bcc_rc=1; }
        : >"$BC_IDLE_FILE"
    fi
    # Unload coresight_ctcu when bc_require loaded it.
    coresight_ctcu_release
    if [ "$bcc_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    fi
    return "$bcc_rc"
}

# bc_hold_idle: keep the source CPU out of power-down idle, which would power
# off its trace unit.
bc_hold_idle() {
    [ ! -s "$BC_IDLE_FILE" ] || return 0
    cpuidle_hold_shallow "$BC_CPU" "$BC_IDLE_FILE"
    case $? in
        0) log_info "CPU $BC_CPU held out of power-down idle: $(tr '\n' ';' <"$BC_IDLE_FILE")" ;;
        2) log_info "CPU $BC_CPU has no cpuidle state deeper than WFI" ;;
        *) log_warn "Could not hold CPU $BC_CPU out of power-down idle, see $BC_IDLE_FILE" ;;
    esac
    return 0
}

# bc_trace_on <buffer-size> [irq_enabled=1] [outdir]
# Configure the ETR and CTCU, enable the sink and the CPU source and start a
# busy workload on the source CPU. Saves the trace ID in <outdir>/traceid.txt.
bc_trace_on() {
    bto_size=$1
    bto_irq=${2:-1}
    bto_dir=${3:-$BC_OUT}
    bc_set "$BC_ETR/buffer_size" "$(printf '0x%x' "$bto_size")" || return 1
    bc_set "$BC_CTCU/irq_enabled$BC_PORT" "$bto_irq" || return 1
    bc_hold_idle
    BC_SINK_ON=1
    bc_set "$BC_ETR/enable_sink" 1 || return 1
    BC_SRC_ON=1
    bc_set "$BC_SRC/enable_source" 1 || return 1
    if [ -r "$BC_SRC/mgmt/trctraceid" ]; then
        cat "$BC_SRC/mgmt/trctraceid" >"$bto_dir/traceid.txt" 2>/dev/null || true
    fi
    cpu_load_start "$BC_CPU" || { log_fail "The trace workload on CPU $BC_CPU did not start"; return 1; }
    return 0
}

# bc_trace_off: stop the workload and disable the source and the sink.
bc_trace_off() {
    bcf_rc=0
    cpu_load_stop
    if [ "$BC_SRC_ON" = 1 ]; then
        BC_SRC_ON=0
        bc_set "$BC_SRC/enable_source" 0 || bcf_rc=1
    fi
    if [ "$BC_SINK_ON" = 1 ]; then
        BC_SINK_ON=0
        bc_set "$BC_ETR/enable_sink" 0 || bcf_rc=1
    fi
    return "$bcf_rc"
}

# bc_reader_start <outfile> <duration-s> [resultfile]
# Start the byte-cntr reader in the background and wait until it holds the
# node open. Sets BC_READER. Return 1 when the open failed (the RESULT line is
# in <resultfile>, default <outfile>.result).
bc_reader_start() {
    brs_res=${3:-$1.result}
    rm -f "$1.ready"
    log_info "[cmd] python3 $TOOLS/byte_cntr_client.py read $BC_DEV --duration $2 --out $1 --ready-file $1.ready"
    python3 "$TOOLS/byte_cntr_client.py" read "$BC_DEV" --duration "$2" --out "$1" --ready-file "$1.ready" >"$brs_res" 2>&1 &
    BC_READER=$!
    brs_n=0
    while [ ! -e "$1.ready" ] && [ "$brs_n" -lt 50 ]; do
        kill -0 "$BC_READER" 2>/dev/null || break
        bc_sleep 0.1
        brs_n=$((brs_n + 1))
    done
    if [ ! -e "$1.ready" ]; then
        wait "$BC_READER" 2>/dev/null || true
        BC_READER=""
        return 1
    fi
    return 0
}

# bc_reader_wait: wait for the background reader and print its RESULT line.
bc_reader_wait() {
    [ -n "$BC_READER" ] || return 1
    wait "$BC_READER" 2>/dev/null || true
    BC_READER=""
}

# bc_stream_run <label> <buffer-size> <duration-s> [irq_enabled=1]
# One traced session: trace on, byte-cntr reader streaming while the workload
# runs, the optional BC_HOOK called during the run, trace off, the reader's
# end of file awaited (max 20 s), the stopped trace's last buffer read with
# the generic read. When fewer than two blocks were streamed after
# <duration-s>, the trace keeps running, polled each second, up to
# BC_EXTEND times <duration-s> in total, so a slow trace source still gives a
# decidable count. Sets BC_RUN_DIR, BC_BYTES (stream plus last buffer),
# BC_STREAM_BYTES, BC_TAIL_BYTES, BC_IRQ (interrupt delta), BC_THR, BC_MS
# (traced time), BC_READ_MS (reader open to end of file), BC_RES (reader
# RESULT line), BC_OW_COUNT (number of "Data overwrite happened" warnings in
# the session), BC_TAIL_WRAP (1 when the last buffer came back full, so it may
# have wrapped after the last switch). Return 0 on a completed
# session, 1 trace setup failed, 3 the reader's open was refused (BC_RES holds
# the errno), 4 the reader did not reach end of file after the trace stopped
# (still blocked 20 s after the stop, or its own deadline expired first), 5 a
# byte-cntr read failed with an error (BC_RES holds read_err).
bc_stream_run() {
    BC_RUN_DIR="$BC_OUT/$1"
    mkdir -p "$BC_RUN_DIR" || return 1
    BC_THR=$(bc_threshold "$2")
    bsr_irq0=$(bc_irq_total)
    BC_OW_COUNT=0
    BC_TAIL_WRAP=0
    bsr_mark=$(kernel_log_mark || printf '0\n')
    log_info "[$1] size=$2 irq_enabled=${4:-1} threshold=$BC_THR bytes per interrupt, duration=${3}s, interrupts before=$bsr_irq0"
    if ! bc_trace_on "$2" "${4:-1}" "$BC_RUN_DIR"; then
        bc_trace_off || true
        return 1
    fi
    bsr_t0=$(get_monotonic_ms)
    if ! bc_reader_start "$BC_RUN_DIR/stream.bin" $(($3 * BC_EXTEND + 20)); then
        BC_RES=$(cat "$BC_RUN_DIR/stream.bin.result" 2>/dev/null)
        log_info "[$1] reader open refused: $BC_RES"
        bc_trace_off || true
        return 3
    fi
    if [ -n "$BC_HOOK" ]; then
        "$BC_HOOK" "$BC_RUN_DIR"
    fi
    bsr_t1=$(get_monotonic_ms)
    bsr_rest=$(($3 * 1000 - (bsr_t1 - bsr_t0)))
    if [ "$bsr_rest" -gt 0 ]; then
        bc_sleep "$((bsr_rest / 1000)).$(printf '%03d' $((bsr_rest % 1000)))"
    fi
    bsr_limit=$(($3 * BC_EXTEND * 1000))
    bsr_got=$(wc -c <"$BC_RUN_DIR/stream.bin" 2>/dev/null | tr -d ' ')
    if [ "${bsr_got:-0}" -lt $((BC_THR * 2)) ]; then
        log_info "[$1] only ${bsr_got:-0} bytes streamed after ${3}s, fewer than two blocks of $BC_THR bytes: tracing on, up to $((bsr_limit / 1000))s in total"
        while [ "${bsr_got:-0}" -lt $((BC_THR * 2)) ] && [ $(($(get_monotonic_ms) - bsr_t0)) -lt "$bsr_limit" ] &&
              kill -0 "$BC_READER" 2>/dev/null; do
            bc_sleep 1
            bsr_got=$(wc -c <"$BC_RUN_DIR/stream.bin" 2>/dev/null | tr -d ' ')
        done
        log_info "[$1] streamed ${bsr_got:-0} bytes after $(($(get_monotonic_ms) - bsr_t0)) ms"
    fi
    BC_MS=$(($(get_monotonic_ms) - bsr_t0))
    bc_trace_off || log_warn "[$1] disabling the trace path was refused"
    bsr_stop=$(get_monotonic_ms)
    BC_RES=""
    bsr_n=0
    while kill -0 "$BC_READER" 2>/dev/null && [ "$bsr_n" -lt 40 ]; do
        bc_sleep 0.5
        bsr_n=$((bsr_n + 1))
    done
    bsr_hung=0
    if kill -0 "$BC_READER" 2>/dev/null; then
        bsr_hung=1
        kill "$BC_READER" 2>/dev/null || true
    fi
    bc_reader_wait
    BC_RES=$(cat "$BC_RUN_DIR/stream.bin.result" 2>/dev/null)
    BC_END_MS=$(($(get_monotonic_ms) - bsr_stop))
    BC_STREAM_BYTES=$(bc_kv "$BC_RES" bytes)
    BC_STREAM_BYTES=${BC_STREAM_BYTES:-0}
    BC_READ_MS=$(bc_kv "$BC_RES" elapsed_ms)
    BC_READ_MS=${BC_READ_MS:-0}
    log_info "[$1] reader: $BC_RES (ended $BC_END_MS ms after the trace stopped)"
    bsr_eof=$(bc_kv "$BC_RES" eof)
    bsr_rerr=$(bc_kv "$BC_RES" read_errno)
    if [ "$bsr_hung" = 1 ] || [ "${bsr_rerr:-0}" != 0 ] || [ "${bsr_eof:-0}" != 1 ]; then
        BC_BYTES=$BC_STREAM_BYTES
        BC_IRQ=$(($(bc_irq_total) - bsr_irq0))
        if [ "$bsr_hung" != 1 ] && [ "${bsr_rerr:-0}" != 0 ]; then
            log_info "[$1] the byte-cntr read failed: read_err=$(bc_kv "$BC_RES" read_err)"
            return 5
        fi
        log_info "[$1] the reader did not reach end of file after the trace stopped (hung=$bsr_hung eof=${bsr_eof:-none} deadline=$(bc_kv "$BC_RES" deadline))"
        return 4
    fi
    log_info "[cmd] python3 $TOOLS/byte_cntr_client.py read $BC_DEV --duration 30 --out $BC_RUN_DIR/tail.bin"
    python3 "$TOOLS/byte_cntr_client.py" read "$BC_DEV" --duration 30 --out "$BC_RUN_DIR/tail.bin" >"$BC_RUN_DIR/tail.result" 2>&1 || true
    BC_TAIL_BYTES=$(bc_kv "$(cat "$BC_RUN_DIR/tail.result")" bytes)
    BC_TAIL_BYTES=${BC_TAIL_BYTES:-0}
    log_info "[$1] last buffer after the stop: $(cat "$BC_RUN_DIR/tail.result")"
    cat "$BC_RUN_DIR/stream.bin" "$BC_RUN_DIR/tail.bin" >"$BC_RUN_DIR/trace.bin" 2>/dev/null || true
    BC_BYTES=$((BC_STREAM_BYTES + BC_TAIL_BYTES))
    BC_IRQ=$(($(bc_irq_total) - bsr_irq0))
    if kernel_log_since "$bsr_mark" "$BC_RUN_DIR/kernel.log" &&
       grep -F 'Data overwrite happened' "$BC_RUN_DIR/kernel.log" >"$BC_RUN_DIR/overwrite.log"; then
        BC_OW_COUNT=$(wc -l <"$BC_RUN_DIR/overwrite.log" | tr -d ' ')
        log_info "[$1] the driver reported $BC_OW_COUNT data overwrite(s) during the session:"
        cut -c1-160 "$BC_RUN_DIR/overwrite.log" | head -n 5
    fi
    if [ "$BC_TAIL_BYTES" -ge $((BC_DIV * BC_THR)) ]; then
        BC_TAIL_WRAP=1
        log_info "[$1] the last buffer came back full ($BC_TAIL_BYTES bytes >= $BC_DIV blocks of $BC_THR), it may have wrapped after the last switch"
    fi
    log_info "[$1] bytes streamed=$BC_STREAM_BYTES last_buffer=$BC_TAIL_BYTES total=$BC_BYTES interrupts=$BC_IRQ traced=${BC_MS}ms"
    return 0
}

# bc_count_check <label>
# Compare the interrupt delta of the last bc_stream_run with the bytes read:
# expected = BC_BYTES / BC_THR, accepted within BC_TOL_PCT percent or
# BC_TOL_ABS interrupts, whichever is larger. Prints the numbers. Return 0
# inside, 1 outside, 2 when too few bytes (< 2 thresholds) for a decision, 3
# when the count is above the range and the session had loss events that could
# explain it: the count is then undecided, never a PASS, and
# bc_stream_checked repeats the session. The overwrite warning is itself
# derived from the interrupt count (the driver warns when a buffer saw
# MAX_IRQ_CNT interrupts before its switch), so 3 also needs the streamed bytes
# to hold at least as many full buffers as warnings (BC_STREAM_BYTES >=
# BC_OW_COUNT * BC_DIV * BC_THR, a total, not a per-buffer proof) and at most
# one lost buffer, BC_DIV interrupts, per loss event (warning or full last
# buffer). An interrupt storm or a wrong threshold beyond that returns 1.
bc_count_check() {
    bcc_exp=$((BC_BYTES / BC_THR))
    bcc_tol=$((bcc_exp * BC_TOL_PCT / 100))
    [ "$bcc_tol" -ge "$BC_TOL_ABS" ] || bcc_tol=$BC_TOL_ABS
    bcc_lo=$((bcc_exp - bcc_tol))
    [ "$bcc_lo" -ge 0 ] || bcc_lo=0
    bcc_hi=$((bcc_exp + bcc_tol))
    log_info "[$1] interrupts=$BC_IRQ expected=$bcc_exp (= $BC_BYTES bytes / $BC_THR bytes per interrupt) accepted=[$bcc_lo,$bcc_hi] tolerance=max(${BC_TOL_PCT}%,$BC_TOL_ABS)"
    if [ "$BC_BYTES" -lt $((BC_THR * 2)) ]; then
        return 2
    fi
    if [ "$BC_IRQ" -ge "$bcc_lo" ] && [ "$BC_IRQ" -le "$bcc_hi" ]; then
        return 0
    fi
    bcc_events=$((BC_OW_COUNT + BC_TAIL_WRAP))
    if [ "$bcc_events" -gt 0 ] && [ "$BC_IRQ" -gt "$bcc_hi" ]; then
        bcc_need=$((BC_OW_COUNT * BC_DIV * BC_THR))
        bcc_allow=$((bcc_hi + bcc_events * BC_DIV))
        log_info "[$1] loss events: $BC_OW_COUNT overwrite warning(s) and last buffer full=$BC_TAIL_WRAP; the warned buffers need >= $bcc_need streamed bytes (streamed $BC_STREAM_BYTES), the events allow up to $bcc_allow interrupts (one lost buffer of $BC_DIV interrupts each)"
        if [ "$BC_STREAM_BYTES" -ge "$bcc_need" ] && [ "$BC_IRQ" -le "$bcc_allow" ]; then
            return 3
        fi
        log_info "[$1] the loss events do not account for the extra interrupts"
    fi
    return 1
}

# bc_stream_checked <label> <buffer-size> <duration-s> [irq_enabled=1]
# bc_stream_run followed by bc_count_check, with the check's code in BC_CC.
# When the count is undecided because of loss events (BC_CC=3), the session is
# repeated up to BC_LOSS_RETRIES times (labels <label>-retryN), so the count is
# judged on a session without loss; BC_CC stays 3 when every session lost
# trace. BC_RUN_LABELS lists the label of every session run, so checks made
# during a session (BC_HOOK) can be judged on each of them, under
# $BC_OUT/<label>. Returns bc_stream_run's code, BC_CC is meaningful only
# after 0.
bc_stream_checked() {
    bsc_n=0
    bsc_label=$1
    BC_RUN_LABELS=""
    while :; do
        BC_RUN_LABELS="${BC_RUN_LABELS:+$BC_RUN_LABELS }$bsc_label"
        bc_stream_run "$bsc_label" "$2" "$3" "${4:-1}"
        bsc_rc=$?
        BC_CC=0
        [ "$bsc_rc" -eq 0 ] || return "$bsc_rc"
        bc_count_check "$bsc_label"
        BC_CC=$?
        [ "$BC_CC" -eq 3 ] && [ "$bsc_n" -lt "$BC_LOSS_RETRIES" ] || return 0
        bsc_n=$((bsc_n + 1))
        log_info "[$bsc_label] the interrupt count is undecided: the session lost trace ($BC_OW_COUNT overwrite warning(s), last buffer full=$BC_TAIL_WRAP); repeating the session ($bsc_n/$BC_LOSS_RETRIES)"
        bsc_label="$1-retry$bsc_n"
    done
}

# bc_loss_reason <label>: the FAIL reason when every session of
# bc_stream_checked lost trace, the same in every suite.
bc_loss_reason() {
    printf '%s: every one of %s sessions lost trace (the last: %s overwrite warning(s), last buffer full=%s; %s CTCU interrupts for %s bytes read at %s bytes per interrupt), so the interrupt count could not be judged on a session without loss: the byte-cntr reader fell behind the trace\n' \
        "$1" "$((BC_LOSS_RETRIES + 1))" "$BC_OW_COUNT" "$BC_TAIL_WRAP" "$BC_IRQ" "$BC_BYTES" "$BC_THR"
}

# bc_few_bytes_reason <label>: the FAIL reason when a session stayed below two
# blocks even with the extended window, the same in every suite.
bc_few_bytes_reason() {
    printf '%s: only %s bytes were traced in %s ms (window extended up to %sx the duration), fewer than two blocks of %s bytes, so the CTCU interrupt count could not be judged: the CPU trace source on CPU %s produced too little trace\n' \
        "$1" "$BC_BYTES" "${BC_MS:-0}" "$BC_EXTEND" "$BC_THR" "${BC_CPU:-?}"
}

# bc_kernel_check <label>: FAIL record when the kernel logged a CoreSight
# fault since the start of the test.
bc_kernel_check() {
    if kernel_log_since "$BC_KLOG_MARK" "$BC_OUT/kernel-during-test.log"; then
        bkc_rc=0
        coresight_kernel_faults "$BC_OUT/kernel-during-test.log" "$BC_OUT/kernel-faults.log" "$BC_OUT/kernel-known-issues.log" || bkc_rc=$?
        bkc_read=$(($(wc -l <"$BC_OUT/kernel-during-test.log" 2>/dev/null || echo 0)))
        bkc_benign=$(($(wc -l <"$BC_OUT/kernel-known-issues.log" 2>/dev/null || echo 0)))
        bkc_counted=$(($(wc -l <"$BC_OUT/kernel-faults.log" 2>/dev/null || echo 0)))
        log_info "[kernel-scan] $1: source=kernel log since the test start, lines read=$bkc_read, filter=CoreSight driver lines (coresight|tmc_|etm|ete_|stm_|tpdm|tpda|tnoc|ctcu|funnel|replicator) with error, fail, timeout or unable, benign rule=known issue $CORESIGHT_KNOWN_FAULT_ISSUE"
        [ "$bkc_benign" -eq 0 ] || log_file_with_label "kernel-benign ($CORESIGHT_KNOWN_FAULT_ISSUE)" "$BC_OUT/kernel-known-issues.log" 20
        [ "$bkc_counted" -eq 0 ] || log_file_with_label "kernel-counted (CoreSight fault rule)" "$BC_OUT/kernel-faults.log" 40
        log_info "[kernel-scan] $1: collected=$((bkc_benign + bkc_counted)) benign=$bkc_benign counted=$bkc_counted"
        if [ "$bkc_rc" -eq 0 ]; then  # 0: a counted fault line exists
            test_result_record FAIL "$1: the kernel logged a CoreSight fault or device error ($bkc_counted counted): $(head -n 1 "$BC_OUT/kernel-faults.log")"
            return 1
        fi
        grep -iE 'byte-cntr|byte_cntr|Data overwrite|Switch buffer failed' "$BC_OUT/kernel-during-test.log" >"$BC_OUT/kernel-byte-cntr.log" 2>/dev/null || true
        [ ! -s "$BC_OUT/kernel-byte-cntr.log" ] || log_file_with_label "kernel-byte-cntr" "$BC_OUT/kernel-byte-cntr.log" 20
    else
        log_warn "Kernel log is unavailable, CoreSight faults were not checked"
    fi
    return 0
}

# bc_parse_common <option> <value>: shared numeric option check.
bc_num() {
    case "$2" in
        ''|*[!0-9]*) test_result_finish FAIL "$1 must be a non-negative decimal integer, got '$2'" ;;
    esac
}

# bc_size <option> <value>: validate and normalise a byte size (decimal or 0x hex).
bc_size() {
    case "$2" in
        0x*|0X*)
            case "${2#0[xX]}" in
                ''|*[!0-9a-fA-F]*) test_result_finish FAIL "$1 must be a byte count, decimal or 0x hex, got '$2'" ;;
            esac
            ;;
        ''|*[!0-9]*) test_result_finish FAIL "$1 must be a byte count, decimal or 0x hex, got '$2'" ;;
    esac
    BC_SIZE_OUT=$(($2))
    [ $((BC_SIZE_OUT % 4096)) -eq 0 ] ||
        test_result_finish FAIL "$1 $2 is not a multiple of the 4096-byte page size"
}

# bc_common_setup: signal traps and cleanup registration, then discovery.
bc_common_setup() {
    # shellcheck disable=SC2034 # Consumed by shared finalization.
    TEST_RESULT_CLEANUP=bc_cleanup
    trap bc_cleanup 0
    trap 'test_result_finish FAIL "$TESTNAME interrupted, inspect ${BC_OUT:-$PWD/results}"' HUP INT TERM
    bc_require
}

# bc_window_run <label> <buffer-size> <irq_enabled> <duration-s>
# A traced window without a byte-cntr reader: trace on, workload for the
# duration, trace off, then one generic read of the stopped trace. Sets
# BC_RUN_DIR, BC_BYTES, BC_IRQ (interrupt delta), BC_THR, BC_MS (the traced
# duration). Return 1 when the
# trace could not be set up.
bc_window_run() {
    BC_RUN_DIR="$BC_OUT/$1"
    mkdir -p "$BC_RUN_DIR" || return 1
    BC_THR=$(bc_threshold "$2")
    bwr_irq0=$(bc_irq_total)
    log_info "[$1] size=$2 irq_enabled=$3 duration=${4}s, interrupts before=$bwr_irq0"
    if ! bc_trace_on "$2" "$3" "$BC_RUN_DIR"; then
        bc_trace_off || true
        return 1
    fi
    bwr_t0=$(get_monotonic_ms)
    bc_sleep "$4"
    BC_MS=$(($(get_monotonic_ms) - bwr_t0))
    bc_trace_off || log_warn "[$1] disabling the trace path was refused"
    log_info "[cmd] python3 $TOOLS/byte_cntr_client.py read $BC_DEV --duration 30 --out $BC_RUN_DIR/trace.bin"
    python3 "$TOOLS/byte_cntr_client.py" read "$BC_DEV" --duration 30 --out "$BC_RUN_DIR/trace.bin" >"$BC_RUN_DIR/read.result" 2>&1 || true
    BC_BYTES=$(bc_kv "$(cat "$BC_RUN_DIR/read.result")" bytes)
    BC_BYTES=${BC_BYTES:-0}
    BC_IRQ=$(($(bc_irq_total) - bwr_irq0))
    log_info "[$1] read: $(cat "$BC_RUN_DIR/read.result")"
    log_info "[$1] bytes=$BC_BYTES interrupts=$BC_IRQ threshold=$BC_THR"
    return 0
}

# bc_stats <file> <column>: print "median min max" of a numeric column.
bc_stats() {
    awk -v c="$2" 'NR > 1 { print $c }' "$1" | sort -n | awk '
        { v[NR] = $1 }
        END {
            if (NR == 0) { print "0 0 0"; exit }
            m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
            printf "%.2f %.2f %.2f\n", m, v[1], v[NR]
        }'
}
