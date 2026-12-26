#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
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
    echo "[ERROR] Could not find init_env" >&2
    exit 1
fi

if [ -z "$__INIT_ENV_LOADED" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
fi

# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_coresight_binding.sh"

TESTNAME="CoreSight-Driver-Binding-KPI"
res_file="./$TESTNAME.res"
OUT_DIR="$PWD/results/$TESTNAME"

EXCLUDE_CSDEV='^arm,coresight-cpu-debug$'
SAMPLES=15
WARMUP=2
MAX_SNAPSHOT_MS=""

usage() {
    cat <<USAGE
Usage: $0 [--samples N] [--warmup N] [--max-snapshot-ms MS] [--exclude-csdev REGEX]
  --samples N           measured samples (default 15)
  --warmup N            discarded warm-up samples (default 2)
  --max-snapshot-ms MS  optional goal for the median full-snapshot time; unset
                        means measure and report only
Workload: complete CoreSight binding inventory (devicetree walk, platform/AMBA
device index, coresight-bus index, join). Debug build only.
Results: $res_file, $OUT_DIR/kpi.tsv
USAGE
}

test_result_init "$TESTNAME" "$res_file" || exit 1
trap 'test_result_finalize FAIL "interrupted by signal"; exit 1' HUP INT TERM

need_val() {
    [ $# -ge 2 ] || { usage; test_result_finish FAIL "option $1 needs a value"; }
}

while [ $# -gt 0 ]; do
    case "$1" in
        --samples) need_val "$@"; SAMPLES="$2"; shift 2 ;;
        --warmup) need_val "$@"; WARMUP="$2"; shift 2 ;;
        --max-snapshot-ms) need_val "$@"; MAX_SNAPSHOT_MS="$2"; shift 2 ;;
        --exclude-csdev) need_val "$@"; EXCLUDE_CSDEV="$2"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "help requested, nothing run" ;;
        *) usage; test_result_finish FAIL "unknown or incomplete option: $1" ;;
    esac
done
case "$SAMPLES" in ""|*[!0-9]*|0|1|2) test_result_finish FAIL "--samples needs an integer of at least 3 (got '$SAMPLES')" ;; esac
case "$WARMUP" in ""|*[!0-9]*) test_result_finish FAIL "--warmup needs a non-negative integer (got '$WARMUP')" ;; esac
case "$MAX_SNAPSHOT_MS" in *[!0-9]*) test_result_finish FAIL "--max-snapshot-ms needs an integer (got '$MAX_SNAPSHOT_MS')" ;; esac

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR" || test_result_finish FAIL "cannot create evidence directory $OUT_DIR"
log_info "Selection: samples=$SAMPLES warmup=$WARMUP goal=${MAX_SNAPSHOT_MS:-none} exclude-csdev='$EXCLUDE_CSDEV'"

csb_precheck "$OUT_DIR/base" "$EXCLUDE_CSDEV"
case "$?" in
    0) ;;
    1|2) test_result_finish SKIP "$CSB_REASON" ;;
    *) test_result_finish FAIL "$CSB_REASON" ;;
esac
base_fp=$(csb_fingerprint "$OUT_DIR/base")
nodes=$(wc -l <"$OUT_DIR/base/binding.tsv" | tr -d ' ')
log_info "workload: $nodes CoreSight node(s), $(wc -l <"$OUT_DIR/base/devices.lst" | tr -d ' ') platform/AMBA device(s), $(wc -l <"$OUT_DIR/base/csdevs.lst" | tr -d ' ') coresight-bus device(s); build: debug; kernel $(uname -r)"

# Timer: whole stages are timed, so process spawn is part of the workload, not
# of the timer (FF10).
: >"$OUT_DIR/samples.tsv"
printf 'sample\tnodes_ms\tdevices_ms\tcsdevs_ms\tsnapshot_ms\n' >"$OUT_DIR/samples.tsv"
i=0
total=$((WARMUP + SAMPLES))
invalid=""
while [ "$i" -lt "$total" ]; do
    i=$((i + 1))
    t0=$(csb_now_ms)
    csb_list_nodes "$OUT_DIR/s_nodes.lst"
    t1=$(csb_now_ms)
    csb_list_devices "$OUT_DIR/s_devices.lst"
    t2=$(csb_now_ms)
    csb_list_csdevs "$OUT_DIR/s_csdevs.lst"
    t3=$(csb_now_ms)
    csb_snapshot "$OUT_DIR/s" "$EXCLUDE_CSDEV"
    t4=$(csb_now_ms)
    fp=$(csb_fingerprint "$OUT_DIR/s")
    if [ "$fp" != "$base_fp" ] && [ -z "$invalid" ]; then
        invalid="sample $i fingerprint $fp differs from baseline $base_fp: binding state changed while measuring"
    fi
    if [ "$i" -le "$WARMUP" ]; then
        log_info "warm-up $i: nodes $((t1 - t0)) ms devices $((t2 - t1)) ms csdevs $((t3 - t2)) ms snapshot $((t4 - t3)) ms (discarded)"
        continue
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$((i - WARMUP))" "$((t1 - t0))" "$((t2 - t1))" "$((t3 - t2))" "$((t4 - t3))" >>"$OUT_DIR/samples.tsv"
done
cat "$OUT_DIR/samples.tsv"

stat_col() { # column
    tail -n +2 "$OUT_DIR/samples.tsv" | awk -F '\t' -v c="$1" '{ print $c }' | sort -n | awk '
        { v[NR] = $1 }
        END { m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2; printf "%.1f %s %s\n", m, v[1], v[NR] }'
}
{
    printf 'metric\tunit\tmedian\tmin\tmax\tsamples\n'
    n=2
    for name in nodes_ms devices_ms csdevs_ms snapshot_ms; do
        # shellcheck disable=SC2046 # Three numeric words.
        set -- $(stat_col "$n")
        printf '%s\tms\t%s\t%s\t%s\t%s\n' "$name" "$1" "$2" "$3" "$SAMPLES"
        n=$((n + 1))
    done
} >"$OUT_DIR/kpi.tsv"
cat "$OUT_DIR/kpi.tsv"

if [ -n "$invalid" ]; then
    test_result_finish FAIL "measurement invalid: $invalid"
fi
# shellcheck disable=SC2046 # Three numeric words.
set -- $(stat_col 5)
median="$1"
if [ -n "$MAX_SNAPSHOT_MS" ]; then
    if awk -v m="$median" -v g="$MAX_SNAPSHOT_MS" 'BEGIN { exit !(m + 0 > g + 0) }'; then
        test_result_finish FAIL "median full-snapshot time $median ms exceeds the goal $MAX_SNAPSHOT_MS ms ($SAMPLES samples, $nodes nodes)"
    fi
fi
test_result_finish PASS "binding inventory of $nodes node(s): median $median ms, min $2 ms, max $3 ms over $SAMPLES sample(s) after $WARMUP warm-up (goal ${MAX_SNAPSHOT_MS:-none})"
