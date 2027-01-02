#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Docker container control operations: restart, pause/unpause, rename, filesystem persistence, exec status, run options, signals, wait.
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

TESTNAME="Docker_Container_Control_Validation"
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


TOKEN="TKTOKEN_${DK_RUNID}_ctl"

log_info "--- A: docker restart gives the container a new init process, logs persist"
dk_newname restart
C="$DK_NAME"
if dk_run_loop "$C" "$TOKEN" && dk_wait_status "$C" running 20; then
    pid_ok=1
    dk_inspect "$C" '{{.State.Pid}}' || { pid_ok=0; pid_why="before restart: $DK_WHY"; }
    pid_before="$DK_VAL"
    if dk_call $((STOP_TIMEOUT + 30)) restart -t "$STOP_TIMEOUT" "$C" && dk_wait_status "$C" running 20; then
        dk_inspect "$C" '{{.State.Pid}}' || { pid_ok=0; pid_why="after restart: $DK_WHY"; }
        pid_after="$DK_VAL"
        log_info "restart: State.Pid $pid_before -> $pid_after"
        if [ "$pid_ok" -eq 0 ]; then
            rec_fail "docker restart: the init pid could not be read, $pid_why"
        elif [ -n "$pid_before" ] && [ "$pid_before" != "0" ] && [ -n "$pid_after" ] && [ "$pid_after" != "0" ] &&
             [ "$pid_after" != "$pid_before" ]; then
            rec_pass "docker restart: running again with a new init pid ($pid_before -> $pid_after)"
        else
            rec_fail "docker restart did not start a new init process (pid $pid_before -> $pid_after)"
        fi
        if dk_logs_have "$C" "$TOKEN" 15; then
            rec_pass "logs of $C still contain $TOKEN after restart"
        else
            rec_fail "logs of $C lost $TOKEN across restart"
        fi
    else
        rec_fail "docker restart failed or $C not running afterwards (rc=$DK_RC, status '$DK_VAL')"
    fi
else
    rec_fail "could not start container for the restart case (rc=$DK_RC)"
fi

log_info "--- B: docker pause freezes output, unpause resumes it"
dk_newname pause
C="$DK_NAME"
if dk_run_loop "$C" "$TOKEN" && dk_wait_status "$C" running 20 && dk_logs_have "$C" "$TOKEN" 15; then
    if dk_call 30 pause "$C"; then
        dk_inspect "$C" '{{.State.Status}}' || DK_VAL="<$DK_WHY>"
        pause_state="$DK_VAL"
        dk_ps_status "$C" || DK_VAL="<docker ps failed: $DK_WHY>"
        pause_ps="$DK_VAL"
        logs_ok=1
        dk_log_count "$C" "$TOKEN" || { logs_ok=0; logs_why="$DK_WHY"; }
        n1="$DK_VAL"
        sleep 3
        if [ "$logs_ok" -eq 1 ]; then
            dk_log_count "$C" "$TOKEN" || { logs_ok=0; logs_why="$DK_WHY"; }
        fi
        n2="$DK_VAL"
        log_info "paused: State.Status='$pause_state' ps='$pause_ps' log lines $n1 -> $n2 over 3 s"
        [ "$pause_state" = "paused" ] || rec_fail "State.Status after pause is '$pause_state', expected paused"
        case "$pause_ps" in
            *Paused*) rec_pass "docker ps reports '$pause_ps' for the paused container" ;;
            *) rec_fail "docker ps shows '$pause_ps' for a paused container, expected (Paused)" ;;
        esac
        if [ "$logs_ok" -eq 0 ]; then
            rec_fail "pause freeze check: the paused container's output could not be read, $logs_why"
        elif [ "$n2" -le $((n1 + 1)) ]; then
            rec_pass "paused container produced no new output in 3 s ($n1 -> $n2 lines, 1 line of tolerance for one in-flight write)"
        else
            rec_fail "paused container kept printing: $n1 -> $n2 lines in 3 s"
        fi
        if dk_call 30 unpause "$C" && dk_wait_status "$C" running 10; then
            sleep 3
            if [ "$logs_ok" -eq 0 ]; then
                rec_fail "unpause resume check not judged: no paused line count to compare ($logs_why)"
            elif ! dk_log_count "$C" "$TOKEN"; then
                rec_fail "unpause resume check: the output could not be read, $DK_WHY"
            else
                n3="$DK_VAL"
                log_info "unpaused: log lines $n2 -> $n3 over 3 s"
                if [ "$n3" -gt "$n2" ]; then
                    rec_pass "output resumed after unpause ($n2 -> $n3 lines)"
                else
                    rec_fail "no new output 3 s after unpause ($n2 -> $n3 lines)"
                fi
            fi
        else
            rec_fail "docker unpause failed or container not running (rc=$DK_RC, status '$DK_VAL')"
        fi
    else
        rec_fail "docker pause failed rc=$DK_RC timed_out=$DK_TO"
    fi
else
    rec_fail "could not start container for the pause case"
fi

log_info "--- C: docker rename"
dk_newname rename
C="$DK_NAME"
dk_newname renamed
C2="$DK_NAME"
if dk_run_loop "$C" "$TOKEN" && dk_call 30 inspect -f '{{.Id}}' "$C"; then
    dk_val
    id_before="$DK_VAL"
    if dk_call 30 rename "$C" "$C2"; then
        if ! dk_inspect "$C2" '{{.Id}}'; then
            rec_fail "after rename the new name $C2 does not resolve: $DK_WHY"
        elif [ -n "$id_before" ] && [ "$DK_VAL" = "$id_before" ]; then
            rec_pass "docker rename: $C2 resolves to the same container id"
        else
            rec_fail "after rename $C2 has id '$DK_VAL', expected '$id_before'"
        fi
        dk_call 30 inspect "$C"
        if dk_refused 'no such (container|object)'; then
            rec_pass "old name $C no longer resolves after rename (No such container/object)"
        else
            rec_fail "docker inspect of the old name $C after rename must fail with No such container/object, but $DK_WHY"
        fi
    else
        rec_fail "docker rename failed rc=$DK_RC"
    fi
else
    rec_fail "could not start container for the rename case"
fi

log_info "--- D: container filesystem persists across stop/start and is private to the container"
dk_newname persist
C="$DK_NAME"
dk_newname fresh
CF="$DK_NAME"
if dk_run_loop "$C" "$TOKEN" && dk_wait_status "$C" running 20 &&
   dk_call "$DK_CMD_TIMEOUT" exec "$C" sh -c 'touch /tmp/persist'; then
    if dk_call $((STOP_TIMEOUT + 30)) stop -t "$STOP_TIMEOUT" "$C" && dk_call "$DK_CMD_TIMEOUT" start "$C" &&
       dk_wait_status "$C" running 20; then
        if dk_call "$DK_CMD_TIMEOUT" exec "$C" sh -c 'ls /tmp/persist'; then
            rec_pass "/tmp/persist survived stop/start of $C"
        else
            rec_fail "/tmp/persist lost across stop/start (exec rc=$DK_RC)"
        fi
    else
        rec_fail "stop/start of $C failed (rc=$DK_RC, status '$DK_VAL')"
    fi
    if dk_run_loop "$CF" "$TOKEN" && dk_wait_status "$CF" running 20; then
        dk_call "$DK_CMD_TIMEOUT" exec "$CF" sh -c 'ls /tmp/persist'
        if [ "$DK_RC" -eq 0 ]; then
            rec_fail "a second container from the same image sees /tmp/persist: filesystems are not isolated"
        elif { [ "$DK_RC" -eq 1 ] || [ "$DK_RC" -eq 2 ]; } && dk_refused 'no such file'; then
            rec_pass "a second container from the same image does not see /tmp/persist (ls rc=$DK_RC, No such file)"
        else
            dk_refused 'no such file' || true
            rec_fail "isolation check: ls /tmp/persist in $CF must fail with ls status 1 or 2 and No such file, but rc=$DK_RC: ${DK_WHY:-wrong status}"
        fi
    else
        rec_fail "could not start the second container (rc=$DK_RC)"
    fi
else
    rec_fail "could not prepare the persistence case (rc=$DK_RC)"
fi

log_info "--- E: exec propagates stdout and the exit status"
if dk_call "$DK_CMD_TIMEOUT" exec "$C" sh -c 'echo tkexec-out; exit 7'; then
    rec_fail "docker exec of 'exit 7' returned rc=0"
else
    if [ "$DK_RC" -eq 7 ] && grep -qx tkexec-out "$DK_OUT"; then
        rec_pass "docker exec returned the command's status 7 and its stdout"
    else
        rec_fail "docker exec returned rc=$DK_RC (expected 7) or lost stdout: $(sed -n '1p' "$DK_OUT")"
    fi
fi

log_info "--- F: run options -e and -w reach the process"
dk_newname opts
if dk_call "$DK_CMD_TIMEOUT" run --rm --name "$DK_NAME" --label "$DK_LABEL" -e TKVAR=tkenv-ok -w /tmp "$DK_IMG" sh -c "echo \"\$TKVAR\"; pwd"; then
    tr -d '\r' <"$DK_OUT" >"$OUT_DIR/opts.out"
    if [ "$(sed -n '1p' "$OUT_DIR/opts.out")" = "tkenv-ok" ] && [ "$(sed -n '2p' "$OUT_DIR/opts.out")" = "/tmp" ]; then
        rec_pass "-e TKVAR and -w /tmp visible in the container (tkenv-ok, /tmp)"
    else
        rec_fail "run -e/-w output '$(tr '\n' ' ' <"$OUT_DIR/opts.out")', expected 'tkenv-ok /tmp'"
    fi
else
    rec_fail "docker run -e -w failed rc=$DK_RC timed_out=$DK_TO"
fi

log_info "--- G: docker kill -s TERM is delivered (container traps it and exits 0)"
dk_newname sigterm
C="$DK_NAME"
if dk_run_loop "$C" "$TOKEN" && dk_wait_status "$C" running 20 && dk_call 30 kill -s TERM "$C"; then
    if dk_wait_status "$C" exited 15; then
        dk_inspect "$C" '{{.State.ExitCode}}'
        if [ "$DK_VAL" = "0" ]; then
            rec_pass "SIGTERM delivered: the trap ran and the container exited 0"
        else
            rec_fail "container exited with $DK_VAL after kill -s TERM, expected 0 from its TERM trap"
        fi
    else
        rec_fail "container did not exit within 15 s of SIGTERM (status '$DK_VAL')"
    fi
else
    rec_fail "could not start or signal the container for the TERM case (rc=$DK_RC)"
fi

log_info "--- H: docker wait returns the exit code"
dk_newname wait
C="$DK_NAME"
if dk_call "$DK_CMD_TIMEOUT" run -d --name "$C" --label "$DK_LABEL" "$DK_IMG" sh -c 'sleep 2; exit 3'; then
    if dk_call 60 wait "$C"; then
        dk_val
        if [ "$DK_VAL" = "3" ]; then
            rec_pass "docker wait printed exit code 3"
        else
            rec_fail "docker wait printed '$DK_VAL', expected 3"
        fi
    else
        rec_fail "docker wait failed or timed out rc=$DK_RC timed_out=$DK_TO"
    fi
else
    rec_fail "docker run -d for the wait case failed rc=$DK_RC"
fi


dk_kernel_end "$OUT_DIR"
kern_rc=$?
case "$kern_rc" in
    0) rec_pass "no kernel fault attributed to overlayfs, veth, netfilter, cgroup or the docker tasks during the run" ;;
    1) rec_fail "kernel fault block attributed to the container path during the run, first counted line: $DK_KFAULT_FIRST (see KERNEL-FAULT lines above)" ;;
    *) log_info "kernel fault check not possible, see the warning above" ;;
esac

test_result_finish
