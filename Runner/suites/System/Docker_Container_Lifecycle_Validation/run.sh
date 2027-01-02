#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Docker container lifecycle sanity: run, ps, logs, exec, diff, stop, start, kill, rm with state checks.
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

TESTNAME="Docker_Container_Lifecycle_Validation"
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


TOKEN="TKTOKEN_${DK_RUNID}"
LOOP_OK=0
dk_newname loop
C_LOOP="$DK_NAME"

log_info "--- step 1: docker run -d with a token printing loop, docker ps shows it Up"
if dk_run_loop "$C_LOOP" "$TOKEN"; then
    if dk_wait_status "$C_LOOP" running 20; then
        if ! dk_ps_status "$C_LOOP"; then
            rec_fail "run -d: $C_LOOP is running but the docker ps check could not run: $DK_WHY"
        else
            case "$DK_VAL" in
                Up*) LOOP_OK=1; rec_pass "run -d: $C_LOOP is running and docker ps shows '$DK_VAL'" ;;
                *) rec_fail "docker ps shows '$DK_VAL' for running container $C_LOOP, expected Up..." ;;
            esac
        fi
    else
        rec_fail "run -d: $C_LOOP never reached running, last State.Status '$DK_VAL'"
    fi
else
    rec_fail "docker run -d failed rc=$DK_RC timed_out=$DK_TO"
fi

log_info "--- step 2: one-shot 'true' container is Exited (0) in ps -a and hidden from ps"
dk_newname once
C_ONCE="$DK_NAME"
if dk_call "$DK_CMD_TIMEOUT" run --name "$C_ONCE" --label "$DK_LABEL" "$DK_IMG" sh -c true; then
    if dk_wait_status "$C_ONCE" exited 10; then
        dk_inspect "$C_ONCE" '{{.State.ExitCode}}'
        once_code="$DK_VAL"
        once_all_ok=1
        dk_ps_status -a "$C_ONCE" || { once_all_ok=0; once_all_why="$DK_WHY"; }
        once_all="$DK_VAL"
        once_run_ok=1
        dk_ps_status "$C_ONCE" || { once_run_ok=0; once_run_why="$DK_WHY"; }
        once_run="$DK_VAL"
        log_info "one-shot: ExitCode=$once_code ps -a='$once_all' ps='$once_run'"
        if [ "$once_all_ok" -eq 0 ]; then
            rec_fail "one-shot container: docker ps -a check could not run: $once_all_why"
        else
            case "$once_all" in
                "Exited (0)"*) rec_pass "one-shot container shows '$once_all' in docker ps -a" ;;
                *) rec_fail "docker ps -a shows '$once_all' for the finished one-shot container, expected Exited (0)" ;;
            esac
        fi
        [ "$once_code" = "0" ] || rec_fail "one-shot ExitCode is '$once_code', expected 0"
        if [ "$once_run_ok" -eq 0 ]; then
            rec_fail "one-shot container: docker ps (running only) check could not run: $once_run_why"
        elif [ -z "$once_run" ]; then
            rec_pass "docker ps (running only) hides the exited one-shot container"
        else
            rec_fail "docker ps lists the exited container as '$once_run'"
        fi
    else
        rec_fail "one-shot container did not reach exited, last status '$DK_VAL'"
    fi
else
    rec_fail "docker run of the one-shot container failed rc=$DK_RC timed_out=$DK_TO"
fi

if [ "$LOOP_OK" -eq 1 ]; then
    log_info "--- step 3: docker logs contains the token"
    if dk_logs_have "$C_LOOP" "$TOKEN" 15; then
        rec_pass "docker logs of $C_LOOP contains $TOKEN"
    else
        rec_fail "docker logs of $C_LOOP never contained $TOKEN"
    fi

    log_info "--- step 4: docker exec creates /tmp/marker, docker diff lists it as added"
    if dk_call "$DK_CMD_TIMEOUT" exec "$C_LOOP" sh -c 'touch /tmp/marker'; then
        dk_call 30 diff "$C_LOOP"
        if grep -qx 'A /tmp/marker' "$DK_OUT"; then
            rec_pass "docker diff lists 'A /tmp/marker' after exec"
        else
            rec_fail "docker diff lacks 'A /tmp/marker': $(tr '\n' ' ' <"$DK_OUT" | cut -c1-200)"
        fi
    else
        rec_fail "docker exec touch /tmp/marker failed rc=$DK_RC timed_out=$DK_TO"
    fi

    log_info "--- step 5: docker stop within its timeout ends in State.Status=exited"
    t0=$(get_monotonic_ms)
    if dk_call $((STOP_TIMEOUT + 30)) stop -t "$STOP_TIMEOUT" "$C_LOOP"; then
        t1=$(get_monotonic_ms)
        stop_ms=$((t1 - t0))
        dk_inspect "$C_LOOP" '{{.State.Status}} exit={{.State.ExitCode}}'
        log_info "stop took ${stop_ms} ms (timeout ${STOP_TIMEOUT}s), state '$DK_VAL'"
        case "$DK_VAL" in
            exited*) rec_pass "docker stop ended with '$DK_VAL'" ;;
            *) rec_fail "State after docker stop is '$DK_VAL', expected exited" ;;
        esac
        if [ "$stop_ms" -le $(((STOP_TIMEOUT + 10) * 1000)) ]; then
            rec_pass "docker stop returned in ${stop_ms} ms, within the ${STOP_TIMEOUT}s timeout plus 10 s"
        else
            rec_fail "docker stop took ${stop_ms} ms, beyond the ${STOP_TIMEOUT}s timeout plus 10 s"
        fi
    else
        rec_fail "docker stop failed rc=$DK_RC timed_out=$DK_TO"
    fi

    log_info "--- step 6: start again, docker kill ends with ExitCode 137"
    if dk_call "$DK_CMD_TIMEOUT" start "$C_LOOP" && dk_wait_status "$C_LOOP" running 20; then
        rec_pass "docker start brought $C_LOOP back to running"
        if dk_call 30 kill "$C_LOOP" && dk_wait_status "$C_LOOP" exited 20; then
            dk_inspect "$C_LOOP" '{{.State.ExitCode}}'
            if [ "$DK_VAL" = "137" ]; then
                rec_pass "docker kill ended the container with ExitCode 137"
            else
                rec_fail "ExitCode after docker kill is '$DK_VAL', expected 137 (128+SIGKILL)"
            fi
        else
            rec_fail "docker kill failed or the container did not exit (rc=$DK_RC, status '$DK_VAL')"
        fi
    else
        rec_fail "docker start did not return $C_LOOP to running (rc=$DK_RC, status '$DK_VAL')"
    fi

    log_info "--- step 7: docker rm removes the container from ps -a"
    if dk_call 60 rm "$C_LOOP"; then
        if ! dk_ps_status -a "$C_LOOP"; then
            rec_fail "after docker rm of $C_LOOP the docker ps -a check could not run: $DK_WHY"
        elif [ -z "$DK_VAL" ]; then
            rec_pass "$C_LOOP is gone from docker ps -a after docker rm"
        else
            rec_fail "$C_LOOP still listed after docker rm: '$DK_VAL'"
        fi
        dk_call 30 inspect "$C_LOOP"
        if dk_refused 'no such (container|object)'; then
            rec_pass "docker inspect no longer finds $C_LOOP (rc=$DK_RC, No such container/object)"
        else
            rec_fail "docker inspect of $C_LOOP after docker rm must fail with No such container/object, but $DK_WHY"
        fi
    else
        rec_fail "docker rm failed rc=$DK_RC timed_out=$DK_TO"
    fi
else
    log_info "steps 3-7 not run: the loop container did not start (see step 1 FAIL)"
fi

dk_call 60 rm "$C_ONCE" || true


dk_kernel_end "$OUT_DIR"
kern_rc=$?
case "$kern_rc" in
    0) rec_pass "no kernel fault attributed to overlayfs, veth, netfilter, cgroup or the docker tasks during the run" ;;
    1) rec_fail "kernel fault block attributed to the container path during the run, first counted line: $DK_KFAULT_FIRST (see KERNEL-FAULT lines above)" ;;
    *) log_info "kernel fault check not possible, see the warning above" ;;
esac

test_result_finish
