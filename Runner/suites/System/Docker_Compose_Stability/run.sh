#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeated Docker Compose project cycles on one project name: up, fetch, restart, fetch, down -v on every iteration, with resource health (containers, networks, volumes, veth, dockerd descriptors and threads, MemAvailable) per iteration.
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

TESTNAME="Docker_Compose_Stability"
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
ITERATIONS="${ITERATIONS:-5}"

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
  --iterations N         project cycles (1..200) (default $ITERATIONS)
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
        --iterations) [ $# -ge 2 ] || bad_opt "$1 needs a value"; ITERATIONS="$2"; shift 2 ;;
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
need_num --iterations "$ITERATIONS"
if [ "$ITERATIONS" -lt 1 ] || [ "$ITERATIONS" -gt 200 ]; then
    bad_opt "--iterations must be between 1 and 200, got $ITERATIONS"
fi

ensure_reasonable_clock || log_warn "system clock could not be seeded (RTC and kernel build time unusable), log timestamps may be wrong; durations are monotonic"
wait_for_time_sync || true

log_info "=== $TESTNAME ==="
log_info "target: $(uname -srm 2>/dev/null), run id $DCP_RUNID"
log_info "parameters: image='${IMAGE:-<local busybox build>}' require_compose=$REQUIRE_COMPOSE pull_timeout=$PULL_TIMEOUT up_timeout=$UP_TIMEOUT out_dir=$OUT_DIR iterations=$ITERATIONS"

dcp_setup_out "$OUT_DIR" || test_result_finish FAIL "cannot create evidence directory $OUT_DIR"
dcp_boot "$REQUIRE_COMPOSE" "$IMAGE" "$PULL_TIMEOUT"
log_info "image under test: $DCP_IMG (built locally: $DCP_IMG_BUILT)"
dcp_kernel_begin


dcp_project_new stab || test_result_finish FAIL "cannot create the project directory under $OUT_DIR"
P=$DCP_PROJ
D=$DCP_DIR
dcp_daemon_pid
DPID=$DCP_DPID
log_info "project $P, dockerd pid '${DPID:-n/a}' (found by ${DCP_DPID_HOW:-nothing})"

dcp_veth_count
VETH0=$DCP_VETH
dcp_proc_counts "$DPID"
FD0=$DCP_PFD
TH0=$DCP_PTH
MEM0=$DCP_MEMAVAIL
log_info "baseline: veth=$VETH0 dockerd_fds=$FD0 dockerd_threads=$TH0 MemAvailable=${MEM0}kB"
log_info "iter | up_ms | restart_ms | down_ms | veth | fds | threads | MemAvailable_kB | verdict"

FDS=""
THS=""
n=1
bad=0
while [ "$n" -le "$ITERATIONS" ]; do
    tok="TKTOK_${DCP_RUNID}_s${n}"
    dcp_write_compose "$D" "$tok"
    if dcp_cycle "$P" "$D" "$tok" "$UP_TIMEOUT" 1; then
        verdict=ok
    else
        verdict="FAIL: $DCP_STEP_FAIL"
        bad=1
    fi
    settle=0
    dcp_veth_count
    while [ "$DCP_VETH" -gt "$VETH0" ] && [ "$settle" -lt 15 ]; do
        sleep 1
        settle=$((settle + 1))
        dcp_veth_count
    done
    dcp_proc_counts "$DPID"
    ps_fd=$DCP_PFD
    ps_th=$DCP_PTH
    ps_mem=$DCP_MEMAVAIL
    if [ "$n" -eq 1 ]; then
        # The first cycle warms dockerd up (caches, pools); the leak baseline is taken after it.
        FD0=$ps_fd
        TH0=$ps_th
        log_info "warm-up cycle done: baseline dockerd_fds=$FD0 dockerd_threads=$TH0"
    else
        FDS="$FDS $ps_fd"
        THS="$THS $ps_th"
    fi
    log_info "$n | $DCP_T_UP_MS | $DCP_T_RESTART_MS | $DCP_T_DOWN_MS | $DCP_VETH | $ps_fd | $ps_th | $ps_mem | $verdict"
    if [ "$verdict" != ok ]; then
        test_result_record FAIL "iteration $n of $ITERATIONS: $DCP_STEP_FAIL"
        dcp_evidence "$P" "$D"
        break
    fi
    if [ "$DCP_VETH" -gt "$VETH0" ]; then
        test_result_record FAIL "iteration $n of $ITERATIONS: $DCP_VETH veth interface(s) remain after down -v, baseline $VETH0"
        bad=1
        break
    fi
    n=$((n + 1))
done
log_info "dockerd fds $FD0 -> $ps_fd, threads $TH0 -> $ps_th (after warm-up), MemAvailable ${MEM0} -> ${ps_mem} kB (MemAvailable reported only)"

# Leak gate: after the warm-up cycle, FAIL when the count rises on at least
# 75 percent of the following iterations and the net growth over the
# post-warm-up baseline exceeds 2 (dcp_count_trend). Needs 2 samples.
dcp_daemon_pid
if [ "$bad" -ne 0 ]; then
    log_info "dockerd leak gate not evaluated: a cycle already failed"
elif [ -z "$DPID" ]; then
    log_warn "dockerd leak gate not evaluated: no dockerd process found at the start (pidof and /proc/*/comm)"
elif [ "$DCP_DPID" != "$DPID" ]; then
    test_result_record FAIL "dockerd restarted during the run: pid $DPID at the start, '${DCP_DPID:-none}' at the end, so its fds and threads cannot be compared"
    bad=1
else
    for gate in "fds $FD0 $FDS" "threads $TH0 $THS"; do
        # shellcheck disable=SC2086  # name, baseline and samples as words
        dcp_count_trend 2 2 $gate
        case $? in
            0) ;;
            1) test_result_record FAIL "dockerd $DCP_TREND"; bad=1 ;;
            *) log_warn "dockerd leak gate not evaluated for ${gate%% *}: $DCP_TREND" ;;
        esac
    done
fi
if [ "$bad" -eq 0 ]; then
    test_result_record PASS "$ITERATIONS of $ITERATIONS cycles: token fetched before and after restart, down -v left no container, network, volume or veth"
fi

dcp_kernel_verdict "$OUT_DIR"

test_result_finish
