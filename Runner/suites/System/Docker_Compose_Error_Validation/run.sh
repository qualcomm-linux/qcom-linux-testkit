#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Docker Compose error and boundary paths: invalid file, unknown service, missing compose file, missing executable, failing service exit code, exec into a stopped service, repeated up and repeated down.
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

TESTNAME="Docker_Compose_Error_Validation"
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

ensure_reasonable_clock || log_warn "system clock could not be seeded (RTC and kernel build time unusable), log timestamps may be wrong; durations are monotonic"
wait_for_time_sync || true

log_info "=== $TESTNAME ==="
log_info "target: $(uname -srm 2>/dev/null), run id $DCP_RUNID"
log_info "parameters: image='${IMAGE:-<local busybox build>}' require_compose=$REQUIRE_COMPOSE pull_timeout=$PULL_TIMEOUT up_timeout=$UP_TIMEOUT out_dir=$OUT_DIR"

dcp_setup_out "$OUT_DIR" || test_result_finish FAIL "cannot create evidence directory $OUT_DIR"
dcp_boot "$REQUIRE_COMPOSE" "$IMAGE" "$PULL_TIMEOUT"
log_info "image under test: $DCP_IMG (built locally: $DCP_IMG_BUILT)"
dcp_kernel_begin


count_zero() {
    if dcp_counts "$1" && [ "$DCP_NC" -eq 0 ] && [ "$DCP_NN" -eq 0 ] && [ "$DCP_NV" -eq 0 ]; then
        test_result_record PASS "$2: project $1 has no container, network or volume"
    else
        test_result_record FAIL "$2: project $1 left containers=$DCP_NC networks=$DCP_NN volumes=$DCP_NV"
    fi
}

log_info "--- case 1: invalid YAML"
dcp_project_new bad
P=$DCP_PROJ
D=$DCP_DIR
printf 'services:\n  web:\n    image: [unclosed\n   command: x: y\n' >"$D/docker-compose.yml"
RE_YAML='failed to parse|yaml:|did not find expected|while parsing|mapping values'
for sub in "config -q" "up -d"; do
    # shellcheck disable=SC2086  # $sub is two compose words by design
    dcp_expect_reject 60 "$RE_YAML" dcp_cx "$P" "$D" $sub
    case $? in
        0) test_result_record PASS "compose $sub rejects a malformed file (rc=$DCP_RC): $DCP_MATCH" ;;
        1) test_result_record FAIL "compose $sub accepted a malformed file" ;;
        *) test_result_record FAIL "compose $sub on a malformed file: $DCP_WHY" ;;
    esac
done
count_zero "$P" "malformed file"

log_info "--- case 2: no compose file"
dcp_project_new nofile
P=$DCP_PROJ
D=$DCP_DIR
# the cause must name the compose file itself (compose v2: 'compose file
# "<dir>/docker-compose.yml" is invalid: open ...: no such file or directory';
# v1 with -f: "No such file or directory: '<dir>/docker-compose.yml'"; v1
# without -f: "Can't find a suitable configuration file"), not any 'not found'
dcp_expect_reject 60 'docker-compose\.yml.*(no such file or directory|not found|does not exist)|no such file or directory.*docker-compose\.yml|can.t find a suitable configuration file' dcp_cx "$P" "$D" up -d
case $? in
    0) test_result_record PASS "compose up -d without a compose file fails (rc=$DCP_RC): $DCP_MATCH" ;;
    1) test_result_record FAIL "compose up -d succeeded without a compose file" ;;
    *) test_result_record FAIL "compose up -d without a compose file: $DCP_WHY" ;;
esac

log_info "--- case 3: service whose executable does not exist"
dcp_project_new noexe
P=$DCP_PROJ
D=$DCP_DIR
cat >"$D/docker-compose.yml" <<YAML
services:
  broken:
    image: $DCP_IMG
    command: ["/nonexistent-tk"]
YAML
# the cause must name the missing executable (runc: 'exec: "/nonexistent-tk":
# stat /nonexistent-tk: no such file or directory'), not any container init
# or daemon-side error
dcp_expect_reject "$UP_TIMEOUT" '/nonexistent-tk.*(no such file or directory|not found)|executable file not found' dcp_cx "$P" "$D" up -d
case $? in
    0) test_result_record PASS "compose up -d reports the missing executable (rc=$DCP_RC): $DCP_MATCH" ;;
    1) test_result_record FAIL "compose up -d reported success for a service whose executable does not exist" ;;
    *) test_result_record FAIL "compose up -d of a service whose executable does not exist: $DCP_WHY" ;;
esac
dcp_down "$P" "$D" || test_result_record FAIL "compose down -v after the failed up returned rc=$DCP_RC"
count_zero "$P" "missing executable"

log_info "--- case 4: failing service next to a healthy one"
dcp_project_new mix
P=$DCP_PROJ
D=$DCP_DIR
cat >"$D/docker-compose.yml" <<YAML
services:
  ok:
    image: $DCP_IMG
    init: true
    stop_grace_period: 5s
    command: ["busybox","sh","-c","while :; do sleep 1; done"]
  bad:
    image: $DCP_IMG
    command: ["busybox","sh","-c","exit 3"]
YAML
dcp_expect_reject "$UP_TIMEOUT" 'no such service' dcp_cx "$P" "$D" up -d nosuch
case $? in
    0) test_result_record PASS "compose up -d of an undefined service fails (rc=$DCP_RC): $DCP_MATCH" ;;
    1) test_result_record FAIL "compose up -d of an undefined service succeeded" ;;
    *) test_result_record FAIL "compose up -d of an undefined service: $DCP_WHY" ;;
esac
if ! dcp_counts "$P"; then
    test_result_record FAIL "container count after the rejected up failed: docker listing rc=$DCP_RC timed_out=$DCP_TO"
elif [ "$DCP_NC" -eq 0 ]; then
    test_result_record PASS "the rejected up created no container"
else
    test_result_record FAIL "the rejected up of an undefined service created $DCP_NC container(s)"
fi
if ! dcp_up "$P" "$D" "$UP_TIMEOUT"; then
    dcp_fatal "$P" "$D" "compose up -d of the ok+bad project failed (rc=$DCP_RC); a service that exits must not fail a detached up"
fi
test_result_record PASS "compose up -d returned 0 although service bad exits"
dcp_wait_running "$P" ok 30 || dcp_fatal "$P" "$D" "service ok not Up ('$DCP_VAL')"
test_result_record PASS "service ok is Up next to the failed service"
if dcp_wait_status "$P" bad exited 30; then
    dcp_cid "$P" bad
    dcp_inspect "$DCP_CID" '{{.State.ExitCode}}'
    if [ "$DCP_VAL" = "3" ]; then
        test_result_record PASS "service bad exited with its own exit code 3"
    else
        test_result_record FAIL "service bad exit code is '$DCP_VAL', expected 3"
    fi
else
    test_result_record FAIL "service bad did not reach exited ('$DCP_VAL')"
fi
if dcp_run 60 dcp_cx "$P" "$D" ps -a && tr -d '\r' <"$DCP_OUT" | grep -E "${P}[-_]bad[-_][0-9]+" | grep -Eqi 'exit'; then
    test_result_record PASS "compose ps -a shows service bad as exited"
else
    test_result_record FAIL "compose ps -a does not show service bad as exited"
fi
dcp_expect_reject 60 'is not running|no container found' dcp_cx "$P" "$D" exec -T bad busybox true
case $? in
    0) test_result_record PASS "compose exec into the exited service bad fails (rc=$DCP_RC): $DCP_MATCH" ;;
    1) test_result_record FAIL "compose exec into the exited service bad succeeded" ;;
    *) test_result_record FAIL "compose exec into the exited service bad: $DCP_WHY" ;;
esac
dcp_cid "$P" ok
OK1=$DCP_CID
if dcp_up "$P" "$D" "$UP_TIMEOUT"; then
    dcp_cid "$P" ok
    if [ "$DCP_CID" = "$OK1" ]; then
        test_result_record PASS "a second compose up -d keeps the running container $OK1 (idempotent)"
    else
        test_result_record FAIL "a second compose up -d recreated ok ($OK1 -> $DCP_CID) although nothing changed"
    fi
else
    test_result_record FAIL "a second compose up -d failed (rc=$DCP_RC)"
fi
if dcp_down "$P" "$D"; then
    test_result_record PASS "compose down -v returned 0"
else
    test_result_record FAIL "compose down -v failed (rc=$DCP_RC)"
fi
count_zero "$P" "after down -v"
if dcp_down "$P" "$D"; then
    test_result_record PASS "a repeated compose down -v on an already removed project returns 0"
else
    test_result_record FAIL "a repeated compose down -v failed (rc=$DCP_RC): $(sed -n '1p' "$DCP_OUT")"
fi

dcp_kernel_verdict "$OUT_DIR"

test_result_finish
