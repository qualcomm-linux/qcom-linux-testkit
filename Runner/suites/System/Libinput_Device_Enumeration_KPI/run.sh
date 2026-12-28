#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Libinput_Device_Enumeration_KPI"
LAVA_CASE_ID="libinput_device_enumeration_kpi"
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
    echo "[ERROR] Could not find init_env, starting at $SCRIPT_DIR" >&2
    echo "$LAVA_CASE_ID FAIL" > "$RES_FILE"
    exit 0
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_libinput.sh"

REQUIRE_LIBINPUT="${REQUIRE_LIBINPUT:-false}"
LIBINPUT_TIMEOUT="${LIBINPUT_TIMEOUT:-60}"
export LIBINPUT_TIMEOUT
SAMPLES="${SAMPLES:-20}"
WARMUP="${WARMUP:-3}"
MAX_ADD_MS="${MAX_ADD_MS:-}"
MAX_CREATE_MS="${MAX_CREATE_MS:-}"

cleanup_load() { :; }

usage() {
    cat <<USAGE
Usage: $0 [--require-libinput true|false] [--samples N] [--warmup N]
          [--max-add-ms MS] [--max-create-ms MS] [--timeout SECONDS]
  Measures libinput path context creation and the add of every tagged node
  (ms, monotonic clock) over N samples after W warm-up passes and prints the
  median, min and max. Goals are optional; without them the run passes when
  every sample enumerated all nodes.
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --require-libinput) REQUIRE_LIBINPUT="$2"; shift 2 ;;
        --samples) SAMPLES="$2"; shift 2 ;;
        --warmup) WARMUP="$2"; shift 2 ;;
        --max-add-ms) MAX_ADD_MS="$2"; shift 2 ;;
        --max-create-ms) MAX_CREATE_MS="$2"; shift 2 ;;
        --timeout) LIBINPUT_TIMEOUT="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *)
            usage >&2
            test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
trap 'cleanup_load; test_result_finish FAIL "$TESTNAME interrupted by a signal"' HUP INT TERM

case "$REQUIRE_LIBINPUT" in
    true|1|yes) REQUIRE=1 ;;
    *) REQUIRE=0 ;;
esac
libinput_check_uint SAMPLES "$SAMPLES"
libinput_check_uint WARMUP "$WARMUP"
libinput_check_uint LIBINPUT_TIMEOUT "$LIBINPUT_TIMEOUT"
if [ "$SAMPLES" -lt 3 ]; then
    test_result_finish FAIL "SAMPLES must be at least 3 for a median (got $SAMPLES)"
fi

OUT="$SCRIPT_DIR/results/$TESTNAME"
rm -rf "$OUT"
mkdir -p "$OUT" || test_result_finish FAIL "cannot create $OUT"

log_info "Starting $TESTNAME on $(uname -n) kernel $(uname -r), samples=$SAMPLES warmup=$WARMUP"
libinput_prepare "$REQUIRE" 0
if [ "$LI_HAVE_PY" -ne 1 ]; then
    test_result_finish SKIP "python3 is not installed, the timings come from the ctypes client"
fi
NREQ=$(libinput_count_nodes)
TOTAL=$((SAMPLES + WARMUP))

# shellcheck disable=SC2086
libinput_client_run "$LI_LIB" "$OUT/client.txt" --repeat "$TOTAL" $LI_REQ_NODES
rc=$?
if [ "$rc" -ne 0 ]; then
    log_file_tail_with_label LIBINPUT-CLIENT "$OUT/client.txt" 40
    test_result_finish FAIL "ctypes client exited $rc during the measurement"
fi

: >"$OUT/create.txt"
: >"$OUT/add.txt"
: >"$OUT/table.txt"
printf '%s\n' "sample create_ms add_ms nodes" >"$OUT/table.txt"
grep '^ITER ' "$OUT/client.txt" | while read -r _ idx _ added failed cms ams _; do
    if [ "$idx" -le "$WARMUP" ]; then
        continue
    fi
    printf '%s %s %s %s\n' "$idx" "${cms#create_ms=}" "${ams#add_ms=}" "${added#added=}/$NREQ ${failed}" >>"$OUT/table.txt"
    printf '%s\n' "${cms#create_ms=}" >>"$OUT/create.txt"
    printf '%s\n' "${ams#add_ms=}" >>"$OUT/add.txt"
done
bad=$(grep '^ITER ' "$OUT/client.txt" | awk -v w="$WARMUP" -v n="$NREQ" '{ if ($2 + 0 > w && ($4 != "added=" n || $5 != "failed=0")) b++ } END { print b + 0 }')
cp "$OUT/table.txt" "$SCRIPT_DIR/results/$TESTNAME.table.txt" 2>/dev/null || true
log_info "Workload: libinput path context + add of $NREQ node(s), ctypes client, python3 $(python3 -V 2>&1), $(uname -r)"
log_info "per-sample table (sample create_ms add_ms nodes failed):"
cat "$OUT/table.txt"

n=$(wc -l <"$OUT/add.txt" | awk '{ print $1 }')
if [ "$n" -ne "$SAMPLES" ]; then
    test_result_finish FAIL "measurement invalid: $n samples parsed, expected $SAMPLES"
fi
if [ "$bad" -ne 0 ]; then
    test_result_finish FAIL "measurement invalid: $bad sample(s) did not add all $NREQ nodes"
fi
cmed=$(libinput_median "$OUT/create.txt")
amed=$(libinput_median "$OUT/add.txt")
cmin=$(sort -n "$OUT/create.txt" | head -n 1)
cmax=$(sort -n "$OUT/create.txt" | tail -n 1)
amin=$(sort -n "$OUT/add.txt" | head -n 1)
amax=$(sort -n "$OUT/add.txt" | tail -n 1)
log_info "KPI create_context_ms median=$cmed min=$cmin max=$cmax (goal: ${MAX_CREATE_MS:-none})"
log_info "KPI add_all_nodes_ms  median=$amed min=$amin max=$amax (goal: ${MAX_ADD_MS:-none})"
printf '%s\n' "metric,median,min,max,unit" "create_context,$cmed,$cmin,$cmax,ms" "add_all_nodes,$amed,$amin,$amax,ms" >"$SCRIPT_DIR/results/$TESTNAME.csv"

if [ -n "$MAX_ADD_MS" ]; then
    if awk -v m="$amed" -v g="$MAX_ADD_MS" 'BEGIN { exit !(m + 0 > g + 0) }'; then
        test_result_record FAIL "median add_all_nodes ${amed} ms exceeds the goal $MAX_ADD_MS ms"
    fi
fi
if [ -n "$MAX_CREATE_MS" ]; then
    if awk -v m="$cmed" -v g="$MAX_CREATE_MS" 'BEGIN { exit !(m + 0 > g + 0) }'; then
        test_result_record FAIL "median create_context ${cmed} ms exceeds the goal $MAX_CREATE_MS ms"
    fi
fi
if [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    test_result_record PASS "measured $SAMPLES samples after $WARMUP warm-up: create median $cmed ms, add median $amed ms for $NREQ node(s)"
fi
test_result_finish
