#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Docker container lifecycle latency KPI: run -d, exec, stop, start, kill, rm and run --rm with median, min and max.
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

TESTNAME="Docker_Container_Lifecycle_KPI"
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
SAMPLES="${SAMPLES:-7}"
WARMUP="${WARMUP:-2}"
MAX_MEDIAN_MS="${MAX_MEDIAN_MS:-}"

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
  --samples N            measured samples per operation (default $SAMPLES)
  --warmup N             discarded warm-up rounds (default $WARMUP)
  --max-median-ms "op=ms ..."  optional goals per operation (run_d exec stop start kill rm run_rm)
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
        --samples) [ $# -ge 2 ] || bad_opt "$1 needs a value"; SAMPLES="$2"; shift 2 ;;
        --warmup) [ $# -ge 2 ] || bad_opt "$1 needs a value"; WARMUP="$2"; shift 2 ;;
        --max-median-ms) [ $# -ge 2 ] || bad_opt "$1 needs a value"; MAX_MEDIAN_MS="$2"; shift 2 ;;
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
need_num --samples "$SAMPLES"
need_num --warmup "$WARMUP"
[ "$SAMPLES" -ge 3 ] || bad_opt "--samples must be at least 3 for a median"
for goal in $MAX_MEDIAN_MS; do
    case "${goal%%=*}" in
        run_d|exec|stop|start|kill|rm|run_rm) : ;;
        *) bad_opt "--max-median-ms entry '$goal' is not op=ms with op in run_d exec stop start kill rm run_rm" ;;
    esac
    case "$goal" in
        *=*) need_num "--max-median-ms ${goal%%=*}" "${goal#*=}" ;;
        *) bad_opt "--max-median-ms entry '$goal' is not op=ms" ;;
    esac
done

# Seed the clock (the boards boot at 1970 or the build date) before the first
# step; durations stay on the monotonic helpers.
ensure_reasonable_clock || log_warn "clock could not be seeded, log timestamps may read 1970 or the build date"
wait_for_time_sync || log_info "clock not synchronized yet, durations use the monotonic clock"

log_info "=== $TESTNAME ==="
log_info "target: $(uname -srm 2>/dev/null), run id $DK_RUNID"
log_info "parameters: image='${IMAGE:-<local build>}' require_docker=$REQUIRE_DOCKER pull_timeout=$PULL_TIMEOUT stop_timeout=$STOP_TIMEOUT out_dir=$OUT_DIR samples=$SAMPLES warmup=$WARMUP goals=${MAX_MEDIAN_MS:-none}"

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


OPS="run_d exec stop start kill rm run_rm"
for op in $OPS; do : >"$OUT_DIR/kpi_$op.txt"; done
KCMD="trap 'exit 0' TERM; sleep 300 & wait"
invalid=""

time_call() { # <op> <timeout> <docker args...>; records ms when sample is measured
    tc_op="$1"; tc_to="$2"; shift 2
    DK_QUIET=1
    tc0=$(get_monotonic_ms)
    dk_call "$tc_to" "$@"
    tc_rc=$DK_RC
    tc1=$(get_monotonic_ms)
    DK_QUIET=0
    if [ "$tc_rc" -ne 0 ]; then
        invalid="$invalid $tc_op(rc=$tc_rc)"
        return 1
    fi
    TC_MS=$((tc1 - tc0))
    if [ "$round" -gt "$WARMUP" ]; then
        printf '%s\n' "$TC_MS" >>"$OUT_DIR/kpi_$tc_op.txt"
    fi
    return 0
}

total=$((WARMUP + SAMPLES))
round=1
log_info "workload: minimal sh containers (image $DK_IMG), $WARMUP warm-up + $SAMPLES samples per operation, build: $(uname -r)"
printf 'round,run_d,exec,stop,start,kill,rm,run_rm\n' >"$OUT_DIR/kpi_rounds.csv"
log_info "each round times: docker run -d --name <c> --label $DK_LABEL $DK_IMG sh -c \"$KCMD\"; docker exec <c> true;" \
    "docker stop -t $STOP_TIMEOUT <c>; docker start <c>; docker kill <c>; poll until exited (20s); docker rm <c>;" \
    "docker run --rm --name <c1> --label $DK_LABEL $DK_IMG sh -c true"
while [ "$round" -le "$total" ]; do
    dk_newname kpi
    C="$DK_NAME"
    row="$round"
    if time_call run_d "$DK_CMD_TIMEOUT" run -d --name "$C" --label "$DK_LABEL" "$DK_IMG" sh -c "$KCMD"; then row="$row,$TC_MS"; else row="$row,NA"; fi
    if time_call exec "$DK_CMD_TIMEOUT" exec "$C" true; then row="$row,$TC_MS"; else row="$row,NA"; fi
    if time_call stop $((STOP_TIMEOUT + 30)) stop -t "$STOP_TIMEOUT" "$C"; then row="$row,$TC_MS"; else row="$row,NA"; fi
    if time_call start "$DK_CMD_TIMEOUT" start "$C"; then row="$row,$TC_MS"; else row="$row,NA"; fi
    if time_call kill 30 kill "$C"; then row="$row,$TC_MS"; else row="$row,NA"; fi
    dk_wait_status "$C" exited 20 || invalid="$invalid kill(not exited)"
    if time_call rm 60 rm "$C"; then row="$row,$TC_MS"; else row="$row,NA"; fi
    dk_newname kpi1
    if time_call run_rm "$DK_CMD_TIMEOUT" run --rm --name "$DK_NAME" --label "$DK_LABEL" "$DK_IMG" sh -c true; then row="$row,$TC_MS"; else row="$row,NA"; fi
    printf '%s\n' "$row" >>"$OUT_DIR/kpi_rounds.csv"
    log_info "round $round/$total$([ "$round" -le "$WARMUP" ] && echo ' (warm-up)'): $row"
    round=$((round + 1))
done

log_info "KPI results (ms), workload minimal sh container lifecycle, $SAMPLES samples after $WARMUP warm-up rounds:"
printf 'operation,min_ms,median_ms,max_ms,samples\n' >"$OUT_DIR/kpi_summary.csv"
printf '%-8s %8s %8s %8s %8s\n' operation min median max samples
for op in $OPS; do
    if ! numeric_min_median_max "$OUT_DIR/kpi_$op.txt" >"$OUT_DIR/kpi_$op.stats"; then
        printf '0 NA NA NA\n' >"$OUT_DIR/kpi_$op.stats"
    fi
    read -r s_n s_min s_med s_max <"$OUT_DIR/kpi_$op.stats"
    printf '%-8s %8s %8s %8s %8s\n' "$op" "$s_min" "$s_med" "$s_max" "$s_n"
    printf '%s,%s,%s,%s,%s\n' "$op" "$s_min" "$s_med" "$s_max" "$s_n" >>"$OUT_DIR/kpi_summary.csv"
    if [ "$s_n" -ne "$SAMPLES" ]; then
        invalid="$invalid $op(samples=$s_n/$SAMPLES)"
    fi
    for goal in $MAX_MEDIAN_MS; do
        if [ "${goal%%=*}" = "$op" ]; then
            if [ "$s_n" -eq 0 ]; then
                rec_fail "$op has no measured sample, the goal ${goal#*=} ms cannot be judged (see the failing calls above)"
            elif awk -v m="$s_med" -v g="${goal#*=}" 'BEGIN { exit !(m <= g) }'; then
                rec_pass "$op median $s_med ms within the goal ${goal#*=} ms ($s_n samples)"
            else
                rec_fail "$op median $s_med ms exceeds the goal ${goal#*=} ms (min $s_min, max $s_max, $s_n samples)"
            fi
        fi
    done
done
if [ -z "$MAX_MEDIAN_MS" ]; then
    log_info "no --max-median-ms goal given: this run measures and reports the latencies only, it gives no latency verdict"
fi
if [ -z "$invalid" ]; then
    rec_pass "KPI measurement complete: $SAMPLES verified samples for each of: $OPS (table in $OUT_DIR/kpi_summary.csv)"
else
    rec_fail "KPI measurement invalid, failed or short operations:$invalid"
fi


dk_kernel_end "$OUT_DIR"
kern_rc=$?
case "$kern_rc" in
    0) rec_pass "no kernel fault attributed to overlayfs, veth, netfilter, cgroup or the docker tasks during the run" ;;
    1) rec_fail "kernel fault block attributed to the container path during the run, first counted line: $DK_KFAULT_FIRST (see KERNEL-FAULT lines above)" ;;
    *) log_info "kernel fault check not possible, see the warning above" ;;
esac

test_result_finish
