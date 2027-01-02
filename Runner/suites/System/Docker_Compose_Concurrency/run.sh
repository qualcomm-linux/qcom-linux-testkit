#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Overlapping Docker Compose projects: N projects with the same service names brought up, restarted and removed at the same time from separate processes, per-project token and network isolation, repeat under CPU load.
# shellcheck disable=SC2034 # Variables are consumed by lib_docker_compose.sh.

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
. "$TOOLS/lib_docker_compose.sh"

TESTNAME="Docker_Compose_Concurrency"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=suite_cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

IMAGE="${IMAGE:-}"
REQUIRE_COMPOSE="${REQUIRE_COMPOSE:-false}"
PULL_TIMEOUT="${PULL_TIMEOUT:-60}"
UP_TIMEOUT="${UP_TIMEOUT:-120}"
OUT_DIR="${OUT_DIR:-$PWD/results/$TESTNAME}"
WORKERS="${WORKERS:-3}"
BG_LOAD="${BG_LOAD:-1}"

BG_PIDS=""

suite_cleanup() {
    for sc_pid in $BG_PIDS; do
        kill "$sc_pid" 2>/dev/null || true
    done
    dcp_cleanup
}

usage() {
    cat <<USAGE
Usage: $0 [options]
  --image REF            image whose busybox has wget plus httpd or nc -l, pulled when absent and a
                         registry is reachable; default: build a local image from the
                         DUT busybox (no network needed)
  --require-compose true|false   FAIL instead of SKIP when the docker CLI or
                         compose is missing (on a Yocto image, which ships
                         both, and for a daemon silent after the readiness
                         wait, DCP_DAEMON_WAIT s, it is always FAIL)
  --pull-timeout SEC     bound for pulling IMAGE (default $PULL_TIMEOUT)
  --up-timeout SEC       bound for one compose up/restart call (default $UP_TIMEOUT)
  --out-dir DIR          evidence directory (default $OUT_DIR)
  --workers N            overlapping compose projects (2..8) (default $WORKERS)
  --bg-load N            CPU busy loops (nproc/2) during the second phase, 0 or 1 (default $BG_LOAD)
  -h, --help             this text
USAGE
}

bad_opt() {
    test_result_record FAIL "$TESTNAME: $1"
    usage >&2
    test_result_finish FAIL
}

# CLI value check: is_unsigned_number (functestlib.sh) decides.
need_num() {
    is_unsigned_number "$2" || bad_opt "option $1 needs a non-negative integer, got '$2'"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --image) [ $# -ge 2 ] || bad_opt "$1 needs a value"; IMAGE="$2"; shift 2 ;;
        --require-compose) [ $# -ge 2 ] || bad_opt "$1 needs a value"; REQUIRE_COMPOSE="$2"; shift 2 ;;
        --pull-timeout) [ $# -ge 2 ] || bad_opt "$1 needs a value"; PULL_TIMEOUT="$2"; shift 2 ;;
        --up-timeout) [ $# -ge 2 ] || bad_opt "$1 needs a value"; UP_TIMEOUT="$2"; shift 2 ;;
        --out-dir) [ $# -ge 2 ] || bad_opt "$1 needs a value"; OUT_DIR="$2"; shift 2 ;;
        --workers) [ $# -ge 2 ] || bad_opt "$1 needs a value"; WORKERS="$2"; shift 2 ;;
        --bg-load) [ $# -ge 2 ] || bad_opt "$1 needs a value"; BG_LOAD="$2"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "usage requested" ;;
        *) bad_opt "unknown option: $1" ;;
    esac
done

case "$REQUIRE_COMPOSE" in
    true|1|yes) REQUIRE_COMPOSE=true ;;
    false|0|no|"") REQUIRE_COMPOSE=false ;;
    *) bad_opt "--require-compose must be true or false, got '$REQUIRE_COMPOSE'" ;;
esac
need_num --pull-timeout "$PULL_TIMEOUT"
need_num --up-timeout "$UP_TIMEOUT"
[ "$PULL_TIMEOUT" -ge 1 ] || bad_opt "--pull-timeout must be at least 1"
[ "$UP_TIMEOUT" -ge 1 ] || bad_opt "--up-timeout must be at least 1"
need_num --workers "$WORKERS"
need_num --bg-load "$BG_LOAD"
if [ "$WORKERS" -lt 2 ] || [ "$WORKERS" -gt 8 ]; then
    bad_opt "--workers must be between 2 and 8, got $WORKERS"
fi
if [ "$BG_LOAD" -gt 1 ]; then
    bad_opt "--bg-load must be 0 or 1, got $BG_LOAD"
fi

ensure_reasonable_clock || log_warn "system clock could not be seeded (RTC and kernel build time unusable), log timestamps may be wrong; durations are monotonic"
wait_for_time_sync || true

log_info "=== $TESTNAME ==="
log_info "target: $(uname -srm 2>/dev/null), run id $DCP_RUNID"
log_info "parameters: image='${IMAGE:-<local busybox build>}' require_compose=$REQUIRE_COMPOSE pull_timeout=$PULL_TIMEOUT up_timeout=$UP_TIMEOUT out_dir=$OUT_DIR workers=$WORKERS bg_load=$BG_LOAD"

dcp_setup_out "$OUT_DIR" || test_result_finish FAIL "cannot create evidence directory $OUT_DIR"
dcp_boot "$REQUIRE_COMPOSE" "$IMAGE" "$PULL_TIMEOUT"
log_info "image under test: $DCP_IMG (built locally: $DCP_IMG_BUILT)"
dcp_kernel_begin


# Isolation hook, run while the project is up: its network holds exactly its
# own two containers, whatever the other projects do.
conc_isolation() {
    if ! dcp_quiet 30 docker network inspect -f '{{len .Containers}}' "${1}_default"; then
        DCP_HOOK_MSG="network ${1}_default not found"
        return 1
    fi
    ci_n=$(tr -d '\r' <"$DCP_OUT" | sed -n '1p')
    if [ "$ci_n" != "2" ]; then
        DCP_HOOK_MSG="network ${1}_default holds $ci_n containers, expected its own 2"
        return 1
    fi
    return 0
}

conc_worker() {
    cw_i="$1"
    cw_ph="$2"
    trap 'bounded_timeout_cancel || true; exit 143' HUP INT TERM
    DCP_TAG="w$cw_i"
    DCP_QUIET=1
    DCP_OUT="$OUT_DIR/w$cw_i.out"
    : >"$DCP_OUT"
    DCP_HOOK=conc_isolation
    cw_gate=0
    while [ ! -f "$OUT_DIR/go" ] && [ "$cw_gate" -lt 60 ]; do
        sleep 1
        cw_gate=$((cw_gate + 1))
    done
    dcp_project_new "w${cw_i}${cw_ph}" || exit 1
    printf '%s %s\n' "$DCP_PROJ" "$DCP_DIR" >"$OUT_DIR/w$cw_i.proj"
    cw_tok="TKTOK_${DCP_RUNID}_w${cw_i}${cw_ph}"
    dcp_write_compose "$DCP_DIR" "$cw_tok"
    get_monotonic_ms >"$OUT_DIR/w$cw_i.t0"
    if dcp_cycle "$DCP_PROJ" "$DCP_DIR" "$cw_tok" "$UP_TIMEOUT" 1; then
        get_monotonic_ms >"$OUT_DIR/w$cw_i.t1"
        printf 'PASS up=%s restart=%s down=%s ms\n' "$DCP_T_UP_MS" "$DCP_T_RESTART_MS" "$DCP_T_DOWN_MS" >"$OUT_DIR/w$cw_i.res"
        exit 0
    fi
    get_monotonic_ms >"$OUT_DIR/w$cw_i.t1"
    printf 'FAIL %s\n' "$DCP_STEP_FAIL" >"$OUT_DIR/w$cw_i.res"
    exit 1
}

run_phase() {
    ph="$1"
    tag="$2"
    log_info "--- phase $ph: $WORKERS overlapping compose projects (up, fetch, restart, fetch, down -v)"
    rm -f "$OUT_DIR"/w*.res "$OUT_DIR"/w*.t0 "$OUT_DIR"/w*.t1 "$OUT_DIR"/w*.proj "$OUT_DIR/go"
    dcp_veth_count
    veth0=$DCP_VETH
    pids=""
    i=1
    while [ "$i" -le "$WORKERS" ]; do
        ( conc_worker "$i" "$tag" ) &
        pids="$pids $!"
        i=$((i + 1))
    done
    BG_PIDS="$BG_PIDS $pids"
    : >"$OUT_DIR/go"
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
            tail -n 12 "$OUT_DIR/w$i.out" 2>/dev/null | while IFS= read -r l; do log_info "  w$i | $l"; done
        fi
    done
    # The workers must have overlapped: the latest start precedes the earliest end.
    maxstart=0
    minend=0
    i=1
    while [ "$i" -le "$WORKERS" ]; do
        s=$(cat "$OUT_DIR/w$i.t0" 2>/dev/null || echo 0)
        e=$(cat "$OUT_DIR/w$i.t1" 2>/dev/null || echo 0)
        log_info "w$i start=${s}ms end=${e}ms"
        [ "$s" -gt "$maxstart" ] && maxstart=$s
        if [ "$minend" -eq 0 ] || [ "$e" -lt "$minend" ]; then minend=$e; fi
        i=$((i + 1))
    done
    if [ "$bad" -eq 0 ]; then
        if [ "$maxstart" -lt "$minend" ]; then
            test_result_record PASS "phase $ph: all $WORKERS projects completed and ran at the same time (latest start ${maxstart}ms < earliest end ${minend}ms), each with its own token and its own 2-container network"
        else
            test_result_record FAIL "phase $ph: projects ran one after the other (latest start ${maxstart}ms >= earliest end ${minend}ms), no overlap was proven"
        fi
    fi
    i=1
    while [ "$i" -le "$WORKERS" ]; do
        if [ -f "$OUT_DIR/w$i.proj" ]; then
            read -r wp wd <"$OUT_DIR/w$i.proj"
            if dcp_counts "$wp" && [ "$DCP_NC" -eq 0 ] && [ "$DCP_NN" -eq 0 ] && [ "$DCP_NV" -eq 0 ]; then
                log_info "phase $ph: project $wp left nothing behind"
            else
                test_result_record FAIL "phase $ph: project $wp left containers=$DCP_NC networks=$DCP_NN volumes=$DCP_NV"
            fi
        fi
        i=$((i + 1))
    done
    settle=0
    dcp_veth_count
    while [ "$DCP_VETH" -gt "$veth0" ] && [ "$settle" -lt 15 ]; do
        sleep 1
        settle=$((settle + 1))
        dcp_veth_count
    done
    if [ "$DCP_VETH" -le "$veth0" ]; then
        test_result_record PASS "phase $ph: veth interfaces back to $DCP_VETH (before: $veth0)"
    else
        test_result_record FAIL "phase $ph: $DCP_VETH veth interface(s) after the projects were removed, $veth0 before"
    fi
}

run_phase "A (idle board)" a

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
    run_phase "B (under $nload busy loops)" b
else
    log_info "phase B skipped: --bg-load 0"
fi

dcp_kernel_verdict "$OUT_DIR"

test_result_finish
