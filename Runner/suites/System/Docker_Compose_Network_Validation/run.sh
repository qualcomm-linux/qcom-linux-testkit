#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Docker Compose project networking: default bridge network, name resolution by service name and alias, IP reachability, resolv.conf of the embedded DNS, per-project name isolation and teardown of one project without disturbing another.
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

TESTNAME="Docker_Compose_Network_Validation"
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


T1="TKTOK_${DCP_RUNID}_n1"
T2="TKTOK_${DCP_RUNID}_n2"
dcp_project_new net || test_result_finish FAIL "cannot create the project directory under $OUT_DIR"
P1=$DCP_PROJ
D1=$DCP_DIR
dcp_project_new net || test_result_finish FAIL "cannot create the project directory under $OUT_DIR"
P2=$DCP_PROJ
D2=$DCP_DIR
dcp_write_compose "$D1" "$T1" site
dcp_write_compose "$D2" "$T2"
log_info "project A $P1 token $T1 (web has alias 'site'), project B $P2 token $T2, both services named web and client"

up_project() {
    if ! dcp_up "$1" "$2" "$UP_TIMEOUT"; then
        dcp_fatal "$1" "$2" "compose up -d of $1 failed (rc=$DCP_RC timed_out=$DCP_TO)"
    fi
    for upp_s in web client; do
        dcp_wait_running "$1" "$upp_s" 30 || dcp_fatal "$1" "$2" "service $upp_s of $1 not Up ('$DCP_VAL')"
    done
}

log_info "--- project A: network object and name resolution"
up_project "$P1" "$D1"
if dcp_run 30 docker network inspect -f '{{.Driver}} {{len .Containers}}' "${P1}_default"; then
    NETINFO=$(tr -d '\r' <"$DCP_OUT" | sed -n '1p')
    if [ "$NETINFO" = "bridge 2" ]; then
        test_result_record PASS "network ${P1}_default is a bridge with the 2 project containers attached"
    else
        test_result_record FAIL "network ${P1}_default reports '$NETINFO', expected 'bridge 2'"
    fi
else
    test_result_record FAIL "default network ${P1}_default does not exist (rc=$DCP_RC)"
fi
for host in web site; do
    if dcp_fetch "$P1" "$D1" "$host" 30 "$T1"; then
        test_result_record PASS "client resolves '$host' and fetches $T1"
    else
        test_result_record FAIL "client cannot fetch $T1 through the name '$host'"
    fi
done
dcp_cid "$P1" web
dcp_inspect "$DCP_CID" '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}'
WEBIP=$(printf '%s\n' "$DCP_VAL" | awk '{ print $1 }')
case "$WEBIP" in
    [0-9]*.[0-9]*.[0-9]*.[0-9]*)
        if dcp_fetch "$P1" "$D1" "$WEBIP" 15 "$T1"; then
            test_result_record PASS "client reaches web by its address $WEBIP, same token"
        else
            test_result_record FAIL "client cannot reach web at $WEBIP"
        fi
        ;;
    *) test_result_record FAIL "web has no IPv4 address on the project network ('$DCP_VAL')" ;;
esac
if dcp_run 30 dcp_cx "$P1" "$D1" exec -T client busybox cat /etc/resolv.conf &&
   tr -d '\r' <"$DCP_OUT" | grep -q '^nameserver 127\.0\.0\.11'; then
    test_result_record PASS "client resolv.conf points at the embedded DNS 127.0.0.11"
else
    test_result_record FAIL "client resolv.conf lacks 'nameserver 127.0.0.11' (rc=$DCP_RC)"
fi
if dcp_run 30 dcp_cx "$P1" "$D1" exec -T client busybox wget -q -T 3 -O - "http://tk-nosuch.invalid:$DCP_PORT/token"; then
    test_result_record FAIL "a name that cannot exist (.invalid) was resolved and served: $(sed -n '1p' "$DCP_OUT")"
else
    test_result_record PASS "an unknown name is rejected (rc=$DCP_RC)"
fi

log_info "--- project B with the same service names: names resolve per project"
up_project "$P2" "$D2"
if dcp_fetch "$P2" "$D2" web 30 "$T2"; then
    test_result_record PASS "client of B resolves its own web to $T2"
else
    test_result_record FAIL "client of B does not get $T2 from web"
fi
if dcp_fetch "$P1" "$D1" web 15 "$T1"; then
    test_result_record PASS "client of A still resolves web to $T1 while B runs, no cross-project answer"
else
    test_result_record FAIL "client of A lost $T1 while project B runs"
fi
if dcp_fetch "$P2" "$D2" site 6 "$T1"; then
    test_result_record FAIL "client of B reached A's alias 'site' and got $T1"
else
    test_result_record PASS "alias 'site' of A is not resolvable from B"
fi

log_info "--- teardown of A leaves B running"
dcp_down "$P1" "$D1" || test_result_record FAIL "compose down -v of A failed (rc=$DCP_RC)"
dcp_counts "$P1"
if [ "$DCP_NC" -eq 0 ] && [ "$DCP_NN" -eq 0 ] && [ "$DCP_NV" -eq 0 ]; then
    test_result_record PASS "project A has no container, network or volume after down -v"
else
    test_result_record FAIL "project A left $DCP_NC container(s), $DCP_NN network(s), $DCP_NV volume(s)"
fi
dcp_counts "$P2"
if [ "$DCP_NC" -eq 2 ] && [ "$DCP_NN" -eq 1 ] && dcp_fetch "$P2" "$D2" web 15 "$T2"; then
    test_result_record PASS "project B kept its 2 containers and network and still serves $T2"
else
    test_result_record FAIL "project B disturbed by the teardown of A: containers=$DCP_NC networks=$DCP_NN"
fi
dcp_down "$P2" "$D2" || test_result_record FAIL "compose down -v of B failed (rc=$DCP_RC)"
dcp_counts "$P2"
if [ "$DCP_NC" -eq 0 ] && [ "$DCP_NN" -eq 0 ] && [ "$DCP_NV" -eq 0 ]; then
    test_result_record PASS "project B has nothing left after down -v"
else
    test_result_record FAIL "project B left $DCP_NC container(s), $DCP_NN network(s), $DCP_NV volume(s)"
fi

dcp_kernel_verdict "$OUT_DIR"

test_result_finish
