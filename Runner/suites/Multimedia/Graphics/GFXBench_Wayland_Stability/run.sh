#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
# Repeat sideloaded GFXBench 5.1 runs on Weston, alternating tests, checking every iteration and resource health across the run.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TESTNAME="GFXBench_Wayland_Stability"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"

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
    echo "$TESTNAME FAIL" >"$RES_FILE" 2>/dev/null || true
    exit 1
fi
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_display.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_glmark2.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_gfxbench.sh"
if [ -r "$TOOLS/lib_pkg_provider.sh" ]; then
    # shellcheck disable=SC1090,SC1091
    . "$TOOLS/lib_pkg_provider.sh"
fi

LC_ALL=C
export LC_ALL
cd "$SCRIPT_DIR" || exit 1

TESTS="${TESTS:-manhattan31,carchase}"
SIZE="${SIZE:-auto}"
GFXBENCH_BIN="${GFXBENCH_BIN:-}"
GFXBENCH_DATA_DIR="${GFXBENCH_DATA_DIR:-}"
GFXBENCH_APP_DIR=""
MIN_FPS_MANHATTAN31="${MIN_FPS_MANHATTAN31:-}"
MIN_FPS_CARCHASE="${MIN_FPS_CARCHASE:-}"
RUN_TIMEOUT="${RUN_TIMEOUT:-300}"
WAIT_SECS="${WAIT_SECS:-10}"
EXTRA_ARGS="${EXTRA_ARGS:-}"
ITERATIONS="${ITERATIONS:-6}"
MAX_MEM_DROP_MB="${MAX_MEM_DROP_MB:-}"
MIN_FPS_RATIO_PCT="${MIN_FPS_RATIO_PCT:-}"
OUTDIR="$SCRIPT_DIR/results/$TESTNAME"

usage() {
    cat <<EOF_USAGE
Usage: $0 [options]
  --iterations N      alternating runs (default 6)
  --max-mem-drop-mb N optional MemAvailable drop goal across the run
  --min-fps-ratio-pct N optional: every run must reach N percent of the first run of its test
  --tests LIST        comma list of manhattan31,carchase (default manhattan31,carchase)
  --size WxH|auto     render size; auto reads the connected connector mode
  --bin PATH          sideloaded GFXBench binary (default: search /opt/gfxbench)
  --data-dir PATH     sideloaded GFXBench data directory
  --app-dir PATH      staged gfxbench payload directory (testfw_app and data/), probed first
  --min-fps-manhattan31 N   optional FPS goal for Manhattan ES3.1
  --min-fps-carchase N      optional FPS goal for Car Chase
  --timeout SEC       per-run deadline (default 300)
  --wait-secs N       Weston readiness wait (default 10)
  --extra-args "..."  extra benchmark arguments
  -h, --help
Config 2/overlay image only. SKIP when the licensed binary or data is not sideloaded.
EOF_USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --tests|--size|--bin|--data-dir|--app-dir|--min-fps-manhattan31|--min-fps-carchase|--timeout|--wait-secs|--extra-args|--iterations|--max-mem-drop-mb|--min-fps-ratio-pct)
            if [ "$#" -lt 2 ]; then
                usage
                test_result_finish FAIL "option $1 needs a value"
            fi
            case "$1" in
                --tests) TESTS="$2" ;;
                --size) SIZE="$2" ;;
                --bin) GFXBENCH_BIN="$2" ;;
                --data-dir) GFXBENCH_DATA_DIR="$2" ;;
                --app-dir) GFXBENCH_APP_DIR="$2" ;;
                --min-fps-manhattan31) MIN_FPS_MANHATTAN31="$2" ;;
                --min-fps-carchase) MIN_FPS_CARCHASE="$2" ;;
                --timeout) RUN_TIMEOUT="$2" ;;
                --wait-secs) WAIT_SECS="$2" ;;
                --extra-args) EXTRA_ARGS="$2" ;;
                --iterations) ITERATIONS="$2" ;;
                --max-mem-drop-mb) MAX_MEM_DROP_MB="$2" ;;
                --min-fps-ratio-pct) MIN_FPS_RATIO_PCT="$2" ;;
            esac
            shift 2
            ;;
        *)
            usage
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

case "$ITERATIONS" in ''|*[!0-9]*|0) test_result_finish FAIL "--iterations must be a positive integer, got '$ITERATIONS'" ;; esac
for v in "$MAX_MEM_DROP_MB" "$MIN_FPS_RATIO_PCT"; do
    case "$v" in '') ;; *[!0-9]*) test_result_finish FAIL "goals must be integers, got '$v'" ;; esac
done
case "$RUN_TIMEOUT" in ''|*[!0-9]*|0) test_result_finish FAIL "--timeout must be a positive integer, got '$RUN_TIMEOUT'" ;; esac
case "$WAIT_SECS" in ''|*[!0-9]*|0) test_result_finish FAIL "--wait-secs must be a positive integer, got '$WAIT_SECS'" ;; esac
case "$SIZE" in auto|[0-9]*x[0-9]*) ;; *) test_result_finish FAIL "--size must be WxH or auto, got '$SIZE'" ;; esac
for goal in "$MIN_FPS_MANHATTAN31" "$MIN_FPS_CARCHASE"; do
    case "$goal" in
        '') ;;
        *[!0-9.]*|.*|*.|*.*.*) test_result_finish FAIL "goals must be numbers, got '$goal'" ;;
    esac
done
TEST_LIST="$(printf '%s' "$TESTS" | tr ',' ' ')"
[ -n "$TEST_LIST" ] || test_result_finish FAIL "--tests is empty"
for t in $TEST_LIST; do
    gfxbench_test_id "$t" >/dev/null || test_result_finish FAIL "unknown test '$t', use manhattan31 or carchase"
done

cleanup() {
    gfxbench_stop_watch
    managed_timeout_cancel_bounded 3
}
# shellcheck disable=SC2034 # Consumed by the shared result finalizer.
TEST_RESULT_CLEANUP=cleanup

# interrupt_run <exit-status>
interrupt_run() {
    interrupt_status="$1"
    if ! cleanup; then
        test_result_record FAIL "client cleanup failed during interruption"
    fi
    (
        # shellcheck disable=SC2034 # Consumed by the shared result finalizer.
        TEST_RESULT_CLEANUP=""
        test_result_finish FAIL "$TESTNAME interrupted"
    )
    exit "$interrupt_status"
}
trap 'interrupt_run 129' HUP
trap 'interrupt_run 130' INT
trap 'interrupt_run 143' TERM

rm -rf "$OUTDIR"
mkdir -p "$OUTDIR" || test_result_finish FAIL "cannot create $OUTDIR"

ensure_reasonable_clock
wait_for_time_sync

log_info "-------------------------------------------------------------------"
log_info "Starting $TESTNAME"

gfxbench_locate "$GFXBENCH_BIN" "$GFXBENCH_DATA_DIR" "$GFXBENCH_APP_DIR"
loc_rc=$?
if [ "$loc_rc" -ne 0 ]; then
    test_result_finish SKIP "$GFXBENCH_REASON"
fi
gfxbench_setup "$TESTNAME" "$WAIT_SECS"
setup_rc=$?
case "$setup_rc" in
    0) ;;
    2) test_result_finish SKIP "$GFXBENCH_REASON" ;;
    *) test_result_finish FAIL "$GFXBENCH_REASON" ;;
esac
if [ "$SIZE" = auto ]; then
    SIZE="$(gfxbench_detect_size)"
    size_src="$GFXBENCH_SIZE_SOURCE"
else
    size_src="--size"
fi
WIDTH="${SIZE%x*}"
HEIGHT="${SIZE#*x}"
log_info "binary=$GFXBENCH_BIN (from $GFXBENCH_BIN_SOURCE) data=$GFXBENCH_DATA size=$SIZE (from $size_src) tests=$TEST_LIST timeout=${RUN_TIMEOUT}s socket=${DISPLAY_WAYLAND_SOCKET:-${WAYLAND_DISPLAY:-<unknown>}} gpu_node=$GFXBENCH_GPU_DEV"
log_info "goals: manhattan31=${MIN_FPS_MANHATTAN31:-<none>} carchase=${MIN_FPS_CARCHASE:-<none>}"

# goal_for <test>
goal_for() {
    case "$1" in
        manhattan31) printf '%s' "$MIN_FPS_MANHATTAN31" ;;
        *) printf '%s' "$MIN_FPS_CARCHASE" ;;
    esac
}

# run_one <label> <test>; returns the gfxbench_run_once status.
run_one() {
    r_id="$(gfxbench_test_id "$2")"
    # shellcheck disable=SC2086 # Extra arguments hold no spaces inside a word.
    gfxbench_run_once "$1" "$OUTDIR" "$RUN_TIMEOUT" "$r_id" "$WIDTH" "$HEIGHT" $EXTRA_ARGS
}

# check_goal <label> <test> <fps>
check_goal() {
    cg_goal="$(goal_for "$2")"
    [ -n "$cg_goal" ] || return 0
    if awk -v s="$3" -v g="$cg_goal" 'BEGIN { exit !(s + 0 >= g + 0) }'; then
        test_result_record PASS "$1 fps $3 meets goal $cg_goal"
    else
        test_result_record FAIL "$1 fps $3 is below goal $cg_goal"
    fi
}

# mem_kb: MemAvailable in kB
mem_kb() {
    awk '/^MemAvailable:/ { print $2 }' /proc/meminfo
}
# nprocs_for: running benchmark processes left behind
leftover() {
    n=0
    for d in /proc/[0-9]*; do
        read -r c <"$d/comm" 2>/dev/null || continue
        case "$(basename "$GFXBENCH_BIN")" in "$c"*) n=$((n + 1)) ;; esac
    done
    echo "$n"
}
# shellcheck disable=SC2086 # Test names hold no spaces.
set -- $TEST_LIST
TEST_N=$#
mem0=""
scan_gaps=0
: >"$OUTDIR/first.tsv"
i=1
while [ "$i" -le "$ITERATIONS" ]; do
    idx=$(( (i - 1) % TEST_N + 1 ))
    eval "t=\${$idx}"
    label="iter${i}_$t"
    log_info "step: $label start (MemAvailable=$(mem_kb) kB)"
    run_one "$label" "$t"
    rc=$?
    log_info "step: $label exit status=$rc leftover_processes=$(leftover)"
    case "$rc" in
        0) ;;
        3) test_result_finish SKIP "$GFXBENCH_REASON" ;;
        *)
            test_result_record FAIL "first failing iteration $i: $GFXBENCH_REASON"
            test_result_finish
            ;;
    esac
    if [ -z "$mem0" ]; then
        # Baseline after the first iteration: cache and shader-compile
        # allocations of the first run are not drift.
        mem0="$(mem_kb)"
        log_info "MemAvailable baseline after iteration 1 = $mem0 kB"
    fi
    case "$GFXBENCH_SCAN_STATE" in performed) ;; *) scan_gaps=$((scan_gaps + 1)); log_warn "iteration $i: GPU fault scan $GFXBENCH_SCAN_STATE" ;; esac
    if [ "$(leftover)" -ne 0 ]; then
        test_result_record FAIL "iteration $i: benchmark process still alive after exit"
    fi
    first="$(awk -F '\t' -v t="$t" '$1 == t { print $2 }' "$OUTDIR/first.tsv")"
    if [ -z "$first" ]; then
        printf '%s\t%s\n' "$t" "$GFXBENCH_FPS" >>"$OUTDIR/first.tsv"
        first="$GFXBENCH_FPS"
    fi
    log_info "iteration $i: $t fps=$GFXBENCH_FPS frames=$GFXBENCH_FRAMES first=$first"
    if [ -n "$MIN_FPS_RATIO_PCT" ]; then
        if ! awk -v s="$GFXBENCH_FPS" -v f="$first" -v p="$MIN_FPS_RATIO_PCT" 'BEGIN { exit !(s * 100 >= f * p) }'; then
            test_result_record FAIL "iteration $i: $t fps $GFXBENCH_FPS fell below $MIN_FPS_RATIO_PCT% of first run $first"
        fi
    fi
    check_goal "$label" "$t" "$GFXBENCH_FPS"
    i=$((i + 1))
done
mem1="$(mem_kb)"
drop_mb=$(( (mem0 - mem1) / 1024 ))
log_info "MemAvailable baseline(after iter 1)=$mem0 kB end=$mem1 kB drop=${drop_mb} MB goal=${MAX_MEM_DROP_MB:-<none>}"
if [ -n "$MAX_MEM_DROP_MB" ] && [ "$drop_mb" -gt "$MAX_MEM_DROP_MB" ]; then
    test_result_record FAIL "MemAvailable dropped ${drop_mb} MB over $ITERATIONS iterations, goal $MAX_MEM_DROP_MB MB"
fi
test_result_record PASS "$ITERATIONS iteration(s) completed with valid FPS, no GPU fault and no leftover process (GPU fault scan not performed in $scan_gaps iteration(s))"
test_result_finish
