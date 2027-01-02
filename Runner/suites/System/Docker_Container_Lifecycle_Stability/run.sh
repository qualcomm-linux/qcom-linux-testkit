#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Docker container lifecycle repetition with per-iteration verification and leak checks (veth, mounts, daemon identity).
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

TESTNAME="Docker_Container_Lifecycle_Stability"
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
ITERATIONS="${ITERATIONS:-10}"
DURATION="${DURATION:-0}"
BUDGET="${BUDGET:-600}"
FD_GROWTH_MAX="${FD_GROWTH_MAX:-}"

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
  --iterations N         lifecycle iterations (default $ITERATIONS)
  --duration SEC         run until SEC elapsed instead of a fixed count (default $DURATION, 0 = use iterations)
  --budget SEC           give up (FAIL) when the iterations need longer (default $BUDGET)
  --fd-growth-max N      optional goal for dockerd open fd growth over the run (default none)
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
        --iterations) [ $# -ge 2 ] || bad_opt "$1 needs a value"; ITERATIONS="$2"; shift 2 ;;
        --duration) [ $# -ge 2 ] || bad_opt "$1 needs a value"; DURATION="$2"; shift 2 ;;
        --budget) [ $# -ge 2 ] || bad_opt "$1 needs a value"; BUDGET="$2"; shift 2 ;;
        --fd-growth-max) [ $# -ge 2 ] || bad_opt "$1 needs a value"; FD_GROWTH_MAX="$2"; shift 2 ;;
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
need_num --iterations "$ITERATIONS"
need_num --duration "$DURATION"
need_num --budget "$BUDGET"
[ -z "$FD_GROWTH_MAX" ] || need_num --fd-growth-max "$FD_GROWTH_MAX"
[ "$ITERATIONS" -ge 2 ] || bad_opt "--iterations must be at least 2 (iteration 1 is the warm-up baseline)"
[ "$BUDGET" -ge 1 ] || bad_opt "--budget must be at least 1"
if [ "$DURATION" -gt 0 ] && [ "$DURATION" -ge "$BUDGET" ]; then
    bad_opt "--duration $DURATION must be below --budget $BUDGET (the budget bounds the whole run, raise it with the duration)"
fi

# Seed the clock (the boards boot at 1970 or the build date) before the first
# step; durations stay on the monotonic helpers.
ensure_reasonable_clock || log_warn "clock could not be seeded, log timestamps may read 1970 or the build date"
wait_for_time_sync || log_info "clock not synchronized yet, durations use the monotonic clock"

log_info "=== $TESTNAME ==="
log_info "target: $(uname -srm 2>/dev/null), run id $DK_RUNID"
log_info "parameters: image='${IMAGE:-<local build>}' require_docker=$REQUIRE_DOCKER pull_timeout=$PULL_TIMEOUT stop_timeout=$STOP_TIMEOUT out_dir=$OUT_DIR iterations=$ITERATIONS duration=$DURATION budget=$BUDGET fd_growth_max=${FD_GROWTH_MAX:-none}"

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


dockerd_pid() { pidof dockerd 2>/dev/null | cut -d' ' -f1; }
fd_count() {
    fc_n=0
    if [ -n "$1" ]; then
        for fc_f in /proc/"$1"/fd/*; do
            if [ -L "$fc_f" ]; then fc_n=$((fc_n + 1)); fi
        done
        printf '%s\n' "$fc_n"
    fi
}
veth_count() {
    vc_n=0
    for vc_f in /sys/class/net/veth*; do
        if [ -L "$vc_f" ]; then vc_n=$((vc_n + 1)); fi
    done
    printf '%s\n' "$vc_n"
}
# all_containers: number of containers on the daemon into N_CONT, "unknown"
# when docker ps failed. The docker ps call is printed like every other one.
all_containers() {
    if dk_call 30 ps -aq; then
        N_CONT=$(tr -d '\r' <"$DK_OUT" | grep -c .)
    else
        N_CONT="unknown(docker ps rc=$DK_RC timed_out=$DK_TO)"
    fi
}
memavail() { awk '/^MemAvailable:/ { print $2 }' /proc/meminfo; }

dk_call 30 info --format '{{.DockerRootDir}}' && dk_val
ROOTDIR="$DK_VAL"
mounts_count() { grep -c " ${ROOTDIR:-/var/lib/docker}/" /proc/mounts; }

DPID=$(dockerd_pid)
log_info "dockerd pid='${DPID:-unknown}' root dir='$ROOTDIR'"
t_start=$(get_monotonic_seconds)
iter=0
fail_iter=""
base_set=0
LIMIT_MSG="$ITERATIONS iterations"
[ "$DURATION" -eq 0 ] || LIMIT_MSG="${DURATION}s duration (at least 2 iterations)"
log_info "stability run: $LIMIT_MSG, budget ${BUDGET}s"
dk_lifecycle_describe "$STOP_TIMEOUT"
printf 'iter,ms,veth,mounts,dockerd_fds,memavail_kb\n' >"$OUT_DIR/iterations.csv"

while :; do
    iter=$((iter + 1))
    elapsed=$(($(get_monotonic_seconds) - t_start))
    if [ "$DURATION" -gt 0 ]; then
        [ "$iter" -le 2 ] || [ "$elapsed" -lt "$DURATION" ] || { iter=$((iter - 1)); break; }
    else
        [ "$iter" -le "$ITERATIONS" ] || { iter=$((iter - 1)); break; }
    fi
    if [ "$elapsed" -ge "$BUDGET" ]; then
        iter=$((iter - 1))
        fail_iter="budget of ${BUDGET}s exhausted after $iter iteration(s)"
        break
    fi
    dk_newname stab
    tok="TKTOKEN_${DK_RUNID}_i$iter"
    it0=$(get_monotonic_ms)
    DK_QUIET=1
    if ! dk_lifecycle "$DK_NAME" "$tok" "$STOP_TIMEOUT"; then
        DK_QUIET=0
        fail_iter="iteration $iter: $DK_STEP_FAIL"
        break
    fi
    DK_QUIET=0
    ms=$(($(get_monotonic_ms) - it0))
    nveth=$(veth_count)
    nmnt=$(mounts_count)
    nfd=$(fd_count "$DPID")
    mem=$(memavail)
    printf '%s,%s,%s,%s,%s,%s\n' "$iter" "$ms" "$nveth" "$nmnt" "${nfd:-na}" "$mem" >>"$OUT_DIR/iterations.csv"
    log_info "iter $iter ok in ${ms} ms: veth=$nveth mounts=$nmnt dockerd_fds=${nfd:-na} MemAvailable=${mem}kB"
    if [ "$base_set" -eq 0 ]; then
        base_set=1
        b_veth=$nveth; b_mnt=$nmnt; b_fd=$nfd; b_mem=$mem
        all_containers
        b_cont="$N_CONT"
        log_info "baseline after warm-up iteration 1: veth=$b_veth mounts=$b_mnt fds=${b_fd:-na} containers=$b_cont"
    fi
done

if [ -n "$fail_iter" ]; then
    rec_fail "$fail_iter (see the docker step output above)"
else
    rec_pass "$iter lifecycle iterations completed, every step verified on each"
fi

if [ "$iter" -ge 2 ] && [ "$base_set" -eq 1 ]; then
    all_containers
    e_cont="$N_CONT"
    e_veth=$(veth_count); e_mnt=$(mounts_count); e_fd=$(fd_count "$DPID"); e_mem=$(memavail)
    log_info "end: veth=$e_veth mounts=$e_mnt fds=${e_fd:-na} containers=$e_cont MemAvailable=${e_mem}kB (baseline $b_veth/$b_mnt/${b_fd:-na}/$b_cont/${b_mem}kB)"
    NDPID=$(dockerd_pid)
    if [ -z "$DPID" ]; then
        log_info "dockerd pid not determinable (no process named dockerd), daemon identity gate not evaluated"
    elif [ "$NDPID" = "$DPID" ]; then
        rec_pass "dockerd pid unchanged ($DPID): the daemon neither crashed nor restarted"
    else
        rec_fail "dockerd pid changed from '$DPID' to '$NDPID' during the run"
    fi
    case "$b_cont$e_cont" in
        *[!0-9]*) cont_known=0 ;;
        *) cont_known=1 ;;
    esac
    if [ "$cont_known" -eq 1 ] && [ "$e_cont" = "$b_cont" ]; then
        if [ "$e_veth" -eq "$b_veth" ]; then
            rec_pass "no veth interface leaked across $iter container lifecycles ($b_veth -> $e_veth)"
        else
            rec_fail "veth interfaces $b_veth -> $e_veth after all containers were removed: network teardown leak"
        fi
        if [ "$e_mnt" -eq "$b_mnt" ]; then
            rec_pass "no mount under $ROOTDIR leaked ($b_mnt -> $e_mnt)"
        else
            rec_fail "mounts under $ROOTDIR $b_mnt -> $e_mnt after all containers were removed: overlay/shm mount leak"
        fi
    else
        log_warn "container count $b_cont -> $e_cont differs or is unknown (another client uses docker, or docker ps failed), veth and mount leak gates not evaluated"
    fi
    if [ -n "$FD_GROWTH_MAX" ] && [ -n "$b_fd" ] && [ -n "$e_fd" ]; then
        if [ $((e_fd - b_fd)) -le "$FD_GROWTH_MAX" ]; then
            rec_pass "dockerd open fds $b_fd -> $e_fd within the goal of +$FD_GROWTH_MAX"
        else
            rec_fail "dockerd open fds grew $b_fd -> $e_fd, goal +$FD_GROWTH_MAX"
        fi
    else
        log_info "dockerd open fds $b_fd -> ${e_fd:-na} and MemAvailable ${b_mem} -> ${e_mem} kB reported only (no goal supplied)"
    fi
fi


dk_kernel_end "$OUT_DIR"
kern_rc=$?
case "$kern_rc" in
    0) rec_pass "no kernel fault attributed to overlayfs, veth, netfilter, cgroup or the docker tasks during the run" ;;
    1) rec_fail "kernel fault block attributed to the container path during the run, first counted line: $DK_KFAULT_FIRST (see KERNEL-FAULT lines above)" ;;
    *) log_info "kernel fault check not possible, see the warning above" ;;
esac

test_result_finish
