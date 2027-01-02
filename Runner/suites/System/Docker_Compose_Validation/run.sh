#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Docker Compose sanity: two-service project (web service with a named volume: busybox httpd, nc -l or the DUT python3 responder, client fetching by service name) up, fetch, restart with volume data kept, down -v with nothing left.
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

TESTNAME="Docker_Compose_Validation"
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


TOKEN="TKTOK_${DCP_RUNID}_main"
dcp_project_new main || test_result_finish FAIL "cannot create the project directory under $OUT_DIR"
P=$DCP_PROJ
D=$DCP_DIR
dcp_write_compose "$D" "$TOKEN"
log_info "project $P, token $TOKEN"
dcp_show_compose "$D"

log_info "--- step 1: compose file validation"
if dcp_run 60 dcp_cx "$P" "$D" config -q; then
    test_result_record PASS "compose config -q accepts the project file"
else
    test_result_record FAIL "compose config -q rejected the project file (rc=$DCP_RC)"
fi
if dcp_run 60 dcp_cx "$P" "$D" config --services &&
   tr -d '\r' <"$DCP_OUT" | grep -qx web && tr -d '\r' <"$DCP_OUT" | grep -qx client; then
    test_result_record PASS "compose config --services lists web and client"
else
    test_result_record FAIL "compose config --services does not list both web and client (rc=$DCP_RC)"
fi

log_info "--- step 2: up -d, both services running"
if ! dcp_up "$P" "$D" "$UP_TIMEOUT"; then
    dcp_fatal "$P" "$D" "compose up -d failed (rc=$DCP_RC timed_out=$DCP_TO)"
fi
test_result_record PASS "compose up -d returned 0"
for svc in web client; do
    if dcp_wait_running "$P" "$svc" 30; then
        test_result_record PASS "service $svc is Up in docker ps ('$DCP_VAL')"
    else
        dcp_fatal "$P" "$D" "service $svc is not Up after compose up -d, docker ps shows '$DCP_VAL'"
    fi
    if dcp_ps_lists "$P" "$D" "$svc"; then
        test_result_record PASS "compose ps lists $svc as running"
    else
        test_result_record FAIL "compose ps does not list $svc as Up/running"
    fi
done
dcp_cid "$P" web
WEB1=$DCP_CID
dcp_inspect "$WEB1" '{{range .Mounts}}{{.Type}}:{{.Name}}:{{.Destination}} {{end}}'
case "$DCP_VAL" in
    *"volume:${P}_wwwdata:/www"*) test_result_record PASS "web mounts the named volume ${P}_wwwdata at /www ($DCP_VAL)" ;;
    *) test_result_record FAIL "web mounts '$DCP_VAL', expected volume:${P}_wwwdata:/www" ;;
esac

log_info "--- step 3: client fetches the token from web by service name"
if dcp_fetch "$P" "$D" web 30 "$TOKEN"; then
    test_result_record PASS "client fetched http://web:$DCP_PORT/token = $TOKEN over the project network ($DCP_FETCH_TRIES tries)"
else
    dcp_fatal "$P" "$D" "client could not fetch the token from http://web:$DCP_PORT/token by service name"
fi

log_info "--- step 4: restart keeps the volume data"
if ! dcp_run 60 dcp_cx "$P" "$D" exec -T web busybox sh -c 'echo persist > /www/marker'; then
    dcp_fatal "$P" "$D" "cannot write the marker file into the web volume (rc=$DCP_RC)"
fi
dcp_inspect "$WEB1" '{{.State.StartedAt}}'
START1=$DCP_VAL
if ! dcp_run "$UP_TIMEOUT" dcp_cx "$P" "$D" restart; then
    dcp_fatal "$P" "$D" "compose restart failed (rc=$DCP_RC timed_out=$DCP_TO)"
fi
for svc in web client; do
    dcp_wait_running "$P" "$svc" 30 || dcp_fatal "$P" "$D" "service $svc is not Up after compose restart ('$DCP_VAL')"
done
dcp_cid "$P" web
dcp_inspect "$DCP_CID" '{{.State.StartedAt}}'
START2=$DCP_VAL
log_info "web container $WEB1 -> $DCP_CID, StartedAt '$START1' -> '$START2'"
if [ "$START1" != "$START2" ]; then
    test_result_record PASS "restart restarted the web container (StartedAt changed)"
else
    test_result_record FAIL "StartedAt of web did not change over compose restart: '$START1'"
fi
if dcp_fetch "$P" "$D" web 30 "$TOKEN"; then
    test_result_record PASS "token still served after restart"
else
    test_result_record FAIL "token $TOKEN not served after restart"
fi
if dcp_fetch "$P" "$D" web 30 persist marker; then
    test_result_record PASS "marker written into the volume before restart is still served"
else
    test_result_record FAIL "volume marker lost over compose restart"
fi

log_info "--- step 5: down -v removes containers, network and volume"
if dcp_down "$P" "$D"; then
    test_result_record PASS "compose down -v returned 0"
else
    test_result_record FAIL "compose down -v failed (rc=$DCP_RC timed_out=$DCP_TO)"
fi
if dcp_counts "$P"; then
    log_info "after down -v: containers=$DCP_NC networks=$DCP_NN volumes=$DCP_NV"
    if [ "$DCP_NC" -eq 0 ] && [ "$DCP_NN" -eq 0 ] && [ "$DCP_NV" -eq 0 ]; then
        test_result_record PASS "down -v left no container, network or volume of project $P"
    else
        test_result_record FAIL "down -v left $DCP_NC container(s), $DCP_NN network(s), $DCP_NV volume(s) of project $P"
    fi
else
    test_result_record FAIL "docker could not list the resources of project $P after down"
fi
if dcp_quiet 30 docker volume inspect "${P}_wwwdata"; then
    test_result_record FAIL "volume ${P}_wwwdata still exists after down -v"
else
    test_result_record PASS "volume ${P}_wwwdata is gone after down -v"
fi

dcp_kernel_verdict "$OUT_DIR"

test_result_finish
