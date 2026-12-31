#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_sessions.sh"

TESTNAME="Video_V4L2_Max_Sessions_KPI"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
SAMPLES=2
WARMUP=1
MIN_AGG_MBPS=
MIN_FPS=

# suite_cleanup
# Stop workers and remove the large generated media. Logs stay under results.
suite_cleanup() {
    vsess_kill_workers
    if [ -n "${VSESS_DIR:-}" ] && [ -d "$VSESS_DIR" ]; then
        rm -f "$VSESS_DIR"/*.yuv "$VSESS_DIR"/*.bit "$VSESS_DIR"/*.h264 "$VSESS_DIR"/*.hevc \
            "$VSESS_DIR"/*/*.yuv "$VSESS_DIR"/*/*.bit "$VSESS_DIR"/*/*/*.yuv "$VSESS_DIR"/*/*/*.bit 2>/dev/null
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=suite_cleanup
trap 'test_result_finish FAIL "Video_V4L2_Max_Sessions_KPI interrupted"' HUP INT TERM

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Measure aggregate macroblock throughput and per-session fps of the mixed workload at the session limit.
EOF
    vsess_usage_common
    cat <<EOT
  --samples <value>  Measured runs of the set
  --warmup <value>  Runs discarded before the measured ones
  --min-agg-mbps <value>  Optional goal for the aggregate macroblocks per second (median)
  --min-fps <value>  Optional goal for the slowest session fps (median)
EOT
}

# parse_args <arguments>...
# Parse explicit values before accessing runtime evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$2" in
            --*)
                test_result_finish FAIL "Missing value for $1 before option=$2"
                ;;
        esac
        if vsess_set_option "$1" "$2"; then
            shift 2
            continue
        fi
        case "$1" in
            --samples)
                SAMPLES="$2"
                ;;
            --warmup)
                WARMUP="$2"
                ;;
            --min-agg-mbps)
                MIN_AGG_MBPS="$2"
                ;;
            --min-fps)
                MIN_FPS="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"
vsess_validate_common
vsess_is_uint "$SAMPLES" 1 100 || test_result_finish FAIL "--samples must be 1 to 100, got $SAMPLES"
vsess_is_uint "$WARMUP" 0 20 || test_result_finish FAIL "--warmup must be 0 to 20, got $WARMUP"
for goal in "$MIN_AGG_MBPS" "$MIN_FPS"; do
    if [ -n "$goal" ] && ! printf '%s\n' "$goal" | grep -Eq '^[0-9]+([.][0-9]+)?$'; then
        test_result_finish FAIL "Goals must be numbers, got $goal"
    fi
done
vsess_bootstrap

# median_of <file> <column>
median_of() {
    sort -n -k"$2" "$1" | awk -v c="$2" '{ v[NR] = $c } END { if (NR % 2) print v[(NR + 1) / 2]; else print (v[NR / 2] + v[NR / 2 + 1]) / 2 }'
}

vsess_limit_or_finish
vsess_prepare "$VSESS_LIMIT"
vsess_settle_or_finish "$VSESS_DIR/settle"
mark=$(kernel_log_mark) || test_result_finish SKIP "Session validation requires a readable kernel log"
table="$VSESS_OUT/kpi.tsv"
printf 'sample\tkind\tsessions\tagg_mb_per_s\tmin_fps\twall_s\n' >"$table"
: >"$VSESS_OUT/samples.dat"
total=$((WARMUP + SAMPLES))
n=1
while [ "$n" -le "$total" ]; do
    if [ "$n" -le "$WARMUP" ]; then
        kind=warmup
    else
        kind=measured
    fi
    vsess_run_set "$VSESS_LIMIT" "$VSESS_DIR/k$n" 0 ||
        test_result_finish FAIL "Cannot prepare the working directory of sample $n"
    if ! vsess_kpi "$VSESS_LIMIT" "$VSESS_DIR/k$n"; then
        test_result_finish FAIL "Sample $n has no valid timing, see $VSESS_DIR/k$n"
    fi
    if ! vsess_verify_set "$VSESS_LIMIT" "$VSESS_DIR/k$n" "k$n"; then
        test_result_finish FAIL "Sample $n produced unverified output, the measurement is invalid"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$kind" "$VSESS_LIMIT" "$VSESS_AGG_MBPS" "$VSESS_MIN_FPS" "$VSESS_SET_WALL" >>"$table"
    log_info "Sample $n ($kind): sessions=$VSESS_LIMIT aggregate=${VSESS_AGG_MBPS} MB/s (macroblocks per second) slowest_session=${VSESS_MIN_FPS} fps wall=${VSESS_SET_WALL}s"
    if [ "$kind" = measured ]; then
        printf '%s %s %s\n' "$VSESS_AGG_MBPS" "$VSESS_MIN_FPS" "$VSESS_SET_WALL" >>"$VSESS_OUT/samples.dat"
    fi
    rm -f "$VSESS_DIR/k$n"/*.yuv "$VSESS_DIR/k$n"/*.bit
    n=$((n + 1))
done
log_info "KPI table, workload=$VSESS_LIMIT mixed sessions (${VSESS_DEC_SIZE} decode, ${VSESS_ENC_SIZE} AVC encode), build as run:"
while IFS= read -r row; do
    log_info "[KPI-TABLE] $row"
done <"$table"
agg_med=$(median_of "$VSESS_OUT/samples.dat" 1)
fps_med=$(median_of "$VSESS_OUT/samples.dat" 2)
agg_min=$(sort -n -k1 "$VSESS_OUT/samples.dat" | head -n 1 | cut -d' ' -f1)
agg_max=$(sort -n -k1 "$VSESS_OUT/samples.dat" | tail -n 1 | cut -d' ' -f1)
fps_min=$(sort -n -k2 "$VSESS_OUT/samples.dat" | head -n 1 | cut -d' ' -f2)
fps_max=$(sort -n -k2 "$VSESS_OUT/samples.dat" | tail -n 1 | cut -d' ' -f2)
log_info "Aggregate macroblocks per second: median=$agg_med min=$agg_min max=$agg_max over $SAMPLES samples"
log_info "Slowest-session fps: median=$fps_med min=$fps_min max=$fps_max over $SAMPLES samples"
test_result_record PASS "Measured $SAMPLES samples of $VSESS_LIMIT sessions with verified output: aggregate median=$agg_med MB/s (min=$agg_min max=$agg_max), slowest session median=$fps_med fps"
if [ -n "$MIN_AGG_MBPS" ]; then
    if awk -v v="$agg_med" -v g="$MIN_AGG_MBPS" 'BEGIN { exit !(v >= g) }'; then
        test_result_record PASS "Aggregate throughput median $agg_med MB/s meets the goal $MIN_AGG_MBPS"
    else
        test_result_record FAIL "Aggregate throughput median $agg_med MB/s is below the goal $MIN_AGG_MBPS"
    fi
fi
if [ -n "$MIN_FPS" ]; then
    if awk -v v="$fps_med" -v g="$MIN_FPS" 'BEGIN { exit !(v >= g) }'; then
        test_result_record PASS "Slowest-session fps median $fps_med meets the goal $MIN_FPS"
    else
        test_result_record FAIL "Slowest-session fps median $fps_med is below the goal $MIN_FPS"
    fi
fi
vsess_kernel_check "$mark" kpi || true
test_result_finish
