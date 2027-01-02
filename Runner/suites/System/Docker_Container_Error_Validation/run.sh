#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Docker container error and boundary paths: missing containers, duplicate names, rm without -f, stopped-state operations, exit status mapping, stop timeout.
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

TESTNAME="Docker_Container_Error_Validation"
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


# Seed the clock (the boards boot at 1970 or the build date) before the first
# step; durations stay on the monotonic helpers.
ensure_reasonable_clock || log_warn "clock could not be seeded, log timestamps may read 1970 or the build date"
wait_for_time_sync || log_info "clock not synchronized yet, durations use the monotonic clock"

log_info "=== $TESTNAME ==="
log_info "target: $(uname -srm 2>/dev/null), run id $DK_RUNID"
log_info "parameters: image='${IMAGE:-<local build>}' require_docker=$REQUIRE_DOCKER pull_timeout=$PULL_TIMEOUT stop_timeout=$STOP_TIMEOUT out_dir=$OUT_DIR "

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


TOKEN="TKTOKEN_${DK_RUNID}_err"
NOSUCH="tk-dk-${DK_RUNID}-nosuch"

log_info "--- A: operations on a container that does not exist fail cleanly"
for op in inspect stop start kill rm logs diff restart pause unpause; do
    dk_call 30 "$op" "$NOSUCH"
    if dk_refused 'no such'; then
        rec_pass "docker $op on a missing container: rc=$DK_RC with 'No such' message"
    else
        rec_fail "docker $op on a missing container must fail with a 'No such' message, but $DK_WHY"
    fi
done
dk_call 30 exec "$NOSUCH" true
if dk_refused 'no such container'; then
    rec_pass "docker exec on a missing container failed rc=$DK_RC with 'No such container'"
else
    rec_fail "docker exec on a missing container must fail with 'No such container', but $DK_WHY"
fi

log_info "--- B: duplicate name is rejected and the original is untouched"
dk_newname dup
C="$DK_NAME"
if dk_run_loop "$C" "$TOKEN" && dk_wait_status "$C" running 20; then
    dk_inspect "$C" '{{.Id}}'
    id1="$DK_VAL"
    dk_run_loop "$C" "${TOKEN}_second"
    if dk_refused 'conflict|already in use'; then
        rec_pass "duplicate name rejected with a conflict message (rc=$DK_RC)"
    else
        rec_fail "a second docker run with the same name $C must be refused with Conflict/already in use, but $DK_WHY"
    fi
    dk_inspect "$C" '{{.Id}} {{.State.Status}}'
    if [ "$DK_VAL" = "$id1 running" ]; then
        rec_pass "the original container is unchanged and still running"
    else
        rec_fail "original container changed after the rejected duplicate: '$DK_VAL', expected '$id1 running'"
    fi

    log_info "--- C: docker rm of a running container needs -f"
    dk_call 60 rm "$C"
    if ! dk_refused 'running container|container is running|stop the container'; then
        rec_fail "docker rm of a running container without -f must be refused as running, but $DK_WHY"
    else
        dk_inspect "$C" '{{.State.Status}}'
        if [ "$DK_VAL" = "running" ]; then
            rec_pass "docker rm without -f refused for a running container and the container keeps running"
        else
            rec_fail "container state '$DK_VAL' after a refused rm, expected running"
        fi
    fi

    log_info "--- D: docker start on a running container is accepted without a restart"
    dk_inspect "$C" '{{.State.Pid}}'
    pid1="$DK_VAL"
    dk_call 30 start "$C"
    start_rc=$DK_RC
    dk_inspect "$C" '{{.State.Pid}} {{.State.Status}}'
    if [ "$start_rc" -eq 0 ] && [ "$DK_VAL" = "$pid1 running" ]; then
        rec_pass "start on a running container: rc=0, same init pid $pid1"
    else
        rec_fail "start on a running container: rc=$start_rc, state '$DK_VAL', expected rc=0 and '$pid1 running'"
    fi

    log_info "--- E: exec and kill on a stopped container fail"
    dk_call 30 kill "$C"
    dk_wait_status "$C" exited 20
    dk_call 30 exec "$C" true
    if dk_refused 'is not running'; then
        rec_pass "docker exec on a stopped container failed rc=$DK_RC with 'is not running'"
    else
        rec_fail "docker exec on a stopped container must fail with 'is not running', but $DK_WHY"
    fi
    dk_call 30 kill "$C"
    if dk_refused 'is not running'; then
        rec_pass "docker kill on a stopped container failed rc=$DK_RC with 'is not running'"
    else
        rec_fail "docker kill on a stopped container must fail with 'is not running', but $DK_WHY"
    fi
else
    rec_fail "could not start the container for the duplicate/rm/exec cases (rc=$DK_RC)"
fi

log_info "--- F: unavailable image and invalid name create no container"
dk_newname noimg
dk_call 60 run --pull=never --name "$DK_NAME" --label "$DK_LABEL" tk-dk-no-such-image:0 true
if ! dk_refused 'no such image|unable to find image'; then
    rec_fail "docker run of a missing image with --pull=never must fail with No such image, but $DK_WHY"
else
    noimg_rc=$DK_RC
    if ! dk_ps_status -a "$DK_NAME"; then
        rec_fail "missing image: run failed rc=$noimg_rc, but the leftover check could not run: $DK_WHY"
    elif [ -z "$DK_VAL" ]; then
        rec_pass "missing image: run failed rc=$noimg_rc and left no container"
    else
        rec_fail "failed run left a container behind: '$DK_VAL'"
    fi
fi
dk_call 60 run --name 'tk bad name!' --label "$DK_LABEL" "$DK_IMG" true
if dk_refused 'invalid container name'; then
    rec_pass "invalid container name rejected rc=$DK_RC with 'Invalid container name'"
else
    rec_fail "docker run with the name 'tk bad name!' must fail with 'Invalid container name', but $DK_WHY"
fi

log_info "--- G: exit status mapping of docker run"
dk_newname exit7
if dk_call "$DK_CMD_TIMEOUT" run --name "$DK_NAME" --label "$DK_LABEL" "$DK_IMG" sh -c 'exit 7'; then
    rec_fail "run of 'exit 7' returned rc=0"
else
    run_rc=$DK_RC
    dk_inspect "$DK_NAME" '{{.State.ExitCode}}'
    if [ "$run_rc" -eq 7 ] && [ "$DK_VAL" = "7" ]; then
        rec_pass "docker run returned 7 and State.ExitCode is 7"
    else
        rec_fail "docker run rc=$run_rc, State.ExitCode='$DK_VAL', expected 7 and 7"
    fi
fi
dk_newname nocmd
if dk_call "$DK_CMD_TIMEOUT" run --name "$DK_NAME" --label "$DK_LABEL" "$DK_IMG" /tk-no-such-command; then
    rec_fail "run of a missing command returned rc=0"
elif [ "$DK_RC" -eq 127 ]; then
    rec_pass "missing command in the image gives docker run exit status 127 (documented 'not found')"
else
    rec_fail "missing command: docker run rc=$DK_RC, documented exit status is 127 (125 is a daemon error, 126 not executable)"
fi

log_info "--- H: docker stop honours its timeout for a process that ignores SIGTERM"
dk_newname stubborn
C="$DK_NAME"
# No trap: PID 1 of the container ignores SIGTERM, so stop must wait the timeout and then SIGKILL.
if dk_call "$DK_CMD_TIMEOUT" run -d --name "$C" --label "$DK_LABEL" "$DK_IMG" sh -c 'while :; do sleep 1; done' &&
   dk_wait_status "$C" running 20; then
    t0=$(get_monotonic_ms)
    dk_call 60 stop -t 3 "$C"
    stop_rc=$DK_RC
    t1=$(get_monotonic_ms)
    el=$((t1 - t0))
    dk_inspect "$C" '{{.State.Status}} {{.State.ExitCode}}'
    log_info "stubborn stop: rc=$stop_rc elapsed=${el} ms state='$DK_VAL' (timeout 3 s)"
    if [ "$stop_rc" -eq 0 ] && [ "$DK_VAL" = "exited 137" ] && [ "$el" -ge 2800 ] && [ "$el" -le 20000 ]; then
        rec_pass "stop waited the 3 s timeout (${el} ms) and killed the container (exited 137)"
    else
        rec_fail "stop of a SIGTERM-ignoring container: rc=$stop_rc elapsed=${el} ms state='$DK_VAL', expected rc=0, 2800-20000 ms, 'exited 137'"
    fi
else
    rec_fail "could not start the stubborn container (rc=$DK_RC)"
fi


dk_kernel_end "$OUT_DIR"
kern_rc=$?
case "$kern_rc" in
    0) rec_pass "no kernel fault attributed to overlayfs, veth, netfilter, cgroup or the docker tasks during the run" ;;
    1) rec_fail "kernel fault block attributed to the container path during the run, first counted line: $DK_KFAULT_FIRST (see KERNEL-FAULT lines above)" ;;
    *) log_info "kernel fault check not possible, see the warning above" ;;
esac

test_result_finish
