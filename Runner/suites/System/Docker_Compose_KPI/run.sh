#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Docker Compose timing KPI: project start until the first verified fetch, restart until the next verified fetch and teardown time, median/min/max over several samples after warm-up.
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

TESTNAME="Docker_Compose_KPI"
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
SAMPLES="${SAMPLES:-5}"
WARMUP="${WARMUP:-1}"
MAX_UP_MS="${MAX_UP_MS:-}"
MAX_RESTART_MS="${MAX_RESTART_MS:-}"
MAX_DOWN_MS="${MAX_DOWN_MS:-}"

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
  --samples N            measured cycles (1..100) (default $SAMPLES)
  --warmup N             discarded warm-up cycles (0..10) (default $WARMUP)
  --max-up-ms N          goal for the median start time in ms, empty: report only (default $MAX_UP_MS)
  --max-restart-ms N     goal for the median restart time in ms, empty: report only (default $MAX_RESTART_MS)
  --max-down-ms N        goal for the median teardown time in ms, empty: report only (default $MAX_DOWN_MS)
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
        --samples) [ $# -ge 2 ] || bad_opt "$1 needs a value"; SAMPLES="$2"; shift 2 ;;
        --warmup) [ $# -ge 2 ] || bad_opt "$1 needs a value"; WARMUP="$2"; shift 2 ;;
        --max-up-ms) [ $# -ge 2 ] || bad_opt "$1 needs a value"; MAX_UP_MS="$2"; shift 2 ;;
        --max-restart-ms) [ $# -ge 2 ] || bad_opt "$1 needs a value"; MAX_RESTART_MS="$2"; shift 2 ;;
        --max-down-ms) [ $# -ge 2 ] || bad_opt "$1 needs a value"; MAX_DOWN_MS="$2"; shift 2 ;;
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
need_num --samples "$SAMPLES"
need_num --warmup "$WARMUP"
if [ -n "$MAX_UP_MS" ]; then need_num --max-up-ms "$MAX_UP_MS"; fi
if [ -n "$MAX_RESTART_MS" ]; then need_num --max-restart-ms "$MAX_RESTART_MS"; fi
if [ -n "$MAX_DOWN_MS" ]; then need_num --max-down-ms "$MAX_DOWN_MS"; fi
if [ "$SAMPLES" -lt 1 ] || [ "$SAMPLES" -gt 100 ]; then
    bad_opt "--samples must be between 1 and 100, got $SAMPLES"
fi
if [ "$WARMUP" -gt 10 ]; then
    bad_opt "--warmup must be at most 10, got $WARMUP"
fi

ensure_reasonable_clock || log_warn "system clock could not be seeded (RTC and kernel build time unusable), log timestamps may be wrong; durations are monotonic"
wait_for_time_sync || true

log_info "=== $TESTNAME ==="
log_info "target: $(uname -srm 2>/dev/null), run id $DCP_RUNID"
log_info "parameters: image='${IMAGE:-<local busybox build>}' require_compose=$REQUIRE_COMPOSE pull_timeout=$PULL_TIMEOUT up_timeout=$UP_TIMEOUT out_dir=$OUT_DIR samples=$SAMPLES warmup=$WARMUP max_up_ms=$MAX_UP_MS max_restart_ms=$MAX_RESTART_MS max_down_ms=$MAX_DOWN_MS"

dcp_setup_out "$OUT_DIR" || test_result_finish FAIL "cannot create evidence directory $OUT_DIR"
dcp_boot "$REQUIRE_COMPOSE" "$IMAGE" "$PULL_TIMEOUT"
log_info "image under test: $DCP_IMG (built locally: $DCP_IMG_BUILT)"
dcp_kernel_begin


dcp_project_new kpi || test_result_finish FAIL "cannot create the project directory under $OUT_DIR"
P=$DCP_PROJ
D=$DCP_DIR
UPF="$OUT_DIR/up_ms.txt"
RSF="$OUT_DIR/restart_ms.txt"
DNF="$OUT_DIR/down_ms.txt"
: >"$UPF"
: >"$RSF"
: >"$DNF"
RESULTS_DIR="$PWD/results"
mkdir -p "$RESULTS_DIR" || test_result_finish FAIL "cannot create $RESULTS_DIR"
TABLE="$RESULTS_DIR/$TESTNAME.tsv"
log_info "workload: two-service compose project (web: $DCP_WEB responder, client: busybox wget), build: base image, image $DCP_IMG, mode $DCP_MODE"
log_info "metrics: up = 'compose up -d' until the first verified fetch; restart = 'compose restart' until the next verified fetch; down = 'compose down -v'"
log_info "cycle | phase | up_ms | restart_ms | down_ms"
total=$((WARMUP + SAMPLES))
n=1
bad=0
while [ "$n" -le "$total" ]; do
    tok="TKTOK_${DCP_RUNID}_k${n}"
    dcp_write_compose "$D" "$tok"
    if ! dcp_cycle "$P" "$D" "$tok" "$UP_TIMEOUT" 1; then
        test_result_record FAIL "cycle $n: $DCP_STEP_FAIL, the timing is not valid"
        dcp_evidence "$P" "$D"
        bad=1
        break
    fi
    if [ "$n" -le "$WARMUP" ]; then
        phase=warmup
    else
        phase=sample
        printf '%s\n' "$DCP_T_UP_MS" >>"$UPF"
        printf '%s\n' "$DCP_T_RESTART_MS" >>"$RSF"
        printf '%s\n' "$DCP_T_DOWN_MS" >>"$DNF"
    fi
    log_info "$n | $phase | $DCP_T_UP_MS | $DCP_T_RESTART_MS | $DCP_T_DOWN_MS"
    n=$((n + 1))
done
if [ "$bad" -eq 0 ]; then
    {
        printf '# web=%s image=%s compose=%s\n' "$DCP_WEB" "$DCP_IMG" "$DCP_MODE"
        printf 'metric\tunit\tmin\tmedian\tmax\tsamples\n'
        for m in up restart down; do
            case "$m" in
                up) f=$UPF ;;
                restart) f=$RSF ;;
                *) f=$DNF ;;
            esac
            # numeric_min_median_max: "<count> <min> <median> <max>"; the
            # table and the goal checks use whole milliseconds
            read -r cnt mn md mx <<EOF
$(numeric_min_median_max "$f" | awk '{ printf "%d %d %d %d\n", $1, $2, $3, $4 }')
EOF
            printf '%s\tms\t%s\t%s\t%s\t%s\n' "$m" "$mn" "$md" "$mx" "$cnt"
        done
    } >"$TABLE"
    log_info "KPI table $TABLE:"
    while IFS= read -r l; do log_info "  $l"; done <"$TABLE"
    test_result_record PASS "$SAMPLES verified sample(s) after $WARMUP warm-up cycle(s); every cycle fetched the token before and after restart and removed all resources"
    for m in up restart down; do
        case "$m" in
            up) goal=$MAX_UP_MS ;;
            restart) goal=$MAX_RESTART_MS ;;
            *) goal=$MAX_DOWN_MS ;;
        esac
        med=$(awk -F'\t' -v m="$m" '$1 == m { print $4 }' "$TABLE")
        if [ -z "$goal" ]; then
            log_info "$m median ${med} ms, no goal supplied"
        elif [ "$med" -le "$goal" ]; then
            test_result_record PASS "$m median ${med} ms within the goal of ${goal} ms"
        else
            test_result_record FAIL "$m median ${med} ms exceeds the goal of ${goal} ms"
        fi
    done
fi

dcp_kernel_verdict "$OUT_DIR"

test_result_finish
