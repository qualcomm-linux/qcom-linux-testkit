#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Parallel FastRPC clients: same PD, signed and unsigned PD of one domain,
# several domains, and CPU background load, with per-client verdicts, overlap
# proof, kernel log and DSP state checks (Config 2/overlay build).

INVOCATION_CWD="$PWD"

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

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_diag.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc_pdsession.sh"

SUITE_NAME="FastRPC_PD_Session_Control_Concurrency"
TESTNAME="$SUITE_NAME"
RES_FILE="$SCRIPT_DIR/${SUITE_NAME}.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$SUITE_NAME interrupted"' HUP INT TERM

fps_defaults

CLIENTS="${CLIENTS:-auto}"
ROUNDS="${ROUNDS:-2}"
GROUP="${GROUP:-remote_session_control}"
BG_LOAD="${BG_LOAD:-1}"
MAX_CLIENTS=16
# Generic bound of the automatic client count, not a DUT value: the count
# used is the number of concurrent sessions each DSP accepts (probed below),
# at most this many.
AUTO_CLIENTS=4

# usage
# Print the options. Returns 0.
usage() {
    cat <<USAGE
Usage: $0 [OPTIONS]

Runs FastRPC clients truly in parallel: N clients of one domain and PD,
signed and unsigned clients of one domain together, one client per domain,
and N clients under CPU background load. Each client runs the payload group
GROUP when the payload is provisioned and advertises it, else the image
fastrpc_test. A probe first measures how many concurrent sessions each
domain and PD accepts; the scenarios run at that capacity. Every client must
succeed, the clients must overlap in time, and descriptors, processes,
kernel log and DSP state must be clean after each round.

Suite options:
  --clients N|auto  parallel clients per scenario [CLIENTS], default $CLIENTS:
                    the probed session capacity, at most $AUTO_CLIENTS (N: 2 to $MAX_CLIENTS)
  --rounds N        rounds per scenario [ROUNDS], default $ROUNDS
  --group NAME      payload group of every client [GROUP], default $GROUP
  --bg-load 0|1     run the CPU background-load scenario [BG_LOAD], default $BG_LOAD
  --help            this text

USAGE
    fps_common_usage
}

# parse_args ARG...
# Parse the command line into the option globals.
# Returns 0 for valid input, 1 for invalid input, and exits after --help.
parse_args() {
    while [ "$#" -gt 0 ]; do
        fps_common_opt "$@"
        case $? in
            0)
                shift "$FPS_SHIFT"
                continue
                ;;
            2)
                return 1
                ;;
        esac
        case "$1" in
            --clients|--rounds|--group|--bg-load)
                if [ "$#" -lt 2 ]; then
                    log_error "Missing value for $1"
                    return 1
                fi
                case "$1" in
                    --clients) CLIENTS="$2" ;;
                    --rounds) ROUNDS="$2" ;;
                    --group) GROUP="$2" ;;
                    --bg-load) BG_LOAD="$2" ;;
                esac
                shift 2
                ;;
            --help|-h)
                usage
                exit 0
                ;;
            *)
                log_error "Unknown argument: $1"
                usage
                return 1
                ;;
        esac
    done
}

if ! parse_args "$@"; then
    test_result_finish FAIL "$SUITE_NAME FAIL - invalid command line, see the usage above"
fi
if ! fps_validate_common; then
    test_result_finish FAIL "$SUITE_NAME FAIL - $FPS_REASON"
fi
if [ "$CLIENTS" != "auto" ] &&
   { ! fps_posint "$CLIENTS" || [ "$CLIENTS" -lt 2 ] || [ "$CLIENTS" -gt "$MAX_CLIENTS" ]; }; then
    test_result_finish FAIL "$SUITE_NAME FAIL - invalid --clients: $CLIENTS, use auto or 2 to $MAX_CLIENTS"
fi
if ! fps_posint "$ROUNDS"; then
    test_result_finish FAIL "$SUITE_NAME FAIL - invalid --rounds: $ROUNDS"
fi
case "$BG_LOAD" in
    0|1)
        ;;
    *)
        test_result_finish FAIL "$SUITE_NAME FAIL - invalid --bg-load: $BG_LOAD"
        ;;
esac
case "$GROUP" in
    ""|*[!A-Za-z0-9_]*)
        test_result_finish FAIL "$SUITE_NAME FAIL - invalid --group: $GROUP"
        ;;
esac

cd "$SCRIPT_DIR" || test_result_finish FAIL "$SUITE_NAME cannot enter $SCRIPT_DIR"
if [ "$(id -u 2>/dev/null || echo 1)" -ne 0 ]; then
    test_result_finish SKIP "$SUITE_NAME SKIP - not root: FastRPC device nodes and remoteproc state are not usable"
fi
if ! fps_prepare "$SUITE_NAME"; then
    test_result_finish FAIL "$SUITE_NAME FAIL - cannot create diagnostics under CWD=$INVOCATION_CWD"
fi

# Seed the wall clock and wait, bounded, for time synchronization before the
# first step; durations stay on the monotonic clock.
fps_clock_seed "$OUT_DIR"

CLIENT_PIDS=""
CPU_LOAD_PIDS=""

# cleanup_conc
# Stop the clients and the load processes this run started.
cleanup_conc() {
    for cc_pid in $CLIENT_PIDS; do
        kill "$cc_pid" 2>/dev/null || true
    done
    cpu_load_stop 2>/dev/null || true
    CLIENT_PIDS=""
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup_conc

if ! fps_payload_resolve "$OUT_DIR"; then
    log_info "Payload not usable ($FPS_REASON): the clients run the image fastrpc_test"
fi
if [ "$FPS_PAYLOAD_OK" -eq 1 ] && ! fps_group_supported "$GROUP"; then
    log_info "Group $GROUP not usable ($FPS_REASON): the clients run the image fastrpc_test"
fi

fps_discover_targets 1 "$OUT_DIR"
case $? in
    0)
        ;;
    1)
        test_result_finish SKIP "$SUITE_NAME SKIP - $FPS_REASON"
        ;;
    *)
        test_result_finish FAIL "$SUITE_NAME FAIL - $FPS_REASON"
        ;;
esac

ncpu="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)"
case "$ncpu" in
    ''|*[!0-9]*|0) ncpu=1 ;;
esac
if [ "$CLIENTS" = "auto" ]; then
    requested="$AUTO_CLIENTS"
    clients_src="auto"
else
    requested="$CLIENTS"
    clients_src="cli"
fi
if [ "$requested" -gt $((ncpu * 4)) ] && [ "$requested" -gt 2 ]; then
    requested=$((ncpu * 4))
    [ "$requested" -ge 2 ] || requested=2
fi
log_info "Selection: clients=$requested (CLIENTS=$CLIENTS source=$clients_src, online CPUs $ncpu, bounded by the probed session capacity) rounds=$ROUNDS group=$GROUP bg_load=$BG_LOAD targets=[$FPS_TARGETS]"

# start_clients DIR TARGET...
# Start one client per TARGET ("domain:pd") behind a common gate and wait for
# every one. Client i leaves cI.start, cI.end, cI.kind, cI.rc and cI.log in
# DIR. Sets START_DOMS to the distinct domains.
start_clients() {
    sc_dir="$1"
    shift
    mkdir -p "$sc_dir"
    rm -f "$sc_dir/gate"
    CLIENT_PIDS=""
    START_DOMS=""
    sc_i=0
    for sc_tgt in "$@"; do
        sc_i=$((sc_i + 1))
        sc_d="${sc_tgt%%:*}"
        sc_p="${sc_tgt#*:}"
        case " $START_DOMS " in
            *" $sc_d "*) ;;
            *) START_DOMS="$START_DOMS $sc_d" ;;
        esac
        sc_cmd="$(fps_workload_cmd "$sc_d" "$sc_p" "$GROUP")"
        log_info "[FPS-LAUNCH] $(basename "$sc_dir") c$sc_i $(domain_to_name "$sc_d") $(fps_pd_name "$sc_p"): $sc_cmd (timeout ${TIMEOUT}s)"
        (
            gate_t0="$(get_monotonic_ms)"
            while [ ! -e "$sc_dir/gate" ]; do
                monotonic_ms_now
                [ $((MONOTONIC_MS - gate_t0)) -lt 15000 ] || exit 0
            done
            monotonic_ms_now
            printf '%s\n' "$MONOTONIC_MS" >"$sc_dir/c$sc_i.start"
            fps_run_workload "$sc_dir/c$sc_i.log" "$TIMEOUT" "$sc_d" "$sc_p" "$GROUP"
            monotonic_ms_now
            printf '%s\n' "$MONOTONIC_MS" >"$sc_dir/c$sc_i.end"
            printf '%s\n' "$FPS_WL_KIND" >"$sc_dir/c$sc_i.kind"
            printf '%s\n' "$FPS_RC" >"$sc_dir/c$sc_i.rc"
        ) &
        CLIENT_PIDS="$CLIENT_PIDS $!"
    done
    : >"$sc_dir/gate"
    for sc_pid in $CLIENT_PIDS; do
        wait "$sc_pid" 2>/dev/null || true
    done
    CLIENT_PIDS=""
}

# run_round SCENARIO ROUND TARGET...
# Start one client per TARGET ("domain:pd") behind a common gate, wait for
# every one, judge each client, the overlap, the kernel log and the DSPs.
run_round() {
    rr_scn="$1"
    rr_round="$2"
    shift 2
    rr_dir="$OUT_DIR/${rr_scn}_r${rr_round}"
    fps_window_begin
    start_clients "$rr_dir" "$@"
    rr_doms="$START_DOMS"
    rr_n="$#"
    rr_bad=0
    rr_skip=0
    rr_min_end=""
    rr_max_start=""
    rr_i=0
    rr_shown=""
    for rr_tgt in "$@"; do
        rr_i=$((rr_i + 1))
        rr_d="${rr_tgt%%:*}"
        rr_p="${rr_tgt#*:}"
        rr_tag="${rr_scn}_r${rr_round}_c${rr_i}_$(domain_to_name "$rr_d")_$(fps_pd_name "$rr_p")"
        if [ ! -s "$rr_dir/c$rr_i.rc" ]; then
            test_result_record FAIL "$rr_tag: the client never started or did not finish (no exit status recorded)"
            rr_bad=1
            continue
        fi
        read -r rr_rc <"$rr_dir/c$rr_i.rc"
        read -r rr_kind <"$rr_dir/c$rr_i.kind"
        read -r rr_st <"$rr_dir/c$rr_i.start"
        read -r rr_en <"$rr_dir/c$rr_i.end"
        fps_verdict "$rr_rc" "$rr_dir/c$rr_i.log" "$TIMEOUT" "$rr_d"
        log_info "[FPS-CLIENT] $rr_tag workload=$rr_kind start_ms=$rr_st end_ms=$rr_en rc=$rr_rc verdict=$FPS_VERDICT $FPS_VERDICT_REASON"
        fps_note_result "$rr_tgt" "$FPS_VERDICT"
        if [ "$FPS_VERDICT" != "PASS" ]; then
            fps_show_log "$rr_tag" "$rr_dir/c$rr_i.log" 40 "$FPS_VERDICT"
            rr_shown="$rr_shown $rr_i"
            test_result_record "$FPS_VERDICT" "$rr_tag: $FPS_VERDICT_REASON"
            if [ "$FPS_VERDICT" = "FAIL" ]; then
                rr_bad=1
            else
                rr_skip=$((rr_skip + 1))
            fi
        fi
        if [ -z "$rr_max_start" ] || [ "$rr_st" -gt "$rr_max_start" ]; then
            rr_max_start="$rr_st"
        fi
        if [ -z "$rr_min_end" ] || [ "$rr_en" -lt "$rr_min_end" ]; then
            rr_min_end="$rr_en"
        fi
    done

    for rr_d in $rr_doms; do
        if ! fps_window_check "$rr_d" "$rr_dir/kernel_$(domain_to_name "$rr_d")" "$rr_scn round $rr_round"; then
            test_result_record FAIL "$rr_scn round $rr_round: $FPS_WIN_REASON"
            rr_bad=1
            # Host library lines of the clients, once per round; clients
            # that did not pass already showed theirs.
            rr_i=1
            while [ "$rr_i" -le "$rr_n" ]; do
                case " $rr_shown " in
                    *" $rr_i "*) ;;
                    *)
                        fps_show_host_log "${rr_scn}_r${rr_round}_c${rr_i}" "$rr_dir/c$rr_i.log"
                        rr_shown="$rr_shown $rr_i"
                        ;;
                esac
                rr_i=$((rr_i + 1))
            done
        fi
    done

    if [ -n "$rr_max_start" ] && [ "$rr_max_start" -ge "$rr_min_end" ]; then
        test_result_record FAIL "$rr_scn round $rr_round: the $rr_n clients released together did not overlap (last start ${rr_max_start}ms, first end ${rr_min_end}ms), concurrent sessions were not exercised"
    elif [ "$rr_bad" -eq 0 ] && [ "$rr_skip" -gt 0 ]; then
        test_result_record SKIP "$rr_scn round $rr_round: $rr_skip of $rr_n clients reported every test not applicable, the round proves no concurrent session"
    elif [ "$rr_bad" -eq 0 ]; then
        test_result_record PASS "$rr_scn round $rr_round: $rr_n clients overlapped for $((rr_min_end - rr_max_start)) ms and all passed"
    fi
}

# repeat_target TARGET COUNT
# Print TARGET ("domain:pd") COUNT times.
repeat_target() {
    rt_out=""
    rt_i=0
    while [ "$rt_i" -lt "$2" ]; do
        rt_out="$rt_out $1"
        rt_i=$((rt_i + 1))
    done
    printf '%s' "${rt_out# }"
}

fps_fd_check baseline baseline
base_procs="$(fps_client_procs)"
log_info "Baseline: client_fds=$FPS_FD_CLIENT other_fds=$FPS_FD_OTHER client_procs=$base_procs"

# Session capacity probe: release $requested clients of each target together
# once. A client the DSP refuses as a whole (no test passed, "Unable to
# create FastRPC session") marks the capacity of that target; the DSP limit
# is the number that was accepted. Any other failure is a FAIL of the probe.
CAPS=""
best_target=""
best_cap=0
for tgt in $FPS_TARGETS; do
    ptag="probe_$(domain_to_name "${tgt%%:*}")_$(fps_pd_name "${tgt#*:}")"
    fps_window_begin
    # shellcheck disable=SC2046 # The target list is space separated.
    start_clients "$OUT_DIR/$ptag" $(repeat_target "$tgt" "$requested")
    p_ok=0
    p_ref=0
    p_bad=0
    pi=1
    while [ "$pi" -le "$requested" ]; do
        p_rc=""
        [ -s "$OUT_DIR/$ptag/c$pi.rc" ] && read -r p_rc <"$OUT_DIR/$ptag/c$pi.rc"
        if [ -z "$p_rc" ]; then
            test_result_record FAIL "${ptag}_c$pi: the client never started or did not finish (no exit status recorded)"
            p_bad=$((p_bad + 1))
        else
            fps_verdict "$p_rc" "$OUT_DIR/$ptag/c$pi.log" "$TIMEOUT" "${tgt%%:*}"
            if [ "$FPS_VERDICT" = "PASS" ]; then
                p_ok=$((p_ok + 1))
            elif fps_session_refused "$p_rc" "$OUT_DIR/$ptag/c$pi.log"; then
                p_ref=$((p_ref + 1))
                log_info "[FPS-CAPACITY] ${ptag}_c$pi refused by the DSP: $FPS_VERDICT_REASON"
                log_file_with_label_escaped "${ptag}_c$pi" "$OUT_DIR/$ptag/c$pi.log" 12
            else
                p_bad=$((p_bad + 1))
                fps_show_log "${ptag}_c$pi" "$OUT_DIR/$ptag/c$pi.log" 40 "$FPS_VERDICT"
                test_result_record "$FPS_VERDICT" "${ptag}_c$pi: $FPS_VERDICT_REASON"
            fi
        fi
        pi=$((pi + 1))
    done
    if ! fps_window_check "${tgt%%:*}" "$OUT_DIR/$ptag/kernel" "$ptag"; then
        test_result_record FAIL "$ptag: $FPS_WIN_REASON"
    fi
    if [ "$p_ref" -eq 0 ]; then
        p_cap="$requested"
    else
        p_cap="$p_ok"
    fi
    if [ "$p_ref" -gt 0 ] && [ "$p_ok" -eq 0 ] && [ "$p_bad" -eq 0 ]; then
        test_result_record FAIL "$ptag: the DSP refused every one of the $requested clients, not even one session was created"
    fi
    CAPS="$CAPS $tgt=$p_cap"
    log_info "[FPS-CAPACITY] target=$tgt ($(domain_to_name "${tgt%%:*}") $(fps_pd_name "${tgt#*:}")) released=$requested accepted=$p_ok refused=$p_ref failed=$p_bad capacity=$p_cap source=probe"
    if [ "$p_cap" -gt "$best_cap" ]; then
        best_cap="$p_cap"
        best_target="$tgt"
    fi
done

# target_cap TARGET
# Print the probed capacity of TARGET, 0 when unknown.
target_cap() {
    for tc_kv in $CAPS; do
        if [ "${tc_kv%%=*}" = "$1" ]; then
            printf '%s' "${tc_kv#*=}"
            return 0
        fi
    done
    printf '0'
}

# scenario_count SCENARIO CAPACITY TARGET
# Set SCN_N to the client count of a scenario: the requested count bounded by
# the probed capacity. Leaves SCN_N empty and records a SKIP when the DSP
# accepts fewer than 2 concurrent sessions, or fewer than an explicit
# --clients.
scenario_count() {
    SCN_N=""
    if [ "$2" -lt 2 ]; then
        test_result_record SKIP "$1: the DSP accepts at most $2 concurrent session(s) on $3 (session capacity probe:$CAPS), no concurrency to exercise"
        return 0
    fi
    if [ "$clients_src" = "cli" ] && [ "$2" -lt "$requested" ]; then
        test_result_record SKIP "$1: --clients $requested requested, the DSP accepts 2 to $2 concurrent sessions on $3 (session capacity probe:$CAPS)"
        return 0
    fi
    SCN_N="$requested"
    [ "$2" -lt "$requested" ] && SCN_N="$2"
    return 0
}

# Scenario 1: N clients of the same domain and PD, the target that accepts
# the most concurrent sessions.
first_target="${best_target:-${FPS_TARGETS%% *}}"
scenario_count same_target "$best_cap" "$first_target"
same_n="$SCN_N"
if [ -n "$same_n" ]; then
    log_info "same_target: $same_n clients on $first_target (capacity $best_cap)"
    round=1
    while [ "$round" -le "$ROUNDS" ]; do
        # shellcheck disable=SC2046 # The target list is space separated.
        run_round same_target "$round" $(repeat_target "$first_target" "$same_n")
        round=$((round + 1))
    done
fi

# Scenario 2: signed and unsigned clients of one domain together.
both_dom=""
for tgt in $FPS_TARGETS; do
    d="${tgt%%:*}"
    case " $FPS_TARGETS " in
        *" $d:0 "*)
            case " $FPS_TARGETS " in
                *" $d:1 "*)
                    both_dom="$d"
                    break
                    ;;
            esac
            ;;
    esac
done
mixed_n=""
if [ -n "$both_dom" ]; then
    mixed_cap="$(target_cap "$both_dom:0")"
    mixed_cap1="$(target_cap "$both_dom:1")"
    [ "$mixed_cap1" -lt "$mixed_cap" ] && mixed_cap="$mixed_cap1"
    scenario_count mixed_pd "$mixed_cap" "$both_dom:0+$both_dom:1"
    mixed_n="$SCN_N"
fi
if [ -n "$mixed_n" ]; then
    mixed=""
    k=0
    while [ "$k" -lt "$mixed_n" ]; do
        mixed="$mixed $both_dom:$((k % 2))"
        k=$((k + 1))
    done
    round=1
    while [ "$round" -le "$ROUNDS" ]; do
        # shellcheck disable=SC2086 # The target list is space separated.
        run_round mixed_pd "$round" $mixed
        round=$((round + 1))
    done
elif [ -z "$both_dom" ]; then
    test_result_record SKIP "mixed_pd: no domain offers both a signed and an unsigned PD on this board (targets: $FPS_TARGETS)"
fi

# Scenario 3: one client per domain.
per_dom=""
seen=""
ndoms=0
for tgt in $FPS_TARGETS; do
    d="${tgt%%:*}"
    case " $seen " in
        *" $d "*) continue ;;
    esac
    seen="$seen $d"
    ndoms=$((ndoms + 1))
    per_dom="$per_dom $tgt"
done
if [ "$ndoms" -ge 2 ]; then
    round=1
    while [ "$round" -le "$ROUNDS" ]; do
        # shellcheck disable=SC2086 # The target list is space separated.
        run_round cross_domain "$round" $per_dom
        round=$((round + 1))
    done
else
    test_result_record SKIP "cross_domain: a single runnable domain ($seen), no second DSP to overlap"
fi

# Scenario 4: N clients of one target while every online CPU is busy.
if [ "$BG_LOAD" -eq 1 ] && [ -z "$same_n" ]; then
    test_result_record SKIP "under_load: runs the same_target count on $first_target, and same_target was skipped (session capacity probe:$CAPS)"
elif [ "$BG_LOAD" -eq 1 ]; then
    cpus=""
    c=0
    while [ "$c" -lt "$ncpu" ]; do
        if [ -d "/sys/devices/system/cpu/cpu$c" ]; then
            cpus="$cpus $c"
        fi
        c=$((c + 1))
    done
    # shellcheck disable=SC2086 # The CPU list is space separated.
    if cpu_load_start $cpus; then
        log_info "Background load started on CPUs:$cpus (pids$CPU_LOAD_PIDS)"
        round=1
        while [ "$round" -le "$ROUNDS" ]; do
            # shellcheck disable=SC2046 # The target list is space separated.
            run_round under_load "$round" $(repeat_target "$first_target" "$same_n")
            round=$((round + 1))
        done
        cpu_load_stop
    else
        cls_dead=""
        for cls_p in ${CPU_LOAD_PIDS:-}; do
            kill -0 "$cls_p" 2>/dev/null || cls_dead="$cls_dead $cls_p"
        done
        cpu_load_stop 2>/dev/null || true
        test_result_record FAIL "under_load: the CPU load processes could not be started on CPUs:$cpus (not running:${cls_dead:- none recorded}), the loaded scenario cannot be prepared"
    fi
fi

fps_fd_check "after the run"
procs="$(fps_client_procs)"
log_info "[FPS-RESOURCES] client_fds=$FPS_FD_CLIENT other_fds=$FPS_FD_OTHER client_procs=$procs (baseline $base_procs)"
if [ "$FPS_FD_CLIENT" -gt 0 ]; then
    test_result_record FAIL "a client still holds a FastRPC session after every round ended: $FPS_FD_FIRST"
fi
if [ "$procs" -gt "$base_procs" ]; then
    test_result_record FAIL "$procs fastrpc_test process(es) remain after the run, baseline $base_procs"
fi

# The capacity probe alone never makes this suite a PASS: a concurrent
# scenario round has to pass.
if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ] && [ "$TEST_RESULT_PASS_COUNT" -eq 0 ]; then
    test_result_finish SKIP "$SUITE_NAME SKIP - no concurrent scenario round ran and passed: ${TEST_RESULT_FIRST_SKIP:-no scenario was selected}"
fi
fps_finish "$SUITE_NAME" "every scenario round overlapped its clients and passed, no client kept a session open"
