#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Docker Compose named-volume persistence: data survives container recreation, stop/start and down without -v, is not overwritten by a changed configuration and is removed only by down -v.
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

TESTNAME="Docker_Compose_Volume_Validation"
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


T1="TKTOK_${DCP_RUNID}_v1"
T2="TKTOK_${DCP_RUNID}_v2"
dcp_project_new vol || test_result_finish FAIL "cannot create the project directory under $OUT_DIR"
P=$DCP_PROJ
D=$DCP_DIR
dcp_write_compose "$D" "$T1"
log_info "project $P, first token $T1, token of the changed configuration $T2"

bring_up() {
    if ! dcp_up "$P" "$D" "$UP_TIMEOUT"; then
        dcp_fatal "$P" "$D" "$1: compose up -d failed (rc=$DCP_RC timed_out=$DCP_TO)"
    fi
    for bu_s in web client; do
        dcp_wait_running "$P" "$bu_s" 30 || dcp_fatal "$P" "$D" "$1: service $bu_s not Up ('$DCP_VAL')"
    done
}

log_info "--- phase 1: first start writes the token into the volume"
bring_up "first start"
dcp_fetch "$P" "$D" web 30 "$T1" || dcp_fatal "$P" "$D" "first start: token $T1 not served"
test_result_record PASS "first start serves $T1"
dcp_run 60 dcp_cx "$P" "$D" exec -T web busybox sh -c 'echo vol-data > /www/marker; echo layer > /tmp/outside' ||
    dcp_fatal "$P" "$D" "cannot write the marker (volume) and the layer file (container) rc=$DCP_RC"
dcp_cid "$P" web
OLD=$DCP_CID

log_info "--- phase 2: remove only the web container, keep the volume, recreate with a changed token"
if dcp_run 120 dcp_cx "$P" "$D" rm -s -f web; then
    test_result_record PASS "compose rm -s -f web returned 0"
else
    test_result_record FAIL "compose rm -s -f web failed (rc=$DCP_RC)"
fi
dcp_cid "$P" web
if [ -z "$DCP_CID" ]; then
    test_result_record PASS "web container $OLD is gone after rm"
else
    test_result_record FAIL "web container still exists after rm: $DCP_CID"
fi
if dcp_run 30 docker volume inspect "${P}_wwwdata"; then
    test_result_record PASS "volume ${P}_wwwdata survived removal of its container"
else
    test_result_record FAIL "volume ${P}_wwwdata disappeared with the container (rc=$DCP_RC)"
fi
dcp_write_compose "$D" "$T2"
bring_up "recreate"
dcp_cid "$P" web
NEW=$DCP_CID
if [ -n "$NEW" ] && [ "$NEW" != "$OLD" ]; then
    test_result_record PASS "web was recreated ($OLD -> $NEW)"
else
    test_result_record FAIL "web container id did not change over rm and up ($OLD -> $NEW)"
fi
if dcp_fetch "$P" "$D" web 30 "$T1"; then
    test_result_record PASS "recreated web serves the old token $T1 from the volume, not the new configuration's $T2"
else
    test_result_record FAIL "recreated web does not serve $T1 from the volume"
fi
if dcp_fetch "$P" "$D" web 15 vol-data marker; then
    test_result_record PASS "marker file in the volume survived recreation"
else
    test_result_record FAIL "volume marker lost over container recreation"
fi
if dcp_run 30 dcp_cx "$P" "$D" exec -T web busybox test -e /tmp/outside; then
    test_result_record FAIL "file /tmp/outside written to the old container layer exists in the new container, so it was not recreated"
elif [ "$DCP_RC" -eq 1 ] && [ "$DCP_TO" -eq 0 ]; then
    test_result_record PASS "container-layer file is gone in the recreated container (test -e rc=1), only the volume carries data"
else
    test_result_record FAIL "exec test -e /tmp/outside in the recreated container did not run (rc=$DCP_RC timed_out=$DCP_TO, want rc=1): $(tr -d '\r' <"$DCP_OUT" | sed -n '1p')"
fi

log_info "--- phase 3: stop and start keep the volume and the project network"
if dcp_run "$UP_TIMEOUT" dcp_cx "$P" "$D" stop; then
    test_result_record PASS "compose stop returned 0"
else
    test_result_record FAIL "compose stop failed (rc=$DCP_RC timed_out=$DCP_TO)"
fi
for s in web client; do
    if dcp_wait_status "$P" "$s" exited 20; then
        test_result_record PASS "service $s exited after stop"
    else
        test_result_record FAIL "service $s did not exit after stop ('$DCP_VAL')"
    fi
done
dcp_counts "$P"
log_info "while stopped: containers=$DCP_NC networks=$DCP_NN volumes=$DCP_NV"
if [ "$DCP_NC" -eq 2 ] && [ "$DCP_NV" -eq 1 ]; then
    test_result_record PASS "stopped project keeps its 2 containers and its volume"
else
    test_result_record FAIL "stopped project has $DCP_NC container(s) and $DCP_NV volume(s), expected 2 and 1"
fi
if dcp_run "$UP_TIMEOUT" dcp_cx "$P" "$D" start; then
    test_result_record PASS "compose start returned 0"
else
    test_result_record FAIL "compose start failed (rc=$DCP_RC timed_out=$DCP_TO)"
fi
dcp_wait_running "$P" web 30 || test_result_record FAIL "web not Up after start ('$DCP_VAL')"
if dcp_fetch "$P" "$D" web 30 "$T1"; then
    test_result_record PASS "token $T1 served after stop and start"
else
    test_result_record FAIL "token $T1 not served after stop and start"
fi

log_info "--- phase 4: down without -v removes containers and network but keeps the volume"
if dcp_run 120 dcp_cx "$P" "$D" down; then
    test_result_record PASS "compose down returned 0"
else
    test_result_record FAIL "compose down failed (rc=$DCP_RC timed_out=$DCP_TO)"
fi
dcp_counts "$P"
log_info "after down: containers=$DCP_NC networks=$DCP_NN volumes=$DCP_NV"
if [ "$DCP_NC" -eq 0 ] && [ "$DCP_NN" -eq 0 ] && [ "$DCP_NV" -eq 1 ]; then
    test_result_record PASS "down removed containers and network and kept the volume"
else
    test_result_record FAIL "after down: $DCP_NC container(s), $DCP_NN network(s), $DCP_NV volume(s), expected 0, 0, 1"
fi
bring_up "up after down"
if dcp_fetch "$P" "$D" web 30 "$T1" && dcp_fetch "$P" "$D" web 15 vol-data marker; then
    test_result_record PASS "up after down finds the token and the marker in the kept volume"
else
    test_result_record FAIL "data of the volume lost over down and up"
fi

log_info "--- phase 5: down -v removes the volume"
if dcp_down "$P" "$D"; then
    test_result_record PASS "compose down -v returned 0"
else
    test_result_record FAIL "compose down -v failed (rc=$DCP_RC timed_out=$DCP_TO)"
fi
dcp_counts "$P"
if [ "$DCP_NC" -eq 0 ] && [ "$DCP_NN" -eq 0 ] && [ "$DCP_NV" -eq 0 ]; then
    test_result_record PASS "down -v removed the volume together with containers and network"
else
    test_result_record FAIL "after down -v: $DCP_NC container(s), $DCP_NN network(s), $DCP_NV volume(s) left"
fi

dcp_kernel_verdict "$OUT_DIR"

test_result_finish
