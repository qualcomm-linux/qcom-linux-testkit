#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate concurrent clients of the Memory Dump V2 CPUSS dump table: SPR writers
# on separate and shared regions, system register writers, readers and CPU
# load, each client's result and the isolation of their state. Debug build.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_memdump.sh"

TESTNAME="Memory_Dump_CPUSS_Concurrency_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

REQUIRED=0
WORKERS=4
OPS=25
LOAD=1
TIMEOUT=120

usage() {
    cat <<USG
Usage: $0 [--required 0|1] [--workers N] [--ops N] [--load 0|1] [--timeout S] [--help]

Starts WORKERS clients together on the msm_mem_dump dump table interfaces and
checks every client's result and the isolation of their state:
  1. SPR writers on separate CPU regions (one region per worker);
  2. SPR writers on one shared region (mutex serialisation, no lost or
     duplicated entry, each writer's order kept);
  3. CPUSS system register writers on the shared register list;
  4. all of them with readers and CPU burner load (--load 1).
The SPR lists and the CPUSS register list must be at their defaults at start
and are left at their defaults.

  --workers N   concurrent writers per scenario, 2..16 (default 4)
  --ops N       writes per worker, at most 100 (default 25)
  --load 0|1    run CPU burners in the mixed scenario (default 1)
  --timeout S   bound for each scenario (default 120)
USG
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --required) [ "$#" -ge 2 ] || test_result_finish FAIL "--required needs a value"; REQUIRED=$2; shift 2 ;;
        --workers) [ "$#" -ge 2 ] || test_result_finish FAIL "--workers needs a value"; WORKERS=$2; shift 2 ;;
        --ops) [ "$#" -ge 2 ] || test_result_finish FAIL "--ops needs a value"; OPS=$2; shift 2 ;;
        --load) [ "$#" -ge 2 ] || test_result_finish FAIL "--load needs a value"; LOAD=$2; shift 2 ;;
        --timeout) [ "$#" -ge 2 ] || test_result_finish FAIL "--timeout needs a value"; TIMEOUT=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
case "$REQUIRED" in 0|1) ;; *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;; esac
case "$LOAD" in 0|1) ;; *) test_result_finish FAIL "--load must be 0 or 1, got '$LOAD'" ;; esac
for v in "$WORKERS" "$OPS" "$TIMEOUT"; do
    if ! is_unsigned_number "$v" || [ "$v" -lt 1 ]; then
        test_result_finish FAIL "--workers, --ops and --timeout must be positive integers, got '$v'"
    fi
done
if [ "$WORKERS" -lt 2 ] || [ "$WORKERS" -gt 16 ] || [ "$OPS" -gt 100 ]; then
    test_result_finish FAIL "--workers must be 2..16 and --ops at most 100 so every list fits one sysfs page, got workers=$WORKERS ops=$OPS"
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed cat wc cmp tr sort kill; then
    test_result_finish SKIP "Image-provided utilities for Memory Dump V2 validation are unavailable (awk grep sed cat wc cmp tr sort kill)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

memdump_prepare "$REQUIRED" any
LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
NPROC=$(online_cpu_count)
log_info "Selection: workers=$WORKERS ops=$OPS load=$LOAD timeout=${TIMEOUT}s online_cpus=$NPROC"
BG_PIDS=""
CHANGED_SPR=0
CHANGED_REG=0
CLEANUP_ERR=""

stop_bg() {
    for p in $BG_PIDS; do
        kill "$p" 2>/dev/null || true
    done
    for p in $BG_PIDS; do
        wait "$p" 2>/dev/null || true
    done
    BG_PIDS=""
}
cleanup() {
    cl_rc=0
    stop_bg
    if [ "$CHANGED_SPR" -eq 1 ]; then
        CHANGED_SPR=0
        if ! memdump_spr_reset "$OUT_DIR/cleanup-spr.err"; then
            CLEANUP_ERR="sprs_register_reset rejected 1: $(cat "$OUT_DIR/cleanup-spr.err" 2>/dev/null)"
            cl_rc=1
        fi
    fi
    if [ "$CHANGED_REG" -eq 1 ]; then
        CHANGED_REG=0
        if ! memdump_reg_reset "$OUT_DIR/cleanup-reg.err" || ! memdump_reg_is_default; then
            CLEANUP_ERR="register_reset did not restore the default register list"
            cl_rc=1
        fi
    fi
    if [ "$cl_rc" -eq 0 ]; then
        log_info "Cleanup: clients stopped, lists at defaults"
    else
        log_error "Cleanup failed: $CLEANUP_ERR"
    fi
    return "$cl_rc"
}
# shellcheck disable=SC2034 # Run by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME was interrupted"' HUP INT TERM

# wait_pids <label> <pid...>: wait with the scenario timeout.
wait_pids() {
    wp_label=$1
    shift
    wp_end=$(($(get_monotonic_seconds) + TIMEOUT))
    wp_bad=0
    for p in "$@"; do
        while kill -0 "$p" 2>/dev/null && [ "$(get_monotonic_seconds)" -lt "$wp_end" ]; do
            sleep 1
        done
        if kill -0 "$p" 2>/dev/null; then
            kill -9 "$p" 2>/dev/null || true
            log_error "$wp_label: client pid $p did not finish within ${TIMEOUT}s, killed"
            wp_bad=1
        fi
        wait "$p" 2>/dev/null
        wp_st=$?
        if [ "$wp_st" -ne 0 ]; then
            log_error "$wp_label: client pid $p exited with status $wp_st"
            wp_bad=1
        fi
    done
    return "$wp_bad"
}

# spr_writer <id> <cpu> <outfile> <gate>: add OPS SPRs id*1000+k; accepted
# values go to <outfile>, rejections to <outfile>.rej.
spr_writer() {
    sw_k=0
    : >"$3"
    while [ ! -e "$4" ]; do :; done
    while [ "$sw_k" -lt "$OPS" ]; do
        sw_v=$(($1 * 1000 + sw_k))
        if sysfs_attr_write "$MD_DEV/spr_config" "$sw_v $2" "$3.err"; then
            printf '%s\n' "$sw_v" >>"$3"
        else
            printf 'rejected %s: %s\n' "$sw_v" "$(cat "$3.err")" >>"$3.rej"
        fi
        sw_k=$((sw_k + 1))
    done
}
# reg_writer <id> <outfile> <gate>: add OPS system registers ("w" command) at
# unique offsets; accepted entries go to <outfile> in listing form.
reg_writer() {
    rw_k=0
    : >"$2"
    while [ ! -e "$3" ]; do :; done
    while [ "$rw_k" -lt "$OPS" ]; do
        rw_off=$((0x10000 + $1 * 0x400 + rw_k * 4))
        rw_val=$(($1 * 256 + rw_k + 1))
        if sysfs_attr_write "$MD_DEV/register_config" "$(printf '%x %x w 0' "$rw_off" "$rw_val")" "$2.err"; then
            printf 's 0x%x 0x%x w\n' "$rw_off" "$rw_val" >>"$2"
        else
            printf 'rejected %x: %s\n' "$rw_off" "$(cat "$2.err")" >>"$2.rej"
        fi
        rw_k=$((rw_k + 1))
    done
}
# reader <stop-file> <outfile>: validate every capture of the list attributes
# until the stop file exists; writes "reads malformed first-bad-line".
reader() {
    rd_n=0
    rd_bad=0
    rd_first=""
    while [ ! -e "$1" ]; do
        if [ "$MD_HAS_SPR" -eq 1 ]; then
            cat "$MD_DEV/spr_config" >"$2.cap" 2>/dev/null
            rd_l=$(memdump_spr_bad_lines "$2.cap" | head -n 1)
            [ -n "$rd_l" ] || [ -s "$2.cap" ] || rd_l="empty read"
            cat "$MD_DEV/sprs_format_version" >"$2.ver" 2>/dev/null
            [ -n "$rd_l" ] || rd_l=$(grep -Ev '^SPR data format version for cpu[0-9]+ is 1$' "$2.ver" | head -n 1)
            if [ -n "$rd_l" ]; then
                rd_bad=$((rd_bad + 1))
                [ -n "$rd_first" ] || rd_first=$rd_l
            fi
        fi
        if [ "$MD_HAS_REG" -eq 1 ]; then
            cat "$MD_DEV/register_config" >"$2.reg" 2>/dev/null
            if ! memdump_reg_entries "$2.reg" >/dev/null 2>"$2.regbad"; then
                rd_bad=$((rd_bad + 1))
                [ -n "$rd_first" ] || rd_first=$(head -n 1 "$2.regbad")
            fi
            if ! cat "$MD_DEV/core_reg_num" "$MD_DEV/format_version" >/dev/null 2>&1; then
                rd_bad=$((rd_bad + 1))
                [ -n "$rd_first" ] || rd_first="core_reg_num or format_version unreadable"
            fi
        fi
        rd_n=$((rd_n + 1))
    done
    printf '%s %s %s\n' "$rd_n" "$rd_bad" "$rd_first" >"$2"
}
start_burners() {
    [ "$LOAD" -eq 1 ] || return 0
    sb_i=0
    while [ "$sb_i" -lt "$NPROC" ]; do
        ( while :; do :; done ) &
        BG_PIDS="$BG_PIDS $!"
        sb_i=$((sb_i + 1))
    done
    log_info "Background load: $NPROC CPU burners"
}

# Preconditions.
CPUS=""
NCPU=0
if [ "$MD_HAS_SPR" -eq 1 ]; then
    memdump_spr_cpu_list "$OUT_DIR/spr-cpus.txt" || test_result_finish FAIL "sprs_format_version lists no CPU with an SPR dump region"
    memdump_spr_entries "$OUT_DIR/entries-initial.txt" || test_result_finish FAIL "spr_config is not readable"
    if [ -s "$OUT_DIR/entries-initial.txt" ]; then
        memdump_finish_skip_keep_fail "SPR dump collection is already configured, the concurrency checks were skipped and the lists left unchanged"
    fi
    CPUS=$(awk '{ printf "%s%s", sep, $1; sep = " " }' "$OUT_DIR/spr-cpus.txt")
    NCPU=$(wc -l <"$OUT_DIR/spr-cpus.txt" | tr -d ' ')
    log_info "SPR regions: $NCPU CPUs ($CPUS)"
    CHANGED_SPR=1
fi
REG_OK=0
if [ "$MD_HAS_REG" -eq 1 ]; then
    if memdump_reg_prepare_default; then
        REG_OK=1
        CHANGED_REG=1
    else
        test_result_record SKIP "The CPUSS register dump is already configured, the register concurrency scenarios were skipped and the list left unchanged"
    fi
fi

if [ "$MD_HAS_SPR" -eq 0 ] && [ "$REG_OK" -eq 0 ]; then
    memdump_finish_skip_keep_fail "No dump table interface is free to exercise concurrently"
fi

# check_spr <name> <id:cpu ...>: every writer's accepted SPRs must be listed
# for its CPU in order, and nothing else.
check_spr() {
    cs_name=$1
    shift
    cs_bad=0
    if ! memdump_spr_entries "$OUT_DIR/$cs_name-entries.txt"; then
        test_result_record FAIL "$cs_name: spr_config is unreadable"
        return 1
    fi
    if [ "$(wc -c <"$OUT_DIR/$cs_name-entries.txt.raw" | tr -d ' ')" -ge 4000 ]; then
        test_result_record SKIP "$cs_name: spr_config output reached its page size, entries cannot be compared"
        return 1
    fi
    log_info "$cs_name: writer cpu accepted rejected"
    for w in "$@"; do
        id=${w%%:*}
        cpu=${w#*:}
        acc=$(wc -l <"$OUT_DIR/$cs_name-w$id.txt" | tr -d ' ')
        rej=0
        [ ! -s "$OUT_DIR/$cs_name-w$id.txt.rej" ] || rej=$(wc -l <"$OUT_DIR/$cs_name-w$id.txt.rej" | tr -d ' ')
        log_info "$cs_name:   $id $cpu $acc $rej"
        if [ "$rej" -ne 0 ]; then
            log_file_with_label "$cs_name worker $id rejections" "$OUT_DIR/$cs_name-w$id.txt.rej" 5
            test_result_record FAIL "$cs_name: worker $id had $rej rejected writes, first: $(head -n 1 "$OUT_DIR/$cs_name-w$id.txt.rej")"
            cs_bad=1
        fi
        awk -v c="$cpu" -v lo="$((id * 1000))" '$1 == c && $2 >= lo && $2 < lo + 1000 { print $2 }' "$OUT_DIR/$cs_name-entries.txt" >"$OUT_DIR/$cs_name-w$id.listed"
        if ! cmp -s "$OUT_DIR/$cs_name-w$id.txt" "$OUT_DIR/$cs_name-w$id.listed"; then
            test_result_record FAIL "$cs_name: worker $id's $acc accepted SPRs are not listed for CPU$cpu in order, see $cs_name-w$id.txt and $cs_name-w$id.listed"
            cs_bad=1
        fi
    done
    cs_total=0
    for w in "$@"; do
        cs_total=$((cs_total + $(wc -l <"$OUT_DIR/$cs_name-w${w%%:*}.txt" | tr -d ' ')))
    done
    cs_listed=$(wc -l <"$OUT_DIR/$cs_name-entries.txt" | tr -d ' ')
    if [ "$cs_total" -ne "$cs_listed" ]; then
        test_result_record FAIL "$cs_name: $cs_total SPRs were accepted but spr_config lists $cs_listed (lost or foreign entries)"
        cs_bad=1
    fi
    if [ "$cs_bad" -eq 0 ]; then
        test_result_record PASS "$cs_name: $# concurrent writers, $cs_total SPRs accepted and each listed in its own region in order"
    fi
    return 0
}

# check_reg <name>: WORKERS writers, files <name>-w<id>.txt.
check_reg() {
    cr_name=$1
    cr_bad=0
    cat "$MD_DEV/register_config" >"$OUT_DIR/$cr_name-reg.txt" 2>/dev/null
    if ! memdump_reg_entries "$OUT_DIR/$cr_name-reg.txt" >"$OUT_DIR/$cr_name-listed.txt" 2>"$OUT_DIR/$cr_name-reg.bad"; then
        test_result_record FAIL "$cr_name: register_config has an unexpected line: $(head -n 1 "$OUT_DIR/$cr_name-reg.bad")"
        return 1
    fi
    if [ "$(wc -c <"$OUT_DIR/$cr_name-reg.txt" | tr -d ' ')" -ge 4000 ]; then
        test_result_record SKIP "$cr_name: register_config output reached its page size, entries cannot be compared"
        return 1
    fi
    log_info "$cr_name: writer accepted rejected"
    cr_total=0
    id=1
    while [ "$id" -le "$WORKERS" ]; do
        acc=$(wc -l <"$OUT_DIR/$cr_name-w$id.txt" | tr -d ' ')
        cr_total=$((cr_total + acc))
        rej=0
        [ ! -s "$OUT_DIR/$cr_name-w$id.txt.rej" ] || rej=$(wc -l <"$OUT_DIR/$cr_name-w$id.txt.rej" | tr -d ' ')
        log_info "$cr_name:   $id $acc $rej"
        if [ "$rej" -ne 0 ]; then
            test_result_record FAIL "$cr_name: worker $id had $rej rejected writes, first: $(head -n 1 "$OUT_DIR/$cr_name-w$id.txt.rej")"
            cr_bad=1
        fi
        lo=$((0x10000 + id * 0x400))
        awk -v lo="$lo" '
            function hex(h, i, v) {
                h = tolower(h); sub(/^0x/, "", h); v = 0
                for (i = 1; i <= length(h); i++) v = v * 16 + index("0123456789abcdef", substr(h, i, 1)) - 1
                return v
            }
            { o = hex($2) } o >= lo && o < lo + 1024 { print }' "$OUT_DIR/$cr_name-listed.txt" >"$OUT_DIR/$cr_name-w$id.listed"
        if ! cmp -s "$OUT_DIR/$cr_name-w$id.txt" "$OUT_DIR/$cr_name-w$id.listed"; then
            test_result_record FAIL "$cr_name: worker $id's $acc accepted registers are not listed in order, see $cr_name-w$id.txt and $cr_name-w$id.listed"
            cr_bad=1
        fi
        id=$((id + 1))
    done
    cr_listed=$(wc -l <"$OUT_DIR/$cr_name-listed.txt" | tr -d ' ')
    if [ "$cr_total" -ne "$cr_listed" ]; then
        test_result_record FAIL "$cr_name: $cr_total registers were accepted but register_config lists $cr_listed"
        cr_bad=1
    fi
    if [ "$cr_bad" -eq 0 ]; then
        test_result_record PASS "$cr_name: $WORKERS concurrent writers, $cr_total system registers accepted and each listed once in order"
    fi
    return 0
}

# spawn_spr <name> <id:cpu ...>: start the writers behind a gate, sets
# SPAWN_PIDS and removes stale files.
spawn_spr() {
    sp_name=$1
    shift
    for w in "$@"; do
        rm -f "${OUT_DIR:?}/$sp_name-w${w%%:*}.txt.rej"
        spr_writer "${w%%:*}" "${w#*:}" "$OUT_DIR/$sp_name-w${w%%:*}.txt" "$OUT_DIR/$sp_name-gate" &
        SPAWN_PIDS="$SPAWN_PIDS $!"
    done
}
spawn_reg() {
    sr_name=$1
    sr_i=1
    while [ "$sr_i" -le "$WORKERS" ]; do
        rm -f "${OUT_DIR:?}/$sr_name-w$sr_i.txt.rej"
        reg_writer "$sr_i" "$OUT_DIR/$sr_name-w$sr_i.txt" "$OUT_DIR/$sr_name-gate" &
        SPAWN_PIDS="$SPAWN_PIDS $!"
        sr_i=$((sr_i + 1))
    done
}

# spr_specs <separate|shared>: print "id:cpu" per writer.
spr_specs() {
    ss_i=1
    if [ "$1" = shared ]; then
        while [ "$ss_i" -le "$WORKERS" ]; do
            printf '%s:%s\n' "$ss_i" "${CPUS%% *}"
            ss_i=$((ss_i + 1))
        done
        return 0
    fi
    for c in $CPUS; do
        [ "$ss_i" -le "$WORKERS" ] || break
        printf '%s:%s\n' "$ss_i" "$c"
        ss_i=$((ss_i + 1))
    done
}

run_spr_scenario() {
    rs_name=$1
    # shellcheck disable=SC2046 # one word per writer
    set -- $(spr_specs "$2")
    memdump_spr_reset "$OUT_DIR/$rs_name-reset.err" || test_result_finish FAIL "sprs_register_reset rejected 1: $(cat "$OUT_DIR/$rs_name-reset.err")"
    rm -f "${OUT_DIR:?}/$rs_name-gate"
    SPAWN_PIDS=""
    log_info "$rs_name: starting $# writers (id:cpu) $*"
    spawn_spr "$rs_name" "$@"
    : >"$OUT_DIR/$rs_name-gate"
    # shellcheck disable=SC2086 # pid list
    if wait_pids "$rs_name" $SPAWN_PIDS; then
        check_spr "$rs_name" "$@"
    else
        test_result_record FAIL "$rs_name: a writer did not finish or failed"
    fi
}

if [ "$MD_HAS_SPR" -eq 1 ]; then
    if [ "$NCPU" -lt 2 ]; then
        test_result_record SKIP "separate-regions: only $NCPU SPR region, one writer per region needs at least 2"
    else
        run_spr_scenario separate-regions separate
    fi
    run_spr_scenario shared-region shared
fi

if [ "$REG_OK" -eq 1 ]; then
    memdump_reg_reset "$OUT_DIR/register-writers-reset.err" || test_result_finish FAIL "register_reset rejected 1: $(cat "$OUT_DIR/register-writers-reset.err")"
    rm -f "${OUT_DIR:?}/register-writers-gate"
    SPAWN_PIDS=""
    spawn_reg register-writers
    : >"$OUT_DIR/register-writers-gate"
    # shellcheck disable=SC2086 # pid list
    if wait_pids register-writers $SPAWN_PIDS; then
        check_reg register-writers
    else
        test_result_record FAIL "register-writers: a writer did not finish or failed"
    fi
fi

# Mixed: SPR and register writers, readers and CPU burners at the same time.
mixed="mixed-load"
rm -f "${OUT_DIR:?}/$mixed-stop" "${OUT_DIR:?}/$mixed-gate" "${OUT_DIR:?}/$mixed-regs-gate"
[ "$MD_HAS_SPR" -eq 1 ] && memdump_spr_reset "$OUT_DIR/$mixed-reset.err"
[ "$REG_OK" -eq 1 ] && memdump_reg_reset "$OUT_DIR/$mixed-rreset.err"
start_burners
SPAWN_PIDS=""
RD_PIDS=""
for r in 1 2; do
    reader "$OUT_DIR/$mixed-stop" "$OUT_DIR/$mixed-reader$r.txt" &
    RD_PIDS="$RD_PIDS $!"
done
SPEC=""
if [ "$MD_HAS_SPR" -eq 1 ]; then
    # shellcheck disable=SC2046 # one word per writer
    SPEC=$(spr_specs shared | tr '\n' ' ')
    # shellcheck disable=SC2086 # writer list
    spawn_spr "$mixed" $SPEC
fi
if [ "$REG_OK" -eq 1 ]; then
    spawn_reg "$mixed-regs"
fi
: >"$OUT_DIR/$mixed-gate"
: >"$OUT_DIR/$mixed-regs-gate"
# shellcheck disable=SC2086 # pid list
wait_pids "$mixed writers" $SPAWN_PIDS
wrc=$?
: >"$OUT_DIR/$mixed-stop"
# shellcheck disable=SC2086 # pid list
wait_pids "$mixed readers" $RD_PIDS
rrc=$?
stop_bg
if [ "$wrc" -ne 0 ] || [ "$rrc" -ne 0 ]; then
    test_result_record FAIL "$mixed: a client did not finish or failed (writers rc=$wrc, readers rc=$rrc)"
else
    total_reads=0
    total_bad=0
    first_bad=""
    for r in 1 2; do
        read -r nr nb first <"$OUT_DIR/$mixed-reader$r.txt" || true
        log_info "$mixed: reader $r reads=${nr:-0} malformed=${nb:-0} ${first:-}"
        total_reads=$((total_reads + ${nr:-0}))
        total_bad=$((total_bad + ${nb:-0}))
        [ "${nb:-0}" -eq 0 ] || first_bad=${first:-}
    done
    if [ "$total_bad" -ne 0 ]; then
        test_result_record FAIL "$mixed: $total_bad of $total_reads concurrent reads returned malformed output, first: ${first_bad:-unknown}"
    elif [ "$total_reads" -eq 0 ]; then
        test_result_record FAIL "$mixed: the readers completed no read"
    else
        test_result_record PASS "$mixed: $total_reads reads during concurrent writes and CPU load were all well formed"
    fi
    # shellcheck disable=SC2086 # writer list
    [ "$MD_HAS_SPR" -eq 0 ] || check_spr "$mixed" $SPEC
    [ "$REG_OK" -eq 0 ] || check_reg "$mixed-regs"
fi

cleanup || test_result_record FAIL "The lists are not at their defaults after the test: $CLEANUP_ERR"

rc=0
memdump_kernel_faults "$LOG_MARK" run || rc=$?
case "$rc" in
    0) log_info "The kernel logged no memory dump fault during the test" ;;
    1) test_result_record FAIL "Concurrent dump table access faulted the kernel: $(head -n 1 "$OUT_DIR/kernel-faults-run.log")" ;;
    *) log_warn "Kernel log is unavailable, faults during the test were not checked" ;;
esac
test_result_finish
