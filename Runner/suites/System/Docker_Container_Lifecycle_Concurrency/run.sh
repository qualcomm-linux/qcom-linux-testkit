#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Overlapping docker container lifecycles: isolation of logs, diffs and ids, same-name race, mixed run under CPU load.
# shellcheck disable=SC2034 # Variables are consumed by lib_docker.sh.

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
. "$TOOLS/lib_docker.sh"

TESTNAME="Docker_Container_Lifecycle_Concurrency"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=suite_cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

IMAGE="${IMAGE:-}"
REQUIRE_DOCKER="${REQUIRE_DOCKER:-false}"
PULL_TIMEOUT="${PULL_TIMEOUT:-60}"
STOP_TIMEOUT="${STOP_TIMEOUT:-5}"
OUT_DIR="${OUT_DIR:-$PWD/results/$TESTNAME}"
WORKERS="${WORKERS:-auto}"
ROUNDS="${ROUNDS:-2}"
BG_LOAD="${BG_LOAD:-1}"

BG_PIDS=""

suite_cleanup() {
    for sc_pid in $BG_PIDS; do
        kill "$sc_pid" 2>/dev/null || true
    done
    dk_cleanup
}

usage() {
    cat <<USAGE
Usage: $0 [options]
  --image REF            image to use, pulled when absent and a registry is reachable;
                         default: build a local image from the DUT busybox or binaries (no network needed)
  --require-docker true|false   FAIL instead of SKIP when docker or an image source is missing
  --pull-timeout SEC     bound for pulling IMAGE (default $PULL_TIMEOUT)
  --stop-timeout SEC     timeout passed to docker stop -t (default $STOP_TIMEOUT)
  --out-dir DIR          evidence directory (default $OUT_DIR)
  --workers N|auto       overlapping lifecycle clients, 2 to 16 (default $WORKERS: one per
                         online CPU (nproc), bounded to 2..16)
  --rounds N             lifecycle rounds per client (default $ROUNDS)
  --bg-load 0|1          CPU busy loops (nproc/2) during the second phase (default $BG_LOAD)
  -h, --help             this text
USAGE
}

bad_opt() {
    test_result_record FAIL "$TESTNAME: $1"
    usage >&2
    test_result_finish FAIL
}

need_num() {
    case "$2" in
        ''|*[!0-9]*) bad_opt "option $1 needs a non-negative integer, got '$2'" ;;
    esac
}

while [ $# -gt 0 ]; do
    case "$1" in
        --image) [ $# -ge 2 ] || bad_opt "$1 needs a value"; IMAGE="$2"; shift 2 ;;
        --require-docker) [ $# -ge 2 ] || bad_opt "$1 needs a value"; REQUIRE_DOCKER="$2"; shift 2 ;;
        --pull-timeout) [ $# -ge 2 ] || bad_opt "$1 needs a value"; PULL_TIMEOUT="$2"; shift 2 ;;
        --stop-timeout) [ $# -ge 2 ] || bad_opt "$1 needs a value"; STOP_TIMEOUT="$2"; shift 2 ;;
        --out-dir) [ $# -ge 2 ] || bad_opt "$1 needs a value"; OUT_DIR="$2"; shift 2 ;;
        --workers) [ $# -ge 2 ] || bad_opt "$1 needs a value"; WORKERS="$2"; shift 2 ;;
        --rounds) [ $# -ge 2 ] || bad_opt "$1 needs a value"; ROUNDS="$2"; shift 2 ;;
        --bg-load) [ $# -ge 2 ] || bad_opt "$1 needs a value"; BG_LOAD="$2"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "usage requested" ;;
        *) bad_opt "unknown option: $1" ;;
    esac
done

case "$REQUIRE_DOCKER" in
    true|1|yes) REQUIRE_DOCKER=true ;;
    false|0|no|"") REQUIRE_DOCKER=false ;;
    *) bad_opt "--require-docker must be true or false, got '$REQUIRE_DOCKER'" ;;
esac
need_num --pull-timeout "$PULL_TIMEOUT"
need_num --stop-timeout "$STOP_TIMEOUT"
[ "$PULL_TIMEOUT" -ge 1 ] || bad_opt "--pull-timeout must be at least 1"
[ "$STOP_TIMEOUT" -ge 1 ] || bad_opt "--stop-timeout must be at least 1"
need_num --rounds "$ROUNDS"
case "$BG_LOAD" in
    0|1) : ;;
    *) bad_opt "--bg-load must be 0 or 1, got '$BG_LOAD'" ;;
esac
if [ "$WORKERS" = auto ]; then
    WORKERS_NPROC=$(nproc 2>/dev/null || echo 2)
    WORKERS=$WORKERS_NPROC
    [ "$WORKERS" -ge 2 ] || WORKERS=2
    [ "$WORKERS" -le 16 ] || WORKERS=16
    WORKERS_SRC="auto: nproc=$WORKERS_NPROC, bounded to 2..16"
else
    need_num --workers "$WORKERS"
    if [ "$WORKERS" -lt 2 ] || [ "$WORKERS" -gt 16 ]; then
        bad_opt "--workers must be between 2 and 16, got $WORKERS"
    fi
    WORKERS_SRC="--workers"
fi
[ "$ROUNDS" -ge 1 ] || bad_opt "--rounds must be at least 1"

# Seed the clock (the boards boot at 1970 or the build date) before the first
# step; durations stay on the monotonic helpers.
ensure_reasonable_clock || log_warn "clock could not be seeded, log timestamps may read 1970 or the build date"
wait_for_time_sync || log_info "clock not synchronized yet, durations use the monotonic clock"

log_info "=== $TESTNAME ==="
log_info "target: $(uname -srm 2>/dev/null), run id $DK_RUNID"
log_info "parameters: image='${IMAGE:-<local build>}' require_docker=$REQUIRE_DOCKER pull_timeout=$PULL_TIMEOUT stop_timeout=$STOP_TIMEOUT out_dir=$OUT_DIR workers=$WORKERS ($WORKERS_SRC) rounds=$ROUNDS bg_load=$BG_LOAD"

dk_setup_out "$OUT_DIR" || test_result_finish FAIL "cannot create evidence directory $OUT_DIR"

dk_prepare "$REQUIRE_DOCKER" "$IMAGE" "$PULL_TIMEOUT"
prep_rc=$?
case "$prep_rc" in
    0) : ;;
    10) test_result_finish SKIP "$DK_REASON" ;;
    *) test_result_finish FAIL "$DK_REASON" ;;
esac
log_info "image under test: $DK_IMG (built locally: $DK_IMG_BUILT)"
dk_kernel_begin

rec_fail() { test_result_record FAIL "$1"; }
rec_pass() { test_result_record PASS "$1"; }


# Isolation hook: the logs of this container hold only its own token.
conc_isolation() {
    DK_HOOK_MSG=""
    others=$(grep -o "TKTOKEN_${DK_RUNID}_w[0-9]*_r[0-9]*" "$DK_OUT" | sort -u | grep -vxF "$2" | tr '\n' ' ')
    if [ -n "$others" ]; then
        DK_HOOK_MSG="logs of $1 contain foreign tokens: $others"
        return 1
    fi
    return 0
}

conc_worker() {
    cw_i="$1"
    trap 'bounded_timeout_cancel || true; exit 143' HUP INT TERM
    DK_TAG="w$cw_i"
    DK_QUIET=1
    DK_OUT="$OUT_DIR/w$cw_i.out"
    : >"$DK_OUT"
    DK_HOOK=conc_isolation
    cw_r=1
    while [ "$cw_r" -le "$ROUNDS" ]; do
        dk_newname "w$cw_i"
        cw_tok="TKTOKEN_${DK_RUNID}_w${cw_i}_r${cw_r}"
        if ! dk_lifecycle "$DK_NAME" "$cw_tok" "$STOP_TIMEOUT"; then
            printf 'FAIL round %s: %s\n' "$cw_r" "$DK_STEP_FAIL" >"$OUT_DIR/w$cw_i.res"
            exit 1
        fi
        printf 'round %s ok\n' "$cw_r" >>"$OUT_DIR/w$cw_i.log"
        cw_r=$((cw_r + 1))
    done
    printf 'PASS %s rounds\n' "$ROUNDS" >"$OUT_DIR/w$cw_i.res"
    exit 0
}

run_phase() {
    ph="$1"
    log_info "--- phase $ph: $WORKERS overlapping clients x $ROUNDS lifecycle rounds"
    dk_lifecycle_describe "$STOP_TIMEOUT"
    rm -f "$OUT_DIR"/w*.res "$OUT_DIR"/w*.log
    pids=""
    i=1
    start_ms=$(get_monotonic_ms)
    while [ "$i" -le "$WORKERS" ]; do
        ( conc_worker "$i" ) &
        pids="$pids $!"
        i=$((i + 1))
    done
    BG_PIDS="$BG_PIDS $pids"
    i=0
    bad=0
    for p in $pids; do
        i=$((i + 1))
        wait "$p"
        wrc=$?
        res=$(cat "$OUT_DIR/w$i.res" 2>/dev/null || echo "no result file")
        log_info "client w$i pid=$p exit=$wrc: $res"
        if [ "$wrc" -ne 0 ] || [ "${res%% *}" != "PASS" ]; then
            bad=$((bad + 1))
            test_result_record FAIL "phase $ph client w$i: $res (exit $wrc)"
        fi
    done
    log_info "phase $ph finished in $(($(get_monotonic_ms) - start_ms)) ms, $bad of $WORKERS clients failed"
    if [ "$bad" -eq 0 ]; then
        rec_pass "phase $ph: all $WORKERS overlapping clients completed run/ps/logs/exec/diff/stop/start/kill/rm with isolated logs and diffs"
    fi
    # No container of this run may be left behind.
    dk_call 30 ps -aq --filter "label=$DK_LABEL"
    ps_rc=$DK_RC
    left=$(tr -d '\r' <"$DK_OUT" | grep -c .)
    if [ "$ps_rc" -ne 0 ]; then
        rec_fail "phase $ph: docker ps -aq failed rc=$ps_rc timed_out=$DK_TO, leftover containers cannot be ruled out"
    elif [ "$left" -eq 0 ]; then
        rec_pass "phase $ph: no container left after all clients finished"
    else
        rec_fail "phase $ph: $left container(s) left after all clients removed theirs"
        dk_rm_run_containers
    fi
}

run_phase "A (idle board)"

log_info "--- same-name race: $WORKERS clients create one name at once, exactly one may win"
RACE="tk-dk-${DK_RUNID}-race"
rm -f "$OUT_DIR"/race*.rc
log_info "race command per client (quiet inside the race, losers print theirs with the rc): docker $(shell_quote_args run -d --name "$RACE" --label "$DK_LABEL" "$DK_IMG" sh -c 'sleep 300') (limit ${DK_CMD_TIMEOUT}s)"
pids=""
i=1
# race_client <i>: one creator of the same-name race, run in a subshell.
race_client() {
    # Interrupted: stop the client and remove the name in case the daemon
    # still created it after the parent's cleanup listed the containers.
    trap 'bounded_timeout_cancel || true; run_with_bounded_timeout 30 docker rm -f "$RACE" >/dev/null 2>&1; exit 143' HUP INT TERM
    DK_OUT="$OUT_DIR/race$1.out"
    DK_QUIET=1
    DK_TAG="race$1"
    dk_call "$DK_CMD_TIMEOUT" run -d --name "$RACE" --label "$DK_LABEL" "$DK_IMG" sh -c 'sleep 300'
    printf '%s %s\n' "$DK_RC" "$DK_TO" >"$OUT_DIR/race$1.rc"
}
while [ "$i" -le "$WORKERS" ]; do
    ( race_client "$i" ) &
    pids="$pids $!"
    i=$((i + 1))
done
BG_PIDS="$BG_PIDS $pids"
for p in $pids; do wait "$p"; done
wins=0
timeouts=0
others=0
other_first=""
i=1
while [ "$i" -le "$WORKERS" ]; do
    read -r rrc rto <"$OUT_DIR/race$i.rc" || { rrc=999; rto=0; }
    log_info "race client $i: rc=$rrc timed_out=$rto $(sed -n '1p' "$OUT_DIR/race$i.out" | cut -c1-120)"
    if [ "$rrc" = "0" ]; then
        wins=$((wins + 1))
    elif [ "$rto" = "1" ]; then
        timeouts=$((timeouts + 1))
    else
        # A loser must be refused for the name conflict, not by another daemon error.
        DK_OUT="$OUT_DIR/race$i.out"
        DK_RC=$rrc
        DK_TO=$rto
        if ! dk_refused 'conflict|already in use'; then
            others=$((others + 1))
            [ -n "$other_first" ] || other_first="client $i: $DK_WHY"
        fi
    fi
    i=$((i + 1))
done
DK_OUT="$DK_EVID/docker.out"
if ! dk_ps_status -a "$RACE"; then
    race_ps="$DK_WHY"
else
    race_ps="ps '$DK_VAL'"
fi
if [ "$wins" -eq 1 ] && [ "$timeouts" -eq 0 ] && [ "$others" -eq 0 ] && case "$DK_VAL" in Up*) true ;; *) false ;; esac; then
    rec_pass "same-name race: exactly one of $WORKERS creators won, the others were refused with a name conflict, the container is '$DK_VAL'"
else
    rec_fail "same-name race: $wins winner(s), $timeouts timeout(s), $others loser(s) refused without a name conflict${other_first:+ (first $other_first)}, $race_ps; expected exactly 1 winner, 0 timeouts, every loser refused with Conflict/already in use and an Up container"
fi
dk_call 60 rm -f "$RACE" || true

if [ "$BG_LOAD" -eq 1 ]; then
    ncpu=$(nproc 2>/dev/null || echo 2)
    nload=$((ncpu / 2))
    [ "$nload" -ge 1 ] || nload=1
    log_info "starting $nload CPU busy loop(s) on a $ncpu-CPU target for phase B"
    k=0
    while [ "$k" -lt "$nload" ]; do
        ( while :; do :; done ) &
        BG_PIDS="$BG_PIDS $!"
        k=$((k + 1))
    done
    run_phase "B (under $nload busy loops)"
else
    log_info "phase B skipped: --bg-load $BG_LOAD"
fi


dk_kernel_end "$OUT_DIR"
kern_rc=$?
case "$kern_rc" in
    0) rec_pass "no kernel fault attributed to overlayfs, veth, netfilter, cgroup or the docker tasks during the run" ;;
    1) rec_fail "kernel fault block attributed to the container path during the run, first counted line: $DK_KFAULT_FIRST (see KERNEL-FAULT lines above)" ;;
    *) log_info "kernel fault check not possible, see the warning above" ;;
esac

test_result_finish
